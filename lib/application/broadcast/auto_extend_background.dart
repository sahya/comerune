import 'dart:async';

import 'package:flutter/foundation.dart';

/// Whether the automatic extension goes on while the app is not visible.
enum AutoExtendBackgroundState {
  /// It does, and the results are told by notifications.
  available,

  /// The user would not learn the results, or Android does not even let the
  /// app go on, because notifications are off.
  notificationsOff,

  /// Nothing keeps the app going, for example because the connection failed.
  unavailable,
}

/// Notifications about the automatic extension. Never throws.
abstract interface class AutoExtendAlerts {
  Future<bool> areEnabled();

  /// Replaces the last one. [isProblem] asks for the user's attention.
  Future<void> show({
    required String title,
    required String text,
    required bool isProblem,
  });

  Future<void> cancel();
}

/// Tells whether the automatic extension may go on in the background: only
/// while the foreground service runs, since Android stops the app otherwise,
/// and only if the results can be told (Issue #888).
class AutoExtendBackground extends ChangeNotifier {
  AutoExtendBackground({required this.isServiceRunning, required this.alerts}) {
    isServiceRunning.addListener(_onServiceChanged);
    unawaited(refresh());
  }

  final ValueListenable<bool> isServiceRunning;
  final AutoExtendAlerts alerts;

  bool _areAlertsEnabled = false;
  bool _isDisposed = false;

  AutoExtendBackgroundState get state {
    if (!_areAlertsEnabled) {
      return AutoExtendBackgroundState.notificationsOff;
    }
    return isServiceRunning.value
        ? AutoExtendBackgroundState.available
        : AutoExtendBackgroundState.unavailable;
  }

  /// Reads the notification settings again. Nothing tells when the user changes
  /// them, so call this when the user comes back.
  Future<void> refresh() async {
    final bool areEnabled = await alerts.areEnabled();
    if (_isDisposed || areEnabled == _areAlertsEnabled) {
      return;
    }
    _areAlertsEnabled = areEnabled;
    notifyListeners();
  }

  void _onServiceChanged() {
    notifyListeners();
    // The service starts right after the user allowed notifications.
    unawaited(refresh());
  }

  @override
  void dispose() {
    _isDisposed = true;
    isServiceRunning.removeListener(_onServiceChanged);
    super.dispose();
  }
}
