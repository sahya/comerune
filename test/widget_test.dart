import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/onboarding/onboarding_store.dart';
import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/data/connection/comment_post_ws_connector.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/data/connection/session_ws_client_adapter.dart';
import 'package:comerune/data/connection/watch_page_web_socket_url_resolver.dart';
import 'package:comerune/domain/connection/connection_clients.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/connection/session_ws_client.dart'
    show SessionWsChannel;
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/domain/models/follow_program.dart' show ProgramStatus;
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
      final SessionWsClient adapter = SessionWsClientAdapter(
        lvProvider: () => 'lv123456789',
        userSessionProvider: () async => '',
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
        final SessionWsClient adapter = SessionWsClientAdapter(
          lvProvider: () => lv,
          userSessionProvider: () async => userSession,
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
        final SessionWsClient adapter = SessionWsClientAdapter(
          lvProvider: () => 'lv123456789',
          userSessionProvider: () async => '',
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
        adapter = SessionWsClientAdapter(
          lvProvider: () => 'lv123456789',
          userSessionProvider: () async => '',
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

    group('one attempt, step by step (Issue #1152)', () {
      final Uri viewUri = Uri.parse('https://example.com/api/view/v4/abc');
      final Uri pageUrl = Uri.parse(
        'wss://a.live2.nicovideo.jp/unama/wsapi/v2/watch/1?audience_token=t',
      );
      final DateTime beginAt = DateTime.utc(2026, 1, 1, 12, 0, 30);
      final DateTime vposBaseAt = DateTime.utc(2026, 1, 1, 12);
      const List<String> pageNotices = <String>[
        'broadcaster null Page Broadcaster',
        'beginAt',
        'vposBaseAt',
      ];

      /// What the attempt asked for and told the app, in order.
      late List<String> steps;
      late String lv;
      late FakeSessionWsChannel channel;
      late Future<String> Function() readSession;
      late Future<WatchPageWebSocketUrlResult> Function() readPage;

      WatchPageWebSocketUrlResult pageOf({bool programEnded = false}) =>
          WatchPageWebSocketUrlResult.resolved(
            pageUrl,
            programEnded: programEnded,
            programTitle: 'Page Title',
            broadcasterName: 'Page Broadcaster',
            beginAt: beginAt,
            vposBaseAt: vposBaseAt,
          );

      setUp(() {
        steps = <String>[];
        lv = 'lv123456789';
        channel = FakeSessionWsChannel();
        readSession = () async => 'session-value';
        readPage = () async => pageOf();
      });

      SessionWsClient build(Future<ProgramInfo> Function() programInfo) =>
          SessionWsClientAdapter(
            lvProvider: () => lv,
            userSessionProvider: () {
              steps.add('session');
              return readSession();
            },
            programInfoResolver: _StubProgramInfoResolver(() {
              steps.add('programinfo');
              return programInfo();
            }),
            commentPostConnector: CommentPostWsConnector(
              userSessionProvider: () async => '',
            ),
            sessionChannelFactory: (Uri uri, Map<String, String> headers) {
              final String url = uri == pageUrl ? 'page URL' : 'ID-only URL';
              final String login = switch (headers) {
                {
                  'Cookie': 'user_session=session-value',
                  'X-Niconico-Session': 'session-value',
                } =>
                  'with the login',
                _
                    when headers.keys.any(
                      <String>{'Cookie', 'X-Niconico-Session'}.contains,
                    ) =>
                  'with other login headers',
                _ => 'without a login',
              };
              steps.add('open $url $login');
              return channel;
            },
            watchPageLookup:
                ({required String lv, required String userSession}) {
                  steps.add('page');
                  return readPage();
                },
            onProgramTitleResolved: (String title) => steps.add('title $title'),
            onBeginAtResolved: (_) => steps.add('beginAt'),
            onVposBaseAtResolved: (_) => steps.add('vposBaseAt'),
            onBroadcasterNameResolved: (String? userId, String name) =>
                steps.add('broadcaster $userId $name'),
            onSupplierUserIdResolved: (String userId) =>
                steps.add('supplier $userId'),
            onTimeshiftDetected: (Uri? uri) => steps.add('timeshift $uri'),
            onProgramNotFound: () => steps.add('not found'),
            onLoginRequiredForEndedProgram: () => steps.add('login required'),
          );

      /// Connects, disconnects, and returns the failure, or `null`.
      Future<SessionWsConnectException?> connect(
        Future<ProgramInfo> Function() programInfo,
      ) async {
        final SessionWsClient adapter = build(programInfo);
        try {
          await adapter.connectAndResolveEndpoints();
          return null;
        } on SessionWsConnectException catch (failure) {
          return failure;
        } finally {
          await adapter.disconnect();
        }
      }

      test('without a program ID, asks for nothing', () async {
        lv = '';
        await expectLater(
          build(
            () async => ProgramInfo(viewUri: viewUri),
          ).connectAndResolveEndpoints(),
          throwsStateError,
        );
        expect(steps, isEmpty);
      });

      test('a program on the air: tells what programinfo knows, and uses its '
          'view URI without the page or the WebSocket', () async {
        for (final (ProgramInfo info, List<String> notices)
            in <(ProgramInfo, List<String>)>[
              (
                ProgramInfo(
                  viewUri: viewUri,
                  title: 'API Title',
                  supplierUserId: '1',
                  broadcasterName: 'Broadcaster',
                  beginAt: beginAt,
                  vposBaseAt: vposBaseAt,
                  programStatus: ProgramStatus.onAir,
                ),
                <String>[
                  'title API Title',
                  'beginAt',
                  'vposBaseAt',
                  'broadcaster 1 Broadcaster',
                  'supplier 1',
                ],
              ),
              (
                ProgramInfo(viewUri: viewUri, broadcasterName: 'Broadcaster'),
                <String>['broadcaster null Broadcaster'],
              ),
              (ProgramInfo(viewUri: viewUri), <String>[]),
            ]) {
          steps.clear();
          final SessionEndpoints endpoints = await build(
            () async => info,
          ).connectAndResolveEndpoints();

          expect(endpoints.ndgrViewApiUri, viewUri);
          expect(endpoints.legacyWsUrl, isNull);
          expect(steps, <String>['session', 'programinfo', ...notices]);
        }
      });

      test('an ended program: starts the timeshift, with or without a view '
          'URI, and ends', () async {
        for (final Uri? uri in <Uri?>[viewUri, null]) {
          steps.clear();
          final SessionWsConnectException? failure = await connect(
            () async => ProgramInfo(
              viewUri: uri,
              title: 'API Title',
              supplierUserId: '1',
              beginAt: beginAt,
              programStatus: ProgramStatus.ended,
            ),
          );

          expect(failure?.kind, SessionWsConnectFailureKind.broadcastEnded);
          expect(steps, <String>[
            'session',
            'programinfo',
            'title API Title',
            'beginAt',
            'supplier 1',
            'timeshift $uri',
          ]);
        }
      });

      test('a program that does not exist, and an ended one that needs a '
          'login: tells so, without the page or the WebSocket', () async {
        for (final (
              ProgramInfoResolveException error,
              SessionWsConnectFailureKind kind,
              String notice,
            )
            in <
              (ProgramInfoResolveException, SessionWsConnectFailureKind, String)
            >[
              (
                ProgramInfoResolveException(
                  '404',
                  title: 'API Title',
                  broadcasterName: 'Broadcaster',
                  statusCode: 404,
                  programNotFound: true,
                ),
                SessionWsConnectFailureKind.programNotFound,
                'not found',
              ),
              (
                ProgramInfoResolveException(
                  '401',
                  title: 'API Title',
                  broadcasterName: 'Broadcaster',
                  statusCode: 401,
                  loginRequiredForEndedProgram: true,
                ),
                SessionWsConnectFailureKind.broadcastEnded,
                'login required',
              ),
            ]) {
          steps.clear();
          final SessionWsConnectException? failure = await connect(
            () async => throw error,
          );

          expect(failure?.kind, kind);
          expect(steps, <String>[
            'session',
            'programinfo',
            'title API Title',
            'broadcaster null Broadcaster',
            notice,
          ]);
        }
      });

      test('any other programinfo failure: reads the page, tells what it '
          'knows, and opens its URL', () async {
        for (final (
              Future<ProgramInfo> Function() programInfo,
              List<String> notices,
            )
            in <(Future<ProgramInfo> Function(), List<String>)>[
              (
                () async => throw ProgramInfoResolveException(
                  '401',
                  title: 'API Title',
                  statusCode: 401,
                ),
                <String>['title API Title', 'page'],
              ),
              (
                () async => throw TimeoutException('slow'),
                <String>['page', 'title Page Title'],
              ),
              // Its title is told twice: as an answer, and as a failure.
              (
                () async => _ProgramInfoWithoutViewUri(),
                <String>['title API Title', 'title API Title', 'page'],
              ),
            ]) {
          steps.clear();
          channel = FakeSessionWsChannel()
            ..pushIncoming('{"viewUri":"$viewUri"}');

          expect(await connect(programInfo), isNull);
          expect(steps, <String>[
            'session',
            'programinfo',
            ...notices,
            ...pageNotices,
            'open page URL with the login',
          ]);
        }
      });

      test('a page of an ended program: starts the timeshift after telling who '
          'broadcast it', () async {
        readPage = () async => pageOf(programEnded: true);
        final SessionWsConnectException? failure = await connect(
          () async => throw TimeoutException('slow'),
        );

        expect(failure?.kind, SessionWsConnectFailureKind.broadcastEnded);
        expect(steps, <String>[
          'session',
          'programinfo',
          'page',
          'title Page Title',
          'broadcaster null Page Broadcaster',
          'timeshift null',
        ]);
      });

      test('a stop, or another program, during the wait for the login or '
          'programinfo ends the attempt there', () async {
        final Map<String, void Function(Completer<ProgramInfo>)> answers =
            <String, void Function(Completer<ProgramInfo>)>{
              'on the air': (Completer<ProgramInfo> c) =>
                  c.complete(ProgramInfo(viewUri: viewUri, title: 'API Title')),
              'ended': (Completer<ProgramInfo> c) => c.complete(
                const ProgramInfo(
                  title: 'API Title',
                  programStatus: ProgramStatus.ended,
                ),
              ),
              'not found': (Completer<ProgramInfo> c) => c.completeError(
                ProgramInfoResolveException(
                  '404',
                  title: 'API Title',
                  programNotFound: true,
                ),
              ),
              'timeout': (Completer<ProgramInfo> c) =>
                  c.completeError(TimeoutException('slow')),
            };
        for (final bool stops in <bool>[true, false]) {
          Future<void> replace(SessionWsClient adapter) async {
            if (stops) {
              await adapter.disconnect();
            } else {
              lv = 'lv987654321';
            }
          }

          final Matcher superseded = throwsA(
            isA<SessionWsConnectException>()
                .having(
                  (e) => e.kind,
                  'kind',
                  SessionWsConnectFailureKind.connectFailed,
                )
                .having(
                  (e) => e.cause,
                  'cause',
                  'Connection attempt was superseded',
                ),
          );

          steps.clear();
          lv = 'lv123456789';
          final Completer<String> session = Completer<String>();
          readSession = () => session.future;
          final SessionWsClient adapter = build(
            () async => ProgramInfo(viewUri: viewUri),
          );
          final Future<void> result = expectLater(
            adapter.connectAndResolveEndpoints(),
            superseded,
          );
          await pumpEventQueue();
          await replace(adapter);
          session.complete('session-value');
          await result;
          expect(steps, <String>['session'], reason: 'stops: $stops');

          readSession = () async => 'session-value';
          for (final String answer in answers.keys) {
            steps.clear();
            lv = 'lv123456789';
            final Completer<ProgramInfo> programInfo = Completer<ProgramInfo>();
            final SessionWsClient adapter = build(() => programInfo.future);
            final Future<void> result = expectLater(
              adapter.connectAndResolveEndpoints(),
              superseded,
              reason: answer,
            );
            await pumpEventQueue();
            await replace(adapter);
            answers[answer]!(programInfo);
            await result;
            expect(steps, <String>[
              'session',
              'programinfo',
            ], reason: '$answer, stops: $stops');
          }
        }
      });

      test('the WebSocket fails: tells the kind and the cause, and keeps what '
          'programinfo said when the page has no URL', () async {
        final Map<
          String,
          (void Function(), SessionWsConnectFailureKind, Object)
        >
        failures =
            <String, (void Function(), SessionWsConnectFailureKind, Object)>{
              'closed': (
                () => unawaited(channel.close()),
                SessionWsConnectFailureKind.connectFailed,
                'Session WS connection failed',
              ),
              'invalid endpoint': (
                () => channel.pushIncoming(
                  '{"viewUri":"https://example.com:bad/api/view/v4/abc"}',
                ),
                SessionWsConnectFailureKind.endpointParseFailed,
                'Invalid NDGR endpoint URI: '
                    'https://example.com:bad/api/view/v4/abc',
              ),
            };
        for (final MapEntry<
              String,
              (void Function(), SessionWsConnectFailureKind, Object)
            >
            entry
            in failures.entries) {
          final (
            void Function() fail,
            SessionWsConnectFailureKind kind,
            Object cause,
          ) = entry.value;
          for (final (
                WatchPageWebSocketUrlResult page,
                SessionWsConnectFailureKind expected,
                String lastStep,
              )
              in <
                (
                  WatchPageWebSocketUrlResult,
                  SessionWsConnectFailureKind,
                  String,
                )
              >[
                (pageOf(), kind, 'open page URL with the login'),
                (
                  const WatchPageWebSocketUrlResult.unavailable(),
                  SessionWsConnectFailureKind.loginRequired,
                  'open ID-only URL without a login',
                ),
              ]) {
            channel = FakeSessionWsChannel();
            readPage = () async => page;
            fail();
            final SessionWsConnectException? failure = await connect(
              () async =>
                  throw ProgramInfoResolveException('401', statusCode: 401),
            );
            final String reason = '${entry.key}, page ${page.status.name}';
            expect(failure?.kind, expected, reason: reason);
            expect(failure?.cause, cause, reason: reason);
            expect(steps.last, lastStep, reason: reason);
          }
        }
      });

      test('the WebSocket names only the legacy server, or nothing', () {
        final Uri legacyUrl = Uri.parse('wss://example.com/legacy');
        for (final (
              String? message,
              Uri? expectedUrl,
              SessionWsConnectFailureKind? expectedKind,
            )
            in <(String?, Uri?, SessionWsConnectFailureKind?)>[
              ('{"uri":"$legacyUrl"}', legacyUrl, null),
              (
                '{"uri":"wss://example.com:bad/legacy"}',
                null,
                SessionWsConnectFailureKind.endpointParseFailed,
              ),
              (null, null, SessionWsConnectFailureKind.endpointResolveTimeout),
            ]) {
          fakeAsync((FakeAsync async) {
            channel = FakeSessionWsChannel();
            if (message != null) {
              channel.pushIncoming(message);
            }
            final SessionWsClient adapter = build(
              () async => throw TimeoutException('slow'),
            );
            SessionEndpoints? endpoints;
            Object? failure;
            adapter.connectAndResolveEndpoints().then<void>(
              (SessionEndpoints value) => endpoints = value,
              onError: (Object error) {
                failure = error;
              },
            );
            async.elapse(const Duration(minutes: 1));

            expect(endpoints?.legacyWsUrl, expectedUrl, reason: message);
            expect(endpoints?.ndgrViewApiUri, isNull, reason: message);
            expect(
              (failure as SessionWsConnectException?)?.kind,
              expectedKind,
              reason: message,
            );
            adapter.disconnect();
            async.flushMicrotasks();
          });
        }
      });

      test('a stop while the WebSocket waits for the endpoint ends the attempt '
          'and closes the WebSocket', () async {
        final SessionWsClient adapter = build(
          () async => throw TimeoutException('slow'),
        );
        final Future<void> result = expectLater(
          adapter.connectAndResolveEndpoints(),
          throwsA(
            isA<SessionWsConnectException>()
                .having(
                  (e) => e.kind,
                  'kind',
                  SessionWsConnectFailureKind.connectFailed,
                )
                .having(
                  (e) => e.cause,
                  'cause',
                  'Session WS disconnected before endpoint resolution',
                ),
          ),
        );
        await pumpEventQueue();
        expect(steps.last, 'open page URL with the login');
        expect(channel.closeCount, 0);

        await adapter.disconnect();
        await result;
        expect(channel.closeCount, 1);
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

class _StubProgramInfoResolver extends Fake implements ProgramInfoResolver {
  _StubProgramInfoResolver(this._answer);

  final Future<ProgramInfo> Function() _answer;

  @override
  Future<ProgramInfo> resolve({
    required String lv,
    String userSession = '',
    ProgramInfoWatchPageLookup? watchPageLookup,
  }) => _answer();
}

/// A program on the air without a view URI, which [ProgramInfo] itself
/// refuses in debug builds.
class _ProgramInfoWithoutViewUri extends Fake implements ProgramInfo {
  @override
  Uri? get viewUri => null;
  @override
  String? get title => 'API Title';
  @override
  String? get supplierUserId => null;
  @override
  String? get broadcasterName => null;
  @override
  DateTime? get beginAt => null;
  @override
  DateTime? get vposBaseAt => null;
  @override
  ProgramStatus? get programStatus => ProgramStatus.onAir;
  @override
  bool get isTimeshift => false;
}

/// A comment client for connections that never get as far as opening it.
class _UnusedCommentClient extends Fake
    implements NdgrClient, LegacyCommentClient {
  @override
  Stream<Never> get events => const Stream<Never>.empty();

  @override
  Future<void> disconnect() async {}
}
