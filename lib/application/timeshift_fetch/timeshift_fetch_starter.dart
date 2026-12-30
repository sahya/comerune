import 'package:flutter/foundation.dart';

import '../../app_logging.dart';
import '../../data/connection/timeshift_view_uri_resolver.dart';
import 'timeshift_fetch_controller.dart';

/// Looks up the view URI of an ended program for [lv].
typedef TimeshiftViewUriLookup = Future<TimeshiftViewUriResult> Function(
  String lv,
);

/// Why the comments of an ended program could not be fetched, as far as the
/// user can act on it.
enum TimeshiftUnavailableReason {
  /// The user has to log in first.
  notLoggedIn,

  /// The user has no right to watch this timeshift right now.
  notWatchable,

  /// Anything else, such as a network failure or a timeout.
  failed,
}

/// Decides when to start the timeshift (ended program) comment fetch.
///
/// Sits between connection events and [TimeshiftFetchController]:
///
/// - When the program info had no view URI (Issue #654), looks it up and
///   keeps the reason of a failure in [unavailableReason] until the next
///   connection.
/// - Runs at most one lookup per program switch, and drops a lookup result
///   when the user has switched to another program meanwhile (even when
///   they switched back to the same program).
/// - Resets the fetch state when the program changes, so a fetch for one
///   program never continues into another one.
/// - Skips the fetch when the current connection was streaming live: the
///   user watched the broadcast live and it just ended (Issue #1017), so
///   there is nothing to fetch and no dialog to show.
/// - Stops the lookup and the fetch when the user stops watching, so
///   nothing keeps downloading in the background (Issue #645).
/// - Lets the timeline keep more comments from the first fetch of a program
///   until the user switches to another one (Issue #1068). Stopping or
///   reconnecting keeps what was fetched, so it keeps the capacity too.
class TimeshiftFetchStarter {
  TimeshiftFetchStarter({
    required bool enabled,
    required String Function() currentLv,
    required bool Function() hasStreamedLive,
    required TimeshiftFetchStatus Function() status,
    required Future<void> Function(Uri viewApiUri) fetchInitial,
    required Future<void> Function() cancelAndReset,
    required Future<void> Function() cancel,
    required void Function(int? minimum) setMinimumTimelineCapacity,
    required TimeshiftViewUriLookup lookUpViewUri,
    required void Function() onUnsupported,
  }) : _enabled = enabled,
       _currentLv = currentLv,
       _hasStreamedLive = hasStreamedLive,
       _status = status,
       _fetchInitial = fetchInitial,
       _cancelAndReset = cancelAndReset,
       _cancel = cancel,
       _setMinimumTimelineCapacity = setMinimumTimelineCapacity,
       _lookUpViewUri = lookUpViewUri,
       _onUnsupported = onUnsupported;

  final bool _enabled;
  final String Function() _currentLv;
  final bool Function() _hasStreamedLive;
  final TimeshiftFetchStatus Function() _status;
  final Future<void> Function(Uri viewApiUri) _fetchInitial;
  final Future<void> Function() _cancelAndReset;
  final Future<void> Function() _cancel;

  /// Sets the least number of comments the timeline keeps; `null` returns
  /// to the live capacity.
  final void Function(int? minimum) _setMinimumTimelineCapacity;
  final TimeshiftViewUriLookup _lookUpViewUri;
  final void Function() _onUnsupported;
  final ValueNotifier<TimeshiftUnavailableReason?> _unavailableReason =
      ValueNotifier<TimeshiftUnavailableReason?>(null);

  String? _programLv;
  String? _resolvingLv;
  String? _fetchingLv;
  Future<void>? _pendingReset;
  // Advanced on every program switch, on a stop by the user and on
  // dispose; a lookup started in an older generation is discarded when it
  // finishes.
  int _generation = 0;
  bool _disposed = false;

  /// Why the open program's comments could not be fetched, or `null` when
  /// there is nothing to report. Cleared each time a connection is prepared
  /// and when a fetch starts, so it never describes another program or an
  /// earlier connection.
  ValueListenable<TimeshiftUnavailableReason?> get unavailableReason =>
      _unavailableReason;

  /// Stops acting on lookups and fetches that are still running.
  void dispose() {
    _disposed = true;
    _generation += 1;
    _unavailableReason.dispose();
  }

  /// Whether messages from the timeshift fetch belong to the program that
  /// is open now. Messages that arrive after a program switch are dropped.
  bool get acceptsMessages =>
      _fetchingLv != null && _fetchingLv == _currentLv();

  /// Call when a connection is prepared for [lv]. Clears [unavailableReason],
  /// also on a reconnect to the same program. Resets the fetch state when [lv]
  /// differs from the previous program; a reconnect to the same program keeps
  /// what was already fetched.
  Future<void> onProgramChanged(String lv) async {
    _unavailableReason.value = null;
    if (_programLv == lv) {
      return;
    }
    _programLv = lv;
    _generation += 1;
    _resolvingLv = null;
    _fetchingLv = null;
    final Future<void> reset = _resetLogged();
    _pendingReset = reset;
    try {
      await reset;
    } finally {
      if (identical(_pendingReset, reset)) {
        _pendingReset = null;
      }
    }
  }

  /// Call when the user stops watching (leaves the comment screen).
  ///
  /// Drops a view URI lookup that is still running, so it does not start a
  /// fetch afterwards, and stops a running fetch. What was already fetched
  /// is kept, as on a reconnect to the same program. A failure is logged
  /// and never rethrown.
  Future<void> onUserStopped() async {
    if (_disposed) {
      return;
    }
    _generation += 1;
    _resolvingLv = null;
    // Kept as the pending reset, so reopening the program at once waits
    // for the stop before deciding whether to fetch. A program switch's
    // reset that is still running is waited for too: until it finishes,
    // the previous program's status makes this one look already fetched.
    final Future<void> stop = Future.wait(<Future<void>>[
      ?_pendingReset,
      _cancelLogged(),
    ]);
    _pendingReset = stop;
    try {
      await stop;
    } finally {
      if (identical(_pendingReset, stop)) {
        _pendingReset = null;
      }
    }
  }

  /// Stops the fetch; a failure is logged and never rethrown.
  Future<void> _cancelLogged() async {
    try {
      await _cancel();
    } on Object catch (error, stackTrace) {
      appDebugLog(
        '[TimeshiftFetchStarter] Timeshift fetch stop failed: '
        '${error.runtimeType}\n$stackTrace',
      );
    }
  }

  /// Resets the fetch state; a failure is logged and never rethrown.
  Future<void> _resetLogged() async {
    try {
      _setMinimumTimelineCapacity(null);
      await _cancelAndReset();
    } on Object catch (error, stackTrace) {
      appDebugLog(
        '[TimeshiftFetchStarter] Timeshift fetch reset failed: '
        '${error.runtimeType}\n$stackTrace',
      );
    }
  }

  /// Call when the open program has ended and its program info needs a login
  /// (Issue #1064), so there is nothing to look up.
  void onLoginRequired() {
    if (_disposed || _currentLv().isEmpty || _hasStreamedLive()) {
      return;
    }
    if (!_enabled) {
      _onUnsupported();
      return;
    }
    _unavailableReason.value = TimeshiftUnavailableReason.notLoggedIn;
  }

  /// Call when the open program turned out to be an ended program.
  /// [viewApiUri] is the view URI from the program info, or `null` when it
  /// had none (Issue #654).
  Future<void> onTimeshiftDetected(Uri? viewApiUri) async {
    if (_disposed || _hasStreamedLive()) {
      return;
    }
    if (!_enabled) {
      _onUnsupported();
      return;
    }
    // Pin the program this detection belongs to before waiting, so a
    // switch during the wait is noticed.
    final int generation = _generation;
    final String lv = _currentLv();
    // Let a reset for a program switch, or a stop by the user, finish
    // first, so the previous status does not make this one look already
    // fetched.
    final Future<void>? pendingReset = _pendingReset;
    if (pendingReset != null) {
      // onProgramChanged and onUserStopped log a failure and never rethrow.
      await pendingReset;
    }
    if (_disposed ||
        generation != _generation ||
        lv.isEmpty ||
        _currentLv() != lv ||
        _status() != TimeshiftFetchStatus.idle) {
      return;
    }

    Uri? uri = viewApiUri;
    if (uri == null) {
      if (_resolvingLv == lv) {
        return;
      }
      _resolvingLv = lv;
      TimeshiftViewUriResult? result;
      try {
        result = await _lookUpViewUri(lv);
      } on Object catch (error, stackTrace) {
        appDebugLog(
          '[TimeshiftFetchStarter] Timeshift view URI lookup threw: '
          '${error.runtimeType}\n$stackTrace',
        );
      } finally {
        if (generation == _generation && _resolvingLv == lv) {
          _resolvingLv = null;
        }
      }
      if (generation != _generation ||
          _currentLv() != lv ||
          _hasStreamedLive()) {
        return;
      }
      uri = result?.viewUri;
      if (uri == null) {
        // Only the failure kind is logged, never URLs or cookies. Shown in
        // debug builds' logcat so the failure can be checked on a device.
        appDebugLog(
          '[TimeshiftFetchStarter] Timeshift view URI unavailable: '
          '${result?.failure?.name}',
        );
        _unavailableReason.value = switch (result?.failure) {
          TimeshiftViewUriFailure.notLoggedIn =>
            TimeshiftUnavailableReason.notLoggedIn,
          TimeshiftViewUriFailure.notWatchable =>
            TimeshiftUnavailableReason.notWatchable,
          _ => TimeshiftUnavailableReason.failed,
        };
        return;
      }
      if (_status() != TimeshiftFetchStatus.idle) {
        return;
      }
    }

    _fetchingLv = lv;
    _unavailableReason.value = null;
    try {
      // Before the fetch: its first comments must not be dropped.
      _setMinimumTimelineCapacity(timeshiftTimelineCapacity);
      await _fetchInitial(uri);
    } on Object catch (error, stackTrace) {
      // Only the type: HTTP errors can carry signed URLs.
      appDebugLog(
        '[TimeshiftFetchStarter] Timeshift initial fetch failed: '
        '${error.runtimeType}\n$stackTrace',
      );
    }
  }
}
