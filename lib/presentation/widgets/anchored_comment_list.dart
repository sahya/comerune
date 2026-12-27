import 'package:flutter/material.dart';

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

  DateTime? _anchor;
  DateTime? _oldest;

  /// How many rows the last call to [resolve] was given.
  int get rowCount => _rowCount;
  int _rowCount = 0;

  /// The index in [messages] (oldest first) to measure the scroll position
  /// from. Calling it again with the same list gives the same result.
  int resolve(List<AppMessage> messages) {
    _rowCount = messages.length;
    if (messages.isEmpty) {
      // Another program, or the list was cleared.
      _anchor = null;
      _oldest = null;
      return 0;
    }
    final DateTime? anchor = _anchor ?? _oldest;
    _oldest = messages.first.timestamp;
    if (anchor == null || !messages.first.timestamp.isBefore(anchor)) {
      return 0;
    }
    // By time, not by id: the anchored comment itself may have been hidden
    // or dropped, and the next one is then as good.
    final int index = messages.indexWhere(
      (AppMessage message) => !message.timestamp.isBefore(anchor),
    );
    if (index < 0 || messages.length - index < minimumRowsBelow) {
      _anchor = null;
      return 0;
    }
    _anchor = anchor;
    return index;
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
    this.anchorIndex = 0,
  });

  static const Key _anchorSliverKey = ValueKey<String>('comment-list-anchor');

  final ScrollController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final int anchorIndex;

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
        center: _anchorSliverKey,
        semanticChildCount: itemCount,
        slivers: <Widget>[
          // Grows upward: its first child is the row just above the anchor.
          SliverPadding(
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
            key: _anchorSliverKey,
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
