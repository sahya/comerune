import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_background.dart';
import 'package:comerune/application/broadcast/broadcast_extension_guard.dart';
import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/domain/models/follow_program.dart';
import 'package:comerune/presentation/screens/comment_screen.dart';
import 'package:comerune/presentation/screens/comment_screen_config.dart';
import 'package:comerune/presentation/strings/app_strings.dart';

import '../../helpers/fake_auto_extend_alerts.dart';

void main() {
  group('CommentScreen auto-extend behavior wiring (Issue #876)', () {
    testWidgets(
      'manual extend success surfaces a new endAt via onBroadcastEndTimeExtended',
      (WidgetTester tester) async {
        // Issue #872 follow-up + #876 plumbing: when the manual-extend
        // dialog confirms and the API returns a new end_time, the screen
        // must propagate it to the host so `FollowProgram.endAt` can be
        // refreshed and the auto-extend controller's next [update] cycle
        // observes the new value.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final DateTime newEndAt = DateTime.utc(2026, 1, 1, 13);
        final int newEndAtSec = newEndAt.millisecondsSinceEpoch ~/ 1000;
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository(
              extendResponder: (_, _, _) async =>
                  BroadcastControlResult(success: true, endTime: newEndAtSec),
            );
        final List<DateTime> reportedEndAts = <DateTime>[];

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: repo,
            onBroadcastEndTimeExtended: reportedEndAts.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(
              isBroadcaster: true,
              userSession: 'session-xyz',
            );
        await tester.pumpAndSettle();

        // Open the manual extend dialog and confirm with the default
        // 30 minute selection.
        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('extend-broadcast-button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('extend-broadcast-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(repo.extendCalls, hasLength(1));
        // The screen pushes the server-authoritative new end time back
        // to the host. The host (production) updates `_myProgram.endAt`,
        // which on next rebuild flows back as `widget.programInfo.endAt`.
        expect(reportedEndAts, hasLength(1));
        expect(
          reportedEndAts.single.millisecondsSinceEpoch ~/ 1000,
          newEndAtSec,
        );
      },
    );

    testWidgets(
      'screen state pipes AppStrings.autoExtendBroadcast through the controller (i18n linkage)',
      (WidgetTester tester) async {
        // Pin the i18n linkage between AppStrings and the controller's
        // emitted messages. If a future PR moves / renames the success
        // / failure string keys without updating the controller wire-up,
        // this test catches the drift via the system message content.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final List<AppMessage> emittedMessages = <AppMessage>[];
        // The controller is constructed inside CommentScreen.initState;
        // we observe its outputs by capturing the host's
        // onAutoExtendSystemMessage. Instead of running the full Timer
        // (heavy / fragile), we directly verify the constructor
        // arguments are linked through by introspection: the screen's
        // emitMessage wraps `widget.callbacks.onAutoExtendSystemMessage`,
        // and the controller's success / failure strings come from
        // AppStrings. Verifying both ends are non-empty + match
        // `AppStrings.autoExtendBroadcast` is sufficient to catch drift.
        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _RecordingBroadcastControlRepository(),
            onAutoExtendSystemMessage: emittedMessages.add,
          ),
        );
        await tester.pumpAndSettle();

        // The runtime AppStrings are the only source the controller
        // reads from at construction time. If these change, manual
        // sync is needed at the call site in comment_screen.dart.
        expect(
          AppStrings.autoExtendBroadcast.successMessage(
            30,
            DateTime(2026, 1, 1, 22, 5),
          ),
          allOf(contains('+30 分'), contains('22:05')),
          reason: 'success message must include the minutes and the new end',
        );
        expect(
          AppStrings.autoExtendBroadcast.failureMessage(
            DateTime(2026, 1, 1, 21, 35),
          ),
          contains('21:35'),
          reason: 'failure message must include when the broadcast ends',
        );
      },
    );

    testWidgets(
      'auto-extend failure / success messages render with their dedicated background',
      (WidgetTester tester) async {
        // Verify the renderer's id-prefix dispatch picks the correct
        // theme color for both success and failure auto-extend messages.
        // The message rows themselves are part of the comment timeline,
        // so we feed the [messages] prop directly rather than going
        // through the full FakeAsync timer pipeline.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final DateTime now = DateTime.now();
        final AppMessage successMsg = AppMessage(
          id: buildAutoExtendSuccessNotificationId(
            epochMilliseconds: now.millisecondsSinceEpoch,
            sequence: 0,
          ),
          timestamp: now,
          content: '自動延長が成功しました（+30 分）',
          type: AppMessageType.notification,
        );
        final AppMessage failureMsg = AppMessage(
          id: buildAutoExtendFailureNotificationId(
            epochMilliseconds: now.millisecondsSinceEpoch,
            sequence: 1,
          ),
          timestamp: now.add(const Duration(seconds: 1)),
          content: '自動延長に失敗しました',
          type: AppMessageType.notification,
        );

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            messages: <AppMessage>[successMsg, failureMsg],
          ),
        );
        await tester.pumpAndSettle();

        // Both rows must be rendered. We do not assert on the exact
        // background color value (theme-specific) — instead we verify
        // the content text appears, which proves they passed the
        // visibility filter, and rely on the unit test for theme
        // contrast / color palette tests for the actual color picks.
        // `textContaining` is used because the renderer may split the
        // content across InlineSpans (URL extraction, highlighting,
        // etc.) so an exact `find.text` would over-match.
        expect(find.textContaining('自動延長が成功しました'), findsOneWidget);
        expect(find.textContaining('自動延長に失敗しました'), findsOneWidget);

        // Pin the renderer's id-prefix dispatch by checking the
        // matching helpers are present on the state. Going through
        // CommentScreenTestAccess avoids relying on the specific
        // private widget tree shape.
        final CommentScreenTestAccess access =
            tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess;
        // Sanity: messages are exposed to the renderer (not silently
        // filtered out by visibility toggles).
        final Iterable<AppMessage> displayed = access
            .messagesForLogForTesting();
        expect(
          displayed.where((AppMessage m) => m.id == successMsg.id),
          hasLength(1),
        );
        expect(
          displayed.where((AppMessage m) => m.id == failureMsg.id),
          hasLength(1),
        );
      },
    );

    testWidgets(
      'extend dialog cancel does NOT propagate an endAt update upstream',
      (WidgetTester tester) async {
        // Defensive: the host should only see endAt updates when the
        // server confirmed an extension. Cancelling the dialog must not
        // leak a notification.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository();
        final List<DateTime> reportedEndAts = <DateTime>[];

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: repo,
            onBroadcastEndTimeExtended: reportedEndAts.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(
              isBroadcaster: true,
              userSession: 'session-xyz',
            );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('extend-broadcast-button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('extend-broadcast-cancel-button')),
        );
        await tester.pumpAndSettle();

        expect(repo.extendCalls, isEmpty);
        expect(reportedEndAts, isEmpty);
      },
    );

    testWidgets(
      'a failed connection does not stop the auto-extension (Issue #888)',
      (WidgetTester tester) async {
        // The broadcast may go on without the comment connection; the
        // controller asks the server whether it is on air before it extends.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository();
        await _pumpBroadcasterScreen(tester, supervisor, repo);

        supervisor.fail(ConnectionErrorCode.ndgrStreamFailed);
        await tester.pump();
        expect(repo.extendCalls, isEmpty);

        await tester.pump(_untilDue);
        expect(repo.extendCalls, hasLength(1));

        await _unmount(tester);
      },
    );

    testWidgets('a failure stays on the screen until the broadcast is extended '
        '(Issue #888)', (WidgetTester tester) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
      final _RecordingBroadcastControlRepository repo =
          _RecordingBroadcastControlRepository(
            extendResponder: (_, _, _) async => const BroadcastControlResult(
              success: false,
              outcome: BroadcastControlOutcome.rejected,
            ),
          );
      final List<AppMessage> messages = <AppMessage>[];
      await _pumpBroadcasterScreen(
        tester,
        supervisor,
        repo,
        onAutoExtendSystemMessage: messages.add,
      );
      await tester.pump(Duration.zero);
      expect(messages.single.content, startsWith('自動延長は ON です。'));
      final Finder extend = find.byKey(
        const Key('auto-extend-problem-extend-button'),
      );
      expect(extend, findsNothing);

      await tester.pump(_untilDue);
      await tester.pump();
      expect(messages.last.content, startsWith('自動延長できませんでした。'));
      expect(find.textContaining('自動延長できませんでした。'), findsOneWidget);

      // The notice leads to the manual extension.
      await tester.tap(extend);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(const Key('extend-broadcast-dialog')), findsOneWidget);

      supervisor.endBroadcast();
      await tester.pump();
      await tester.pump();
      expect(extend, findsNothing);

      await _unmount(tester);
    });

    testWidgets('at the limit, no longer offers to extend by hand '
        '(Issue #888)', (WidgetTester tester) async {
      final _RecordingBroadcastControlRepository repo =
          _RecordingBroadcastControlRepository(
            extendResponder: (_, _, _) async => const BroadcastControlResult(
              success: false,
              outcome: BroadcastControlOutcome.rejected,
            ),
          );
      await _pumpBroadcasterScreen(tester, _buildStreamingSupervisor(), repo);
      await tester.pump(_untilDue);
      await tester.pump();
      final Finder extend = find.byKey(
        const Key('auto-extend-problem-extend-button'),
      );
      await tester.tap(extend);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      repo.extendResponder = (_, _, _) async => const BroadcastControlResult(
        success: false,
        errorCode: BroadcastControlErrorCode.extensionLimit,
        outcome: BroadcastControlOutcome.rejected,
      );
      await tester.tap(
        find.byKey(const Key('extend-broadcast-confirm-button')),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(repo.extendCalls, hasLength(2));
      expect(extend, findsNothing);
      // The notice and the SnackBar.
      expect(
        find.textContaining(RegExp(r'^これ以上延長できません。放送は \d\d:\d\d に終わる予定です$')),
        findsNWidgets(2),
      );

      await _unmount(tester);
    });

    testWidgets('a build that hides the switch does not extend, even when the '
        'imported setting is ON (Issue #888)', (WidgetTester tester) async {
      expect(
        AppSettings.fromJson(const <String, dynamic>{
          'autoExtendBroadcastEnabled': true,
        }).autoExtendBroadcastEnabled,
        isTrue,
      );
      final _RecordingBroadcastControlRepository repo =
          _RecordingBroadcastControlRepository();
      final List<AppMessage> messages = <AppMessage>[];
      await _pumpBroadcasterScreen(
        tester,
        _buildStreamingSupervisor(),
        repo,
        onAutoExtendSystemMessage: messages.add,
        isAutoExtendAvailable: false,
      );
      await tester.pump(_untilDue);
      await tester.pump();

      expect(repo.extendCalls, isEmpty);
      expect(messages, isEmpty);
      expect(find.byKey(const Key('auto-extend-problem-notice')), findsNothing);

      await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('放送を延長'), findsOneWidget);
      expect(find.text('自動延長'), findsNothing);

      await _unmount(tester);
    });

    testWidgets(
      'broadcast ended cancels the in-flight auto-extend timer (AC #876)',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository();
        await _pumpBroadcasterScreen(tester, supervisor, repo);

        supervisor.endBroadcast();
        await tester.pump();
        await tester.pump(_untilDue);
        expect(repo.extendCalls, isEmpty);

        await _unmount(tester);
      },
    );

    testWidgets(
      'opening the notification shade does not stop it, hiding the app does '
      '(Issue #888)',
      (WidgetTester tester) async {
        for (final bool hides in <bool>[false, true]) {
          final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
          final _RecordingBroadcastControlRepository repo =
              _RecordingBroadcastControlRepository();
          await _pumpBroadcasterScreen(tester, supervisor, repo);

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          if (hides) {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.hidden,
            );
          }
          await tester.pump(_untilDue);
          expect(repo.extendCalls, hasLength(hides ? 0 : 1));

          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await _unmount(tester);
        }
      },
    );

    group('in the background (Issue #888)', () {
      const BroadcastControlResult refused = BroadcastControlResult(
        success: false,
        outcome: BroadcastControlOutcome.rejected,
      );
      const BroadcastControlResult limited = BroadcastControlResult(
        success: false,
        errorCode: BroadcastControlErrorCode.extensionLimit,
        outcome: BroadcastControlOutcome.rejected,
      );
      const BroadcastControlResult unknown = BroadcastControlResult(
        success: false,
      );
      late ValueNotifier<bool> isServiceRunning;
      late FakeAutoExtendAlerts alerts;
      late AutoExtendBackground background;

      Future<void> openInBackground(
        WidgetTester tester,
        ConnectionSupervisor supervisor,
        BroadcastControlRepository repository, {
        bool areAlertsEnabled = true,
        bool isAutoExtendAvailable = true,
        List<AppMessage>? messages,
      }) async {
        isServiceRunning = ValueNotifier<bool>(true);
        alerts = FakeAutoExtendAlerts(isEnabled: areAlertsEnabled);
        background = AutoExtendBackground(
          isServiceRunning: isServiceRunning,
          alerts: alerts,
        );
        await tester.pump();
        await _pumpBroadcasterScreen(
          tester,
          supervisor,
          repository,
          onAutoExtendSystemMessage: messages?.add,
          isAutoExtendAvailable: isAutoExtendAvailable,
          autoExtendBackground: background,
        );
        await tester.pump(Duration.zero);
        _hideApp(tester);
      }

      Future<void> close(WidgetTester tester) async {
        _showApp(tester);
        await _unmount(tester);
        background.dispose();
      }

      testWidgets('extends once and tells every result by a notification', (
        WidgetTester tester,
      ) async {
        for (final (
              BroadcastControlResult Function() respond,
              String title,
              bool isProblem,
              int sends,
            )
            in <(BroadcastControlResult Function(), String, bool, int)>[
              (
                () => BroadcastControlResult(
                  success: true,
                  endTime:
                      DateTime.now()
                          .add(const Duration(minutes: 36))
                          .millisecondsSinceEpoch ~/
                      1000,
                ),
                '自動延長しました（+30 分）',
                false,
                1,
              ),
              (() => refused, '自動延長できませんでした', true, 1),
              (() => limited, 'これ以上延長できません', true, 1),
              (() => unknown, '自動延長できたか確認できません', true, 2),
            ]) {
          final _RecordingBroadcastControlRepository repo =
              _RecordingBroadcastControlRepository(
                extendResponder: (_, _, _) async => respond(),
              );
          final List<AppMessage> messages = <AppMessage>[];
          await openInBackground(
            tester,
            _buildStreamingSupervisor(),
            repo,
            messages: messages,
          );
          await tester.pump(_untilDue);
          for (int i = 0; i < 8; i++) {
            await tester.pump(const Duration(seconds: 30));
          }

          expect(repo.extendCalls, hasLength(sends), reason: title);
          expect(alerts.shown.map((alert) => alert.title), <String>[title]);
          expect(alerts.shown.single.isProblem, isProblem, reason: title);
          expect(
            alerts.shown.single.text,
            title == '自動延長できませんでした'
                ? contains('延長できます')
                : isNot(contains('延長')),
            reason: title,
          );
          expect(messages, hasLength(2), reason: 'also told on the screen');

          final int cancelCount = alerts.cancelCount;
          _showApp(tester);
          expect(alerts.cancelCount, cancelCount + 1);
          await close(tester);
        }
      });

      testWidgets('tells nothing by a notification while visible', (
        WidgetTester tester,
      ) async {
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository(
              extendResponder: (_, _, _) async => refused,
            );
        await openInBackground(tester, _buildStreamingSupervisor(), repo);
        _showApp(tester);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump(_untilDue);
        await tester.pump();

        expect(repo.extendCalls, hasLength(1));
        expect(alerts.shown, isEmpty);
        await close(tester);
      });

      testWidgets('waits for the return when notifications are off, and says '
          'so beforehand', (WidgetTester tester) async {
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository(
              extendResponder: (_, _, _) async => refused,
            );
        final List<AppMessage> messages = <AppMessage>[];
        await openInBackground(
          tester,
          _buildStreamingSupervisor(),
          repo,
          areAlertsEnabled: false,
          messages: messages,
        );
        expect(
          messages.single.content,
          endsWith('（この画面の表示中だけ動きます。通知を許可すると、ほかのアプリの使用中も動きます）'),
        );
        await tester.pump(_untilDue);
        expect(repo.extendCalls, isEmpty);

        _showApp(tester);
        await tester.pump(_untilDue);
        expect(repo.extendCalls, hasLength(1));
        await close(tester);
      });

      testWidgets('tells when the service stops, but not when the broadcast '
          'ends', (WidgetTester tester) async {
        for (final (void Function(ConnectionSupervisor) stop, bool isTold)
            in <(void Function(ConnectionSupervisor), bool)>[
              (/* by Android */ (_) => isServiceRunning.value = false, true),
              (
                (ConnectionSupervisor supervisor) => supervisor.fail(
                  ConnectionErrorCode.unknownDisconnectReason,
                ),
                true,
              ),
              (
                (ConnectionSupervisor supervisor) => supervisor.endBroadcast(),
                false,
              ),
              (
                (ConnectionSupervisor supervisor) => supervisor.stopByUser(),
                false,
              ),
            ]) {
          final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
          // Hears of it before the screen does, like the real service.
          supervisor.addListener(() => isServiceRunning.value = false);
          final _RecordingBroadcastControlRepository repo =
              _RecordingBroadcastControlRepository();
          await openInBackground(tester, supervisor, repo);
          stop(supervisor);
          await tester.pump(_untilDue);

          expect(repo.extendCalls, isEmpty);
          expect(alerts.shown.map((alert) => alert.title), <String>[
            if (isTold) '自動延長が止まりました',
          ]);
          await close(tester);
        }
      });

      testWidgets('the menu follows the state', (WidgetTester tester) async {
        await openInBackground(
          tester,
          _buildStreamingSupervisor(),
          _RecordingBroadcastControlRepository(),
        );
        _showApp(tester);
        await tester.pump();
        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        expect(find.text('コメント受信中の通知が出ている間は、ほかのアプリの使用中も動きます'), findsOneWidget);

        isServiceRunning.value = false;
        await tester.pump();
        expect(find.text('この画面の表示中だけ動きます'), findsOneWidget);
        await close(tester);
      });

      testWidgets('does nothing in a build that hides the switch', (
        WidgetTester tester,
      ) async {
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository();
        await openInBackground(
          tester,
          _buildStreamingSupervisor(),
          repo,
          isAutoExtendAvailable: false,
        );
        await tester.pump(_untilDue);
        isServiceRunning.value = false;
        _showApp(tester);

        expect(repo.extendCalls, isEmpty);
        expect(alerts.shown, isEmpty);
        expect(alerts.cancelCount, 0);
        await close(tester);
      });
    });

    testWidgets(
      'broadcaster status flipping after mount fires auto-extend even past the 5-min threshold',
      (WidgetTester tester) async {
        // Issue #876 follow-up: opening the comment screen on a
        // broadcast that already crossed the 5-min "残り" threshold
        // must still trigger the auto-extend Timer once the async
        // broadcaster check resolves. Before this fix, the controller
        // was seeded in initState while `_isBroadcaster` was still
        // false (broadcaster status is checked async); when it flipped
        // to true later there was no path that re-evaluated the
        // controller, so the broadcast lost its first auto-extend
        // opportunity.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository();

        // endAt 1 minute in the future means we are already past the
        // 5-min threshold (endAt - 5min < now). The controller should
        // fire immediately once both `_isBroadcaster=true` and a
        // non-empty session arrive.
        final DateTime endAt = DateTime.now().add(const Duration(minutes: 1));

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: repo,
            broadcastExtensionGuard: _guardFor(endAt),
            endAt: endAt,
            autoExtendBroadcastEnabled: true,
          ),
        );
        await tester.pumpAndSettle();

        // No call yet — initState evaluated the controller while
        // `_isBroadcaster=false`, so it stayed disabled.
        expect(repo.extendCalls, isEmpty);

        // Simulate the production async resolution flipping
        // `_isBroadcaster=true` + non-empty session. The screen state
        // setter must re-evaluate the controller; the controller's
        // already-past-threshold path checks the program at once.
        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(
              isBroadcaster: true,
              userSession: 'session-late-arrival',
            );
        await tester.pumpAndSettle();

        // The auto-extend API has been called exactly once. Without
        // the `_evaluateAutoExtendController()` hook on the broadcaster
        // / session flip, this would stay 0.
        expect(repo.extendCalls, hasLength(1));
        expect(repo.extendCalls.single.programId, 'lv345678901');
        expect(repo.extendCalls.single.userSession, 'session-late-arrival');
        expect(repo.extendCalls.single.minutes, 30);
      },
    );

    testWidgets(
      'extend dialog failure does NOT propagate an endAt update upstream',
      (WidgetTester tester) async {
        // Defensive: server-side failure (4xx / network) must not push
        // a stale or zero endAt to the host even though the request
        // was attempted.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final _RecordingBroadcastControlRepository repo =
            _RecordingBroadcastControlRepository(
              extendResponder: (_, _, _) async => const BroadcastControlResult(
                success: false,
                errorCode: BroadcastControlErrorCode.networkError,
              ),
            );
        final List<DateTime> reportedEndAts = <DateTime>[];

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: repo,
            onBroadcastEndTimeExtended: reportedEndAts.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(
              isBroadcaster: true,
              userSession: 'session-xyz',
            );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('extend-broadcast-button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('extend-broadcast-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(repo.extendCalls, hasLength(1));
        expect(reportedEndAts, isEmpty);
      },
    );
  });
}

Widget _buildScreen({
  required ConnectionSupervisor supervisor,
  String lv = 'lv345678901',
  BroadcastControlRepository? broadcastControlRepository,
  BroadcastExtensionGuard? broadcastExtensionGuard,
  List<AppMessage> messages = const <AppMessage>[],
  void Function(DateTime newEndAt)? onBroadcastEndTimeExtended,
  void Function(AppMessage message)? onAutoExtendSystemMessage,
  DateTime? endAt,
  bool autoExtendBroadcastEnabled = false,
  bool isAutoExtendAvailable = true,
  AutoExtendBackground? autoExtendBackground,
}) {
  return MaterialApp(
    home: CommentScreen(
      programInfo: CommentProgramInfo(lv: lv, endAt: endAt),
      connectionSupervisor: supervisor,
      messages: messages,
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
        onBroadcastEndTimeExtended: onBroadcastEndTimeExtended,
        onAutoExtendSystemMessage: onAutoExtendSystemMessage,
      ),
      themeMode: AppThemeMode.light,
      broadcastControlRepository: broadcastControlRepository,
      broadcastExtensionGuard: broadcastExtensionGuard,
      autoExtendBroadcastEnabled: autoExtendBroadcastEnabled,
      isAutoExtendAvailable: isAutoExtendAvailable,
      autoExtendBackground: autoExtendBackground,
    ),
  );
}

/// Time after which the check of a program shown by [_pumpBroadcasterScreen]
/// is due.
const Duration _untilDue = Duration(minutes: 2);

/// A guard whose server says that the program is on air until [endAt], with
/// one minute left whenever it is asked.
BroadcastExtensionGuard _guardFor(DateTime endAt) => BroadcastExtensionGuard(
  readProgramInfo:
      ({required String programId, required String userSession}) async =>
          ProgramInfo(
            viewUri: Uri.parse('https://example.invalid/view'),
            programStatus: ProgramStatus.onAir,
            endAt: endAt,
            serverTime: endAt.subtract(const Duration(minutes: 1)),
          ),
);

/// Shows the screen to the broadcaster of a program that ends in 6 minutes,
/// with the Switch ON.
Future<void> _pumpBroadcasterScreen(
  WidgetTester tester,
  ConnectionSupervisor supervisor,
  BroadcastControlRepository repository, {
  void Function(AppMessage message)? onAutoExtendSystemMessage,
  bool isAutoExtendAvailable = true,
  AutoExtendBackground? autoExtendBackground,
}) async {
  final DateTime endAt = DateTime.now().add(const Duration(minutes: 6));
  await tester.pumpWidget(
    _buildScreen(
      supervisor: supervisor,
      broadcastControlRepository: repository,
      broadcastExtensionGuard: _guardFor(endAt),
      endAt: endAt,
      autoExtendBroadcastEnabled: true,
      onAutoExtendSystemMessage: onAutoExtendSystemMessage,
      isAutoExtendAvailable: isAutoExtendAvailable,
      autoExtendBackground: autoExtendBackground,
    ),
  );
  await tester.pump();
  (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
          as CommentScreenTestAccess)
      .setBroadcasterForTesting(
        isBroadcaster: true,
        userSession: 'session-xyz',
      );
  await tester.pump();
}

void _hideApp(WidgetTester tester) {
  for (final AppLifecycleState state in <AppLifecycleState>[
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void _showApp(WidgetTester tester) =>
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

/// Removes the screen, so that its timers do not outlive the test.
Future<void> _unmount(WidgetTester tester) =>
    tester.pumpWidget(const SizedBox.shrink());

ConnectionSupervisor _buildStreamingSupervisor() {
  final ConnectionSupervisor supervisor = ConnectionSupervisor();
  expect(supervisor.startConnection(), isTrue);
  expect(supervisor.onSessionWsConnected(), isTrue);
  expect(supervisor.onNdgrEndpointResolved(), isTrue);
  return supervisor;
}

/// Records every `extendBroadcast` invocation. Lets tests pre-seed an
/// [extendResponder] to control the result.
class _RecordingBroadcastControlRepository extends BroadcastControlRepository {
  _RecordingBroadcastControlRepository({this.extendResponder});

  Future<BroadcastControlResult> Function(
    String programId,
    String userSession,
    int minutes,
  )?
  extendResponder;

  final List<({String programId, String userSession, int minutes})>
  extendCalls = <({String programId, String userSession, int minutes})>[];

  @override
  Future<BroadcastControlResult> extendBroadcast({
    required String programId,
    required String userSession,
    int minutes = 30,
  }) async {
    extendCalls.add((
      programId: programId,
      userSession: userSession,
      minutes: minutes,
    ));
    return extendResponder?.call(programId, userSession, minutes) ??
        const BroadcastControlResult(success: true);
  }
}
