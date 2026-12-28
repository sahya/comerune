import 'dart:async';
import 'dart:developer' as developer;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// The meta-data name used to reference the notification icon in AndroidManifest.xml.
///
/// Declared under the `<application>` element as:
///   `<meta-data android:name="com.example.comerune.service.NOTIFICATION_ICON"
///               android:resource="@mipmap/ic_launcher" />`
const String _kNotificationIconMetaDataName =
    'com.example.comerune.service.NOTIFICATION_ICON';

/// The notification icon configuration for the foreground service notification.
///
/// Uses the app launcher icon via AndroidManifest.xml meta-data to ensure a
/// complete notification is displayed on all Android versions, stabilizing
/// foreground service startup.
const NotificationIcon _kNotificationIcon = NotificationIcon(
  metaDataName: _kNotificationIconMetaDataName,
  backgroundColor: Color(0xFF000000),
);

/// Sent by the service to the app when it ends.
const String _kServiceStopped = 'foreground_service_stopped';

/// Manages the Android Foreground Service lifecycle for maintaining
/// WebSocket/HTTP streaming connections while the app is backgrounded.
///
/// This class wraps [FlutterForegroundTask] to:
/// - Show a persistent notification with broadcast info
/// - Keep the process alive during screen-off / app-switch
/// - Stop the service when the connection ends
///
/// The Android service is declared with `foregroundServiceType="dataSync"` in
/// `AndroidManifest.xml` because the actual workload is keeping a comment
/// streaming connection alive (data sync), not media playback.
///
/// Callers should only instantiate this class on Android.
/// On non-Android platforms, pass `null` instead.
class ForegroundServiceManager {
  ForegroundServiceManager({
    @visibleForTesting ForegroundTaskOperations? taskOperations,
  }) : _ops = taskOperations ?? const _DefaultForegroundTaskOperations();

  final ForegroundTaskOperations _ops;
  final ValueNotifier<bool> _running = ValueNotifier<bool>(false);

  /// What the notification should show, or `null` when the service should not
  /// run. Only matters while it is starting.
  _NotificationContent? _wanted;
  bool _isStarting = false;
  Future<void>? _stopping;

  /// Whether the foreground service is currently active.
  bool get isRunning => _running.value;

  /// [isRunning], with notifications when it changes, also when the OS stops
  /// the service.
  ValueListenable<bool> get running => _running;

  /// Initializes the foreground task configuration.
  ///
  /// Must be called once before [start], typically during app startup.
  void init() {
    _ops.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'comerune_foreground_service',
        channelName: 'コメント接続',
        channelDescription: 'コメント接続を維持するためのサービス',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      // The "stop on app task removal" behaviour is configured via
      // android:stopWithTask="true" on the service declaration in
      // AndroidManifest.xml — that lets Android stop the service natively
      // when the task is swiped away. The Dart-level
      // ForegroundTaskOptions.stopWithTask is intentionally omitted: in
      // flutter_foreground_task (verified in 9.2.2 and 11.0.3) it installs a
      // TrackVisibilityUtils ActivityLifecycleCallback that stops the service
      // on EVERY activity pause (e.g. pressing home), which would break
      // legitimate background comment streaming.
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    _ops.listenForStop(() => unawaited(_onServiceStopped()));
  }

  /// Starts the foreground service with the given notification content.
  ///
  /// [title] is the notification title (e.g. app name or broadcast title).
  /// [text] is the notification body text.
  ///
  /// Without [askPermission], does not start when the notification permission
  /// is missing, instead of asking the user for it.
  ///
  /// No-op if already running. While it is starting, only the content is taken
  /// over.
  Future<void> start({
    required String title,
    required String text,
    bool askPermission = true,
  }) async {
    if (isRunning) {
      return;
    }
    _wanted = (title: title, text: text);
    if (_isStarting) {
      return;
    }
    _isStarting = true;

    try {
      await _stopping;
      final bool canStart = askPermission
          ? await _ops.canStart()
          : await _ops.isPermitted();
      if (!canStart) {
        return;
      }
      for (
        _NotificationContent? content = _wanted;
        content != null;
        content = _wanted
      ) {
        await _ops.start(
          notificationTitle: content.title,
          notificationText: content.text,
          notificationIcon: _kNotificationIcon,
          callback: _foregroundTaskCallback,
        );
        final _NotificationContent? latest = _wanted;
        if (latest != null) {
          _running.value = true;
          if (latest != content) {
            await updateNotification(title: latest.title, text: latest.text);
          }
          return;
        }
        // Stopped in the meantime, and possibly wanted again after that.
        await _ops.stop();
      }
    } catch (error, stackTrace) {
      developer.log(
        'Failed to start foreground service',
        name: 'ForegroundServiceManager',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _isStarting = false;
    }
  }

  /// Updates the notification content while the service is running.
  ///
  /// Use this to reflect program title changes or connection status.
  Future<void> updateNotification({
    required String title,
    required String text,
  }) async {
    if (!isRunning) {
      return;
    }

    try {
      await _ops.update(notificationTitle: title, notificationText: text);
    } catch (error, stackTrace) {
      developer.log(
        'Failed to update foreground service notification',
        name: 'ForegroundServiceManager',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Stops the foreground service.
  ///
  /// Also takes back a [start] that is still going on. Otherwise a no-op if not
  /// running.
  Future<void> stop() async {
    _wanted = null;
    if (!isRunning) {
      return;
    }

    _running.value = false;
    try {
      final Future<void> stopping = _ops.stop();
      _stopping = stopping.catchError((Object _) {});
      await stopping;
    } catch (error, stackTrace) {
      developer.log(
        'Failed to stop foreground service',
        name: 'ForegroundServiceManager',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// The service ended, possibly without [stop]: Android limits how long it may
  /// run while the app is in the background.
  Future<void> _onServiceStopped() async {
    try {
      if (!isRunning || await _ops.isServiceRunning()) {
        return;
      }
      _running.value = false;
    } on Object catch (error, stackTrace) {
      developer.log(
        'Failed to read the state of the foreground service',
        name: 'ForegroundServiceManager',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

typedef _NotificationContent = ({String title, String text});

// Top-level callback required by flutter_foreground_task.
// The actual work (WebSocket/HTTP streaming) runs in the main isolate,
// so this callback intentionally does nothing.
@pragma('vm:entry-point')
void _foregroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_NoOpTaskHandler());
}

class _NoOpTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    FlutterForegroundTask.sendDataToMain(_kServiceStopped);
  }
}

/// Abstraction over [FlutterForegroundTask] static methods for testability.
@visibleForTesting
abstract class ForegroundTaskOperations {
  const ForegroundTaskOperations();

  void init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  });

  /// Calls [onStopped] whenever the service ends, whatever the reason.
  void listenForStop(void Function() onStopped) {}

  Future<bool> isServiceRunning() async => true;

  /// Whether the service may start. Asks the user for the permission if needed.
  Future<bool> canStart();

  /// Like [canStart], but never asks.
  Future<bool> isPermitted() => canStart();

  /// Throws when the service did not start.

  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    NotificationIcon? notificationIcon,
    required Function callback,
  });

  Future<void> update({
    required String notificationTitle,
    required String notificationText,
  });

  Future<void> stop();
}

class _DefaultForegroundTaskOperations extends ForegroundTaskOperations {
  const _DefaultForegroundTaskOperations();

  @override
  void init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  }) {
    FlutterForegroundTask.init(
      androidNotificationOptions: androidNotificationOptions,
      iosNotificationOptions: iosNotificationOptions,
      foregroundTaskOptions: foregroundTaskOptions,
    );
  }

  @override
  void listenForStop(void Function() onStopped) {
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.addTaskDataCallback((Object data) {
      if (data == _kServiceStopped) {
        onStopped();
      }
    });
  }

  @override
  Future<bool> isServiceRunning() => FlutterForegroundTask.isRunningService;

  @override
  Future<bool> isPermitted() async =>
      await FlutterForegroundTask.checkNotificationPermission() ==
      NotificationPermission.granted;

  @override
  Future<bool> canStart() async {
    // Check notification permission on Android 13+.
    if (await isPermitted()) {
      return true;
    }
    await FlutterForegroundTask.requestNotificationPermission();
    return isPermitted();
  }

  @override
  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    NotificationIcon? notificationIcon,
    required Function callback,
  }) async {
    final ServiceRequestResult result =
        await FlutterForegroundTask.startService(
          notificationTitle: notificationTitle,
          notificationText: notificationText,
          notificationIcon: notificationIcon,
          callback: callback,
        );
    if (result is ServiceRequestFailure &&
        result.error is! ServiceAlreadyStartedException) {
      throw StateError('${result.error}');
    }
  }

  @override
  Future<void> update({
    required String notificationTitle,
    required String notificationText,
  }) async {
    await FlutterForegroundTask.updateService(
      notificationTitle: notificationTitle,
      notificationText: notificationText,
    );
  }

  @override
  Future<void> stop() async {
    await FlutterForegroundTask.stopService();
  }
}
