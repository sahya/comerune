import 'package:flutter/material.dart';

import '../../application/broadcast/auto_extend_background.dart';
import '../../application/broadcast/auto_extend_status.dart';
import '../strings/app_strings.dart';

/// Tells below the "自動延長" switch in the menu what it does, or why it will not
/// (Issue #888). Always the same short line as long as nothing is wrong.
class AutoExtendMenuStatus extends StatelessWidget {
  const AutoExtendMenuStatus({
    super.key,
    required this.isSwitchedOn,
    required this.status,
    required this.background,
  });

  final bool isSwitchedOn;
  final AutoExtendBackgroundState background;

  /// `null` when the host wires no automatic extension.
  final AutoExtendStatus? status;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle? style = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    Widget line(IconData? icon, String text) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (icon != null) ...<Widget>[
          Icon(icon, size: 16, color: theme.colorScheme.onSurface),
          const SizedBox(width: 4),
        ],
        Expanded(
          child: Text(
            text,
            style: icon == null
                ? style
                : style?.copyWith(color: theme.colorScheme.onSurface),
          ),
        ),
      ],
    );
    final (IconData? icon, String text) = _describe();
    // Says nothing about the background when no extension will come anyway.
    final String? limit = isSwitchedOn && (status?.isPending ?? false)
        ? AppStrings.autoExtendBroadcast.backgroundLimit(background)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        line(icon, text),
        if (limit != null)
          line(
            background == AutoExtendBackgroundState.notificationsOff
                ? _warning
                : null,
            limit,
          ),
      ],
    );
  }

  static const IconData _warning = Icons.warning_amber_rounded;

  /// The icon marks what the user may have to act on.
  (IconData?, String) _describe() {
    final AutoExtendBroadcastStrings strings = AppStrings.autoExtendBroadcast;
    final AutoExtendStatus? status = this.status;
    if (!isSwitchedOn || status == null) {
      return (null, strings.menuDescription);
    }
    return switch (status.phase) {
      AutoExtendPhase.off => (null, strings.menuNotRunning),
      AutoExtendPhase.loginRequired => (_warning, strings.menuLoginRequired),
      AutoExtendPhase.endTimeUnknown => (_warning, strings.menuEndTimeUnknown),
      AutoExtendPhase.scheduled ||
      AutoExtendPhase.checking ||
      AutoExtendPhase.confirming => (null, strings.menuDescription),
      AutoExtendPhase.unconfirmed => (_warning, strings.menuUnconfirmed),
      AutoExtendPhase.failed => (_warning, strings.menuFailed),
      AutoExtendPhase.limitReached => (
        _warning,
        strings.limitMessage(status.endAt!),
      ),
      AutoExtendPhase.ended => (null, strings.menuEnded),
    };
  }
}

/// Stays on the comment screen while the broadcast is about to end because the
/// automatic extension failed, or may have failed (Issue #888). Takes no space
/// otherwise.
class AutoExtendProblemNotice extends StatelessWidget {
  const AutoExtendProblemNotice({
    super.key,
    required this.status,
    required this.backgroundColor,
    required this.onExtend,
  });

  final AutoExtendStatus status;
  final Color backgroundColor;

  /// Opens the dialog for extending by hand.
  final VoidCallback onExtend;

  @override
  Widget build(BuildContext context) {
    final AutoExtendBroadcastStrings strings = AppStrings.autoExtendBroadcast;
    final String? text = switch (status.phase) {
      AutoExtendPhase.failed => strings.failureMessage(status.endAt!),
      AutoExtendPhase.limitReached => strings.limitMessage(status.endAt!),
      AutoExtendPhase.unconfirmed => strings.unconfirmedMessage,
      _ => null,
    };
    if (text == null) {
      return const SizedBox.shrink();
    }
    final ThemeData theme = Theme.of(context);
    final Color color = theme.colorScheme.onSurface;
    return Container(
      width: double.infinity,
      color: backgroundColor,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Semantics(
            container: true,
            liveRegion: true,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.warning_amber_rounded, size: 20, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    text,
                    style: theme.textTheme.bodyMedium?.copyWith(color: color),
                  ),
                ),
              ],
            ),
          ),
          // Not at the limit, where it is no use. Not while the result is
          // unknown: it might extend the broadcast twice before the user looked
          // at the end time.
          if (status.phase == AutoExtendPhase.failed)
            OutlinedButton(
              key: const Key('auto-extend-problem-extend-button'),
              style: OutlinedButton.styleFrom(foregroundColor: color),
              onPressed: onExtend,
              child: Text(AppStrings.extendBroadcast.menuItem),
            ),
        ],
      ),
    );
  }
}
