import 'package:flutter/services.dart';

import '../../app_logging.dart';
import '../../application/broadcast/auto_extend_background.dart';

/// Shows [AutoExtendAlerts] as Android notifications. Where the platform side
/// is missing, there are none.
class AutoExtendAlertChannel implements AutoExtendAlerts {
  const AutoExtendAlertChannel();

  static const MethodChannel _channel = MethodChannel(
    'com.example.comerune/auto_extend_alerts',
  );

  @override
  Future<bool> areEnabled() async => await _invoke<bool>('areEnabled') ?? false;

  @override
  Future<void> show({
    required String title,
    required String text,
    required bool isProblem,
  }) => _invoke<void>('show', <String, Object>{
    'title': title,
    'text': text,
    'isProblem': isProblem,
  });

  @override
  Future<void> cancel() => _invoke<void>('cancel');

  Future<T?> _invoke<T>(String method, [Map<String, Object>? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on Object catch (error) {
      appDebugLogLazy(
        () => '[AutoExtendAlertChannel] $method failed: ${error.runtimeType}',
      );
      return null;
    }
  }
}
