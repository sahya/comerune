import 'package:flutter/material.dart';

import '../../domain/matchers/ng_matcher.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/app_settings.dart';
import '../../domain/models/ng_display_subcategory.dart';
import '../theme/app_theme.dart';
import 'comment_row_parts.dart';
import 'display_subcategory_warning_dialog.dart';

class PinnedCommentsSection extends StatelessWidget {
  const PinnedCommentsSection({
    super.key,
    required this.pinnedMessages,
    required this.themeColors,
    required this.showUserName,
    required this.fontSize,
    required this.resolveDisplayName,
    required this.userColorMap,
    required this.onUnpin,
    this.beginAt,
    this.commentTwoLineEnabled = false,
    this.commentTwoLineMetaFontPercent = commentTwoLineMetaFontPercentDefault,
    this.showCommentNo = false,
    this.textScaler = TextScaler.noScaling,
    this.ngMatcher,
    this.normalizedSearchQuery,
  });

  final List<AppMessage> pinnedMessages;
  final AppThemeColors themeColors;
  final bool showUserName;
  final double fontSize;
  final String? Function(AppMessage) resolveDisplayName;
  final Map<String, int> userColorMap;
  final void Function(String messageId) onUnpin;
  final DateTime? beginAt;
  final bool commentTwoLineEnabled;
  final int commentTwoLineMetaFontPercent;
  // Issue #784. Plumbed through so the pinned panel and the inline list
  // present the comment number consistently — see [PinnedCommentRow].
  final bool showCommentNo;
  final TextScaler textScaler;
  final NgMatcher? ngMatcher;

  /// Issue #471. When non-null and non-empty, matched substrings inside
  /// each pinned comment body are highlighted with the same decoration as
  /// the inline list. Already normalized via [normalizeForSearch] on the
  /// parent side.
  final String? normalizedSearchQuery;

  @override
  Widget build(BuildContext context) {
    if (pinnedMessages.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: themeColors.pinnedMessageBackground,
        border: Border(
          bottom: BorderSide(
            color: themeColors.subtleTextColor.withValues(alpha: 0.3),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.push_pin,
                  size: 14,
                  color: themeColors.subtleTextColor,
                ),
                const SizedBox(width: 4),
                Text(
                  'ピン留め',
                  style: TextStyle(
                    fontSize: 12,
                    color: themeColors.subtleTextColor,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
          for (final AppMessage message in pinnedMessages)
            PinnedCommentRow(
              key: Key('pinned-row-${message.id}'),
              message: message,
              themeColors: themeColors,
              resolvedUserName: resolveDisplayName(message),
              showUserName: showUserName,
              fontSize: fontSize,
              commentTwoLineEnabled: commentTwoLineEnabled,
              commentTwoLineMetaFontPercent: commentTwoLineMetaFontPercent,
              showCommentNo: showCommentNo,
              userColor:
                  message.userId != null &&
                      userColorMap.containsKey(message.userId!)
                  ? colorFromARGB32(userColorMap[message.userId!]!)
                  : null,
              onUnpin: () => onUnpin(message.id),
              beginAt: beginAt,
              textScaler: textScaler,
              ngMatcher: ngMatcher,
              normalizedSearchQuery: normalizedSearchQuery,
            ),
        ],
      ),
    );
  }
}

class PinnedCommentRow extends StatelessWidget {
  const PinnedCommentRow({
    super.key,
    required this.message,
    required this.themeColors,
    this.resolvedUserName,
    this.showUserName = true,
    required this.fontSize,
    this.commentTwoLineEnabled = false,
    this.commentTwoLineMetaFontPercent = commentTwoLineMetaFontPercentDefault,
    this.showCommentNo = false,
    this.userColor,
    required this.onUnpin,
    this.beginAt,
    this.textScaler = TextScaler.noScaling,
    this.ngMatcher,
    this.normalizedSearchQuery,
  });

  final AppMessage message;
  final AppThemeColors themeColors;
  final String? resolvedUserName;
  final bool showUserName;
  final double fontSize;
  final bool commentTwoLineEnabled;
  final int commentTwoLineMetaFontPercent;

  /// Issue #784. Mirrors the value passed into the inline `CommentRow` so
  /// the pinned panel keeps the comment-number prefix consistent with the
  /// list-row presentation.
  final bool showCommentNo;

  final Color? userColor;
  final VoidCallback onUnpin;
  final DateTime? beginAt;

  /// Forwarded text scaler so the badge icon scales with the user's
  /// accessibility font settings, matching the row rendered by
  /// [CommentRow.textScaler].
  final TextScaler textScaler;

  /// Optional matcher. See [CommentRow.ngMatcher]. Pinned rows use the
  /// pinned-specific semantics label so screen-reader users can tell a
  /// read-skipped pinned comment apart from a read-skipped inline comment.
  final NgMatcher? ngMatcher;

  /// Issue #471. Already-normalized search query forwarded from the
  /// parent. When non-null and non-empty, matched substrings in the pinned
  /// body are highlighted with the same decoration as the inline list.
  /// Read-skipped pinned bodies (NG match) intentionally skip highlighting
  /// because the body is dimmed to ~30% opacity and we do not want to fight
  /// the dimming with a high-contrast background swatch.
  final String? normalizedSearchQuery;

  @override
  Widget build(BuildContext context) {
    final bool useTwoLine = commentTwoLineEnabled && showUserName;
    // Operator (運営) rows must keep the theme's operator text color even when
    // pinned; the per-user [userColor] is null for operator messages because
    // they normalize with userId=null, which previously caused the red
    // "warning" tone to degrade to the default text color inside the pinned
    // panel.
    final Color? effectiveUserColor = message.type == AppMessageType.operator
        ? themeColors.operatorTextColor
        : userColor;

    final NgDisplaySubcategory? matchedSubcategory = ngMatcher
        ?.match(message.content)
        ?.matchedSubcategory;

    Widget body;
    if (useTwoLine) {
      body = _buildTwoLinePinned(context, matchedSubcategory);
    } else {
      body = _buildSingleLinePinned(
        context,
        effectiveUserColor,
        matchedSubcategory,
      );
    }

    Widget row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Row(
        children: <Widget>[
          Expanded(child: body),
          SizedBox(
            width: 32,
            height: 32,
            child: IconButton(
              key: Key('unpin-button-${message.id}'),
              onPressed: onUnpin,
              padding: EdgeInsets.zero,
              iconSize: 16,
              icon: Icon(Icons.close, color: themeColors.subtleTextColor),
            ),
          ),
        ],
      ),
    );

    if (matchedSubcategory != null) {
      row = MergeSemantics(
        child: Semantics(
          label:
              '読み上げ対象外のコメント（ピン留め）。'
              '${displaySubcategoryLabel(matchedSubcategory)}を含みます',
          child: row,
        ),
      );
    }
    return row;
  }

  Widget _buildSingleLinePinned(
    BuildContext context,
    Color? effectiveUserColor,
    NgDisplaySubcategory? matchedSubcategory,
  ) {
    final TextStyle bodyStyle = TextStyle(
      fontSize: fontSize,
      color: effectiveUserColor,
    );
    final bool hasQuery =
        normalizedSearchQuery != null && normalizedSearchQuery!.isNotEmpty;
    if (matchedSubcategory == null) {
      if (!hasQuery) {
        final String lineText = commentLineText(
          message: message,
          showUserName: showUserName,
          resolvedUserName: resolvedUserName,
          beginAt: beginAt,
          showCommentNo: showCommentNo,
        );
        return Text(lineText, style: bodyStyle);
      }
      // Issue #471. Search active → split meta-prefix from body so the
      // matched substring inside the body can be highlighted. We reuse
      // [commentLineText] with [contentOverride] = '' for the meta
      // formatting so the prefix stays in lock-step with the no-query
      // path (operator handling, anonymous, comment-no, etc.).
      final String metaPrefix = commentLineText(
        message: message,
        showUserName: showUserName,
        resolvedUserName: resolvedUserName,
        contentOverride: '',
        beginAt: beginAt,
        showCommentNo: showCommentNo,
      );
      final TextStyle matchStyle = searchMatchStyle(
        context,
      ).copyWith(fontSize: fontSize);
      return Text.rich(
        TextSpan(
          children: <InlineSpan>[
            TextSpan(text: metaPrefix, style: bodyStyle),
            ...buildHighlightedContent(
              message.content,
              normalizedSearchQuery,
              bodyStyle,
              matchStyle,
            ),
          ],
        ),
      );
    }
    // Only the body content is dimmed; timestamp + display name stay at
    // full contrast so the row still reads as a legitimate pinned message.
    // Reuse [commentLineText] with an empty body so the meta formatting
    // stays in lock-step with the unmatched path — any future change to
    // [commentLineText] (operator handling, anonymous, etc.) propagates
    // here automatically instead of drifting.
    //
    // Read-skipped (NG-matched) bodies intentionally skip search-match
    // highlighting: the body is rendered at ~30% opacity and a high-
    // contrast highlight swatch would visually fight that dimming. The
    // user can still locate the row because the row remains visible
    // (filter passed it) and the meta line is unaffected.
    final String metaPrefix = commentLineText(
      message: message,
      showUserName: showUserName,
      resolvedUserName: resolvedUserName,
      contentOverride: '',
      beginAt: beginAt,
      showCommentNo: showCommentNo,
    );
    return Text.rich(
      TextSpan(
        children: <InlineSpan>[
          buildReadSkippedBadgeSpan(
            fontSize: fontSize,
            textScaler: textScaler,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const TextSpan(text: ' '),
          TextSpan(text: metaPrefix, style: bodyStyle),
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: Opacity(
              opacity: readSkippedBodyOpacity,
              child: Text(message.content, style: bodyStyle),
            ),
          ),
        ],
      ),
    );
  }

  /// Builds a two-line layout for a pinned comment.
  ///
  /// Shares the same font ratio constants as
  /// `_buildTwoLineComment` in `comment_row.dart` but uses a simpler layout
  /// because pinned rows don't support star-prefix hiding or hidden state.
  Widget _buildTwoLinePinned(
    BuildContext context,
    NgDisplaySubcategory? matchedSubcategory,
  ) {
    final String timestamp = formatHms(message.timestamp, beginAt: beginAt);
    final double metaFontSize = resolveTwoLineMetaFontSize(
      fontSize,
      commentTwoLineMetaFontPercent,
    );
    final Color metaColor = themeColors.subtleTextColor;
    // Operator rows use the theme's operator text color (typically red) for
    // the body and the displayName label, matching CommentRow behavior so
    // the "warning" semantic survives the pin action.
    final Color? effectiveUserColor = message.type == AppMessageType.operator
        ? themeColors.operatorTextColor
        : userColor;

    // Use the shared display-name resolver so operator (運営) rows that
    // normalize with userId=null still render their label.
    final String? displayName = displayNameForMessage(
      message,
      resolvedUserName: resolvedUserName,
    );

    final List<InlineSpan> metaSpans = <InlineSpan>[];
    // Badge uses the body [fontSize] (not the smaller [metaFontSize]) so
    // the read-skipped affordance stays equally readable in 2-line pinned
    // layout; see the matching rationale in
    // `_buildTwoLineComment` in `comment_row.dart`.
    if (matchedSubcategory != null) {
      metaSpans.add(
        buildReadSkippedBadgeSpan(
          fontSize: fontSize,
          textScaler: textScaler,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
      metaSpans.add(const TextSpan(text: ' '));
    }
    metaSpans.addAll(
      buildMetaSpans(
        timestamp: timestamp,
        showUserName: true,
        displayName: displayName,
        timestampFontSize: metaFontSize,
        idFontSize: metaFontSize,
        timestampColor: metaColor,
        idColor: metaColor,
        effectiveUserColor: effectiveUserColor,
        hidden: false,
        showCommentNo: showCommentNo,
        commentNo: message.commentNo,
      ),
    );

    final TextStyle bodyStyle = TextStyle(
      fontSize: fontSize,
      color: effectiveUserColor,
    );
    final bool hasQuery =
        normalizedSearchQuery != null && normalizedSearchQuery!.isNotEmpty;
    // Issue #471: when search is active and the row is not read-skipped,
    // highlight matches inside the body. Read-skipped bodies skip the
    // highlight for the same reason as in [_buildSingleLinePinned] —
    // the dimming would fight a high-contrast highlight swatch.
    Widget bodyText;
    if (hasQuery && matchedSubcategory == null) {
      final TextStyle matchStyle = searchMatchStyle(
        context,
      ).copyWith(fontSize: fontSize);
      bodyText = Text.rich(
        TextSpan(
          children: buildHighlightedContent(
            message.content,
            normalizedSearchQuery,
            bodyStyle,
            matchStyle,
          ),
        ),
      );
    } else {
      bodyText = Text(message.content, style: bodyStyle);
    }
    if (matchedSubcategory != null) {
      bodyText = Opacity(opacity: readSkippedBodyOpacity, child: bodyText);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text.rich(TextSpan(children: metaSpans)),
        const SizedBox(height: 2),
        bodyText,
      ],
    );
  }
}
