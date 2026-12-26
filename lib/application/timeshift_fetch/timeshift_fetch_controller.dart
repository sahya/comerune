import 'dart:async';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../domain/connection/ndgr_timeshift_client.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/app_settings.dart';

enum TimeshiftFetchStatus {
  idle,
  fetching,
  paused,
  completed,

  /// The timeline is full, so fetching stopped even though older comments
  /// may remain (Issue #1068). Older comments would be dropped right after
  /// they were added.
  limitReached,
  error,
}

/// How many comments the timeline keeps while a timeshift fetch runs
/// (Issue #1068).
///
/// The live capacity comes from the "過去コメント取得数" setting and is
/// usually smaller than what a timeshift fetch can return. This uses the
/// largest value that setting offers, which the timeline is already tested
/// at. Raise it only after measuring memory use and responsiveness on a
/// device.
int get timeshiftTimelineCapacity => PastCommentFetchCount.all.displayCapacity;

/// Classified error captured by [TimeshiftFetchController].
///
/// `retryable` is consumed by the UI (`TimeshiftFetchPanel`) to gate the
/// retry button: when `false`, the cause is not expected to recover from a
/// simple same-URL retry (e.g. HTTP 401/403 permission errors, which on
/// niconico typically indicate the timeshift is premium-only).
///
/// Issue #639 cause 5.
@immutable
class TimeshiftFetchError {
  const TimeshiftFetchError({required this.retryable, required this.cause});

  /// Whether the fetch should be offered for retry in the UI.
  ///
  /// - `true`: transient network/server failures (connection dropped,
  ///   5xx, socket errors).
  /// - `false`: permanent-looking failures that same-URL retry cannot
  ///   resolve (4xx auth errors, malformed URL, protocol decode errors).
  final bool retryable;

  /// The underlying exception captured from the fetch pipeline.
  final Object cause;

  /// Classifies an arbitrary exception into a [TimeshiftFetchError].
  ///
  /// Mapping rules (conservative — anything unknown is `retryable=true`
  /// to preserve the legacy UX):
  ///
  /// - `HttpException` with a 4xx status (other than 408/429) → not
  ///   retryable. 401/403 typically mean the broadcast is premium-only,
  ///   404 means the timeshift has been removed.
  /// - `HttpException` 408/429/5xx, `SocketException`, `TimeoutException`
  ///   → retryable (transient).
  /// - Anything else → retryable (fall back to legacy behaviour).
  factory TimeshiftFetchError.classify(Object error) {
    if (error is HttpException) {
      final int? status = _extractHttpStatus(error.message);
      if (status != null) {
        // 408 Request Timeout and 429 Too Many Requests are transient.
        if (status == 408 || status == 429) {
          return TimeshiftFetchError(retryable: true, cause: error);
        }
        if (status >= 400 && status < 500) {
          return TimeshiftFetchError(retryable: false, cause: error);
        }
      }
      // 5xx or unknown status → treat as transient.
      return TimeshiftFetchError(retryable: true, cause: error);
    }
    if (error is SocketException || error is TimeoutException) {
      return TimeshiftFetchError(retryable: true, cause: error);
    }
    return TimeshiftFetchError(retryable: true, cause: error);
  }

  /// Extracts an HTTP status code from an `HttpException` message string
  /// of the shape `"NDGR timeshift <phase> request failed with status <N>"`
  /// (as emitted by `NdgrTimeshiftClient._fetch` at
  /// `lib/domain/connection/ndgr_timeshift_client.dart`).
  ///
  /// Lock-step coupling: this parser depends on the exact message format
  /// emitted by `NdgrTimeshiftClient`. If that format changes, the
  /// classification silently falls back to "retryable=true" and
  /// non-retryable 4xx responses would be offered for retry in the UI.
  /// The `_ndgrTimeshiftClientMessageFormatIsStable` test in
  /// `test/application/timeshift_fetch/timeshift_fetch_controller_test.dart`
  /// guards the invariant — keep it in sync if the producer side changes.
  ///
  /// Returns `null` when the pattern does not match.
  static int? _extractHttpStatus(String message) {
    // Anchor to end of string so a stray 3-digit number elsewhere in the
    // message does not shadow the actual status code.
    final RegExpMatch? match = RegExp(
      r'status (\d{3})\s*$',
    ).firstMatch(message);
    if (match == null) {
      return null;
    }
    return int.tryParse(match.group(1) ?? '');
  }
}

class TimeshiftFetchController extends ChangeNotifier {
  TimeshiftFetchController({
    required NdgrTimeshiftClient client,
    required void Function(List<AppMessage> messages) onMessages,
    bool Function()? isTimelineFull,
    int fetchAllBatchSize = 500,
    Duration fetchAllBatchDelay = const Duration(milliseconds: 100),
  }) : _client = client,
       _onMessages = onMessages,
       _isTimelineFull = isTimelineFull ?? _never,
       _fetchAllBatchSize = fetchAllBatchSize,
       _fetchAllBatchDelay = fetchAllBatchDelay {
    _subscription = _client.events.listen(_handleTimeshiftEvent);
  }

  static bool _never() => false;

  final NdgrTimeshiftClient _client;
  final void Function(List<AppMessage> messages) _onMessages;

  /// Whether the timeline that receives [_onMessages] is full (Issue
  /// #1068). Once it is, fetching more would only add comments that are
  /// dropped right away, so the fetch stops with
  /// [TimeshiftFetchStatus.limitReached].
  final bool Function() _isTimelineFull;
  final int _fetchAllBatchSize;
  final Duration _fetchAllBatchDelay;

  StreamSubscription<NdgrTimeshiftEvent>? _subscription;
  bool _isFetchingAll = false;
  bool _cancelRequested = false;
  TimeshiftFetchError? _lastError;

  TimeshiftFetchStatus _status = TimeshiftFetchStatus.idle;
  Uri? _lastInitialViewApiUri;
  Future<void>? _inFlight;
  int _generation = 0;
  // Number of cancelAndReset() calls waiting for the running fetch to
  // stop; while above zero, new fetches are refused so the reset cannot
  // fail on a running client.
  int _pendingResets = 0;
  // Set when the client refused to reset its session, so the previous
  // program's cursor may still be open. The next initial fetch retries the
  // reset before reading anything.
  bool _sessionNeedsReset = false;
  bool get _resetting => _pendingResets > 0;
  bool _disposed = false;

  Future<void> _track(Future<void> future) {
    _inFlight = future;
    return future.whenComplete(() {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    });
  }

  TimeshiftFetchStatus get status => _status;
  bool get hasMore => _client.hasMore;
  int get totalFetched => _client.totalFetched;
  bool get isFetchingAll => _isFetchingAll;

  /// The last fetch failure, or `null` when the controller is not in the
  /// error state. Callers should use [TimeshiftFetchError.retryable] to
  /// decide whether to offer a retry action.
  TimeshiftFetchError? get lastError => _lastError;

  Future<void> fetchInitial(Uri viewApiUri) async {
    if (_resetting || _disposed || _status == TimeshiftFetchStatus.fetching) {
      return;
    }
    // Remember the URI first, so a retry after a failed reset (the panel's
    // retry button calls fetchMore) comes back here.
    _lastInitialViewApiUri = viewApiUri;
    if (_sessionNeedsReset) {
      try {
        _client.resetSession();
        _sessionNeedsReset = false;
      } on Object catch (error) {
        // Never continue the previous program's session for this one.
        _lastError = TimeshiftFetchError.classify(error);
        _setStatus(TimeshiftFetchStatus.error);
        return;
      }
    }
    final int generation = _generation;
    _setStatus(TimeshiftFetchStatus.fetching);
    _lastError = null;

    try {
      await _track(_client.fetchPastComments(viewApiUri));
      _finish(generation);
    } on Object catch (error) {
      _fail(generation, error);
    }
  }

  Future<void> fetchMore(int count) async {
    if (_resetting || _disposed || _status == TimeshiftFetchStatus.fetching) {
      return;
    }
    // Issue #654: the initial fetch failed before a session opened (e.g. the
    // panel's retry button after an error). Start over from the initial
    // fetch instead of reporting "completed".
    // A session left open by a refused reset belongs to the previous
    // program, so it is treated like no session at all.
    final Uri? initialUri = _lastInitialViewApiUri;
    if (_sessionNeedsReset || !_client.isSessionOpen) {
      if (initialUri != null) {
        await fetchInitial(initialUri);
        return;
      }
      if (_sessionNeedsReset) {
        return;
      }
    }
    if (!_client.hasMore || _isTimelineFull()) {
      _setStatus(_statusWithoutFetching());
      return;
    }
    final int generation = _generation;
    _setStatus(TimeshiftFetchStatus.fetching);
    _lastError = null;

    try {
      await _track(_client.fetchMore(count: count));
      _finish(generation);
    } on Object catch (error) {
      _fail(generation, error);
    }
  }

  Future<void> fetchAll() async {
    if (_resetting ||
        _disposed ||
        _status == TimeshiftFetchStatus.fetching ||
        _isFetchingAll) {
      return;
    }
    if (_sessionNeedsReset) {
      // Never continue the previous program's session (see fetchMore).
      // Only the initial batch is fetched here; the user can fetch the rest
      // afterwards. Unreachable from the current panel, which hides this
      // button in the error state.
      final Uri? initialUri = _lastInitialViewApiUri;
      if (initialUri != null) {
        await fetchInitial(initialUri);
      }
      return;
    }
    if (!_client.hasMore || _isTimelineFull()) {
      _setStatus(_statusWithoutFetching());
      return;
    }

    final int generation = _generation;
    _isFetchingAll = true;
    _cancelRequested = false;
    _lastError = null;
    _setStatus(TimeshiftFetchStatus.fetching);

    try {
      while (generation == _generation &&
          _client.hasMore &&
          !_cancelRequested &&
          !_isTimelineFull()) {
        await _track(_client.fetchMore(count: _fetchAllBatchSize));
        if (_client.hasMore && !_cancelRequested && !_isTimelineFull()) {
          await Future<void>.delayed(_fetchAllBatchDelay);
        }
      }
      _finish(generation);
    } on Object catch (error) {
      _fail(generation, error);
    } finally {
      // A reset during this loop already cleared these flags; a fetch
      // started after the reset owns them now.
      if (generation == _generation) {
        _isFetchingAll = false;
        _cancelRequested = false;
      }
    }
  }

  /// Sets the final status of a fetch started in [generation], unless the
  /// controller was reset meanwhile (Issue #654: a program switch).
  void _finish(int generation) {
    if (generation != _generation) {
      return;
    }
    _setStatus(_statusAfterFetch());
  }

  /// The status when a fetch request is refused because nothing more can
  /// be shown: everything was fetched, or the timeline is full (Issue
  /// #1068).
  TimeshiftFetchStatus _statusWithoutFetching() {
    return _isTimelineFull()
        ? TimeshiftFetchStatus.limitReached
        : TimeshiftFetchStatus.completed;
  }

  /// The status once a fetch has finished or been stopped. A fetch
  /// stopped before its session opened fetched nothing, so it returns to
  /// idle: "completed" would be wrong and would keep the fetch from being
  /// started again when the program is detected again (Issue #645).
  ///
  /// Otherwise a full timeline wins over "completed": the last batch may
  /// have pushed out older comments, so "取得完了" could claim that every
  /// comment is shown when it is not (Issue #1068).
  TimeshiftFetchStatus _statusAfterFetch() {
    if (!_client.isSessionOpen) {
      return TimeshiftFetchStatus.idle;
    }
    if (_isTimelineFull()) {
      return TimeshiftFetchStatus.limitReached;
    }
    return _client.hasMore
        ? TimeshiftFetchStatus.paused
        : TimeshiftFetchStatus.completed;
  }

  void _fail(int generation, Object error) {
    if (generation != _generation) {
      return;
    }
    _lastError = TimeshiftFetchError.classify(error);
    _setStatus(TimeshiftFetchStatus.error);
  }

  /// Stops a running fetch and keeps what was fetched.
  ///
  /// A fetch stopped before its session opened is reset to idle with
  /// [cancelAndReset] instead, so it waits for the aborted request and a
  /// later initial fetch cannot collide with it (Issue #645).
  Future<void> cancel() async {
    if (_status == TimeshiftFetchStatus.fetching && !_client.isSessionOpen) {
      await cancelAndReset();
      return;
    }
    await _stop();
  }

  Future<void> _stop() async {
    _cancelRequested = true;
    try {
      await _client.stop();
    } on Object catch (error, stackTrace) {
      log(
        'Timeshift cancel failed',
        name: 'TimeshiftFetchController',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (_status == TimeshiftFetchStatus.fetching) {
      _setStatus(_statusAfterFetch());
    }
    _isFetchingAll = false;
  }

  /// Cancels any running fetch, waits for it to stop, and returns to idle.
  ///
  /// Used when the user switches to another program so the next timeshift
  /// starts from a clean session (Issue #654).
  /// Fetch requests made while this runs are ignored, so a button pressed
  /// in the meantime cannot start a fetch that would make the reset fail.
  Future<void> cancelAndReset() async {
    if (_disposed) {
      return;
    }
    _pendingResets += 1;
    try {
      await _stop();
      final Future<void>? inFlight = _inFlight;
      if (inFlight != null) {
        try {
          await inFlight;
        } on Object {
          // The fetch was cancelled; its error does not matter any more.
        }
      }
      if (!_disposed) {
        reset();
      }
    } finally {
      _pendingResets -= 1;
    }
  }

  void reset() {
    // Results of fetches started before this reset are ignored.
    _generation += 1;
    _lastInitialViewApiUri = null;
    try {
      _client.resetSession();
      _sessionNeedsReset = false;
    } on Object {
      _sessionNeedsReset = true;
      rethrow;
    } finally {
      // Return to idle even if the client refuses to reset, so the next
      // program is not mistaken for one that was already fetched. The
      // session itself is reset again before the next initial fetch.
      _isFetchingAll = false;
      _cancelRequested = false;
      _lastError = null;
      _setStatus(TimeshiftFetchStatus.idle);
    }
  }

  @override
  void dispose() {
    // Fetches still running after this point must not touch the state.
    _disposed = true;
    _generation += 1;
    _subscription?.cancel();
    _subscription = null;
    super.dispose();
  }

  void _handleTimeshiftEvent(NdgrTimeshiftEvent event) {
    switch (event.type) {
      case NdgrTimeshiftEventType.progress:
        if (event.messages != null && event.messages!.isNotEmpty) {
          _onMessages(event.messages!);
        }
        notifyListeners();
        break;
      case NdgrTimeshiftEventType.started:
      case NdgrTimeshiftEventType.completed:
        break;
      case NdgrTimeshiftEventType.error:
        log(
          // Only the type: HTTP errors can carry signed URLs.
          'Timeshift event error: ${event.error.runtimeType}',
          name: 'TimeshiftFetchController',
        );
        break;
    }
  }

  void _setStatus(TimeshiftFetchStatus next) {
    if (_disposed || _status == next) {
      return;
    }
    _status = next;
    notifyListeners();
  }
}
