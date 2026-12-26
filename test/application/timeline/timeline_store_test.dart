import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/timeline/timeline_store.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/app_settings.dart';

AppMessage _message(int index) {
  return AppMessage(
    id: 'id-$index',
    timestamp: DateTime.parse(
      '2026-03-22T00:00:00Z',
    ).add(Duration(seconds: index)),
    userId: 'user-$index',
    content: 'content-$index',
    type: AppMessageType.chat,
  );
}

void main() {
  test('default capacity is 100', () {
    final TimelineStore store = TimelineStore();

    expect(store.capacity, 100);
  });

  test('adds messages and keeps ascending order', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    store.add(_message(1));
    store.add(_message(2));
    store.add(_message(3));

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-1',
      'id-2',
      'id-3',
    ]);
  });

  test('drops oldest message when capacity is exceeded', () {
    final TimelineStore store = TimelineStore(capacity: 2);
    store.add(_message(1));
    store.add(_message(2));
    store.add(_message(3));

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-2',
      'id-3',
    ]);
  });

  test('addAll keeps only unique ids from incoming batch', () {
    final TimelineStore store = TimelineStore(capacity: 10);

    store.addAll(<AppMessage>[
      _message(1),
      _message(2),
      _message(1),
      _message(3),
    ]);

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-1',
      'id-2',
      'id-3',
    ]);
  });

  test('addAll notifies listeners once when state changes', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    int notifyCount = 0;
    store.addListener(() {
      notifyCount += 1;
    });

    store.addAll(<AppMessage>[_message(1), _message(2), _message(3)]);
    expect(notifyCount, 1);

    store.addAll(<AppMessage>[_message(1), _message(2)]);
    expect(notifyCount, 1);
  });

  test('addAll trims oldest messages when capacity is exceeded', () {
    final TimelineStore store = TimelineStore(capacity: 2);

    store.addAll(<AppMessage>[_message(1), _message(2), _message(3)]);

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-2',
      'id-3',
    ]);
  });

  test('does not add duplicate id', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    final AppMessage original = _message(1);
    final AppMessage duplicateWithDifferentBody = AppMessage(
      id: original.id,
      timestamp: original.timestamp.add(const Duration(seconds: 1)),
      userId: 'another-user',
      content: 'another-content',
      type: AppMessageType.operator,
    );

    store.add(original);
    store.add(duplicateWithDifferentBody);

    expect(store.messages.length, 1);
    expect(store.messages.first.content, 'content-1');
  });

  test('allows re-adding same id after older one is evicted by overflow', () {
    final TimelineStore store = TimelineStore(capacity: 2);
    final AppMessage first = _message(1);

    store.add(first);
    store.add(_message(2));
    store.add(_message(3));

    // id-1 was evicted, so adding it again is treated as a new message.
    // Because sorted insertion places it before id-2 and id-3, it gets
    // immediately trimmed again (oldest by timestamp).
    store.add(first);

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-2',
      'id-3',
    ]);
  });

  group('add return value (Issue #1034)', () {
    test('returns true when a new message is accepted', () {
      final TimelineStore store = TimelineStore(capacity: 10);

      expect(store.add(_message(1)), isTrue);
      expect(store.messages.length, 1);
    });

    test('returns false for a duplicate id re-delivered on reconnect', () {
      final TimelineStore store = TimelineStore(capacity: 10);
      store.add(_message(1));

      expect(store.add(_message(1)), isFalse);
      expect(store.messages.length, 1);
    });

    test('returns false when the message is evicted immediately', () {
      final TimelineStore store = TimelineStore(capacity: 2);
      final AppMessage first = _message(1);
      store.add(first);
      store.add(_message(2));
      store.add(_message(3));

      // id-1 is older than every held message in a full timeline, so it is
      // trimmed right after insertion and must not count as accepted.
      expect(store.add(first), isFalse);
      expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
        'id-2',
        'id-3',
      ]);
    });

    test('returns true for a newer message that pushes out the oldest', () {
      final TimelineStore store = TimelineStore(capacity: 2);
      store.add(_message(1));
      store.add(_message(2));

      expect(store.add(_message(3)), isTrue);
      expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
        'id-2',
        'id-3',
      ]);
    });
  });

  test('can add a message with null userId', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    final AppMessage message = AppMessage(
      id: 'null-user-id',
      timestamp: DateTime.parse('2026-03-22T00:00:10Z'),
      userId: null,
      content: 'system message',
      type: AppMessageType.notification,
    );

    store.add(message);

    expect(store.messages.single.userId, isNull);
  });

  test('setCapacity trims oldest messages when reduced', () {
    final TimelineStore store = TimelineStore(capacity: 4);
    store.add(_message(1));
    store.add(_message(2));
    store.add(_message(3));
    store.add(_message(4));

    store.setCapacity(2);

    expect(store.capacity, 2);
    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-3',
      'id-4',
    ]);
  });

  test('clear removes all messages', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    store.add(_message(1));
    store.add(_message(2));

    store.clear();

    expect(store.messages, isEmpty);
  });

  test('capacity must be 1 or greater', () {
    expect(() => TimelineStore(capacity: 0), throwsArgumentError);
    expect(() => TimelineStore(capacity: -1), throwsArgumentError);

    final TimelineStore store = TimelineStore(capacity: 10);
    expect(() => store.setCapacity(0), throwsArgumentError);
  });

  test('notifies listeners when add, setCapacity and clear change state', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    int notifyCount = 0;
    store.addListener(() {
      notifyCount += 1;
    });

    store.add(_message(1));
    store.setCapacity(5);
    store.clear();

    expect(notifyCount, 3);
  });

  test('does not notify listeners for duplicate add and no-op updates', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    int notifyCount = 0;
    store.addListener(() {
      notifyCount += 1;
    });

    store.add(_message(1));
    store.add(_message(1));
    store.setCapacity(10);
    store.clear();
    store.clear();

    expect(notifyCount, 2);
  });

  test('add inserts out-of-order message at correct timestamp position', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    store.add(_message(1));
    store.add(_message(3));
    store.add(_message(2)); // arrives late but has earlier timestamp

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-1',
      'id-2',
      'id-3',
    ]);
  });

  test('addAll sorts interleaved messages by timestamp', () {
    final TimelineStore store = TimelineStore(capacity: 10);
    store.add(_message(1));
    store.add(_message(5));

    // Batch arrives with timestamps between existing messages.
    store.addAll(<AppMessage>[_message(3), _message(2), _message(4)]);

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-1',
      'id-2',
      'id-3',
      'id-4',
      'id-5',
    ]);
  });

  test('add places message with equal timestamp after existing ones', () {
    final DateTime sameTime = DateTime.parse('2026-03-22T00:00:01Z');
    final TimelineStore store = TimelineStore(capacity: 10);
    store.add(
      AppMessage(
        id: 'a',
        timestamp: sameTime,
        content: 'first',
        type: AppMessageType.chat,
      ),
    );
    store.add(
      AppMessage(
        id: 'b',
        timestamp: sameTime,
        content: 'second',
        type: AppMessageType.chat,
      ),
    );

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'a',
      'b',
    ]);
  });

  test('trimming after sorted insert removes oldest by timestamp', () {
    final TimelineStore store = TimelineStore(capacity: 2);
    store.add(_message(3));
    store.add(_message(1)); // inserted at front due to earlier timestamp
    store.add(_message(2)); // inserted in middle; front (id-1) is trimmed

    expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
      'id-2',
      'id-3',
    ]);
  });

  group('displayCapacity preserves fetched history under live influx', () {
    // Regression for the bug where `TimelineStore.capacity` was wired to
    // `pastCommentFetchCount.historyCount`, causing every new live comment
    // to evict one freshly fetched past comment.
    //
    // Post-fix contract: capacity is `historyCount + timelineLiveCommentBufferSize`,
    // so the full fetched history survives while new live comments fill the
    // extra buffer.
    for (final PastCommentFetchCount value in PastCommentFetchCount.values) {
      test(
        'for ${value.name}: N past + buffer-sized live influx keeps all N past',
        () {
          final int historyCount = value.historyCount;
          final TimelineStore store = TimelineStore(
            capacity: value.displayCapacity,
          );

          // Seed the store with `historyCount` past comments (indices 1..N).
          final List<AppMessage> past = <AppMessage>[
            for (int i = 1; i <= historyCount; i++) _message(i),
          ];
          store.addAll(past);
          expect(store.messages.length, historyCount);

          // Fill the live buffer completely so the store is at max capacity,
          // but no past comment should be evicted yet.
          for (int i = 1; i <= timelineLiveCommentBufferSize; i++) {
            store.add(_message(historyCount + i));
          }

          expect(store.messages.length, value.displayCapacity);
          // The very first past comment (id-1) must still be present.
          expect(store.messages.first.id, 'id-1');
          expect(
            store.messages.take(historyCount).map((AppMessage m) => m.id),
            past.map((AppMessage m) => m.id),
          );
        },
      );
    }

    test(
      'one extra live comment past capacity evicts only the oldest past',
      () {
        // Smaller scale reproduction to assert first eviction timing precisely.
        const int historyCount = 3;
        const int liveBuffer = 2;
        final TimelineStore store = TimelineStore(
          capacity: historyCount + liveBuffer,
        );

        store.addAll(<AppMessage>[_message(1), _message(2), _message(3)]);
        store.add(_message(4));
        store.add(_message(5));
        // Now full (5/5). Past 1..3 all still present.
        expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
          'id-1',
          'id-2',
          'id-3',
          'id-4',
          'id-5',
        ]);

        // One more new live comment: the oldest past (id-1) is evicted.
        store.add(_message(6));
        expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
          'id-2',
          'id-3',
          'id-4',
          'id-5',
          'id-6',
        ]);
      },
    );

    // Issue #1068: a timeshift fetch adds comments from new to old, so the
    // live capacity dropped every comment past it right after adding it.
    test('a minimum capacity keeps comments fetched from new to old up to the '
        'minimum, then drops only the oldest (#1068)', () {
      final int liveCapacity = PastCommentFetchCount.count500.displayCapacity;
      final int minimum = PastCommentFetchCount.all.displayCapacity;
      final int fetched = minimum + 1000;
      final TimelineStore store = TimelineStore(capacity: liveCapacity)
        ..setMinimumCapacity(minimum);

      // Batches of 500, each older than the one before.
      for (int newest = fetched; newest > 0; newest -= 500) {
        store.addAll(<AppMessage>[
          for (int i = newest; i > newest - 500 && i > 0; i--) _message(i),
        ]);
      }

      expect(store.capacity, minimum);
      expect(store.messages.length, minimum);
      expect(store.isAtCapacity, isTrue);
      expect(store.messages.first.id, 'id-${fetched - minimum + 1}');
      expect(store.messages.last.id, 'id-$fetched');
    });

    test('setCapacity on a reconnect does not shrink below the minimum, and '
        'clearing the minimum returns to that capacity (#1068)', () {
      final TimelineStore store = TimelineStore(capacity: 3)
        ..setMinimumCapacity(6);
      store.addAll(<AppMessage>[for (int i = 1; i <= 6; i++) _message(i)]);

      store.setCapacity(3);
      expect(store.capacity, 6);
      expect(store.messages.length, 6);

      int notifications = 0;
      store.addListener(() => notifications += 1);
      store.setMinimumCapacity(null);

      expect(store.capacity, 3);
      expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
        'id-4',
        'id-5',
        'id-6',
      ]);
      expect(store.isAtCapacity, isTrue);
      expect(notifications, 1);
    });

    test('a minimum at or below the capacity changes nothing and does not '
        'notify (#1068)', () {
      final TimelineStore store = TimelineStore(capacity: 5);
      store.addAll(<AppMessage>[_message(1), _message(2)]);
      final List<AppMessage> before = store.messages;
      int notifications = 0;
      store.addListener(() => notifications += 1);

      store.setMinimumCapacity(5);
      store.setMinimumCapacity(2);
      store.setMinimumCapacity(null);

      expect(store.capacity, 5);
      expect(identical(store.messages, before), isTrue);
      expect(store.isAtCapacity, isFalse);
      expect(notifications, 0);
      expect(() => store.setMinimumCapacity(0), throwsArgumentError);
    });

    test('addAll of a batch older than everything held gives the same order '
        'as adding its messages one by one (#1068)', () {
      final DateTime at = DateTime.parse('2026-03-22T00:00:00Z');
      AppMessage tied(String id) => AppMessage(
        id: id,
        timestamp: at,
        userId: 'user',
        content: id,
        type: AppMessageType.chat,
      );
      // New to old, with a tie and a duplicate id inside the batch.
      final List<AppMessage> batch = <AppMessage>[
        _message(-1),
        tied('x'),
        _message(-3),
        tied('y'),
        _message(-1),
        _message(-2),
      ];
      final TimelineStore batched = TimelineStore(capacity: 10)
        ..addAll(<AppMessage>[_message(5), _message(6)]);
      final TimelineStore oneByOne = TimelineStore(capacity: 10)
        ..addAll(<AppMessage>[_message(5), _message(6)]);

      batched.addAll(batch);
      batch.forEach(oneByOne.add);

      final List<String> ids = batched.messages
          .map((AppMessage m) => m.id)
          .toList();
      expect(ids, <String>[
        'id--3',
        'id--2',
        'id--1',
        'x',
        'y',
        'id-5',
        'id-6',
      ]);
      expect(ids, oneByOne.messages.map((AppMessage m) => m.id).toList());
    });

    test('an older message goes after existing ones with the same timestamp, '
        'as a scan from the end did (#1068)', () {
      final DateTime at = DateTime.parse('2026-03-22T00:00:00Z');
      AppMessage at0(String id) => AppMessage(
        id: id,
        timestamp: at,
        userId: 'user',
        content: id,
        type: AppMessageType.chat,
      );
      final TimelineStore store = TimelineStore(capacity: 10);
      store.addAll(<AppMessage>[at0('a'), at0('b'), _message(5)]);

      store.add(at0('c'));
      store.add(_message(-1));

      expect(store.messages.map((AppMessage m) => m.id).toList(), <String>[
        'id--1',
        'a',
        'b',
        'c',
        'id-5',
      ]);
    });
  });

  // Issue #709 / #670: `messages` must return a snapshot whose contents
  // are frozen at notify time. Returning a live view of the internal
  // list silently broke identity / tail-diff detection on consumers
  // (e.g. CommentScreen `_hasNewMessages`).
  group('messages getter snapshot semantics', () {
    test('captured reference does not change when add() inserts new items', () {
      final TimelineStore store = TimelineStore(capacity: 10);
      store.add(_message(1));

      final List<AppMessage> capturedAfterFirst = store.messages;
      expect(capturedAfterFirst.length, 1);

      store.add(_message(2));

      // The previously captured snapshot is still the 1-element list.
      expect(capturedAfterFirst.length, 1);
      expect(capturedAfterFirst.single.id, 'id-1');

      // The current getter exposes the new state.
      expect(store.messages.length, 2);
      // And it is a different instance than the prior snapshot.
      expect(identical(capturedAfterFirst, store.messages), isFalse);
    });

    test('captured reference does not change when addAll() appends', () {
      final TimelineStore store = TimelineStore(capacity: 10);
      store.add(_message(1));

      final List<AppMessage> snapshotBefore = store.messages;
      store.addAll(<AppMessage>[_message(2), _message(3)]);

      expect(snapshotBefore.length, 1);
      expect(store.messages.length, 3);
    });

    test('captured reference does not change when clear() is called', () {
      final TimelineStore store = TimelineStore(capacity: 10);
      store.addAll(<AppMessage>[_message(1), _message(2)]);

      final List<AppMessage> snapshotBefore = store.messages;
      store.clear();

      expect(snapshotBefore.length, 2);
      expect(store.messages, isEmpty);
    });

    test('captured reference does not change when setCapacity() trims', () {
      final TimelineStore store = TimelineStore(capacity: 5);
      store.addAll(<AppMessage>[
        _message(1),
        _message(2),
        _message(3),
        _message(4),
      ]);

      final List<AppMessage> snapshotBefore = store.messages;
      store.setCapacity(2);

      expect(snapshotBefore.length, 4);
      expect(store.messages.length, 2);
      expect(snapshotBefore.first.id, 'id-1');
    });

    test(
      'two consecutive reads between mutations return the same instance',
      () {
        final TimelineStore store = TimelineStore(capacity: 10);
        store.add(_message(1));

        final List<AppMessage> first = store.messages;
        final List<AppMessage> second = store.messages;

        // The getter is cheap and stable across repeated reads — UI
        // rebuilds in a single frame should not allocate fresh
        // snapshots on every access.
        expect(identical(first, second), isTrue);
      },
    );

    test('returned list is unmodifiable', () {
      final TimelineStore store = TimelineStore(capacity: 10);
      store.add(_message(1));

      final List<AppMessage> snapshot = store.messages;
      expect(() => snapshot.add(_message(2)), throwsUnsupportedError);
      expect(() => snapshot.removeAt(0), throwsUnsupportedError);
    });

    test(
      'snapshot survives a no-op setCapacity (same value) without re-allocation',
      () {
        final TimelineStore store = TimelineStore(capacity: 5);
        store.add(_message(1));
        final List<AppMessage> before = store.messages;

        store.setCapacity(5); // no-op early return

        expect(identical(before, store.messages), isTrue);
      },
    );

    test('initial snapshot is empty before any mutation', () {
      final TimelineStore store = TimelineStore();
      expect(store.messages, isEmpty);
      // And the same empty snapshot is returned on repeated reads.
      expect(identical(store.messages, store.messages), isTrue);
    });

    test('setCapacity that does NOT trim preserves the snapshot reference', () {
      // setCapacity may grow the cap or move it down to a value that
      // the current length already satisfies — neither case should
      // re-allocate the published snapshot, so identity-based diffs
      // on the consumer side stay stable across pure-capacity edits.
      final TimelineStore store = TimelineStore(capacity: 5);
      store.add(_message(1));
      store.add(_message(2));
      final List<AppMessage> before = store.messages;

      store.setCapacity(10); // grow — no trim
      expect(identical(before, store.messages), isTrue);

      store.setCapacity(2); // shrink to existing length — still no trim
      expect(identical(before, store.messages), isTrue);
    });

    test('addAll with all-duplicate ids preserves the snapshot reference', () {
      // The early-return branch in addAll() never fires
      // notifyListeners and therefore must never re-allocate the
      // snapshot — otherwise consumers would see fresh references
      // for a no-op write.
      final TimelineStore store = TimelineStore(capacity: 10);
      store.addAll(<AppMessage>[_message(1), _message(2)]);
      final List<AppMessage> before = store.messages;

      store.addAll(<AppMessage>[_message(1), _message(2)]); // all duplicates
      expect(identical(before, store.messages), isTrue);
    });

    test('snapshot publish at cap stays well under one frame budget', () {
      // Issue #709 受け入れ基準: パフォーマンス計測。
      // 60 fps の 1 フレーム ≈ 16ms。snapshot 公開 1 回でフレーム
      // 予算を食い潰さないことの簡易ベンチ。10 回繰り返した平均
      // を取り、十分な安全マージン (5ms) で判定。
      const int cap = 15000;
      final TimelineStore store = TimelineStore(capacity: cap);
      for (int i = 0; i < cap; i++) {
        store.add(_message(i));
      }

      final Stopwatch sw = Stopwatch()..start();
      const int iterations = 10;
      for (int i = 0; i < iterations; i++) {
        // Adding a new id forces a fresh _publishSnapshot at full cap.
        store.add(_message(cap + i));
      }
      sw.stop();

      final double averageMicros = sw.elapsedMicroseconds / iterations;
      // 5,000 µs == 5 ms; 60fps frame budget is ~16ms. Tests run in a
      // debug VM, so this is a generous but meaningful upper bound.
      const double thresholdMicros = 5000;
      expect(
        averageMicros,
        lessThan(thresholdMicros),
        reason:
            'snapshot publish at cap=$cap took avg '
            '${averageMicros.toStringAsFixed(1)}µs '
            '(${(averageMicros / 1000).toStringAsFixed(2)}ms) — threshold '
            '${thresholdMicros.toStringAsFixed(0)}µs '
            '(${(thresholdMicros / 1000).toStringAsFixed(0)}ms, '
            '~30% of one 60fps frame)',
      );
    });
  });
}
