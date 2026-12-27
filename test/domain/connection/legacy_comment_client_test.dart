import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/data/connection/web_socket_channel_legacy_web_socket.dart';
import 'package:comerune/domain/connection/legacy_comment_client.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/normalization/message_normalizer.dart';

import '../../helpers/fake_legacy_web_socket.dart';
import '../../helpers/recording_settings_store.dart';

void main() {
  group('LegacyCommentClient', () {
    test('connects and emits normalized legacy chat message', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();

      String? connectedUrl;
      final LegacyCommentClient client = LegacyCommentClient(
        messageNormalizer: MessageNormalizer(
          idGenerator: _sequentialIdGenerator(),
        ),
        webSocketConnector: (String url) async {
          connectedUrl = url;
          return fakeSocket;
        },
      );

      final Future<AppMessage> firstMessage = client.messages.first;
      await client.connect('wss://legacy.example/ws');

      fakeSocket.add(_legacyFixture('chat_message.json'));

      final AppMessage message = await firstMessage;
      expect(connectedUrl, 'wss://legacy.example/ws');
      expect(message.id, 'legacy-1');
      expect(message.type, AppMessageType.chat);
      expect(message.content, 'hello');
      expect(message.userId, 'user-1');

      await client.dispose();
    });

    test('decodes List<int> websocket payload', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();

      final LegacyCommentClient client = LegacyCommentClient(
        messageNormalizer: MessageNormalizer(
          idGenerator: _sequentialIdGenerator(),
        ),
        webSocketConnector: (_) async => fakeSocket,
      );

      final Future<AppMessage> firstMessage = client.messages.first;
      await client.connect('wss://legacy.example/ws');

      fakeSocket.add(utf8.encode(_legacyFixture('chat_message_binary.json')));

      final AppMessage message = await firstMessage;
      expect(message.type, AppMessageType.chat);
      expect(message.content, 'hello-binary');
      expect(message.userId, 'user-2');

      await client.dispose();
    });

    test('skips invalid JSON payload without emitting message', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      final LegacyCommentClient client = LegacyCommentClient(
        messageNormalizer: MessageNormalizer(
          idGenerator: _sequentialIdGenerator(),
        ),
        webSocketConnector: (_) async => fakeSocket,
      );

      final List<AppMessage> emitted = <AppMessage>[];
      final StreamSubscription<AppMessage> subscription = client.messages
          .listen(emitted.add);

      await client.connect('wss://legacy.example/ws');
      fakeSocket.add(_legacyFixture('invalid_json.txt'));
      await _flushEvents();

      expect(emitted, isEmpty);

      await subscription.cancel();
      await client.dispose();
    });

    test('emits unsupported-format message when chat key is missing', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      final LegacyCommentClient client = LegacyCommentClient(
        messageNormalizer: MessageNormalizer(
          idGenerator: _sequentialIdGenerator(),
          clockNow: () => DateTime.parse('2026-03-22T00:00:00Z'),
        ),
        webSocketConnector: (_) async => fakeSocket,
      );

      final Future<AppMessage> firstMessage = client.messages.first;
      await client.connect('wss://legacy.example/ws');
      fakeSocket.add(_legacyFixture('unsupported_no_chat.json'));

      final AppMessage message = await firstMessage;
      expect(message.type, AppMessageType.notification);
      expect(message.content, kLegacyUnsupportedFormatContent);

      await client.dispose();
    });

    test('notifies disconnected error when websocket stream ends', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      final LegacyCommentClient client = LegacyCommentClient(
        webSocketConnector: (_) async => fakeSocket,
      );

      final Future<LegacyCommentClientError> firstError = client.errors.first;
      await client.connect('wss://legacy.example/ws');
      await fakeSocket.finish();

      final LegacyCommentClientError error = await firstError;
      expect(error.code, LegacyCommentClientErrorCode.disconnected);

      await client.dispose();
    });

    test('notifies streamError when websocket stream emits an error', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      final LegacyCommentClient client = LegacyCommentClient(
        webSocketConnector: (_) async => fakeSocket,
      );

      final Future<LegacyCommentClientError> firstError = client.errors.first;
      await client.connect('wss://legacy.example/ws');
      fakeSocket.addError(StateError('stream failed'));

      final LegacyCommentClientError error = await firstError;
      expect(error.code, LegacyCommentClientErrorCode.streamError);
      expect(error.cause, isA<StateError>());

      await client.dispose();
    });

    test(
      'notifies connectionFailed when websocket connection throws',
      () async {
        final LegacyCommentClient client = LegacyCommentClient(
          webSocketConnector: (_) async => throw StateError('connect failed'),
        );

        final Future<LegacyCommentClientError> firstError = client.errors.first;
        await expectLater(
          client.connect('wss://legacy.example/ws'),
          throwsA(isA<StateError>()),
        );

        final LegacyCommentClientError error = await firstError;
        expect(error.code, LegacyCommentClientErrorCode.connectionFailed);
        expect(error.cause, isA<StateError>());

        await client.dispose();
      },
    );

    test('logs only the type of a failure (#334)', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      bool isFirst = true;
      final LegacyCommentClient client = LegacyCommentClient(
        webSocketConnector: (_) async {
          if (isFirst) {
            isFirst = false;
            throw StateError('secret');
          }
          return fakeSocket;
        },
      );
      addTearDown(client.dispose);

      final List<String> logs = <String>[];
      await withCapturedDebugPrint(logs, () async {
        const String url = 'wss://legacy.example/ws?key=secret';
        await expectLater(client.connect(url), throwsStateError);
        await client.connect(url);
        fakeSocket.addError(StateError('secret'));
        await _flushEvents();
      });

      expect(logs, <String>[
        '[LegacyCommentClient] Legacy websocket connect failed: StateError',
        '[LegacyCommentClient] Legacy websocket stream failed: StateError',
      ]);
    });

    // Issue #1032: the supervisor counts a failed attempt only when connect
    // throws, so every failure has to throw and the client must stay usable.
    test('closes a socket that opens after disconnect, without receiving from '
        'it (#1035)', () async {
      final FakeLegacyWebSocket lateSocket = FakeLegacyWebSocket();
      final Completer<LegacyWebSocket> opening = Completer<LegacyWebSocket>();
      final LegacyCommentClient client = LegacyCommentClient(
        webSocketConnector: (_) => opening.future,
      );
      addTearDown(client.dispose);
      final List<Object> received = <Object>[];
      client.messages.listen(received.add);
      client.errors.listen(received.add);

      final Future<void> connecting = client.connect('wss://legacy.example/ws');
      await Future<void>.delayed(Duration.zero);
      await client.disconnect();
      final Future<void> expectation = expectLater(
        connecting,
        throwsStateError,
      );
      opening.complete(lateSocket);
      await expectation;

      await expectLater(lateSocket.stream, emitsDone);
      expect(received, isEmpty);
    });

    test('a connect that fails after disconnect reports no error event '
        '(#1035)', () async {
      final Completer<LegacyWebSocket> opening = Completer<LegacyWebSocket>();
      final LegacyCommentClient client = LegacyCommentClient(
        webSocketConnector: (_) => opening.future,
      );
      addTearDown(client.dispose);
      final List<Object> errors = <Object>[];
      client.errors.listen(errors.add);

      final Future<void> connecting = client.connect('wss://legacy.example/ws');
      await Future<void>.delayed(Duration.zero);
      await client.disconnect();
      final Future<void> expectation = expectLater(
        connecting,
        throwsStateError,
      );
      opening.completeError(StateError('refused'));
      await expectation;
      await Future<void>.delayed(Duration.zero);

      expect(errors, isEmpty);
    });

    test('the real socket gives up on a server that never upgrades, and closes '
        'a socket that opens later (#1035)', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => server.close(force: true));
      final Completer<HttpRequest> requested = Completer<HttpRequest>();
      server.listen(requested.complete);

      await expectLater(
        WebSocketChannelLegacyWebSocket.connect(
          'ws://${server.address.host}:${server.port}/',
          timeout: const Duration(milliseconds: 200),
        ),
        throwsA(isA<TimeoutException>()),
      );

      final WebSocket late = await WebSocketTransformer.upgrade(
        await requested.future,
      );
      await expectLater(late, emitsDone);
    });

    test('connect throws on every failed attempt and can succeed later, '
        'reporting each failure once', () async {
      final FakeLegacyWebSocket fakeSocket = FakeLegacyWebSocket();
      int attempts = 0;
      final LegacyCommentClient client = LegacyCommentClient(
        messageNormalizer: MessageNormalizer(
          idGenerator: _sequentialIdGenerator(),
        ),
        webSocketConnector: (_) async {
          attempts += 1;
          if (attempts <= 3) {
            throw StateError('connect failed $attempts');
          }
          return fakeSocket;
        },
      );
      final List<LegacyCommentClientErrorCode> errorCodes =
          <LegacyCommentClientErrorCode>[];
      final StreamSubscription<LegacyCommentClientError> subscription = client
          .errors
          .listen((LegacyCommentClientError error) {
            errorCodes.add(error.code);
          });

      for (int attempt = 1; attempt <= 3; attempt += 1) {
        await expectLater(
          client.connect('wss://legacy.example/ws'),
          throwsA(
            isA<StateError>().having(
              (StateError error) => error.message,
              'message',
              'connect failed $attempt',
            ),
          ),
        );
      }

      final Future<AppMessage> firstMessage = client.messages.first;
      await client.connect('wss://legacy.example/ws');
      fakeSocket.add(_legacyFixture('chat_message.json'));

      expect((await firstMessage).content, 'hello');
      expect(errorCodes, <LegacyCommentClientErrorCode>[
        LegacyCommentClientErrorCode.connectionFailed,
        LegacyCommentClientErrorCode.connectionFailed,
        LegacyCommentClientErrorCode.connectionFailed,
      ]);

      await subscription.cancel();
      await client.dispose();
    });
  });
}

LegacyMessageIdGenerator _sequentialIdGenerator() {
  int sequence = 1;
  return () {
    final String id = 'legacy-$sequence';
    sequence += 1;
    return id;
  };
}

Future<void> _flushEvents() async {
  await Future<void>.delayed(const Duration(milliseconds: 1));
}

String _legacyFixture(String name) {
  final Uri fixtureUri = Directory.current.uri.resolve(
    'test/fixtures/legacy/$name',
  );
  return File.fromUri(fixtureUri).readAsStringSync();
}
