import 'package:comerune/application/onboarding/onboarding_store.dart';
import 'package:comerune/presentation/screens/onboarding_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/in_memory_shared_preferences.dart';

void main() {
  group('showOnboardingDialog', () {
    late InMemorySharedPreferences prefs;
    late SharedPreferencesOnboardingStore store;

    setUp(() {
      prefs = InMemorySharedPreferences();
      store = SharedPreferencesOnboardingStore(prefs: prefs);
    });

    Future<void> showDialog(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (BuildContext context) {
              // Show dialog after first frame.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                showOnboardingDialog(context: context, onboardingStore: store);
              });
              return const Scaffold(body: Text('home'));
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows welcome page on initial display', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      expect(find.text('comerune へようこそ'), findsOneWidget);
      expect(find.text('つぎへ'), findsOneWidget);
    });

    testWidgets('navigates to next page on button tap', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      await tester.tap(find.text('つぎへ'));
      await tester.pumpAndSettle();

      expect(find.text('リアルタイムでコメントを表示'), findsOneWidget);
    });

    testWidgets('navigates forward by swiping', (WidgetTester tester) async {
      await showDialog(tester);

      await tester.drag(find.byType(PageView), const Offset(-400, 0));
      await tester.pumpAndSettle();

      expect(find.text('リアルタイムでコメントを表示'), findsOneWidget);
    });

    testWidgets('shows start button on last page', (WidgetTester tester) async {
      await showDialog(tester);

      for (int i = 0; i < 3; i++) {
        await tester.drag(find.byType(PageView), const Offset(-400, 0));
        await tester.pumpAndSettle();
      }

      expect(find.text('準備完了！'), findsOneWidget);
      expect(
        find.textContaining('放送番号を入力すれば\nすぐにコメントを見られます。\n投稿などにはログインが必要です。'),
        findsOneWidget,
      );
      expect(find.text('はじめる'), findsOneWidget);
      expect(find.text('つぎへ'), findsNothing);
    });

    for (final double scale in <double>[1.0, 1.15, 1.3, 2.0]) {
      testWidgets('every page can be read to the end at text scale $scale', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await showDialog(tester);
        for (final (String title, String lastLine) in <(String, String)>[
          ('comerune へようこそ', 'まずは簡単にご紹介させてください。'),
          ('リアルタイムでコメントを表示', 'コメントの統計やログ保存も。'),
          ('コメントを声で届ける', 'ニックネームの読み上げにも対応。'),
          ('準備完了！', 'あなたの配信を応援しています！'),
        ]) {
          expect(tester.takeException(), isNull, reason: title);
          final Rect page = tester.getRect(find.byType(PageView));
          expect(
            tester.getRect(find.text(title)).top,
            greaterThanOrEqualTo(page.top),
            reason: title,
          );
          final Finder body = find.textContaining(lastLine);
          await tester.drag(find.byType(PageView), const Offset(0, -2000));
          await tester.pumpAndSettle();
          expect(
            tester.getRect(body).bottom,
            lessThanOrEqualTo(page.bottom),
            reason: title,
          );

          final Finder next = find.text('つぎへ');
          if (next.evaluate().isNotEmpty) {
            await tester.tap(next);
            await tester.pumpAndSettle();
          }
        }

        await tester.tap(find.text('はじめる'));
        await tester.pumpAndSettle();
        expect(store.isCompleted(), isTrue);
      });
    }

    testWidgets('keeps its height at the standard text size', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      expect(tester.getSize(find.byType(PageView)).height, 340);
    });

    testWidgets('completes onboarding and closes dialog on start button tap', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      for (int i = 0; i < 3; i++) {
        await tester.drag(find.byType(PageView), const Offset(-400, 0));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('はじめる'));
      await tester.pumpAndSettle();

      // Dialog closed, home screen visible
      expect(find.text('comerune へようこそ'), findsNothing);
      expect(find.text('home'), findsOneWidget);
      expect(store.isCompleted(), isTrue);
    });

    testWidgets('displays page indicator with correct count', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      expect(find.byType(AnimatedContainer), findsNWidgets(4));
    });

    testWidgets('cannot be dismissed by tapping barrier', (
      WidgetTester tester,
    ) async {
      await showDialog(tester);

      // Tap outside the dialog card
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // Dialog is still showing
      expect(find.text('comerune へようこそ'), findsOneWidget);
    });
  });
}
