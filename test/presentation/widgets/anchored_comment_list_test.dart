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

    test('goes back to the last row with enough rows below it, and says so, '
        'when there are too few', () {
      final CommentListAnchor anchor = CommentListAnchor();
      const int enough = CommentListAnchor.minimumRowsBelow;
      anchor.resolve(_messages(500, 503));
      expect(anchor.wasLost, isFalse);

      // Not enough in the whole list.
      expect(anchor.resolve(_messages(450, 503)), 0);
      expect(anchor.wasLost, isTrue);

      expect(anchor.resolve(_messages(300, 503)), 203 - enough);
      expect(anchor.wasLost, isTrue);

      // The same list again, and older comments above that row.
      expect(anchor.resolve(_messages(300, 503)), 203 - enough);
      expect(anchor.wasLost, isFalse);
      expect(anchor.resolve(_messages(0, 503)), 503 - enough);
      expect(anchor.wasLost, isFalse);
    });

    test('moves to another row, but not too close to the end', () {
      final CommentListAnchor anchor = CommentListAnchor();
      const int enough = CommentListAnchor.minimumRowsBelow;
      final List<AppMessage> messages = _messages(0, 700);

      expect(anchor.moveTo(messages, 40), 40);
      expect(anchor.resolve(messages), 40);
      expect(anchor.moveTo(messages, 699), 700 - enough);
      expect(anchor.resolve(messages), 700 - enough);
      expect(anchor.moveTo(messages, 0), 0);
      expect(anchor.resolve(messages), 0);
      expect(anchor.wasLost, isFalse);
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

    test('keeps the row when older comments have the same time', () {
      List<AppMessage> sameTime(int from, int to) => <AppMessage>[
        for (int i = from; i < to; i++)
          AppMessage(
            id: 'id-$i',
            timestamp: DateTime(2026, 3, 22, 12).add(Duration(seconds: i ~/ 4)),
            content: 'comment-$i',
            type: AppMessageType.chat,
          ),
      ];
      final CommentListAnchor anchor = CommentListAnchor();
      anchor.resolve(sameTime(502, 900));
      expect(anchor.moveTo(sameTime(502, 900), 0), 0);

      expect(anchor.resolve(sameTime(400, 900)), 102);
      expect(anchor.resolve(sameTime(0, 900)), 502);
    });

    test('forgets the anchor when the list is cleared', () {
      final CommentListAnchor anchor = CommentListAnchor();
      anchor.resolve(_messages(500, 700));
      anchor.resolve(_messages(400, 700));

      expect(anchor.resolve(const <AppMessage>[]), 0);
      expect(anchor.resolve(_messages(0, 700)), 0);
    });
  });

  group('NewestFirstListAnchor', () {
    List<AppMessage> newestFirst(int from, int to) =>
        _messages(from, to).reversed.toList();

    test('measures from the first row until moved, whatever arrives', () {
      final NewestFirstListAnchor anchor = NewestFirstListAnchor();

      expect(anchor.resolve(newestFirst(500, 700)), 0);
      expect(anchor.resolve(newestFirst(500, 720)), 0);
      expect(anchor.resolve(newestFirst(0, 720)), 0);
    });

    test('keeps the row it was moved to when comments arrive on either side, '
        'and the next older one when it is hidden', () {
      final NewestFirstListAnchor anchor = NewestFirstListAnchor();
      expect(anchor.moveTo(newestFirst(0, 700), 299), 299);

      expect(anchor.resolve(newestFirst(0, 710)), 309);
      expect(anchor.resolve(newestFirst(5, 710)), 309);
      expect(
        anchor.resolve(newestFirst(0, 710)..removeAt(309)),
        309,
        reason: 'comment 400 is hidden, so 399 is there now',
      );
    });

    test('keeps the row when others have the same time', () {
      List<AppMessage> sameTime(int to) => <AppMessage>[
        for (int i = to - 1; i >= 0; i--)
          AppMessage(
            id: 'id-$i',
            timestamp: DateTime(2026, 3, 22, 12).add(Duration(seconds: i ~/ 4)),
            content: 'comment-$i',
            type: AppMessageType.chat,
          ),
      ];
      for (int index = 200; index < 204; index++) {
        final NewestFirstListAnchor anchor = NewestFirstListAnchor();
        anchor.moveTo(sameTime(500), index);
        expect(anchor.resolve(sameTime(503)), index + 3);
      }
    });

    test('leaves enough rows below it', () {
      final NewestFirstListAnchor anchor = NewestFirstListAnchor();
      const int enough = CommentListAnchor.minimumRowsBelow;
      expect(anchor.moveTo(newestFirst(0, 700), 699), 700 - enough);
      // Everything from the row down was dropped.
      expect(anchor.resolve(newestFirst(400, 1000)), 600 - enough);
      // Too short a list to measure from another row.
      expect(anchor.moveTo(newestFirst(0, 50), 30), 0);
      expect(anchor.resolve(newestFirst(0, 700)), 0);
    });

    test('goes back to the first row', () {
      final NewestFirstListAnchor anchor = NewestFirstListAnchor();
      final List<AppMessage> messages = newestFirst(0, 700);
      final List<AppMessage> more = newestFirst(0, 710);

      anchor.moveTo(messages, 300);
      anchor.moveTo(messages, 0);
      expect(anchor.resolve(more), 0);

      anchor.moveTo(messages, 300);
      anchor.clear();
      expect(anchor.resolve(more), 0);

      anchor.moveTo(messages, 300);
      expect(anchor.resolve(const <AppMessage>[]), 0);
      expect(anchor.resolve(more), 0);
    });
  });

  group('AnchoredCommentList', () {
    testWidgets('shows every row in order on both sides of the anchor, inside '
        'the screen padding and the bottom gap', (WidgetTester tester) async {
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
              anchorKey: GlobalKey(),
              itemCount: 60,
              anchorIndex: 20,
              bottomGap: 60,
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
      expect(tester.getBottomLeft(find.text('row 59')).dy, list.bottom - 90);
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
            anchorKey: GlobalKey(),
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
