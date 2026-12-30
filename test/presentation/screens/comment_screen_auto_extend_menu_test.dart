import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/broadcast_extension_guard.dart';
import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/presentation/screens/comment_screen.dart';
import 'package:comerune/presentation/screens/comment_screen_config.dart';

void main() {
  group('CommentScreen AppBar overflow "自動延長" toggle', () {
    testWidgets('is hidden by default (non-broadcaster, no repository)', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(_buildScreen(supervisor: supervisor));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('auto-extend-broadcast-toggle')),
        findsNothing,
      );
      // Sanity: other items still render so the menu itself is healthy.
      expect(find.byKey(const Key('comment-search-button')), findsOneWidget);
    });

    testWidgets('is hidden for broadcaster when no repository is wired', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(_buildScreen(supervisor: supervisor));
      await tester.pumpAndSettle();

      final CommentScreenTestAccess access = tester.state<State<CommentScreen>>(
        find.byType(CommentScreen),
      ) as CommentScreenTestAccess;
      access.setBroadcasterForTesting(isBroadcaster: true);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('auto-extend-broadcast-toggle')),
        findsNothing,
      );
    });

    testWidgets(
      'is shown for broadcaster + repository, with Switch reflecting the param',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: true,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('auto-extend-broadcast-toggle')),
          findsOneWidget,
        );
        // Switch displays the initial param value.
        final Switch switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isTrue);
      },
    );

    testWidgets(
      'menu lays the auto-extend toggle between manual extend and end-broadcast',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();

        final double extendY = tester
            .getCenter(find.byKey(const Key('extend-broadcast-button')))
            .dy;
        final double autoExtendY = tester
            .getCenter(find.byKey(const Key('auto-extend-broadcast-toggle')))
            .dy;
        final double endY = tester
            .getCenter(find.byKey(const Key('end-broadcast-button')))
            .dy;
        expect(
          extendY < autoExtendY,
          isTrue,
          reason:
              'manual extend stays above auto-extend (action first, '
              'persistent toggle second)',
        );
        expect(
          autoExtendY < endY,
          isTrue,
          reason:
              'auto-extend stays above end-broadcast so the destructive '
              'end action remains the bottom-most broadcaster control',
        );
      },
    );

    testWidgets(
      'tapping the row invokes onAutoExtendBroadcastChanged with the toggled value '
      'AND keeps the menu open so the broadcaster can verify the new state',
      (WidgetTester tester) async {
        // Issue #875 follow-up (UX): the auto-extend toggle row must
        // NOT close the overflow menu on tap. Other broadcaster
        // controls close the menu (their tap navigates away to a
        // dialog or destructive flow), but a persistent toggle should
        // stay visible so the user sees the new ON/OFF state without
        // having to reopen the menu.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final List<bool> reportedValues = <bool>[];

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: false,
            onAutoExtendBroadcastChanged: reportedValues.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('auto-extend-broadcast-toggle')));
        await tester.pumpAndSettle();

        // Off → On: callback fires.
        expect(reportedValues, <bool>[true]);

        // The menu must STILL be open (other rows are visible).
        // Without the inner-InkWell tap-absorption the PopupMenuItem
        // would have popped here.
        expect(
          find.byKey(const Key('extend-broadcast-button')),
          findsOneWidget,
          reason: 'menu must remain open after toggling auto-extend',
        );
        expect(find.byKey(const Key('end-broadcast-button')), findsOneWidget);
        // Switch reflects the new ON state IN-PLACE.
        Switch switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isTrue);

        // Second tap: On → Off, menu still open, Switch flips back.
        await tester.tap(find.byKey(const Key('auto-extend-broadcast-toggle')));
        await tester.pumpAndSettle();
        expect(reportedValues, <bool>[true, false]);
        expect(
          find.byKey(const Key('extend-broadcast-button')),
          findsOneWidget,
          reason: 'menu must remain open after a second toggle',
        );
        switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isFalse);
      },
    );

    testWidgets(
      'tap with no callback wired flips local UI state without throwing',
      (WidgetTester tester) async {
        // Defensive: hosts that wire CommentScreen without a callback
        // (legacy / minimal harnesses) must still see the Switch toggle
        // visually so the user is not stuck on stale UI. The handler is
        // null-safe via `?.call`, so we pin that contract here.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: false,
            // intentionally omit onAutoExtendBroadcastChanged
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('auto-extend-broadcast-toggle')));
        await tester.pumpAndSettle();

        // Menu stays open and the Switch must reflect the local cache
        // (true) even though no callback was wired to persist anything
        // upstream.
        final Switch switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isTrue);
      },
    );

    testWidgets(
      'parent rebuild with unchanged autoExtendBroadcastEnabled keeps the user-toggled local cache',
      (WidgetTester tester) async {
        // Issue #875: the optimistic local cache must NOT be reset by
        // unrelated parent rebuilds (those that pass the same prop value
        // again). Without this guard a parent setState that happens
        // between user tap and SharedPreferences round-trip would snap
        // the Switch back to the persisted value.
        //
        // Mirrors the equality-check rationale documented for
        // `_sortOrder` re-seed (Issue #774): same-value rebuild = no-op,
        // genuine prop change = re-seed.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final List<bool> reportedValues = <bool>[];

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: false,
            onAutoExtendBroadcastChanged: reportedValues.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        // User toggles Switch ON.
        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('auto-extend-broadcast-toggle')));
        await tester.pumpAndSettle();
        expect(reportedValues, <bool>[true]);

        // Dismiss the still-open menu so the parent rebuild below
        // mounts cleanly (the toggle row no longer auto-closes the
        // menu — see the dedicated "stay open" test). Tapping the
        // barrier outside the menu rect closes the popup route.
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Parent rebuilds with the SAME prop value (e.g. unrelated
        // setState) — local cache must remain ON.
        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: false,
            onAutoExtendBroadcastChanged: reportedValues.add,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();
        final Switch switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isTrue);
      },
    );

    testWidgets(
      'menu row exposes a toggleable Semantics node (button + toggled state)',
      (WidgetTester tester) async {
        // Pin the screen-reader contract: the row must announce as a
        // toggleable button with the current ON/OFF state. Without this
        // a future build refactor could silently drop the
        // `Semantics(toggled:)` annotation and we would only notice via
        // an accessibility audit.
        //
        // We verify the Semantics widget configuration directly rather
        // than via the rendered tree because Switch / PopupMenuItem
        // emit their own semantic nodes internally; inspecting the
        // configured properties keeps the test version-stable.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: true,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();

        // Find the explicit Semantics widget inside the row — this is
        // the one we author in `OverflowMenuToggleRow`. `firstWhere`
        // over `widgetList<Semantics>` keeps the test resilient to the
        // additional implicit Semantics nodes Material wraps around its
        // menu items (e.g. for InkWell).
        final Semantics? rowSemantics = tester
            .widgetList<Semantics>(
              find.descendant(
                of: find.byKey(const Key('auto-extend-broadcast-toggle')),
                matching: find.byType(Semantics),
              ),
            )
            .where(
              (Semantics s) =>
                  s.properties.label == '自動延長' && s.properties.button == true,
            )
            .firstOrNull;
        expect(
          rowSemantics,
          isNotNull,
          reason: 'expected a Semantics(button:true, label:"自動延長") node',
        );
        expect(rowSemantics!.properties.toggled, isTrue);
      },
    );

    testWidgets(
      'parent re-passing a different autoExtendBroadcastEnabled re-seeds the local cache',
      (WidgetTester tester) async {
        // Issue #875: Settings Import / restore-defaults path. The
        // parent ValueNotifier flips and the child must reflect the new
        // value rather than keeping the user’s last manual toggle.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: false,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        // Parent rebuilds with the prop flipped.
        await tester.pumpWidget(
          _buildScreen(
            supervisor: supervisor,
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: true,
          ),
        );
        await tester.pumpAndSettle();

        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();

        final Switch switchWidget = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const Key('auto-extend-broadcast-toggle')),
            matching: find.byType(Switch),
          ),
        );
        expect(switchWidget.value, isTrue);
      },
    );

    for (final double scale in <double>[1.0, 1.15, 1.3, 2.0]) {
      testWidgets('broadcaster entries do not overflow at text scale $scale', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.pumpWidget(
          _buildScreen(
            supervisor: _buildStreamingSupervisor(),
            broadcastControlRepository: _NoOpBroadcastControlRepository(),
            autoExtendBroadcastEnabled: true,
          ),
        );
        await tester.pumpAndSettle();
        (tester.state<State<CommentScreen>>(find.byType(CommentScreen))
                as CommentScreenTestAccess)
            .setBroadcasterForTesting(isBroadcaster: true);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final Finder toggle = find.byKey(
          const Key('auto-extend-broadcast-toggle'),
        );
        final Rect label = tester.getRect(
          find.descendant(of: toggle, matching: find.text('自動延長')),
        );
        final Rect switchRect = tester.getRect(
          find.descendant(of: toggle, matching: find.byType(Switch)),
        );
        expect(label.right, lessThanOrEqualTo(switchRect.left));
        expect(
          tester.getRect(find.text('終了の約5分前に30分延長')).right,
          lessThanOrEqualTo(switchRect.left),
        );
        expect(
          switchRect.right,
          lessThanOrEqualTo(tester.getRect(toggle).right),
        );
      });
    }

    testWidgets('tells below the switch what will happen (Issue #888)', (
      WidgetTester tester,
    ) async {
      final DateTime endAt = DateTime.now().add(const Duration(hours: 1));
      final List<AppMessage> messages = <AppMessage>[];
      await tester.pumpWidget(
        _buildScreen(
          supervisor: _buildStreamingSupervisor(),
          broadcastControlRepository: _NoOpBroadcastControlRepository(),
          broadcastExtensionGuard: BroadcastExtensionGuard(
            readProgramInfo: ({
              required String programId,
              required String userSession,
            }) async => throw StateError('not due'),
          ),
          endAt: endAt,
          onAutoExtendSystemMessage: messages.add,
        ),
      );
      await tester.pumpAndSettle();
      (tester.state<State<CommentScreen>>(
        find.byType(CommentScreen),
      ) as CommentScreenTestAccess).setBroadcasterForTesting(
        isBroadcaster: true,
        userSession: 'session-xyz',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('appbar-overflow-menu')));
      await tester.pumpAndSettle();
      final Finder toggle = find.byKey(
        const Key('auto-extend-broadcast-toggle'),
      );
      expect(find.text('終了の約5分前に30分延長'), findsOneWidget);
      expect(find.text('この画面の表示中だけ動きます'), findsNothing);
      // Starts where the names of the items start, and the switch is centered
      // beside the two lines.
      final Rect name = tester.getRect(find.text('自動延長'));
      final Finder description = find.text('終了の約5分前に30分延長');
      expect(tester.getRect(description).left, name.left);
      expect(
        name.left,
        moreOrLessEquals(tester.getRect(find.text('放送を延長')).left),
      );
      expect(
        tester
            .getCenter(
              find.descendant(of: toggle, matching: find.byType(Switch)),
            )
            .dy,
        moreOrLessEquals(tester.getCenter(toggle).dy),
      );

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('終了の約5分前に30分延長'), findsOneWidget);
      // Read out together with the switch.
      expect(
        tester.getSemantics(toggle),
        isSemantics(hasToggledState: true, isToggled: true),
      );
      expect(
        tester.getSemantics(toggle).getSemanticsData().label,
        allOf(
          startsWith('自動延長'),
          contains('終了の約5分前に30分延長'),
          contains('この画面の表示中だけ動きます'),
        ),
      );
      // The user switched it ON just now, so the comment list does not tell.
      expect(messages, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

Widget _buildScreen({
  required ConnectionSupervisor supervisor,
  String lv = 'lv345678901',
  BroadcastControlRepository? broadcastControlRepository,
  BroadcastExtensionGuard? broadcastExtensionGuard,
  DateTime? endAt,
  void Function(AppMessage message)? onAutoExtendSystemMessage,
  bool autoExtendBroadcastEnabled = false,
  void Function(bool enabled)? onAutoExtendBroadcastChanged,
}) {
  return MaterialApp(
    home: CommentScreen(
      programInfo: CommentProgramInfo(lv: lv, endAt: endAt),
      connectionSupervisor: supervisor,
      messages: const <AppMessage>[],
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
        onAutoExtendBroadcastChanged: onAutoExtendBroadcastChanged,
        onAutoExtendSystemMessage: onAutoExtendSystemMessage,
      ),
      themeMode: AppThemeMode.light,
      broadcastControlRepository: broadcastControlRepository,
      broadcastExtensionGuard: broadcastExtensionGuard,
      autoExtendBroadcastEnabled: autoExtendBroadcastEnabled,
    ),
  );
}

ConnectionSupervisor _buildStreamingSupervisor() {
  final ConnectionSupervisor supervisor = ConnectionSupervisor();
  expect(supervisor.startConnection(), isTrue);
  expect(supervisor.onSessionWsConnected(), isTrue);
  expect(supervisor.onNdgrEndpointResolved(), isTrue);
  return supervisor;
}

/// Stub Repository that is wired only to satisfy `canEndBroadcast`'s
/// non-null check. None of these tests exercise the network-bound
/// methods so all overrides return without touching the base class.
class _NoOpBroadcastControlRepository extends BroadcastControlRepository {
  _NoOpBroadcastControlRepository();
}
