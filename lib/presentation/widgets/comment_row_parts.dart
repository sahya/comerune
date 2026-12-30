import 'package:flutter/material.dart';

import '../../domain/models/app_message.dart';
import '../../domain/models/app_settings.dart';
import '../../domain/utils/elapsed_formatter.dart';
import '../../domain/utils/search_normalizer.dart';

/// Two-line mode: minimum meta font size in logical pixels.
///
/// The configurable [AppSettings.commentTwoLineMetaFontPercent] is allowed
/// down to [commentTwoLineMetaFontPercentMin]% (currently 20%), which at the
/// minimum body size could otherwise produce sub-pixel meta text. This
/// floor keeps the timestamp + username row legible regardless of the
/// percentage chosen.
const double _twoLineMinMetaFontSize = 9.0;

/// Computes the rendered font size of the two-line mode meta row
/// (timestamp + username) for a given body [bodyFontSize] and
/// configured [percent] (e.g. 40 for 40%).
///
/// Centralizes the percent→ratio conversion and the 9px absolute floor
/// so the regular comment row and the pinned comment row stay in
/// lock-step. If [_twoLineMinMetaFontSize] ever changes, only this
/// function needs updating.
double resolveTwoLineMetaFontSize(double bodyFontSize, int percent) {
  return (bodyFontSize * commentTwoLineMetaFontPercentToRatio(percent)).clamp(
    _twoLineMinMetaFontSize,
    bodyFontSize,
  );
}

/// Converts an ARGB32 integer to [Color] without using the deprecated
/// `Color(int)` constructor.
Color colorFromARGB32(int argb32) {
  return Color.fromARGB(
    (argb32 >> 24) & 0xFF,
    (argb32 >> 16) & 0xFF,
    (argb32 >> 8) & 0xFF,
    argb32 & 0xFF,
  );
}

String formatHms(DateTime value, {DateTime? beginAt}) {
  return formatCommentTime(value, beginAt: beginAt);
}

/// Resolves the display name string for a comment header.
///
/// - Chat comments: `"<resolvedName> (<userId>)"` or `"<userId>"` when the
///   user ID is present (existing behavior).
/// - Operator (運営) comments: the payload's `userName` (e.g. "運営") since
///   operator comments are normalized with `userId: null`, so the user-ID
///   based path above would otherwise silently drop the label.
/// - Returns `null` when no meaningful label can be rendered.
///
/// This is a top-level function so pinned rows, clipboard formatting and the
/// main `CommentRow` all share the same fallback behaviour.
String? displayNameForMessage(AppMessage message, {String? resolvedUserName}) {
  if (message.type == AppMessageType.operator) {
    final String? userName = message.userName;
    if (userName != null && userName.isNotEmpty) {
      return userName;
    }
    return null;
  }
  final String? userId = message.userId;
  if (userId == null || userId.isEmpty) {
    return null;
  }
  return resolvedUserName != null ? '$resolvedUserName ($userId)' : userId;
}

/// Builds the timestamp + optional user-ID display-name spans shared by the
/// pinned two-line layout, the single-line URL-aware layout, and the
/// two-line main comment layout.
///
/// The caller is responsible for:
/// - resolving [displayName] via [displayNameForMessage] (the operator vs.
///   chat fallback logic is not duplicated here).
/// - computing font sizes and colors so that this helper stays a pure UI
///   builder and never reads `Theme.of(context)`.
///
/// [hidden] maps the star-prefix "spoiler hidden" state in the regular row
/// (always `false` for pinned rows, which don't support star-prefix hiding):
/// it forces grey text, italic, and drops [idFontWeight].
///
/// [idFontWeight] is the weight applied to the display-name span when not
/// hidden. Pinned rows pass `null` to keep the existing pre-refactor look;
/// the regular row passes `FontWeight.w500`.
///
/// Returns the spans in order: `[timestamp, ('  ', displayName)?]`. No
/// trailing whitespace span or content span is appended — the caller owns
/// the transition into the comment body so URL-aware vs plain paths stay
/// separated.
List<InlineSpan> buildMetaSpans({
  required String timestamp,
  required bool showUserName,
  String? displayName,
  required double timestampFontSize,
  required double idFontSize,
  required Color timestampColor,
  required Color idColor,
  Color? effectiveUserColor,
  required bool hidden,
  FontWeight? idFontWeight,
  // Issue #784. `commentNo` is the NDGR `Chat.no` already range-checked by
  // the normalizer (1..int32-max). When `showCommentNo` is false the field
  // is ignored — the bool / int? pair lets callers decide visibility per
  // setting without forcing them to fork the value upstream.
  bool showCommentNo = false,
  int? commentNo,
}) {
  final List<InlineSpan> spans = <InlineSpan>[];
  // Issue #784: comment number sits in front of the timestamp. The hidden
  // (NG-masked) variant inherits the grey + italic policy that the
  // timestamp / displayName branches use so the meta row stays visually
  // coherent when a comment is folded into the read-skipped affordance.
  if (showCommentNo && commentNo != null) {
    final double commentNoSeparatorFontSize = timestampFontSize > idFontSize
        ? timestampFontSize
        : idFontSize;
    spans.add(
      TextSpan(
        text: '$commentNo',
        style: TextStyle(
          fontSize: idFontSize,
          color: hidden ? Colors.grey : idColor,
          fontStyle: hidden ? FontStyle.italic : null,
        ),
      ),
    );
    spans.add(
      TextSpan(
        text: '  ',
        style: TextStyle(fontSize: commentNoSeparatorFontSize),
      ),
    );
  }
  spans.add(
    TextSpan(
      text: timestamp,
      style: TextStyle(
        fontSize: timestampFontSize,
        color: hidden ? Colors.grey : timestampColor,
        fontStyle: hidden ? FontStyle.italic : null,
      ),
    ),
  );
  if (showUserName && displayName != null) {
    // Explicitly size the whitespace separator so an inherited
    // DefaultTextStyle (typically ~14px body text) cannot inflate the meta
    // line height beyond the adjacent spans. Pre-refactor, the pinned row
    // styled this separator with the metaFontSize; keeping the separator
    // bounded to the larger of the two meta spans preserves that line
    // height for every call site.
    final double separatorFontSize = timestampFontSize > idFontSize
        ? timestampFontSize
        : idFontSize;
    spans.add(
      TextSpan(
        text: '  ',
        style: TextStyle(fontSize: separatorFontSize),
      ),
    );
    spans.add(
      TextSpan(
        text: displayName,
        style: TextStyle(
          fontSize: idFontSize,
          color: hidden ? Colors.grey : (effectiveUserColor ?? idColor),
          fontWeight: hidden ? null : idFontWeight,
          fontStyle: hidden ? FontStyle.italic : null,
        ),
      ),
    );
  }
  return spans;
}

String commentLineText({
  required AppMessage message,
  required bool showUserName,
  String? resolvedUserName,
  String? contentOverride,
  DateTime? beginAt,
  bool twoLine = false,
  // Issue #784. When `showCommentNo` is true and the message carries a
  // non-null `commentNo`, the rendered string is prepended with
  // `${commentNo}  ` to mirror the inline meta row that
  // [buildMetaSpans] produces. Defaulting to false keeps every existing
  // call site (operator copy / log line / pinned single-line) byte-for-
  // byte unchanged when the toggle is off.
  bool showCommentNo = false,
}) {
  final String timestamp = formatHms(message.timestamp, beginAt: beginAt);
  final String content = contentOverride ?? message.content;
  final String prefix = showCommentNo && message.commentNo != null
      ? '${message.commentNo}  '
      : '';

  if (!showUserName) {
    return '$prefix$timestamp  $content';
  }

  final String? displayName = displayNameForMessage(
    message,
    resolvedUserName: resolvedUserName,
  );

  if (displayName == null) {
    return '$prefix$timestamp  $content';
  }

  if (twoLine) {
    return '$prefix$timestamp  $displayName\n$content';
  }

  return '$prefix$timestamp  $displayName  $content';
}

/// Builds inline spans for [content], highlighting every occurrence of
/// [query] with [matchStyle] and rendering the rest with [baseStyle].
///
/// Behavior (Issue #471):
/// - Empty / null query short-circuits to a single [baseStyle] span so
///   the non-search render path stays allocation-cheap.
/// - Matching is case- and width-insensitive: both [content] and [query]
///   are folded via [normalizeForSearch] (the same normalizer used by
///   the filter) so the visual highlight stays in lock-step with which
///   rows the search filter actually selects.
/// - Match offsets are snapped to grapheme-cluster boundaries (via the
///   [Characters] API) so emoji, ZWJ sequences, and combined characters
///   are never split mid-codepoint. If a match overlaps a grapheme only
///   partially, the highlight widens to cover the whole grapheme.
///
/// Hoisted to file scope so both [CommentRow] and [PinnedCommentRow] can
/// share the exact same highlighter (Issue #471 acceptance criteria — the
/// pinned panel must use the same decoration as the inline list).
List<TextSpan> buildHighlightedContent(
  String content,
  String? query,
  TextStyle baseStyle,
  TextStyle matchStyle,
) {
  if (query == null || query.isEmpty || content.isEmpty) {
    return <TextSpan>[TextSpan(text: content, style: baseStyle)];
  }

  // Walk grapheme clusters of [content] and build a parallel normalized
  // string. We record the cumulative original / normalized end-offsets
  // *at every grapheme boundary* so a match found in normalized space
  // can be widened back to the nearest enclosing graphemes — preventing
  // an emoji or ZWJ sequence from being split.
  final Characters chars = Characters(content);
  final List<int> origBoundaries = <int>[0];
  final List<int> normBoundaries = <int>[0];
  final StringBuffer normBuf = StringBuffer();
  int origCursor = 0;
  int normCursor = 0;
  for (final String grapheme in chars) {
    origCursor += grapheme.length;
    final String normGrapheme = normalizeForSearch(grapheme);
    normBuf.write(normGrapheme);
    normCursor += normGrapheme.length;
    origBoundaries.add(origCursor);
    normBoundaries.add(normCursor);
  }
  final String normContent = normBuf.toString();
  if (normContent.isEmpty) {
    return <TextSpan>[TextSpan(text: content, style: baseStyle)];
  }

  // Cheap pre-check: if the normalized body does not contain the query at
  // all, skip the match-collection / boundary-mapping work entirely. This
  // keeps the steady-state cost of "user typed a query that filters most
  // rows out" down to a single grapheme walk per row.
  if (!normContent.contains(query)) {
    return <TextSpan>[TextSpan(text: content, style: baseStyle)];
  }

  // Find all match ranges in normalized space.
  final List<List<int>> matches = <List<int>>[];
  int searchFrom = 0;
  while (true) {
    final int hit = normContent.indexOf(query, searchFrom);
    if (hit < 0) break;
    final int end = hit + query.length;
    matches.add(<int>[hit, end]);
    // Advance by at least one to avoid infinite loops on a degenerate
    // empty-query case (already guarded above) and to skip past the
    // current match so highlights do not overlap.
    searchFrom = end > hit ? end : hit + 1;
  }
  if (matches.isEmpty) {
    return <TextSpan>[TextSpan(text: content, style: baseStyle)];
  }

  // Map normalized ranges back to original-content ranges, snapping to
  // grapheme boundaries so we never split a grapheme.
  int origStartFor(int normIndex) {
    // Largest boundary i with normBoundaries[i] <= normIndex.
    int lo = 0;
    int hi = normBoundaries.length - 1;
    while (lo < hi) {
      final int mid = (lo + hi + 1) >> 1;
      if (normBoundaries[mid] <= normIndex) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return origBoundaries[lo];
  }

  int origEndFor(int normIndex) {
    // Smallest boundary i with normBoundaries[i] >= normIndex.
    int lo = 0;
    int hi = normBoundaries.length - 1;
    while (lo < hi) {
      final int mid = (lo + hi) >> 1;
      if (normBoundaries[mid] >= normIndex) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return origBoundaries[lo];
  }

  final List<TextSpan> spans = <TextSpan>[];
  int cursor = 0;
  for (final List<int> range in matches) {
    final int origStart = origStartFor(range[0]);
    final int origEnd = origEndFor(range[1]);
    // Skip overlapping / non-progressing matches that resolve to the
    // same widened span as the previous match.
    if (origEnd <= cursor) continue;
    final int safeStart = origStart < cursor ? cursor : origStart;
    if (safeStart > cursor) {
      spans.add(
        TextSpan(text: content.substring(cursor, safeStart), style: baseStyle),
      );
    }
    spans.add(
      TextSpan(text: content.substring(safeStart, origEnd), style: matchStyle),
    );
    cursor = origEnd;
  }
  if (cursor < content.length) {
    spans.add(TextSpan(text: content.substring(cursor), style: baseStyle));
  }
  return spans;
}

/// Resolves the highlight [TextStyle] used for matched substrings inside
/// comment bodies. Centralized so `CommentRow` and `PinnedCommentRow`
/// always pick up the same Material-3 (`secondaryContainer` /
/// `onSecondaryContainer`) color pair.
TextStyle searchMatchStyle(BuildContext context) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return TextStyle(
    backgroundColor: cs.secondaryContainer,
    color: cs.onSecondaryContainer,
  );
}

/// Opacity alpha applied to the body portion of a read-skipped comment row.
///
/// 0.7 matches the Issue #611 visual baseline. Kept as a named constant so
/// tests and the pinned-row variant can reference the same value without
/// risk of drifting copies.
const double readSkippedBodyOpacity = 0.7;

/// Semantics label used by [Icon] badges inside the read-skipped row. Left
/// intentionally short because the parent [Semantics] node already
/// describes the full "読み上げ対象外" state; TalkBack/VoiceOver users should
/// not hear the state twice per row.
const String _readSkippedBadgeSemanticLabel = '読み上げ対象外';

/// Builds the "read-skipped" badge icon as an inline span. Sized to mirror
/// `_buildLeadingTypeIconSpan` in `comment_row.dart` (matches the gift/nicoad
/// type icon) so the two icons line up visually when they coexist.
///
/// The badge's own [Semantics] is excluded because the parent row already
/// carries a single [Semantics] node that names the state in full.
WidgetSpan buildReadSkippedBadgeSpan({
  required double fontSize,
  required TextScaler textScaler,
  required Color color,
}) {
  final double baseIconSize = (fontSize * 0.95).clamp(10.0, 20.0);
  final double iconSize = textScaler.scale(baseIconSize);
  return WidgetSpan(
    alignment: PlaceholderAlignment.middle,
    child: ExcludeSemantics(
      child: Icon(
        Icons.volume_off,
        size: iconSize,
        color: color,
        // Harmless fallback for assistive tooling that bypasses the
        // ExcludeSemantics boundary; the parent Semantics label still
        // carries the authoritative state.
        semanticLabel: _readSkippedBadgeSemanticLabel,
      ),
    ),
  );
}
