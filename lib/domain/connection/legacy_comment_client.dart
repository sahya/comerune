import 'dart:async';
import 'dart:convert';
import 'dart:developer';

import '../../app_logging.dart';
import '../models/app_message.dart';
import '../normalization/message_normalizer.dart';

abstract interface class LegacyWebSocket {
  Stream<Object?> get stream;

  Future<void> close([int? code, String? reason]);
}

typedef LegacyWebSocketConnector = Future<LegacyWebSocket> Function(String url);

enum LegacyCommentClientErrorCode {
  connectionFailed,
  disconnected,
  streamError,
}

class LegacyCommentClientError {
  const LegacyCommentClientError({required this.code, this.cause});

  final LegacyCommentClientErrorCode code;
  final Object? cause;
}

class LegacyCommentClient {
  LegacyCommentClient({
    required LegacyWebSocketConnector webSocketConnector,
    MessageNormalizer? messageNormalizer,
  }) : _messageNormalizer = messageNormalizer ?? MessageNormalizer(),
       _webSocketConnector = webSocketConnector;

  final MessageNormalizer _messageNormalizer;
  final LegacyWebSocketConnector _webSocketConnector;

  final StreamController<AppMessage> _messages =
      StreamController<AppMessage>.broadcast();
  final StreamController<LegacyCommentClientError> _errors =
      StreamController<LegacyCommentClientError>.broadcast();

  StreamSubscription<Object?>? _socketSubscription;
  LegacyWebSocket? _webSocket;
  bool _disconnecting = false;

  /// Advances on every [disconnect]. A [connect] whose socket opens after that
  /// was given up, and must not start receiving (Issue #1035).
  int _connectGeneration = 0;

  Stream<AppMessage> get messages => _messages.stream;
  Stream<LegacyCommentClientError> get errors => _errors.stream;

  /// Connects to [legacyWsUrl], closing any previous connection first.
  ///
  /// Rethrows the connector's error when the connection cannot be opened, so
  /// that the caller can count the failed attempt (Issue #1032). The failure is
  /// also reported on [errors]; a caller that handles the exception must not
  /// treat that event as a second failure.
  Future<void> connect(String legacyWsUrl) async {
    await disconnect();

    final int generation = _connectGeneration;
    final LegacyWebSocket socket;
    try {
      socket = await _webSocketConnector(legacyWsUrl);
    } catch (error, stackTrace) {
      if (generation != _connectGeneration) {
        rethrow;
      }
      // Only the type: the text can hold the URL.
      log(
        'Failed to connect to legacy websocket. url=${_sanitizeUrlForLog(legacyWsUrl)}',
        name: 'LegacyCommentClient',
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
      appErrorLog(
        name: 'LegacyCommentClient',
        message: 'Legacy websocket connect failed: ${error.runtimeType}',
      );
      _emitError(
        LegacyCommentClientError(
          code: LegacyCommentClientErrorCode.connectionFailed,
          cause: error,
        ),
      );
      rethrow;
    }

    if (generation != _connectGeneration) {
      unawaited(socket.close().catchError((Object _) {}));
      throw StateError('Legacy websocket was disconnected while connecting');
    }

    _webSocket = socket;
    _socketSubscription = socket.stream.listen(
      _onSocketData,
      onError: _onSocketError,
      onDone: _onSocketDone,
      cancelOnError: false,
    );
  }

  Future<void> disconnect() async {
    _connectGeneration += 1;
    final StreamSubscription<Object?>? subscription = _socketSubscription;
    _socketSubscription = null;
    if (subscription != null) {
      await subscription.cancel();
    }

    final LegacyWebSocket? socket = _webSocket;
    _webSocket = null;
    if (socket != null) {
      _disconnecting = true;
      try {
        await socket.close();
      } finally {
        _disconnecting = false;
      }
    }
  }

  Future<void> dispose() async {
    await disconnect();
    await _messages.close();
    await _errors.close();
  }

  void _onSocketData(Object? event) {
    final String? rawJson = _toText(event);
    if (rawJson == null) {
      log(
        'Ignored non-text legacy payload type: ${event.runtimeType}',
        name: 'LegacyCommentClient',
      );
      return;
    }

    final AppMessage? normalized = _messageNormalizer.normalizeLegacyJson(
      rawJson,
    );
    if (normalized != null && !_messages.isClosed) {
      _messages.add(normalized);
    }
  }

  void _onSocketError(Object error, StackTrace stackTrace) {
    log(
      'Legacy websocket stream error.',
      name: 'LegacyCommentClient',
      error: error.runtimeType,
      stackTrace: stackTrace,
    );
    appErrorLog(
      name: 'LegacyCommentClient',
      message: 'Legacy websocket stream failed: ${error.runtimeType}',
    );

    _emitError(
      LegacyCommentClientError(
        code: LegacyCommentClientErrorCode.streamError,
        cause: error,
      ),
    );
  }

  void _onSocketDone() {
    if (_disconnecting) {
      return;
    }

    _emitError(
      const LegacyCommentClientError(
        code: LegacyCommentClientErrorCode.disconnected,
      ),
    );
  }

  String? _toText(Object? event) {
    if (event is String) {
      return event;
    }
    if (event is List<int>) {
      return utf8.decode(event, allowMalformed: true);
    }
    return null;
  }

  void _emitError(LegacyCommentClientError error) {
    if (_errors.isClosed) {
      return;
    }
    _errors.add(error);
  }

  String _sanitizeUrlForLog(String url) {
    final Uri? uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      return _truncateForLog(url);
    }

    final Uri sanitized = Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    );
    return sanitized.toString();
  }

  // TODO(PR#19-O1): 切り詰め閾値が message_normalizer.dart の _maxLogStringLength(40) と
  //  異なる(120)。URL フォールバック用に長めにしているが、意図を明示する定数化を検討。
  String _truncateForLog(String value) {
    if (value.length <= 120) {
      return value;
    }
    return '${value.substring(0, 120)}...';
  }
}
