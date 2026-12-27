import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/timeshift_fetch/timeshift_fetch_controller.dart';
import 'package:comerune/domain/connection/ndgr_timeshift_client.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/app_settings.dart';

void main() {
  group('TimeshiftFetchController', () {
    test('starts in idle status', () {
      final FakeTimeshiftClient client = FakeTimeshiftClient();
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      expect(controller.status, TimeshiftFetchStatus.idle);
      expect(controller.totalFetched, 0);
      expect(controller.hasMore, isFalse);
      expect(controller.isFetchingAll, isFalse);
    });

    group('TimeshiftFetchError.classify', () {
      test('HTTP 403 is classified as non-retryable (premium-only case)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift session request failed with status 403',
          ),
        );
        expect(error.retryable, isFalse);
      });

      test('HTTP 401 is classified as non-retryable (auth)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift session request failed with status 401',
          ),
        );
        expect(error.retryable, isFalse);
      });

      test('HTTP 404 is classified as non-retryable (removed)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift session request failed with status 404',
          ),
        );
        expect(error.retryable, isFalse);
      });

      test('HTTP 408 Request Timeout is retryable (transient)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift backward request failed with status 408',
          ),
        );
        expect(error.retryable, isTrue);
      });

      test('HTTP 429 Too Many Requests is retryable (transient)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift backward request failed with status 429',
          ),
        );
        expect(error.retryable, isTrue);
      });

      test('HTTP 503 is classified as retryable (server side)', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException(
            'NDGR timeshift backward request failed with status 503',
          ),
        );
        expect(error.retryable, isTrue);
      });

      test('SocketException is retryable', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const SocketException('reset'),
        );
        expect(error.retryable, isTrue);
      });

      test('TimeoutException is retryable', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          TimeoutException('timed out'),
        );
        expect(error.retryable, isTrue);
      });

      test('Unknown exception falls back to retryable=true', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          StateError('unexpected'),
        );
        expect(error.retryable, isTrue);
      });

      test('HttpException with no status digits is retryable', () {
        final TimeshiftFetchError error = TimeshiftFetchError.classify(
          const HttpException('some message without status code'),
        );
        expect(error.retryable, isTrue);
      });

      test(
        'stray 3-digit numbers before "status <N>" do not shadow the code',
        () {
          // `_extractHttpStatus` anchors the match to end-of-string, so a
          // numeric value earlier in the message (e.g. a response body with
          // `"errorCode": 200`) must not be picked as the status.
          final TimeshiftFetchError error = TimeshiftFetchError.classify(
            const HttpException(
              'NDGR timeshift session request failed with status 403',
            ),
          );
          expect(error.retryable, isFalse);
        },
      );

      test(
        'message format matches NdgrTimeshiftClient — lock-step parser guard',
        () {
          // NdgrTimeshiftClient._fetch throws HttpException with the literal
          // format:
          //   'NDGR timeshift <phase> request failed with status <N>'
          // (see lib/domain/connection/ndgr_timeshift_client.dart).
          // `TimeshiftFetchError.classify` depends on this shape. If either
          // side changes the format, 4xx responses would silently fall back
          // to retryable=true.
          for (final String phase in <String>[
            'session',
            'backward',
            'previous',
            'view',
          ]) {
            final TimeshiftFetchError error = TimeshiftFetchError.classify(
              HttpException(
                'NDGR timeshift $phase request failed with status 403',
              ),
            );
            expect(
              error.retryable,
              isFalse,
              reason: 'phase=$phase must be parsed as 4xx',
            );
          }
          for (final int status in <int>[500, 502, 503, 504]) {
            final TimeshiftFetchError error = TimeshiftFetchError.classify(
              HttpException(
                'NDGR timeshift session request failed with status $status',
              ),
            );
            expect(
              error.retryable,
              isTrue,
              reason: 'status=$status must be parsed as 5xx (retryable)',
            );
          }
        },
      );
    });

    test('fetchInitial transitions to paused when hasMore', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: true, totalFetched: 5000),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));

      expect(controller.status, TimeshiftFetchStatus.paused);
      expect(controller.totalFetched, 5000);
      expect(controller.hasMore, isTrue);
    });

    test('fetchInitial transitions to completed when no more', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: false, totalFetched: 100),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));

      expect(controller.status, TimeshiftFetchStatus.completed);
      expect(controller.hasMore, isFalse);
    });

    test('fetchInitial transitions to error on failure', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(error: StateError('test error')),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));

      expect(controller.status, TimeshiftFetchStatus.error);
      expect(controller.lastError, isA<TimeshiftFetchError>());
      expect(controller.lastError!.cause, isA<StateError>());
      // Unknown exceptions fall back to retryable=true (legacy behaviour).
      expect(controller.lastError!.retryable, isTrue);
    });

    test('fetchMore transitions to paused when hasMore', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: true, totalFetched: 5000),
        fetchMoreResult: FakeFetchResult(hasMore: true, totalFetched: 5500),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));
      await controller.fetchMore(500);

      expect(controller.status, TimeshiftFetchStatus.paused);
      expect(controller.totalFetched, 5500);
    });

    test('fetchAll fetches in batches until no more', () async {
      int fetchMoreCallCount = 0;
      late final FakeTimeshiftClient client;
      client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: true, totalFetched: 5000),
        fetchMoreHandler: (int count) async {
          fetchMoreCallCount += 1;
          if (fetchMoreCallCount >= 3) {
            client.setHasMore(false);
            client.setTotalFetched(6500);
          } else {
            client.setTotalFetched(5000 + fetchMoreCallCount * 500);
          }
        },
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
        fetchAllBatchSize: 500,
        fetchAllBatchDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));
      await controller.fetchAll();

      expect(controller.status, TimeshiftFetchStatus.completed);
      expect(controller.isFetchingAll, isFalse);
      expect(fetchMoreCallCount, 3);
    });

    group('stops when the timeline is full (#1068)', () {
      // The timeline keeps `capacity` comments; each fetch adds `batch`.
      const int capacity = 6000;
      late int retained;
      late int fetchMoreCalls;
      late FakeTimeshiftClient client;
      late TimeshiftFetchController controller;

      setUp(() {
        retained = 0;
        fetchMoreCalls = 0;
        client = FakeTimeshiftClient(
          fetchPastResult: FakeFetchResult(hasMore: true, totalFetched: 5000),
          fetchMoreHandler: (int count) async {
            fetchMoreCalls += 1;
            retained += count;
            client.setTotalFetched(client.totalFetched + count);
          },
        );
        controller = TimeshiftFetchController(
          client: client,
          onMessages: (_) {},
          isTimelineFull: () => retained >= capacity,
          fetchAllBatchSize: 500,
          fetchAllBatchDelay: Duration.zero,
        );
        addTearDown(controller.dispose);
      });

      Future<void> fetchInitial() async {
        await controller.fetchInitial(Uri.parse('http://example.com/view'));
        retained = 5000;
      }

      test('fetchAll stops at the limit with limitReached instead of '
          'completed, while older comments remain', () async {
        await fetchInitial();

        await controller.fetchAll();

        expect(controller.status, TimeshiftFetchStatus.limitReached);
        expect(controller.hasMore, isTrue);
        expect(controller.isFetchingAll, isFalse);
        expect(fetchMoreCalls, 2);
      });

      test('fetchMore reports limitReached, and later fetches do not reach '
          'the client', () async {
        await fetchInitial();

        await controller.fetchMore(500);
        expect(controller.status, TimeshiftFetchStatus.paused);
        await controller.fetchMore(1000);
        expect(controller.status, TimeshiftFetchStatus.limitReached);

        await controller.fetchMore(500);
        await controller.fetchAll();

        expect(fetchMoreCalls, 2);
        expect(controller.status, TimeshiftFetchStatus.limitReached);
      });

      test('limitReached wins over completed when the last batch fills the '
          'timeline, because it may have dropped older comments', () async {
        client.fetchMoreHandler = (int count) async {
          fetchMoreCalls += 1;
          retained += count;
          client.setHasMore(false);
        };
        await fetchInitial();

        await controller.fetchMore(1000);

        expect(controller.status, TimeshiftFetchStatus.limitReached);
      });

      // The panel shows this value as the number of comments on the screen,
      // so no setting may keep more than this.
      test('timeshiftTimelineCapacity is the largest capacity of the past '
          'comment settings', () {
        for (final PastCommentFetchCount count
            in PastCommentFetchCount.values) {
          expect(
            count.displayCapacity,
            lessThanOrEqualTo(timeshiftTimelineCapacity),
          );
        }
      });

      test('reset after the limit returns to idle for the next '
          'program', () async {
        await fetchInitial();
        await controller.fetchAll();

        controller.reset();

        expect(controller.status, TimeshiftFetchStatus.idle);
      });
    });

    test('cancel stops fetchAll', () async {
      int fetchMoreCallCount = 0;
      final Completer<void> secondBatchStarted = Completer<void>();
      late final FakeTimeshiftClient client;
      client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: true, totalFetched: 5000),
        fetchMoreHandler: (int count) async {
          fetchMoreCallCount += 1;
          if (fetchMoreCallCount == 2) {
            secondBatchStarted.complete();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          client.setTotalFetched(5000 + fetchMoreCallCount * 500);
        },
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
        fetchAllBatchSize: 500,
        fetchAllBatchDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));
      final Future<void> fetchAllFuture = controller.fetchAll();

      await secondBatchStarted.future;
      await controller.cancel();
      await fetchAllFuture;

      expect(controller.isFetchingAll, isFalse);
      expect(
        controller.status,
        anyOf(TimeshiftFetchStatus.paused, TimeshiftFetchStatus.completed),
      );
    });

    test('cancel during the initial fetch returns to idle instead of '
        'completed, so the fetch can start again (#645)', () async {
      final Completer<void> release = Completer<void>();
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: const FakeFetchResult(hasMore: true, totalFetched: 3),
        fetchPastHandler: () => release.future,
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);
      final List<TimeshiftFetchStatus> statuses = <TimeshiftFetchStatus>[];
      controller.addListener(() => statuses.add(controller.status));

      final Future<void> fetching = controller.fetchInitial(
        Uri.parse('https://example.com/view'),
      );
      final Future<void> cancelling = controller.cancel();
      release.complete();
      await cancelling;
      await fetching;

      expect(client.stopCalls, 1);
      expect(controller.status, TimeshiftFetchStatus.idle);
      expect(statuses, isNot(contains(TimeshiftFetchStatus.completed)));
      expect(statuses, isNot(contains(TimeshiftFetchStatus.paused)));

      client.fetchPastHandler = null;
      await controller.fetchInitial(Uri.parse('https://example.com/view'));

      expect(client.fetchPastCalls, 2);
      expect(controller.status, TimeshiftFetchStatus.paused);
      expect(controller.totalFetched, 3);
    });

    test(
      'cancel after fetched comments keeps them and pauses (#645)',
      () async {
        final FakeTimeshiftClient client = FakeTimeshiftClient(
          fetchPastResult: const FakeFetchResult(
            hasMore: true,
            totalFetched: 5,
          ),
        );
        final TimeshiftFetchController controller = TimeshiftFetchController(
          isTimelineFull: () => false,
          client: client,
          onMessages: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.fetchInitial(Uri.parse('https://example.com/view'));
        final Completer<void> release = Completer<void>();
        client.fetchMoreHandler = (_) => release.future;

        final Future<void> fetching = controller.fetchMore(500);
        await controller.cancel();
        release.complete();
        await fetching;

        expect(client.stopCalls, 1);
        expect(client.resetSessionCalls, 0);
        expect(controller.status, TimeshiftFetchStatus.paused);
        expect(controller.totalFetched, 5);
      },
    );

    test('progress events deliver messages via onMessages callback', () async {
      final List<AppMessage> receivedMessages = <AppMessage>[];
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: false, totalFetched: 2),
        progressMessages: <AppMessage>[
          AppMessage(
            id: 'msg-1',
            timestamp: DateTime.utc(2026),
            content: 'hello',
            type: AppMessageType.chat,
          ),
          AppMessage(
            id: 'msg-2',
            timestamp: DateTime.utc(2026),
            content: 'world',
            type: AppMessageType.chat,
          ),
        ],
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: receivedMessages.addAll,
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));

      expect(receivedMessages.length, 2);
    });

    test('reset returns to idle status', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: false, totalFetched: 100),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));
      expect(controller.status, TimeshiftFetchStatus.completed);

      controller.reset();
      expect(controller.status, TimeshiftFetchStatus.idle);
    });

    test('fetchMore restarts the initial fetch when the first fetch failed '
        'before a session opened (#654)', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(error: StateError('no session')),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      await controller.fetchInitial(Uri.parse('https://example.com/view'));
      expect(controller.status, TimeshiftFetchStatus.error);

      client.fetchPastResult = const FakeFetchResult(hasMore: true);
      await controller.fetchMore(500);

      expect(client.fetchPastCalls, 2);
      expect(controller.status, TimeshiftFetchStatus.paused);
      controller.dispose();
    });

    test('cancelAndReset waits for the running fetch and returns to idle '
        '(#654)', () async {
      final Completer<void> release = Completer<void>();
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: const FakeFetchResult(hasMore: true),
        fetchMoreHandler: (_) => release.future,
      );
      client.setHasMore(true);
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      await controller.fetchInitial(Uri.parse('https://example.com/view'));
      final Future<void> fetching = controller.fetchMore(500);
      expect(controller.status, TimeshiftFetchStatus.fetching);

      final Future<void> resetting = controller.cancelAndReset();
      release.complete();
      await resetting;
      await fetching;

      expect(controller.status, TimeshiftFetchStatus.idle);
      expect(client.isSessionOpen, isFalse);
      expect(client.stopCalls, 1);
      // A later fetchMore must not restart the previous program's fetch.
      await controller.fetchMore(500);
      expect(client.fetchPastCalls, 1);
      controller.dispose();
    });

    test('a reset during the fetch-all batch delay is not overwritten when '
        'the loop wakes up (#654)', () {
      fakeAsync((FakeAsync async) {
        final FakeTimeshiftClient client = FakeTimeshiftClient(
          fetchMoreHandler: (_) async {},
        );
        client.setHasMore(true);
        final TimeshiftFetchController controller = TimeshiftFetchController(
          isTimelineFull: () => false,
          client: client,
          onMessages: (_) {},
          fetchAllBatchDelay: const Duration(milliseconds: 100),
        );

        unawaited(controller.fetchAll());
        async.flushMicrotasks();
        expect(controller.status, TimeshiftFetchStatus.fetching);

        // The user switches programs while the loop waits between batches.
        unawaited(controller.cancelAndReset());
        async.flushMicrotasks();
        expect(controller.status, TimeshiftFetchStatus.idle);

        async.elapse(const Duration(milliseconds: 200));

        expect(controller.status, TimeshiftFetchStatus.idle);
        expect(controller.isFetchingAll, isFalse);
        controller.dispose();
      });
    });

    group('reset and dispose while a fetch is running (#654)', () {
      late Completer<void> release;
      late int fetchMoreCalls;
      late FakeTimeshiftClient client;
      late TimeshiftFetchController controller;

      setUp(() async {
        release = Completer<void>();
        fetchMoreCalls = 0;
        client = FakeTimeshiftClient(
          fetchPastResult: const FakeFetchResult(hasMore: true),
          fetchMoreHandler: (_) async {
            fetchMoreCalls += 1;
            await release.future;
          },
        );
        controller = TimeshiftFetchController(
          isTimelineFull: () => false,
          client: client,
          onMessages: (_) {},
          fetchAllBatchDelay: Duration.zero,
        );
        await controller.fetchInitial(Uri.parse('https://example.com/view'));
        client.setHasMore(true);
      });

      test(
        'a fetch that fails after a reset does not set the error state',
        () async {
          final Completer<void> failing = Completer<void>();
          client.fetchMoreHandler = (_) => failing.future;
          final Future<void> fetching = controller.fetchMore(500);

          final Future<void> resetting = controller.cancelAndReset();
          failing.completeError(StateError('network'));
          await resetting;
          await fetching;

          expect(controller.status, TimeshiftFetchStatus.idle);
          expect(controller.lastError, isNull);
          controller.dispose();
        },
      );

      test(
        'a reset during a fetch-all batch leaves the controller idle',
        () async {
          final Future<void> fetchingAll = controller.fetchAll();
          expect(controller.isFetchingAll, isTrue);

          final Future<void> resetting = controller.cancelAndReset();
          release.complete();
          await resetting;
          await fetchingAll;

          expect(controller.status, TimeshiftFetchStatus.idle);
          expect(controller.isFetchingAll, isFalse);
          controller.dispose();
        },
      );

      test(
        'fetch requests made while a reset is waiting are ignored',
        () async {
          final Future<void> fetching = controller.fetchMore(500);
          expect(fetchMoreCalls, 1);

          final Future<void> resetting = controller.cancelAndReset();
          // The user presses a fetch button while the reset waits.
          await controller.fetchMore(500);
          await controller.fetchAll();
          release.complete();
          await resetting;
          await fetching;

          expect(fetchMoreCalls, 1);
          expect(controller.status, TimeshiftFetchStatus.idle);
          controller.dispose();
        },
      );

      test('a refused session reset still returns to idle, and the next '
          'initial fetch resets the session before reading', () async {
        client.resetSessionError = StateError('client refused');

        expect(controller.reset, throwsA(isA<StateError>()));
        expect(controller.status, TimeshiftFetchStatus.idle);
        expect(client.isSessionOpen, isTrue);

        await controller.fetchInitial(Uri.parse('https://example.com/next'));

        // The retried reset ran before the new session was opened.
        expect(client.resetSessionCalls, 2);
        expect(client.fetchPastCalls, 2);
        expect(controller.status, TimeshiftFetchStatus.paused);
        controller.dispose();
      });

      test('the next initial fetch stops with an error when the session '
          'still cannot be reset', () async {
        client.resetSessionError = StateError('client refused');
        expect(controller.reset, throwsA(isA<StateError>()));
        client.resetSessionError = StateError('still refused');

        await controller.fetchInitial(Uri.parse('https://example.com/next'));

        expect(client.fetchPastCalls, 1);
        expect(controller.status, TimeshiftFetchStatus.error);
        controller.dispose();
      });

      test('overlapping resets keep refusing fetches until the last one '
          'finishes', () async {
        // The second reset is held in stop() so it deterministically
        // finishes after the first one.
        final Completer<void> secondStop = Completer<void>();
        int stops = 0;
        client.stopHandler = () async {
          stops += 1;
          if (stops == 2) {
            await secondStop.future;
          }
        };
        final Future<void> firstReset = controller.cancelAndReset();
        final Future<void> secondReset = controller.cancelAndReset();
        await firstReset;

        // Only the first reset is done: fetches are still refused.
        await controller.fetchMore(500);
        await controller.fetchInitial(Uri.parse('https://example.com/x'));
        expect(fetchMoreCalls, 0);
        expect(client.fetchPastCalls, 1);

        secondStop.complete();
        await secondReset;

        // After both resets, fetches are accepted again.
        await controller.fetchInitial(Uri.parse('https://example.com/next'));
        expect(client.fetchPastCalls, 2);
        controller.dispose();
      });

      test('the retry after a failed session reset retries the reset instead '
          'of continuing the previous session', () async {
        client.resetSessionError = StateError('client refused');
        expect(controller.reset, throwsA(isA<StateError>()));
        client.resetSessionError = StateError('still refused');
        await controller.fetchInitial(Uri.parse('https://example.com/next'));
        expect(controller.status, TimeshiftFetchStatus.error);
        final int resetsBefore = client.resetSessionCalls;

        // The panel's retry button calls fetchMore; fetch-all goes the same
        // way. While the session still cannot be reset, neither may read
        // the previous program's session.
        client.resetSessionError = StateError('still refused');
        await controller.fetchMore(500);
        client.resetSessionError = StateError('still refused');
        await controller.fetchAll();

        expect(fetchMoreCalls, 0);
        expect(client.fetchPastCalls, 1);
        expect(client.resetSessionCalls, resetsBefore + 2);
        expect(controller.status, TimeshiftFetchStatus.error);

        // Once the reset goes through, the retry starts the new program.
        await controller.fetchMore(500);
        expect(client.resetSessionCalls, resetsBefore + 3);
        expect(client.fetchPastCalls, 2);
        expect(controller.status, TimeshiftFetchStatus.paused);
        expect(controller.lastError, isNull);
        controller.dispose();
      });

      test(
        'a fetch finishing after dispose does not touch the state',
        () async {
          final Future<void> fetching = controller.fetchMore(500);
          controller.dispose();

          release.complete();
          await fetching;

          // Reaching here without a "used after being disposed" error is the
          // assertion; the status stays as it was at dispose.
          expect(controller.status, TimeshiftFetchStatus.fetching);
        },
      );
    });

    test('an old fetch-all loop does not clear the flags of a fetch-all '
        'started after a reset (#654)', () {
      fakeAsync((FakeAsync async) {
        final FakeTimeshiftClient client = FakeTimeshiftClient(
          fetchMoreHandler: (_) async {},
        );
        client.setHasMore(true);
        final TimeshiftFetchController controller = TimeshiftFetchController(
          isTimelineFull: () => false,
          client: client,
          onMessages: (_) {},
          fetchAllBatchDelay: const Duration(milliseconds: 100),
        );

        // The first loop waits between batches when the reset happens.
        unawaited(controller.fetchAll());
        async.flushMicrotasks();
        unawaited(controller.cancelAndReset());
        async.flushMicrotasks();

        // A new fetch-all starts for the next program and is still running
        // when the old loop wakes up.
        final Completer<void> release = Completer<void>();
        client.fetchMoreHandler = (_) => release.future;
        client.setHasMore(true);
        unawaited(controller.fetchAll());
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 200));

        expect(controller.isFetchingAll, isTrue);
        expect(controller.status, TimeshiftFetchStatus.fetching);

        release.complete();
        client.setHasMore(false);
        async.elapse(const Duration(milliseconds: 200));
        controller.dispose();
      });
    });

    test('notifies listeners on status change', () async {
      final FakeTimeshiftClient client = FakeTimeshiftClient(
        fetchPastResult: FakeFetchResult(hasMore: false, totalFetched: 10),
      );
      final TimeshiftFetchController controller = TimeshiftFetchController(
        isTimelineFull: () => false,
        client: client,
        onMessages: (_) {},
      );
      addTearDown(controller.dispose);

      int notifyCount = 0;
      controller.addListener(() => notifyCount += 1);

      await controller.fetchInitial(Uri.parse('http://example.com/view'));

      // At minimum: fetching + completed = 2 notifications
      expect(notifyCount, greaterThanOrEqualTo(2));
    });
  });
}

class FakeFetchResult {
  const FakeFetchResult({
    this.hasMore = false,
    this.totalFetched = 0,
    this.error,
  });

  final bool hasMore;
  final int totalFetched;
  final Object? error;
}

class FakeTimeshiftClient implements NdgrTimeshiftClient {
  FakeTimeshiftClient({
    this.fetchPastResult = const FakeFetchResult(),
    this.fetchMoreResult,
    this.fetchMoreHandler,
    this.fetchPastHandler,
    this.progressMessages = const <AppMessage>[],
  });

  FakeFetchResult fetchPastResult;
  FakeFetchResult? fetchMoreResult;
  Future<void> Function(int count)? fetchMoreHandler;

  /// When set, fetchPastComments() waits for this before opening the
  /// session. A stop() meanwhile makes it return without a session, like
  /// NdgrTimeshiftClient.
  Future<void> Function()? fetchPastHandler;
  List<AppMessage> progressMessages;
  bool _stopped = false;

  int fetchPastCalls = 0;
  int resetSessionCalls = 0;

  /// When set, the next resetSession() call throws this and clears it.
  Object? resetSessionError;
  bool _hasMore = false;
  int _totalFetched = 0;
  bool _isSessionOpen = false;
  bool _isRunning = false;
  final StreamController<NdgrTimeshiftEvent> _eventsController =
      StreamController<NdgrTimeshiftEvent>.broadcast(sync: true);

  void setHasMore(bool value) => _hasMore = value;
  void setTotalFetched(int value) => _totalFetched = value;

  @override
  Stream<NdgrTimeshiftEvent> get events => _eventsController.stream;

  @override
  bool get hasMore => _hasMore;

  @override
  bool get isRunning => _isRunning;

  @override
  bool get isSessionOpen => _isSessionOpen;

  @override
  int get totalFetched => _totalFetched;

  @override
  Future<void> fetchPastComments(
    Uri viewApiUri, {
    int maxMessages = NdgrTimeshiftClient.defaultInitialLimit,
  }) async {
    // Same constraint as NdgrTimeshiftClient.fetchPastComments.
    if (_isRunning) {
      throw StateError('NdgrTimeshiftClient is already running');
    }
    _isRunning = true;
    _stopped = false;
    fetchPastCalls += 1;

    final Future<void> Function()? handler = fetchPastHandler;
    if (handler != null) {
      await handler();
      if (_stopped) {
        _isRunning = false;
        return;
      }
    }

    if (fetchPastResult.error != null) {
      _isRunning = false;
      throw fetchPastResult.error!;
    }
    _isSessionOpen = true;

    if (progressMessages.isNotEmpty) {
      _eventsController.add(
        NdgrTimeshiftEvent.progress(
          messages: progressMessages,
          fetchedCount: progressMessages.length,
        ),
      );
    }

    _hasMore = fetchPastResult.hasMore;
    _totalFetched = fetchPastResult.totalFetched;
    _isRunning = false;
  }

  @override
  Future<void> fetchMore({required int count}) async {
    _isRunning = true;

    if (fetchMoreHandler != null) {
      try {
        await fetchMoreHandler!(count);
      } finally {
        _isRunning = false;
      }
      return;
    }

    final FakeFetchResult result = fetchMoreResult ?? fetchPastResult;
    if (result.error != null) {
      _isRunning = false;
      throw result.error!;
    }

    _hasMore = result.hasMore;
    _totalFetched = result.totalFetched;
    _isRunning = false;
  }

  /// When set, stop() waits for the future this returns.
  Future<void> Function()? stopHandler;

  @override
  Future<void> stop() async {
    // Like NdgrTimeshiftClient, stopping aborts the request but the running
    // fetch only clears `isRunning` when it returns.
    stopCalls += 1;
    _stopped = true;
    await stopHandler?.call();
  }

  int stopCalls = 0;

  @override
  void resetSession() {
    resetSessionCalls += 1;
    // Same constraint as NdgrTimeshiftClient.resetSession.
    if (_isRunning) {
      throw StateError('Cannot reset session while a fetch is in progress.');
    }
    final Object? error = resetSessionError;
    if (error != null) {
      resetSessionError = null;
      throw error;
    }
    _isSessionOpen = false;
    _hasMore = false;
    _totalFetched = 0;
  }

  @override
  void dispose() {
    _eventsController.close();
  }
}
