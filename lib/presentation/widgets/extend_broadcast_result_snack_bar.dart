import 'package:flutter/material.dart';

import '../../application/broadcast/manual_broadcast_extender.dart';
import '../strings/app_strings.dart';

/// Tells the user how the extension they asked for ended (Issue #888).
SnackBar extendBroadcastResultSnackBar(ManualExtensionResult result) {
  final ExtendBroadcastStrings strings = AppStrings.extendBroadcast;
  final (String key, String text) = switch (result.status) {
    ManualExtensionStatus.extended => (
      'success',
      strings.success(result.minutes),
    ),
    ManualExtensionStatus.failed => ('failure', strings.failure),
    ManualExtensionStatus.alreadyExtended => (
      'already',
      strings.alreadyExtended(result.minutes),
    ),
    ManualExtensionStatus.unconfirmed => ('unconfirmed', strings.unconfirmed),
    ManualExtensionStatus.stillChecking => (
      'still-checking',
      strings.stillChecking,
    ),
  };
  final bool isShort =
      result.status == ManualExtensionStatus.extended ||
      result.status == ManualExtensionStatus.failed;
  return SnackBar(
    key: Key('extend-broadcast-$key-snackbar'),
    content: Text(text),
    // The others say what to do next, in two sentences.
    duration: Duration(seconds: isShort ? 4 : 8),
  );
}
