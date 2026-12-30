import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/onboarding/onboarding_store.dart';
import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/data/connection/comment_post_ws_connector.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/data/connection/watch_page_web_socket_url_resolver.dart';
import 'package:comerune/domain/connection/connection_clients.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/connection/session_ws_client.dart'
    show SessionWsChannel;
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/main.dart';
import 'package:comerune/presentation/select/select_screen.dart';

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

  testWidgets('ComeruneApp keeps the program info while reconnecting to the '
      'same program, and clears it for any other opening', (
    WidgetTester tester,
  ) async {
    final InMemorySharedPreferences prefs = InMemorySharedPreferences();
    final OnboardingStore onboardingStore = SharedPreferencesOnboardingStore(
      prefs: prefs,
    );
    await onboardingStore.markCompleted();
    await tester.pumpWidget(
      ComeruneApp(
        settingsStore: SharedPreferencesSettingsStore(prefs: prefs),
        initialSettings: AppSettings.defaults,
        userSessionStore: InMemoryUserSessionStore(),
        onboardingStore: onboardingStore,
        oauthAuthController: buildTestOAuthAuthController(),
      ),
    );
    // Flush follow-program fetch retry timers.
    await tester.pump(const Duration(seconds: 4));

    final SelectScreen host = tester.widget<SelectScreen>(
      find.byType(SelectScreen),
    );
    final DateTime beginAt = DateTime.utc(2026, 1, 1, 12, 0, 30);
    final DateTime vposBaseAt = DateTime.utc(2026, 1, 1, 12);
    Future<void> prepare(String lv) =>
        host.onPrepareConnection!(lv, AppSettings.defaults);
    void resolveProgramInfo() {
      host.programTitleNotifier!.value = 'Title';
      host.broadcasterNameNotifier!.value = 'Broadcaster';
      host.supplierUserIdNotifier!.value = '1';
      host.beginAtNotifier!.value = beginAt;
      host.vposBaseAtNotifier!.value = vposBaseAt;
    }

    List<Object?> shown() => <Object?>[
      host.programTitleNotifier!.value,
      host.broadcasterNameNotifier!.value,
      host.beginAtNotifier!.value,
      host.vposBaseAtNotifier!.value,
    ];
    final List<Object?> kept = <Object?>[
      'Title',
      'Broadcaster',
      beginAt,
      vposBaseAt,
    ];
    const List<Object?> cleared = <Object?>[null, null, null, null];

    await prepare('lv1');
    resolveProgramInfo();
    for (int reconnect = 1; reconnect <= 2; reconnect += 1) {
      await prepare('lv1');
      expect(shown(), kept, reason: 'reconnect $reconnect');
      // SelectScreen loads the nicknames and colors when the ID arrives, so
      // it has to arrive again.
      expect(host.supplierUserIdNotifier!.value, isNull);
    }

    // Cleared at once, not after the preparation.
    final Future<void> switching = prepare('lv2');
    expect(shown(), cleared, reason: 'another program');
    expect(host.supplierUserIdNotifier!.value, isNull);
    await switching;

    // The program may have ended since the user left it.
    resolveProgramInfo();
    await host.onUserStopped!();
    await prepare('lv2');
    expect(shown(), cleared, reason: 'the same program opened again');
    expect(host.supplierUserIdNotifier!.value, isNull);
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
          httpClientFactory: () => throw const SocketException('offline'),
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
      sessionReads[1].complete('session-value');
      expect((await current).success, isTrue);

      sessionReads[0].complete('session-value');
      expect((await stale).success, isFalse);
      final Future<CommentPostResult> next = post();
      sessionReads[2].complete('session-value');
      expect((await next).success, isTrue);

      expect(opened, hasLength(1));
      expect(opened.single.closeCount, 0);
      await adapter.disconnect();
      expect(opened.single.closeCount, 1);
    });

    group('fallback through the watch page (Issue #1109)', () {
      const String token = 'secret-token';
      final Uri pageUrl = Uri.parse(
        'wss://a.live2.nicovideo.jp/unama/wsapi/v2/watch/1'
        '?audience_token=$token&frontend_id=9',
      );
      final Uri idOnlyUrl = Uri.parse(
        'wss://a.live2.nicovideo.jp/wsapi/v2/watch/lv123456789',
      );
      FakeSessionWsChannel channelWithEndpoint() =>
          FakeSessionWsChannel()
            ..pushIncoming('{"viewUri":"https://example.com/api/view/v4/abc"}');

      late List<(Uri, Map<String, String>)> opened;
      late List<Uri?> timeshifts;
      late List<String> titles;
      late List<(String?, String)> broadcasters;
      late List<DateTime> starts;
      late List<DateTime> vposBases;
      late String storedSession;
      late List<FakeSessionWsChannel> postChannels;
      late int pageReads;
      late String lv;

      setUp(() {
        opened = <(Uri, Map<String, String>)>[];
        timeshifts = <Uri?>[];
        titles = <String>[];
        broadcasters = <(String?, String)>[];
        starts = <DateTime>[];
        vposBases = <DateTime>[];
        postChannels = <FakeSessionWsChannel>[];
        pageReads = 0;
        lv = 'lv123456789';
      });

      SessionWsClient build(
        ProgramInfoResolver programInfo,
        FutureOr<WatchPageWebSocketUrlResult> Function() page, {
        SessionWsChannel Function(Uri uri)? open,
        String userSession = '',
      }) {
        storedSession = userSession;
        final SessionWsClient adapter = createSessionWsClientAdapterForTest(
          lvProvider: () => lv,
          programInfoResolver: programInfo,
          commentPostConnector: CommentPostWsConnector(
            userSessionProvider: () async => storedSession,
            httpClientFactory: () => throw const SocketException('offline'),
            channelFactory: (_, _) {
              postChannels.add(respondingSessionWsChannel());
              return postChannels.last;
            },
          ),
          sessionChannelFactory: (Uri uri, Map<String, String> headers) {
            opened.add((uri, headers));
            return open == null ? channelWithEndpoint() : open(uri);
          },
          watchPageLookup:
              ({required String lv, required String userSession}) async {
                pageReads += 1;
                return page();
              },
          onTimeshiftDetected: timeshifts.add,
          onProgramTitleResolved: titles.add,
          onBroadcasterNameResolved: (String? userId, String name) =>
              broadcasters.add((userId, name)),
          onBeginAtResolved: starts.add,
          onVposBaseAtResolved: vposBases.add,
          userSession: userSession,
        );
        addTearDown(adapter.disconnect);
        return adapter;
      }

      Future<SessionWsConnectException> failureOf(SessionWsClient adapter) =>
          adapter.connectAndResolveEndpoints().then<SessionWsConnectException>(
            (_) => throw StateError('connected'),
            onError: (Object error) => error as SessionWsConnectException,
          );

      test('gets the endpoint with the authenticated URL, whether or not the '
          'user is logged in, for every programinfo failure', () async {
        final Map<String, ProgramInfoResolver> failures =
            <String, ProgramInfoResolver>{
              for (final int status in <int>[401, 403, 404, 500])
                'HTTP $status': _FailingProgramInfoResolver(
                  ProgramInfoResolveException('$status', statusCode: status),
                ),
              'timeout': _FailingProgramInfoResolver(TimeoutException('slow')),
            };
        for (final String userSession in <String>['', 'session-value']) {
          for (final MapEntry<String, ProgramInfoResolver> failure
              in failures.entries) {
            opened.clear();
            pageReads = 0;
            final SessionWsClient adapter = build(
              failure.value,
              () => WatchPageWebSocketUrlResult.resolved(pageUrl),
              userSession: userSession,
            );

            final SessionEndpoints endpoints = await adapter
                .connectAndResolveEndpoints();

            final String reason = '${failure.key}, session "$userSession"';
            expect(endpoints.ndgrViewApiUri, isNotNull, reason: reason);
            expect(pageReads, 1, reason: reason);
            expect(opened.single.$1, pageUrl, reason: reason);
            expect(
              opened.single.$2['Cookie'],
              userSession.isEmpty ? isNull : 'user_session=$userSession',
              reason: reason,
            );
            await adapter.disconnect();
          }
        }
      });

      test('takes the program title from the page only when programinfo has '
          'none', () async {
        for (final (String? fromApi, String? fromPage, List<String> expected)
            in <(String?, String?, List<String>)>[
              (null, 'Page Title', <String>['Page Title']),
              (null, null, <String>[]),
              ('API Title', 'Page Title', <String>['API Title']),
            ]) {
          titles.clear();
          await build(
            _FailingProgramInfoResolver(
              ProgramInfoResolveException('401', title: fromApi),
            ),
            () => WatchPageWebSocketUrlResult.resolved(
              pageUrl,
              programTitle: fromPage,
            ),
          ).connectAndResolveEndpoints();

          expect(titles, expected, reason: 'API: $fromApi, page: $fromPage');
        }
      });

      test('takes the broadcaster and the start from the page', () async {
        final DateTime beginAt = DateTime.utc(2026, 1, 1, 12, 0, 30);
        final DateTime vposBaseAt = DateTime.utc(2026, 1, 1, 12);
        await build(
          _FailingProgramInfoResolver(ProgramInfoResolveException('401')),
          () => WatchPageWebSocketUrlResult.resolved(
            pageUrl,
            broadcasterName: 'Broadcaster',
            beginAt: beginAt,
            vposBaseAt: vposBaseAt,
          ),
        ).connectAndResolveEndpoints();

        expect(broadcasters, <(String?, String)>[(null, 'Broadcaster')]);
        expect(starts, <DateTime>[beginAt]);
        expect(vposBases, <DateTime>[vposBaseAt]);
      });

      test('gives the broadcaster of an ended program, but no start to count '
          'up from', () async {
        for (final ProgramInfoResolver programInfo in <ProgramInfoResolver>[
          _FailingProgramInfoResolver(
            ProgramInfoResolveException(
              '401',
              broadcasterName: 'Broadcaster',
              loginRequiredForEndedProgram: true,
            ),
          ),
          _FailingProgramInfoResolver(ProgramInfoResolveException('500')),
        ]) {
          broadcasters.clear();
          final SessionWsConnectException error = await failureOf(
            build(
              programInfo,
              () => WatchPageWebSocketUrlResult.resolved(
                pageUrl,
                programEnded: true,
                broadcasterName: 'Broadcaster',
                beginAt: DateTime.utc(2026),
                vposBaseAt: DateTime.utc(2026),
              ),
            ),
          );

          expect(error.kind, SessionWsConnectFailureKind.broadcastEnded);
          expect(broadcasters, <(String?, String)>[(null, 'Broadcaster')]);
          expect(starts, isEmpty);
          expect(vposBases, isEmpty);
        }
      });

      test('posts over the connection opened with the login, and sends nothing '
          'after a logout', () async {
        final FakeSessionWsChannel channel = respondingSessionWsChannel()
          ..pushIncoming('{"viewUri":"https://example.com/api/view/v4/abc"}');
        final SessionWsClient adapter = build(
          _FailingProgramInfoResolver(TimeoutException('slow')),
          () => WatchPageWebSocketUrlResult.resolved(pageUrl),
          open: (_) => channel,
          userSession: 'session-value',
        );
        await adapter.connectAndResolveEndpoints();
        Future<CommentPostResult> post() =>
            adapter.postComment(text: 'hello', vpos: 0, isAnonymous: false);
        int sentPosts() => channel.sentMessages
            .where((dynamic m) => '$m'.contains('"postComment"'))
            .length;

        expect((await post()).success, isTrue);
        expect(sentPosts(), 1);

        storedSession = '';
        expect((await post()).errorCode, CommentPostErrorCode.unauthorized);
        expect(sentPosts(), 1);
        expect(postChannels, isEmpty);
      });

      test('a post after logging in replaces the guest connection for '
          'watching, without reporting it as lost', () async {
        final FakeSessionWsChannel guest = channelWithEndpoint();
        final SessionWsClient adapter = build(
          _FailingProgramInfoResolver(
            ProgramInfoResolveException('401', statusCode: 401),
          ),
          () => WatchPageWebSocketUrlResult.resolved(pageUrl),
          open: (_) => guest,
        );
        final List<SessionWsEventType> events = <SessionWsEventType>[];
        adapter.events.listen((SessionWsEvent event) => events.add(event.type));
        await adapter.connectAndResolveEndpoints();

        storedSession = 'session-value';
        final CommentPostResult result = await adapter.postComment(
          text: 'hello',
          vpos: 0,
          isAnonymous: false,
        );
        await pumpEventQueue();

        expect(result.success, isTrue);
        expect(postChannels, hasLength(1));
        expect(guest.closeCount, 1);
        expect(events, isEmpty);
      });

      test('uses the page that the program info lookup has read', () async {
        late FakeSessionWsChannel channel;
        final SessionWsClient adapter = build(
          _FailingProgramInfoResolver(
            ProgramInfoResolveException('401', statusCode: 401),
            readsWatchPage: true,
          ),
          () => WatchPageWebSocketUrlResult.resolved(pageUrl),
          open: (_) => channel = channelWithEndpoint(),
        );

        await adapter.connectAndResolveEndpoints();
        expect(pageReads, 1);
        expect(opened.single.$1, pageUrl);
        // With `true`, the server does not name the comment server (Issue #1033).
        expect(channel.sentMessages.single, contains('"reconnect":false'));

        // The URL is read again for the next attempt.
        await adapter.connectAndResolveEndpoints();
        expect(pageReads, 2);
      });

      test('without a URL, fails as before: 401 asks for a login, 403 says '
          'not watchable, anything else may be tried again', () async {
        const Map<int, SessionWsConnectFailureKind> expected =
            <int, SessionWsConnectFailureKind>{
              401: SessionWsConnectFailureKind.loginRequired,
              403: SessionWsConnectFailureKind.notWatchable,
              404: SessionWsConnectFailureKind.connectFailed,
              500: SessionWsConnectFailureKind.connectFailed,
            };
        for (final WatchPageWebSocketUrlResult page
            in const <WatchPageWebSocketUrlResult>[
              WatchPageWebSocketUrlResult.unavailable(),
              WatchPageWebSocketUrlResult.notWatchable(),
              WatchPageWebSocketUrlResult.notFound(),
            ]) {
          for (final int status in expected.keys) {
            opened.clear();
            final SessionWsConnectException failure = await failureOf(
              build(
                _FailingProgramInfoResolver(
                  ProgramInfoResolveException('$status', statusCode: status),
                ),
                () => page,
                open: (_) => throw StateError('refused'),
              ),
            );
            final String reason = 'HTTP $status, page ${page.status.name}';
            expect(failure.kind, expected[status], reason: reason);
            expect(opened.single.$1, idOnlyUrl, reason: reason);
          }
        }
      });

      test('a failure with the authenticated URL may be tried again also '
          'after 401 and 403, and never logs the token', () async {
        final List<String> logs = <String>[];
        final void Function(String?, {int? wrapWidth}) originalDebugPrint =
            debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) =>
            logs.add(message ?? '');
        addTearDown(() => debugPrint = originalDebugPrint);

        for (final int status in <int>[401, 403]) {
          final SessionWsClient adapter = build(
            _FailingProgramInfoResolver(
              ProgramInfoResolveException('$status', statusCode: status),
            ),
            () => WatchPageWebSocketUrlResult.resolved(pageUrl),
            // Like dart:io, the message has the whole URL.
            open: (Uri uri) => throw StateError("Connection to '$uri' failed"),
          );
          final ConnectionSupervisor supervisor = ConnectionSupervisor(
            sessionWsClient: adapter,
            ndgrClient: _UnusedCommentClient(),
            legacyCommentClient: _UnusedCommentClient(),
            delayExecutor: (_) async {},
          );
          final Completer<void> failed = Completer<void>();
          supervisor
            ..addListener(() {
              if (supervisor.status == ConnectionStatus.failed) {
                failed.complete();
              }
            })
            ..startConnection();
          opened.clear();
          await failed.future;

          expect(
            supervisor.lastError,
            ConnectionErrorCode.sessionWsConnectFailed,
          );
          expect(opened, hasLength(4), reason: 'the first and 3 retries');
          expect(supervisor.lastErrorDetail, isNot(contains(token)));
          supervisor.dispose();
        }
        debugPrint = originalDebugPrint;

        expect(logs, isNotEmpty);
        expect(logs.join('\n'), isNot(contains(token)));
      });

      test('ends without the WebSocket when the page says the program has '
          'ended', () async {
        for (final WatchPageWebSocketUrlResult page
            in <WatchPageWebSocketUrlResult>[
              WatchPageWebSocketUrlResult.resolved(pageUrl, programEnded: true),
              const WatchPageWebSocketUrlResult.notWatchable(
                programEnded: true,
              ),
            ]) {
          timeshifts.clear();
          final SessionWsConnectException failure = await failureOf(
            build(
              _FailingProgramInfoResolver(TimeoutException('slow')),
              () => page,
            ),
          );

          final String reason = 'page ${page.status.name}';
          expect(
            failure.kind,
            SessionWsConnectFailureKind.broadcastEnded,
            reason: reason,
          );
          expect(timeshifts, <Uri?>[null], reason: reason);
          expect(opened, isEmpty, reason: reason);
        }
      });

      test('a disconnect for an unknown reason is not tried again with the '
          'authenticated URL (Issue #1037)', () async {
        final SessionWsConnectException failure = await failureOf(
          build(
            _FailingProgramInfoResolver(
              ProgramInfoResolveException('401', statusCode: 401),
            ),
            () => WatchPageWebSocketUrlResult.resolved(pageUrl),
            open: (_) => FakeSessionWsChannel()
              ..pushIncoming(
                '{"type":"disconnect","data":{"reason":"SOMETHING_NEW"}}',
              ),
          ),
        );

        expect(
          failure.kind,
          SessionWsConnectFailureKind.unknownDisconnectReason,
        );
        expect(opened.single.$1, pageUrl);
      });

      test('drops the page when another program was opened, or the user '
          'stopped, while it was read', () async {
        for (final bool stops in <bool>[true, false]) {
          for (final bool programEnded in <bool>[true, false]) {
            final Completer<WatchPageWebSocketUrlResult> page =
                Completer<WatchPageWebSocketUrlResult>();
            pageReads = 0;
            final SessionWsClient adapter = build(
              _FailingProgramInfoResolver(
                ProgramInfoResolveException('401', statusCode: 401),
              ),
              () => page.future,
            );
            final Future<SessionWsConnectException> failure = failureOf(
              adapter,
            );
            await pumpEventQueue();
            expect(pageReads, 1);

            if (stops) {
              await adapter.disconnect();
            } else {
              lv = 'lv987654321';
            }
            page.complete(
              WatchPageWebSocketUrlResult.resolved(
                pageUrl,
                programEnded: programEnded,
                programTitle: 'Page Title',
                broadcasterName: 'Broadcaster',
                beginAt: DateTime.utc(2026),
                vposBaseAt: DateTime.utc(2026),
              ),
            );

            expect(
              (await failure).kind,
              SessionWsConnectFailureKind.connectFailed,
            );
            expect(opened, isEmpty);
            expect(timeshifts, isEmpty);
            expect(titles, isEmpty);
            expect(broadcasters, isEmpty);
            expect(starts, isEmpty);
            expect(vposBases, isEmpty);
            lv = 'lv123456789';
          }
        }
      });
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

    group('when the server disconnects (Issue #1037)', () {
      const String endpoint =
          '{"viewUri":"https://example.com/api/view/v4/abc"}';
      String disconnectMessage(String reason) => jsonEncode(<String, Object>{
        'type': 'disconnect',
        'data': <String, Object>{'reason': reason},
      });

      late FakeSessionWsChannel channel;
      late List<FakeSessionWsChannel> postChannels;
      late SessionWsClient adapter;
      late List<SessionWsEventType> events;

      setUp(() {
        channel = FakeSessionWsChannel();
        postChannels = <FakeSessionWsChannel>[];
        adapter = createSessionWsClientAdapterForTest(
          lvProvider: () => 'lv123456789',
          // Not logged in: programinfo refuses, and the WebSocket is used.
          programInfoResolver: _FailingProgramInfoResolver(
            ProgramInfoResolveException('401', statusCode: 401),
          ),
          commentPostConnector: CommentPostWsConnector(
            userSessionProvider: () async => 'session-value',
            httpClientFactory: () => throw const SocketException('offline'),
            channelFactory: (_, _) {
              postChannels.add(respondingSessionWsChannel());
              return postChannels.last;
            },
          ),
          sessionChannelFactory: (_, _) => channel,
        );
        events = <SessionWsEventType>[];
        adapter.events.listen((SessionWsEvent event) => events.add(event.type));
      });

      test('before the endpoint is known: reports an unknown reason, without '
          'its text, and a known one as the end', () async {
        for (final (String reason, SessionWsConnectFailureKind kind)
            in <(String, SessionWsConnectFailureKind)>[
              (
                'SOMETHING_NEW',
                SessionWsConnectFailureKind.unknownDisconnectReason,
              ),
              ('END_PROGRAM', SessionWsConnectFailureKind.broadcastEnded),
            ]) {
          channel = FakeSessionWsChannel()
            ..pushIncoming(disconnectMessage(reason));
          await expectLater(
            adapter.connectAndResolveEndpoints(),
            throwsA(
              isA<SessionWsConnectException>()
                  .having((e) => e.kind, 'kind', kind)
                  .having(
                    (e) => '${e.cause}',
                    'cause',
                    isNot(contains('SOMETHING_NEW')),
                  ),
            ),
            reason: reason,
          );
        }
        await adapter.disconnect();
      });

      test('after the endpoint is known: tells an unknown reason apart from a '
          'plain disconnect', () async {
        channel.pushIncoming(endpoint);
        await adapter.connectAndResolveEndpoints();

        channel.pushIncoming(disconnectMessage('SOMETHING_NEW'));
        await pumpEventQueue();

        expect(events.first, SessionWsEventType.unknownDisconnectReason);
        await adapter.disconnect();
      });

      test('only the connection for posts: receiving is not told, and it is '
          'not reopened before the next post', () async {
        Future<CommentPostResult> post() =>
            adapter.postComment(text: 'hello', vpos: 0, isAnonymous: false);
        expect((await post()).success, isTrue);

        postChannels.single.pushIncoming(disconnectMessage('SOMETHING_NEW'));
        await pumpEventQueue();
        expect(events, isEmpty);
        expect(postChannels, hasLength(1));
        expect(postChannels.single.closeCount, 1);

        expect((await post()).success, isTrue);
        expect(postChannels, hasLength(2));
        await adapter.disconnect();
      });
    });
  });
}

class _FailingProgramInfoResolver extends Fake implements ProgramInfoResolver {
  _FailingProgramInfoResolver(this._error, {this.readsWatchPage = false});

  final Exception _error;

  /// Whether it reads the watch page first, as the real one does on a 401.
  final bool readsWatchPage;

  @override
  Future<ProgramInfo> resolve({
    required String lv,
    String userSession = '',
    ProgramInfoWatchPageLookup? watchPageLookup,
  }) async {
    if (readsWatchPage) {
      await watchPageLookup!(lv: lv, userSession: userSession);
    }
    throw _error;
  }
}

/// A comment client for connections that never get as far as opening it.
class _UnusedCommentClient extends Fake
    implements NdgrClient, LegacyCommentClient {
  @override
  Stream<Never> get events => const Stream<Never>.empty();

  @override
  Future<void> disconnect() async {}
}
