import 'dart:async';

import 'package:flutter/material.dart';

import '../../domain/comment_log/recent_broadcast_stats.dart';
import '../../domain/connection/connection_supervisor.dart';
import '../../domain/utils/elapsed_formatter.dart';
import '../theme/app_theme.dart';

String _formatHmsOrDash(DateTime? value, {DateTime? beginAt}) {
  if (value == null) {
    return '-';
  }

  return formatCommentTime(value, beginAt: beginAt);
}

class StatusBar extends StatefulWidget {
  const StatusBar({
    super.key,
    required this.lv,
    required this.supervisor,
    required this.debugMode,
    this.broadcasterUserId,
    this.beginAt,
    this.endedAt,
    required this.themeColors,
    this.statisticsEnabled = false,
    this.statisticsViewerCommentEnabled = true,
    this.statisticsActiveUserEnabled = true,
    this.viewerCount,
    this.totalCommentCount = 0,
    this.activeUserCount = 0,
    this.recentBroadcastStats,
    this.onShowRecentBroadcastStats,
  });

  final String lv;
  final ConnectionSupervisor supervisor;
  final bool debugMode;
  final String? broadcasterUserId;
  final DateTime? beginAt;

  /// Freezes the elapsed display at this moment. Non-null once the broadcast
  /// has ended or been stopped; null while the broadcast is still active.
  final DateTime? endedAt;
  final AppThemeColors themeColors;
  final bool statisticsEnabled;
  final bool statisticsViewerCommentEnabled;
  final bool statisticsActiveUserEnabled;
  final int? viewerCount;
  final int totalCommentCount;
  final int activeUserCount;

  /// Issue #767: optional snapshot of the previous broadcast's stats.
  /// When non-null and the bar is expanded, a "直前の統計を見る" entry is
  /// rendered. The caller is expected to pre-filter this to null when no
  /// snapshot exists or when the snapshot's lv equals the current lv (so
  /// we never link to "this broadcast" as its own previous entry).
  final RecentBroadcastStats? recentBroadcastStats;

  /// Issue #767: invoked when the user taps the "直前の統計を見る" entry.
  /// Required when [recentBroadcastStats] is non-null; null otherwise.
  final VoidCallback? onShowRecentBroadcastStats;

  @override
  State<StatusBar> createState() => _StatusBarState();
}

class _StatusBarState extends State<StatusBar> {
  bool _collapsed = false;
  Timer? _autoCollapseTimer;
  Timer? _elapsedTimer;

  bool get _shouldTickElapsed =>
      widget.beginAt != null && widget.endedAt == null;

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() {});
      }
    });
  }

  @override
  void initState() {
    super.initState();
    // Issue #767: 直前の統計ボタンが表示される放送ではユーザーが導線に
    // 気付くまでに時間がかかるため、自動折りたたみをスキップする。それ
    // 以外は従来通り 1500ms で折りたたむ（縦方向の節約）。
    if (widget.recentBroadcastStats == null ||
        widget.onShowRecentBroadcastStats == null) {
      _autoCollapseTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) {
          setState(() {
            _collapsed = true;
          });
        }
      });
    }
    if (_shouldTickElapsed) {
      _startElapsedTimer();
    }
  }

  @override
  void didUpdateWidget(covariant StatusBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool beginChanged = oldWidget.beginAt != widget.beginAt;
    final bool endedChanged = oldWidget.endedAt != widget.endedAt;
    if (beginChanged || endedChanged) {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
      if (_shouldTickElapsed) {
        _startElapsedTimer();
      }
    }
  }

  @override
  void dispose() {
    _autoCollapseTimer?.cancel();
    _elapsedTimer?.cancel();
    super.dispose();
  }

  String? _elapsedLabel() =>
      formatElapsed(widget.beginAt, endAt: widget.endedAt);

  void _toggle() {
    setState(() {
      _collapsed = !_collapsed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final Color wifiColor =
        widget.supervisor.wifiIndicatorColor == WifiIndicatorColor.green
        ? widget.themeColors.statusConnected
        : widget.themeColors.statusDisconnected;

    return Semantics(
      button: true,
      label: _collapsed ? 'ステータスバーを展開' : 'ステータスバーを折りたたみ',
      child: GestureDetector(
        onTap: _toggle,
        child: AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          alignment: Alignment.topCenter,
          child: Container(
            width: double.infinity,
            color: widget.themeColors.statusBarBackground,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.wifi,
                      key: const Key('status-wifi-icon'),
                      color: wifiColor,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'lv: ${widget.lv}',
                        key: const Key('status-lv'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (_elapsedLabel() case final String elapsed) ...<Widget>[
                      const SizedBox(width: 8),
                      Text(
                        elapsed,
                        key: const Key('status-elapsed'),
                        style: TextStyle(
                          fontSize: 12,
                          color: widget.themeColors.subtleTextColor,
                        ),
                      ),
                    ],
                    const Spacer(),
                    Icon(
                      _collapsed
                          ? Icons.keyboard_arrow_down
                          : Icons.keyboard_arrow_up,
                      size: 16,
                      color: widget.themeColors.subtleTextColor,
                    ),
                  ],
                ),
                if (!_collapsed) ...<Widget>[
                  if (widget.statisticsEnabled) ...<Widget>[
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      children: <Widget>[
                        if (widget.statisticsViewerCommentEnabled) ...<Widget>[
                          // リスナー (viewer count) is sourced from
                          // NDGR `NicoliveMessage.statistics.viewers`,
                          // which the proto decoder does not yet
                          // extract (tracked in Issue #724). Hide the
                          // row entirely until that field lands so that
                          // we never surface a "-" placeholder that the
                          // user mistakes for a real "0 listeners".
                          if (widget.viewerCount != null)
                            Text(
                              'リスナー: ${widget.viewerCount}',
                              key: const Key('status-viewer-count'),
                            ),
                          Text(
                            'コメント: ${widget.totalCommentCount}',
                            key: const Key('status-comment-count'),
                          ),
                        ],
                        if (widget.statisticsActiveUserEnabled)
                          Text(
                            '5分アクティブ: ${widget.activeUserCount}',
                            key: const Key('status-active-user-count'),
                          ),
                      ],
                    ),
                  ],
                  // Issue #767: 直前1件の統計への動線。スナップショット
                  // が無い／初回放送時は当該行ごと描画しない（暫定 UI を
                  // 残さない方針）。視聴セッションは callback 受け側で
                  // フィルタされるためここに到達しない。
                  // 注: 通常はステータスバーが 1500ms で自動折りたたまれる
                  // が、本ボタンが表示される放送では initState 側で
                  // _autoCollapseTimer をスキップしてユーザーが導線に
                  // 気付ける時間を確保している。
                  if (widget.recentBroadcastStats != null &&
                      widget.onShowRecentBroadcastStats != null) ...<Widget>[
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Semantics(
                        button: true,
                        label: _recentBroadcastStatsSemanticsLabel(
                          widget.recentBroadcastStats!,
                        ),
                        child: TextButton.icon(
                          key: const Key('show-recent-broadcast-stats-button'),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 0,
                            ),
                            minimumSize: const Size(0, 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(Icons.bar_chart, size: 16),
                          // ConstrainedBox で max width を制限し、長尺タイトル
                          // でステータスバー高さが膨らむのを防ぐ。
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 240),
                            child: Text(
                              _recentBroadcastStatsButtonLabel(
                                widget.recentBroadcastStats!,
                              ),
                              style: const TextStyle(fontSize: 12),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                          onPressed: widget.onShowRecentBroadcastStats,
                        ),
                      ),
                    ),
                  ],
                  if (widget.debugMode) ...<Widget>[
                    const SizedBox(height: 4),
                    // 放送者ID / 最終受信 / 再接続 are debug-only
                    // metadata; collapse them onto a single Wrap row so
                    // the comment list keeps as much vertical space as
                    // possible (UX request, screenshot dated
                    // 2026-04-25).
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      children: <Widget>[
                        if (widget.broadcasterUserId != null)
                          Text(
                            '放送者ID: ${widget.broadcasterUserId}',
                            key: const Key('status-broadcaster-user-id'),
                            style: TextStyle(
                              fontSize: 12,
                              color: widget.themeColors.subtleTextColor,
                            ),
                          ),
                        Text(
                          '最終受信: ${_formatHmsOrDash(widget.supervisor.lastReceivedAt)}',
                          key: const Key('status-last-received'),
                          style: TextStyle(
                            fontSize: 12,
                            color: widget.themeColors.subtleTextColor,
                          ),
                        ),
                        Text(
                          '再接続: ${widget.supervisor.reconnectCount}回',
                          key: const Key('status-reconnect-count'),
                          style: TextStyle(
                            fontSize: 12,
                            color: widget.themeColors.subtleTextColor,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Issue #767: button label for the "直前1件の統計" entry. Compact form
/// preferred so the status bar does not balloon vertically. Uses the
/// previous broadcast's title when available, falling back to the lv.
///
/// Title is hard-truncated at 40 chars in addition to the `Text` overflow
/// ellipsis (defense-in-depth against pathological titles).
String _recentBroadcastStatsButtonLabel(RecentBroadcastStats snapshot) {
  final String? title = snapshot.programTitle;
  if (title != null && title.trim().isNotEmpty) {
    final String safe = _truncateForUi(title.trim(), 40);
    return '直前の統計を見る: $safe';
  }
  return '直前の統計を見る (${snapshot.lv})';
}

/// Screen-reader label that omits the visual ellipsis trick and keeps the
/// statement form ("直前の放送の統計を表示します") so VoiceOver / TalkBack
/// reads it as a button purpose, not a fragment.
String _recentBroadcastStatsSemanticsLabel(RecentBroadcastStats snapshot) {
  final String? title = snapshot.programTitle?.trim();
  final String suffix = (title != null && title.isNotEmpty)
      ? '：${_truncateForUi(title, 40)}'
      : '（${snapshot.lv}）';
  return '直前の放送の統計を表示する$suffix';
}

String _truncateForUi(String input, int maxChars) {
  if (input.length <= maxChars) {
    return input;
  }
  return '${input.substring(0, maxChars)}…';
}
