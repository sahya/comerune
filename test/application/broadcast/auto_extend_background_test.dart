import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_background.dart';

import '../../helpers/fake_auto_extend_alerts.dart';

void main() {
  test('is available only while the service runs and alerts are on', () async {
    final ValueNotifier<bool> isRunning = ValueNotifier<bool>(false);
    final FakeAutoExtendAlerts alerts = FakeAutoExtendAlerts(isEnabled: false);
    final AutoExtendBackground background = AutoExtendBackground(
      isServiceRunning: isRunning,
      alerts: alerts,
    );
    int changes = 0;
    background.addListener(() => changes += 1);
    await pumpEventQueue();
    expect(background.state, AutoExtendBackgroundState.notificationsOff);

    // The user allows notifications, and the service starts because of that.
    alerts.isEnabled = true;
    isRunning.value = true;
    await pumpEventQueue();
    expect(background.state, AutoExtendBackgroundState.available);

    isRunning.value = false;
    expect(background.state, AutoExtendBackgroundState.unavailable);

    isRunning.value = true;
    alerts.isEnabled = false;
    await background.refresh();
    expect(background.state, AutoExtendBackgroundState.notificationsOff);

    changes = 0;
    await background.refresh();
    expect(changes, 0);

    background.dispose();
    isRunning.value = false;
    expect(changes, 0);
  });
}
