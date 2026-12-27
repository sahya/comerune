import 'package:flutter/material.dart';

import '../../application/timeshift_fetch/timeshift_fetch_controller.dart';
import '../strings/app_strings.dart';

class TimeshiftFetchPanel extends StatelessWidget {
  const TimeshiftFetchPanel({
    super.key,
    required this.controller,
    required this.onFetch500,
    required this.onFetch1000,
    required this.onFetchAll,
    required this.onCancel,
    required this.onRetry,
    this.isStatsOpen = false,
    this.onToggleStats,
  });

  final TimeshiftFetchController controller;
  final VoidCallback onFetch500;
  final VoidCallback onFetch1000;
  final VoidCallback onFetchAll;
  final VoidCallback onCancel;
  final VoidCallback onRetry;

  /// Whether the stats of the fetched comments are open. Decides what the
  /// stats button says.
  final bool isStatsOpen;

  /// Opens the stats of the fetched comments, or closes them when
  /// [isStatsOpen]. Null when there is nothing to count; the button is then
  /// hidden.
  final VoidCallback? onToggleStats;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, _) {
        return _buildContent(context);
      },
    );
  }

  Widget _buildContent(BuildContext context) {
    final TimeshiftFetchStatus status = controller.status;
    final bool isFetching = status == TimeshiftFetchStatus.fetching;
    final bool hasMore = controller.hasMore;
    final int totalFetched = controller.totalFetched;

    if (status == TimeshiftFetchStatus.idle) {
      return const SizedBox.shrink();
    }

    // Issue #1068: a full timeline cannot show older comments, so the fetch
    // buttons are hidden once the limit is reached. The fetch has stopped
    // there, so the stats of what is shown can be opened as after
    // "completed".
    final bool showsFetchButtons =
        hasMore &&
        !isFetching &&
        status != TimeshiftFetchStatus.error &&
        status != TimeshiftFetchStatus.limitReached;
    final bool showsStatsButton =
        onToggleStats != null &&
        (status == TimeshiftFetchStatus.paused ||
            status == TimeshiftFetchStatus.completed ||
            status == TimeshiftFetchStatus.limitReached);
    final bool showsLimitNotice = status == TimeshiftFetchStatus.limitReached;

    return Container(
      // The stats button is tall enough by itself, so the row it is in needs
      // no padding.
      padding: EdgeInsets.fromLTRB(
        12,
        showsStatsButton ? 0 : 6,
        12,
        showsStatsButton && !showsFetchButtons && !showsLimitNotice ? 0 : 6,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor, width: 0.5),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _buildStatusRow(
            context,
            status,
            totalFetched,
            showsStatsButton: showsStatsButton,
          ),
          if (isFetching && controller.isFetchingAll)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          if (isFetching && !controller.isFetchingAll)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(),
            ),
          if (showsLimitNotice) _buildLimitNotice(context),
          if (status == TimeshiftFetchStatus.error) _buildErrorRow(context),
          if (showsFetchButtons) _buildFetchButtons(context),
          if (isFetching) _buildCancelButton(context),
        ],
      ),
    );
  }

  Widget _buildStatusRow(
    BuildContext context,
    TimeshiftFetchStatus status,
    int totalFetched, {
    required bool showsStatsButton,
  }) {
    final String statusText;
    final IconData icon;

    switch (status) {
      case TimeshiftFetchStatus.fetching:
        statusText = AppStrings.timeshift.fetching(totalFetched);
        icon = Icons.downloading;
      case TimeshiftFetchStatus.paused:
        statusText = AppStrings.timeshift.fetchedCount(totalFetched);
        icon = Icons.pause_circle_outline;
      case TimeshiftFetchStatus.completed:
        statusText = AppStrings.timeshift.fetchComplete(totalFetched);
        icon = Icons.check_circle_outline;
      case TimeshiftFetchStatus.limitReached:
        // Not totalFetched: the last batch can go past the limit, and the
        // comments past it were dropped.
        statusText = AppStrings.timeshift.fetchLimitReached(
          timeshiftTimelineCapacity,
        );
        icon = Icons.info_outline;
      case TimeshiftFetchStatus.error:
        statusText = AppStrings.timeshift.fetchError;
        icon = Icons.error_outline;
      case TimeshiftFetchStatus.idle:
        statusText = '';
        icon = Icons.hourglass_empty;
    }

    final Color color = Theme.of(context).colorScheme.onSurfaceVariant;

    final Widget statusLabel = Row(
      children: <Widget>[
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Expanded(
          child: Semantics(
            container: true,
            // Announces the result, but not every step of a fetch.
            liveRegion: status != TimeshiftFetchStatus.fetching,
            child: Text(
              statusText,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
        ),
      ],
    );
    if (!showsStatsButton) {
      return statusLabel;
    }

    final Widget statsButton = TextButton.icon(
      key: const Key('timeshift-toggle-stats'),
      style: TextButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      onPressed: onToggleStats,
      icon: const Icon(Icons.bar_chart, size: 18),
      label: Text(
        isStatsOpen
            ? AppStrings.timeshift.closeStats
            : AppStrings.timeshift.showStats,
      ),
    );
    // Beside the button, large text would break in the middle of a word.
    if (MediaQuery.textScalerOf(context).scale(10) > 15) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[statusLabel, statsButton],
        ),
      );
    }
    return Row(
      children: <Widget>[
        Expanded(child: statusLabel),
        statsButton,
      ],
    );
  }

  Widget _buildFetchButtons(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _FetchButton(
              key: const Key('timeshift-fetch-500'),
              label: AppStrings.timeshift.fetch500,
              onPressed: onFetch500,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _FetchButton(
              key: const Key('timeshift-fetch-1000'),
              label: AppStrings.timeshift.fetch1000,
              onPressed: onFetch1000,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _FetchButton(
              key: const Key('timeshift-fetch-all'),
              label: AppStrings.timeshift.fetchAll,
              onPressed: onFetchAll,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCancelButton(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton(
          key: const Key('timeshift-cancel'),
          onPressed: onCancel,
          child: Text(AppStrings.timeshift.cancel),
        ),
      ),
    );
  }

  /// Says why the fetch buttons are gone. On its own line, because beside
  /// the stats button it would wrap to several lines on a narrow screen.
  Widget _buildLimitNotice(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Text(
        AppStrings.timeshift.limitReachedNotice,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildErrorRow(BuildContext context) {
    // Issue #639 cause 5: retryable=false なエラー（権限不足など）では
    // 同じ URL の再試行で状況が変わらないので、誤誘導を避けるため
    // リトライボタン自体を表示しない代わりに注意書きを出す。
    final bool isRetryable = controller.lastError?.retryable ?? true;

    if (!isRetryable) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            AppStrings.timeshift.nonRetryableNotice,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          key: const Key('timeshift-retry'),
          onPressed: onRetry,
          icon: const Icon(Icons.refresh, size: 16),
          label: Text(AppStrings.timeshift.retry),
        ),
      ),
    );
  }
}

class _FetchButton extends StatelessWidget {
  const _FetchButton({super.key, required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton.tonal(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.padded,
        textStyle: Theme.of(context).textTheme.labelSmall,
      ),
      child: Text(label),
    );
  }
}
