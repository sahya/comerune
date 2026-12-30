import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/domain/connection/ndgr_timeshift_client.dart';
import 'package:comerune/domain/models/app_message.dart';

void main() {
  group('NdgrTimeshiftClient', () {
    test('fetches past comments from previous and backward segments', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri previousUri = base.replace(path: '/previous');
      final Uri backwardUri = base.replace(path: '/backward');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          final List<int> body = <int>[
            ..._delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backwardUri.toString(),
              ),
            ),
            ..._delimit(
              _encodeChunkedEntryPrevious(previousUri: previousUri.toString()),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/previous') {
          final List<int> body = <int>[
            ..._delimit(
              _encodeChunkedMessage(id: 'prev-1', content: 'previous-1'),
            ),
            ..._delimit(
              _encodeChunkedMessage(id: 'prev-2', content: 'previous-2'),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'back-1', content: 'backward-1'),
            _encodeChunkedMessage(id: 'back-2', content: 'backward-2'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<NdgrTimeshiftEvent> events = <NdgrTimeshiftEvent>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen(events.add);
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri);

      final List<AppMessage> allMessages = events
          .where(
            (NdgrTimeshiftEvent e) => e.type == NdgrTimeshiftEventType.progress,
          )
          .expand((NdgrTimeshiftEvent e) => e.messages!)
          .toList();

      expect(allMessages.length, 4);
      expect(
        allMessages.map((AppMessage m) => m.content).toList(),
        containsAll(<String>[
          'previous-1',
          'previous-2',
          'backward-1',
          'backward-2',
        ]),
      );

      expect(events.first.type, NdgrTimeshiftEventType.started);
      expect(events.last.type, NdgrTimeshiftEventType.completed);
      expect(events.last.fetchedCount, 4);
      expect(client.totalFetched, 4);
      expect(client.hasMore, isFalse);
      expect(client.isSessionOpen, isTrue);
    });

    test('deduplicates messages across segments', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri previousUri = base.replace(path: '/previous');
      final Uri backwardUri = base.replace(path: '/backward');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          final List<int> body = <int>[
            ..._delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backwardUri.toString(),
              ),
            ),
            ..._delimit(
              _encodeChunkedEntryPrevious(previousUri: previousUri.toString()),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/previous') {
          final List<int> body = <int>[
            ..._delimit(_encodeChunkedMessage(id: 'dup-1', content: 'first')),
            ..._delimit(
              _encodeChunkedMessage(id: 'unique-1', content: 'unique'),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'dup-1', content: 'duplicate'),
            _encodeChunkedMessage(id: 'unique-2', content: 'another'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<AppMessage> allMessages = <AppMessage>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              allMessages.addAll(event.messages!);
            }
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri);

      expect(allMessages.length, 3);
      expect(allMessages.map((AppMessage m) => m.id).toSet().length, 3);
    });

    test('fetchMore resumes from cursor position', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri backward1Uri = base.replace(path: '/backward1');
      final Uri backward2Uri = base.replace(path: '/backward2');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          request.response.add(
            _delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backward1Uri.toString(),
              ),
            ),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward1') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'b1-1', content: 'batch1-msg1'),
            _encodeChunkedMessage(id: 'b1-2', content: 'batch1-msg2'),
          ], nextUri: backward2Uri.toString());
          request.response.add(packed);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward2') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'b2-1', content: 'batch2-msg1'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<AppMessage> allMessages = <AppMessage>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              allMessages.addAll(event.messages!);
            }
          });
      addTearDown(subscription.cancel);

      // First fetch: only 2 messages (backward1 segment).
      await client.fetchPastComments(viewUri, maxMessages: 2);

      expect(allMessages.length, 2);
      expect(client.totalFetched, 2);
      expect(client.hasMore, isTrue);

      // Second fetch: get the remaining 1 message from backward2.
      await client.fetchMore(count: 500);

      expect(allMessages.length, 3);
      expect(client.totalFetched, 3);
      expect(client.hasMore, isFalse);
    });

    test('fetchMore throws when no session is open', () {
      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      expect(() => client.fetchMore(count: 500), throwsA(isA<StateError>()));
    });

    test('fetchMore does nothing when hasMore is false', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      server.listen((HttpRequest request) async {
        if (request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      await client.fetchPastComments(viewUri);
      expect(client.hasMore, isFalse);

      // Should return immediately without emitting events.
      final List<NdgrTimeshiftEventType> extraEvents =
          <NdgrTimeshiftEventType>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent e) {
            extraEvents.add(e.type);
          });
      addTearDown(subscription.cancel);

      await client.fetchMore(count: 500);
      expect(extraEvents, isEmpty);
    });

    test('backward segments emit immediately (not buffered)', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri backward1Uri = base.replace(path: '/backward1');
      final Uri backward2Uri = base.replace(path: '/backward2');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          request.response.add(
            _delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backward1Uri.toString(),
              ),
            ),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward1') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'seg1-1', content: 'seg1'),
          ], nextUri: backward2Uri.toString());
          request.response.add(packed);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward2') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'seg2-1', content: 'seg2'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      // Track how many progress events are emitted.
      // Each backward segment should produce its own progress event.
      int progressCount = 0;
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              progressCount += 1;
            }
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri);

      // Two backward segments = two separate progress events.
      expect(progressCount, 2);
    });

    test('maxMessages stops backward walk across segments', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri previousUri = base.replace(path: '/previous');
      final Uri backward1Uri = base.replace(path: '/backward1');
      final Uri backward2Uri = base.replace(path: '/backward2');
      int backward2FetchCount = 0;

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          final List<int> body = <int>[
            ..._delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backward1Uri.toString(),
              ),
            ),
            ..._delimit(
              _encodeChunkedEntryPrevious(previousUri: previousUri.toString()),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/previous') {
          request.response.add(
            _delimit(_encodeChunkedMessage(id: 'prev-1', content: 'prev')),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward1') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'back-1', content: 'back1'),
            _encodeChunkedMessage(id: 'back-2', content: 'back2'),
          ], nextUri: backward2Uri.toString());
          request.response.add(packed);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward2') {
          backward2FetchCount += 1;
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'back-3', content: 'back3'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<AppMessage> allMessages = <AppMessage>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              allMessages.addAll(event.messages!);
            }
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri, maxMessages: 3);

      expect(allMessages.length, 3);
      expect(backward2FetchCount, 0);
      expect(client.hasMore, isTrue);
    });

    test('stop aborts fetch in progress', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final Completer<void> releaseView = Completer<void>();
      addTearDown(() async {
        if (!releaseView.isCompleted) {
          releaseView.complete();
        }
        await server.close(force: true);
      });

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view') {
          await releaseView.future;
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      final NdgrTimeshiftClient client = NdgrTimeshiftClient(
        httpClient: HttpClient(),
      );
      addTearDown(client.dispose);

      final Future<void> fetchFuture = client.fetchPastComments(viewUri);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await client.stop();
      if (!releaseView.isCompleted) {
        releaseView.complete();
      }

      await fetchFuture.timeout(const Duration(seconds: 2));
      expect(client.isRunning, isFalse);
    });

    test('throws StateError when called while running', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final Completer<void> releaseView = Completer<void>();
      addTearDown(() async {
        if (!releaseView.isCompleted) {
          releaseView.complete();
        }
        await server.close(force: true);
      });

      server.listen((HttpRequest request) async {
        await releaseView.future;
        await request.response.close();
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final Future<void> firstFetch = client.fetchPastComments(viewUri);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await expectLater(
        () => client.fetchPastComments(viewUri),
        throwsA(isA<StateError>()),
      );

      await client.stop();
      if (!releaseView.isCompleted) {
        releaseView.complete();
      }
      await firstFetch.timeout(const Duration(seconds: 1));
    });

    test('rejects invalid maxMessages', () {
      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      expect(
        () => client.fetchPastComments(
          Uri.parse('http://localhost/view'),
          maxMessages: 0,
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('emits error event on HTTP failure', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      server.listen((HttpRequest request) async {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<NdgrTimeshiftEventType> eventTypes =
          <NdgrTimeshiftEventType>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            eventTypes.add(event.type);
          });
      addTearDown(subscription.cancel);

      await expectLater(
        client.fetchPastComments(viewUri),
        throwsA(isA<HttpException>()),
      );

      expect(eventTypes, contains(NdgrTimeshiftEventType.started));
      expect(eventTypes, contains(NdgrTimeshiftEventType.error));
    });

    test('stops at live Segment entry when collecting entries', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri previousUri = base.replace(path: '/previous');
      final Uri segmentUri = base.replace(path: '/segment');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          final List<int> body = <int>[
            ..._delimit(
              _encodeChunkedEntryPrevious(previousUri: previousUri.toString()),
            ),
            ..._delimit(
              _encodeChunkedEntrySegment(segmentUri: segmentUri.toString()),
            ),
          ];
          request.response.add(body);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/previous') {
          request.response.add(
            _delimit(_encodeChunkedMessage(id: 'prev-1', content: 'previous')),
          );
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<AppMessage> allMessages = <AppMessage>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              allMessages.addAll(event.messages!);
            }
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri);

      expect(allMessages.length, 1);
      expect(allMessages[0].content, 'previous');
    });

    test('throws StateError when server returns no ReadyForNext', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      server.listen((HttpRequest request) async {
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<NdgrTimeshiftEventType> eventTypes =
          <NdgrTimeshiftEventType>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            eventTypes.add(event.type);
          });
      addTearDown(subscription.cancel);

      await expectLater(
        client.fetchPastComments(viewUri),
        throwsA(isA<StateError>()),
      );

      expect(eventTypes, contains(NdgrTimeshiftEventType.started));
      expect(eventTypes, contains(NdgrTimeshiftEventType.error));
    });

    test('handles empty response gracefully', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      server.listen((HttpRequest request) async {
        if (request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final List<NdgrTimeshiftEventType> eventTypes =
          <NdgrTimeshiftEventType>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            eventTypes.add(event.type);
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri);

      expect(eventTypes, contains(NdgrTimeshiftEventType.started));
      expect(eventTypes, contains(NdgrTimeshiftEventType.completed));
      expect(client.hasMore, isFalse);
    });

    test('resetSession clears cursor state', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri backwardUri = base.replace(path: '/backward');

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          request.response.add(
            _delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backwardUri.toString(),
              ),
            ),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'msg-1', content: 'message'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      await client.fetchPastComments(viewUri);
      expect(client.totalFetched, 1);
      expect(client.isSessionOpen, isTrue);

      client.resetSession();
      expect(client.totalFetched, 0);
      expect(client.isSessionOpen, isFalse);
      expect(client.hasMore, isFalse);
    });

    test('resetSession throws when fetch is in progress', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final Completer<void> releaseView = Completer<void>();
      addTearDown(() async {
        if (!releaseView.isCompleted) {
          releaseView.complete();
        }
        await server.close(force: true);
      });

      server.listen((HttpRequest request) async {
        await releaseView.future;
        await request.response.close();
      });

      final Uri viewUri = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
        path: '/view',
      );

      final NdgrTimeshiftClient client = NdgrTimeshiftClient();
      addTearDown(client.dispose);

      final Future<void> fetchFuture = client.fetchPastComments(viewUri);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(() => client.resetSession(), throwsA(isA<StateError>()));

      await client.stop();
      if (!releaseView.isCompleted) {
        releaseView.complete();
      }
      await fetchFuture.timeout(const Duration(seconds: 1));
    });

    test('hardLimit stops fetching and sets hasMore to false', () async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() async {
        await server.close(force: true);
      });

      final Uri base = Uri(
        scheme: 'http',
        host: server.address.host,
        port: server.port,
      );

      final Uri viewUri = base.replace(path: '/view');
      final Uri backward1Uri = base.replace(path: '/backward1');
      final Uri backward2Uri = base.replace(path: '/backward2');
      int backward2FetchCount = 0;

      server.listen((HttpRequest request) async {
        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == 'now') {
          request.response.add(
            _delimit(_encodeChunkedEntryNext(at: 1700000000)),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/view' &&
            request.uri.queryParameters['at'] == '1700000000') {
          request.response.add(
            _delimit(
              _encodeChunkedEntryBackward(
                backwardSegmentUri: backward1Uri.toString(),
              ),
            ),
          );
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward1') {
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'b1-1', content: 'msg1'),
            _encodeChunkedMessage(id: 'b1-2', content: 'msg2'),
          ], nextUri: backward2Uri.toString());
          request.response.add(packed);
          await request.response.close();
          return;
        }

        if (request.uri.path == '/backward2') {
          backward2FetchCount += 1;
          final List<int> packed = _encodePackedSegment(<List<int>>[
            _encodeChunkedMessage(id: 'b2-1', content: 'msg3'),
          ]);
          request.response.add(packed);
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      // hardLimit=2: first backward segment has 2 messages, should stop there.
      final NdgrTimeshiftClient client = NdgrTimeshiftClient(hardLimit: 2);
      addTearDown(client.dispose);

      final List<AppMessage> allMessages = <AppMessage>[];
      final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
          .listen((NdgrTimeshiftEvent event) {
            if (event.type == NdgrTimeshiftEventType.progress) {
              allMessages.addAll(event.messages!);
            }
          });
      addTearDown(subscription.cancel);

      await client.fetchPastComments(viewUri, maxMessages: 5000);

      expect(allMessages.length, 2);
      expect(client.hasMore, isFalse);
      expect(client.totalFetched, 2);
      expect(backward2FetchCount, 0);

      // fetchMore should do nothing after hardLimit reached.
      await client.fetchMore(count: 500);
      expect(allMessages.length, 2);
    });

    // The next tests interrupt the first read of one segment, then
    // continue. Every comment must arrive exactly once.
    for (final String segment in <String>['previous1', 'backward1']) {
      test('reads $segment again after an HTTP error', () async {
        final _InterruptedProgram program = await _InterruptedProgram.start(
          interruptedPath: '/$segment',
          interrupt: (HttpRequest request, List<int> firstComment) async {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            await request.response.close();
          },
        );
        final NdgrTimeshiftClient client = NdgrTimeshiftClient();
        addTearDown(client.dispose);
        final List<NdgrTimeshiftEvent> progress = _recordProgress(client);

        await expectLater(
          client.fetchPastComments(program.viewUri),
          throwsA(isA<HttpException>()),
        );
        expect(client.hasMore, isTrue);

        await client.fetchMore(count: 500);

        _expectAllCommentsOnce(client, progress);
      });
    }

    test('reads a previous segment again after a lost connection', () async {
      final _InterruptedProgram program = await _InterruptedProgram.start(
        interruptedPath: '/previous1',
        interrupt: (HttpRequest request, List<int> firstComment) async {
          final Socket socket = await _sendAndKeepOpen(request, firstComment);
          await socket.close();
        },
      );
      int readCount = 0;
      final NdgrTimeshiftClient client = NdgrTimeshiftClient(
        // Called once for each comment that is read.
        now: () {
          readCount += 1;
          return DateTime.utc(2026);
        },
      );
      addTearDown(client.dispose);
      final List<NdgrTimeshiftEvent> progress = _recordProgress(client);

      await expectLater(
        client.fetchPastComments(program.viewUri),
        throwsA(isA<HttpException>()),
      );
      expect(readCount, 1, reason: 'one comment was read before the failure');
      expect(progress, isEmpty);
      expect(client.totalFetched, 0);
      expect(client.hasMore, isTrue);

      await client.fetchMore(count: 500);

      _expectAllCommentsOnce(client, progress);
    });

    // Without a length, a response cut off by stop() ends like a complete
    // one, so only the client knows that the rest is missing.
    for (final bool isChunked in <bool>[true, false]) {
      test('reads a previous segment again after a stop halfway '
          '(chunked: $isChunked)', () async {
        final _InterruptedProgram program = await _InterruptedProgram.start(
          interruptedPath: '/previous1',
          interrupt: (HttpRequest request, List<int> firstComment) =>
              _sendAndKeepOpen(request, firstComment, isChunked: isChunked),
        );
        int readCount = 0;
        final Completer<void> firstRead = Completer<void>();
        final NdgrTimeshiftClient client = NdgrTimeshiftClient(
          // Called once for each comment that is read.
          now: () {
            readCount += 1;
            if (!firstRead.isCompleted) {
              firstRead.complete();
            }
            return DateTime.utc(2026);
          },
        );
        addTearDown(client.dispose);
        final List<NdgrTimeshiftEvent> progress = _recordProgress(client);

        final Future<void> fetch = client.fetchPastComments(program.viewUri);
        await firstRead.future;
        await client.stop();
        await fetch.timeout(const Duration(seconds: 2));
        expect(readCount, 1, reason: 'stopped after one comment');
        expect(client.hasMore, isTrue);

        await client.fetchMore(count: 500);

        _expectAllCommentsOnce(client, progress);
      });

      test('reads a backward segment again after a stop halfway '
          '(chunked: $isChunked)', () async {
        final Completer<void> partSent = Completer<void>();
        final _InterruptedProgram program = await _InterruptedProgram.start(
          interruptedPath: '/backward1',
          interrupt: (HttpRequest request, List<int> firstComment) async {
            await _sendAndKeepOpen(request, firstComment, isChunked: isChunked);
            partSent.complete();
          },
        );
        final NdgrTimeshiftClient client = NdgrTimeshiftClient();
        addTearDown(client.dispose);
        final List<NdgrTimeshiftEvent> progress = _recordProgress(client);

        final Future<void> fetch = client.fetchPastComments(program.viewUri);
        await partSent.future;
        await client.stop();
        await fetch.timeout(const Duration(seconds: 2));
        expect(client.hasMore, isTrue);

        await client.fetchMore(count: 500);

        _expectAllCommentsOnce(client, progress);
      });
    }
  });
}

/// A finished program with two previous and two backward segments. The
/// first request for `interruptedPath` is answered by `interrupt`, which gets
/// the part of the segment that ends after its first comment. Every other
/// request gets the whole segment.
class _InterruptedProgram {
  const _InterruptedProgram._(this.viewUri);

  final Uri viewUri;

  static const Set<String> commentTexts = <String>{
    'previous1-a',
    'previous1-b',
    'previous2-a',
    'previous2-b',
    'backward1-a',
    'backward1-b',
    'backward2-a',
  };

  static Future<_InterruptedProgram> start({
    required String interruptedPath,
    required Future<void> Function(HttpRequest request, List<int> firstComment)
    interrupt,
  }) async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() async {
      await server.close(force: true);
    });

    final Uri base = Uri(
      scheme: 'http',
      host: server.address.host,
      port: server.port,
    );
    List<int> comment(String text) =>
        _encodeChunkedMessage(id: text, content: text);
    final Map<String, List<int>> segments = <String, List<int>>{
      for (final String name in <String>['previous1', 'previous2'])
        '/$name': <int>[
          ..._delimit(comment('$name-a')),
          ..._delimit(comment('$name-b')),
        ],
      '/backward1': _encodePackedSegment(<List<int>>[
        comment('backward1-a'),
        comment('backward1-b'),
      ], nextUri: base.replace(path: '/backward2').toString()),
      '/backward2': _encodePackedSegment(<List<int>>[comment('backward2-a')]),
    };
    final List<int> entries = <int>[
      ..._delimit(
        _encodeChunkedEntryBackward(
          backwardSegmentUri: base.replace(path: '/backward1').toString(),
        ),
      ),
      for (final String path in <String>['/previous1', '/previous2'])
        ..._delimit(
          _encodeChunkedEntryPrevious(
            previousUri: base.replace(path: path).toString(),
          ),
        ),
    ];

    bool interrupted = false;
    server.listen((HttpRequest request) async {
      final String path = request.uri.path;
      if (path == '/view') {
        request.response.add(
          request.uri.queryParameters['at'] == 'now'
              ? _delimit(_encodeChunkedEntryNext(at: 1700000000))
              : entries,
        );
        await request.response.close();
        return;
      }

      final List<int> body = segments[path]!;
      if (path == interruptedPath && !interrupted) {
        interrupted = true;
        final List<int> firstComment = comment('${path.substring(1)}-a');
        await interrupt(
          request,
          path.startsWith('/previous')
              ? _delimit(firstComment)
              : _encodePackedSegment(<List<int>>[firstComment]),
        );
        return;
      }
      request.response.add(body);
      await request.response.close();
    });

    return _InterruptedProgram._(base.replace(path: '/view'));
  }
}

/// Sends [bytes] as the start of a longer body, and returns the connection,
/// which stays open.
Future<Socket> _sendAndKeepOpen(
  HttpRequest request,
  List<int> bytes, {
  bool isChunked = true,
}) async {
  if (!isChunked) {
    request.response.headers.chunkedTransferEncoding = false;
    request.response.persistentConnection = false;
  }
  final Socket socket = await request.response.detachSocket();
  addTearDown(socket.destroy);
  if (isChunked) {
    socket.write('${bytes.length.toRadixString(16)}\r\n');
  }
  socket.add(bytes);
  if (isChunked) {
    socket.write('\r\n');
  }
  await socket.flush();
  return socket;
}

List<NdgrTimeshiftEvent> _recordProgress(NdgrTimeshiftClient client) {
  final List<NdgrTimeshiftEvent> progress = <NdgrTimeshiftEvent>[];
  final StreamSubscription<NdgrTimeshiftEvent> subscription = client.events
      .listen((NdgrTimeshiftEvent event) {
        if (event.type == NdgrTimeshiftEventType.progress) {
          progress.add(event);
        }
      });
  addTearDown(subscription.cancel);
  return progress;
}

void _expectAllCommentsOnce(
  NdgrTimeshiftClient client,
  List<NdgrTimeshiftEvent> progress,
) {
  final List<String?> texts = <String?>[
    for (final NdgrTimeshiftEvent event in progress)
      for (final AppMessage message in event.messages!) message.content,
  ];
  expect(texts, unorderedEquals(_InterruptedProgram.commentTexts));
  expect(progress.last.fetchedCount, texts.length);
  expect(client.totalFetched, texts.length);
  expect(client.hasMore, isFalse);
}

// --- Protobuf encoding helpers ---

List<int> _encodeChunkedEntryNext({required int at}) {
  final List<int> readyForNext = _varintField(1, at);
  return _bytesField(4, readyForNext);
}

List<int> _encodeChunkedEntryBackward({required String backwardSegmentUri}) {
  final List<int> next = _stringField(1, backwardSegmentUri);
  final List<int> backward = _bytesField(2, next);
  return _bytesField(2, backward);
}

List<int> _encodeChunkedEntrySegment({required String segmentUri}) {
  final List<int> segment = _stringField(3, segmentUri);
  return _bytesField(1, segment);
}

List<int> _encodeChunkedEntryPrevious({required String previousUri}) {
  final List<int> previous = _stringField(3, previousUri);
  return _bytesField(3, previous);
}

List<int> _encodeChunkedMessage({
  required String id,
  required String content,
  int seconds = 1700000000,
}) {
  final List<int> timestamp = <int>[
    ..._varintField(1, seconds),
    ..._varintField(2, 0),
  ];

  final List<int> meta = <int>[
    ..._stringField(1, id),
    ..._bytesField(2, timestamp),
  ];

  final List<int> chat = _stringField(1, content);
  final List<int> nicoliveMessage = _bytesField(1, chat);

  return <int>[..._bytesField(1, meta), ..._bytesField(2, nicoliveMessage)];
}

List<int> _encodePackedSegment(List<List<int>> messages, {String? nextUri}) {
  final List<int> bytes = <int>[];

  for (final List<int> message in messages) {
    bytes.addAll(_bytesField(1, message));
  }

  if (nextUri != null) {
    bytes.addAll(_bytesField(2, _stringField(1, nextUri)));
  }

  return bytes;
}

List<int> _delimit(List<int> bytes) {
  return <int>[..._encodeVarint(bytes.length), ...bytes];
}

List<int> _varintField(int fieldNumber, int value) {
  return <int>[
    ..._encodeVarint((fieldNumber << 3) | 0),
    ..._encodeVarint(value),
  ];
}

List<int> _bytesField(int fieldNumber, List<int> bytes) {
  return <int>[
    ..._encodeVarint((fieldNumber << 3) | 2),
    ..._encodeVarint(bytes.length),
    ...bytes,
  ];
}

List<int> _stringField(int fieldNumber, String value) {
  return _bytesField(fieldNumber, utf8.encode(value));
}

List<int> _encodeVarint(int value) {
  int next = value;
  final List<int> bytes = <int>[];

  while (next >= 0x80) {
    bytes.add((next & 0x7f) | 0x80);
    next >>= 7;
  }
  bytes.add(next);

  return bytes;
}
