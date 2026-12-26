import 'dart:async';

import 'package:comerune/domain/connection/legacy_comment_client.dart';

/// In-memory test double for [LegacyWebSocket].
class FakeLegacyWebSocket implements LegacyWebSocket {
  final StreamController<Object?> _controller =
      StreamController<Object?>.broadcast();

  bool _closed = false;

  @override
  Stream<Object?> get stream => _controller.stream;

  void add(Object? event) {
    if (!_closed) {
      _controller.add(event);
    }
  }

  void addError(Object error) {
    if (!_closed) {
      _controller.addError(error);
    }
  }

  Future<void> finish() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await _controller.close();
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    await finish();
  }
}
