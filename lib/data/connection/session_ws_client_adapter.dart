import 'dart:async';

import '../../app_logging.dart';
import '../../domain/connection/connection_clients.dart' as reconnect;
import '../../domain/connection/session_ws_client.dart' as session_impl;
import 'comment_post_ws_connector.dart';
import 'program_info_resolver.dart';
import 'watch_page_web_socket_url_resolver.dart';

/// Finds out where the comments of the current program come from, and keeps the
/// WebSocket that this needed.
///
/// Tries programinfo first. When that fails, reads the watch page and asks the
/// WebSocket (Issue #1109). What it learns about the program on the way goes to
/// the callbacks.
class SessionWsClientAdapter implements reconnect.SessionWsClient {
  SessionWsClientAdapter({
    required String Function() lvProvider,
    required Future<String> Function() userSessionProvider,
    required ProgramInfoResolver programInfoResolver,
    required CommentPostWsConnector commentPostConnector,
    session_impl.SessionWsChannelFactory? sessionChannelFactory,
    void Function(String title)? onProgramTitleResolved,
    void Function(String userId)? onSupplierUserIdResolved,
    void Function(String? userId, String name)? onBroadcasterNameResolved,
    void Function(DateTime beginAt)? onBeginAtResolved,
    void Function(DateTime vposBaseAt)? onVposBaseAtResolved,
    void Function(Uri? viewApiUri)? onTimeshiftDetected,
    ProgramInfoWatchPageLookup? watchPageLookup,
    void Function()? onProgramNotFound,
    void Function()? onLoginRequiredForEndedProgram,
  }) : _lvProvider = lvProvider,
       _userSessionProvider = userSessionProvider,
       _programInfoResolver = programInfoResolver,
       _commentPostConnector = commentPostConnector,
       _sessionChannelFactory = sessionChannelFactory,
       _onProgramTitleResolved = onProgramTitleResolved,
       _onSupplierUserIdResolved = onSupplierUserIdResolved,
       _onBroadcasterNameResolved = onBroadcasterNameResolved,
       _onBeginAtResolved = onBeginAtResolved,
       _onVposBaseAtResolved = onVposBaseAtResolved,
       _onTimeshiftDetected = onTimeshiftDetected,
       _watchPageLookup = watchPageLookup,
       _onProgramNotFound = onProgramNotFound,
       _onLoginRequiredForEndedProgram = onLoginRequiredForEndedProgram;

  final String Function() _lvProvider;
  final Future<String> Function() _userSessionProvider;
  final ProgramInfoResolver _programInfoResolver;
  final CommentPostWsConnector _commentPostConnector;

  /// `null` uses the real WebSocket.
  final session_impl.SessionWsChannelFactory? _sessionChannelFactory;
  final void Function(String title)? _onProgramTitleResolved;
  final void Function(String userId)? _onSupplierUserIdResolved;
  final void Function(String? userId, String name)? _onBroadcasterNameResolved;
  final void Function(DateTime beginAt)? _onBeginAtResolved;
  final void Function(DateTime vposBaseAt)? _onVposBaseAtResolved;
  final void Function(Uri? viewApiUri)? _onTimeshiftDetected;

  /// Reads the watch page when programinfo fails: to tell why (Issue #1069),
  /// and to get the WebSocket URL for the fallback (Issue #1109).
  final ProgramInfoWatchPageLookup? _watchPageLookup;
  final void Function()? _onProgramNotFound;

  /// Called when programinfo answers 401 for an ended program (Issue #1064).
  final void Function()? _onLoginRequiredForEndedProgram;
  final StreamController<reconnect.SessionWsEvent> _eventsController =
      StreamController<reconnect.SessionWsEvent>.broadcast();

  session_impl.SessionWsClient? _activeClient;
  StreamSubscription<session_impl.SessionWsEvent>? _activeSubscription;
  Completer<reconnect.SessionEndpoints>? _pendingEndpointsCompleter;
  reconnect.SessionWsConnectException? _lastSessionFailure;

  /// Advances on every [disconnect]: when the connection stops or ends, and
  /// at the start of every [connectAndResolveEndpoints]. A program info
  /// lookup that finishes after that belongs to an attempt nobody waits for
  /// any more, maybe for another program, so its results are dropped
  /// (Issue #1048).
  int _attemptGeneration = 0;

  @override
  Stream<reconnect.SessionWsEvent> get events => _eventsController.stream;

  /// Every `await` of an attempt is in this method, and the methods it calls are
  /// synchronous on purpose: a stop cannot come between [_throwIfSuperseded] and
  /// what the attempt does with the answer.
  @override
  Future<reconnect.SessionEndpoints> connectAndResolveEndpoints() async {
    // Read before waiting: another attempt or a stop that comes in during
    // the wait must make this attempt the replaced one.
    final Future<void> disconnected = disconnect();
    final int attempt = _attemptGeneration;
    await disconnected;

    final String lv = _lvProvider();
    if (lv.isEmpty) {
      throw StateError('lv is empty');
    }

    final String userSession = await _userSessionProvider();
    _throwIfSuperseded(attempt, lv);

    // One attempt reads the watch page at most once, so that it stays within
    // ConnectionAttemptTimeBudget: the fallback below uses the page that the
    // program info lookup has read.
    final ProgramInfoWatchPageLookup? watchPageLookup = _watchPageLookup;
    Future<WatchPageWebSocketUrlResult>? watchPage;
    Future<WatchPageWebSocketUrlResult> readWatchPageOnce({
      required String lv,
      required String userSession,
    }) => watchPage ??= watchPageLookup!(lv: lv, userSession: userSession);

    // Try N Air approach: programinfo API → viewUri directly.
    // We attempt this even without user_session — the API may return the
    // title (and possibly viewUri) for public broadcasts without auth.
    ProgramInfoResolveException? programInfoFailure;
    try {
      final ProgramInfo programInfo = await _programInfoResolver.resolve(
        lv: lv,
        userSession: userSession,
        watchPageLookup: watchPageLookup == null ? null : readWatchPageOnce,
      );
      _throwIfSuperseded(attempt, lv);
      _notifyProgramInfo(programInfo);
      return _endpointsFromProgramInfo(programInfo);
    } on reconnect.SessionWsConnectException {
      // Re-throw our own signalling exception so it is not swallowed by
      // the broad fallback handlers below. ConnectionSupervisor maps
      // `broadcastEnded` into `endBroadcast()` directly.
      rethrow;
    } on ProgramInfoResolveException catch (error) {
      _throwIfSuperseded(attempt, lv);
      _handleProgramInfoFailure(error, lv: lv);
      programInfoFailure = error;
    } on Object catch (error) {
      // Log only the type: the message can contain the response body
      // (FormatException) or the URL (HttpException).
      appDebugLog(
        '[SessionWsClientAdapter] Unexpected error during programinfo '
        'resolution, falling back to WebSocket: ${error.runtimeType}',
      );
      _throwIfSuperseded(attempt, lv);
    }

    // Fallback: the WebSocket handshake. The server refuses a URL that has
    // only the program ID, so the watch page's authenticated URL is used
    // (Issue #1109). Without one, the ID-only URL is still tried, and its
    // failure is handled as before.
    Uri? webSocketUrl;
    if (watchPageLookup != null) {
      final WatchPageWebSocketUrlResult page = await readWatchPageOnce(
        lv: lv,
        userSession: userSession,
      );
      _throwIfSuperseded(attempt, lv);
      _handleWatchPage(page, isTitleKnown: programInfoFailure?.title != null);
      webSocketUrl = page.url;
    }

    final Completer<reconnect.SessionEndpoints> endpoints =
        Completer<reconnect.SessionEndpoints>();
    await _prepareSessionClient(
      lv: lv,
      userSession: userSession,
      webSocketUrl: webSocketUrl,
      endpoints: endpoints,
    ).connect();
    try {
      return await endpoints.future;
    } on reconnect.SessionWsConnectException catch (error) {
      final reconnect.SessionWsConnectFailureKind? permanentFailureKind =
          _permanentFailureKindFor(
            error,
            programInfoFailure: programInfoFailure,
            webSocketUrl: webSocketUrl,
          );
      if (permanentFailureKind == null) {
        rethrow;
      }
      throw reconnect.SessionWsConnectException(
        permanentFailureKind,
        cause: error.cause,
      );
    }
  }

  /// Throws when [attempt] was replaced or the user opened another program
  /// than [lv], before any result reaches the screen (Issue #1048). The
  /// supervisor ignores the failure of a replaced connection.
  void _throwIfSuperseded(int attempt, String lv) {
    if (attempt != _attemptGeneration || _lvProvider() != lv) {
      throw const reconnect.SessionWsConnectException(
        reconnect.SessionWsConnectFailureKind.connectFailed,
        cause: 'Connection attempt was superseded',
      );
    }
  }

  /// Tells the app what programinfo knows about the program, in dependency
  /// order:
  ///   1. title — no dependencies, shown first in the UI header.
  ///   2. beginAt — no dependencies, enables elapsed-time display
  ///      as soon as comments start arriving.
  ///   3. vposBaseAt — no dependencies; authoritative reference for
  ///      comment vpos (Issue #465). Emitted adjacent to beginAt so
  ///      the comment-post pipeline sees both at once and does not
  ///      fall back to beginAt for a frame when both are available.
  ///   4. broadcasterName — emitted even when supplierUserId is absent.
  ///      If supplierUserId exists, this also seeds the name cache so
  ///      the subsequent supplierUserId callback can skip a redundant
  ///      HTTP resolve.
  ///   5. supplierUserId — triggers name resolution; the cache is
  ///      already warm if broadcasterName was available.
  void _notifyProgramInfo(ProgramInfo programInfo) {
    if (programInfo.title != null) {
      _onProgramTitleResolved?.call(programInfo.title!);
    }
    if (programInfo.beginAt != null) {
      _onBeginAtResolved?.call(programInfo.beginAt!);
    }
    if (programInfo.vposBaseAt != null) {
      _onVposBaseAtResolved?.call(programInfo.vposBaseAt!);
    }
    if (programInfo.broadcasterName != null) {
      _onBroadcasterNameResolved?.call(
        programInfo.supplierUserId,
        programInfo.broadcasterName!,
      );
    }
    if (programInfo.supplierUserId != null) {
      _onSupplierUserIdResolved?.call(programInfo.supplierUserId!);
    }
  }

  /// Returns where the comments of a program on the air come from. For an
  /// ended one, starts the timeshift instead and throws `broadcastEnded`.
  reconnect.SessionEndpoints _endpointsFromProgramInfo(
    ProgramInfo programInfo,
  ) {
    // Issue #639 cause 2: for ended broadcasts (timeshift) notify the
    // caller so they can route fetching through the NDGR timeshift HTTP
    // flow. The view URI may be `null` here because ended broadcasts can
    // return `rooms=[]` (Issue #654).
    if (programInfo.isTimeshift) {
      _onTimeshiftDetected?.call(programInfo.viewUri);
    }
    appDebugLog(
      '[SessionWsClientAdapter] Resolved NDGR endpoint via programinfo API '
      '(status: ${programInfo.programStatus?.name ?? 'unknown'})',
    );
    // Issue #639 follow-up: when the broadcast is already ended,
    // short-circuit the live NDGR streaming path. Both
    // `NdgrClient` (live) and `NdgrTimeshiftClient` (HTTP) would
    // otherwise race on the same viewUri — independent HttpClient
    // instances, same host, same query shape — which risks:
    //   - server-side rate limits (HTTP 429) on duplicated fetches
    //   - contradictory UI state (`ndgrStreamFailed` snackbar while
    //     timeshift panel shows a different error classification)
    //   - wasted bandwidth for the ~N00 ms until the live path
    //     receives the ended signal on its first chunk
    // Throwing `broadcastEnded` routes ConnectionSupervisor directly
    // to `ConnectionStatus.ended` via `endBroadcast()` without
    // attempting to stream. The timeshift fetch started via
    // `onTimeshiftDetected` above continues independently.
    if (programInfo.isTimeshift) {
      throw const reconnect.SessionWsConnectException(
        reconnect.SessionWsConnectFailureKind.broadcastEnded,
      );
    }
    // The resolver guarantees a viewUri for non-ended programs. Guard
    // anyway so a contract break falls back to the WebSocket handshake
    // instead of crashing.
    final Uri? viewUri = programInfo.viewUri;
    if (viewUri == null) {
      throw ProgramInfoResolveException(
        'Program info returned no viewUri for a non-ended program',
        title: programInfo.title,
      );
    }
    return reconnect.SessionEndpoints(ndgrViewApiUri: viewUri);
  }

  /// Tells the app what [error] still knows about the program. Throws when the
  /// WebSocket cannot help either; returns when it is worth trying.
  void _handleProgramInfoFailure(
    ProgramInfoResolveException error, {
    required String lv,
  }) {
    // Even if viewUri resolution fails (e.g. rooms missing), the exception
    // may carry the program title.
    if (error.title != null) {
      _onProgramTitleResolved?.call(error.title!);
    }
    if (error.broadcasterName != null) {
      _onBroadcasterNameResolved?.call(null, error.broadcasterName!);
    }
    // Issue #1069: tell the user why nothing arrives. No program has this
    // ID, so the WebSocket fallback is not tried (Issue #1035).
    if (error.programNotFound) {
      _onProgramNotFound?.call();
      appDebugLog('[SessionWsClientAdapter] No program has this ID');
      throw reconnect.SessionWsConnectException(
        reconnect.SessionWsConnectFailureKind.programNotFound,
        cause: error,
      );
    }
    // Issue #1064: the program has ended and its comments need a login.
    // Ask the user to log in, and end the connection as for any ended
    // program instead of trying the live WebSocket.
    if (error.loginRequiredForEndedProgram) {
      if (_lvProvider() == lv) {
        _onLoginRequiredForEndedProgram?.call();
      }
      appDebugLog(
        '[SessionWsClientAdapter] programinfo needs a login for an ended '
        'program',
      );
      throw const reconnect.SessionWsConnectException(
        reconnect.SessionWsConnectFailureKind.broadcastEnded,
      );
    }
    appDebugLog(
      '[SessionWsClientAdapter] programinfo resolution failed, '
      'falling back to WebSocket: $error',
    );
  }

  /// Tells the app what the watch page knows about the program: without a
  /// login, programinfo tells nothing, but the page does. For an ended
  /// program, starts the timeshift and throws `broadcastEnded`, as for one
  /// that programinfo does know.
  ///
  /// The page's title is left out when [isTitleKnown]: programinfo gave one.
  void _handleWatchPage(
    WatchPageWebSocketUrlResult page, {
    required bool isTitleKnown,
  }) {
    if (!isTitleKnown && page.programTitle != null) {
      _onProgramTitleResolved?.call(page.programTitle!);
    }
    // The user ID is left out: it also decides whose nicknames and colors
    // are saved, which the name alone does not.
    if (page.broadcasterName != null) {
      _onBroadcasterNameResolved?.call(null, page.broadcasterName!);
    }
    if (page.programEnded) {
      _onTimeshiftDetected?.call(null);
      throw const reconnect.SessionWsConnectException(
        reconnect.SessionWsConnectFailureKind.broadcastEnded,
      );
    }
    // Not for an ended program: the screen counts up to when it was opened.
    if (page.beginAt != null) {
      _onBeginAtResolved?.call(page.beginAt!);
    }
    if (page.vposBaseAt != null) {
      _onVposBaseAtResolved?.call(page.vposBaseAt!);
    }
    appDebugLog(
      '[SessionWsClientAdapter] watch page for the fallback: '
      '${page.status.name}',
    );
  }

  /// Makes a new client the active one, and has it answer through [endpoints].
  /// The caller connects it. A `null` [webSocketUrl] uses the URL that has
  /// only the program ID.
  session_impl.SessionWsClient _prepareSessionClient({
    required String lv,
    required String userSession,
    required Uri? webSocketUrl,
    required Completer<reconnect.SessionEndpoints> endpoints,
  }) {
    final session_impl.SessionWsClient client = session_impl.SessionWsClient(
      lv: lv,
      webSocketUri: webSocketUrl,
      channelFactory: _sessionChannelFactory,
      connectHeaders: webSocketUrl == null || userSession.trim().isEmpty
          ? null
          : <String, String>{
              'Cookie': 'user_session=$userSession',
              'X-Niconico-Session': userSession,
            },
    );

    _activeClient = client;
    _pendingEndpointsCompleter = endpoints;
    _lastSessionFailure = null;
    _activeSubscription = client.events.listen(
      (session_impl.SessionWsEvent event) {
        _handleClientEvent(event, endpoints);
      },
      onError: (Object error, StackTrace stackTrace) {
        final reconnect.SessionWsConnectException failure =
            reconnect.SessionWsConnectException(
              reconnect.SessionWsConnectFailureKind.connectFailed,
              cause: error,
            );
        _recordSessionFailure(failure);
        _completeEndpointError(endpoints, failure, stackTrace: stackTrace);
      },
    );
    return client;
  }

  /// Why programinfo refused, to report instead of [error], the WebSocket's own
  /// failure (Issue #1035). `null` when [error] tells more.
  reconnect.SessionWsConnectFailureKind? _permanentFailureKindFor(
    reconnect.SessionWsConnectException error, {
    required ProgramInfoResolveException? programInfoFailure,
    required Uri? webSocketUrl,
  }) {
    // With a URL, the page lets this user watch, so the failure is not about
    // the login or the right to watch.
    if (webSocketUrl != null) {
      return null;
    }
    // What the server said on the WebSocket is newer than what programinfo
    // answered, so it wins.
    if (error.kind == reconnect.SessionWsConnectFailureKind.broadcastEnded ||
        error.kind ==
            reconnect.SessionWsConnectFailureKind.unknownDisconnectReason) {
      return null;
    }
    return programInfoFailure?.permanentFailureKind;
  }

  @override
  Future<void> disconnect() async {
    _attemptGeneration += 1;
    final StreamSubscription<session_impl.SessionWsEvent>? subscription =
        _activeSubscription;
    _activeSubscription = null;
    await subscription?.cancel();

    final Completer<reconnect.SessionEndpoints>? completer =
        _pendingEndpointsCompleter;
    _pendingEndpointsCompleter = null;
    final reconnect.SessionWsConnectException? lastFailure =
        _lastSessionFailure;
    _lastSessionFailure = null;
    if (completer != null && !completer.isCompleted) {
      _completeEndpointError(
        completer,
        lastFailure ??
            const reconnect.SessionWsConnectException(
              reconnect.SessionWsConnectFailureKind.connectFailed,
              cause: 'Session WS disconnected before endpoint resolution',
            ),
      );
    }

    final session_impl.SessionWsClient? client = _activeClient;
    _activeClient = null;
    if (client != null) {
      await client.dispose();
    }
  }

  @override
  Future<reconnect.CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  }) {
    final int attempt = _attemptGeneration;
    return _commentPostConnector.post(
      lv: _lvProvider(),
      text: text,
      vpos: vpos,
      isAnonymous: isAnonymous,
      current: _activeClient,
      adoptClient: (session_impl.SessionWsClient client) =>
          _adoptCommentPostClient(client, attempt: attempt),
    );
  }

  /// Makes the comment-only client opened by [_commentPostConnector] the
  /// active client, so [disconnect] disposes it, and logs its errors.
  ///
  /// Throws when the connection was replaced or stopped since the post began
  /// ([attempt]): the active client then belongs to the newer attempt, and the
  /// post must leave it alone (Issue #1036).
  Future<void> _adoptCommentPostClient(
    session_impl.SessionWsClient client, {
    required int attempt,
  }) async {
    if (attempt != _attemptGeneration) {
      throw StateError('The connection changed while a post was opening');
    }
    final StreamSubscription<session_impl.SessionWsEvent>? previous =
        _activeSubscription;
    _activeClient = client;
    _activeSubscription = client.events.listen((
      session_impl.SessionWsEvent event,
    ) {
      if (event.error != null || event.errorDetail != null) {
        // The raw error can embed the WebSocket URL with its token query;
        // errorDetail.toString() is already sanitized.
        final Object? error = event.error;
        final String errorText = error == null
            ? ''
            : ' error='
                  '${session_impl.SessionWsLogSanitizer.sanitizeText('$error')}';
        appDebugLog(
          '[SessionWsClientAdapter] WS event: ${event.type.name}'
          '${event.errorDetail != null ? ' detail=${event.errorDetail}' : ''}'
          '$errorText',
        );
      }
    });
    await previous?.cancel();
  }

  Future<void> dispose() async {
    await disconnect();
    _programInfoResolver.dispose();
    await _eventsController.close();
  }

  void _handleClientEvent(
    session_impl.SessionWsEvent event,
    Completer<reconnect.SessionEndpoints> completer,
  ) {
    switch (event.type) {
      case session_impl.SessionWsEventType.connected:
      case session_impl.SessionWsEventType.debugLog:
        break;
      case session_impl.SessionWsEventType.ndgrEndpointResolved:
        final Uri? uri = Uri.tryParse(event.ndgrViewUri ?? '');
        if (uri == null) {
          final reconnect.SessionWsConnectException
          failure = reconnect.SessionWsConnectException(
            reconnect.SessionWsConnectFailureKind.endpointParseFailed,
            cause:
                'Invalid NDGR endpoint URI: ${event.ndgrViewUri ?? '(empty)'}',
          );
          _recordSessionFailure(failure);
          _completeEndpointError(completer, failure);
          break;
        }
        if (!completer.isCompleted) {
          completer.complete(reconnect.SessionEndpoints(ndgrViewApiUri: uri));
        }
        break;
      case session_impl.SessionWsEventType.legacyEndpointResolved:
        final Uri? uri = Uri.tryParse(event.legacyWebSocketUrl ?? '');
        if (uri == null) {
          final reconnect.SessionWsConnectException
          failure = reconnect.SessionWsConnectException(
            reconnect.SessionWsConnectFailureKind.endpointParseFailed,
            cause:
                'Invalid legacy endpoint URI: ${event.legacyWebSocketUrl ?? '(empty)'}',
          );
          _recordSessionFailure(failure);
          _completeEndpointError(completer, failure);
          break;
        }
        if (!completer.isCompleted) {
          completer.complete(reconnect.SessionEndpoints(legacyWsUrl: uri));
        }
        break;
      case session_impl.SessionWsEventType.disconnected:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.connectFailed,
        );
        _recordSessionFailure(failure);
        _completeEndpointError(completer, failure);
        _emitSessionEvent(
          const reconnect.SessionWsEvent(
            reconnect.SessionWsEventType.disconnected,
          ),
        );
        break;
      case session_impl.SessionWsEventType.broadcastEnded:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.broadcastEnded,
        );
        _recordSessionFailure(failure);
        _completeEndpointError(completer, failure);
        _emitSessionEvent(
          const reconnect.SessionWsEvent(
            reconnect.SessionWsEventType.broadcastEnded,
          ),
        );
        break;
      case session_impl.SessionWsEventType.failed:
      case session_impl.SessionWsEventType.error:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.connectFailed,
        );
        _recordSessionFailure(failure);
        if (completer.isCompleted) {
          final bool isUnknownReason =
              failure.kind ==
              reconnect.SessionWsConnectFailureKind.unknownDisconnectReason;
          _emitSessionEvent(
            reconnect.SessionWsEvent(
              isUnknownReason
                  ? reconnect.SessionWsEventType.unknownDisconnectReason
                  : reconnect.SessionWsEventType.disconnected,
            ),
          );
        } else {
          _completeEndpointError(
            completer,
            failure,
            stackTrace: event.stackTrace,
          );
        }
        break;
    }
  }

  void _completeEndpointError(
    Completer<reconnect.SessionEndpoints> completer,
    Object error, {
    StackTrace? stackTrace,
  }) {
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }

  void _emitSessionEvent(reconnect.SessionWsEvent event) {
    if (_eventsController.isClosed) {
      return;
    }
    _eventsController.add(event);
  }

  void _recordSessionFailure(reconnect.SessionWsConnectException failure) {
    _lastSessionFailure = failure;
  }

  reconnect.SessionWsConnectException _failureFromEvent(
    session_impl.SessionWsEvent event, {
    required reconnect.SessionWsConnectFailureKind fallbackKind,
  }) {
    return _mapSessionErrorCodeToConnectException(
      event.errorCode,
      fallbackKind: fallbackKind,
      cause: _eventCause(event),
    );
  }

  Object? _eventCause(session_impl.SessionWsEvent event) {
    final session_impl.SessionWsErrorDetail? errorDetail = event.errorDetail;
    if (errorDetail != null) {
      return errorDetail.cause ?? errorDetail.toString();
    }

    return event.error ?? event.debugMessage;
  }

  reconnect.SessionWsConnectException _mapSessionErrorCodeToConnectException(
    session_impl.SessionWsErrorCode? errorCode, {
    required reconnect.SessionWsConnectFailureKind fallbackKind,
    Object? cause,
  }) {
    switch (errorCode) {
      case session_impl.SessionWsErrorCode.endpointResolveFailed:
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.endpointResolveTimeout,
          cause:
              cause ??
              _defaultCauseForKind(
                reconnect.SessionWsConnectFailureKind.endpointResolveTimeout,
              ),
        );
      case session_impl.SessionWsErrorCode.connectFailed:
      case session_impl.SessionWsErrorCode.keepaliveResponseFailed:
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.connectFailed,
          cause:
              cause ??
              _defaultCauseForKind(
                reconnect.SessionWsConnectFailureKind.connectFailed,
              ),
        );
      case session_impl.SessionWsErrorCode.unknownBroadcastEndEvent:
        // The cause reaches the screen in debug mode, so the reason, which the
        // server chooses, is only logged (Issue #1037).
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.unknownDisconnectReason,
          cause: _defaultCauseForKind(
            reconnect.SessionWsConnectFailureKind.unknownDisconnectReason,
          ),
        );
      case null:
        return reconnect.SessionWsConnectException(
          fallbackKind,
          cause: cause ?? _defaultCauseForKind(fallbackKind),
        );
    }
  }

  String _defaultCauseForKind(reconnect.SessionWsConnectFailureKind kind) {
    switch (kind) {
      case reconnect.SessionWsConnectFailureKind.connectFailed:
        return 'Session WS connection failed';
      case reconnect.SessionWsConnectFailureKind.endpointResolveTimeout:
        return 'Session endpoint resolution timed out';
      case reconnect.SessionWsConnectFailureKind.endpointParseFailed:
        return 'Session endpoint format was invalid';
      case reconnect.SessionWsConnectFailureKind.broadcastEnded:
        return 'Broadcast ended while resolving endpoints';
      case reconnect.SessionWsConnectFailureKind.programNotFound:
        return 'No program has this ID';
      case reconnect.SessionWsConnectFailureKind.loginRequired:
        return 'The program needs a login';
      case reconnect.SessionWsConnectFailureKind.notWatchable:
        return 'The user is not allowed to watch the program';
      case reconnect.SessionWsConnectFailureKind.unknownDisconnectReason:
        return 'The server disconnected for an unknown reason';
    }
  }
}
