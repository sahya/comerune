import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../app_logging.dart';
import '../../domain/connection/connection_attempt_time_budget.dart';
import '../../domain/connection/connection_clients.dart'
    show SessionWsConnectFailureKind;
import '../../domain/models/follow_program.dart';
import '../utils/begin_at_parser.dart';
import 'watch_page_web_socket_url_resolver.dart';

/// Reads the watch page of [lv]; matches
/// [WatchPageWebSocketUrlResolver.resolve].
typedef ProgramInfoWatchPageLookup =
    Future<WatchPageWebSocketUrlResult> Function({
      required String lv,
      required String userSession,
    });

/// Resolves the NDGR view URI from the niconico programinfo API.
///
/// Follows the same flow as N Air (official niconico streaming tool):
/// 1. Call programinfo API with user_session cookie
/// 2. Extract rooms[].viewUri from the response
///
/// This bypasses the WebSocket handshake entirely — the viewUri is
/// obtained directly via a single HTTP call.
class ProgramInfoResolver {
  ProgramInfoResolver({
    HttpClient? httpClient,
    HttpClient Function()? httpClientFactory,
    String userAgent = defaultUserAgent,
    Duration connectionTimeout = ConnectionAttemptTimeBudget.programInfoConnect,
    Duration responseTimeout = ConnectionAttemptTimeBudget.programInfoResponse,
    Duration bodyTimeout = ConnectionAttemptTimeBudget.programInfoBody,
  }) : _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _userAgent = userAgent,
       _connectionTimeout = connectionTimeout,
       _responseTimeout = responseTimeout,
       _bodyTimeout = bodyTimeout {
    if (httpClient != null) {
      _seedHttpClient = httpClient;
    }
  }

  static const String defaultUserAgent =
      'Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome Mobile Safari/537.36';

  static const String _live2BaseUrl = 'https://live2.nicovideo.jp';

  final HttpClient Function() _httpClientFactory;
  final String _userAgent;
  final Duration _connectionTimeout;
  final Duration _responseTimeout;
  final Duration _bodyTimeout;
  HttpClient? _seedHttpClient;
  HttpClient? _httpClient;

  HttpClient get _activeHttpClient {
    final HttpClient? current = _httpClient;
    if (current != null) {
      return current;
    }
    final HttpClient? seed = _seedHttpClient;
    if (seed != null) {
      _seedHttpClient = null;
      _httpClient = seed;
      seed.connectionTimeout = _connectionTimeout;
      return seed;
    }
    final HttpClient created = _httpClientFactory();
    created.connectionTimeout = _connectionTimeout;
    _httpClient = created;
    return created;
  }

  /// Resolves the NDGR view URI and program title for the given live program.
  ///
  /// [lv] is the live program ID (e.g., "lv350186414").
  /// [userSession] is the value of the user_session cookie.
  ///
  /// Returns a [ProgramInfo] containing the NDGR view URI and program title.
  /// For ended programs (timeshift) the view URI may be `null`, because
  /// programinfo can return `rooms=[]` for them (Issue #654); callers must
  /// check [ProgramInfo.viewUri] before using it.
  /// Throws [ProgramInfoResolveException] on failure, including when a
  /// non-ended program has no usable view URI, and [TimeoutException] when
  /// the response headers or the body take too long.
  ///
  /// When programinfo answers 404 (Issue #1069; seen on ended official
  /// programs) or 400 (seen on an ID with too many digits) and
  /// [watchPageLookup] is given, the watch page is read instead.
  /// If it says the program has ended, an ended [ProgramInfo] without a view
  /// URI is returned, so the caller looks the view URI up as in Issue #654.
  /// If the watch page is 404, the exception has
  /// [ProgramInfoResolveException.programNotFound] set. Without
  /// [watchPageLookup], a 404 or 400 is a plain failure.
  ///
  /// When programinfo answers 401 and [watchPageLookup] is given, the watch
  /// page is read too (Issue #1064). If it says the program has ended, the
  /// exception has [ProgramInfoResolveException.loginRequiredForEndedProgram]
  /// set: the comments of an ended program are fetched only after logging
  /// in. Otherwise a 401 is a plain failure, as before.
  ///
  /// A program that the watch page showed as not ended is remembered, so
  /// reconnects to it after another 401 skip the watch page; call
  /// [forgetWatchPageChecks] when the user opens a program.
  Future<ProgramInfo> resolve({
    required String lv,
    String userSession = '',
    ProgramInfoWatchPageLookup? watchPageLookup,
  }) async {
    final Uri uri = Uri.parse('$_live2BaseUrl/watch/$lv/programinfo');
    final HttpClientRequest request = await _activeHttpClient.getUrl(uri);
    if (userSession.trim().isNotEmpty) {
      // Send session via both Cookie and X-Niconico-Session headers.
      // N Air uses Cookie header; some niconico APIs accept X-Niconico-Session.
      request.headers.set('Cookie', 'user_session=$userSession');
      request.headers.set('X-Niconico-Session', userSession);
    }
    request.headers.set('User-Agent', _userAgent);

    final HttpClientResponse response = await request.close().timeout(
      _responseTimeout,
      onTimeout: () {
        request.abort();
        throw TimeoutException(
          'Program info response headers timed out',
          _responseTimeout,
        );
      },
    );
    final int statusCode = response.statusCode;
    if (statusCode != 200) {
      // The body is dropped unread: the message reaches the logs, and only
      // the status is needed (Issue #1069).
      try {
        await _readToEnd(response, (_) {});
      } on TimeoutException {
        // The status is already known.
      }
      if (statusCode == HttpStatus.notFound ||
          statusCode == HttpStatus.badRequest) {
        final ProgramInfo? ended = await _resolveFromWatchPage(
          lv,
          userSession,
          watchPageLookup,
          programInfoStatus: statusCode,
        );
        if (ended != null) {
          return ended;
        }
      }
      if (statusCode == HttpStatus.unauthorized) {
        await _throwIfEndedAfterUnauthorized(lv, userSession, watchPageLookup);
      }
      throw ProgramInfoResolveException(
        'Failed to fetch program info: HTTP $statusCode',
        statusCode: statusCode,
      );
    }

    final StringBuffer bodyBuffer = StringBuffer();
    await _readToEnd(response.transform(utf8.decoder), bodyBuffer.write);
    final String body = bodyBuffer.toString();
    final Object? decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw ProgramInfoResolveException(
        'Program info response is not a JSON object',
      );
    }

    final Object? data = decoded['data'];
    if (data is! Map<String, dynamic>) {
      throw ProgramInfoResolveException(
        'Program info response missing "data" field',
      );
    }

    appDebugLogLazy(
      () => '[ProgramInfoResolver] response data keys: ${data.keys.toList()}',
    );

    final String? title = data['title'] as String?;

    // Extract broadcast status (Issue #639 cause 2). `data.status` is
    // either `'onAir'` (currently broadcasting) or `'ended'` (timeshift).
    // This lets the caller short-circuit live-session attempts for
    // already-ended broadcasts and route them into the NDGR timeshift
    // HTTP flow instead. Unknown / missing values yield `null` so the
    // caller falls back to the existing live-path behaviour.
    //
    // Parsed before `rooms` because ended broadcasts may return
    // `rooms=[]` (Issue #654); the status must still reach the caller.
    //
    // A non-string `status` is rejected with the title attached (instead
    // of a bare cast `TypeError`) so the caller can still surface the
    // title before falling back to the WebSocket handshake.
    final Object? rawStatus = data['status'];
    if (rawStatus != null && rawStatus is! String) {
      throw ProgramInfoResolveException(
        'Program info "status" field is not a string',
        title: title,
      );
    }
    final ProgramStatus? programStatus = parseProgramStatus(
      rawStatus as String?,
    );

    final ({Uri? uri, String? error}) viewUriResult = _extractViewUri(data);
    final Uri? viewUri = viewUriResult.uri;
    if (viewUri == null) {
      // Issue #654: ended broadcasts may omit the live-only `rooms`
      // entry. Return the metadata (status, title, ...) without a
      // viewUri so the caller can treat the program as a timeshift
      // instead of falling back to the live WebSocket (HTTP 400).
      // Non-ended programs keep the historical behaviour: throw so the
      // caller falls back to the WebSocket handshake.
      if (programStatus != ProgramStatus.ended) {
        throw ProgramInfoResolveException(
          viewUriResult.error ?? 'Program info room missing "viewUri" field',
          title: title,
        );
      }
      if (kDebugMode) {
        debugPrint(
          '[ProgramInfoResolver] Ended program without viewUri: '
          '${viewUriResult.error}',
        );
      }
    }

    // Extract broadcaster info if available.
    //
    // The programinfo API returns broadcaster info in `data.broadcaster`
    // (array of {id, name}), as defined in N Air's ProgramInfo type.
    // The `name` field provides the display name directly, avoiding an
    // additional HTTP request to the nickname API.
    // Some responses may also include `data.supplier.programProviderId`
    // (undocumented but observed in related APIs) and `data.supplier.name`.
    // We try `broadcaster` first, then fall back to `supplier` for the user
    // ID and display name when broadcaster is unavailable.
    final ({String? userId, String? name}) broadcasterInfo =
        _extractBroadcasterInfo(data);

    // Extract the program start time so the UI can show elapsed time
    // instead of wall-clock time for each comment.
    final DateTime? beginAt = parseBeginAt(data);
    final DateTime? endAt = parseDateTimeFlexible(data['endAt']);

    // Extract the vpos base time (Issue #465). N Air uses
    // `programSchedule.vposBaseTime` as the authoritative reference for
    // computing comment `vpos`, which can differ from `beginAt`
    // (開場時刻 vs 配信開始時刻) by several seconds. When this field is
    // present callers should prefer it over `beginAt`; when absent, the
    // existing `beginAt` fallback keeps the previous behaviour intact.
    final DateTime? vposBaseAt = _extractVposBaseAt(data);

    log(
      'Resolved program info for $lv via programinfo'
      ' (viewUri: ${viewUri == null ? 'absent' : 'present'}'
      ', status: ${programStatus?.name ?? 'unknown'}'
      ', broadcaster: ${broadcasterInfo.name ?? 'null'}'
      ', userId: ${broadcasterInfo.userId ?? 'null'}'
      ', beginAt: ${beginAt?.toIso8601String() ?? 'null'}'
      ', endAt: ${endAt?.toIso8601String() ?? 'null'}'
      ', vposBaseAt: ${vposBaseAt?.toIso8601String() ?? 'null'})',
      name: 'ProgramInfoResolver',
    );
    // Mirror to debugPrint in debug builds so the vposBaseAt extraction is
    // visible in `adb logcat` / `flutter logs` (which do not forward
    // `dart:developer.log` reliably). Stripped in release by kDebugMode.
    if (kDebugMode) {
      debugPrint(
        '[ProgramInfoResolver] Resolved program info for $lv '
        '(viewUri: ${viewUri == null ? 'absent' : 'present'}, '
        'beginAt: ${beginAt?.toIso8601String() ?? 'null'}, '
        'vposBaseAt: ${vposBaseAt?.toIso8601String() ?? 'null'})',
      );
    }
    return ProgramInfo(
      viewUri: viewUri,
      title: title,
      supplierUserId: broadcasterInfo.userId,
      broadcasterName: broadcasterInfo.name,
      beginAt: beginAt,
      endAt: endAt,
      serverTime: response.headers.date,
      vposBaseAt: vposBaseAt,
      programStatus: programStatus,
    );
  }

  /// Passes everything in [body] to [onData], and gives up after
  /// [_bodyTimeout]. Giving up cancels the read, which closes the connection.
  Future<void> _readToEnd<T>(
    Stream<T> body,
    void Function(T data) onData,
  ) async {
    final Completer<void> done = Completer<void>();
    final StreamSubscription<T> subscription = body.listen(
      onData,
      onError: done.completeError,
      onDone: done.complete,
      cancelOnError: true,
    );
    await done.future.timeout(
      _bodyTimeout,
      onTimeout: () {
        unawaited(subscription.cancel().catchError((Object _) {}));
        throw TimeoutException('Program info body timed out', _bodyTimeout);
      },
    );
  }

  /// Extracts the NDGR view URI from `data.rooms[0].viewUri`.
  ///
  /// Returns the parsed URI, or `uri: null` with a short reason in
  /// `error` when `rooms` is missing / empty, the first room is not an
  /// object, or `viewUri` is missing / empty / unparseable. The caller
  /// decides whether the absence is fatal (live) or expected (ended,
  /// Issue #654).
  static ({Uri? uri, String? error}) _extractViewUri(
    Map<String, dynamic> data,
  ) {
    final Object? rooms = data['rooms'];
    if (rooms is! List || rooms.isEmpty) {
      return (uri: null, error: 'Program info response has no rooms');
    }

    final Object? firstRoom = rooms[0];
    if (firstRoom is! Map<String, dynamic>) {
      return (uri: null, error: 'Program info room entry is not a JSON object');
    }

    appDebugLogLazy(
      () => '[ProgramInfoResolver] rooms[0] keys: ${firstRoom.keys.toList()}',
    );
    final Object? rawViewUri = firstRoom['viewUri'];
    if (rawViewUri is! String || rawViewUri.isEmpty) {
      return (uri: null, error: 'Program info room missing "viewUri" field');
    }

    final Uri? parsed = Uri.tryParse(rawViewUri);
    if (parsed == null) {
      // The URL itself is left out: this message reaches the logs.
      return (uri: null, error: 'Program info room has an invalid "viewUri"');
    }
    return (uri: parsed, error: null);
  }

  /// Extracts `vposBaseAt` from the programinfo response (Issue #465).
  ///
  /// Tries, in order:
  ///   1. `data.programSchedule.vposBaseTime` — N Air's documented path.
  ///   2. `data.vposBaseAt` — flatter shape observed on some related APIs.
  ///
  /// Both paths are parsed via [parseDateTimeFlexible] so ISO 8601 strings,
  /// seconds-epoch ints and milliseconds-epoch ints are all accepted. Any
  /// other shape (float, map, list, non-parseable string) returns `null`
  /// so the caller falls back to `beginAt`. This conservative path keeps
  /// viewer-visible timestamps safe even if upstream ever renames the
  /// field: at worst we revert to today's `beginAt`-based vpos rather
  /// than decoding something unrelated as a timestamp.
  static DateTime? _extractVposBaseAt(Map<String, dynamic> data) {
    // Candidate A: nested under `programSchedule`.
    final Object? programSchedule = data['programSchedule'];
    if (programSchedule is Map<String, dynamic>) {
      final DateTime? fromSchedule = parseDateTimeFlexible(
        programSchedule['vposBaseTime'],
      );
      if (fromSchedule != null) {
        return fromSchedule;
      }
    }

    // Candidate B: top-level fallback.
    return parseDateTimeFlexible(data['vposBaseAt']);
  }

  /// Extracts the broadcaster user ID and display name from the programinfo
  /// response data.
  ///
  /// Tries `data.broadcaster[0]` first (N Air's documented field) for both
  /// `id` and `name`, then falls back to `data.supplier.programProviderId`
  /// for the user ID and `data.supplier.name` for the display name.
  /// When broadcaster has a name but no id, the name is still captured and
  /// supplier is only consulted for the user ID.
  ///
  /// N-Air's type definition marks `broadcaster[0].id` as required (`number`),
  /// but the actual API response may omit it for some broadcasts. This method
  /// handles the missing-id case defensively to ensure the broadcaster name
  /// is not lost.
  static ({String? userId, String? name}) _extractBroadcasterInfo(
    Map<String, dynamic> data,
  ) {
    String? broadcasterName;
    String? broadcasterUserId;

    // Primary: data.broadcaster.
    //
    // Two shapes have been observed in the wild:
    //   - Object: `{"id": "<numeric-user-id>", "name": "..."}` — current
    //     niconive user-live response (confirmed via
    //     `live2.nicovideo.jp/watch/<lv>/programinfo`).
    //   - Array: `[{"id": ..., "name": ...}, ...]` — older / N Air typed
    //     definition (kept for backward compatibility).
    final Object? broadcaster = data['broadcaster'];
    final Map<String, dynamic>? broadcasterMap = _asBroadcasterMap(broadcaster);
    if (broadcasterMap != null) {
      final Object? id = broadcasterMap['id'];
      final Object? name = broadcasterMap['name'];
      if (id != null) {
        broadcasterUserId = id.toString();
      }
      if (name is String && name.isNotEmpty) {
        broadcasterName = name;
      }
      // If both id and name are available, return immediately.
      if (broadcasterUserId != null && broadcasterName != null) {
        return (userId: broadcasterUserId, name: broadcasterName);
      }
    }

    // Fallback: data.supplier.programProviderId / data.supplier.name
    // (undocumented but observed).
    final Object? supplier = data['supplier'];
    if (supplier is Map<String, dynamic>) {
      final Object? name = supplier['name'];
      if (broadcasterName == null && name is String && name.isNotEmpty) {
        broadcasterName = name;
      }
      if (broadcasterUserId == null) {
        final Object? providerId = supplier['programProviderId'];
        if (providerId != null) {
          broadcasterUserId = providerId.toString();
        }
      }
    }

    if (broadcasterUserId != null || broadcasterName != null) {
      return (userId: broadcasterUserId, name: broadcasterName);
    }

    return (userId: null, name: null);
  }

  /// Returns the broadcaster's `{id, name}` map regardless of whether
  /// `data.broadcaster` is delivered as an object or an array.
  ///
  /// Returns `null` when the value is missing, of an unexpected type,
  /// or an empty array.
  static Map<String, dynamic>? _asBroadcasterMap(Object? value) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is List && value.isNotEmpty) {
      final Object? first = value[0];
      if (first is Map<String, dynamic>) {
        return first;
      }
    }
    return null;
  }

  /// Handles a programinfo 404 or 400 ([programInfoStatus]) by reading the
  /// watch page (Issue #1069).
  ///
  /// - The page says the program has ended: returns an ended [ProgramInfo]
  ///   with the title and the broadcaster name from the page, without a view
  ///   URI or other metadata.
  /// - The page is 404: throws with
  ///   [ProgramInfoResolveException.programNotFound] set.
  /// - Anything else (no lookup, a live or unknown program, a page that
  ///   could not be read): returns `null`, and the caller throws the plain
  ///   failure as before.
  Future<ProgramInfo?> _resolveFromWatchPage(
    String lv,
    String userSession,
    ProgramInfoWatchPageLookup? lookup, {
    required int programInfoStatus,
  }) async {
    final WatchPageWebSocketUrlResult? page = await _readWatchPage(
      lv,
      userSession,
      lookup,
      programInfoStatus: programInfoStatus,
    );
    if (page == null) {
      return null;
    }
    if (page.status == WatchPageWebSocketUrlStatus.notFound) {
      throw ProgramInfoResolveException(
        'Program not found: programinfo is HTTP $programInfoStatus and the '
        'watch page is HTTP 404',
        statusCode: programInfoStatus,
        programNotFound: true,
      );
    }
    if (!page.programEnded) {
      return null;
    }
    log(
      'Program info is HTTP $programInfoStatus, but the watch page says the '
      'program ended',
      name: 'ProgramInfoResolver',
    );
    return ProgramInfo(
      programStatus: ProgramStatus.ended,
      title: page.programTitle,
      broadcasterName: page.broadcasterName,
    );
  }

  /// Handles a programinfo 401 by reading the watch page (Issue #1064).
  ///
  /// Throws with [ProgramInfoResolveException.loginRequiredForEndedProgram]
  /// set when the page says the program has ended. Returns normally for
  /// anything else (no lookup, a live or unknown program, a page that could
  /// not be read), and the caller throws the plain 401 failure as before.
  Future<void> _throwIfEndedAfterUnauthorized(
    String lv,
    String userSession,
    ProgramInfoWatchPageLookup? lookup,
  ) async {
    if (_lvNotEndedAfterUnauthorized == lv) {
      return;
    }
    final WatchPageWebSocketUrlResult? page = await _readWatchPage(
      lv,
      userSession,
      lookup,
      programInfoStatus: HttpStatus.unauthorized,
    );
    if (page == null) {
      return;
    }
    if (!page.programEnded) {
      // A page that could not be read is tried again next time.
      if (page.status != WatchPageWebSocketUrlStatus.unavailable) {
        _lvNotEndedAfterUnauthorized = lv;
      }
      return;
    }
    throw ProgramInfoResolveException(
      'Program info is HTTP 401 for an ended program: login is required',
      title: page.programTitle,
      broadcasterName: page.broadcasterName,
      statusCode: HttpStatus.unauthorized,
      loginRequiredForEndedProgram: true,
    );
  }

  /// Reads the watch page after programinfo answered [programInfoStatus].
  /// Returns `null` without [lookup] or when the lookup throws.
  Future<WatchPageWebSocketUrlResult?> _readWatchPage(
    String lv,
    String userSession,
    ProgramInfoWatchPageLookup? lookup, {
    required int programInfoStatus,
  }) async {
    if (lookup == null) {
      return null;
    }
    try {
      return await lookup(lv: lv, userSession: userSession);
    } on Object catch (error) {
      // The lookup is documented never to throw; only the type is logged.
      log(
        'Watch page lookup after programinfo $programInfoStatus failed: '
        '${error.runtimeType}',
        name: 'ProgramInfoResolver',
      );
      return null;
    }
  }

  /// The program whose watch page, read after a programinfo 401, did not
  /// say it has ended. While it stays set, another 401 for it skips the
  /// watch page (Issue #1064). The caller may still read the page for its
  /// WebSocket URL, and then sees whether the program has ended
  /// (Issue #1109).
  String? _lvNotEndedAfterUnauthorized;

  /// Forgets which program the watch page showed as not ended. Call when
  /// the user opens a program (also the same one again), because a program
  /// can end in the meantime.
  void forgetWatchPageChecks() {
    _lvNotEndedAfterUnauthorized = null;
  }

  void dispose() {
    _httpClient?.close();
    _httpClient = null;
    _seedHttpClient = null;
  }
}

/// Resolved program metadata returned by [ProgramInfoResolver.resolve].
class ProgramInfo {
  const ProgramInfo({
    this.viewUri,
    this.title,
    this.supplierUserId,
    this.broadcasterName,
    this.beginAt,
    this.endAt,
    this.serverTime,
    this.vposBaseAt,
    this.programStatus,
  }) : assert(
         viewUri != null || programStatus == ProgramStatus.ended,
         'viewUri may only be null for ended programs (Issue #654)',
       );

  /// The NDGR view URI extracted from `data.rooms[0].viewUri`.
  ///
  /// Always non-null unless [programStatus] is [ProgramStatus.ended]
  /// (i.e. [isTimeshift] is `true`; enforced by an assert in debug
  /// builds). Ended broadcasts may return `rooms=[]` (Issue #654), in
  /// which case this is `null` and the timeshift view URI has to be
  /// obtained through another route.
  final Uri? viewUri;

  /// The program title from `data.title`, or `null` when absent.
  final String? title;

  /// The broadcaster's user ID, extracted from `data.broadcaster[0].id`
  /// or `data.supplier.programProviderId`.
  final String? supplierUserId;

  /// The broadcaster's display name, extracted from `data.broadcaster[0].name`.
  /// Available immediately without an additional HTTP request.
  final String? broadcasterName;

  /// The program start time from `data.beginAt`, used to display elapsed
  /// time for comments. `null` when the field is absent or unparseable.
  final DateTime? beginAt;

  /// When the program is scheduled to end, or when it ended. `null` when the
  /// field is absent or unparseable. Extending the program moves it, so it is
  /// only as fresh as this response (Issue #888).
  final DateTime? endAt;

  /// The server clock when it answered, or `null` when it did not say. The
  /// device clock may be wrong, so use this to work out the time left until
  /// [endAt]. It does not advance: do so right after the response arrives.
  final DateTime? serverTime;

  /// Authoritative vpos base time (Issue #465), extracted from
  /// `data.programSchedule.vposBaseTime` (primary) or `data.vposBaseAt`
  /// (fallback).
  ///
  /// This is the reference N Air uses for comment `vpos` calculation.
  /// It can differ from [beginAt] by several seconds (開場 vs 配信開始)
  /// on extended / rehearsal broadcasts. Callers that compute a `vpos`
  /// for comment posting should prefer this value when non-null and
  /// fall back to [beginAt] otherwise — using `beginAt` as a fallback
  /// keeps behaviour identical to the pre-Issue-#465 code path.
  final DateTime? vposBaseAt;

  /// Program lifecycle status extracted from `data.status` (Issue #639).
  ///
  /// `null` indicates the server did not return a recognised status (legacy
  /// API responses, or unknown string). Callers should treat `null` as
  /// "unknown — assume live" to preserve historical behaviour.
  ///
  /// When equal to [ProgramStatus.ended], the broadcast is a timeshift and
  /// the live session WS / NDGR streaming path should be bypassed in favour
  /// of the NDGR timeshift HTTP fetch path.
  final ProgramStatus? programStatus;

  /// Whether this broadcast is a timeshift (past) broadcast.
  ///
  /// Equivalent to `programStatus == ProgramStatus.ended`. Provided as a
  /// named predicate so call sites (and tests) read intent rather than
  /// a status-value comparison. See [programStatus] for why `null` is
  /// treated as "assume live".
  bool get isTimeshift => programStatus == ProgramStatus.ended;
}

class ProgramInfoResolveException implements Exception {
  ProgramInfoResolveException(
    this.message, {
    this.title,
    this.broadcasterName,
    this.statusCode,
    this.programNotFound = false,
    this.loginRequiredForEndedProgram = false,
  });

  /// What went wrong. Never contains the response body or URLs, because
  /// callers log it.
  final String message;

  /// The program title, if it was successfully extracted before the error.
  final String? title;

  /// Who broadcasts, if the watch page of an ended program said so.
  final String? broadcasterName;

  /// The programinfo HTTP status when it was not 200; `null` for other
  /// failures.
  final int? statusCode;

  /// Whether no program has this ID: programinfo answered 404 or 400, and
  /// the watch page answered 404 (Issue #1069).
  final bool programNotFound;

  /// Whether programinfo answered 401 (not logged in, or the session has
  /// expired) for a program that the watch page says has ended
  /// (Issue #1064). The comments of an ended program are fetched only
  /// after logging in.
  final bool loginRequiredForEndedProgram;

  /// Why trying again right away cannot help, or `null` when the failure may
  /// be temporary or its cause is not certain (Issue #1035).
  SessionWsConnectFailureKind? get permanentFailureKind {
    if (programNotFound) {
      return SessionWsConnectFailureKind.programNotFound;
    }
    return switch (statusCode) {
      HttpStatus.unauthorized => SessionWsConnectFailureKind.loginRequired,
      HttpStatus.forbidden => SessionWsConnectFailureKind.notWatchable,
      _ => null,
    };
  }

  @override
  String toString() => 'ProgramInfoResolveException: $message';
}
