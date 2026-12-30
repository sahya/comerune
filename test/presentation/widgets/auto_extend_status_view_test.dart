import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_background.dart';
import 'package:comerune/application/broadcast/auto_extend_status.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/presentation/theme/app_theme.dart';
import 'package:comerune/presentation/widgets/auto_extend_status_view.dart';

void main() {
  final DateTime endAt = DateTime(2026, 1, 1, 22);

  AutoExtendStatus statusOf(AutoExtendPhase phase) => AutoExtendStatus(
    phase,
    extendAt: phase == AutoExtendPhase.scheduled
        ? endAt.subtract(const Duration(minutes: 4, seconds: 40))
        : null,
    endAt:
        phase == AutoExtendPhase.failed || phase == AutoExtendPhase.limitReached
        ? endAt
        : null,
  );

  group('AutoExtendMenuStatus', () {
    const Map<AutoExtendPhase, (String, bool)> expected =
        <AutoExtendPhase, (String, bool)>{
          AutoExtendPhase.off: ('接続を止めているか、放送が終わったため、延長しません', false),
          AutoExtendPhase.loginRequired: ('ログインが必要なため、延長できません', true),
          AutoExtendPhase.endTimeUnknown: ('終了時刻を確認できません。延長されないことがあります', true),
          AutoExtendPhase.scheduled: ('終了の約5分前に30分延長', false),
          AutoExtendPhase.checking: ('終了の約5分前に30分延長', false),
          AutoExtendPhase.confirming: ('終了の約5分前に30分延長', false),
          AutoExtendPhase.unconfirmed: ('延長できたか確認できません。放送の終了時刻を確かめてください', true),
          AutoExtendPhase.failed: ('延長できませんでした。放送を続けるときは「放送を延長」を押してください', true),
          AutoExtendPhase.limitReached: (
            'これ以上延長できません。放送は 22:00 に終わる予定です',
            true,
          ),
          AutoExtendPhase.ended: ('放送が終わったため、延長しません', false),
        };

    testWidgets('tells every phase, and marks problems with an icon', (
      WidgetTester tester,
    ) async {
      for (final AutoExtendPhase phase in AutoExtendPhase.values) {
        final (String text, bool isProblem) = expected[phase]!;
        await tester.pumpWidget(
          _wrap(
            AutoExtendMenuStatus(
              isSwitchedOn: true,
              status: statusOf(phase),
              background: AutoExtendBackgroundState.available,
            ),
          ),
        );
        expect(find.text(text), findsOneWidget, reason: phase.name);
        // Nothing else.
        expect(find.byType(Text), findsOneWidget, reason: phase.name);
        expect(
          find.byIcon(Icons.warning_amber_rounded),
          isProblem ? findsOneWidget : findsNothing,
          reason: phase.name,
        );
      }
    });

    testWidgets('explains the switch while it is OFF', (
      WidgetTester tester,
    ) async {
      // Also in the moment before the status follows the switch.
      for (final AutoExtendPhase phase in <AutoExtendPhase>[
        AutoExtendPhase.off,
        AutoExtendPhase.scheduled,
      ]) {
        await tester.pumpWidget(
          _wrap(
            AutoExtendMenuStatus(
              isSwitchedOn: false,
              status: statusOf(phase),
              background: AutoExtendBackgroundState.notificationsOff,
            ),
          ),
        );
        expect(find.text('終了の約5分前に30分延長'), findsOneWidget);
        expect(find.byType(Text), findsOneWidget);
        expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
      }
    });

    testWidgets('tells when it cannot go on in the background', (
      WidgetTester tester,
    ) async {
      for (final (AutoExtendBackgroundState state, String text, bool isProblem)
          in <(AutoExtendBackgroundState, String, bool)>[
            (AutoExtendBackgroundState.unavailable, 'この画面の表示中だけ動きます', false),
            (
              AutoExtendBackgroundState.notificationsOff,
              'この画面の表示中だけ動きます。通知を許可すると、ほかのアプリの使用中も動きます',
              true,
            ),
          ]) {
        await tester.pumpWidget(
          _wrap(
            AutoExtendMenuStatus(
              isSwitchedOn: true,
              status: statusOf(AutoExtendPhase.scheduled),
              background: state,
            ),
          ),
        );
        expect(find.text(text), findsOneWidget);
        expect(
          find.byIcon(Icons.warning_amber_rounded),
          isProblem ? findsOneWidget : findsNothing,
        );
      }
    });

    testWidgets('tells about the background only while an extension may come', (
      WidgetTester tester,
    ) async {
      const Set<AutoExtendPhase> pending = <AutoExtendPhase>{
        AutoExtendPhase.endTimeUnknown,
        AutoExtendPhase.scheduled,
        AutoExtendPhase.checking,
        AutoExtendPhase.confirming,
      };
      for (final AutoExtendPhase phase in AutoExtendPhase.values) {
        await tester.pumpWidget(
          _wrap(
            AutoExtendMenuStatus(
              isSwitchedOn: true,
              status: statusOf(phase),
              background: AutoExtendBackgroundState.unavailable,
            ),
          ),
        );
        expect(
          find.text(expected[phase]!.$1),
          findsOneWidget,
          reason: phase.name,
        );
        expect(
          find.text('この画面の表示中だけ動きます'),
          pending.contains(phase) ? findsOneWidget : findsNothing,
          reason: phase.name,
        );
      }
    });
  });

  group('AutoExtendProblemNotice', () {
    testWidgets('offers to extend by hand only after a certain failure', (
      WidgetTester tester,
    ) async {
      int taps = 0;
      for (final AutoExtendPhase phase in AutoExtendPhase.values) {
        await tester.pumpWidget(
          _wrap(_notice(statusOf(phase), onExtend: () => taps += 1)),
        );
        final bool isShown =
            phase == AutoExtendPhase.failed ||
            phase == AutoExtendPhase.limitReached ||
            phase == AutoExtendPhase.unconfirmed;
        expect(
          find.byIcon(Icons.warning_amber_rounded),
          isShown ? findsOneWidget : findsNothing,
          reason: phase.name,
        );
        expect(
          find.text('放送を延長'),
          phase == AutoExtendPhase.failed ? findsOneWidget : findsNothing,
          reason: phase.name,
        );
      }

      await tester.pumpWidget(
        _wrap(
          _notice(statusOf(AutoExtendPhase.failed), onExtend: () => taps += 1),
        ),
      );
      expect(find.text('自動延長できませんでした。放送は 22:00 に終わる予定です'), findsOneWidget);
      await tester.tap(find.text('放送を延長'));
      expect(taps, 1);
    });

    testWidgets('fits a narrow screen with large text and reads well in every '
        'theme', (WidgetTester tester) async {
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final AppThemeMode mode in AppThemeMode.values) {
        for (final AutoExtendPhase phase in <AutoExtendPhase>[
          AutoExtendPhase.failed,
          AutoExtendPhase.unconfirmed,
        ]) {
          await tester.pumpWidget(
            _wrap(
              Column(
                children: <Widget>[
                  _notice(statusOf(phase), mode: mode),
                  AutoExtendMenuStatus(
                    isSwitchedOn: true,
                    status: statusOf(phase),
                    background: AutoExtendBackgroundState.notificationsOff,
                  ),
                ],
              ),
              mode: mode,
              textScale: 2,
            ),
          );
          expect(tester.takeException(), isNull, reason: '$mode $phase');
          await expectLater(tester, meetsGuideline(textContrastGuideline));
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        }
      }
    });
  });
}

Widget _notice(
  AutoExtendStatus status, {
  AppThemeMode mode = AppThemeMode.light,
  VoidCallback? onExtend,
}) => AutoExtendProblemNotice(
  status: status,
  backgroundColor: AppTheme.colorsFor(mode).autoExtendFailureBackground,
  onExtend: onExtend ?? () {},
);

Widget _wrap(
  Widget child, {
  AppThemeMode mode = AppThemeMode.light,
  double textScale = 1,
}) => MaterialApp(
  theme: AppTheme.themeDataFor(mode),
  themeAnimationDuration: Duration.zero,
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: Scaffold(body: child),
);
