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
                  child: _Notice(reason: reason),
                ),
              Expanded(child: child),
            ],
          );
        },
      ),
    );
  }
}

class _Notice extends StatefulWidget {
  const _Notice({required this.reason});

  final TimeshiftUnavailableReason reason;

  @override
  State<_Notice> createState() => _NoticeState();
}

class _NoticeState extends State<_Notice> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (String title, String body) = switch (widget.reason) {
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
    // The background and the line keep a half-visible last line apart from the
    // first row of the list. The scrollbar shows only when there is more to
    // read.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        border: Border(
          bottom: BorderSide(color: theme.dividerColor, width: 0.5),
        ),
      ),
      child: Scrollbar(
        controller: _scrollController,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _scrollController,
          child: _buildText(theme, title, body),
        ),
      ),
    );
  }

  Widget _buildText(ThemeData theme, String title, String body) {
    // One live region with the whole text, so a screen reader reads the
    // reason and the next step out when the notice appears.
    return Semantics(
      key: const Key('timeshift-unavailable-notice'),
      container: true,
      liveRegion: true,
      label: '$title\n$body',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.all(12),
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
