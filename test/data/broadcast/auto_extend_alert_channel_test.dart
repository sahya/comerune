import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/data/broadcast/auto_extend_alert_channel.dart';

void main() {
  final TestDefaultBinaryMessenger messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const MethodChannel channel = MethodChannel(
    'com.example.comerune/auto_extend_alerts',
  );
  const AutoExtendAlertChannel alerts = AutoExtendAlertChannel();
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('passes the calls to the platform', () async {
    final List<MethodCall> calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      calls.add(call);
      return call.method == 'areEnabled' ? true : null;
    });

    expect(await alerts.areEnabled(), isTrue);
    await alerts.show(title: 'A', text: 'a', isProblem: true);
    await alerts.cancel();

    expect(calls.map((MethodCall call) => call.method), <String>[
      'areEnabled',
      'show',
      'cancel',
    ]);
    expect(calls[1].arguments, <String, Object>{
      'title': 'A',
      'text': 'a',
      'isProblem': true,
    });
  });

  test('counts as off, without an error, where the platform fails', () async {
    expect(await alerts.areEnabled(), isFalse);
    await alerts.show(title: 'A', text: 'a', isProblem: true);

    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'x'),
    );
    expect(await alerts.areEnabled(), isFalse);
    await alerts.cancel();
  });
}
