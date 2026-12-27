import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/presentation/widgets/anchored_comment_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CommentListAnchor (#1068)', () {
    test('stays at the first row while only newer comments arrive', () {
      final CommentListAnchor anchor = CommentListAnchor();

      expect(anchor.resolve(_messages(500, 700)), 0);
      expect(anchor.resolve(_messages(500, 800)), 0);
    });

    test('keeps the row that was the oldest when older comments arrive, also '
        'over several batches and repeated builds', () {
      final CommentListAnchor anchor = CommentListAnchor();
      anchor.resolve(_messages(500, 700));

      expect(anchor.resolve(_messages(400, 700)), 100);
      expect(anchor.resolve(_messages(400, 700)), 100);
      expect(anchor.resolve(_messages(0, 750)), 500);
    });

    test('does not anchor when too few rows would be below, and anchors at '
        'the next batch once there are enough', () {
      final CommentListAnchor anchor = CommentListAnchor();
      const int few = CommentListAnchor.minimumRowsBelow - 1;
      anchor.resolve(_messages(500, 500 + few));

      expect(anchor.resolve(_messages(400, 500 + few)), 0);
      expect(anchor.resolve(_messages(300, 500 + few)), 100);
    });

    test('uses the next comment when the anchored one is gone', () {
      final CommentListAnchor anchor = CommentListAnchor();
      anchor.resolve(_messages(500, 700));
      anchor.resolve(_messages(400, 700));

      // The anchored comment is hidden: the row at 100 is now the next one.
      final List<AppMessage> hidden = _messages(400, 700)..removeAt(100);
      expect(anchor.resolve(hidden), 100);
      // Everything up to it was dropped.
      expect(anchor.resolve(_messages(550, 750)), 0);
    });

    test('forgets the anchor when the list is cleared', () {
      final CommentListAnchor anchor = CommentListAnchor();
      anchor.resolve(_messages(500, 700));
      anchor.resolve(_messages(400, 700));

      expect(anchor.resolve(const <AppMessage>[]), 0);
      expect(anchor.resolve(_messages(0, 700)), 0);
    });
  });

  group('AnchoredCommentList', () {
    testWidgets('shows every row in order on both sides of the anchor, inside '
        'the screen padding', (WidgetTester tester) async {
      final ScrollController controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              padding: EdgeInsets.only(top: 10, bottom: 30),
            ),
            child: AnchoredCommentList(
              controller: controller,
              itemCount: 60,
              anchorIndex: 20,
              itemBuilder: (BuildContext context, int index) {
                expect(MediaQuery.paddingOf(context), EdgeInsets.zero);
                return SizedBox(height: 50, child: Text('row $index'));
              },
            ),
          ),
        ),
      );
      final Rect list = tester.getRect(find.byType(AnchoredCommentList));

      expect(tester.getTopLeft(find.text('row 20')).dy, list.top);
      expect(controller.position.minScrollExtent, -(20 * 50 + 10));

      controller.jumpTo(controller.position.minScrollExtent);
      await tester.pump();
      expect(tester.getTopLeft(find.text('row 0')).dy, list.top + 10);
      expect(tester.getTopLeft(find.text('row 1')).dy, list.top + 60);

      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      expect(tester.getBottomLeft(find.text('row 59')).dy, list.bottom - 30);
    });

    testWidgets('numbers the rows from the first one for screen readers', (
      WidgetTester tester,
    ) async {
      final ScrollController controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: AnchoredCommentList(
            controller: controller,
            itemCount: 40,
            anchorIndex: 20,
            itemBuilder: (_, int index) =>
                SizedBox(height: 50, child: Text('row $index')),
          ),
        ),
      );
      controller.jumpTo(-100);
      await tester.pump();

      int indexOf(String text) => tester
          .widget<IndexedSemantics>(
            find
                .ancestor(
                  of: find.text(text),
                  matching: find.byType(IndexedSemantics),
                )
                .first,
          )
          .index;
      expect(indexOf('row 18'), 18);
      expect(indexOf('row 19'), 19);
      expect(indexOf('row 20'), 20);
      expect(indexOf('row 21'), 21);
    });
  });
}

/// Comments [from] to [to] (exclusive), one per second, oldest first.
List<AppMessage> _messages(int from, int to) => <AppMessage>[
  for (int i = from; i < to; i++)
    AppMessage(
      id: 'id-$i',
      timestamp: DateTime(2026, 3, 22, 12).add(Duration(seconds: i)),
      content: 'comment-$i',
      type: AppMessageType.chat,
    ),
];
