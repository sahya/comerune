import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../app_logging.dart';
import '../models/comment_post_result.dart';

enum SessionWsEventType {
  connected,
  disconnected,
  ndgrEndpointResolved,
  legacyEndpointResolved,
  broadcastEnded,
  failed,
  error,
  debugLog,
}

enum SessionWsErrorCode {
  connectFailed,
  endpointResolveFailed,
  keepaliveResponseFailed,
  unknownBroadcastEndEvent,
}

enum SessionWsFailurePhase {
  openingSocket,
  sendingStartWatching,
  waitingEndpoint,
  handlingIncoming,
  keepalive,
}

enum SessionWsStartWatchingMode { full, minimal, commentOnly }

class SessionWsErrorDetail {
  const SessionWsErrorDetail({
    required this.code,
    required this.phase,
    required this.lv,
    required this.startWatchingMode,
    required this.occurredAt,
    this.message,
    this.endpoint,
    this.cause,
  });

  final SessionWsErrorCode code;
  final SessionWsFailurePhase phase;
  final String lv;
  final SessionWsStartWatchingMode startWatchingMode;
  final DateTime occurredAt;
  final String? message;
  final Uri? endpoint;
  final Object? cause;

  @override
  String toString() {
    // endpoint / cause can carry the full WebSocket URL, including tokens in
    // its query string, so every field is passed through the log sanitizer.
    final String endpointText = endpoint == null
        ? '-'
        : SessionWsLogSanitizer.sanitizeText(endpoint.toString());
    final String messageText = SessionWsLogSanitizer.sanitizeText(
      message ?? '-',
    ).replaceAll('\n', ' ');
    final String causeText = SessionWsLogSanitizer.sanitizeText(
      cause?.toString() ?? '-',
    ).replaceAll('\n', ' ');
    return 'code=${code.name}; phase=${phase.name}; lv=$lv; '
        'mode=${startWatchingMode.name}; endpoint=$endpointText; '
        'message=$messageText; cause=$causeText';
  }
}

class SessionWsEvent {
  const SessionWsEvent({
    required this.type,
    this.ndgrViewUri,
    this.legacyWebSocketUrl,
    this.errorCode,
    this.error,
    this.errorDetail,
    this.stackTrace,
    this.debugMessage,
  });

  final SessionWsEventType type;
  final String? ndgrViewUri;
  final String? legacyWebSocketUrl;
  final SessionWsErrorCode? errorCode;
  final Object? error;
  final SessionWsErrorDetail? errorDetail;
  final StackTrace? stackTrace;
  final String? debugMessage;
}

class SessionEndpointResolution {
  const SessionEndpointResolution({this.ndgrViewUri, this.legacyWebSocketUrl});

  final String? ndgrViewUri;
  final String? legacyWebSocketUrl;

  String? get preferredEndpoint => ndgrViewUri ?? legacyWebSocketUrl;
}

abstract class SessionWsChannel {
  Stream<dynamic> get stream;
  StreamSink<dynamic> get sink;
  Future<void> close([int? code, String? reason]);
}

typedef SessionWsChannelFactory = FutureOr<SessionWsChannel> Function(
  Uri uri,
  Map<String, String> headers,
);

class WebSocketSessionWsChannel implements SessionWsChannel {
  WebSocketSessionWsChannel(this._inner);

  final WebSocketChannel _inner;

  @override
  Stream<dynamic> get stream => _inner.stream;

  @override
  StreamSink<dynamic> get sink => _inner.sink;

  @override
  Future<void> close([int? code, String? reason]) async {
    await _inner.sink.close(code, reason);
  }
}

class SessionWsClient {
  static const String defaultAndroidUserAgent =
      'Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome Mobile Safari/537.36';

  SessionWsClient({
    required this.lv,
    Uri? webSocketUri,
    SessionWsChannelFactory? channelFactory,
    Duration endpointFallbackDelay = const Duration(milliseconds: 300),
    Duration endpointResolveTimeout = defaultEndpointResolveTimeout,
    Map<String, Map<String, Object>>? keepaliveResponses,
    SessionWsStartWatchingMode startWatchingMode =
        SessionWsStartWatchingMode.full,
    Map<String, String>? connectHeaders,
    String userAgent = defaultAndroidUserAgent,
    Duration pingTimeout = defaultPingTimeout,
    Duration connectTimeout = defaultConnectTimeout,
    Duration postCommentTimeout = defaultPostCommentTimeout,
    bool disconnectOnPostTimeout = false,
  }) : _webSocketUriOverride = webSocketUri,
       _channelFactory =
           channelFactory ?? channelFactoryWithConnectTimeout(connectTimeout),
       _pingTimeout = pingTimeout,
       _postCommentTimeout = postCommentTimeout,
       _disconnectOnPostTimeout = disconnectOnPostTimeout,
       _endpointFallbackDelay = endpointFallbackDelay,
       _endpointResolveTimeout = endpointResolveTimeout,
       _startWatchingMode = startWatchingMode,
       _connectHeaders = _buildConnectHeaders(
         connectHeaders: connectHeaders,
         userAgent: userAgent,
       ),
       _keepaliveResponses = keepaliveResponses == null
           ? const <String, Map<String, Object>>{
               'servertime': <String, Object>{'type': 'pong'},
               'ping': <String, Object>{'type': 'pong'},
             }
           : keepaliveResponses.map<String, Map<String, Object>>(
               (String key, Map<String, Object> value) =>
                   MapEntry<String, Map<String, Object>>(
                     key.toLowerCase(),
                     value,
                   ),
             );

  /// Upper bound for opening the WebSocket (TCP + TLS + HTTP upgrade) with
  /// the default channel factory. Part of the comment-post time budget
  /// (Issue #1029).
  static const Duration defaultConnectTimeout = Duration(seconds: 10);

  /// How long to wait for the endpoint after `startWatching`.
  static const Duration defaultEndpointResolveTimeout = Duration(seconds: 5);

  /// How long [postComment] waits for `postCommentResult`.
  static const Duration defaultPostCommentTimeout = Duration(seconds: 10);

  /// How long the connection may go without a `ping` before it counts as dead.
  /// The server sends one every 30 seconds in both the full and the
  /// comment-only mode, so this allows for two missing ones (Issue #1036).
  static const Duration defaultPingTimeout = Duration(seconds: 75);

  final String lv;
  final Uri? _webSocketUriOverride;
  final SessionWsChannelFactory _channelFactory;
  final Duration _pingTimeout;
  final Duration _postCommentTimeout;

  /// When true, a [postComment] timeout is treated as a dead connection and
  /// the client disconnects, so the caller re-opens a fresh WebSocket on the
  /// next post. Only the comment-only connection opts in; the fallback
  /// (full-mode) connection is shared with endpoint resolution and seat
  /// keeping, so a single slow post must not tear it down (Issue #1029).
  final bool _disconnectOnPostTimeout;
  final Duration _endpointFallbackDelay;
  final Duration _endpointResolveTimeout;
  final SessionWsStartWatchingMode _startWatchingMode;
  final Map<String, String> _connectHeaders;
  final Map<String, Map<String, Object>> _keepaliveResponses;

  final StreamController<SessionWsEvent> _eventsController =
      StreamController<SessionWsEvent>.broadcast();

  SessionWsChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _legacyFallbackTimer;
  Timer? _endpointResolveTimer;
  Timer? _keepSeatTimer;
  Timer? _pingTimeoutTimer;
  String? _ndgrViewUri;
  String? _legacyWebSocketUrl;
  int? _keepSeatIntervalSec;
  bool _hasEmittedNdgrEndpoint = false;
  bool _hasEmittedLegacyEndpoint = false;
  bool _isConnected = false;
  bool _isClosing = false;
  bool _isDisposed = false;

  /// Incremented by every [disconnect]. A [connect] whose channel arrives
  /// after the generation changed was cancelled and must not take effect.
  int _connectGeneration = 0;
  Uri? _sessionWsUri;
  Completer<CommentPostResult>? _postCommentCompleter;

  Stream<SessionWsEvent> get events => _eventsController.stream;
  bool get isConnected => _isConnected;
  bool get isDisposed => _isDisposed;

  /// The URL given at creation, or `null` for the default one that has only
  /// the program ID. It can hold a token: never log it.
  Uri? get webSocketUri => _webSocketUriOverride;
  SessionWsStartWatchingMode get startWatchingMode => _startWatchingMode;
  Map<String, String> get connectHeaders =>
      Map<String, String>.unmodifiable(_connectHeaders);

  Future<void> connect() async {
    if (_isDisposed) {
      throw StateError('SessionWsClient is already disposed');
    }
    if (_isConnected || _isClosing) {
      return;
    }
    _resetEndpointResolutionState();

    final Uri uri =
        _webSocketUriOverride ??
        Uri.parse('wss://a.live2.nicovideo.jp/wsapi/v2/watch/$lv');
    _sessionWsUri = uri;
    appDebugLogLazy(
      () =>
          '[SessionWsClient] connect: ${uri.host}${uri.path} '
          '(mode=${_startWatchingMode.name}, '
          'override=${_webSocketUriOverride != null})',
    );

    final int generation = _connectGeneration;
    try {
      final SessionWsChannel channel = await _channelFactory(
        uri,
        _connectHeaders,
      );
      if (_isConnectCancelled(generation)) {
        // disconnect()/dispose() ran while the channel was being opened.
        // Close the late channel instead of reviving a discarded client.
        appDebugLog('[SessionWsClient] connect: cancelled, closing channel');
        unawaited(channel.close().catchError((Object _) {}));
        return;
      }
      appDebugLog('[SessionWsClient] connect: channel ready');
      _channel = channel;
      _subscription = channel.stream.listen(
        _handleIncoming,
        onError: (Object error, StackTrace stackTrace) {
          final SessionWsErrorDetail detail = _buildErrorDetail(
            code: SessionWsErrorCode.connectFailed,
            phase: SessionWsFailurePhase.handlingIncoming,
            message: 'Session WS stream emitted an error',
            cause: error,
          );
          _emit(
            SessionWsEvent(
              type: SessionWsEventType.error,
              errorCode: SessionWsErrorCode.connectFailed,
              error: error,
              errorDetail: detail,
              stackTrace: stackTrace,
            ),
          );
        },
        onDone: _handleDone,
      );

      _isConnected = true;
      appDebugLog('[SessionWsClient] connect: sending startWatching...');
      try {
        _sendStartWatching();
        appDebugLog('[SessionWsClient] connect: startWatching sent');
      } catch (error, stackTrace) {
        appDebugLogLazy(
          () =>
              '[SessionWsClient] connect: startWatching failed: '
              '${SessionWsLogSanitizer.sanitizeText('$error')}',
        );
        await _cleanupConnectionState(emitDisconnected: false);
        final SessionWsErrorDetail detail = _buildErrorDetail(
          code: SessionWsErrorCode.connectFailed,
          phase: SessionWsFailurePhase.sendingStartWatching,
          message: 'Failed to send startWatching',
          cause: error,
        );
        _emit(
          SessionWsEvent(
            type: SessionWsEventType.error,
            errorCode: SessionWsErrorCode.connectFailed,
            error: error,
            errorDetail: detail,
            stackTrace: stackTrace,
          ),
        );
        return;
      }
      _restartPingTimeoutTimer();
      _emit(const SessionWsEvent(type: SessionWsEventType.connected));
      if (_startWatchingMode != SessionWsStartWatchingMode.commentOnly) {
        _startEndpointResolveTimer();
      }
    } catch (error, stackTrace) {
      if (_isConnectCancelled(generation)) {
        return;
      }
      // dart:io's WebSocketException embeds the full request URL (query
      // string included) in its message, so strip it before logging.
      appDebugLogLazy(
        () =>
            '[SessionWsClient] connect: channel open failed: '
            '${SessionWsLogSanitizer.sanitizeText('$error')}',
      );
      final SessionWsErrorDetail detail = _buildErrorDetail(
        code: SessionWsErrorCode.connectFailed,
        phase: SessionWsFailurePhase.openingSocket,
        message: 'Failed to open session websocket',
        cause: error,
      );
      _emit(
        SessionWsEvent(
          type: SessionWsEventType.error,
          errorCode: SessionWsErrorCode.connectFailed,
          error: error,
          errorDetail: detail,
          stackTrace: stackTrace,
        ),
      );
    }
  }

  bool _isConnectCancelled(int generation) =>
      _isDisposed || generation != _connectGeneration;

  Future<void> disconnect() async {
    if (_isDisposed) {
      return;
    }
    _connectGeneration += 1;
    if (_isClosing) {
      return;
    }

    _isClosing = true;

    await _subscription?.cancel();
    _subscription = null;

    _legacyFallbackTimer?.cancel();
    _legacyFallbackTimer = null;
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = null;
    _stopKeepSeatTimer();
    _stopPingTimeoutTimer();

    final SessionWsChannel? channel = _channel;
    _channel = null;
    _isConnected = false;

    if (channel != null) {
      await channel.close();
    }

    _emit(const SessionWsEvent(type: SessionWsEventType.disconnected));
    _sessionWsUri = null;
    _isClosing = false;
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _cancelPendingPostComment();
    await disconnect();
    _isDisposed = true;
    await _eventsController.close();
  }

  /// Posts a comment via the session WebSocket.
  ///
  /// Returns a [CommentPostResult] when the server responds with
  /// `postCommentResult`. Times out after the configured post timeout
  /// (10 seconds by default) if no response arrives.
  Future<CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  }) async {
    if (_isDisposed || !_isConnected || _channel == null) {
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'WebSocket not connected',
      );
    }

    final Completer<CommentPostResult>? existing = _postCommentCompleter;
    if (existing != null && !existing.isCompleted) {
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.inFlight,
        errorMessage: 'A comment post is already in progress',
      );
    }

    final Completer<CommentPostResult> completer =
        Completer<CommentPostResult>();
    _postCommentCompleter = completer;

    try {
      appDebugLogLazy(
        () =>
            '[SessionWsClient] postComment: sending '
            '(text=${text.length} chars, vpos=$vpos)',
      );
      _sendJson(<String, Object>{
        'type': 'postComment',
        'data': <String, Object>{
          'text': text,
          'vpos': vpos,
          'isAnonymous': isAnonymous,
          'color': 'white',
          'size': 'medium',
          'position': 'naka',
          'font': 'defont',
        },
      });
      appDebugLog('[SessionWsClient] postComment: sent, waiting for response');
    } on Object catch (e) {
      _postCommentCompleter = null;
      return CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'Failed to send postComment: $e',
      );
    }

    return completer.future.timeout(
      _postCommentTimeout,
      onTimeout: () {
        _postCommentCompleter = null;
        if (_disconnectOnPostTimeout) {
          // Mark the connection dead right away so the very next post does
          // not reuse it, then tear it down in the background. Closing a
          // dead socket can fail; the caller re-opens a new client anyway,
          // so the failure is only logged.
          _isConnected = false;
          unawaited(
            disconnect().catchError((Object error) {
              appDebugLogLazy(
                () =>
                    '[SessionWsClient] postComment: disconnect after timeout '
                    'failed: ${SessionWsLogSanitizer.sanitizeText('$error')}',
              );
            }),
          );
        }
        return const CommentPostResult(
          success: false,
          errorCode: CommentPostErrorCode.networkError,
          errorMessage: 'Comment post timed out',
        );
      },
    );
  }

  void _handlePostCommentResult(Map<String, dynamic> decoded) {
    final Completer<CommentPostResult>? completer = _postCommentCompleter;
    _postCommentCompleter = null;
    if (completer == null || completer.isCompleted) {
      return;
    }

    final Object? data = decoded['data'];
    if (data is Map<String, dynamic>) {
      final Object? error = data['error'];
      if (error != null) {
        completer.complete(
          CommentPostResult(
            success: false,
            errorCode: error.toString(),
            errorMessage: error.toString(),
          ),
        );
        return;
      }
    }

    completer.complete(const CommentPostResult(success: true));
  }

  void _cancelPendingPostComment() {
    final Completer<CommentPostResult>? completer = _postCommentCompleter;
    _postCommentCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(
        const CommentPostResult(
          success: false,
          errorCode: CommentPostErrorCode.networkError,
          errorMessage: 'WebSocket disconnected',
        ),
      );
    }
  }

  void _handleIncoming(dynamic payload) {
    final String raw = payload is String ? payload : payload.toString();

    final String sanitizedLog = SessionWsLogSanitizer.sanitizeRawJson(raw);
    log(sanitizedLog, name: 'SessionWsClient');
    _emit(
      SessionWsEvent(
        type: SessionWsEventType.debugLog,
        debugMessage: sanitizedLog,
      ),
    );

    final Object? decoded = _tryDecodeJson(raw);
    if (decoded is! Map<String, dynamic>) {
      return;
    }

    final String? messageType = decoded['type']?.toString();
    if (messageType?.toLowerCase() == 'ping') {
      _restartPingTimeoutTimer();
    }
    if (messageType == 'postCommentResult') {
      _handlePostCommentResult(decoded);
      return;
    }

    final Map<String, Object>? keepaliveResponse = _resolveKeepaliveResponse(
      decoded,
    );
    if (keepaliveResponse != null) {
      _respondKeepalive(keepaliveResponse);
    }
    _updateKeepSeatTimerFromSeat(decoded);

    final SessionEndpointResolution resolution =
        SessionWsMessageParser.extractEndpoints(decoded);
    _recordEndpoints(resolution);

    _emitNdgrEndpointIfNeeded();
    _scheduleLegacyFallbackIfNeeded();

    final BroadcastEndDetection broadcastEndState =
        SessionWsMessageParser.detectBroadcastEnd(decoded);
    if (broadcastEndState == BroadcastEndDetection.ended) {
      _emit(const SessionWsEvent(type: SessionWsEventType.broadcastEnded));
      return;
    }

    if (broadcastEndState == BroadcastEndDetection.unknown) {
      final String? reason = SessionWsMessageParser._loggableDisconnectReason(
        decoded,
      );
      appDebugLogLazy(
        () =>
            '[SessionWsClient] disconnect: unknown reason=${reason ?? '(none)'} '
            '(mode=${_startWatchingMode.name})',
      );
      final SessionWsErrorDetail detail = _buildErrorDetail(
        code: SessionWsErrorCode.unknownBroadcastEndEvent,
        phase: SessionWsFailurePhase.handlingIncoming,
        message: 'Unknown disconnect event',
        cause: reason,
      );
      _emit(
        SessionWsEvent(
          type: SessionWsEventType.failed,
          errorCode: SessionWsErrorCode.unknownBroadcastEndEvent,
          error: reason,
          errorDetail: detail,
        ),
      );
      unawaited(disconnect());
    }
  }

  void _sendStartWatching() {
    _sendJson(_startWatchingPayload(_startWatchingMode));
  }

  void _respondKeepalive(Map<String, Object> payload) {
    try {
      _sendJson(payload);
    } catch (error, stackTrace) {
      final SessionWsErrorDetail detail = _buildErrorDetail(
        code: SessionWsErrorCode.keepaliveResponseFailed,
        phase: SessionWsFailurePhase.keepalive,
        message: 'Failed to send keepalive response',
        cause: error,
      );
      _emit(
        SessionWsEvent(
          type: SessionWsEventType.error,
          errorCode: SessionWsErrorCode.keepaliveResponseFailed,
          error: error,
          errorDetail: detail,
          stackTrace: stackTrace,
        ),
      );
      unawaited(disconnect());
    }
  }

  void _sendJson(Map<String, Object> payload) {
    final SessionWsChannel? channel = _channel;
    if (channel == null) {
      throw StateError('Session WS channel is not connected');
    }

    channel.sink.add(jsonEncode(payload));
  }

  Map<String, Object>? _resolveKeepaliveResponse(Map<String, dynamic> decoded) {
    final String? type = decoded['type']?.toString().toLowerCase();
    if (type == null) {
      return null;
    }
    return _keepaliveResponses[type];
  }

  void _updateKeepSeatTimerFromSeat(Map<String, dynamic> decoded) {
    final String? type = decoded['type']?.toString().toLowerCase();
    if (type != 'seat') {
      return;
    }

    final int? intervalSec = _extractKeepSeatIntervalSec(decoded);
    if (intervalSec == null || intervalSec <= 0) {
      return;
    }

    if (_keepSeatTimer != null && _keepSeatIntervalSec == intervalSec) {
      return;
    }

    _stopKeepSeatTimer();
    _keepSeatIntervalSec = intervalSec;
    _keepSeatTimer = Timer.periodic(Duration(seconds: intervalSec), (_) {
      _respondKeepalive(const <String, Object>{'type': 'keepSeat'});
    });
  }

  int? _extractKeepSeatIntervalSec(Map<String, dynamic> decoded) {
    final Object? data = decoded['data'] ?? decoded['body'];
    if (data is! Map) {
      return null;
    }

    final Object? rawInterval =
        data['keepIntervalSec'] ?? data['keep_interval_sec'];
    if (rawInterval is num) {
      return rawInterval.toInt();
    }
    if (rawInterval is String) {
      return int.tryParse(rawInterval);
    }
    return null;
  }

  Object? _tryDecodeJson(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  void _handleDone() {
    _legacyFallbackTimer?.cancel();
    _legacyFallbackTimer = null;
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = null;
    _stopKeepSeatTimer();
    _stopPingTimeoutTimer();
    _cancelPendingPostComment();
    _channel = null;
    _isConnected = false;
    _sessionWsUri = null;
    if (_isClosing) {
      return;
    }
    _emit(const SessionWsEvent(type: SessionWsEventType.disconnected));
  }

  void _emit(SessionWsEvent event) {
    if (_eventsController.isClosed) {
      return;
    }
    _eventsController.add(event);
  }

  /// A channel factory that opens a real WebSocket and gives up after
  /// [connectTimeout], closing a socket that connects later. This is what a
  /// client uses when no factory is given, with its own connect timeout.
  static SessionWsChannelFactory channelFactoryWithConnectTimeout(
    Duration connectTimeout,
  ) =>
      (Uri uri, Map<String, String> headers) =>
          _defaultChannelFactory(uri, headers, connectTimeout);

  static Future<SessionWsChannel> _defaultChannelFactory(
    Uri uri,
    Map<String, String> headers,
    Duration connectTimeout,
  ) async {
    appDebugLogLazy(
      () =>
          '[SessionWsClient] _defaultChannelFactory: '
          'uri=${uri.host}${uri.path} '
          'headers=${SessionWsLogSanitizer.sanitizeHeaders(headers)}',
    );
    // `IOWebSocketChannel.connect(connectTimeout:)` only times out the
    // future and leaves a socket that connects later open, so the timeout
    // is applied here and a late socket is closed explicitly (Issue #1029).
    final Future<WebSocket> connecting = WebSocket.connect(
      uri.toString(),
      headers: headers.isEmpty ? null : headers,
    );
    final WebSocket socket;
    try {
      socket = await connecting.timeout(connectTimeout);
    } on TimeoutException {
      unawaited(
        connecting.then<void>(
          (WebSocket late) => late.close().catchError((Object _) {}),
          onError: (Object _) {},
        ),
      );
      rethrow;
    }
    return WebSocketSessionWsChannel(IOWebSocketChannel(socket));
  }

  static Map<String, String> _buildConnectHeaders({
    required Map<String, String>? connectHeaders,
    required String userAgent,
  }) {
    final Map<String, String> headers = <String, String>{
      if (connectHeaders != null) ...connectHeaders,
    };
    final bool hasUserAgentHeader = headers.keys.any(
      (String key) => key.toLowerCase() == 'user-agent',
    );
    if (!hasUserAgentHeader && userAgent.trim().isNotEmpty) {
      headers['User-Agent'] = userAgent.trim();
    }
    if (!headers.keys.any((String k) => k.toLowerCase() == 'origin')) {
      headers['Origin'] = 'https://live.nicovideo.jp';
    }
    return headers;
  }

  Map<String, Object> _startWatchingPayload(SessionWsStartWatchingMode mode) {
    switch (mode) {
      case SessionWsStartWatchingMode.full:
        return const <String, Object>{
          'type': 'startWatching',
          'data': <String, Object>{
            'stream': <String, Object>{
              'quality': 'abr',
              'protocol': 'hls',
              'latency': 'low',
              'chasePlay': false,
            },
            'room': <String, Object>{
              'protocol': 'webSocket',
              'commentable': true,
            },
            'reconnect': false,
          },
        };
      case SessionWsStartWatchingMode.minimal:
        return const <String, Object>{
          'type': 'startWatching',
          'data': <String, Object>{},
        };
      case SessionWsStartWatchingMode.commentOnly:
        return const <String, Object>{
          'type': 'startWatching',
          'data': <String, Object>{
            'room': <String, Object>{
              'protocol': 'webSocket',
              'commentable': true,
            },
            'reconnect': false,
          },
        };
    }
  }

  SessionWsErrorDetail _buildErrorDetail({
    required SessionWsErrorCode code,
    required SessionWsFailurePhase phase,
    required String message,
    Object? cause,
  }) {
    return SessionWsErrorDetail(
      code: code,
      phase: phase,
      lv: lv,
      startWatchingMode: _startWatchingMode,
      occurredAt: DateTime.now(),
      message: message,
      endpoint: _sessionWsUri,
      cause: cause,
    );
  }

  void _recordEndpoints(SessionEndpointResolution resolution) {
    if (_ndgrViewUri == null && resolution.ndgrViewUri != null) {
      _ndgrViewUri = resolution.ndgrViewUri;
    }
    if (_legacyWebSocketUrl == null && resolution.legacyWebSocketUrl != null) {
      _legacyWebSocketUrl = resolution.legacyWebSocketUrl;
    }
  }

  void _emitNdgrEndpointIfNeeded() {
    final String? ndgr = _ndgrViewUri;
    if (ndgr == null || _hasEmittedNdgrEndpoint || _hasEmittedLegacyEndpoint) {
      return;
    }

    _legacyFallbackTimer?.cancel();
    _legacyFallbackTimer = null;
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = null;
    _hasEmittedNdgrEndpoint = true;
    _emit(
      SessionWsEvent(
        type: SessionWsEventType.ndgrEndpointResolved,
        ndgrViewUri: ndgr,
      ),
    );
  }

  void _scheduleLegacyFallbackIfNeeded() {
    final String? legacy = _legacyWebSocketUrl;
    if (legacy == null ||
        _hasEmittedNdgrEndpoint ||
        _hasEmittedLegacyEndpoint) {
      return;
    }

    if (_legacyFallbackTimer != null) {
      return;
    }

    _legacyFallbackTimer = Timer(_endpointFallbackDelay, () {
      _legacyFallbackTimer = null;
      if (_hasEmittedNdgrEndpoint || _hasEmittedLegacyEndpoint) {
        return;
      }

      _hasEmittedLegacyEndpoint = true;
      _endpointResolveTimer?.cancel();
      _endpointResolveTimer = null;
      _emit(
        SessionWsEvent(
          type: SessionWsEventType.legacyEndpointResolved,
          legacyWebSocketUrl: legacy,
        ),
      );
    });
  }

  void _resetEndpointResolutionState() {
    _legacyFallbackTimer?.cancel();
    _legacyFallbackTimer = null;
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = null;
    _stopKeepSeatTimer();
    _stopPingTimeoutTimer();
    _ndgrViewUri = null;
    _legacyWebSocketUrl = null;
    _keepSeatIntervalSec = null;
    _hasEmittedNdgrEndpoint = false;
    _hasEmittedLegacyEndpoint = false;
  }

  Future<void> _cleanupConnectionState({required bool emitDisconnected}) async {
    _legacyFallbackTimer?.cancel();
    _legacyFallbackTimer = null;
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = null;
    _stopKeepSeatTimer();
    _stopPingTimeoutTimer();
    _cancelPendingPostComment();

    await _subscription?.cancel();
    _subscription = null;

    final SessionWsChannel? channel = _channel;
    _channel = null;
    _isConnected = false;
    if (channel != null) {
      await channel.close();
    }
    _sessionWsUri = null;

    if (emitDisconnected) {
      _emit(const SessionWsEvent(type: SessionWsEventType.disconnected));
    }
  }

  void _stopKeepSeatTimer() {
    _keepSeatTimer?.cancel();
    _keepSeatTimer = null;
    _keepSeatIntervalSec = null;
  }

  void _restartPingTimeoutTimer() {
    _pingTimeoutTimer?.cancel();
    _pingTimeoutTimer = Timer(_pingTimeout, _handlePingTimeout);
  }

  void _stopPingTimeoutTimer() {
    _pingTimeoutTimer?.cancel();
    _pingTimeoutTimer = null;
  }

  /// The socket died without telling us (half-open). Reports `disconnected`
  /// right away, like a regular close, and closes the socket in the background:
  /// closing a dead one can take seconds or fail.
  void _handlePingTimeout() {
    appDebugLogLazy(
      () =>
          '[SessionWsClient] no ping for ${_pingTimeout.inSeconds}s, '
          'treating the connection as dead (mode=${_startWatchingMode.name})',
    );
    final StreamSubscription<dynamic>? subscription = _subscription;
    final SessionWsChannel? channel = _channel;
    _subscription = null;
    unawaited(subscription?.cancel());
    _handleDone();
    unawaited(
      channel?.close().catchError((Object error) {
        appDebugLogLazy(
          () =>
              '[SessionWsClient] closing the dead connection failed: '
              '${SessionWsLogSanitizer.sanitizeText('$error')}',
        );
      }),
    );
  }

  void _startEndpointResolveTimer() {
    _endpointResolveTimer?.cancel();
    _endpointResolveTimer = Timer(_endpointResolveTimeout, () {
      if (_hasEmittedNdgrEndpoint || _hasEmittedLegacyEndpoint) {
        return;
      }

      final SessionWsErrorDetail detail = _buildErrorDetail(
        code: SessionWsErrorCode.endpointResolveFailed,
        phase: SessionWsFailurePhase.waitingEndpoint,
        message: 'Session endpoint resolution timed out',
      );
      _emit(
        SessionWsEvent(
          type: SessionWsEventType.failed,
          errorCode: SessionWsErrorCode.endpointResolveFailed,
          errorDetail: detail,
        ),
      );
      unawaited(disconnect());
    });
  }
}

enum BroadcastEndDetection { none, ended, unknown }

class SessionWsMessageParser {
  static final RegExp _urlPattern = RegExp(
    r'((?:https?|wss):\/\/[^\s<>]+)',
    caseSensitive: false,
  );

  static const Set<String> _knownBroadcastEndedReasons = <String>{
    'END_PROGRAM',
    'END_BROADCAST',
    'PROGRAM_ENDED',
    'SERVICE_ENDED',
  };

  static SessionEndpointResolution extractEndpoints(Object? payload) {
    // Names a server for on-screen games, which carries no comments. It comes
    // next to `messageServer`, in an order that is not promised (Issue #1109).
    if (payload is Map<String, dynamic> &&
        payload['type'] == 'akashicMessageServer') {
      return const SessionEndpointResolution();
    }
    final List<String> texts = <String>[];
    _collectStrings(payload, texts);

    String? ndgrViewUri;
    String? legacyWebSocketUrl;

    for (final String text in texts) {
      for (final RegExpMatch match in _urlPattern.allMatches(text)) {
        final String url = _normalizeDetectedUrl(match.group(0) ?? '');
        if (url.isEmpty) {
          continue;
        }

        // NDGR view URL は HTTPS のみ受理する。
        // 抽出された URL は NDGR HTTP fetch で認証 Cookie /
        // X-Niconico-Session ヘッダ付きで利用されるため、
        // http:// を許容すると認証情報が平文で流出するリスクがある。
        if (ndgrViewUri == null &&
            url.startsWith('https://') &&
            url.contains('/api/view/v4/')) {
          ndgrViewUri = url;
          continue;
        }

        if (legacyWebSocketUrl == null && url.startsWith('wss://')) {
          legacyWebSocketUrl = url;
        }
      }
    }

    return SessionEndpointResolution(
      ndgrViewUri: ndgrViewUri,
      legacyWebSocketUrl: legacyWebSocketUrl,
    );
  }

  static BroadcastEndDetection detectBroadcastEnd(Map<String, dynamic> json) {
    final String type = json['type']?.toString() ?? '';
    if (type.toLowerCase() != 'disconnect') {
      return BroadcastEndDetection.none;
    }

    final String? reason = _extractDisconnectReason(json);
    if (reason == null) {
      return BroadcastEndDetection.unknown;
    }

    final String normalized = reason.toUpperCase();
    if (_knownBroadcastEndedReasons.contains(normalized)) {
      return BroadcastEndDetection.ended;
    }

    return BroadcastEndDetection.unknown;
  }

  static String? _extractDisconnectReason(Map<String, dynamic> json) {
    final Object? data = json['data'];
    if (data is Map<String, dynamic>) {
      final Object? reason = data['reason'];
      if (reason != null) {
        return reason.toString();
      }
    }

    final Object? body = json['body'];
    if (body is Map<String, dynamic>) {
      final Object? reason = body['reason'];
      if (reason != null) {
        return reason.toString();
      }
    }

    final Object? reason = json['reason'];
    return reason?.toString();
  }

  /// The disconnect reason, safe to log: the server chooses the text, so it is
  /// masked like the raw message, cut short and kept on one line.
  static String? _loggableDisconnectReason(Map<String, dynamic> json) {
    final Object? masked = SessionWsLogSanitizer._maskValue(json);
    final String? reason = masked is Map<String, dynamic>
        ? _extractDisconnectReason(masked)
        : null;
    return reason == null
        ? null
        : SessionWsLogSanitizer._sanitizeString(
            reason.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' '),
          );
  }

  static void _collectStrings(Object? value, List<String> out) {
    if (value == null) {
      return;
    }

    if (value is String) {
      out.add(value);
      return;
    }

    if (value is Map<String, dynamic>) {
      value.forEach((String key, Object? nested) {
        _collectStrings(nested, out);
      });
      return;
    }

    if (value is List<Object?>) {
      for (final Object? nested in value) {
        _collectStrings(nested, out);
      }
      return;
    }

    if (value is Map) {
      value.forEach((Object? key, Object? nested) {
        _collectStrings(nested, out);
      });
      return;
    }

    if (value is List) {
      for (final Object? nested in value) {
        _collectStrings(nested, out);
      }
    }
  }

  static String _normalizeDetectedUrl(String url) {
    return url.replaceAll(RegExp('["\\\'\\],}]+\$'), '');
  }
}

class SessionWsLogSanitizer {
  static final RegExp _sensitiveKeyPattern = RegExp(
    r'(token|cookie|session|auth|credential|secret|password)',
    caseSensitive: false,
  );

  static final RegExp _urlPattern = RegExp(
    r'((?:https?|wss?):\/\/[^\s<>]+)',
    caseSensitive: false,
  );

  static final RegExp _queryOrFragmentStart = RegExp('[?#]');

  /// Value printed in place of a sensitive header value.
  static const String redactedHeaderValue = '<redacted>';

  /// Returns a copy of [headers] that is safe to log.
  ///
  /// A header is sensitive when its name matches the same pattern that
  /// [sanitizeRawJson] uses for JSON keys (token, cookie, session, auth,
  /// credential, secret, password; case-insensitive), so this covers
  /// `Cookie`, `X-Niconico-Session` and `Authorization`. Sensitive values are
  /// replaced entirely with [redactedHeaderValue], so no character of the
  /// original value is kept. Header names are kept for debugging.
  static Map<String, String> sanitizeHeaders(Map<String, String> headers) {
    return <String, String>{
      for (final MapEntry<String, String> e in headers.entries)
        e.key: _isSensitiveKey(e.key) ? redactedHeaderValue : e.value,
    };
  }

  static String sanitizeRawJson(String rawJson) {
    try {
      final Object? decoded = jsonDecode(rawJson);
      final Object? masked = _maskValue(decoded);
      return jsonEncode(masked);
    } catch (_) {
      return _sanitizeString(rawJson);
    }
  }

  static Object? _maskValue(Object? value) {
    if (value is Map<String, dynamic>) {
      final Map<String, Object?> masked = <String, Object?>{};
      value.forEach((String key, Object? nested) {
        if (_isSensitiveKey(key)) {
          masked[key] = '***';
        } else {
          masked[key] = _maskValue(nested);
        }
      });
      return masked;
    }

    if (value is List) {
      return value
          .map<Object?>((Object? nested) => _maskValue(nested))
          .toList();
    }

    if (value is String) {
      if (_isUrlValue(value)) {
        return _stripUrlQuery(value);
      }
      return _sanitizeString(value);
    }

    if (value is Map) {
      final Map<String, Object?> masked = <String, Object?>{};
      value.forEach((Object? key, Object? nested) {
        final String keyText = key?.toString() ?? '';
        if (_isSensitiveKey(keyText)) {
          masked[keyText] = '***';
        } else {
          masked[keyText] = _maskValue(nested);
        }
      });
      return masked;
    }

    return value;
  }

  /// Strips the query string, fragment and user info from every URL found in
  /// [text], leaving the rest of the text intact and untruncated.
  ///
  /// Use this for free-form log text such as exception messages, which may
  /// embed a full request URL with tokens in its query string.
  static String sanitizeText(String text) {
    return text.replaceAllMapped(
      _urlPattern,
      (Match m) => _stripUrlQuery(m.group(0) ?? ''),
    );
  }

  static bool _isSensitiveKey(String key) {
    return _sensitiveKeyPattern.hasMatch(key);
  }

  static bool _isUrlValue(String value) {
    final String trimmed = value.trim();
    final Match? match = _urlPattern.matchAsPrefix(trimmed);
    return match != null && match.end == trimmed.length;
  }

  static String _sanitizeString(String input) {
    final String withoutQuery = sanitizeText(input);

    if (withoutQuery.length >= 40) {
      return '${withoutQuery.substring(0, 40)}…';
    }
    return withoutQuery;
  }

  static String _stripUrlQuery(String url) {
    final Uri? uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) {
      return _stripUnparseableUrl(url);
    }

    if (uri.hasPort) {
      return Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.port,
        path: uri.path,
      ).toString();
    }

    return Uri(scheme: uri.scheme, host: uri.host, path: uri.path).toString();
  }

  /// Text-based fallback for URLs [Uri.tryParse] rejects: drops everything
  /// after `?` or `#`, and any `user:pass@` in the authority.
  static String _stripUnparseableUrl(String url) {
    final int cut = url.indexOf(_queryOrFragmentStart);
    final String withoutQuery = cut < 0 ? url : url.substring(0, cut);

    final int schemeEnd = withoutQuery.indexOf('://');
    if (schemeEnd < 0) {
      return withoutQuery;
    }
    final int authorityStart = schemeEnd + 3;
    final int pathStart = withoutQuery.indexOf('/', authorityStart);
    final int authorityEnd = pathStart < 0 ? withoutQuery.length : pathStart;
    final int userInfoEnd = withoutQuery
        .substring(authorityStart, authorityEnd)
        .lastIndexOf('@');
    if (userInfoEnd < 0) {
      return withoutQuery;
    }
    return withoutQuery.replaceRange(
      authorityStart,
      authorityStart + userInfoEnd + 1,
      '',
    );
  }
}
