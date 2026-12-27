import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../domain/models/app_message.dart';

/// Decides which row of the oldest-first comment list the scroll position is
/// measured from (Issue #1068).
///
/// A plain list measures the scroll position from its first row, so adding
/// 5,000 older comments in front moves the reader 5,000 rows back. Once
/// older comments arrive, this keeps measuring from the row that was the
/// oldest until then; [AnchoredCommentList] puts the older ones above it.
class CommentListAnchor {
  /// Rows needed below the anchor. With fewer, they might not fill the
  /// screen, and scrolling to the end would leave a gap under the last row.
  static const int minimumRowsBelow = 100;

  AppMessage? _anchor;
  AppMessage? _oldest;

  /// Whether the last call to [resolve] had to give up the row it measured
  /// from, so that the rows on the screen are no longer the same ones.
  bool get wasLost => _wasLost;
  bool _wasLost = false;

  /// The index in [messages] (oldest first) to measure the scroll position
  /// from. Calling it again with the same list gives the same result.
  int resolve(List<AppMessage> messages) {
    _wasLost = false;
    if (messages.isEmpty) {
      // Another program, or the list was cleared.
      _anchor = null;
      _oldest = null;
      return 0;
    }
    final AppMessage? anchor = _anchor ?? _oldest;
    _oldest = messages.first;
    if (anchor == null) {
      return 0;
    }
    final int index = _indexAt(messages, anchor);
    if (index <= _lastIndexFor(messages)) {
      if (index > 0) {
        _anchor = anchor;
      }
      return index;
    }
    _wasLost = true;
    return moveTo(messages, index);
  }

  /// Measures from the row at [index] in [messages] from now on, or from the
  /// closest one before it that has enough rows below. Returns its index.
  int moveTo(List<AppMessage> messages, int index) {
    final int allowed = math.min(index, _lastIndexFor(messages));
    _anchor = messages[allowed];
    return allowed;
  }

  static int _lastIndexFor(List<AppMessage> messages) =>
      math.max(0, messages.length - minimumRowsBelow);

  /// The index of [anchor], or of the next comment if it was hidden or
  /// dropped, which is then as good.
  static int _indexAt(List<AppMessage> messages, AppMessage anchor) {
    final int next = messages.indexWhere(
      (AppMessage message) => !message.timestamp.isBefore(anchor.timestamp),
    );
    if (next < 0) {
      return messages.length;
    }
    // Others can have the same time.
    for (int i = next; i < messages.length; i++) {
      if (messages[i].id == anchor.id) {
        return i;
      }
      if (messages[i].timestamp != anchor.timestamp) {
        break;
      }
    }
    return next;
  }
}

/// A vertical list like [ListView.builder] whose scroll offset 0 is the row
/// at [anchorIndex] instead of the first one. Rows before it have negative
/// offsets, so adding rows at the front does not move what is on screen and
/// does not lay out the added rows.
class AnchoredCommentList extends StatelessWidget {
  const AnchoredCommentList({
    super.key,
    required this.controller,
    required this.itemCount,
    required this.itemBuilder,
    required this.anchorKey,
    this.anchorIndex = 0,
  });

  final ScrollController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final int anchorIndex;

  /// Stands for the rows laid out so far. Laying out a list starts from the
  /// rows it already has and goes through every row up to the new position. A
  /// new key drops them, so that going to offset 0 needs none of the rows
  /// between.
  final GlobalKey anchorKey;

  /// The scroll offset that puts the row [rowsBelowAnchor] rows below the
  /// anchor at the top of the list. Exact if that row is laid out, otherwise a
  /// guess from the closest one that is. Null before the first layout.
  static double? offsetOfRow(GlobalKey anchorKey, int rowsBelowAnchor) {
    final RenderObject? padding = anchorKey.currentContext?.findRenderObject();
    final RenderSliver? rows = padding is RenderSliverPadding
        ? padding.child
        : null;
    if (rows is! RenderSliverMultiBoxAdaptor) {
      return null;
    }
    final RenderBox? first = rows.firstChild;
    final RenderBox? last = rows.lastChild;
    if (first == null || last == null) {
      return null;
    }
    double offsetOf(RenderBox child) =>
        RenderAbstractViewport.of(child).getOffsetToReveal(child, 0).offset;
    RenderBox closest = first;
    while (rows.indexOf(closest) < rowsBelowAnchor && closest != last) {
      closest = rows.childAfter(closest)!;
    }
    final double averageHeight =
        (offsetOf(last) + last.size.height - offsetOf(first)) /
        (rows.indexOf(last) - rows.indexOf(first) + 1);
    return offsetOf(closest) +
        (rowsBelowAnchor - rows.indexOf(closest)) * averageHeight;
  }

  @override
  Widget build(BuildContext context) {
    // As ListView does: the padding (e.g. of the navigation bar) goes around
    // the rows, and the rows do not see it.
    final EdgeInsets padding = MediaQuery.paddingOf(context);
    return MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      child: CustomScrollView(
        controller: controller,
        center: anchorKey,
        semanticChildCount: itemCount,
        slivers: <Widget>[
          // Grows upward: its first child is the row just above the anchor.
          SliverPadding(
            key: ObjectKey(anchorKey),
            padding: EdgeInsets.only(top: anchorIndex > 0 ? padding.top : 0),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (BuildContext context, int index) =>
                    itemBuilder(context, anchorIndex - 1 - index),
                childCount: anchorIndex,
                semanticIndexCallback: (Widget _, int index) =>
                    anchorIndex - 1 - index,
              ),
            ),
          ),
          SliverPadding(
            key: anchorKey,
            padding: EdgeInsets.only(
              top: anchorIndex > 0 ? 0 : padding.top,
              bottom: padding.bottom,
            ),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (BuildContext context, int index) =>
                    itemBuilder(context, anchorIndex + index),
                childCount: itemCount - anchorIndex,
                semanticIndexOffset: anchorIndex,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
