import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/onboarding/onboarding_store.dart';
import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/data/connection/comment_post_ws_connector.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/domain/connection/connection_clients.dart';
import 'package:comerune/domain/connection/session_ws_client.dart'
    show SessionWsChannel;
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/main.dart';

import 'helpers/fake_session_ws_channel.dart';
import 'helpers/in_memory_shared_preferences.dart';
import 'helpers/in_memory_user_session_store.dart';
import 'helpers/test_oauth_auth_controller.dart';

void main() {
  testWidgets('ComeruneApp boots to select screen', (
    WidgetTester tester,
  ) async {
    final InMemorySharedPreferences prefs = InMemorySharedPreferences();
    final SettingsStore settingsStore = SharedPreferencesSettingsStore(
      prefs: prefs,
    );

    // Mark onboarding as completed so no dialog appears.
    final OnboardingStore onboardingStore = SharedPreferencesOnboardingStore(
      prefs: prefs,
    );
    await onboardingStore.markCompleted();

    await tester.pumpWidget(
      ComeruneApp(
        settingsStore: settingsStore,
        initialSettings: AppSettings.defaults,
        userSessionStore: InMemoryUserSessionStore(),
        onboardingStore: onboardingStore,
        oauthAuthController: buildTestOAuthAuthController(),
      ),
    );
    await tester.pumpAndSettle();

    // Flush follow-program fetch retry timers (exponential backoff:
    // 1s + 2s) so no pending timer remains after the test.
    await tester.pump(const Duration(seconds: 4));

    expect(find.byKey(const Key('select_screen_input')), findsOneWidget);
    expect(
      find.byKey(const Key('select_screen_connect_button')),
      findsOneWidget,
    );
    expect(find.text('接続開始'), findsOneWidget);
    // No onboarding dialog
    expect(find.text('comerune へようこそ'), findsNothing);
  });

  testWidgets('ComeruneApp shows onboarding dialog when not completed', (
    WidgetTester tester,
  ) async {
    final InMemorySharedPreferences prefs = InMemorySharedPreferences();
    final SettingsStore settingsStore = SharedPreferencesSettingsStore(
      prefs: prefs,
    );
    final OnboardingStore onboardingStore = SharedPreferencesOnboardingStore(
      prefs: prefs,
    );

    await tester.pumpWidget(
      ComeruneApp(
        settingsStore: settingsStore,
        initialSettings: AppSettings.defaults,
        userSessionStore: InMemoryUserSessionStore(),
        onboardingStore: onboardingStore,
        oauthAuthController: buildTestOAuthAuthController(),
      ),
    );
    await tester.pumpAndSettle();

    // Dialog is shown on top of SelectScreen
    expect(find.text('comerune へようこそ'), findsOneWidget);
    // SelectScreen is behind the dialog (still in widget tree)
    expect(find.byKey(const Key('select_screen_input')), findsOneWidget);

    // Flush follow-program fetch retry timers.
    await tester.pump(const Duration(seconds: 4));
  });

  group('session WebSocket adapter', () {
    test('a post that finishes opening after the connection was replaced '
        'sends nothing and keeps the newer client (Issue #1036)', () async {
      final List<FakeSessionWsChannel> opened = <FakeSessionWsChannel>[];
      final List<Completer<String>> sessionReads = <Completer<String>>[];
      final SessionWsClient adapter = createSessionWsClientAdapterForTest(
        lvProvider: () => 'lv123456789',
        programInfoResolver: ProgramInfoResolver(),
        commentPostConnector: CommentPostWsConnector(
          // Holds a post right before it hands its client to the adapter.
          userSessionProvider: () {
            sessionReads.add(Completer<String>());
            return sessionReads.last.future;
          },
          channelFactory: (_, _) {
            opened.add(respondingSessionWsChannel());
            return opened.last;
          },
        ),
      );
      Future<CommentPostResult> post() =>
          adapter.postComment(text: 'hello', vpos: 0, isAnonymous: false);

      final Future<CommentPostResult> stale = post();
      await adapter.disconnect();
      final Future<CommentPostResult> current = post();
      sessionReads[1].complete('');
      expect((await current).success, isTrue);

      sessionReads[0].complete('');
      expect((await stale).success, isFalse);
      expect((await post()).success, isTrue);

      expect(opened, hasLength(1));
      expect(opened.single.closeCount, 0);
      await adapter.disconnect();
      expect(opened.single.closeCount, 1);
    });

    group('when programinfo fails (Issue #1035)', () {
      /// Connects while programinfo answers [error], and returns the kind of
      /// the failure, or `null` when the fallback found the endpoint.
      Future<SessionWsConnectFailureKind?> connect(
        ProgramInfoResolveException error, {
        required SessionWsChannel Function() openFallback,
        void Function()? onProgramNotFound,
      }) async {
        final SessionWsClient adapter = createSessionWsClientAdapterForTest(
          lvProvider: () => 'lv123456789',
          programInfoResolver: _FailingProgramInfoResolver(error),
          commentPostConnector: CommentPostWsConnector(
            userSessionProvider: () async => '',
          ),
          sessionChannelFactory: (_, _) => openFallback(),
          onProgramNotFound: onProgramNotFound,
        );
        try {
          await adapter.connectAndResolveEndpoints();
          return null;
        } on SessionWsConnectException catch (failure) {
          return failure.kind;
        } finally {
          await adapter.disconnect();
        }
      }

      test('reports a missing program without trying the fallback', () async {
        int fallbacks = 0;
        int notices = 0;

        final SessionWsConnectFailureKind? kind = await connect(
          ProgramInfoResolveException('404', programNotFound: true),
          openFallback: () {
            fallbacks += 1;
            return FakeSessionWsChannel();
          },
          onProgramNotFound: () => notices += 1,
        );

        expect(kind, SessionWsConnectFailureKind.programNotFound);
        expect(notices, 1);
        expect(fallbacks, 0);
      });

      test('reports why programinfo refused when the fallback fails too, and '
          'any other failure as temporary', () async {
        const Map<int, SessionWsConnectFailureKind> expected =
            <int, SessionWsConnectFailureKind>{
              401: SessionWsConnectFailureKind.loginRequired,
              403: SessionWsConnectFailureKind.notWatchable,
              500: SessionWsConnectFailureKind.connectFailed,
            };
        for (final int status in expected.keys) {
          expect(
            await connect(
              ProgramInfoResolveException('$status', statusCode: status),
              openFallback: () => throw StateError('refused'),
            ),
            expected[status],
            reason: 'HTTP $status',
          );
        }
      });

      test('still connects when only the fallback works', () async {
        expect(
          await connect(
            ProgramInfoResolveException('401', statusCode: 401),
            openFallback: () => FakeSessionWsChannel()
              ..pushIncoming(
                '{"viewUri":"https://example.com/api/view/v4/abc"}',
              ),
          ),
          isNull,
        );
      });
    });
  });
}

class _FailingProgramInfoResolver extends Fake implements ProgramInfoResolver {
  _FailingProgramInfoResolver(this._error);

  final ProgramInfoResolveException _error;

  @override
  Future<ProgramInfo> resolve({
    required String lv,
    String userSession = '',
    ProgramInfoWatchPageLookup? watchPageLookup,
  }) async => throw _error;
}
