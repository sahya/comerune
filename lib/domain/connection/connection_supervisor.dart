import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../app_logging.dart';
import 'connection_attempt_time_budget.dart';
import 'connection_clients.dart';
// Only the static log sanitizer; the supervisor still talks to the session
// WebSocket through the abstractions in connection_clients.dart.
import 'session_ws_client.dart' show SessionWsLogSanitizer;

enum ConnectionStatus {
  idle,
  connectingSessionWs,
  resolvingEndpoints,
  streamingNdgr,
  streamingLegacy,
  reconnecting,
  stopped,
  ended,
  failed,
}

enum ConnectionErrorCode {
  lvParseFailed,
  sessionWsConnectFailed,
  sessionWsTimeout,
  endpointResolveFailed,
  ndgrStreamFailed,
  legacyWsFailed,
  speechVoicevoxFailed,
  userStopped,
  broadcastEnded,
  programNotFound,
  loginRequired,
  notWatchable,
  unknownDisconnectReason,
}

enum WifiIndicatorColor { green, red }

extension ConnectionStatusCode on ConnectionStatus {
  String get code {
    switch (this) {
      case ConnectionStatus.idle:
        return 'IDLE';
      case ConnectionStatus.connectingSessionWs:
        return 'CONNECTING_SESSION_WS';
      case ConnectionStatus.resolvingEndpoints:
        return 'RESOLVING_ENDPOINTS';
      case ConnectionStatus.streamingNdgr:
        return 'STREAMING_NDGR';
      case ConnectionStatus.streamingLegacy:
        return 'STREAMING_LEGACY';
      case ConnectionStatus.reconnecting:
        return 'RECONNECTING';
      case ConnectionStatus.stopped:
        return 'STOPPED';
      case ConnectionStatus.ended:
        return 'ENDED';
      case ConnectionStatus.failed:
        return 'FAILED';
    }
  }

  bool get usesGreenWifiIcon {
    switch (this) {
      case ConnectionStatus.connectingSessionWs:
      case ConnectionStatus.resolvingEndpoints:
      case ConnectionStatus.streamingNdgr:
      case ConnectionStatus.streamingLegacy:
      case ConnectionStatus.reconnecting:
        return true;
      case ConnectionStatus.idle:
      case ConnectionStatus.stopped:
      case ConnectionStatus.ended:
      case ConnectionStatus.failed:
        return false;
    }
  }
}

extension ConnectionErrorCodeExtension on ConnectionErrorCode {
  String get code {
    switch (this) {
      case ConnectionErrorCode.lvParseFailed:
        return 'LV_PARSE_FAILED';
      case ConnectionErrorCode.sessionWsConnectFailed:
        return 'SESSION_WS_CONNECT_FAILED';
      case ConnectionErrorCode.sessionWsTimeout:
        return 'SESSION_WS_TIMEOUT';
      case ConnectionErrorCode.endpointResolveFailed:
        return 'ENDPOINT_RESOLVE_FAILED';
      case ConnectionErrorCode.ndgrStreamFailed:
        return 'NDGR_STREAM_FAILED';
      case ConnectionErrorCode.legacyWsFailed:
        return 'LEGACY_WS_FAILED';
      case ConnectionErrorCode.speechVoicevoxFailed:
        return 'SPEECH_VOICEVOX_FAILED';
      case ConnectionErrorCode.userStopped:
        return 'USER_STOPPED';
      case ConnectionErrorCode.broadcastEnded:
        return 'BROADCAST_ENDED';
      case ConnectionErrorCode.programNotFound:
        return 'PROGRAM_NOT_FOUND';
      case ConnectionErrorCode.loginRequired:
        return 'LOGIN_REQUIRED';
      case ConnectionErrorCode.notWatchable:
        return 'NOT_WATCHABLE';
      case ConnectionErrorCode.unknownDisconnectReason:
        return 'UNKNOWN_DISCONNECT_REASON';
    }
  }

  /// 再接続ボタンでの再試行に意味があるかを示す分類フラグ。
  ///
  /// UI はこの値に基づき「再接続ボタンで再試行できます」という誘導表示を
  /// 切り替える（Issue #639 cause 3）。[ConnectionSupervisor] は、初回接続の
  /// 失敗を自動でやり直すかどうかと、アプリに戻ったときに自動でつなぎ直すか
  /// どうかも、この値で決める（Issue #1035, #1039）。
  /// 値の意味は以下の通り:
  ///
  /// - `true`: ネットワークやサーバ側の一時的な要因の可能性があり、
  ///   再接続で回復し得るエラー。確かに見分けられない失敗も含む。
  /// - `false`: 放送終了・ユーザ停止・入力値不正・番組なし・未ログインなど、
  ///   同じ操作の再試行では状況が変わらないエラー。
  ///   [ConnectionErrorCode.unknownDisconnectReason] だけは、再接続ボタンで
  ///   回復し得るが、自動ではやり直さないので `false`。同じアカウントの別の
  ///   端末と、互いに追い出し合うおそれがあるため（Issue #1037）。UI は専用の
  ///   文言で再接続ボタンを案内する。
  bool get isRetryable {
    switch (this) {
      case ConnectionErrorCode.sessionWsConnectFailed:
      case ConnectionErrorCode.sessionWsTimeout:
      case ConnectionErrorCode.endpointResolveFailed:
      case ConnectionErrorCode.ndgrStreamFailed:
      case ConnectionErrorCode.legacyWsFailed:
      case ConnectionErrorCode.speechVoicevoxFailed:
        return true;
      case ConnectionErrorCode.lvParseFailed:
      case ConnectionErrorCode.userStopped:
      case ConnectionErrorCode.broadcastEnded:
      case ConnectionErrorCode.programNotFound:
      case ConnectionErrorCode.loginRequired:
      case ConnectionErrorCode.notWatchable:
      case ConnectionErrorCode.unknownDisconnectReason:
        return false;
    }
  }
}

typedef DelayExecutor = Future<void> Function(Duration delay);
typedef JitterProvider = Duration Function(int attempt);

class ConnectionSupervisor extends ChangeNotifier {
  ConnectionSupervisor({
    SessionWsClient? sessionWsClient,
    NdgrClient? ndgrClient,
    LegacyCommentClient? legacyCommentClient,
    int maxReconnectAttempts = 9,
    int legacySameUrlFailureThreshold = 3,
    int ndgrSameUrlFailureThreshold = 3,
    DelayExecutor? delayExecutor,
    JitterProvider? jitterProvider,
  }) : assert(
         (sessionWsClient == null &&
                 ndgrClient == null &&
                 legacyCommentClient == null) ||
             (sessionWsClient != null &&
                 ndgrClient != null &&
                 legacyCommentClient != null),
         'Provide all reconnect clients together or none.',
       ),
       _sessionWsClient = sessionWsClient,
       _ndgrClient = ndgrClient,
       _legacyCommentClient = legacyCommentClient,
       _maxReconnectAttempts = maxReconnectAttempts,
       _legacySameUrlFailureThreshold = legacySameUrlFailureThreshold,
       _ndgrSameUrlFailureThreshold = ndgrSameUrlFailureThreshold,
       _delayExecutor = delayExecutor ?? _defaultDelayExecutor,
       _jitterProvider = jitterProvider ?? _defaultJitterProvider {
    if (_hasReconnectClients) {
      _sessionEventSubscription = _sessionWsClient!.events.listen(
        _onSessionWsEvent,
      );
      _ndgrEventSubscription = _ndgrClient!.events.listen(_onNdgrEvent);
      _legacyEventSubscription = _legacyCommentClient!.events.listen(
        _onLegacyEvent,
      );
    }
  }

  static const List<int> _backoffSeconds = <int>[1, 2, 4, 6, 8, 10, 15, 20, 30];
  static final math.Random _random = math.Random();

  /// How many times a first connection that fails for a possibly temporary
  /// reason is retried before FAILED. Counted apart from the reconnects of a
  /// connection that has streamed, which keep their own limit.
  static const int maxFirstConnectRetries = 3;

  /// How long a stream must last before the reconnect count returns to 0 even
  /// if no live message arrives. Programs without comments need this, or the
  /// count would only ever grow (Issue #237).
  ///
  /// Must stay well above `NdgrStallDetector.defaultThreshold`. Otherwise a
  /// stream that connects but delivers nothing would clear the count before it
  /// is reported as stalled, and be retried forever (Issue #1030).
  @visibleForTesting
  static const Duration quietStreamStableDuration = Duration(seconds: 60);

  /// How long a stream must last after its first live message before the
  /// reconnect count returns to 0.
  ///
  /// The message alone is not enough: a new stream may start with messages that
  /// were sent before it was opened, and the session WebSocket may drop while
  /// comments still arrive. In an active program either one would clear the
  /// count on every retry.
  static const Duration _liveStreamStableDuration = Duration(seconds: 5);

  static const Map<ConnectionStatus, Set<ConnectionStatus>>
  _allowedTransitions = <ConnectionStatus, Set<ConnectionStatus>>{
    ConnectionStatus.idle: <ConnectionStatus>{
      ConnectionStatus.connectingSessionWs,
    },
    ConnectionStatus.connectingSessionWs: <ConnectionStatus>{
      ConnectionStatus.resolvingEndpoints,
      // Integrated spec §6.2 extension: when session WS drops during
      // connect phase, move to reconnecting and retry.
      ConnectionStatus.reconnecting,
      ConnectionStatus.stopped,
      ConnectionStatus.ended,
      ConnectionStatus.failed,
    },
    ConnectionStatus.resolvingEndpoints: <ConnectionStatus>{
      ConnectionStatus.streamingNdgr,
      ConnectionStatus.streamingLegacy,
      // Integrated spec §6.2 extension: when session WS drops during
      // endpoint resolution, move to reconnecting and retry.
      ConnectionStatus.reconnecting,
      ConnectionStatus.stopped,
      ConnectionStatus.ended,
      ConnectionStatus.failed,
    },
    ConnectionStatus.streamingNdgr: <ConnectionStatus>{
      ConnectionStatus.reconnecting,
      ConnectionStatus.stopped,
      ConnectionStatus.ended,
      ConnectionStatus.failed,
    },
    ConnectionStatus.streamingLegacy: <ConnectionStatus>{
      ConnectionStatus.reconnecting,
      ConnectionStatus.stopped,
      ConnectionStatus.ended,
      ConnectionStatus.failed,
    },
    ConnectionStatus.reconnecting: <ConnectionStatus>{
      ConnectionStatus.connectingSessionWs,
      // Integrated spec §6.2(5): reconnecting may return directly to
      // streaming states when reusing the same endpoint.
      ConnectionStatus.streamingNdgr,
      ConnectionStatus.streamingLegacy,
      ConnectionStatus.stopped,
      ConnectionStatus.ended,
      ConnectionStatus.failed,
    },
    ConnectionStatus.stopped: <ConnectionStatus>{ConnectionStatus.idle},
    ConnectionStatus.ended: <ConnectionStatus>{ConnectionStatus.idle},
    ConnectionStatus.failed: <ConnectionStatus>{ConnectionStatus.idle},
  };

  static Future<void> _defaultDelayExecutor(Duration delay) {
    return Future<void>.delayed(delay);
  }

  static Duration _defaultJitterProvider(int _) {
    return Duration(milliseconds: _random.nextInt(1000));
  }

  final SessionWsClient? _sessionWsClient;
  final NdgrClient? _ndgrClient;
  final LegacyCommentClient? _legacyCommentClient;
  final int _maxReconnectAttempts;
  final int _legacySameUrlFailureThreshold;
  final int _ndgrSameUrlFailureThreshold;
  final DelayExecutor _delayExecutor;
  final JitterProvider _jitterProvider;

  StreamSubscription<SessionWsEvent>? _sessionEventSubscription;
  StreamSubscription<NdgrEvent>? _ndgrEventSubscription;
  StreamSubscription<LegacyCommentEvent>? _legacyEventSubscription;

  ConnectionStatus _status = ConnectionStatus.idle;
  int _reconnectCount = 0;
  int _firstConnectRetryCount = 0;
  int _legacyConsecutiveFailures = 0;

  /// Failures in a row of [_currentNdgrViewApiUri] (Issue #1038): connects
  /// that failed, and reconnected streams that dropped or stalled before they
  /// proved stable. At [_ndgrSameUrlFailureThreshold] the next attempt looks
  /// the URL up again. Separate from [_reconnectCount], which a new URL must
  /// not clear, or a program that never recovers would be retried forever.
  int _ndgrConsecutiveFailures = 0;

  /// Advances on every [startConnection], so that the async work of an
  /// earlier connection (endpoint resolution, a reconnect loop) can tell it
  /// has been replaced and stop without changing the new connection's
  /// state (Issue #1048).
  int _connectionGeneration = 0;

  /// Advances whenever the running connection attempt stops counting: another
  /// attempt starts, this one times out, the user stops, the broadcast ends,
  /// the connection fails, or the supervisor is disposed. One connection makes
  /// many attempts, so [_connectionGeneration] cannot tell a late one apart
  /// (Issue #1035).
  int _attemptGeneration = 0;

  /// The [_connectionGeneration] whose reconnect loop is running, or `null`.
  /// A loop left over from an earlier connection does not block the loop of
  /// the current one.
  int? _reconnectLoopGeneration;

  /// Whether the running reconnect loop replaces the session WebSocket, rather
  /// than only the comment stream. Meaningful while [_status] is
  /// [ConnectionStatus.reconnecting].
  bool _isReconnectingSessionWs = false;

  /// Whether the session WebSocket dropped while a loop that does not replace
  /// it was running. That loop cannot be interrupted, so the session WebSocket
  /// is reconnected once it ends (Issue #1036).
  bool _hasLostSessionWsDuringReconnect = false;

  DateTime? _lastReceivedAt;
  ConnectionErrorCode? _lastError;
  String? _lastErrorDetail;
  Uri? _currentNdgrViewApiUri;
  NdgrResumeCursor? _lastNdgrResumeCursor;
  Uri? _currentLegacyWsUrl;
  bool _hasStreamedSinceConnectionStart = false;

  /// Run while a reconnected stream has yet to prove stable; whichever fires
  /// first resets [_reconnectCount]. The live one starts at the first live
  /// message. Every status change cancels both, so they never outlive the
  /// stream they were started for.
  Timer? _quietStabilityTimer;
  Timer? _liveStabilityTimer;

  bool get _isStreaming =>
      _status == ConnectionStatus.streamingNdgr ||
      _status == ConnectionStatus.streamingLegacy;

  bool get _hasReconnectClients =>
      _sessionWsClient != null &&
      _ndgrClient != null &&
      _legacyCommentClient != null;

  ConnectionStatus get status => _status;

  /// Reconnect attempts since the connection was last stable. A successful
  /// reconnect alone does not clear it; see [quietStreamStableDuration] and
  /// [_liveStreamStableDuration].
  int get reconnectCount => _reconnectCount;

  /// Which retry of the first connection is running or being waited for, up
  /// to [maxFirstConnectRetries]; 0 when none is.
  int get firstConnectRetryCount => switch (_status) {
    ConnectionStatus.connectingSessionWs ||
    ConnectionStatus.resolvingEndpoints ||
    ConnectionStatus.reconnecting => _firstConnectRetryCount,
    _ => 0,
  };
  DateTime? get lastReceivedAt => _lastReceivedAt;
  ConnectionErrorCode? get lastError => _lastError;
  String? get lastErrorDetail => _lastErrorDetail;

  /// Whether this connection has reached a streaming state
  /// ([ConnectionStatus.streamingNdgr] / [ConnectionStatus.streamingLegacy])
  /// at least once since the latest [startConnection].
  ///
  /// Lets callers tell "the broadcast was already over when it was opened"
  /// (`false`) apart from "a broadcast being watched live ended while
  /// reconnecting" (`true`). Reconnects keep the value; only
  /// [startConnection] (including [retryConnectionFromTerminal]) resets it
  /// to `false` (Issue #1017).
  bool get hasStreamedSinceConnectionStart => _hasStreamedSinceConnectionStart;

  WifiIndicatorColor get wifiIndicatorColor => _status.usesGreenWifiIcon
      ? WifiIndicatorColor.green
      : WifiIndicatorColor.red;

  /// Whether the supervisor can start (or restart) a connection.
  ///
  /// True for resting states: [ConnectionStatus.idle],
  /// [ConnectionStatus.stopped], [ConnectionStatus.ended], and
  /// [ConnectionStatus.failed].
  ///
  /// For non-idle resting states, [startConnection] resets to
  /// [ConnectionStatus.idle] first and then transitions to
  /// [ConnectionStatus.connectingSessionWs].
  bool get canStartConnection =>
      _status == ConnectionStatus.idle ||
      _status == ConnectionStatus.stopped ||
      _status == ConnectionStatus.ended ||
      _status == ConnectionStatus.failed;

  bool get canRetryFromTerminal =>
      _status == ConnectionStatus.ended || _status == ConnectionStatus.failed;

  /// Whether reconnecting without the user asking is worth it: the connection
  /// failed, and the reason may be temporary (Issue #1039).
  bool get canReconnectAutomatically =>
      _status == ConnectionStatus.failed && (_lastError?.isRetryable ?? false);

  Future<CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  }) async {
    final SessionWsClient? client = _sessionWsClient;
    if (client == null) {
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'Session WebSocket client not available',
      );
    }
    // The session WebSocket is being connected, or will be right after the
    // comment stream. A post now would open its own connection and drop the
    // one being set up, or be dropped by it (Issue #1036). Every retry of the
    // first connection starts with the session WebSocket (Issue #1035).
    if (_status == ConnectionStatus.connectingSessionWs ||
        (_status == ConnectionStatus.reconnecting &&
            (!_hasStreamedSinceConnectionStart ||
                _isReconnectingSessionWs ||
                _hasLostSessionWsDuringReconnect))) {
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'Session WebSocket is being connected',
      );
    }
    return client.postComment(text: text, vpos: vpos, isAnonymous: isAnonymous);
  }

  Duration backoffDelayForAttempt(int attempt) {
    if (attempt <= 0) {
      throw ArgumentError.value(
        attempt,
        'attempt',
        'must be greater than zero',
      );
    }

    final int index = math.min(attempt - 1, _backoffSeconds.length - 1);
    final Duration base = Duration(seconds: _backoffSeconds[index]);
    final Duration jitter = _jitterProvider(attempt);
    return base + jitter;
  }

  bool startConnection() {
    if (!canStartConnection) {
      _logInvalidTransition(ConnectionStatus.connectingSessionWs);
      return false;
    }

    bool resetDuringPreStart = false;
    if (_status != ConnectionStatus.idle) {
      final bool resetToIdle = _transitionTo(
        ConnectionStatus.idle,
        resetDiagnostics: true,
        notify: false,
      );
      if (!resetToIdle) {
        return false;
      }
      resetDuringPreStart = true;
    }

    final bool started = _transitionTo(
      ConnectionStatus.connectingSessionWs,
      resetDiagnostics: !resetDuringPreStart,
    );
    if (!started) {
      return false;
    }

    _connectionGeneration += 1;
    if (_hasReconnectClients) {
      unawaited(
        _connectForFirstTime(
          _connectionGeneration,
          _resolveEndpointsAndConnect,
        ),
      );
    }

    return true;
  }

  /// Retries from a terminal state ([ConnectionStatus.ended] or
  /// [ConnectionStatus.failed]).
  ///
  /// This validates terminal-state usage and delegates to
  /// [startConnection].
  bool retryConnectionFromTerminal() {
    if (!canRetryFromTerminal) {
      _logInvalidTransition(ConnectionStatus.connectingSessionWs);
      return false;
    }
    return startConnection();
  }

  bool onSessionWsConnected() {
    return _transitionTo(ConnectionStatus.resolvingEndpoints);
  }

  bool onNdgrEndpointResolved() {
    return _transitionTo(ConnectionStatus.streamingNdgr);
  }

  bool onLegacyEndpointResolved() {
    return _transitionTo(ConnectionStatus.streamingLegacy);
  }

  bool onStreamDisconnected(ConnectionErrorCode errorCode) {
    return _transitionTo(
      ConnectionStatus.reconnecting,
      errorCode: errorCode,
      incrementReconnectCount: true,
    );
  }

  bool reconnectViaSessionWs() {
    return _transitionTo(ConnectionStatus.connectingSessionWs);
  }

  bool reconnectToNdgrStream() {
    return _transitionTo(ConnectionStatus.streamingNdgr);
  }

  bool reconnectToLegacyStream() {
    return _transitionTo(ConnectionStatus.streamingLegacy);
  }

  Future<bool> onSessionWsDisconnected() {
    if (!_hasReconnectClients) {
      return Future<bool>.value(
        onStreamDisconnected(ConnectionErrorCode.sessionWsConnectFailed),
      );
    }

    return _attemptReconnect(
      errorCode: ConnectionErrorCode.sessionWsConnectFailed,
      reconnectOperation: _reconnectViaSessionWsOperation,
      isSessionWsReconnect: true,
    );
  }

  Future<bool> onNdgrStreamStalled({NdgrResumeCursor? resumeCursor}) {
    if (resumeCursor != null) {
      _lastNdgrResumeCursor = resumeCursor;
    }
    final bool droppedBeforeStable = _quietStabilityTimer != null;
    if (droppedBeforeStable) {
      _ndgrConsecutiveFailures += 1;
    }

    if (!_hasReconnectClients) {
      return Future<bool>.value(
        onStreamDisconnected(ConnectionErrorCode.ndgrStreamFailed),
      );
    }

    return _attemptReconnect(
      errorCode: ConnectionErrorCode.ndgrStreamFailed,
      reconnectOperation: _reconnectToNdgrStreamOperation,
    );
  }

  Future<bool> onLegacyWsDisconnected() {
    if (!_hasReconnectClients) {
      return Future<bool>.value(
        onStreamDisconnected(ConnectionErrorCode.legacyWsFailed),
      );
    }

    return _attemptReconnect(
      errorCode: ConnectionErrorCode.legacyWsFailed,
      reconnectOperation: _reconnectLegacyWithFallbackOperation,
    );
  }

  bool stopByUser() {
    final bool transitioned = _transitionTo(
      ConnectionStatus.stopped,
      errorCode: ConnectionErrorCode.userStopped,
    );
    if (!transitioned) {
      return false;
    }

    if (_hasReconnectClients) {
      unawaited(_disconnectAllClients());
    }
    return true;
  }

  bool endBroadcast({String? errorDetail}) {
    final bool transitioned = _transitionTo(
      ConnectionStatus.ended,
      errorCode: ConnectionErrorCode.broadcastEnded,
      errorDetail: errorDetail,
    );
    if (!transitioned) {
      return false;
    }

    if (_hasReconnectClients) {
      unawaited(_disconnectAllClients());
    }
    return true;
  }

  bool fail(ConnectionErrorCode errorCode, {String? errorDetail}) {
    return _transitionTo(
      ConnectionStatus.failed,
      errorCode: errorCode,
      errorDetail: errorDetail,
    );
  }

  bool resetToIdle() {
    return _transitionTo(ConnectionStatus.idle);
  }

  /// Updates [lastReceivedAt] to [timestamp] (or now when omitted).
  ///
  /// Pass `notify: false` from a hot path that already triggers a
  /// downstream rebuild (e.g. per-message ingestion where
  /// `TimelineStore` / `StatisticsStore` already notify), to avoid
  /// firing one wakelock-touching `_handleConnectionChanged` per
  /// comment.
  void recordReceivedAt({DateTime? timestamp, bool notify = true}) {
    _lastReceivedAt = timestamp ?? DateTime.now();
    if (notify) {
      notifyListeners();
    }
  }

  void recordError(ConnectionErrorCode errorCode, {String? errorDetail}) {
    _lastError = errorCode;
    _lastErrorDetail = _normalizeErrorDetail(errorDetail);
    notifyListeners();
  }

  @override
  void dispose() {
    _attemptGeneration += 1;
    _cancelStabilityTimers();
    unawaited(_sessionEventSubscription?.cancel());
    unawaited(_ndgrEventSubscription?.cancel());
    unawaited(_legacyEventSubscription?.cancel());
    super.dispose();
  }

  /// Runs [operation] as one attempt of a connection that has not streamed
  /// yet.
  Future<void> _connectForFirstTime(
    int generation,
    Future<void> Function(int generation) operation,
  ) async {
    try {
      await _runAttempt(operation);
    } on _SupersededConnection {
      return;
    } on _ConnectionFailure catch (failure) {
      await _onFirstConnectFailed(generation, failure);
    } catch (_) {
      await _onFirstConnectFailed(
        generation,
        const _ConnectionFailure(ConnectionErrorCode.sessionWsConnectFailed),
      );
    }
  }

  /// Waits and tries again when the failure may be temporary. Otherwise, or
  /// after [maxFirstConnectRetries], ends the connection with its reason.
  Future<void> _onFirstConnectFailed(
    int generation,
    _ConnectionFailure failure,
  ) async {
    if (!_isCurrentConnection(generation)) {
      return;
    }
    if (failure.errorCode == ConnectionErrorCode.broadcastEnded) {
      endBroadcast(errorDetail: failure.errorDetail);
      return;
    }
    if (!failure.errorCode.isRetryable ||
        _firstConnectRetryCount >= maxFirstConnectRetries) {
      fail(failure.errorCode, errorDetail: failure.errorDetail);
      return;
    }

    // Read before the listeners run, because one of them may stop.
    final int attempt = _attemptGeneration;
    _firstConnectRetryCount += 1;
    final bool toReconnecting = _transitionTo(
      ConnectionStatus.reconnecting,
      errorCode: failure.errorCode,
      errorDetail: failure.errorDetail,
    );
    if (!toReconnecting) {
      return;
    }

    await _delayExecutor(backoffDelayForAttempt(_firstConnectRetryCount));
    if (attempt != _attemptGeneration) {
      return;
    }
    await _connectForFirstTime(generation, _reconnectViaSessionWsOperation);
  }

  /// Handles a session WebSocket that dropped before the first stream opened.
  void _onSessionWsLostDuringFirstConnect() {
    // Before the endpoints are known the attempt itself fails, with a more
    // exact reason. During the wait for a retry there is nothing to give up.
    if (_status != ConnectionStatus.resolvingEndpoints) {
      return;
    }
    _attemptGeneration += 1;
    unawaited(_disconnectAllClients());
    unawaited(
      _onFirstConnectFailed(
        _connectionGeneration,
        const _ConnectionFailure(ConnectionErrorCode.sessionWsConnectFailed),
      ),
    );
  }

  void _onSessionWsEvent(SessionWsEvent event) {
    switch (event.type) {
      case SessionWsEventType.disconnected:
        if (_status == ConnectionStatus.idle ||
            _status == ConnectionStatus.stopped ||
            _status == ConnectionStatus.ended ||
            _status == ConnectionStatus.failed) {
          return;
        }
        if (!_hasStreamedSinceConnectionStart) {
          _onSessionWsLostDuringFirstConnect();
          return;
        }
        if (_reconnectLoopGeneration == _connectionGeneration &&
            !_isReconnectingSessionWs) {
          _hasLostSessionWsDuringReconnect = true;
          return;
        }
        unawaited(onSessionWsDisconnected());
        break;
      case SessionWsEventType.broadcastEnded:
        endBroadcast();
        break;
      case SessionWsEventType.unknownDisconnectReason:
        _failForUnknownDisconnectReason();
        break;
    }
  }

  /// Ends the connection without reconnecting, because the reason may be that
  /// the same account started to watch on another device: reconnecting would
  /// drop that one, and it would drop this one again (Issue #1037).
  void _failForUnknownDisconnectReason({String? errorDetail}) {
    final bool transitioned = fail(
      ConnectionErrorCode.unknownDisconnectReason,
      errorDetail: errorDetail,
    );
    if (transitioned) {
      unawaited(_disconnectAllClients());
    }
  }

  void _onNdgrEvent(NdgrEvent event) {
    if (_status != ConnectionStatus.streamingNdgr) {
      return;
    }

    switch (event.type) {
      case NdgrEventType.disconnected:
      case NdgrEventType.stalled:
        unawaited(onNdgrStreamStalled(resumeCursor: event.resumeCursor));
        break;
      case NdgrEventType.broadcastEnded:
        endBroadcast();
        break;
      case NdgrEventType.liveMessageReceived:
        _onLiveMessageReceived();
        break;
    }
  }

  void _onLegacyEvent(LegacyCommentEvent event) {
    if (_status != ConnectionStatus.streamingLegacy) {
      return;
    }

    switch (event.type) {
      case LegacyCommentEventType.disconnected:
        unawaited(onLegacyWsDisconnected());
        break;
      case LegacyCommentEventType.liveMessageReceived:
        _onLiveMessageReceived();
        break;
    }
  }

  void _onLiveMessageReceived() {
    final bool isWaitingForStability = _quietStabilityTimer != null;
    if (!isWaitingForStability || _liveStabilityTimer != null) {
      return;
    }
    _liveStabilityTimer = Timer(_liveStreamStableDuration, _onStreamStable);
  }

  void _onStreamStable() {
    _cancelStabilityTimers();
    _reconnectCount = 0;
    _ndgrConsecutiveFailures = 0;
    notifyListeners();
  }

  void _cancelStabilityTimers() {
    _quietStabilityTimer?.cancel();
    _quietStabilityTimer = null;
    _liveStabilityTimer?.cancel();
    _liveStabilityTimer = null;
  }

  /// Starts watching a stream that a reconnect has just opened, and stops
  /// watching the one that [_status] has moved away from.
  ///
  /// Without clients the caller drives the status by hand, and there is no
  /// stream to watch.
  void _updateStabilityTimersForStatus() {
    _cancelStabilityTimers();

    if (_isStreaming && _hasReconnectClients && _reconnectCount > 0) {
      _quietStabilityTimer = Timer(quietStreamStableDuration, _onStreamStable);
    }
  }

  /// [afterNdgrFailures] is for the lookup that takes the place of a plain
  /// NDGR reconnect. When it returns the URL in use, the stream goes on from
  /// the last received position. With another URL the position is dropped, and
  /// the past comments fetched on connect fill the gap.
  Future<void> _resolveEndpointsAndConnect(
    int generation, {
    bool afterNdgrFailures = false,
  }) async {
    if (!_hasReconnectClients) {
      throw const _ConnectionFailure(ConnectionErrorCode.endpointResolveFailed);
    }

    final SessionWsClient sessionWsClient = _sessionWsClient!;
    SessionEndpoints endpoints;
    try {
      endpoints = await sessionWsClient.connectAndResolveEndpoints();
    } on SessionWsConnectException catch (error) {
      _throwIfSuperseded(generation);
      throw _ConnectionFailure(
        _mapSessionWsConnectFailure(error.kind),
        errorDetail: error.cause?.toString(),
      );
    } catch (_) {
      _throwIfSuperseded(generation);
      throw const _ConnectionFailure(
        ConnectionErrorCode.sessionWsConnectFailed,
      );
    }
    // The endpoints belong to the program of [generation]; a newer
    // connection may be for another program (Issue #1048).
    _throwIfSuperseded(generation);

    final bool toResolving = _transitionTo(ConnectionStatus.resolvingEndpoints);
    if (!toResolving) {
      throw const _ConnectionFailure(ConnectionErrorCode.endpointResolveFailed);
    }

    if (endpoints.ndgrViewApiUri != null) {
      final bool keepCursor =
          afterNdgrFailures &&
          endpoints.ndgrViewApiUri == _currentNdgrViewApiUri;
      if (!keepCursor) {
        _lastNdgrResumeCursor = null;
      }
      _currentNdgrViewApiUri = endpoints.ndgrViewApiUri;
      _ndgrConsecutiveFailures = 0;
      _currentLegacyWsUrl = null;
      await _connectNdgr(
        endpoints.ndgrViewApiUri!,
        generation: generation,
        resumeCursor: _lastNdgrResumeCursor,
      );
      return;
    }

    if (endpoints.legacyWsUrl != null) {
      _currentLegacyWsUrl = endpoints.legacyWsUrl;
      _currentNdgrViewApiUri = null;
      _lastNdgrResumeCursor = null;
      await _connectLegacy(endpoints.legacyWsUrl!, generation: generation);
      return;
    }

    throw const _ConnectionFailure(ConnectionErrorCode.endpointResolveFailed);
  }

  ConnectionErrorCode _mapSessionWsConnectFailure(
    SessionWsConnectFailureKind kind,
  ) {
    switch (kind) {
      case SessionWsConnectFailureKind.connectFailed:
        return ConnectionErrorCode.sessionWsConnectFailed;
      case SessionWsConnectFailureKind.endpointResolveTimeout:
        return ConnectionErrorCode.sessionWsTimeout;
      case SessionWsConnectFailureKind.endpointParseFailed:
        return ConnectionErrorCode.endpointResolveFailed;
      case SessionWsConnectFailureKind.broadcastEnded:
        return ConnectionErrorCode.broadcastEnded;
      case SessionWsConnectFailureKind.programNotFound:
        return ConnectionErrorCode.programNotFound;
      case SessionWsConnectFailureKind.loginRequired:
        return ConnectionErrorCode.loginRequired;
      case SessionWsConnectFailureKind.notWatchable:
        return ConnectionErrorCode.notWatchable;
      case SessionWsConnectFailureKind.unknownDisconnectReason:
        return ConnectionErrorCode.unknownDisconnectReason;
    }
  }

  Future<void> _connectNdgr(
    Uri viewApiUri, {
    required int generation,
    NdgrResumeCursor? resumeCursor,
  }) async {
    final NdgrClient ndgrClient = _ndgrClient!;

    try {
      await ndgrClient.connect(viewApiUri, resumeCursor: resumeCursor);
    } catch (_) {
      _throwIfSuperseded(generation);
      _ndgrConsecutiveFailures += 1;
      throw const _ConnectionFailure(ConnectionErrorCode.ndgrStreamFailed);
    }
    _throwIfSuperseded(generation);

    final bool transitioned = _transitionTo(ConnectionStatus.streamingNdgr);
    if (!transitioned) {
      throw const _ConnectionFailure(ConnectionErrorCode.ndgrStreamFailed);
    }
    _legacyConsecutiveFailures = 0;
  }

  Future<void> _connectLegacy(Uri wsUrl, {required int generation}) async {
    final LegacyCommentClient legacyCommentClient = _legacyCommentClient!;

    try {
      await legacyCommentClient.connect(wsUrl);
    } catch (_) {
      _throwIfSuperseded(generation);
      throw const _ConnectionFailure(ConnectionErrorCode.legacyWsFailed);
    }
    _throwIfSuperseded(generation);

    final bool transitioned = _transitionTo(ConnectionStatus.streamingLegacy);
    if (!transitioned) {
      throw const _ConnectionFailure(ConnectionErrorCode.legacyWsFailed);
    }
    _legacyConsecutiveFailures = 0;
  }

  Future<void> _reconnectViaSessionWsOperation(
    int generation, {
    bool afterNdgrFailures = false,
  }) async {
    await _disconnectAllClients();
    _throwIfSuperseded(generation);
    _hasLostSessionWsDuringReconnect = false;

    final bool toConnecting = _transitionTo(
      ConnectionStatus.connectingSessionWs,
    );
    if (!toConnecting) {
      throw const _ConnectionFailure(
        ConnectionErrorCode.sessionWsConnectFailed,
      );
    }

    await _resolveEndpointsAndConnect(
      generation,
      afterNdgrFailures: afterNdgrFailures,
    );
  }

  Future<void> _reconnectToNdgrStreamOperation(int generation) async {
    final Uri? viewApiUri = _currentNdgrViewApiUri;
    // The URL is null when an earlier lookup of this loop switched the program
    // to the legacy WebSocket and that connect failed.
    if (viewApiUri == null ||
        _ndgrConsecutiveFailures >= _ndgrSameUrlFailureThreshold) {
      await _reconnectViaSessionWsOperation(
        generation,
        afterNdgrFailures: true,
      );
      return;
    }

    await _safeDisconnect(_ndgrClient!.disconnect, 'ndgr stream');
    _throwIfSuperseded(generation);

    await _connectNdgr(
      viewApiUri,
      generation: generation,
      resumeCursor: _lastNdgrResumeCursor,
    );
  }

  Future<void> _reconnectLegacyWithFallbackOperation(int generation) async {
    final Uri? legacyWsUrl = _currentLegacyWsUrl;
    if (legacyWsUrl == null) {
      throw const _ConnectionFailure(ConnectionErrorCode.endpointResolveFailed);
    }

    if (_legacyConsecutiveFailures >= _legacySameUrlFailureThreshold) {
      _legacyConsecutiveFailures = 0;
      await _reconnectViaSessionWsOperation(generation);
      return;
    }

    final LegacyCommentClient legacyCommentClient = _legacyCommentClient!;
    await _safeDisconnect(legacyCommentClient.disconnect, 'legacy stream');
    _throwIfSuperseded(generation);

    try {
      await _connectLegacy(legacyWsUrl, generation: generation);
    } on _ConnectionFailure {
      _legacyConsecutiveFailures += 1;
      rethrow;
    }
  }

  Future<bool> _attemptReconnect({
    required ConnectionErrorCode errorCode,
    required Future<void> Function(int generation) reconnectOperation,
    bool isSessionWsReconnect = false,
  }) async {
    final int generation = _connectionGeneration;
    if (_shouldSuppressReconnect()) {
      return false;
    }

    if (_reconnectLoopGeneration == generation) {
      return false;
    }

    final bool toReconnecting = _status == ConnectionStatus.reconnecting
        ? true
        : _transitionTo(
            ConnectionStatus.reconnecting,
            errorCode: errorCode,
            errorDetail: _lastErrorDetail,
          );
    if (!toReconnecting) {
      return false;
    }

    _reconnectLoopGeneration = generation;
    _isReconnectingSessionWs = isSessionWsReconnect;
    _hasLostSessionWsDuringReconnect = false;

    try {
      while (_isCurrentConnection(generation) && !_shouldSuppressReconnect()) {
        if (_reconnectCount >= _maxReconnectAttempts) {
          fail(errorCode);
          // When only the session WebSocket was dropping, the comment stream
          // is still open and would go on delivering messages after FAILED.
          unawaited(_safeDisconnect(_ndgrClient!.disconnect, 'ndgr stream'));
          unawaited(
            _safeDisconnect(_legacyCommentClient!.disconnect, 'legacy stream'),
          );
          return false;
        }

        _reconnectCount += 1;
        _lastError = errorCode;
        _lastErrorDetail = null;
        notifyListeners();

        await _delayExecutor(backoffDelayForAttempt(_reconnectCount));
        if (!_isCurrentConnection(generation) || _shouldSuppressReconnect()) {
          return false;
        }

        try {
          await _runAttempt(reconnectOperation);
          return true;
        } on _SupersededConnection {
          return false;
        } on _ConnectionFailure catch (failure) {
          if (failure.errorCode == ConnectionErrorCode.broadcastEnded) {
            endBroadcast(errorDetail: failure.errorDetail);
            return false;
          }
          if (failure.errorCode ==
              ConnectionErrorCode.unknownDisconnectReason) {
            _failForUnknownDisconnectReason(errorDetail: failure.errorDetail);
            return false;
          }
          _lastError = failure.errorCode;
          _lastErrorDetail = _normalizeErrorDetail(failure.errorDetail);
          if (_status != ConnectionStatus.reconnecting) {
            _transitionTo(
              ConnectionStatus.reconnecting,
              errorCode: failure.errorCode,
              errorDetail: failure.errorDetail,
            );
          }
          notifyListeners();
        } catch (_) {
          if (!_isCurrentConnection(generation)) {
            return false;
          }
          _lastError = errorCode;
          _lastErrorDetail = null;
          if (_status != ConnectionStatus.reconnecting) {
            _transitionTo(
              ConnectionStatus.reconnecting,
              errorCode: errorCode,
              errorDetail: null,
            );
          }
          notifyListeners();
        }
      }

      return false;
    } finally {
      if (_reconnectLoopGeneration == generation) {
        _reconnectLoopGeneration = null;
        if (_hasLostSessionWsDuringReconnect && _isStreaming) {
          unawaited(onSessionWsDisconnected());
        }
      }
    }
  }

  /// Runs one connection attempt and gives it up after
  /// [ConnectionAttemptTimeBudget.overall].
  ///
  /// `Future.timeout` does not stop [operation]. Advancing
  /// [_attemptGeneration] makes its late result count as superseded, and
  /// closing the clients ends what it left open.
  Future<void> _runAttempt(Future<void> Function(int generation) operation) {
    final int attempt = _attemptGeneration += 1;
    return operation(attempt).timeout(
      ConnectionAttemptTimeBudget.overall,
      onTimeout: () {
        _throwIfSuperseded(attempt);
        _attemptGeneration += 1;
        unawaited(_disconnectAllClients());
        throw _ConnectionFailure(_attemptTimeoutErrorCode);
      },
    );
  }

  /// Names the step that [_status] says the attempt was stuck in.
  ConnectionErrorCode get _attemptTimeoutErrorCode {
    if (_status == ConnectionStatus.connectingSessionWs) {
      return ConnectionErrorCode.sessionWsTimeout;
    }
    return _currentLegacyWsUrl == null
        ? ConnectionErrorCode.ndgrStreamFailed
        : ConnectionErrorCode.legacyWsFailed;
  }

  Future<void> _disconnectAllClients() async {
    if (!_hasReconnectClients) {
      return;
    }

    await Future.wait<void>(<Future<void>>[
      _safeDisconnect(_sessionWsClient!.disconnect, 'session ws'),
      _safeDisconnect(_ndgrClient!.disconnect, 'ndgr stream'),
      _safeDisconnect(_legacyCommentClient!.disconnect, 'legacy stream'),
    ]);
  }

  Future<void> _safeDisconnect(
    Future<void> Function() disconnect,
    String clientName,
  ) async {
    try {
      await disconnect();
    } catch (error, stackTrace) {
      developer.log(
        'Failed to disconnect $clientName during reconnect: $error',
        name: 'ConnectionSupervisor',
        stackTrace: stackTrace,
      );
    }
  }

  bool _isCurrentConnection(int generation) =>
      generation == _connectionGeneration;

  /// Stops the work of an attempt that no longer counts. [generation] is the
  /// [_attemptGeneration] it was started with.
  void _throwIfSuperseded(int generation) {
    if (generation != _attemptGeneration) {
      throw const _SupersededConnection();
    }
  }

  bool _shouldSuppressReconnect() =>
      _status == ConnectionStatus.stopped ||
      _status == ConnectionStatus.ended ||
      _status == ConnectionStatus.failed;

  bool _transitionTo(
    ConnectionStatus next, {
    ConnectionErrorCode? errorCode,
    String? errorDetail,
    bool incrementReconnectCount = false,
    bool resetDiagnostics = false,
    bool notify = true,
  }) {
    final Set<ConnectionStatus> allowed =
        _allowedTransitions[_status] ?? const <ConnectionStatus>{};
    if (!allowed.contains(next)) {
      _logInvalidTransition(next);
      return false;
    }

    if (resetDiagnostics) {
      _reconnectCount = 0;
      _firstConnectRetryCount = 0;
      _legacyConsecutiveFailures = 0;
      _ndgrConsecutiveFailures = 0;
      _lastReceivedAt = null;
      _lastError = null;
      _lastErrorDetail = null;
      _lastNdgrResumeCursor = null;
      _currentNdgrViewApiUri = null;
      _currentLegacyWsUrl = null;
      _hasStreamedSinceConnectionStart = false;
    }

    if (next == ConnectionStatus.streamingNdgr ||
        next == ConnectionStatus.streamingLegacy) {
      _hasStreamedSinceConnectionStart = true;
      _firstConnectRetryCount = 0;
    }

    // Before the listeners run, because one of them may start a new attempt.
    if (next == ConnectionStatus.stopped ||
        next == ConnectionStatus.ended ||
        next == ConnectionStatus.failed) {
      _attemptGeneration += 1;
    }

    if (incrementReconnectCount) {
      _reconnectCount += 1;
    }

    if (errorCode != null) {
      _lastError = errorCode;
      _lastErrorDetail = _normalizeErrorDetail(errorDetail);
    }

    final ConnectionStatus previous = _status;
    _status = next;
    // Before the listeners run, so that a change one of them makes is logged
    // after this one.
    _logTransition(previous, errorCode);
    _updateStabilityTimersForStatus();
    if (notify) {
      notifyListeners();
    }
    return true;
  }

  /// URLs are stored without their query, fragment and user info.
  static String? _normalizeErrorDetail(String? errorDetail) {
    if (errorDetail == null) {
      return null;
    }
    return SessionWsLogSanitizer.sanitizeText(errorDetail);
  }

  /// The error detail is left out: it can hold the text of an exception.
  void _logTransition(ConnectionStatus previous, ConnectionErrorCode? error) {
    appDebugLogLazy(
      () =>
          '[ConnectionSupervisor] status: ${previous.code} -> ${_status.code} '
          '(reconnects=$_reconnectCount, '
          'firstConnectRetries=$_firstConnectRetryCount'
          '${error == null ? '' : ', error=${error.code}'})',
    );
  }

  void _logInvalidTransition(ConnectionStatus next) {
    developer.log(
      'Ignoring invalid transition: ${_status.code} -> ${next.code}',
      name: 'ConnectionSupervisor',
    );
  }
}

class _ConnectionFailure implements Exception {
  const _ConnectionFailure(this.errorCode, {this.errorDetail});

  final ConnectionErrorCode errorCode;
  final String? errorDetail;
}

/// Thrown inside the supervisor when the attempt that started the work has
/// been replaced, timed out or stopped; the work then ends without changing
/// state.
class _SupersededConnection implements Exception {
  const _SupersededConnection();
}
