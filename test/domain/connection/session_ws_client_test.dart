import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comerune/domain/connection/session_ws_client.dart';
import 'package:comerune/domain/models/comment_post_result.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_session_ws_channel.dart';
import '../../helpers/recording_settings_store.dart';

void main() {
  group('SessionWsMessageParser', () {
    test('extracts ndgr and legacy endpoints and prefers ndgr', () {
      final Map<String, Object?> payload = <String, Object?>{
        'type': 'seat',
        'data': <String, Object?>{
          'uri':
              'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
          'messageServer':
              'wss://msgd.live2.nicovideo.jp/websocket?thread=123&token=abc',
        },
      };

      final SessionEndpointResolution resolution =
          SessionWsMessageParser.extractEndpoints(payload);

      expect(
        resolution.ndgrViewUri,
        'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
      );
      expect(
        resolution.legacyWebSocketUrl,
        'wss://msgd.live2.nicovideo.jp/websocket?thread=123&token=abc',
      );
      expect(resolution.preferredEndpoint, resolution.ndgrViewUri);
    });

    test('ignores the message server of on-screen games (Issue #1109)', () {
      final SessionEndpointResolution resolution =
          SessionWsMessageParser.extractEndpoints(<String, Object?>{
            'type': 'akashicMessageServer',
            'data': <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/game',
              'webSocketUri': 'wss://example.nicovideo.jp/game',
            },
          });

      expect(resolution.preferredEndpoint, isNull);
    });

    test('rejects http:// NDGR view URL and only accepts https://', () {
      // 認証 Cookie / X-Niconico-Session ヘッダ付きで NDGR HTTP fetch が
      // 行われるため、http:// を抽出してしまうと認証情報が平文で流出する。
      // legacy WebSocket URL 抽出 (wss:// 強制) との対称性も確保する。
      final Map<String, Object?> payload = <String, Object?>{
        'type': 'seat',
        'data': <String, Object?>{
          'uri':
              'http://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
          'messageServer':
              'wss://msgd.live2.nicovideo.jp/websocket?thread=123&token=abc',
        },
      };

      final SessionEndpointResolution resolution =
          SessionWsMessageParser.extractEndpoints(payload);

      expect(resolution.ndgrViewUri, isNull);
      expect(
        resolution.legacyWebSocketUrl,
        'wss://msgd.live2.nicovideo.jp/websocket?thread=123&token=abc',
      );
      expect(resolution.preferredEndpoint, resolution.legacyWebSocketUrl);
    });

    test(
      'rejects http:// even when https:// candidate is also present and prefers https',
      () {
        // 同一応答に http:// と https:// が混在する場合、https:// だけを採用する。
        final Map<String, Object?> payload = <String, Object?>{
          'plain':
              'http://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=plain',
          'secure':
              'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=secure',
        };

        final SessionEndpointResolution resolution =
            SessionWsMessageParser.extractEndpoints(payload);

        expect(
          resolution.ndgrViewUri,
          'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=secure',
        );
      },
    );

    test('falls back to legacy when ndgr endpoint is not found', () {
      final SessionEndpointResolution resolution =
          SessionWsMessageParser.extractEndpoints(<String, Object?>{
            'legacy': 'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
          });

      expect(resolution.ndgrViewUri, isNull);
      expect(
        resolution.legacyWebSocketUrl,
        'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
      );
      expect(
        resolution.preferredEndpoint,
        'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
      );
    });

    test('normalizes detected URL by trimming trailing brace', () {
      final SessionEndpointResolution resolution =
          SessionWsMessageParser.extractEndpoints(<String, Object?>{
            'messageServer':
                'wss://msgd.live2.nicovideo.jp/websocket?thread=123}',
          });

      expect(
        resolution.legacyWebSocketUrl,
        'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
      );
    });

    test('detects broadcast end event', () {
      expect(
        SessionWsMessageParser.detectBroadcastEnd(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{'reason': 'END_PROGRAM'},
        }),
        BroadcastEndDetection.ended,
      );
    });

    test('uses unknown fallback for unexpected disconnect reason', () {
      expect(
        SessionWsMessageParser.detectBroadcastEnd(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{'reason': 'MAINTENANCE'},
        }),
        BroadcastEndDetection.unknown,
      );
    });

    test('does not treat unrelated reason containing END as ended', () {
      expect(
        SessionWsMessageParser.detectBroadcastEnd(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{'reason': 'SUSPEND'},
        }),
        BroadcastEndDetection.unknown,
      );
    });

    test('treats non-whitelisted END_* reasons as unknown', () {
      expect(
        SessionWsMessageParser.detectBroadcastEnd(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{'reason': 'END_MAINTENANCE'},
        }),
        BroadcastEndDetection.unknown,
      );
    });
  });

  group('SessionWsLogSanitizer', () {
    test('masks sensitive keys recursively and strips query parameters', () {
      final String raw = jsonEncode(<String, Object?>{
        'token': 'abcdef',
        'nested': <String, Object?>{
          'AuthValue': 'very-secret',
          'url': 'https://example.com/path?token=visible',
        },
        'list': <Object?>[
          <String, Object?>{'Cookie': 'cookie-value'},
        ],
      });

      final String sanitized = SessionWsLogSanitizer.sanitizeRawJson(raw);
      final Map<String, dynamic> decoded =
          jsonDecode(sanitized) as Map<String, dynamic>;

      expect(decoded['token'], '***');
      expect((decoded['nested'] as Map<String, dynamic>)['AuthValue'], '***');
      expect(
        (decoded['nested'] as Map<String, dynamic>)['url'],
        'https://example.com/path',
      );
      expect(
        ((decoded['list'] as List<dynamic>).first
            as Map<String, dynamic>)['Cookie'],
        '***',
      );
    });

    test('truncates strings that are 40 chars or longer', () {
      final String raw = jsonEncode(<String, Object?>{
        'value': '1234567890123456789012345678901234567890XYZ',
      });

      final String sanitized = SessionWsLogSanitizer.sanitizeRawJson(raw);
      final Map<String, dynamic> decoded =
          jsonDecode(sanitized) as Map<String, dynamic>;
      final String value = decoded['value'] as String;

      expect(value.endsWith('…'), isTrue);
      expect(value.length, 41);
    });

    test('does not truncate URL values even when longer than 40 chars', () {
      const String longUrl =
          'https://mpn.live.nicovideo.jp/api/view/v4/watch?token=verylong';
      final String raw = jsonEncode(<String, Object?>{'url': longUrl});

      final String sanitized = SessionWsLogSanitizer.sanitizeRawJson(raw);
      final Map<String, dynamic> decoded =
          jsonDecode(sanitized) as Map<String, dynamic>;
      final String value = decoded['url'] as String;

      expect(value, 'https://mpn.live.nicovideo.jp/api/view/v4/watch');
      expect(value.endsWith('…'), isFalse);
    });

    test('sanitizes URLs to scheme host path only', () {
      final String raw = jsonEncode(<String, Object?>{
        'url': 'https://u:p@e.co:9/p?a=1#f',
        'socket': 'wss://u:p@e.co:9/ws?token=abc#x',
        'plainSocket': 'ws://u:p@e.co:9/ws?token=abc#x',
      });

      final String sanitized = SessionWsLogSanitizer.sanitizeRawJson(raw);
      final Map<String, dynamic> decoded =
          jsonDecode(sanitized) as Map<String, dynamic>;

      expect(decoded['url'], 'https://e.co:9/p');
      expect(decoded['socket'], 'wss://e.co:9/ws');
      expect(decoded['plainSocket'], 'ws://e.co:9/ws');
    });

    test('masks password-like keys as sensitive information', () {
      final String raw = jsonEncode(<String, Object?>{
        'password': 'visible-password',
      });
      final String sanitized = SessionWsLogSanitizer.sanitizeRawJson(raw);
      final Map<String, dynamic> decoded =
          jsonDecode(sanitized) as Map<String, dynamic>;

      expect(decoded['password'], '***');
    });

    test('sanitizeText strips URL queries in free-form text untruncated', () {
      const String text =
          "WebSocketChannelException: WebSocketException: Connection to "
          "'https://a.live2.nicovideo.jp/wsapi/v2/watch/lv1?audience_token=t1#' "
          'was not upgraded to websocket; '
          'also ws://127.0.0.1:8080/ws?audience_token=t2 and '
          'wss://u:p@e.co/ws?token=t3';

      final String sanitized = SessionWsLogSanitizer.sanitizeText(text);

      expect(sanitized, isNot(contains('t1')));
      expect(sanitized, isNot(contains('t2')));
      expect(sanitized, isNot(contains('t3')));
      expect(sanitized, isNot(contains('u:p@')));
      expect(sanitized, isNot(contains('…')));
      expect(
        sanitized,
        contains('https://a.live2.nicovideo.jp/wsapi/v2/watch/lv1'),
      );
      expect(sanitized, contains('ws://127.0.0.1:8080/ws'));
      expect(sanitized, endsWith('wss://e.co/ws'));
      expect(sanitized, contains('was not upgraded to websocket'));
    });

    test('sanitizeText drops the query and user info of a URL it cannot '
        'parse', () {
      expect(
        SessionWsLogSanitizer.sanitizeText(
          'see https://[bad/path?audience_token=t1',
        ),
        'see https://[bad/path',
      );
      expect(
        SessionWsLogSanitizer.sanitizeText(
          'see https://u:p@[bad/path?audience_token=t1',
        ),
        'see https://[bad/path',
      );
      expect(
        SessionWsLogSanitizer.sanitizeText('see https://u:p@[bad#t1'),
        'see https://[bad',
      );
    });

    test('redacts session header values entirely and keeps the rest', () {
      final Map<String, String> sanitized =
          SessionWsLogSanitizer.sanitizeHeaders(const <String, String>{
            'Cookie': 'user_session=user_session_12345_abcdefghijklmnop',
            'x-niconico-session': 'user_session_12345_abcdefghijklmnop',
            'Origin': 'https://live.nicovideo.jp',
            'User-Agent': 'comerune-test-agent',
          });

      expect(sanitized, <String, String>{
        'Cookie': SessionWsLogSanitizer.redactedHeaderValue,
        'x-niconico-session': SessionWsLogSanitizer.redactedHeaderValue,
        'Origin': 'https://live.nicovideo.jp',
        'User-Agent': 'comerune-test-agent',
      });
    });

    test('redacts empty and short session header values too', () {
      final Map<String, String> sanitized =
          SessionWsLogSanitizer.sanitizeHeaders(const <String, String>{
            'Cookie': '',
            'X-Niconico-Session': 'ab',
          });

      expect(sanitized['Cookie'], SessionWsLogSanitizer.redactedHeaderValue);
      expect(
        sanitized['X-Niconico-Session'],
        SessionWsLogSanitizer.redactedHeaderValue,
      );
    });
  });

  group('SessionWsClient', () {
    test(
      'default channelFactory logs no part of the session header values',
      () async {
        const String sessionValue = 'Zq7k_98765_SECRETVALUE_xyz9';
        final HttpServer server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final List<WebSocket> serverSockets = <WebSocket>[];
        addTearDown(() async {
          for (final WebSocket socket in serverSockets) {
            await socket.close();
          }
          await server.close(force: true);
        });
        final Completer<HttpHeaders> receivedHeaders = Completer<HttpHeaders>();
        server.listen((HttpRequest request) async {
          receivedHeaders.complete(request.headers);
          serverSockets.add(await WebSocketTransformer.upgrade(request));
        });

        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          webSocketUri: Uri.parse('ws://127.0.0.1:${server.port}/wsapi/test'),
          startWatchingMode: SessionWsStartWatchingMode.commentOnly,
          connectHeaders: const <String, String>{
            'Cookie': 'user_session=$sessionValue',
            'X-Niconico-Session': sessionValue,
          },
        );
        addTearDown(client.dispose);

        final List<String> logs = <String>[];
        await withCapturedDebugPrint(logs, client.connect);

        final String factoryLog = logs.singleWhere(
          (String line) => line.contains('_defaultChannelFactory'),
        );
        expect(factoryLog, contains('Cookie'));
        expect(factoryLog, contains('X-Niconico-Session'));
        expect(factoryLog, contains(SessionWsLogSanitizer.redactedHeaderValue));
        for (final String line in logs) {
          expect(line, isNot(contains('user_session=')));
          expect(line, isNot(contains(sessionValue)));
          expect(line, isNot(contains(sessionValue.substring(0, 4))));
          expect(
            line,
            isNot(contains(sessionValue.substring(sessionValue.length - 4))),
          );
        }

        // Only the log is redacted; the real values still reach the server.
        final HttpHeaders headers = await receivedHeaders.future;
        expect(headers.value('cookie'), 'user_session=$sessionValue');
        expect(headers.value('x-niconico-session'), sessionValue);
      },
    );

    test('applies default Android User-Agent header', () {
      final SessionWsClient client = SessionWsClient(lv: 'lv123456789');

      expect(
        client.connectHeaders['User-Agent'],
        SessionWsClient.defaultAndroidUserAgent,
      );
    });

    test('keeps explicit User-Agent header when provided', () {
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        connectHeaders: const <String, String>{
          'User-Agent': 'comerune-test-agent',
        },
      );

      expect(client.connectHeaders['User-Agent'], 'comerune-test-agent');
    });

    test('passes resolved headers to custom channelFactory', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      Map<String, String>? capturedHeaders;

      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        userAgent: 'custom-test-agent',
        connectHeaders: const <String, String>{'X-Custom-Header': 'enabled'},
        channelFactory: (_, Map<String, String> headers) async {
          capturedHeaders = Map<String, String>.from(headers);
          return fakeChannel;
        },
      );

      await client.connect();

      expect(capturedHeaders, isNotNull);
      expect(capturedHeaders!['X-Custom-Header'], 'enabled');
      expect(capturedHeaders!['User-Agent'], 'custom-test-agent');

      await client.dispose();
    });

    test('sends startWatching on connect and pong on keepalive', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();

      expect(fakeChannel.sentMessages, hasLength(1));
      final Map<String, dynamic> startWatching =
          jsonDecode(fakeChannel.sentMessages.first as String)
              as Map<String, dynamic>;
      expect(startWatching['type'], 'startWatching');
      expect(
        (startWatching['data'] as Map<String, dynamic>)['room'],
        <String, dynamic>{'protocol': 'webSocket', 'commentable': true},
      );

      fakeChannel.pushIncoming(
        jsonEncode(<String, Object?>{
          'type': 'serverTime',
          'data': <String, Object?>{'serverTime': 1700000000},
        }),
      );

      await Future<void>.delayed(Duration.zero);

      expect(fakeChannel.sentMessages, hasLength(2));
      final Map<String, dynamic> pong =
          jsonDecode(fakeChannel.sentMessages.last as String)
              as Map<String, dynamic>;
      expect(pong['type'], 'pong');
      expect(pong.containsKey('body'), isFalse);
      expect(
        events.map((SessionWsEvent e) => e.type),
        contains(SessionWsEventType.connected),
      );

      await client.dispose();
      await subscription.cancel();
    });

    test('sends minimal startWatching payload when configured', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
        startWatchingMode: SessionWsStartWatchingMode.minimal,
      );

      await client.connect();

      expect(fakeChannel.sentMessages, hasLength(1));
      final Map<String, dynamic> startWatching =
          jsonDecode(fakeChannel.sentMessages.first as String)
              as Map<String, dynamic>;
      expect(startWatching['type'], 'startWatching');
      expect(startWatching['data'], <String, dynamic>{});

      await client.dispose();
    });

    test(
      'emits keepalive failure and disconnects when pong send fails',
      () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel(
          failOnPong: true,
        );
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();

        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{'type': 'serverTime'}),
        );

        await Future<void>.delayed(const Duration(milliseconds: 10));

        final Iterable<SessionWsEvent> errorEvents = events.where(
          (SessionWsEvent event) =>
              event.type == SessionWsEventType.error &&
              event.errorCode == SessionWsErrorCode.keepaliveResponseFailed,
        );

        expect(errorEvents, isNotEmpty);
        expect(
          events.map((SessionWsEvent e) => e.type),
          contains(SessionWsEventType.disconnected),
        );

        await client.dispose();
        await subscription.cancel();
      },
    );

    test('responds to ping keepalive when configured', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );

      await client.connect();
      fakeChannel.pushIncoming(jsonEncode(<String, Object?>{'type': 'ping'}));

      await Future<void>.delayed(Duration.zero);

      expect(fakeChannel.sentMessages, hasLength(2));
      final Map<String, dynamic> pong =
          jsonDecode(fakeChannel.sentMessages.last as String)
              as Map<String, dynamic>;
      expect(pong['type'], 'pong');
      expect(pong.containsKey('body'), isFalse);
      await client.dispose();
    });

    test(
      'sends keepSeat periodically after receiving seat keepIntervalSec',
      () {
        // 実時間ベース (`Future.delayed(1100ms)`) だと `flutter test` 全量実行時の
        // CPU 競合で `Timer.periodic(1s)` の発火が遅延して flake する。
        // `fake_async` で仮想時間化し、決定的に 2 回分 tick を進める。
        fakeAsync((FakeAsync async) {
          final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            channelFactory: (_, _) async => fakeChannel,
          );

          unawaited(client.connect());
          async.flushMicrotasks();

          fakeChannel.pushIncoming(
            jsonEncode(<String, Object?>{
              'type': 'seat',
              'data': <String, Object?>{'keepIntervalSec': 1},
            }),
          );
          async.flushMicrotasks();

          async.elapse(const Duration(seconds: 2));

          expect(fakeChannel.sentMessages.length, greaterThanOrEqualTo(2));
          final Map<String, dynamic> keepSeat =
              jsonDecode(fakeChannel.sentMessages.last as String)
                  as Map<String, dynamic>;
          expect(keepSeat['type'], 'keepSeat');

          unawaited(client.dispose());
          async.flushMicrotasks();
        });
      },
    );

    test(
      'emits keepalive failure and disconnects when keepSeat send fails',
      () async {
        // このテストは `disconnect()` 側の `await _subscription.cancel()` に
        // 依存するため fake_async では期待通り前進しない（fake_async と
        // StreamSubscription.cancel の既知の非互換）。実時間を使いつつ、
        // CPU 競合で 1s timer の発火が遅延しても安定して完了できるよう
        // 余裕を十分取る（5s = timer 1 周 + disconnect 完了 + マージン）。
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel(
          failOnKeepSeat: true,
        );
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{'keepIntervalSec': 1},
          }),
        );

        final Completer<void> disconnectedCompleter = Completer<void>();
        final StreamSubscription<SessionWsEvent> disconnectWatcher = client
            .events
            .listen((SessionWsEvent event) {
              if (event.type == SessionWsEventType.disconnected &&
                  !disconnectedCompleter.isCompleted) {
                disconnectedCompleter.complete();
              }
            });

        await disconnectedCompleter.future.timeout(const Duration(seconds: 5));

        expect(
          events.any(
            (SessionWsEvent e) =>
                e.type == SessionWsEventType.error &&
                e.errorCode == SessionWsErrorCode.keepaliveResponseFailed,
          ),
          isTrue,
        );
        expect(
          events.any(
            (SessionWsEvent e) => e.type == SessionWsEventType.disconnected,
          ),
          isTrue,
        );

        await client.dispose();
        await subscription.cancel();
        await disconnectWatcher.cancel();
      },
    );

    test(
      'emits ndgr endpoint event before legacy when both exist in message',
      () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();

        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{
              'legacy': 'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
              'ndgr':
                  'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
            },
          }),
        );

        await Future<void>.delayed(Duration.zero);

        final SessionWsEvent endpointEvent = events.firstWhere(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.ndgrEndpointResolved ||
              e.type == SessionWsEventType.legacyEndpointResolved,
        );

        expect(endpointEvent.type, SessionWsEventType.ndgrEndpointResolved);
        expect(
          endpointEvent.ndgrViewUri,
          'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
        );

        await client.dispose();
        await subscription.cancel();
      },
    );

    test(
      'delays legacy fallback and prefers ndgr if ndgr arrives in grace window',
      () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
          endpointFallbackDelay: const Duration(milliseconds: 50),
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{
              'legacy': 'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
            },
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{
              'ndgr':
                  'https://mpn.live.nicovideo.jp/api/view/v4/watch?audience_token=abc',
            },
          }),
        );

        await Future<void>.delayed(const Duration(milliseconds: 80));

        final List<SessionWsEventType> endpointTypes = events
            .where(
              (SessionWsEvent e) =>
                  e.type == SessionWsEventType.ndgrEndpointResolved ||
                  e.type == SessionWsEventType.legacyEndpointResolved,
            )
            .map((SessionWsEvent e) => e.type)
            .toList();
        expect(endpointTypes, <SessionWsEventType>[
          SessionWsEventType.ndgrEndpointResolved,
        ]);

        await client.dispose();
        await subscription.cancel();
      },
    );

    test(
      'emits legacy endpoint when ndgr is not found after grace delay',
      () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
          endpointFallbackDelay: const Duration(milliseconds: 10),
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{
              'legacy': 'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
            },
          }),
        );

        await Future<void>.delayed(const Duration(milliseconds: 30));

        final SessionWsEvent legacyEvent = events.firstWhere(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.legacyEndpointResolved,
        );
        expect(
          legacyEvent.legacyWebSocketUrl,
          'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
        );

        await client.dispose();
        await subscription.cancel();
      },
    );

    test(
      'does not postpone legacy fallback timer on unrelated incoming messages',
      () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
          endpointFallbackDelay: const Duration(milliseconds: 50),
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        await client.connect();
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'seat',
            'data': <String, Object?>{
              'legacy': 'wss://msgd.live2.nicovideo.jp/websocket?thread=123',
            },
          }),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{'type': 'serverTime'}),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{'type': 'serverTime'}),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(
          events.any(
            (SessionWsEvent e) =>
                e.type == SessionWsEventType.legacyEndpointResolved,
          ),
          isTrue,
        );

        await client.dispose();
        await subscription.cancel();
      },
    );

    test('emits failed on unknown disconnect event', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();
      fakeChannel.pushIncoming(
        jsonEncode(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{'reason': 'MAINTENANCE'},
        }),
      );

      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(
        events.any(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.failed &&
              e.errorCode == SessionWsErrorCode.unknownBroadcastEndEvent,
        ),
        isTrue,
      );
      final SessionWsEvent failedEvent = events.firstWhere(
        (SessionWsEvent e) =>
            e.type == SessionWsEventType.failed &&
            e.errorCode == SessionWsErrorCode.unknownBroadcastEndEvent,
      );
      expect(failedEvent.errorDetail, isNotNull);
      expect(
        failedEvent.errorDetail!.phase,
        SessionWsFailurePhase.handlingIncoming,
      );
      expect(failedEvent.error.toString(), contains('MAINTENANCE'));
      expect(
        events.any(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.error &&
              e.errorCode == SessionWsErrorCode.unknownBroadcastEndEvent,
        ),
        isFalse,
      );

      await client.dispose();
      await subscription.cancel();
    });

    test('keeps the unknown disconnect reason short, masked and on one line '
        '(Issue #1037)', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );
      final List<SessionWsEvent> failures = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .where((SessionWsEvent e) => e.type == SessionWsEventType.failed)
          .listen(failures.add);
      final List<String> logs = <String>[];
      final DebugPrintCallback originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) =>
          logs.add(message ?? '');
      addTearDown(() => debugPrint = originalDebugPrint);

      await client.connect();
      fakeChannel.pushIncoming(
        jsonEncode(<String, Object?>{
          'type': 'disconnect',
          'data': <String, Object?>{
            'reason':
                'A\nB wss://example.com/x?token=secret-value ${'z' * 500}',
          },
        }),
      );
      await pumpEventQueue();
      debugPrint = originalDebugPrint;

      final String text =
          '${failures.single.error} ${failures.single.errorDetail}';

      expect(text, contains('A B wss://example.com/x'));
      expect(text, isNot(contains('secret-value')));
      expect(text, isNot(contains('\n')));
      expect(text.length, lessThan(400));
      final String log = logs.singleWhere(
        (String line) => line.contains('unknown reason='),
      );
      expect(log, contains('A B wss://example.com/x'));
      expect(log, isNot(contains('secret-value')));
      expect(log, isNot(contains('\n')));

      await client.dispose();
      await subscription.cancel();
    });

    test('emits failed when endpoint resolution times out', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
        endpointResolveTimeout: const Duration(milliseconds: 20),
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(
        events.any(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.failed &&
              e.errorCode == SessionWsErrorCode.endpointResolveFailed,
        ),
        isTrue,
      );
      final SessionWsEvent failedEvent = events.firstWhere(
        (SessionWsEvent e) =>
            e.type == SessionWsEventType.failed &&
            e.errorCode == SessionWsErrorCode.endpointResolveFailed,
      );
      expect(failedEvent.errorDetail, isNotNull);
      expect(
        failedEvent.errorDetail!.phase,
        SessionWsFailurePhase.waitingEndpoint,
      );
      expect(
        events.any(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.error &&
              e.errorCode == SessionWsErrorCode.endpointResolveFailed,
        ),
        isFalse,
      );
      expect(
        events.any(
          (SessionWsEvent e) => e.type == SessionWsEventType.disconnected,
        ),
        isTrue,
      );

      await client.dispose();
      await subscription.cancel();
    });

    test('can reconnect after startWatching send failure', () async {
      final FakeSessionWsChannel firstChannel = FakeSessionWsChannel(
        failOnStartWatching: true,
      );
      final FakeSessionWsChannel secondChannel = FakeSessionWsChannel();
      int factoryCallCount = 0;

      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async {
          factoryCallCount += 1;
          if (factoryCallCount == 1) {
            return firstChannel;
          }
          return secondChannel;
        },
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(
        events.any(
          (SessionWsEvent e) =>
              e.type == SessionWsEventType.error &&
              e.errorCode == SessionWsErrorCode.connectFailed,
        ),
        isTrue,
      );
      expect(
        events.any(
          (SessionWsEvent e) => e.type == SessionWsEventType.connected,
        ),
        isFalse,
      );
      expect(firstChannel.closeCount, 1);

      await client.connect();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(factoryCallCount, 2);
      expect(secondChannel.sentMessages, hasLength(1));
      final Map<String, dynamic> startWatching =
          jsonDecode(secondChannel.sentMessages.first as String)
              as Map<String, dynamic>;
      expect(startWatching['type'], 'startWatching');

      await client.dispose();
      await subscription.cancel();
    });

    test('ignores connect call while disconnect is in progress', () async {
      final FakeSessionWsChannel firstChannel = FakeSessionWsChannel(
        closeDelay: const Duration(milliseconds: 60),
      );
      final FakeSessionWsChannel secondChannel = FakeSessionWsChannel();
      int factoryCallCount = 0;
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async {
          factoryCallCount += 1;
          if (factoryCallCount == 1) {
            return firstChannel;
          }
          return secondChannel;
        },
      );

      await client.connect();
      final Future<void> disconnectFuture = client.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await client.connect();
      await disconnectFuture;

      expect(factoryCallCount, 1);

      await client.connect();
      expect(factoryCallCount, 2);

      await client.dispose();
    });

    test('emits connectFailed when channelFactory throws', () async {
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) => throw StateError('factory failed'),
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();
      await Future<void>.delayed(Duration.zero);

      expect(
        events.any(
          (SessionWsEvent event) =>
              event.type == SessionWsEventType.error &&
              event.errorCode == SessionWsErrorCode.connectFailed,
        ),
        isTrue,
      );
      final SessionWsEvent errorEvent = events.firstWhere(
        (SessionWsEvent event) =>
            event.type == SessionWsEventType.error &&
            event.errorCode == SessionWsErrorCode.connectFailed,
      );
      expect(errorEvent.error, isA<StateError>());
      expect(errorEvent.error.toString(), contains('factory failed'));
      expect(errorEvent.errorDetail, isNotNull);
      expect(
        errorEvent.errorDetail!.phase,
        SessionWsFailurePhase.openingSocket,
      );
      expect(
        events.any(
          (SessionWsEvent event) => event.type == SessionWsEventType.connected,
        ),
        isFalse,
      );

      await client.dispose();
      await subscription.cancel();
    });

    test('is safe to call disconnect twice concurrently', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel(
        closeDelay: const Duration(milliseconds: 50),
      );
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );
      final List<SessionWsEvent> events = <SessionWsEvent>[];
      final StreamSubscription<SessionWsEvent> subscription = client.events
          .listen(events.add);

      await client.connect();
      await Future.wait<void>(<Future<void>>[
        client.disconnect(),
        client.disconnect(),
      ]);
      await Future<void>.delayed(Duration.zero);

      expect(fakeChannel.closeCount, 1);
      expect(
        events
            .where(
              (SessionWsEvent e) => e.type == SessionWsEventType.disconnected,
            )
            .length,
        1,
      );

      await client.dispose();
      await subscription.cancel();
    });

    test('throws StateError when connect is called after dispose', () async {
      final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        channelFactory: (_, _) async => fakeChannel,
      );

      await client.dispose();

      await expectLater(client.connect(), throwsA(isA<StateError>()));
      expect(fakeChannel.sentMessages, isEmpty);
    });

    group('postComment', () {
      test('sends postComment JSON and resolves on success response', () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );

        await client.connect();

        final Future<CommentPostResult> resultFuture = client.postComment(
          text: 'テスト',
          vpos: 1200,
          isAnonymous: true,
        );

        await Future<void>.delayed(Duration.zero);

        final Map<String, dynamic> sent =
            jsonDecode(fakeChannel.sentMessages.last as String)
                as Map<String, dynamic>;
        expect(sent['type'], 'postComment');
        expect((sent['data'] as Map<String, dynamic>)['text'], 'テスト');
        expect((sent['data'] as Map<String, dynamic>)['vpos'], 1200);
        expect((sent['data'] as Map<String, dynamic>)['isAnonymous'], true);

        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'postCommentResult',
            'data': <String, Object?>{
              'chat': <String, Object?>{
                'content': 'テスト',
                'mail': '184',
                'anonymity': 1,
                'restricted': false,
              },
            },
          }),
        );

        final CommentPostResult result = await resultFuture;
        expect(result.success, isTrue);

        await client.dispose();
      });

      test('resolves with error on postCommentResult error', () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );

        await client.connect();

        final Future<CommentPostResult> resultFuture = client.postComment(
          text: 'test',
          vpos: 100,
          isAnonymous: false,
        );

        await Future<void>.delayed(Duration.zero);

        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'postCommentResult',
            'data': <String, Object?>{'error': 'INVALID_MESSAGE'},
          }),
        );

        final CommentPostResult result = await resultFuture;
        expect(result.success, isFalse);
        expect(result.errorCode, 'INVALID_MESSAGE');

        await client.dispose();
      });

      test('returns network error when not connected', () async {
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => FakeSessionWsChannel(),
        );

        final CommentPostResult result = await client.postComment(
          text: 'test',
          vpos: 100,
          isAnonymous: false,
        );

        expect(result.success, isFalse);
        expect(result.errorCode, CommentPostErrorCode.networkError);

        await client.dispose();
      });

      test('rejects concurrent postComment calls', () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) async => fakeChannel,
        );

        await client.connect();

        // First call (no response yet — stays pending)
        unawaited(
          client.postComment(text: 'first', vpos: 100, isAnonymous: false),
        );

        await Future<void>.delayed(Duration.zero);

        // Second call should be rejected
        final CommentPostResult second = await client.postComment(
          text: 'second',
          vpos: 200,
          isAnonymous: false,
        );

        expect(second.success, isFalse);
        expect(second.errorCode, CommentPostErrorCode.inFlight);

        // Complete the first call
        fakeChannel.pushIncoming(
          jsonEncode(<String, Object?>{
            'type': 'postCommentResult',
            'data': <String, Object?>{
              'chat': <String, Object?>{'content': 'first'},
            },
          }),
        );

        await Future<void>.delayed(Duration.zero);
        await client.dispose();
      });
    });

    group('post timeout recovery (Issue #1029)', () {
      test('comment-only client disconnects when a post times out', () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          startWatchingMode: SessionWsStartWatchingMode.commentOnly,
          channelFactory: (_, _) async => fakeChannel,
          postCommentTimeout: const Duration(milliseconds: 50),
          disconnectOnPostTimeout: true,
        );
        final List<SessionWsEventType> events = <SessionWsEventType>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen((SessionWsEvent e) => events.add(e.type));
        await client.connect();

        final CommentPostResult result = await client.postComment(
          text: 'a',
          vpos: 0,
          isAnonymous: false,
        );

        expect(result.success, isFalse);
        expect(result.errorMessage, 'Comment post timed out');
        // The next post must already see the connection as dead.
        expect(client.isConnected, isFalse);

        await Future<void>.delayed(Duration.zero);
        expect(fakeChannel.closeCount, 1);
        expect(events, contains(SessionWsEventType.disconnected));

        await subscription.cancel();
        await client.dispose();
      });

      test('comment-only client logs instead of throwing when closing the '
          'timed-out socket fails', () async {
        final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel(
          failOnClose: true,
        );
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          startWatchingMode: SessionWsStartWatchingMode.commentOnly,
          channelFactory: (_, _) async => fakeChannel,
          postCommentTimeout: const Duration(milliseconds: 50),
          disconnectOnPostTimeout: true,
        );
        await client.connect();

        final List<String> logs = <String>[];
        final List<Object> unhandled = <Object>[];
        CommentPostResult? result;
        await withCapturedDebugPrint(logs, () async {
          await runZonedGuarded(() async {
            result = await client.postComment(
              text: 'a',
              vpos: 0,
              isAnonymous: false,
            );
            // Let the background disconnect reach the failing close().
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }, (Object error, StackTrace _) => unhandled.add(error));
        });

        expect(result?.errorMessage, 'Comment post timed out');
        expect(unhandled, isEmpty);
        expect(fakeChannel.closeCount, 1);
        expect(client.isConnected, isFalse);
        expect(
          logs,
          contains(contains('postComment: disconnect after timeout failed')),
        );

        await client.dispose();
      });

      test(
        'full-mode client keeps the connection when a post times out',
        () async {
          final FakeSessionWsChannel fakeChannel = FakeSessionWsChannel();
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            channelFactory: (_, _) async => fakeChannel,
            postCommentTimeout: const Duration(milliseconds: 50),
          );
          final List<SessionWsEventType> events = <SessionWsEventType>[];
          final StreamSubscription<SessionWsEvent> subscription = client.events
              .listen((SessionWsEvent e) => events.add(e.type));
          await client.connect();

          final CommentPostResult result = await client.postComment(
            text: 'a',
            vpos: 0,
            isAnonymous: false,
          );
          await Future<void>.delayed(Duration.zero);

          expect(result.errorMessage, 'Comment post timed out');
          expect(client.isConnected, isTrue);
          expect(fakeChannel.closeCount, 0);
          expect(events, isNot(contains(SessionWsEventType.disconnected)));

          await subscription.cancel();
          await client.dispose();
        },
      );
    });

    group('ping timeout (Issue #1036)', () {
      String message(String type) => jsonEncode(<String, Object>{'type': type});

      for (final SessionWsStartWatchingMode mode
          in <SessionWsStartWatchingMode>[
            SessionWsStartWatchingMode.full,
            SessionWsStartWatchingMode.commentOnly,
          ]) {
        test('reports disconnected when pings stop in ${mode.name} mode', () {
          fakeAsync((FakeAsync async) {
            final FakeSessionWsChannel channel = FakeSessionWsChannel();
            final SessionWsClient client = SessionWsClient(
              lv: 'lv123456789',
              channelFactory: (_, _) => channel,
              startWatchingMode: mode,
              endpointResolveTimeout: const Duration(days: 1),
            );
            final List<SessionWsEventType> events = <SessionWsEventType>[];
            client.events.listen((SessionWsEvent e) => events.add(e.type));
            unawaited(client.connect());
            async.flushMicrotasks();

            async.elapse(const Duration(seconds: 30));
            channel.pushIncoming(message('ping'));
            async.elapse(
              SessionWsClient.defaultPingTimeout - const Duration(seconds: 1),
            );
            expect(client.isConnected, isTrue);

            async.elapse(const Duration(seconds: 1));

            expect(client.isConnected, isFalse);
            expect(
              events.where(
                (SessionWsEventType e) => e == SessionWsEventType.disconnected,
              ),
              hasLength(1),
            );
            expect(channel.closeCount, 1);

            unawaited(client.dispose());
            async.flushMicrotasks();
          });
        });
      }

      test('reports disconnected when no ping ever arrives', () {
        fakeAsync((FakeAsync async) {
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            channelFactory: (_, _) => FakeSessionWsChannel(),
            startWatchingMode: SessionWsStartWatchingMode.commentOnly,
          );
          unawaited(client.connect());
          async.flushMicrotasks();
          expect(client.isConnected, isTrue);

          async.elapse(SessionWsClient.defaultPingTimeout);

          expect(client.isConnected, isFalse);
          unawaited(client.dispose());
          async.flushMicrotasks();
        });
      });

      test('keeps a connection that pings every 30 seconds', () {
        fakeAsync((FakeAsync async) {
          final FakeSessionWsChannel channel = FakeSessionWsChannel();
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            channelFactory: (_, _) => channel,
            endpointResolveTimeout: const Duration(days: 1),
          );
          final List<SessionWsEventType> events = <SessionWsEventType>[];
          client.events.listen((SessionWsEvent e) => events.add(e.type));
          unawaited(client.connect());
          async.flushMicrotasks();

          for (int i = 0; i < 20; i += 1) {
            async.elapse(const Duration(seconds: 30));
            channel.pushIncoming(message(i.isEven ? 'ping' : 'PING'));
          }
          async.flushMicrotasks();

          expect(client.isConnected, isTrue);
          expect(channel.closeCount, 0);
          expect(events, isNot(contains(SessionWsEventType.disconnected)));

          unawaited(client.dispose());
          async.flushMicrotasks();
        });
      });

      test('fails the waiting post and still reports disconnected when '
          'closing the dead socket fails', () {
        fakeAsync((FakeAsync async) {
          final FakeSessionWsChannel channel = FakeSessionWsChannel(
            failOnClose: true,
          );
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            channelFactory: (_, _) => channel,
            endpointResolveTimeout: const Duration(days: 1),
            postCommentTimeout: const Duration(days: 1),
          );
          final List<SessionWsEventType> events = <SessionWsEventType>[];
          client.events.listen((SessionWsEvent e) => events.add(e.type));
          unawaited(client.connect());
          async.flushMicrotasks();
          CommentPostResult? result;
          client
              .postComment(text: 'a', vpos: 0, isAnonymous: false)
              .then((CommentPostResult r) => result = r);

          async.elapse(SessionWsClient.defaultPingTimeout);

          expect(result?.errorCode, CommentPostErrorCode.networkError);
          expect(channel.closeCount, 1);
          expect(events.last, SessionWsEventType.disconnected);

          unawaited(client.dispose());
          async.flushMicrotasks();
        });
      });

      test('stops waiting for pings once disconnected', () async {
        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          channelFactory: (_, _) => FakeSessionWsChannel(),
          pingTimeout: const Duration(milliseconds: 20),
        );
        final List<SessionWsEventType> events = <SessionWsEventType>[];
        client.events.listen((SessionWsEvent e) => events.add(e.type));
        await client.connect();

        await client.disconnect();
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(
          events.where(
            (SessionWsEventType e) => e == SessionWsEventType.disconnected,
          ),
          hasLength(1),
        );
        await client.dispose();
      });
    });

    test(
      'default channel factory gives up on a silent server (Issue #1029)',
      () async {
        final ServerSocket server = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final List<Socket> accepted = <Socket>[];
        server.listen(accepted.add);
        addTearDown(() async {
          for (final Socket socket in accepted) {
            socket.destroy();
          }
          await server.close();
        });

        final SessionWsClient client = SessionWsClient(
          lv: 'lv123456789',
          webSocketUri: Uri.parse('ws://127.0.0.1:${server.port}/'),
          connectTimeout: const Duration(milliseconds: 300),
        );
        final List<SessionWsEvent> events = <SessionWsEvent>[];
        final StreamSubscription<SessionWsEvent> subscription = client.events
            .listen(events.add);

        final Stopwatch stopwatch = Stopwatch()..start();
        await client.connect();

        final Duration elapsed = stopwatch.elapsed;
        await Future<void>.delayed(Duration.zero);

        expect(elapsed, lessThan(const Duration(seconds: 2)));
        expect(client.isConnected, isFalse);
        expect(
          events.map((SessionWsEvent e) => e.errorCode),
          contains(SessionWsErrorCode.connectFailed),
        );

        await subscription.cancel();
        await client.dispose();
      },
      timeout: const Timeout(Duration(seconds: 5)),
    );

    group('connect abort (Issue #1029)', () {
      test(
        'does not connect when disposed while the channel is pending',
        () async {
          final Completer<SessionWsChannel> pending =
              Completer<SessionWsChannel>();
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            startWatchingMode: SessionWsStartWatchingMode.commentOnly,
            channelFactory: (_, _) => pending.future,
          );

          final Future<void> connecting = client.connect();
          await Future<void>.delayed(Duration.zero);
          await client.dispose();

          final FakeSessionWsChannel lateChannel = FakeSessionWsChannel();
          pending.complete(lateChannel);
          await connecting;
          await Future<void>.delayed(Duration.zero);

          expect(client.isDisposed, isTrue);
          expect(client.isConnected, isFalse);
          expect(lateChannel.sentMessages, isEmpty);
          expect(lateChannel.closeCount, 1);
        },
      );

      test(
        'does not connect when disconnected while the channel is pending',
        () async {
          final Completer<SessionWsChannel> pending =
              Completer<SessionWsChannel>();
          final SessionWsClient client = SessionWsClient(
            lv: 'lv123456789',
            startWatchingMode: SessionWsStartWatchingMode.commentOnly,
            channelFactory: (_, _) => pending.future,
          );
          final List<SessionWsEventType> events = <SessionWsEventType>[];
          final StreamSubscription<SessionWsEvent> subscription = client.events
              .listen((SessionWsEvent e) => events.add(e.type));

          final Future<void> connecting = client.connect();
          await Future<void>.delayed(Duration.zero);
          await client.disconnect();

          final FakeSessionWsChannel lateChannel = FakeSessionWsChannel();
          pending.complete(lateChannel);
          await connecting;
          await Future<void>.delayed(Duration.zero);

          expect(client.isConnected, isFalse);
          expect(lateChannel.sentMessages, isEmpty);
          expect(lateChannel.closeCount, 1);
          expect(events, isNot(contains(SessionWsEventType.connected)));

          await subscription.cancel();
          await client.dispose();
        },
      );
    });

    test('does not log the URL query token when the handshake is '
        'rejected', () async {
      const String token = 'test-audience-token-do-not-log';
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => server.close(force: true));
      server.listen((HttpRequest request) {
        request.response
          ..statusCode = HttpStatus.forbidden
          ..close();
      });

      final SessionWsClient client = SessionWsClient(
        lv: 'lv123456789',
        webSocketUri: Uri.parse(
          'ws://${server.address.host}:${server.port}/wsapi/v2/watch/lv1'
          '?audience_token=$token',
        ),
      );
      addTearDown(client.dispose);
      final Future<SessionWsEvent> errorEvent = client.events.firstWhere(
        (SessionWsEvent event) => event.type == SessionWsEventType.error,
      );

      final List<String> logs = <String>[];
      await withCapturedDebugPrint(logs, client.connect);
      final SessionWsEvent event = await errorEvent;

      // Precondition: the raw exception really carries the token, so this
      // test fails if the sanitizing is removed.
      expect(event.error.toString(), contains(token));
      expect(
        logs,
        contains(contains('[SessionWsClient] connect: channel open failed')),
      );
      expect(logs, everyElement(isNot(contains(token))));
      expect(event.errorDetail.toString(), isNot(contains(token)));
      expect(
        SessionWsLogSanitizer.sanitizeText(event.error.toString()),
        isNot(contains(token)),
      );
    });
  });
}
