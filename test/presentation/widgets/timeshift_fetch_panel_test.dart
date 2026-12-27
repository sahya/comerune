import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/timeshift_fetch/timeshift_fetch_controller.dart';
import 'package:comerune/presentation/widgets/timeshift_fetch_panel.dart';

import '../../helpers/fake_timeshift_fetch_controller.dart';

void main() {
  group('TimeshiftFetchPanel', () {
    testWidgets('shows nothing when idle', (WidgetTester tester) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(status: TimeshiftFetchStatus.idle);

      await tester.pumpWidget(_wrap(controller));

      expect(find.byType(TimeshiftFetchPanel), findsOneWidget);
      expect(find.text('500件取得'), findsNothing);
      expect(find.textContaining('取得中'), findsNothing);
    });

    testWidgets('shows fetch buttons when paused with hasMore', (
      WidgetTester tester,
    ) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.paused,
            hasMore: true,
            totalFetched: 5000,
          );

      await tester.pumpWidget(_wrap(controller));

      expect(find.text('500件取得'), findsOneWidget);
      expect(find.text('1000件取得'), findsOneWidget);
      expect(find.text('全件取得'), findsOneWidget);
      expect(find.text('タイムシフト 取得済み 5,000件'), findsOneWidget);
    });

    testWidgets('shows progress indicator and cancel when fetching', (
      WidgetTester tester,
    ) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.fetching,
            totalFetched: 2000,
          );

      await tester.pumpWidget(_wrap(controller));

      expect(find.text('タイムシフト 取得中... 2,000件'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('キャンセル'), findsOneWidget);
      expect(find.text('500件取得'), findsNothing);
    });

    testWidgets('shows completed status', (WidgetTester tester) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.completed,
            totalFetched: 10000,
          );

      await tester.pumpWidget(_wrap(controller));

      expect(find.text('タイムシフト 取得完了 10,000件'), findsOneWidget);
      expect(find.textContaining('表示できません'), findsNothing);
      expect(find.text('500件取得'), findsNothing);
    });

    testWidgets('shows the limit, not the fetched count, instead of completed, '
        'and hides the fetch buttons even with older comments left (#1068)', (
      WidgetTester tester,
    ) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.limitReached,
            hasMore: true,
            // The last batch went past the limit.
            totalFetched: 15300,
          );

      await tester.pumpWidget(_wrap(controller));

      expect(find.text('タイムシフト 表示の上限に達しました 15,000件'), findsOneWidget);
      expect(find.text('これより古いコメントは表示できません。'), findsOneWidget);
      expect(find.textContaining('15,300'), findsNothing);
      expect(find.textContaining('取得完了'), findsNothing);
      expect(find.text('500件取得'), findsNothing);
      expect(find.text('全件取得'), findsNothing);
    });

    testWidgets('shows retry button on error', (WidgetTester tester) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(status: TimeshiftFetchStatus.error);

      await tester.pumpWidget(_wrap(controller));

      expect(find.text('タイムシフト 取得に失敗しました'), findsOneWidget);
      expect(find.text('再試行'), findsOneWidget);
    });

    testWidgets(
      'hides retry button and shows notice when error is not retryable',
      (WidgetTester tester) async {
        // Issue #639 cause 5: 権限不足などの再試行不能エラーでは
        // リトライボタンを表示せず、誘導文だけを表示する。
        final FakeTimeshiftFetchController controller =
            FakeTimeshiftFetchController(
              status: TimeshiftFetchStatus.error,
              lastError: TimeshiftFetchError(
                retryable: false,
                cause: Exception('HTTP 403'),
              ),
            );

        await tester.pumpWidget(_wrap(controller));

        expect(find.text('タイムシフト 取得に失敗しました'), findsOneWidget);
        expect(find.byKey(const Key('timeshift-retry')), findsNothing);
        expect(find.text('再試行'), findsNothing);
        expect(find.text('このタイムシフトは再試行しても取得できません。'), findsOneWidget);
      },
    );

    testWidgets('shows retry button when lastError is retryable', (
      WidgetTester tester,
    ) async {
      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.error,
            lastError: TimeshiftFetchError(
              retryable: true,
              cause: Exception('network'),
            ),
          );

      await tester.pumpWidget(_wrap(controller));

      expect(find.byKey(const Key('timeshift-retry')), findsOneWidget);
    });

    testWidgets('fetch button callbacks are invoked', (
      WidgetTester tester,
    ) async {
      bool fetch500Called = false;
      bool fetch1000Called = false;
      bool fetchAllCalled = false;

      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.paused,
            hasMore: true,
          );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TimeshiftFetchPanel(
              controller: controller,
              onFetch500: () => fetch500Called = true,
              onFetch1000: () => fetch1000Called = true,
              onFetchAll: () => fetchAllCalled = true,
              onCancel: () {},
              onRetry: () {},
            ),
          ),
        ),
      );

      await tester.tap(find.text('500件取得'));
      expect(fetch500Called, isTrue);

      await tester.tap(find.text('1000件取得'));
      expect(fetch1000Called, isTrue);

      await tester.tap(find.text('全件取得'));
      expect(fetchAllCalled, isTrue);
    });

    for (final TimeshiftFetchStatus status in TimeshiftFetchStatus.values) {
      final bool shows =
          status == TimeshiftFetchStatus.paused ||
          status == TimeshiftFetchStatus.completed ||
          status == TimeshiftFetchStatus.limitReached;
      testWidgets('${shows ? 'shows' : 'hides'} the stats button when '
          '${status.name}', (WidgetTester tester) async {
        int toggled = 0;
        final FakeTimeshiftFetchController controller =
            FakeTimeshiftFetchController(status: status, totalFetched: 10);

        await tester.pumpWidget(
          _wrap(controller, onToggleStats: () => toggled += 1),
        );

        final Finder button = find.byKey(const Key('timeshift-toggle-stats'));
        expect(button, shows ? findsOneWidget : findsNothing);
        if (shows) {
          expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
          await tester.tap(button);
          expect(toggled, 1);
        }
      });
    }

    testWidgets('hides the stats button without anything to count', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          FakeTimeshiftFetchController(
            status: TimeshiftFetchStatus.completed,
            totalFetched: 10,
          ),
        ),
      );
      expect(find.byKey(const Key('timeshift-toggle-stats')), findsNothing);
    });

    testWidgets('the stats button says what it does to the stats', (
      WidgetTester tester,
    ) async {
      final SemanticsHandle semantics = tester.ensureSemantics();
      for (final (bool isStatsOpen, String label) in <(bool, String)>[
        (false, '統計を見る'),
        (true, '統計を閉じる'),
      ]) {
        await tester.pumpWidget(
          _wrap(
            FakeTimeshiftFetchController(
              status: TimeshiftFetchStatus.completed,
              totalFetched: 10,
            ),
            isStatsOpen: isStatsOpen,
            onToggleStats: () {},
          ),
        );
        expect(
          tester.getSemantics(find.byKey(const Key('timeshift-toggle-stats'))),
          isSemantics(label: label, isButton: true, hasTapAction: true),
        );
      }
      semantics.dispose();
    });

    testWidgets('puts the stats button on the status line, or below it when '
        'the text is large on a narrow screen', (WidgetTester tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<({Rect status, Rect button})> layout(
        double width,
        double textScale, {
        required bool isStatsOpen,
      }) async {
        tester.view.physicalSize = Size(width, 640);
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
            child: _wrap(
              FakeTimeshiftFetchController(
                status: TimeshiftFetchStatus.completed,
                totalFetched: 4058,
              ),
              isStatsOpen: isStatsOpen,
              onToggleStats: () {},
            ),
          ),
        );
        // A RenderFlex overflow would fail the test here.
        expect(tester.takeException(), isNull);
        return (
          status: tester.getRect(find.text('タイムシフト 取得完了 4,058件')),
          button: tester.getRect(
            find.byKey(const Key('timeshift-toggle-stats')),
          ),
        );
      }

      for (final double width in <double>[320, 360]) {
        for (final bool isStatsOpen in <bool>[false, true]) {
          // The text wraps before it pushes the button off the line.
          for (final double textScale in <double>[1, 1.3]) {
            final ({Rect status, Rect button}) beside = await layout(
              width,
              textScale,
              isStatsOpen: isStatsOpen,
            );
            expect(
              beside.button.center.dy,
              closeTo(beside.status.center.dy, 1),
            );
            expect(beside.button.right, closeTo(width - 12, 1));
          }

          final ({Rect status, Rect button}) below = await layout(
            width,
            2,
            isStatsOpen: isStatsOpen,
          );
          expect(below.button.top, greaterThanOrEqualTo(below.status.bottom));
          expect(below.button.right, closeTo(width - 12, 1));
        }
      }
    });

    testWidgets('puts the limit notice below the stats button without '
        'overlap, even with large text on a narrow screen (#1068)', (
      WidgetTester tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final double width in <double>[320, 360]) {
        for (final double textScale in <double>[1, 1.3, 2]) {
          tester.view.physicalSize = Size(width, 640);
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
              child: _wrap(
                FakeTimeshiftFetchController(
                  status: TimeshiftFetchStatus.limitReached,
                  hasMore: true,
                  totalFetched: 15300,
                ),
                onToggleStats: () {},
              ),
            ),
          );
          // A RenderFlex overflow would fail the test here.
          expect(tester.takeException(), isNull);

          final Rect notice = tester.getRect(find.text('これより古いコメントは表示できません。'));
          final Rect button = tester.getRect(
            find.byKey(const Key('timeshift-toggle-stats')),
          );
          expect(notice.top, greaterThanOrEqualTo(button.bottom));
          expect(notice.right, lessThanOrEqualTo(width - 12));
        }
      }
    });

    testWidgets('cancel callback is invoked', (WidgetTester tester) async {
      bool cancelCalled = false;

      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(status: TimeshiftFetchStatus.fetching);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TimeshiftFetchPanel(
              controller: controller,
              onFetch500: () {},
              onFetch1000: () {},
              onFetchAll: () {},
              onCancel: () => cancelCalled = true,
              onRetry: () {},
            ),
          ),
        ),
      );

      await tester.tap(find.text('キャンセル'));
      expect(cancelCalled, isTrue);
    });

    testWidgets('retry callback is invoked', (WidgetTester tester) async {
      bool retryCalled = false;

      final FakeTimeshiftFetchController controller =
          FakeTimeshiftFetchController(status: TimeshiftFetchStatus.error);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TimeshiftFetchPanel(
              controller: controller,
              onFetch500: () {},
              onFetch1000: () {},
              onFetchAll: () {},
              onCancel: () {},
              onRetry: () => retryCalled = true,
            ),
          ),
        ),
      );

      await tester.tap(find.text('再試行'));
      expect(retryCalled, isTrue);
    });
  });
}

Widget _wrap(
  FakeTimeshiftFetchController controller, {
  bool isStatsOpen = false,
  VoidCallback? onToggleStats,
}) {
  return MaterialApp(
    home: Scaffold(
      body: TimeshiftFetchPanel(
        controller: controller,
        onFetch500: () {},
        onFetch1000: () {},
        onFetchAll: () {},
        onCancel: () {},
        onRetry: () {},
        isStatsOpen: isStatsOpen,
        onToggleStats: onToggleStats,
      ),
    ),
  );
}
