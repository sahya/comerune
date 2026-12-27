import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';

const int kAppErrorLogLevel = 900;
const bool kAppDebugLogEnabled = kDebugMode;

void appDebugLog(String message) {
  if (!kAppDebugLogEnabled) {
    return;
  }
  debugPrint(message);
}

void appDebugLogLazy(String Function() messageBuilder) {
  if (!kAppDebugLogEnabled) {
    return;
  }
  debugPrint(messageBuilder());
}

/// Masks a session string for safe debug logging.
///
/// Returns:
/// - `'(empty)'` for an empty string
/// - `'***'` for strings of 8 characters or fewer
/// - `'abcd...wxyz'` (first 4 + last 4 characters) for longer strings
String debugMaskSession(String session) {
  if (session.isEmpty) return '(empty)';
  if (session.length <= 8) return '***';
  return '${session.substring(0, 4)}...${session.substring(session.length - 4)}';
}

/// Logs an error so that it can be found in `adb logcat` by [name].
///
/// Debug builds print `[name] message: error`, then [stackTrace]. The name is
/// not repeated when [message] already starts with `[name]`. [error] is
/// printed as is, so leave it out when its text can hold a response body or a
/// header value, as a [FormatException] can.
///
/// Release builds print nothing to logcat: `developer.log` is a no-op there.
void appErrorLog({
  required String name,
  required String message,
  Object? error,
  StackTrace? stackTrace,
}) {
  if (kDebugMode) {
    final String suffix = error != null ? ': $error' : '';
    final String prefix = message.startsWith('[$name]') ? '' : '[$name] ';
    debugPrint('$prefix$message$suffix');
    if (stackTrace != null) {
      debugPrint('$stackTrace');
    }
    return;
  }

  final Object? safeError = error?.runtimeType;
  developer.log(
    message,
    name: name,
    error: safeError,
    level: kAppErrorLogLevel,
  );
}
