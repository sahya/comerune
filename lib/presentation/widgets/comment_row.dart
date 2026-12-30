import 'package:flutter/material.dart';

import '../../domain/matchers/ng_matcher.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/app_settings.dart';
import '../../domain/models/ng_display_subcategory.dart';
import '../../domain/utils/url_extractor.dart';
import '../theme/app_theme.dart';
import 'comment_row_parts.dart';
import 'display_subcategory_warning_dialog.dart';

const String kLegacyUnsupportedFormatMessage = 'legacy: 未対応フォーマット';

// '☆' marks comments hidden from display by the star-prefix filter.
const String _kStarPrefix = '☆';

bool hasStarPrefix(String content) => content.startsWith(_kStarPrefix);

/// Zebra striping: background tint opacity applied to odd-indexed rows.
const double _zebraStripingAlpha = 0.04;

/// Single source of truth for the "emphasize gift / nicoad" decision so
/// that background color and leading icon stay in sync.
///
/// Returns `true` only when [message] is a gift / nicoad message and the
/// user-facing emphasize toggle ([emphasize]) is on.
///
/// Implemented as a file-private top-level pure function so it can be
/// unit-tested without building a widget tree. Keep it pure: it must not
/// touch `BuildContext`, state, or global configuration — callers are
/// expected to resolve the `emphasize` flag from their own scope.
bool _shouldEmphasizeGiftNicoad(AppMessage message, {required bool emphasize}) {
  if (!emphasize) {
    return false;
  }
  return message.type == AppMessageType.gift ||
      message.type == AppMessageType.nicoad;
}

/// Sentinel wrapper for the cached "matched subcategory" verdict.
///
/// A plain `NgDisplaySubcategory?` field cannot distinguish "not yet
/// computed" from "computed and known to be null (no match)": both are
/// represented as null. Wrapping the verdict in a small holder lets the
/// state class store `null` for "uncomputed" and a `_SubcategoryCache`
/// instance (with `value == null`) for "computed and no match".
class _SubcategoryCache {
  const _SubcategoryCache(this.value);

  final NgDisplaySubcategory? value;
}

class CommentRow extends StatefulWidget {
  const CommentRow({
    required this.message,
    required this.themeColors,
    this.resolvedUserName,
    this.showUserName = true,
    required this.fontSize,
    this.textScaler = TextScaler.noScaling,
    this.starPrefixHidingEnabled = false,
    this.commentTwoLineEnabled = false,
    this.commentTwoLineMetaFontPercent = commentTwoLineMetaFontPercentDefault,
    this.zebraStripingEnabled = false,
    this.emphasizeGiftNicoadComment = true,
    this.showCommentNo = false,
    this.commentIndex = 0,
    this.userColor,
    this.onLongPress,
    this.onOpenUrl,
    this.beginAt,
    this.ngMatcher,
    this.normalizedSearchQuery,
  });

  final AppMessage message;
  final AppThemeColors themeColors;
  final String? resolvedUserName;
  final bool showUserName;
  final double fontSize;

  /// Forwarded text scaler from the parent. Passed in rather than read from
  /// `MediaQuery.textScalerOf(context)` at build time so that a text scaler
  /// change does not trigger a rebuild of every row in the comment list.
  final TextScaler textScaler;
  final bool starPrefixHidingEnabled;
  final bool commentTwoLineEnabled;
  final int commentTwoLineMetaFontPercent;
  final bool zebraStripingEnabled;

  /// When true and the message is gift/nicoad, render with a shaded
  /// background and a small leading type icon. When false, gift/nicoad rows
  /// render with the same styling as regular chat messages.
  final bool emphasizeGiftNicoadComment;

  /// Issue #784. When true, the meta row prepends `AppMessage.commentNo` in
  /// front of the timestamp. Ignored when `commentNo` is null on the message
  /// (operator / system / forwarded chats).
  final bool showCommentNo;

  final int commentIndex;
  final Color? userColor;
  final VoidCallback? onLongPress;
  final ValueChanged<AppMessage>? onOpenUrl;
  final DateTime? beginAt;

  /// Optional matcher used to detect that this comment is rendered only
  /// because the user opted into a display subcategory (preset match with
  /// `matchedSubcategory != null`). When provided, a "read-skipped" badge
  /// is shown and the body is dimmed so the broadcaster can tell at a
  /// glance that TTS is skipping the row. `null` matches (user-defined NG
  /// or no match) render the row unchanged.
  final NgMatcher? ngMatcher;

  /// Active normalized search query forwarded from the parent screen.
  ///
  /// When non-null and non-empty, matched substrings inside the body are
  /// highlighted with the theme's secondary container colors. Issue #471.
  /// Already normalized via [normalizeForSearch] on the parent side so the
  /// row does not pay the fold cost again.
  final String? normalizedSearchQuery;

  @override
  State<CommentRow> createState() => _CommentRowState();
}

class _CommentRowState extends State<CommentRow> {
  bool _revealed = false;

  /// Cached URL matches for [widget.message.content].
  ///
  /// Computed lazily on demand and invalidated whenever the row is recycled
  /// for a different [AppMessage] (tracked via [didUpdateWidget]). Avoiding a
  /// fresh regex scan on every rebuild keeps comment list scrolling cheap,
  /// since [CommentRow] is rebuilt on every frame when new messages arrive.
  List<UrlMatch>? _cachedUrlMatches;

  /// Cached preset-subcategory match for [widget.message.content].
  ///
  /// `null` (the default) means "not yet computed"; once resolved the cache
  /// holds a [_SubcategoryCache] describing either a real match or the
  /// "no match" verdict. Keyed implicitly by `(message.id, ngMatcher)` —
  /// invalidated in [didUpdateWidget] whenever either changes so a row
  /// recycled for a new message or after a settings-driven matcher rebuild
  /// re-evaluates cleanly.
  _SubcategoryCache? _cachedSubcategory;

  bool get _isStarHidden =>
      widget.starPrefixHidingEnabled &&
      hasStarPrefix(widget.message.content) &&
      !_revealed;

  List<UrlMatch> _resolveUrlMatches() {
    return _cachedUrlMatches ??= findUrls(widget.message.content);
  }

  /// Resolves the preset subcategory associated with this row, or `null`
  /// when the row should render unchanged. Returns `null` for:
  ///   * rows with no matcher attached,
  ///   * rows whose content does not match any entry,
  ///   * rows that matched a user-defined NG word (matchedSubcategory is
  ///     null — per the v1 contract, user words always block both display
  ///     and speech so the badge would be redundant),
  ///   * star-prefix-hidden rows (they already render a placeholder body;
  ///     adding a badge would leak that the original matched something).
  NgDisplaySubcategory? _resolveMatchedSubcategory() {
    if (_isStarHidden) {
      return null;
    }
    final NgMatcher? matcher = widget.ngMatcher;
    if (matcher == null) {
      return null;
    }
    final _SubcategoryCache cache = _cachedSubcategory ??= _SubcategoryCache(
      matcher.match(widget.message.content)?.matchedSubcategory,
    );
    return cache.value;
  }

  @override
  void didUpdateWidget(covariant CommentRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id) {
      _revealed = false;
      _cachedUrlMatches = null;
      _cachedSubcategory = null;
    } else if (oldWidget.message.content != widget.message.content) {
      _cachedUrlMatches = null;
      _cachedSubcategory = null;
    } else if (!identical(oldWidget.ngMatcher, widget.ngMatcher)) {
      _cachedSubcategory = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool hidden = _isStarHidden;
    // URL detection is skipped for hidden (star-prefixed) comments because
    // the rendered body is the placeholder, not the original text.
    final List<UrlMatch> urlMatches = hidden
        ? const <UrlMatch>[]
        : _resolveUrlMatches();
    final bool hasUrl = urlMatches.isNotEmpty;
    final NgDisplaySubcategory? matchedSubcategory =
        _resolveMatchedSubcategory();
    final Color? specialBg = _backgroundColor(widget.message);
    final Color? effectiveBg =
        specialBg ??
        (widget.zebraStripingEnabled && widget.commentIndex.isOdd
            ? Theme.of(
                context,
              ).colorScheme.onSurface.withValues(alpha: _zebraStripingAlpha)
            : null);

    VoidCallback? onTap;
    if (hidden) {
      onTap = () => setState(() => _revealed = true);
    } else if (hasUrl && widget.onOpenUrl != null) {
      onTap = () => widget.onOpenUrl!.call(widget.message);
    }

    Widget row = Container(
      color: effectiveBg,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: _buildRichCommentLine(
        context,
        hidden,
        urlMatches,
        matchedSubcategory,
      ),
    );

    // Wrap in a single Semantics node so TalkBack/VoiceOver users hear the
    // "read-skipped" state once per row. The child icon badge is excluded
    // from semantics (see [buildReadSkippedBadgeSpan]).
    if (matchedSubcategory != null) {
      row = MergeSemantics(
        child: Semantics(
          label:
              '読み上げ対象外のコメント。'
              '${displaySubcategoryLabel(matchedSubcategory)}を含みます',
          child: row,
        ),
      );
    }

    return GestureDetector(
      key: Key('comment-row-${widget.message.id}'),
      onLongPress: widget.onLongPress,
      onTap: onTap,
      child: row,
    );
  }

  Widget _buildRichCommentLine(
    BuildContext context,
    bool hidden,
    List<UrlMatch> urlMatches,
    NgDisplaySubcategory? matchedSubcategory,
  ) {
    final AppMessage message = widget.message;
    final String timestamp = formatHms(
      message.timestamp,
      beginAt: widget.beginAt,
    );
    final String content = hidden ? 'ネタバレ防止: タップで表示' : message.content;
    final double fontSize = widget.fontSize;
    final Color timestampColor = widget.themeColors.subtleTextColor;
    final Color idColor = widget.themeColors.subtleTextColor;
    // Operator (運営) comments are rendered in the theme's operator text color
    // (typically red) regardless of the per-user color, so broadcaster
    // announcements stand out. (Issue #322)
    final Color? effectiveUserColor = message.type == AppMessageType.operator
        ? widget.themeColors.operatorTextColor
        : widget.userColor;
    const double minSubFontSize = 9.0;
    final double timestampFontSize = hidden
        ? fontSize
        : (fontSize * 0.85).clamp(minSubFontSize, fontSize);
    final double idFontSize = hidden
        ? fontSize
        : (fontSize * 0.9).clamp(minSubFontSize, fontSize);

    // Two-line mode is only useful when the username is shown (line 1 holds
    // timestamp + username). When the username column is hidden, the first
    // line would contain only a timestamp, wasting vertical space -- so fall
    // back to single-line rendering.
    if (widget.commentTwoLineEnabled && widget.showUserName) {
      final double twoLineMetaSize = hidden
          ? fontSize
          : resolveTwoLineMetaFontSize(
              fontSize,
              widget.commentTwoLineMetaFontPercent,
            );
      return _buildTwoLineComment(
        context: context,
        timestamp: timestamp,
        content: content,
        hidden: hidden,
        urlMatches: urlMatches,
        fontSize: fontSize,
        timestampFontSize: twoLineMetaSize,
        idFontSize: twoLineMetaSize,
        timestampColor: timestampColor,
        idColor: idColor,
        effectiveUserColor: effectiveUserColor,
        matchedSubcategory: matchedSubcategory,
      );
    }

    final List<InlineSpan> spans = <InlineSpan>[];
    // Read-skipped badge is inserted before any type icon so the "skipped"
    // state reads as a global row modifier rather than a per-type marker.
    // Icon color uses `onSurfaceVariant` (the theme's canonical subdued
    // foreground) so it remains legible on both the plain background and
    // the zebra stripe tint — unlike `outline`, which is intended for
    // decorative borders and can drop to ~40% luminance on dark themes.
    if (matchedSubcategory != null) {
      spans.add(
        buildReadSkippedBadgeSpan(
          fontSize: fontSize,
          textScaler: widget.textScaler,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
      spans.add(const TextSpan(text: ' '));
    }
    final InlineSpan? leadingIconSpan = _buildLeadingTypeIconSpan(
      context,
      fontSize,
    );
    if (leadingIconSpan != null) {
      spans.add(leadingIconSpan);
      spans.add(const TextSpan(text: ' '));
    }
    spans.addAll(
      buildMetaSpans(
        timestamp: timestamp,
        showUserName: widget.showUserName,
        displayName: widget.showUserName ? _displayNameFor(message) : null,
        timestampFontSize: timestampFontSize,
        idFontSize: idFontSize,
        timestampColor: timestampColor,
        idColor: idColor,
        effectiveUserColor: effectiveUserColor,
        hidden: hidden,
        idFontWeight: FontWeight.w500,
        showCommentNo: widget.showCommentNo,
        commentNo: message.commentNo,
      ),
    );

    final TextStyle contentStyle = TextStyle(
      fontSize: fontSize,
      color: hidden ? Colors.grey : effectiveUserColor,
      fontStyle: hidden ? FontStyle.italic : null,
    );

    spans.add(const TextSpan(text: '  '));
    final List<InlineSpan> contentSpans = _buildContentSpans(
      context: context,
      content: content,
      urlMatches: urlMatches,
      baseStyle: contentStyle,
      // Issue #471: highlight matched substrings inside the body when a
      // search query is active. Hidden bodies (ネタバレ防止) are placeholder
      // text, not the actual content, so skip highlighting for them.
      searchQuery: hidden ? null : widget.normalizedSearchQuery,
    );
    if (matchedSubcategory != null) {
      // Wrap the body in an inline Opacity so timestamp/username stay at
      // full contrast while the content dims. A WidgetSpan is used (rather
      // than splitting the row into a Row) so the row's vertical rhythm
      // and tap target remain identical to non-matched rows.
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: Opacity(
            opacity: readSkippedBodyOpacity,
            child: Text.rich(TextSpan(children: contentSpans)),
          ),
        ),
      );
    } else {
      spans.addAll(contentSpans);
    }

    return Text.rich(TextSpan(children: spans));
  }

  /// Resolves the display name string for the comment-row header.
  ///
  /// Thin instance wrapper around the top-level [displayNameForMessage];
  /// kept here to preserve the existing call sites inside `_CommentRowState`.
  String? _displayNameFor(AppMessage message) {
    return displayNameForMessage(
      message,
      resolvedUserName: widget.resolvedUserName,
    );
  }

  /// Builds a [WidgetSpan] rendering the leading type icon for gift / nicoad
  /// messages. Returns `null` when no leading icon should be rendered (either
  /// emphasis is disabled or the message is not gift/nicoad).
  InlineSpan? _buildLeadingTypeIconSpan(BuildContext context, double fontSize) {
    final IconData? iconData = _leadingTypeIcon(widget.message);
    if (iconData == null) {
      return null;
    }
    final Color iconColor =
        widget.userColor ??
        DefaultTextStyle.of(context).style.color ??
        Theme.of(context).colorScheme.onSurface;
    // Icon tracks the chat font size but stays slightly smaller so it reads
    // as a modest type marker rather than dominating the row. The base size
    // is clamped for layout stability, then scaled by the user's text scaler
    // so it remains legible at larger accessibility font settings.
    //
    // The text scaler is forwarded from the parent as a prop (see
    // [CommentRow.textScaler]) so that a text scaler change notification
    // does not invalidate every row at once.
    final double baseIconSize = (fontSize * 0.95).clamp(10.0, 20.0);
    final double iconSize = widget.textScaler.scale(baseIconSize);
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Icon(
        iconData,
        size: iconSize,
        color: iconColor,
        semanticLabel: _semanticLabelForLeadingIcon(widget.message.type),
      ),
    );
  }

  /// Resolves the semantic label for the leading type icon. Using a switch
  /// (rather than a ternary) so that adding a new `AppMessageType` surfaces
  /// a compile-time warning here instead of silently picking the fallback.
  ///
  /// Returning `null` is the documented way to say "this message type does
  /// not show a leading icon, and therefore has no associated semantic
  /// label". Any fallback to `null` for a *new* type is a bug: reviewers
  /// adding a new [AppMessageType] must update this function (and
  /// [_leadingTypeIcon]) to either provide a label or explicitly mark the
  /// type as icon-less. The exhaustive switch above is the enforcement
  /// point — do not introduce a `default` branch.
  String? _semanticLabelForLeadingIcon(AppMessageType type) {
    switch (type) {
      case AppMessageType.gift:
        return 'ギフト';
      case AppMessageType.nicoad:
        return 'ニコニ広告';
      case AppMessageType.chat:
      case AppMessageType.operator:
      case AppMessageType.notification:
      case AppMessageType.system:
      case AppMessageType.emotion:
        return null;
    }
  }

  Widget _buildTwoLineComment({
    required BuildContext context,
    required String timestamp,
    required String content,
    required bool hidden,
    required List<UrlMatch> urlMatches,
    required double fontSize,
    required double timestampFontSize,
    required double idFontSize,
    required Color timestampColor,
    required Color idColor,
    Color? effectiveUserColor,
    NgDisplaySubcategory? matchedSubcategory,
  }) {
    final List<InlineSpan> metaSpans = <InlineSpan>[];
    // Mirror the 1-line ordering: badge first, then type icon, then meta.
    // Badge is sized by the body [fontSize] (not the smaller meta font) so
    // it stays as readable as in 1-line mode — the whole point of the
    // badge is at-a-glance scanning of silenced rows, which should not
    // degrade just because the streamer chose 2-line display.
    if (matchedSubcategory != null) {
      metaSpans.add(
        buildReadSkippedBadgeSpan(
          fontSize: fontSize,
          textScaler: widget.textScaler,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      );
      metaSpans.add(const TextSpan(text: ' '));
    }
    final InlineSpan? leadingIconSpan = _buildLeadingTypeIconSpan(
      context,
      timestampFontSize,
    );
    if (leadingIconSpan != null) {
      metaSpans.add(leadingIconSpan);
      metaSpans.add(const TextSpan(text: ' '));
    }
    metaSpans.addAll(
      buildMetaSpans(
        timestamp: timestamp,
        showUserName: widget.showUserName,
        displayName: widget.showUserName
            ? _displayNameFor(widget.message)
            : null,
        timestampFontSize: timestampFontSize,
        idFontSize: idFontSize,
        timestampColor: timestampColor,
        idColor: idColor,
        effectiveUserColor: effectiveUserColor,
        hidden: hidden,
        idFontWeight: FontWeight.w500,
        showCommentNo: widget.showCommentNo,
        commentNo: widget.message.commentNo,
      ),
    );

    final TextStyle contentStyle = TextStyle(
      fontSize: fontSize,
      color: hidden ? Colors.grey : effectiveUserColor,
      fontStyle: hidden ? FontStyle.italic : null,
    );

    Widget body = Text.rich(
      TextSpan(
        children: _buildContentSpans(
          context: context,
          content: content,
          urlMatches: urlMatches,
          baseStyle: contentStyle,
          // Issue #471: highlight matched substrings inside the body when a
          // search query is active. Hidden bodies (ネタバレ防止) are placeholder
          // text, not the actual content, so skip highlighting for them.
          searchQuery: hidden ? null : widget.normalizedSearchQuery,
        ),
      ),
    );
    if (matchedSubcategory != null) {
      body = Opacity(opacity: readSkippedBodyOpacity, child: body);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text.rich(TextSpan(children: metaSpans)),
        const SizedBox(height: 2),
        body,
      ],
    );
  }

  /// Splits the comment body into alternating plain-text and URL spans so
  /// that URLs stand out visually while sharing the same base text style.
  ///
  /// When [urlMatches] is empty the result is a single [TextSpan] with the
  /// full content, preserving the previous rendering behavior for non-URL
  /// comments.
  ///
  /// When [searchQuery] is non-null and non-empty (Issue #471), each text
  /// segment is further split via [buildHighlightedContent] so the matched
  /// substring is rendered with the theme's secondary container colors.
  /// Highlighting layers on top of URL coloring: a query that lands inside
  /// a URL span paints over the URL's link style, which is the expected
  /// behavior since the user is currently filtering by that query.
  List<InlineSpan> _buildContentSpans({
    required BuildContext context,
    required String content,
    required List<UrlMatch> urlMatches,
    required TextStyle baseStyle,
    String? searchQuery,
  }) {
    final ThemeData theme = Theme.of(context);
    final TextStyle matchStyle = searchMatchStyle(context);
    final bool hasQuery = searchQuery != null && searchQuery.isNotEmpty;

    if (urlMatches.isEmpty) {
      if (!hasQuery) {
        return <InlineSpan>[TextSpan(text: content, style: baseStyle)];
      }
      return buildHighlightedContent(
        content,
        searchQuery,
        baseStyle,
        matchStyle,
      );
    }

    final Color linkColor = theme.colorScheme.primary;
    final TextStyle linkStyle = baseStyle.copyWith(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor,
    );
    // For URL spans we keep the link decoration but layer the highlight
    // background/foreground on top so the URL still reads as a link while
    // the matched fragment is visible.
    final TextStyle linkMatchStyle = linkStyle.copyWith(
      backgroundColor: matchStyle.backgroundColor,
      color: matchStyle.color,
    );

    void appendSegment(
      List<InlineSpan> sink,
      String text,
      TextStyle style,
      TextStyle highlightStyle,
    ) {
      if (text.isEmpty) return;
      if (!hasQuery) {
        sink.add(TextSpan(text: text, style: style));
      } else {
        sink.addAll(
          buildHighlightedContent(text, searchQuery, style, highlightStyle),
        );
      }
    }

    final List<InlineSpan> spans = <InlineSpan>[];
    int cursor = 0;
    for (final UrlMatch match in urlMatches) {
      if (match.start > cursor) {
        appendSegment(
          spans,
          content.substring(cursor, match.start),
          baseStyle,
          matchStyle,
        );
      }
      appendSegment(
        spans,
        content.substring(match.start, match.end),
        linkStyle,
        linkMatchStyle,
      );
      cursor = match.end;
    }
    if (cursor < content.length) {
      appendSegment(spans, content.substring(cursor), baseStyle, matchStyle);
    }
    return spans;
  }

  Color? _backgroundColor(AppMessage message) {
    if (_isLegacyUnsupportedSystemMessage(message)) {
      return widget.themeColors.notificationMessageBackground;
    }

    if (_isBroadcastEndedMessage(message)) {
      return widget.themeColors.broadcastEndedBackground;
    }

    // Issue #876: client-side notifications synthesised by the
    // auto-extend controller use dedicated theme colors so the
    // success / failure rows are visually distinct from neutral
    // notification rows. The dispatch is by message-id prefix
    // (same pattern as `_isBroadcastEndedMessage`).
    if (_isAutoExtendSuccessMessage(message)) {
      return widget.themeColors.autoExtendSuccessBackground;
    }
    if (_isAutoExtendFailureMessage(message)) {
      return widget.themeColors.autoExtendFailureBackground;
    }

    switch (message.type) {
      case AppMessageType.operator:
        return widget.themeColors.operatorMessageBackground;
      case AppMessageType.notification:
      case AppMessageType.system:
      case AppMessageType.emotion:
        return widget.themeColors.notificationMessageBackground;
      case AppMessageType.gift:
        return _shouldEmphasizeGiftNicoad(
              message,
              emphasize: widget.emphasizeGiftNicoadComment,
            )
            ? widget.themeColors.giftMessageBackground
            : null;
      case AppMessageType.nicoad:
        return _shouldEmphasizeGiftNicoad(
              message,
              emphasize: widget.emphasizeGiftNicoadComment,
            )
            ? widget.themeColors.nicoadMessageBackground
            : null;
      case AppMessageType.chat:
        return null;
    }
  }

  /// Returns the Material icon to render at the start of the row for
  /// gift / nicoad messages when emphasis is enabled. Returns `null` for all
  /// other cases (no leading icon).
  ///
  /// NOTE: this switch intentionally does not provide a `default` branch.
  /// `null` is the documented meaning of "this message type does not have a
  /// leading icon", so any newly added [AppMessageType] will cause a
  /// compile-time warning here, prompting reviewers to decide whether the
  /// new type needs a leading icon rather than silently falling through to
  /// `null`. Reviewers: when extending [AppMessageType], update this
  /// function explicitly.
  IconData? _leadingTypeIcon(AppMessage message) {
    if (!_shouldEmphasizeGiftNicoad(
      message,
      emphasize: widget.emphasizeGiftNicoadComment,
    )) {
      return null;
    }
    switch (message.type) {
      case AppMessageType.gift:
        return Icons.card_giftcard;
      case AppMessageType.nicoad:
        // ニコニ広告は「広告・宣伝」のメタファとしてメガホン (Icons.campaign)
        // を採用。`Icons.monetization_on` は通貨性が強調されすぎるため不採用。
        return Icons.campaign;
      case AppMessageType.chat:
      case AppMessageType.operator:
      case AppMessageType.notification:
      case AppMessageType.system:
      case AppMessageType.emotion:
        return null;
    }
  }

  bool _isLegacyUnsupportedSystemMessage(AppMessage message) {
    final Object? raw = message.raw;
    if (raw is Map<Object?, Object?> &&
        raw['kind'] == 'legacy_unsupported_format') {
      return true;
    }

    return message.type == AppMessageType.notification &&
        message.content == kLegacyUnsupportedFormatMessage;
  }

  bool _isBroadcastEndedMessage(AppMessage message) {
    return message.id.startsWith(kSystemBroadcastEndedMessageIdPrefix);
  }

  bool _isAutoExtendSuccessMessage(AppMessage message) {
    return message.id.startsWith(kSystemAutoExtendSuccessMessageIdPrefix);
  }

  bool _isAutoExtendFailureMessage(AppMessage message) {
    return message.id.startsWith(kSystemAutoExtendFailureMessageIdPrefix);
  }
}
