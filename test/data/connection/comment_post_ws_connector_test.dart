import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comerune/data/connection/comment_post_time_budget.dart';
import 'package:comerune/data/connection/comment_post_ws_connector.dart';
import 'package:comerune/domain/connection/session_ws_client.dart';
import 'package:comerune/domain/models/comment_post_result.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_session_ws_channel.dart';

/// An [HttpClient] whose request never starts until it is force-closed,
/// like a watch page fetch stuck in connect, headers or body.
class _StalledHttpClient implements HttpClient {
  final Completer<HttpClientRequest> _request = Completer<HttpClientRequest>();
  bool forceClosed = false;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _request.future;

  @override
  void close({bool force = false}) {
    if (force && !_request.isCompleted) {
      forceClosed = true;
      _request.completeError(const SocketException('force-closed'));
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

int _postCount(FakeSessionWsChannel channel) => channel.sentMessages
    .where(
      (dynamic message) =>
          (jsonDecode(message as String) as Map<String, dynamic>)['type'] ==
          'postComment',
    )
    .length;

void main() {
  group('CommentPostWsConnector (Issue #1029)', () {
    const String lv = 'lv123456789';
    const String session = 'session-value';

    /// The watch page cannot be read, so posts connect with the cookie.
    HttpClient offline() => throw const SocketException('offline');

    /// A connection opened while [userSession] was stored.
    Future<SessionWsClient> connected(
      FakeSessionWsChannel channel, {
      String userSession = session,
      Uri? webSocketUri,
    }) async {
      final SessionWsClient client = SessionWsClient(
        lv: lv,
        webSocketUri: webSocketUri,
        channelFactory: (_, _) => channel,
        connectHeaders: <String, String>{'X-Niconico-Session': userSession},
      );
      addTearDown(client.dispose);
      await client.connect();
      return client;
    }

    Future<CommentPostResult> post(
      CommentPostWsConnector connector, {
      SessionWsClient? current,
      List<SessionWsClient>? adopted,
    }) {
      return connector.post(
        lv: lv,
        text: 'hello',
        vpos: 0,
        isAnonymous: false,
        current: current,
        adoptClient: (SessionWsClient client) => adopted?.add(client),
      );
    }

    test('opens a comment-only client and posts once', () async {
      final FakeSessionWsChannel channel = respondingSessionWsChannel();
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
        httpClientFactory: offline,
        channelFactory: (_, _) => channel,
      );
      final List<SessionWsClient> adopted = <SessionWsClient>[];

      final CommentPostResult result = await post(connector, adopted: adopted);

      expect(result.success, isTrue);
      expect(adopted, hasLength(1));
      expect(
        adopted.single.startWatchingMode,
        SessionWsStartWatchingMode.commentOnly,
      );
      expect(_postCount(channel), 1);
      await adopted.single.dispose();
    });

    test('reuses a connected client without opening a new one', () async {
      final FakeSessionWsChannel channel = respondingSessionWsChannel();
      final SessionWsClient current = await connected(channel);
      int opened = 0;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
        channelFactory: (_, _) {
          opened += 1;
          return respondingSessionWsChannel();
        },
      );

      final CommentPostResult result = await post(connector, current: current);

      expect(result.success, isTrue);
      expect(opened, 0);
      expect(_postCount(channel), 1);
    });

    test('sends nothing when the user is not logged in, also over a '
        'connection from before the logout', () async {
      final FakeSessionWsChannel channel = respondingSessionWsChannel();
      final SessionWsClient current = await connected(channel);
      int opened = 0;
      for (final String stored in <String>['', '  ']) {
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => stored,
          httpClientFactory: offline,
          channelFactory: (_, _) {
            opened += 1;
            return respondingSessionWsChannel();
          },
        );
        for (final SessionWsClient? client in <SessionWsClient?>[
          null,
          current,
        ]) {
          final CommentPostResult result = await post(
            connector,
            current: client,
          );

          expect(result.success, isFalse);
          expect(result.errorCode, CommentPostErrorCode.unauthorized);
        }
      }
      expect(opened, 0);
      expect(_postCount(channel), 0);
      expect(channel.closeCount, 0);
    });

    test('sends nothing over a guest connection, which the server gives when '
        'the login has expired', () async {
      final FakeSessionWsChannel channel = respondingSessionWsChannel();
      final SessionWsClient current = await connected(
        channel,
        webSocketUri: Uri.parse(
          'wss://a.live2.nicovideo.jp/wsapi/v2/x?audience_token=anonymous-1',
        ),
      );
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
      );

      final CommentPostResult result = await post(connector, current: current);

      expect(result.errorCode, CommentPostErrorCode.unauthorized);
      expect(_postCount(channel), 0);
      expect(current.isConnected, isTrue);
    });

    test('replaces a connection that was opened with another login', () async {
      final FakeSessionWsChannel before = respondingSessionWsChannel();
      final FakeSessionWsChannel after = respondingSessionWsChannel();
      final SessionWsClient current = await connected(
        before,
        userSession: 'another-session',
      );
      Map<String, String>? openedHeaders;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
        httpClientFactory: offline,
        channelFactory: (_, Map<String, String> headers) {
          openedHeaders = headers;
          return after;
        },
      );
      final List<SessionWsClient> adopted = <SessionWsClient>[];

      final CommentPostResult result = await post(
        connector,
        current: current,
        adopted: adopted,
      );

      expect(result.success, isTrue);
      expect(openedHeaders?['Cookie'], 'user_session=$session');
      expect(_postCount(before), 0);
      expect(_postCount(after), 1);
      expect(current.isDisposed, isTrue);
      await adopted.single.dispose();
    });

    test('sends nothing when the stored login cannot be read', () async {
      final FakeSessionWsChannel channel = respondingSessionWsChannel();
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => throw StateError('storage'),
      );

      final CommentPostResult result = await post(
        connector,
        current: await connected(channel),
      );

      expect(result.errorCode, CommentPostErrorCode.networkError);
      expect(_postCount(channel), 0);
    });

    test('sends nothing and keeps the shared connection when the caller '
        'refuses the new client (Issue #1036)', () async {
      int opened = 0;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
        httpClientFactory: offline,
        channelFactory: (_, _) {
          opened += 1;
          return respondingSessionWsChannel();
        },
      );

      final CommentPostResult result = await connector.post(
        lv: lv,
        text: 'hello',
        vpos: 0,
        isAnonymous: false,
        current: null,
        adoptClient: (_) => throw StateError('connection changed'),
      );

      expect(result.success, isFalse);
      expect(result.errorCode, CommentPostErrorCode.networkError);
      expect(opened, 0);
    });

    test('opens a new WebSocket on the next post after a post timeout', () {
      fakeAsync((FakeAsync async) {
        final FakeSessionWsChannel silent = FakeSessionWsChannel();
        final FakeSessionWsChannel responding = respondingSessionWsChannel();
        final List<FakeSessionWsChannel> channels = <FakeSessionWsChannel>[
          silent,
          responding,
        ];
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => session,
          httpClientFactory: offline,
          channelFactory: (_, _) => channels.removeAt(0),
        );
        final List<SessionWsClient> adopted = <SessionWsClient>[];

        CommentPostResult? first;
        post(
          connector,
          adopted: adopted,
        ).then((CommentPostResult r) => first = r);
        async.elapse(CommentPostTimeBudget.response);

        expect(first?.success, isFalse);
        expect(first?.errorCode, CommentPostErrorCode.networkError);
        expect(first?.errorMessage, 'Comment post timed out');
        expect(adopted.single.isConnected, isFalse);

        CommentPostResult? second;
        post(
          connector,
          current: adopted.single,
          adopted: adopted,
        ).then((CommentPostResult r) => second = r);
        async.flushMicrotasks();

        expect(second?.success, isTrue);
        expect(adopted, hasLength(2));
        expect(adopted[1], isNot(same(adopted[0])));
        expect(adopted[0].isDisposed, isTrue);
        // One send per post: nothing is re-sent on the new connection.
        expect(_postCount(silent), 1);
        expect(_postCount(responding), 1);

        adopted[1].dispose();
        async.flushMicrotasks();
      });
    });

    test('returns networkError and sends nothing when the WebSocket cannot '
        'be opened in time, and the next post still goes through', () async {
      final FakeSessionWsChannel responding = respondingSessionWsChannel();
      bool failOpen = true;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => session,
        httpClientFactory: offline,
        channelFactory: (_, _) {
          if (failOpen) {
            // What the bounded real channel factory throws at its limit.
            throw TimeoutException('connect timed out');
          }
          return responding;
        },
      );
      final List<SessionWsClient> adopted = <SessionWsClient>[];

      final CommentPostResult failed = await post(connector, adopted: adopted);

      expect(failed.success, isFalse);
      expect(failed.errorCode, CommentPostErrorCode.networkError);
      expect(failed.errorMessage, 'WebSocket not connected');

      failOpen = false;
      final CommentPostResult retried = await post(
        connector,
        current: adopted.single,
        adopted: adopted,
      );

      expect(retried.success, isTrue);
      expect(_postCount(responding), 1);
      await adopted.last.dispose();
    });

    test('falls back to cookie auth and posts once when the watch page '
        'stalls', () {
      fakeAsync((FakeAsync async) {
        final _StalledHttpClient http = _StalledHttpClient();
        final FakeSessionWsChannel channel = respondingSessionWsChannel();
        Uri? openedUri;
        Map<String, String>? openedHeaders;
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => 'session-value',
          httpClientFactory: () => http,
          channelFactory: (Uri uri, Map<String, String> headers) {
            openedUri = uri;
            openedHeaders = headers;
            return channel;
          },
        );
        final List<SessionWsClient> adopted = <SessionWsClient>[];

        CommentPostResult? result;
        post(
          connector,
          adopted: adopted,
        ).then((CommentPostResult r) => result = r);
        async.elapse(CommentPostTimeBudget.watchPageFetch);

        expect(http.forceClosed, isTrue);
        expect(result?.success, isTrue);
        expect(
          openedUri,
          Uri.parse('wss://a.live2.nicovideo.jp/wsapi/v2/watch/$lv'),
        );
        expect(openedHeaders?['Cookie'], 'user_session=session-value');
        expect(_postCount(channel), 1);

        adopted.single.dispose();
        async.flushMicrotasks();
      });
    });

    test('returns networkError when the watch page stalls and the cookie-auth '
        'connection cannot be opened', () {
      fakeAsync((FakeAsync async) {
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => 'session-value',
          httpClientFactory: _StalledHttpClient.new,
          channelFactory: (_, _) => throw TimeoutException('connect timed out'),
        );

        CommentPostResult? result;
        post(connector).then((CommentPostResult r) => result = r);
        async.elapse(CommentPostTimeBudget.watchPageFetch);

        expect(result?.success, isFalse);
        expect(result?.errorCode, CommentPostErrorCode.networkError);
      });
    });

    test('returns within the total budget when every network step runs to '
        'its limit', () {
      fakeAsync((FakeAsync async) {
        final FakeSessionWsChannel silent = FakeSessionWsChannel();
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => 'session-value',
          httpClientFactory: _StalledHttpClient.new,
          // Opens just before the connect limit, then never answers.
          channelFactory: (_, _) => Future<SessionWsChannel>.delayed(
            CommentPostTimeBudget.connect - const Duration(milliseconds: 1),
            () => silent,
          ),
        );
        final List<SessionWsClient> adopted = <SessionWsClient>[];

        CommentPostResult? result;
        Duration? returnedAt;
        post(connector, adopted: adopted).then((CommentPostResult r) {
          result = r;
          returnedAt = async.elapsed;
        });
        async.elapse(CommentPostTimeBudget.total + const Duration(seconds: 1));

        expect(result?.success, isFalse);
        expect(result?.errorCode, CommentPostErrorCode.networkError);
        expect(returnedAt, lessThanOrEqualTo(CommentPostTimeBudget.total));
        // Every step really ran to its limit (fetch + connect + response).
        expect(
          returnedAt,
          greaterThanOrEqualTo(
            CommentPostTimeBudget.watchPageFetch +
                CommentPostTimeBudget.response,
          ),
        );
        expect(_postCount(silent), 1);

        adopted.single.dispose();
        async.flushMicrotasks();
      });
    });
  });
}
