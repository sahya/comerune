import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../domain/models/app_message.dart';

class TimelineStore extends ChangeNotifier {
  TimelineStore({int capacity = 100}) : _capacity = _validateCapacity(capacity);

  static int _validateCapacity(int value) {
    if (value < 1) {
      throw ArgumentError.value(value, 'capacity', 'must be 1 or greater');
    }
    return value;
  }

  int _capacity;
  final List<AppMessage> _messages = <AppMessage>[];
  final Set<String> _knownIds = <String>{};

  /// Snapshot of [_messages] published to outside consumers via [messages].
  ///
  /// Re-built once per mutation that fires [notifyListeners] (Issue #709 /
  /// #670). Consumers cache this list across rebuilds to detect new
  /// arrivals via reference identity / tail diff; returning a live view
  /// of [_messages] would alias every snapshot to the same underlying
  /// list and silently break those checks.
  List<AppMessage> _publishedMessages = const <AppMessage>[];

  /// Cached unmodifiable view over [_publishedMessages]. Re-allocated
  /// only when [_publishSnapshot] runs, so two consecutive `messages`
  /// reads between mutations return the **same instance** — both for
  /// the inner snapshot and its outer view wrapper.
  UnmodifiableListView<AppMessage> _publishedView =
      UnmodifiableListView<AppMessage>(const <AppMessage>[]);

  /// A lower bound on [capacity] set with [setMinimumCapacity], or `null`.
  int? _minimumCapacity;

  /// How many messages the timeline keeps: the value given to
  /// [setCapacity], raised to the minimum set with [setMinimumCapacity].
  int get capacity {
    final int? minimum = _minimumCapacity;
    return minimum != null && minimum > _capacity ? minimum : _capacity;
  }

  /// How many more messages fit before the oldest ones are dropped. At 0,
  /// the next older message would be dropped right after it is added.
  int get remainingCapacity => math.max(0, capacity - _messages.length);

  /// Snapshot of the timeline at the time of the last mutation. The
  /// returned view is cheap (O(1)) and stable across reads — the inner
  /// snapshot is published in [_publishSnapshot] just before
  /// [notifyListeners] fires, so two consecutive reads between
  /// mutations return the same instance.
  ///
  /// Snapshot semantics: subsequent calls to [add] / [addAll] / [clear]
  /// / [setCapacity] do NOT mutate previously returned lists; the new
  /// state is exposed only after the next [notifyListeners].
  UnmodifiableListView<AppMessage> get messages => _publishedView;

  /// Adds [message] unless a message with the same id is already held.
  ///
  /// Returns `true` only when [message] was newly accepted **and** is still
  /// held after capacity trimming. Returns `false` for a duplicate id, or
  /// when [message] was older than every held message in a full timeline
  /// and was therefore evicted immediately.
  ///
  /// Callers that aggregate per-comment statistics use this result to
  /// avoid counting the same comment twice — e.g. history comments that
  /// the NDGR stream re-delivers after every reconnect (Issue #1034).
  bool add(AppMessage message) {
    if (_knownIds.contains(message.id)) {
      return false;
    }

    _insertSorted(message);
    _knownIds.add(message.id);
    _trimOverflow();
    _publishAndNotify();
    return _knownIds.contains(message.id);
  }

  void addAll(List<AppMessage> messages) {
    final List<AppMessage> incoming = <AppMessage>[];
    for (final AppMessage message in messages) {
      // `add` returns false for an id already known, including one that
      // appeared earlier in this batch.
      if (_knownIds.add(message.id)) {
        incoming.add(message);
      }
    }

    if (incoming.isEmpty) {
      return;
    }

    if (_isOlderThanAll(incoming)) {
      // Issue #1068: each timeshift batch is older than everything shown.
      // Inserting its messages one by one at the front would move the
      // whole list for each of them, so the batch goes in at once.
      _messages.insertAll(0, _sortedByTimestamp(incoming));
    } else {
      for (final AppMessage message in incoming) {
        _insertSorted(message);
      }
    }

    _trimOverflow();
    _publishAndNotify();
  }

  /// Whether every message in [batch] is strictly older than the oldest
  /// message held (always true while the timeline is empty).
  bool _isOlderThanAll(List<AppMessage> batch) {
    if (_messages.isEmpty) {
      return true;
    }
    final DateTime oldest = _messages.first.timestamp;
    for (final AppMessage message in batch) {
      if (!message.timestamp.isBefore(oldest)) {
        return false;
      }
    }
    return true;
  }

  /// [messages] in ascending timestamp order. Messages with the same
  /// timestamp keep their order in [messages], as inserting them one by one
  /// with [_insertSorted] would.
  static List<AppMessage> _sortedByTimestamp(List<AppMessage> messages) {
    final List<int> order = List<int>.generate(messages.length, (int i) => i);
    order.sort((int a, int b) {
      final int byTime = messages[a].timestamp.compareTo(messages[b].timestamp);
      return byTime != 0 ? byTime : a - b;
    });
    return <AppMessage>[for (final int i in order) messages[i]];
  }

  void clear() {
    if (_messages.isEmpty) {
      return;
    }

    _messages.clear();
    _knownIds.clear();
    _publishAndNotify();
  }

  void setCapacity(int value) {
    final int next = _validateCapacity(value);
    if (_capacity == next) {
      return;
    }

    final int previousLength = _messages.length;
    _capacity = next;
    _trimOverflow();
    // setCapacity always notifies listeners (capacity itself is part of
    // observable state), but the timeline contents may be unchanged
    // (capacity grew, or the existing length was already <= the new
    // capacity). Re-publish the snapshot only when [_trimOverflow]
    // actually evicted entries — that way consumers that diff via
    // identity see a stable list reference across pure-capacity
    // changes, mirroring the no-op behaviour of duplicate add().
    if (_messages.length != previousLength) {
      _publishSnapshot();
    }
    notifyListeners();
  }

  /// Keeps [capacity] at [value] or more until it is cleared with `null`.
  ///
  /// Issue #1068: a timeshift fetch adds comments from new to old, so with
  /// the live capacity every comment past it was dropped right after it was
  /// added. The fetch raises the capacity with this while it runs; the
  /// [setCapacity] calls made on a reconnect to the same program then
  /// cannot shrink it, and clearing it on a program switch returns to the
  /// live value. Notifies listeners only when [capacity] changes.
  void setMinimumCapacity(int? value) {
    final int? next = value == null ? null : _validateCapacity(value);
    if (_minimumCapacity == next) {
      return;
    }
    final int previousCapacity = capacity;
    final int previousLength = _messages.length;
    _minimumCapacity = next;
    if (capacity == previousCapacity) {
      return;
    }
    _trimOverflow();
    if (_messages.length != previousLength) {
      _publishSnapshot();
    }
    notifyListeners();
  }

  /// Convenience helper: re-publishes the snapshot and fires
  /// [notifyListeners] in one step. Use this from every mutation path
  /// whose change to [_messages] should be both observable to identity
  /// diffs AND trigger a rebuild. Centralising the pair guards against
  /// future contributors adding a new mutation method (e.g. `removeBy`,
  /// `update`) and forgetting to call [_publishSnapshot] before
  /// [notifyListeners] — the resulting bug would silently re-introduce
  /// the aliasing trap that broke `_hasNewMessages` (Issue #670).
  ///
  /// `setCapacity` deliberately does NOT call this helper because it
  /// must notify even when the contents are unchanged.
  void _publishAndNotify() {
    _publishSnapshot();
    notifyListeners();
  }

  /// Re-publishes a fresh, immutable snapshot of [_messages] for outside
  /// consumers. Both the inner [_publishedMessages] list and the cached
  /// [_publishedView] wrapper are re-allocated together so that consumers
  /// caching the getter result see a consistent identity boundary.
  ///
  /// Cost: O(N) pointer copy of immutable [AppMessage] references. At
  /// the documented timeline cap (15,000) this is sub-millisecond on
  /// typical mobile hardware (covered by the
  /// `snapshot publish at cap stays well under one frame budget` test)
  /// and runs at most once per [notifyListeners] emission, which itself
  /// is gated by real state change.
  void _publishSnapshot() {
    _publishedMessages = List<AppMessage>.unmodifiable(_messages);
    _publishedView = UnmodifiableListView<AppMessage>(_publishedMessages);
  }

  /// Inserts [message] at the correct position to maintain ascending
  /// timestamp order. A message with the same timestamp as existing ones
  /// goes after them.
  void _insertSorted(AppMessage message) {
    // Most live arrivals are the newest: append without searching.
    if (_messages.isEmpty ||
        !message.timestamp.isBefore(_messages.last.timestamp)) {
      _messages.add(message);
      return;
    }
    // Older messages (a timeshift fetch goes from new to old, Issue #1068)
    // would make a scan from the end walk the whole list each time, so
    // binary-search for the first message newer than [message].
    int low = 0;
    int high = _messages.length - 1;
    while (low < high) {
      final int middle = (low + high) >> 1;
      if (message.timestamp.isBefore(_messages[middle].timestamp)) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    _messages.insert(low, message);
  }

  void _trimOverflow() {
    final int excess = _messages.length - capacity;
    if (excess <= 0) {
      return;
    }
    // Removed in one step: clearing a large minimum capacity can drop many
    // messages at once (Issue #1068).
    for (int i = 0; i < excess; i++) {
      _knownIds.remove(_messages[i].id);
    }
    _messages.removeRange(0, excess);
  }
}
