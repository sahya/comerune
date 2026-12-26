import 'package:flutter/material.dart';

import '../../application/timeshift_fetch/timeshift_fetch_starter.dart';
import '../strings/app_strings.dart';

/// Fills the rest of a [Column] with [child] (the comment list), and shows
/// above it why an ended program's comments could not be fetched and what to
/// do next. Shows only [child] when [reason] is `null`.
///
/// Builds an [Expanded], so it must be a child of a [Column].
///
/// Stays on the screen instead of being a dialog, so the reason can still be
/// read when nothing else arrives. Comments that are already in the list
/// stay readable below it.
class TimeshiftNoticeArea extends StatelessWidget {
  const TimeshiftNoticeArea({
    super.key,
    required this.reason,
    required this.child,
  });

  /// The largest share of the height the notice may take. With large text or
  /// on a low screen the notice scrolls, so the list keeps some room.
  static const double _maxHeightRatio = 0.6;

  final TimeshiftUnavailableReason? reason;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final TimeshiftUnavailableReason? reason = this.reason;
    return Expanded(
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (reason != null)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: constraints.maxHeight * _maxHeightRatio,
                  ),
                  child: SingleChildScrollView(
                    primary: false,
                    child: _buildNotice(context, reason),
                  ),
                ),
              Expanded(child: child),
            ],
          );
        },
      ),
    );
  }

  Widget _buildNotice(BuildContext context, TimeshiftUnavailableReason reason) {
    final (String title, String body) = switch (reason) {
      TimeshiftUnavailableReason.notLoggedIn => (
        AppStrings.timeshift.unavailableNotLoggedInTitle,
        AppStrings.timeshift.unavailableNotLoggedInBody,
      ),
      TimeshiftUnavailableReason.notWatchable => (
        AppStrings.timeshift.unavailableNotWatchableTitle,
        AppStrings.timeshift.unavailableNotWatchableBody,
      ),
      TimeshiftUnavailableReason.failed => (
        AppStrings.timeshift.unavailableFailedTitle,
        AppStrings.timeshift.unavailableFailedBody,
      ),
    };
    final ThemeData theme = Theme.of(context);
    // One live region with the whole text, so a screen reader reads the
    // reason and the next step out when the notice appears.
    return Semantics(
      key: const Key('timeshift-unavailable-notice'),
      container: true,
      liveRegion: true,
      label: '$title\n$body',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(body, style: theme.textTheme.bodyMedium),
          ],
        ),
      ),
    );
  }
}
