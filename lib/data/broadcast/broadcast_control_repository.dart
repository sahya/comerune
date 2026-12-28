import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../app_logging.dart';
import '../../domain/models/broadcast_control_result.dart';
import '../niconico/niconico_authed_http_client.dart';

/// Re-exports [BroadcastControlResult] from the domain layer.
///
/// Prefer importing `package:comerune/domain/models/broadcast_control_result.dart`
/// directly in new code.
export '../../domain/models/broadcast_control_result.dart';

/// Controls niconico live broadcast lifecycle (start / stop / extend).
///
/// Uses the segment API at `https://live2.nicovideo.jp/watch/{programID}/segment`
/// discovered from N-Air's implementation:
/// - Start broadcast: `PUT /segment` with `{ "state": "on_air" }`
/// - End broadcast:   `PUT /segment` with `{ "state": "end" }`
/// - Extend:          `POST /extension` with `{ "minutes": N }`
class BroadcastControlRepository extends NiconicoAuthedHttpClient {
  BroadcastControlRepository({
    HttpClient? httpClient,
    String userAgent = NiconicoAuthedHttpClient.defaultUserAgent,
    Duration requestTimeout = const Duration(seconds: 10),
  }) : super(
         httpClient: httpClient,
         userAgent: userAgent,
         requestTimeout: requestTimeout,
       );

  static const String _baseUrl = 'https://live2.nicovideo.jp/watch';

  /// Log tag used for error / debug logging in this repository.
  static const String _logName = 'BroadcastControlRepository';

  /// Starts a broadcast (transitions to on-air state).
  ///
  /// The [programId] must be a valid program ID (e.g. "lv348712105").
  /// Requires a valid [userSession] for authentication.
  Future<BroadcastControlResult> startBroadcast({
    required String programId,
    required String userSession,
  }) async {
    return _updateSegmentState(
      programId: programId,
      userSession: userSession,
      state: 'on_air',
      operationName: 'startBroadcast',
    );
  }

  /// Ends a broadcast.
  ///
  /// The [programId] must be a valid program ID (e.g. "lv348712105").
  /// Requires a valid [userSession] for authentication.
  Future<BroadcastControlResult> endBroadcast({
    required String programId,
    required String userSession,
  }) async {
    return _updateSegmentState(
      programId: programId,
      userSession: userSession,
      state: 'end',
      operationName: 'endBroadcast',
    );
  }

  /// Extends a broadcast by [minutes] (default 30).
  ///
  /// The [programId] must be a valid program ID (e.g. "lv348712105").
  /// Requires a valid [userSession] for authentication.
  ///
  /// [minutes] must be strictly positive. Non-positive values are rejected
  /// client-side with [BroadcastControlErrorCode.invalidParams] so an
  /// obviously wrong parameter does not round-trip to the niconico API.
  /// The upper bound is intentionally not enforced client-side — server
  /// policy is authoritative — so future extension-window changes do not
  /// require a client release to unblock users.
  Future<BroadcastControlResult> extendBroadcast({
    required String programId,
    required String userSession,
    int minutes = 30,
  }) async {
    // Validate ID fields first so a caller with both a missing programId AND
    // a bad `minutes` hears about the more fundamental problem (missing
    // session / program) before the payload complaint.
    final BroadcastControlResult? invalid = _checkCallInputs(
      programId: programId,
      userSession: userSession,
    );
    if (invalid != null) {
      return invalid;
    }
    if (minutes <= 0) {
      return const BroadcastControlResult(
        success: false,
        errorCode: BroadcastControlErrorCode.invalidParams,
        outcome: BroadcastControlOutcome.notSent,
        errorMessage: 'minutes must be strictly positive',
      );
    }

    HttpClientRequest? request;
    bool sendStarted = false;
    try {
      final Uri uri = Uri.parse('$_baseUrl/$programId/extension');
      request = await httpClient.postUrl(uri);
      setAuthHeaders(request, userSession);
      sendStarted = true;
      request.write(jsonEncode(<String, int>{'minutes': minutes}));

      final HttpClientResponse response = await request.close().timeout(
        requestTimeout,
      );
      return _markExtensionLimit(
        await _parseResponse(response, 'extendBroadcast'),
      );
    } on TimeoutException catch (e) {
      return _toTimeoutResult(
        request,
        e,
        'extendBroadcast',
        sendStarted: sendStarted,
      );
    } on Exception catch (e) {
      return _toExceptionResult(e, 'extendBroadcast', sendStarted: sendStarted);
    }
  }

  /// Matches "これ以上番組を延長できません", also when it is reworded a little.
  static final RegExp _extensionLimitMessage = RegExp(
    'これ以上.*延長.*(でき|出来)(ない|ません)',
  );

  /// Gives a refusal because of the limit an error code of its own. When in
  /// doubt, leaves [result] as it is: telling the user that nothing can be done
  /// is worse than not telling the reason.
  static BroadcastControlResult _markExtensionLimit(
    BroadcastControlResult result,
  ) {
    final String message = result.errorMessage ?? '';
    if (result.outcome != BroadcastControlOutcome.rejected ||
        !_extensionLimitMessage.hasMatch(message) ||
        message.contains('権限')) {
      return result;
    }
    return BroadcastControlResult(
      success: false,
      errorCode: BroadcastControlErrorCode.extensionLimit,
      errorMessage: message,
      outcome: result.outcome,
    );
  }

  Future<BroadcastControlResult> _updateSegmentState({
    required String programId,
    required String userSession,
    required String state,
    required String operationName,
  }) async {
    final BroadcastControlResult? invalid = _checkCallInputs(
      programId: programId,
      userSession: userSession,
    );
    if (invalid != null) {
      return invalid;
    }

    HttpClientRequest? request;
    bool sendStarted = false;
    try {
      final Uri uri = Uri.parse('$_baseUrl/$programId/segment');
      request = await httpClient.putUrl(uri);
      setAuthHeaders(request, userSession);
      sendStarted = true;
      request.write(jsonEncode(<String, String>{'state': state}));

      final HttpClientResponse response = await request.close().timeout(
        requestTimeout,
      );
      return await _parseResponse(response, operationName);
    } on TimeoutException catch (e) {
      return _toTimeoutResult(
        request,
        e,
        operationName,
        sendStarted: sendStarted,
      );
    } on Exception catch (e) {
      return _toExceptionResult(e, operationName, sendStarted: sendStarted);
    }
  }

  /// Maps a timeout into a [BroadcastControlResult] failure, delegating
  /// the abort + logging to the base class.
  BroadcastControlResult _toTimeoutResult(
    HttpClientRequest? request,
    TimeoutException e,
    String operationName, {
    required bool sendStarted,
  }) {
    final String message = handleTimeout(request, e, operationName, _logName);
    return BroadcastControlResult(
      success: false,
      errorCode: BroadcastControlErrorCode.networkError,
      outcome: _outcomeOfInterrupted(sendStarted: sendStarted),
      errorMessage: message,
    );
  }

  /// Maps a non-timeout exception into a [BroadcastControlResult] failure,
  /// delegating the logging to the base class.
  BroadcastControlResult _toExceptionResult(
    Exception e,
    String operationName, {
    required bool sendStarted,
  }) {
    final String message = handleException(e, operationName, _logName);
    return BroadcastControlResult(
      success: false,
      errorCode: BroadcastControlErrorCode.networkError,
      outcome: _outcomeOfInterrupted(sendStarted: sendStarted),
      errorMessage: message,
    );
  }

  /// An operation that broke off before a response could be read. Opening the
  /// connection sends nothing, so only a break after that is uncertain.
  static BroadcastControlOutcome _outcomeOfInterrupted({
    required bool sendStarted,
  }) {
    return sendStarted
        ? BroadcastControlOutcome.unknown
        : BroadcastControlOutcome.notSent;
  }

  /// A 4xx is a refusal, except 408, where the server gave up waiting. A 5xx
  /// may come from a relay after the operation went through.
  static BroadcastControlOutcome _outcomeOfHttpError(int statusCode) {
    final bool isRefusal =
        statusCode >= 400 &&
        statusCode < 500 &&
        statusCode != HttpStatus.requestTimeout;
    return isRefusal
        ? BroadcastControlOutcome.rejected
        : BroadcastControlOutcome.unknown;
  }

  Future<BroadcastControlResult> _parseResponse(
    HttpClientResponse response,
    String operationName,
  ) async {
    // HTTP 204: success with no body (some endpoints).
    if (response.statusCode == 204) {
      await response.drain<void>();
      return const BroadcastControlResult(success: true);
    }

    // Apply the same response-wait timeout to the body-read phase as we do
    // around `request.close()`. Without this guard, a server that
    // responds with headers quickly but then stalls while streaming the
    // body would leave the broadcast-control call hanging indefinitely
    // (and mirrors the pattern already in place on
    // [LiveCommentRepository._parseResponse]). The surrounding callers
    // catch any [TimeoutException] thrown here and route it through
    // [_handleTimeout] so the underlying request is aborted and the UI
    // surfaces NETWORK_ERROR.
    final String body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(requestTimeout);

    if (response.statusCode == 200) {
      return _parseSuccessBody(body, operationName);
    }

    final NiconicoErrorFields error = parseErrorBody(
      body,
      response.statusCode,
      operationName,
      _logName,
    );
    return BroadcastControlResult(
      success: false,
      errorCode: error.errorCode,
      outcome: _outcomeOfHttpError(response.statusCode),
      errorMessage: error.errorMessage,
    );
  }

  BroadcastControlResult _parseSuccessBody(String body, String operationName) {
    final Object? decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      appDebugLogLazy(
        () =>
            '[BroadcastControlRepository] $operationName: unexpected response type: ${decoded.runtimeType}',
      );
      return const BroadcastControlResult(success: true);
    }

    final Object? data = decoded['data'];
    if (data is! Map<String, dynamic>) {
      return const BroadcastControlResult(success: true);
    }

    return BroadcastControlResult(
      success: true,
      startTime: _readEpochSeconds(data, 'start_time'),
      endTime: _readEpochSeconds(data, 'end_time'),
    );
  }

  /// Reads a time that may be absent. Another type throws a
  /// [FormatException], which callers report as a failure, instead of a cast
  /// `TypeError`, which would escape them.
  static int? _readEpochSeconds(Map<String, dynamic> data, String key) {
    final Object? value = data[key];
    if (value is int?) {
      return value;
    }
    throw FormatException('"$key" is not an integer');
  }

  /// Thin wrapper around [NiconicoAuthedHttpClient.validateCallInputs]
  /// that maps the shared validation outcome to a
  /// [BroadcastControlResult] failure, or returns `null` when the call
  /// may proceed. See the base-class method for validation semantics.
  BroadcastControlResult? _checkCallInputs({
    required String programId,
    required String userSession,
  }) {
    final NiconicoInputValidationStatus status = validateCallInputs(
      programId: programId,
      userSession: userSession,
      logName: _logName,
    );
    switch (status) {
      case NiconicoInputValidationStatus.ok:
        return null;
      case NiconicoInputValidationStatus.empty:
        return const BroadcastControlResult(
          success: false,
          errorCode: BroadcastControlErrorCode.invalidParams,
          outcome: BroadcastControlOutcome.notSent,
          errorMessage: 'programId and userSession are required',
        );
      case NiconicoInputValidationStatus.malformed:
        return const BroadcastControlResult(
          success: false,
          errorCode: BroadcastControlErrorCode.malformedInput,
          outcome: BroadcastControlOutcome.notSent,
          errorMessage: 'userSession or programId contains invalid characters',
        );
    }
  }
}
