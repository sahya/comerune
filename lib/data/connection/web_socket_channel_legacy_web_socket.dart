import 'dart:async';

import 'package:comerune/domain/connection/connection_attempt_time_budget.dart';
import 'package:comerune/domain/connection/legacy_comment_client.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class WebSocketChannelLegacyWebSocket implements LegacyWebSocket {
  WebSocketChannelLegacyWebSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<Object?> get stream => _channel.stream.cast<Object?>();

  @override
  Future<void> close([int? code, String? reason]) async {
    await _channel.sink.close(code, reason);
  }

  /// Gives up after [timeout], and closes the socket if it opens later.
  static Future<LegacyWebSocket> connect(
    String url, {
    Duration timeout = ConnectionAttemptTimeBudget.legacyConnect,
  }) async {
    final Uri uri = Uri.parse(url);
    final WebSocketChannel channel = WebSocketChannel.connect(uri);
    await channel.ready.timeout(
      timeout,
      onTimeout: () {
        unawaited(channel.sink.close().catchError((Object _) {}));
        throw TimeoutException('Legacy websocket connect timed out', timeout);
      },
    );
    return WebSocketChannelLegacyWebSocket(channel);
  }
}
