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

/// A channel that answers every `postComment` with a successful
/// `postCommentResult`.
FakeSessionWsChannel _respondingChannel() {
  final FakeSessionWsChannel channel = FakeSessionWsChannel();
  final FakeSessionWsSink sink = channel.sink as FakeSessionWsSink;
  final void Function(dynamic data)? record = sink.onAdd;
  sink.onAdd = (dynamic data) {
    record?.call(data);
    final Map<String, dynamic> decoded =
        jsonDecode(data as String) as Map<String, dynamic>;
    if (decoded['type'] == 'postComment') {
      channel.pushIncoming(
        jsonEncode(<String, Object>{
          'type': 'postCommentResult',
          'data': <String, Object>{'chat': <String, Object>{}},
        }),
      );
    }
  };
  return channel;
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
      final FakeSessionWsChannel channel = _respondingChannel();
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => '',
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
      final FakeSessionWsChannel channel = _respondingChannel();
      final SessionWsClient current = SessionWsClient(
        lv: lv,
        channelFactory: (_, _) => channel,
      );
      await current.connect();
      int opened = 0;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => '',
        channelFactory: (_, _) {
          opened += 1;
          return _respondingChannel();
        },
      );

      final CommentPostResult result = await post(connector, current: current);

      expect(result.success, isTrue);
      expect(opened, 0);
      expect(_postCount(channel), 1);
      await current.dispose();
    });

    test('sends nothing and keeps the shared connection when the caller '
        'refuses the new client (Issue #1036)', () async {
      int opened = 0;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => '',
        channelFactory: (_, _) {
          opened += 1;
          return _respondingChannel();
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
        final FakeSessionWsChannel responding = _respondingChannel();
        final List<FakeSessionWsChannel> channels = <FakeSessionWsChannel>[
          silent,
          responding,
        ];
        final CommentPostWsConnector connector = CommentPostWsConnector(
          userSessionProvider: () async => '',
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
      final FakeSessionWsChannel responding = _respondingChannel();
      bool failOpen = true;
      final CommentPostWsConnector connector = CommentPostWsConnector(
        userSessionProvider: () async => '',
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
        final FakeSessionWsChannel channel = _respondingChannel();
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
