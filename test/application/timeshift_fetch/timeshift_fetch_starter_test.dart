import 'dart:async';

import 'package:comerune/application/timeline/timeline_store.dart';
import 'package:comerune/application/timeshift_fetch/timeshift_fetch_controller.dart';
import 'package:comerune/application/timeshift_fetch/timeshift_fetch_starter.dart';
import 'package:comerune/data/connection/timeshift_view_uri_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records what [TimeshiftFetchStarter] asked its collaborators to do.
class _Harness {
  _Harness({this.enabled = true});

  final bool enabled;
  String lv = 'lv1';
  bool streamedLive = false;
  TimeshiftFetchStatus status = TimeshiftFetchStatus.idle;
  Future<void> Function(Uri uri)? fetchHook;
  Future<void> Function()? resetHook;
  Future<void> Function()? cancelHook;
  static const int liveCapacity = 100;
  final TimelineStore timeline = TimelineStore(capacity: liveCapacity);
  final List<Uri> fetched = <Uri>[];
  final List<String> lookups = <String>[];
  int resets = 0;
  int cancels = 0;
  int unsupportedDialogs = 0;
  Future<TimeshiftViewUriResult> Function(String lv) lookUp =
      (String lv) async =>
          TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/$lv'));

  late final TimeshiftFetchStarter starter = TimeshiftFetchStarter(
    enabled: enabled,
    currentLv: () => lv,
    hasStreamedLive: () => streamedLive,
    status: () => status,
    fetchInitial: (Uri uri) async {
      fetched.add(uri);
      await fetchHook?.call(uri);
      status = TimeshiftFetchStatus.paused;
    },
    cancelAndReset: () async {
      resets += 1;
      await resetHook?.call();
      status = TimeshiftFetchStatus.idle;
    },
    cancel: () async {
      cancels += 1;
      await cancelHook?.call();
    },
    setMinimumTimelineCapacity: timeline.setMinimumCapacity,
    lookUpViewUri: (String lv) {
      lookups.add(lv);
      return lookUp(lv);
    },
    onUnsupported: () => unsupportedDialogs += 1,
  );

  TimeshiftUnavailableReason? get reason => starter.unavailableReason.value;
}

final Uri _programInfoViewUri = Uri.parse('https://example.com/programinfo');

void main() {
  group('TimeshiftFetchStarter', () {
    test('fetches with the program info view URI without a lookup', () async {
      final _Harness h = _Harness();

      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.fetched, <Uri>[_programInfoViewUri]);
      expect(h.lookups, isEmpty);
      expect(h.starter.acceptsMessages, isTrue);
    });

    test('looks up the view URI when program info had none (#654)', () async {
      final _Harness h = _Harness();

      await h.starter.onTimeshiftDetected(null);

      expect(h.lookups, <String>['lv1']);
      expect(h.fetched, <Uri>[Uri.parse('https://example.com/lv1')]);
    });

    test('starts the fetch for an ended program known only from its watch '
        'page, and reports why when it cannot be watched (#1069)', () async {
      // A programinfo 404 whose watch page says the program ended reaches
      // the starter as a detection without a view URI and without any
      // other program info.
      final _Harness watchable = _Harness();
      await watchable.starter.onTimeshiftDetected(null);

      final _Harness notWatchable = _Harness()
        ..lookUp = (String lv) async => const TimeshiftViewUriResult.failed(
          TimeshiftViewUriFailure.notWatchable,
        );
      await notWatchable.starter.onTimeshiftDetected(null);

      expect(watchable.fetched, <Uri>[Uri.parse('https://example.com/lv1')]);
      expect(watchable.reason, isNull);
      expect(notWatchable.fetched, isEmpty);
      expect(notWatchable.reason, TimeshiftUnavailableReason.notWatchable);
    });

    for (final (
          TimeshiftViewUriFailure failure,
          TimeshiftUnavailableReason reason,
        )
        in <(TimeshiftViewUriFailure, TimeshiftUnavailableReason)>[
          (
            TimeshiftViewUriFailure.notLoggedIn,
            TimeshiftUnavailableReason.notLoggedIn,
          ),
          (
            TimeshiftViewUriFailure.notWatchable,
            TimeshiftUnavailableReason.notWatchable,
          ),
          (
            TimeshiftViewUriFailure.watchPageUnavailable,
            TimeshiftUnavailableReason.failed,
          ),
          (
            TimeshiftViewUriFailure.sessionFailed,
            TimeshiftUnavailableReason.failed,
          ),
          (TimeshiftViewUriFailure.timedOut, TimeshiftUnavailableReason.failed),
        ]) {
      test('keeps the reason when the lookup fails with ${failure.name}, and '
          'does not fetch', () async {
        final _Harness h = _Harness()
          ..lookUp = (String lv) async =>
              TimeshiftViewUriResult.failed(failure);

        await h.starter.onTimeshiftDetected(null);

        expect(h.reason, reason);
        expect(h.fetched, isEmpty);
      });
    }

    test('reports a lookup that throws as a failed fetch', () async {
      final _Harness h = _Harness()
        ..lookUp = (String lv) async => throw StateError('storage failed');

      await h.starter.onTimeshiftDetected(null);

      expect(h.reason, TimeshiftUnavailableReason.failed);
      expect(h.fetched, isEmpty);
    });

    test('clears the reason on every new connection, and reports it again '
        'when the same program still cannot be watched', () async {
      final _Harness h = _Harness()
        ..lookUp = (String lv) async => const TimeshiftViewUriResult.failed(
          TimeshiftViewUriFailure.notWatchable,
        );
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(null);
      expect(h.reason, TimeshiftUnavailableReason.notWatchable);

      // Opening the same program again.
      final Future<void> reopening = h.starter.onProgramChanged('lv1');
      expect(h.reason, isNull);
      await reopening;
      await h.starter.onTimeshiftDetected(null);
      expect(h.reason, TimeshiftUnavailableReason.notWatchable);

      // Another program never shows this one's reason.
      h.lv = 'lv2';
      final Future<void> switching = h.starter.onProgramChanged('lv2');
      expect(h.reason, isNull);
      await switching;
    });

    test('keeps the reason when the user stops watching', () async {
      final _Harness h = _Harness()..starter.onLoginRequired();

      await h.starter.onUserStopped();

      expect(h.reason, TimeshiftUnavailableReason.notLoggedIn);
    });

    test('clears the reason when a fetch starts', () async {
      final _Harness h = _Harness()..starter.onLoginRequired();
      TimeshiftUnavailableReason? reasonDuringFetch =
          TimeshiftUnavailableReason.failed;
      h.fetchHook = (Uri uri) async => reasonDuringFetch = h.reason;

      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.fetched, hasLength(1));
      expect(reasonDuringFetch, isNull);
    });

    test('asks for a login when the program info needs one (#1064)', () {
      final _Harness h = _Harness()..starter.onLoginRequired();

      expect(h.reason, TimeshiftUnavailableReason.notLoggedIn);
      expect(h.unsupportedDialogs, 0);
    });

    test('ignores a login requirement while no program is open, after live '
        'streaming, and after dispose', () {
      final _Harness closed = _Harness()..lv = '';
      closed.starter.onLoginRequired();
      expect(closed.reason, isNull);

      final _Harness live = _Harness()..streamedLive = true;
      live.starter.onLoginRequired();
      expect(live.reason, isNull);

      final _Harness disposed = _Harness()..starter.dispose();
      expect(disposed.starter.onLoginRequired, returnsNormally);
    });

    test('shows the unsupported notice for a login requirement when '
        'disabled', () {
      final _Harness h = _Harness(enabled: false)..starter.onLoginRequired();

      expect(h.unsupportedDialogs, 1);
      expect(h.reason, isNull);
    });

    test('runs only one lookup at a time for the same program', () async {
      final Completer<TimeshiftViewUriResult> pending =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => pending.future;

      final Future<void> first = h.starter.onTimeshiftDetected(null);
      await h.starter.onTimeshiftDetected(null);
      pending.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/a')),
      );
      await first;

      expect(h.lookups, hasLength(1));
      expect(h.fetched, hasLength(1));
    });

    test('drops a lookup result after the user switched programs', () async {
      final Completer<TimeshiftViewUriResult> pending =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => pending.future;
      await h.starter.onProgramChanged('lv1');

      final Future<void> detecting = h.starter.onTimeshiftDetected(null);
      h.lv = 'lv2';
      await h.starter.onProgramChanged('lv2');
      pending.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/a')),
      );
      await detecting;

      expect(h.fetched, isEmpty);
      expect(h.reason, isNull);
    });

    test('drops a lookup result after switching away and back to the same '
        'program', () async {
      final Completer<TimeshiftViewUriResult> first =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => first.future;
      await h.starter.onProgramChanged('lv1');
      final Future<void> detecting = h.starter.onTimeshiftDetected(null);

      h.lv = 'lv2';
      await h.starter.onProgramChanged('lv2');
      h.lv = 'lv1';
      await h.starter.onProgramChanged('lv1');
      first.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/old')),
      );
      await detecting;

      expect(h.fetched, isEmpty);
      expect(h.reason, isNull);
    });

    test('drops a lookup result after dispose', () async {
      final Completer<TimeshiftViewUriResult> pending =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => pending.future;
      final Future<void> detecting = h.starter.onTimeshiftDetected(null);

      h.starter.dispose();
      pending.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/a')),
      );
      await detecting;

      expect(h.fetched, isEmpty);
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(h.fetched, isEmpty);
    });

    test('stops the fetch when the user stops watching, keeping what was '
        'fetched (#645)', () async {
      final _Harness h = _Harness();
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      final int resetsBefore = h.resets;

      await h.starter.onUserStopped();

      expect(h.cancels, 1);
      expect(h.resets, resetsBefore);
      expect(h.starter.acceptsMessages, isTrue);
    });

    test('drops a lookup result after the user stopped watching, and looks '
        'up again when the program is opened again (#645)', () async {
      final Completer<TimeshiftViewUriResult> first =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => first.future;
      await h.starter.onProgramChanged('lv1');
      final Future<void> detecting = h.starter.onTimeshiftDetected(null);

      await h.starter.onUserStopped();
      first.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/old')),
      );
      await detecting;

      expect(h.fetched, isEmpty);
      expect(h.reason, isNull);

      h.lookUp = (String lv) async =>
          TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/new'));
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(null);

      expect(h.lookups, <String>['lv1', 'lv1']);
      expect(h.fetched, <Uri>[Uri.parse('https://example.com/new')]);
    });

    test('a failing stop is logged, not thrown (#645)', () async {
      final _Harness h = _Harness()
        ..cancelHook = () async => throw StateError('reset refused');

      await expectLater(h.starter.onUserStopped(), completes);
      expect(h.cancels, 1);
    });

    test(
      'a failing reset is logged, not thrown, and detection goes on',
      () async {
        final _Harness h = _Harness()
          ..resetHook = () async => throw StateError('client running');

        await h.starter.onProgramChanged('lv1');
        await h.starter.onTimeshiftDetected(_programInfoViewUri);

        expect(h.resets, 1);
        expect(h.fetched, <Uri>[_programInfoViewUri]);
      },
    );

    test('resets the fetch state only when the program changes', () async {
      final _Harness h = _Harness();
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(h.status, TimeshiftFetchStatus.paused);

      // Reconnecting to the same program keeps the fetched state.
      await h.starter.onProgramChanged('lv1');
      expect(h.resets, 1);
      expect(h.status, TimeshiftFetchStatus.paused);

      // A different program starts from idle and can fetch again.
      h.lv = 'lv2';
      await h.starter.onProgramChanged('lv2');
      expect(h.resets, 2);
      expect(h.starter.acceptsMessages, isFalse);
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(h.fetched, hasLength(2));
    });

    test('drops messages of a program the user has left', () async {
      final _Harness h = _Harness();
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(h.starter.acceptsMessages, isTrue);

      h.lv = 'lv2';

      expect(h.starter.acceptsMessages, isFalse);
    });

    test(
      'skips silently when the connection was streaming live (#1017)',
      () async {
        final _Harness h = _Harness()..streamedLive = true;

        await h.starter.onTimeshiftDetected(null);

        expect(h.lookups, isEmpty);
        expect(h.fetched, isEmpty);
        expect(h.reason, isNull);
        expect(h.unsupportedDialogs, 0);
      },
    );

    test(
      'drops a lookup result when live streaming started meanwhile',
      () async {
        final Completer<TimeshiftViewUriResult> pending =
            Completer<TimeshiftViewUriResult>();
        final _Harness h = _Harness()..lookUp = (String lv) => pending.future;

        final Future<void> detecting = h.starter.onTimeshiftDetected(null);
        h.streamedLive = true;
        pending.complete(
          TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/a')),
        );
        await detecting;

        expect(h.fetched, isEmpty);
      },
    );

    test('skips the program info view URI too when the connection was '
        'streaming live (#1049)', () async {
      final _Harness h = _Harness()..streamedLive = true;

      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.fetched, isEmpty);
      expect(h.lookups, isEmpty);
      expect(h.starter.acceptsMessages, isFalse);
    });

    test('fetches after reconnecting to a program skipped while streaming '
        'live (#1049)', () async {
      final _Harness h = _Harness()..streamedLive = true;
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(h.fetched, isEmpty);

      // Reconnecting starts a new connection that has not streamed live.
      h.streamedLive = false;
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.fetched, <Uri>[_programInfoViewUri]);
      expect(h.starter.acceptsMessages, isTrue);
    });

    test('does not fetch when a fetch started during the lookup', () async {
      final Completer<TimeshiftViewUriResult> pending =
          Completer<TimeshiftViewUriResult>();
      final _Harness h = _Harness()..lookUp = (String lv) => pending.future;

      final Future<void> detecting = h.starter.onTimeshiftDetected(null);
      h.status = TimeshiftFetchStatus.fetching;
      pending.complete(
        TimeshiftViewUriResult.resolved(Uri.parse('https://example.com/a')),
      );
      await detecting;

      expect(h.fetched, isEmpty);
    });

    test('waits for a pending program-switch reset before deciding', () async {
      final Completer<void> resetDone = Completer<void>();
      final _Harness h = _Harness()..status = TimeshiftFetchStatus.completed;
      h.resetHook = () => resetDone.future;
      final Future<void> switching = h.starter.onProgramChanged('lv1');

      // Detected while the previous program is still being reset.
      final Future<void> detecting = h.starter.onTimeshiftDetected(
        _programInfoViewUri,
      );
      resetDone.complete();
      await switching;
      await detecting;

      expect(h.fetched, <Uri>[_programInfoViewUri]);
    });

    test('waits for a pending stop before deciding when the program is '
        'opened again at once (#645)', () async {
      final Completer<void> stopDone = Completer<void>();
      final _Harness h = _Harness()..status = TimeshiftFetchStatus.fetching;
      h.cancelHook = () async {
        await stopDone.future;
        h.status = TimeshiftFetchStatus.idle;
      };
      final Future<void> stopping = h.starter.onUserStopped();

      // Opened again while the stopped fetch is still winding down.
      final Future<void> detecting = h.starter.onTimeshiftDetected(
        _programInfoViewUri,
      );
      stopDone.complete();
      await stopping;
      await detecting;

      expect(h.fetched, <Uri>[_programInfoViewUri]);
    });

    test('still waits for a program switch\'s reset when the user leaves '
        'and opens the program again before it finishes (#645)', () async {
      final Completer<void> resetDone = Completer<void>();
      final _Harness h = _Harness()..status = TimeshiftFetchStatus.paused;
      h.resetHook = () => resetDone.future;
      h.lv = 'lvB';
      final Future<void> switching = h.starter.onProgramChanged('lvB');

      // The stop of the fetch finishes at once; the reset is still running.
      final Future<void> stopping = h.starter.onUserStopped();
      await Future<void>.delayed(Duration.zero);
      await h.starter.onProgramChanged('lvB');
      final Future<void> detecting = h.starter.onTimeshiftDetected(
        _programInfoViewUri,
      );
      resetDone.complete();
      await switching;
      await stopping;
      await detecting;

      expect(h.fetched, <Uri>[_programInfoViewUri]);
    });

    test('does not start the previous program\'s fetch when the program '
        'switches again during a pending reset', () async {
      final Completer<void> resetDone = Completer<void>();
      final _Harness h = _Harness();
      h.resetHook = () => resetDone.future;
      h.lv = 'lvB';
      final Future<void> switchingToB = h.starter.onProgramChanged('lvB');

      // B's program info arrives while the reset for B is still running.
      final Uri uriB = Uri.parse('https://example.com/b');
      final Future<void> detectingB = h.starter.onTimeshiftDetected(uriB);
      // The user moves on to C before the reset finishes.
      h.lv = 'lvC';
      h.resetHook = null;
      final Future<void> switchingToC = h.starter.onProgramChanged('lvC');
      resetDone.complete();
      await switchingToB;
      await switchingToC;
      await detectingB;

      expect(h.fetched, isEmpty);
      expect(h.starter.acceptsMessages, isFalse);
    });

    test('keeps going when the initial fetch throws', () async {
      final _Harness h = _Harness()
        ..fetchHook = (Uri uri) async => throw StateError('network');

      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.fetched, <Uri>[_programInfoViewUri]);
    });

    test('raises the timeline capacity before the first fetch, keeps it on a '
        'stop and a reconnect, and returns to the live capacity on a program '
        'switch (#1068)', () async {
      final _Harness h = _Harness();
      final List<int> capacityAtFetch = <int>[];
      h.fetchHook = (Uri _) async => capacityAtFetch.add(h.timeline.capacity);
      await h.starter.onProgramChanged('lv1');

      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      expect(capacityAtFetch, <int>[timeshiftTimelineCapacity]);

      await h.starter.onUserStopped();
      // The select screen sets the live capacity on every connect.
      h.timeline.setCapacity(_Harness.liveCapacity);
      await h.starter.onProgramChanged('lv1');
      expect(h.timeline.capacity, timeshiftTimelineCapacity);

      h.lv = 'lv2';
      // Not awaited: live comments may arrive before the reset finishes.
      final Future<void> switched = h.starter.onProgramChanged('lv2');
      expect(h.timeline.capacity, _Harness.liveCapacity);
      await switched;
    });

    test('returns to the live capacity even when the reset for a program '
        'switch fails (#1068)', () async {
      final _Harness h = _Harness();
      await h.starter.onProgramChanged('lv1');
      await h.starter.onTimeshiftDetected(_programInfoViewUri);
      h.resetHook = () async => throw StateError('reset failed');

      h.lv = 'lv2';
      await h.starter.onProgramChanged('lv2');

      expect(h.timeline.capacity, _Harness.liveCapacity);
    });

    test('keeps the live capacity when nothing is fetched (#1068)', () async {
      final _Harness live = _Harness()..streamedLive = true;
      await live.starter.onTimeshiftDetected(_programInfoViewUri);
      final _Harness disabled = _Harness(enabled: false);
      await disabled.starter.onTimeshiftDetected(_programInfoViewUri);
      final _Harness unavailable = _Harness()
        ..lookUp = (String lv) async => const TimeshiftViewUriResult.failed(
          TimeshiftViewUriFailure.notWatchable,
        );
      await unavailable.starter.onTimeshiftDetected(null);

      for (final _Harness h in <_Harness>[live, disabled, unavailable]) {
        expect(h.fetched, isEmpty);
        expect(h.timeline.capacity, _Harness.liveCapacity);
      }
    });

    test('ignores detection while no program is open', () async {
      final _Harness h = _Harness()..lv = '';

      await h.starter.onTimeshiftDetected(null);

      expect(h.lookups, isEmpty);
      expect(h.fetched, isEmpty);
    });

    test('skips while a fetch is already running or done', () async {
      final _Harness h = _Harness()..status = TimeshiftFetchStatus.completed;

      await h.starter.onTimeshiftDetected(null);

      expect(h.lookups, isEmpty);
      expect(h.fetched, isEmpty);
    });

    test(
      'shows the unsupported notice instead of fetching when disabled',
      () async {
        final _Harness h = _Harness(enabled: false);

        await h.starter.onTimeshiftDetected(_programInfoViewUri);

        expect(h.unsupportedDialogs, 1);
        expect(h.fetched, isEmpty);
        expect(h.lookups, isEmpty);
      },
    );

    test('shows no unsupported notice when disabled and the connection was '
        'streaming live (#1049)', () async {
      final _Harness h = _Harness(enabled: false)..streamedLive = true;

      await h.starter.onTimeshiftDetected(_programInfoViewUri);

      expect(h.unsupportedDialogs, 0);
      expect(h.fetched, isEmpty);
      expect(h.lookups, isEmpty);
    });
  });
}
