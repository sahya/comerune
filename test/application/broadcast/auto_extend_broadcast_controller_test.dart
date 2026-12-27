import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_broadcast_controller.dart';
import 'package:comerune/application/broadcast/broadcast_extension_guard.dart';
import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/follow_program.dart';

final DateTime _start = DateTime.utc(2026, 1, 1, 12);

const Duration _thirtyMinutes = Duration(minutes: 30);

void main() {
  group('AutoExtendBroadcastController', () {
    test('does nothing when disabled', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update(enabled: false);
        async.elapse(const Duration(hours: 1));

        expect(server.reads, 0);
        expect(server.sends, isEmpty);
        expect(host.messages, isEmpty);
        expect(host.updatedEnds, isEmpty);
        expect(host.controller.hasScheduledTimerForTesting, isFalse);
      });
    });

    test('reads the program 4 min 40 s before the end, then extends it', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 25, seconds: 19));
        expect(server.reads, 0);
        expect(server.sends, isEmpty);

        async.elapse(const Duration(seconds: 1));
        expect(server.reads, 1);
        expect(server.sends, hasLength(1));
        expect(server.sends.single.programId, 'lv1');
        expect(server.sends.single.userSession, 'sess');
        expect(server.sends.single.minutes, 30);
      });
    });

    test('success: emits success message and bubbles new endAt upstream', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 26));

        expect(host.updatedEnds, hasLength(1));
        expect(
          host.updatedEnds.single.isAtSameMomentAs(
            _start.add(const Duration(minutes: 60)),
          ),
          isTrue,
        );
        expect(host.messages, hasLength(1));
        expect(host.messages.single.type, AppMessageType.notification);
        expect(
          host.messages.single.id.startsWith(
            kSystemAutoExtendSuccessMessageIdPrefix,
          ),
          isTrue,
        );
        expect(host.messages.single.content, contains('+30 分'));
      });
    });

    test('after a success, extends once more before the new end', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 55));
        expect(server.sends, hasLength(1));

        async.elapse(const Duration(minutes: 1));
        expect(server.sends, hasLength(2));
        expect(server.endAt, _start.add(const Duration(minutes: 90)));
        expect(host.contents, <String>['成功 +30 分', '成功 +30 分']);
      });
    });

    test('goes on when the host fails to take a message', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server)..throwsOnMessage = true;

        host.update();
        async.elapse(const Duration(minutes: 26));
        expect(server.sends, hasLength(1));

        host.throwsOnMessage = false;
        async.elapse(const Duration(minutes: 30));
        expect(server.sends, hasLength(2));
        expect(host.contents, <String>['成功 +30 分']);
      });
    });

    test('disable cancels any scheduled timer', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        expect(host.controller.hasScheduledTimerForTesting, isTrue);

        host.update(enabled: false);
        expect(host.controller.hasScheduledTimerForTesting, isFalse);

        async.elapse(const Duration(hours: 1));
        expect(server.sends, isEmpty);
      });
    });

    test('endAt update reschedules the timer', () {
      // Mimics the manual-extend feedback loop: host updates endAt,
      // controller re-schedules.
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 10));
        server.endAt = _start.add(const Duration(minutes: 60));
        host.update(endAt: server.endAt);

        async.elapse(const Duration(minutes: 45));
        expect(server.reads, 0);

        async.elapse(const Duration(minutes: 1));
        expect(server.sends, hasLength(1));
      });
    });

    test('past threshold endAt checks immediately', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async)
          ..endAt = _start.add(const Duration(minutes: 1));
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(Duration.zero);

        expect(server.sends, hasLength(1));
      });
    });

    test('pause cancels timer; resume re-schedules', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        host.controller.pause();
        expect(host.controller.hasScheduledTimerForTesting, isFalse);

        async.elapse(const Duration(minutes: 27));
        expect(server.reads, 0);
        expect(server.sends, isEmpty);

        host.controller.resume();
        async.elapse(Duration.zero);
        expect(server.sends, hasLength(1));
      });
    });

    test('dispose cancels in-flight timer and prevents future calls', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        host.update();
        host.controller.dispose();
        async.elapse(const Duration(minutes: 27));
        host.update();
        async.elapse(Duration.zero);

        expect(server.reads, 0);
        expect(server.sends, isEmpty);
      });
    });

    test('null endAt or empty programId/userSession skips scheduling', () {
      fakeAsync((FakeAsync async) {
        final _Server server = _Server(async);
        final _Host host = _Host(async, server);

        // No endAt yet (FollowProgram still loading).
        host.controller.update(
          enabled: true,
          programId: 'lv1',
          userSession: 'sess',
          endAt: null,
        );
        expect(host.controller.hasScheduledTimerForTesting, isFalse);

        // No session yet.
        host.update(userSession: '');
        expect(host.controller.hasScheduledTimerForTesting, isFalse);

        // No programId.
        host.update(programId: '');
        expect(host.controller.hasScheduledTimerForTesting, isFalse);

        async.elapse(const Duration(hours: 1));
        expect(server.sends, isEmpty);
      });
    });

    group('checks the program before sending (Issue #888)', () {
      test('does not send when the server says it was extended already', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          final _Host host = _Host(async, server);

          host.update();
          server.endAt = _start.add(const Duration(minutes: 60));
          async.elapse(const Duration(minutes: 55));

          expect(server.reads, 1);
          expect(server.sends, isEmpty);
          expect(host.messages, isEmpty);

          // The next one is due before the end the server reported.
          async.elapse(const Duration(minutes: 1));
          expect(server.sends, hasLength(1));
        });
      });

      test('does not send for a program that is not on air', () {
        for (final ProgramStatus? status in <ProgramStatus?>[
          ProgramStatus.ended,
          ProgramStatus.reserved,
          null,
        ]) {
          fakeAsync((FakeAsync async) {
            final _Server server = _Server(async)..status = status;
            final _Host host = _Host(async, server);

            host.update();
            async.elapse(const Duration(hours: 1));

            expect(server.reads, greaterThan(0), reason: '$status');
            expect(server.sends, isEmpty, reason: '$status');
            // An ended program needs no notice; the others were not extended.
            expect(
              host.contents,
              status == ProgramStatus.ended ? isEmpty : <String>['失敗'],
              reason: '$status',
            );
          });
        }
      });

      test('keeps reading when it fails, and tells 1 min before the end', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)..isReadable = false;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 28, seconds: 49));
          expect(server.reads, 7);
          expect(host.messages, isEmpty);

          async.elapse(const Duration(seconds: 31));
          expect(server.reads, 9);
          expect(host.contents, <String>['失敗']);
          expect(
            host.messages.single.id.startsWith(
              kSystemAutoExtendFailureMessageIdPrefix,
            ),
            isTrue,
          );

          async.elapse(const Duration(hours: 1));
          expect(server.sends, isEmpty);
          expect(host.messages, hasLength(1));
        });
      });

      test('sends once the program can be read again', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)..isReadable = false;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26));
          server.isReadable = true;
          async.elapse(const Duration(minutes: 1));

          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('does not rely on missing or odd times', () {
        final Map<String, void Function(_Server server)> cases =
            <String, void Function(_Server server)>{
              'no end time': (_Server s) => s.reportsEndAt = false,
              'no server time': (_Server s) => s.reportsServerTime = false,
              'end before begin': (_Server s) =>
                  s.beginAt = _start.add(const Duration(hours: 2)),
              'more than a day left': (_Server s) =>
                  s.endAt = _start.add(const Duration(days: 3)),
            };
        cases.forEach((String name, void Function(_Server server) breakIt) {
          fakeAsync((FakeAsync async) {
            final _Server server = _Server(async);
            final _Host host = _Host(async, server);

            host.update();
            breakIt(server);
            async.elapse(const Duration(hours: 1));

            expect(server.sends, isEmpty, reason: name);
            expect(host.contents, <String>['失敗'], reason: name);
          });
        });
      });

      test('a device clock that is 10 min fast does not send early', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          final _Host host = _Host(
            async,
            server,
            clockError: const Duration(minutes: 10),
          );

          host.update();
          async.elapse(const Duration(minutes: 25, seconds: 19));
          expect(server.reads, 1);
          expect(server.sends, isEmpty);

          async.elapse(const Duration(seconds: 1));
          expect(server.sends, hasLength(1));
        });
      });
    });

    group('does not extend twice (Issue #888)', () {
      test('lost response, but extended: sends once', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) {
              s.extend();
              return _unknown;
            };
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26));
          expect(host.contents, <String>['成功 +30 分']);
          expect(host.updatedEnds, <DateTime>[server.endAt]);

          async.elapse(const Duration(minutes: 29));
          expect(server.sends, hasLength(1));
        });
      });

      test('extended, but the server shows it only on the second read', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) {
              Timer(const Duration(seconds: 45), s.extend);
              return _unknown;
            };
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 55));

          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('unknown and not extended: sends once more after two reads', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          server.respond = (_Server s) =>
              s.sends.length == 1 ? _unknown : s.extendAndAccept();
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26, seconds: 19));
          expect(server.sends, hasLength(1));
          expect(server.reads, 2);

          async.elapse(const Duration(seconds: 1));
          expect(server.reads, 3);
          expect(server.sends, hasLength(2));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('unknown every time: sends twice at most, then says so', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) => _unknown;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 29));

          expect(server.sends, hasLength(2));
          expect(host.contents, <String>['確認できません']);

          // Neither toggling the Switch nor coming back sends it again.
          host.update(enabled: false);
          host.update();
          host.controller.pause();
          host.controller.resume();
          async.elapse(const Duration(seconds: 30));
          expect(server.sends, hasLength(2));
          expect(host.contents, hasLength(1));
        });
      });

      test('an exception from the repository counts as unknown', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) {
              s.extend();
              throw StateError('boom');
            };
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 55));

          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('accepted without an end time is never sent again', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) =>
                const BroadcastControlResult(success: true);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26));
          expect(host.messages, isEmpty);

          async.elapse(const Duration(minutes: 3));
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['確認できません']);
        });
      });

      test('a refusal is reported without trying again', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) => _refused;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 29));
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['失敗']);

          // Nothing was applied, so the user may try again.
          host.update(enabled: false);
          host.update();
          async.elapse(Duration.zero);
          expect(server.sends, hasLength(2));
        });
      });

      test('a refusal after an unknown result does not count as failed', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          server.respond = (_Server s) =>
              s.sends.length == 1 ? _unknown : _refused;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 29));

          expect(server.sends, hasLength(2));
          expect(host.contents, <String>['確認できません']);
        });
      });

      test('a request that never left the device is sent again', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          server.respond = (_Server s) => s.sends.length <= 3
              ? const BroadcastControlResult(
                  success: false,
                  outcome: BroadcastControlOutcome.notSent,
                )
              : s.extendAndAccept();
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 27));

          expect(server.sends, hasLength(4));
          expect(server.reads, 4);
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('an out-of-date end time after a success does not send', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26));
          expect(server.sends, hasLength(1));

          // Both the host and the server go back to the time before it.
          server.endAt = _start.add(_thirtyMinutes);
          host.update();
          host.controller.pause();
          host.controller.resume();
          async.elapse(const Duration(minutes: 3));

          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('a manual extension the server does not show yet is respected', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 25));
          host.update(endAt: _start.add(const Duration(minutes: 60)));
          host.update(endAt: _start.add(_thirtyMinutes));
          host.controller.pause();
          host.controller.resume();
          async.elapse(const Duration(minutes: 4));

          expect(server.sends, isEmpty);
        });
      });

      test('opening the screen again while the result is unknown', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..respond = (_Server s) {
              Timer(const Duration(seconds: 45), s.extend);
              return _unknown;
            };
          final _Host first = _Host(async, server);
          first.update();
          async.elapse(const Duration(minutes: 25, seconds: 21));
          expect(server.sends, hasLength(1));

          // Opened again and again: reads right after the sending must not
          // add up to "not extended".
          _Host current = first;
          for (int i = 0; i < 5; i++) {
            current.controller.dispose();
            current = _Host(async, server, guard: first.controller.guard);
            // Until the screen knows that the user is the broadcaster.
            current.update(enabled: false);
            async.elapse(const Duration(milliseconds: 500));
            current.update();
            async.elapse(const Duration(milliseconds: 500));
          }
          expect(server.sends, hasLength(1));

          async.elapse(const Duration(minutes: 5));
          expect(server.sends, hasLength(1));
          expect(first.messages, isEmpty);
          expect(current.contents, <String>['成功 +30 分']);
        });
      });

      test('a response that arrives after the screen was closed', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..latency = const Duration(seconds: 90);
          final _Host first = _Host(async, server);
          first.update();
          async.elapse(const Duration(minutes: 25, seconds: 21));
          first.controller.dispose();

          final _Host second = _Host(
            async,
            server,
            guard: first.controller.guard,
          );
          second.update();
          async.elapse(const Duration(minutes: 3));

          expect(server.sends, hasLength(1));
          expect(first.messages, isEmpty);
          expect(second.contents, <String>['成功 +30 分']);
        });
      });

      test('a result is told even when paused or switched OFF meanwhile', () {
        for (final bool isPause in <bool>[true, false]) {
          fakeAsync((FakeAsync async) {
            final _Server server = _Server(async)
              ..latency = const Duration(seconds: 5);
            final _Host host = _Host(async, server);

            host.update();
            async.elapse(const Duration(minutes: 25, seconds: 21));
            if (isPause) {
              host.controller.pause();
            } else {
              host.update(enabled: false);
            }
            async.elapse(const Duration(minutes: 1));
            expect(host.contents, <String>['成功 +30 分']);
            expect(host.updatedEnds, hasLength(1));

            if (isPause) {
              host.controller.resume();
            } else {
              host.update();
            }
            async.elapse(const Duration(minutes: 28));
            expect(server.sends, hasLength(1));
            expect(host.messages, hasLength(1));
          });
        }
      });

      test('switching OFF before the result is known tells the user so', () {
        // Before the response, and between two reads after it.
        for (final int seconds in <int>[1, 10]) {
          fakeAsync((FakeAsync async) {
            final _Server server = _Server(async)
              ..latency = const Duration(seconds: 5)
              ..respond = (_Server s) => _unknown;
            final _Host host = _Host(async, server);

            host.update();
            async.elapse(Duration(minutes: 25, seconds: 20 + seconds));
            host.update(enabled: false);
            async.elapse(const Duration(seconds: 5));
            expect(host.contents, <String>['確認できません']);

            host.update();
            async.elapse(const Duration(minutes: 4));
            expect(server.sends, hasLength(1));
            expect(host.messages, hasLength(1));
          });
        }
      });

      test('an unknown result is looked up on return', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..latency = const Duration(seconds: 5)
            ..respond = (_Server s) {
              s.extend();
              return _unknown;
            };
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 25, seconds: 21));
          host.controller.pause();
          async.elapse(const Duration(minutes: 1));
          expect(host.messages, isEmpty);

          host.controller.resume();
          async.elapse(Duration.zero);
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('switching the program drops the answer for the old one', () {
        fakeAsync((FakeAsync async) {
          final _Server server = _Server(async)
            ..readLatency = const Duration(seconds: 5);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 25, seconds: 21));
          expect(server.reads, 1);
          host.update(
            programId: 'lv2',
            endAt: _start.add(const Duration(hours: 3)),
          );
          async.elapse(const Duration(minutes: 1));

          expect(server.sends, isEmpty);
        });
      });
    });
  });
}

const BroadcastControlResult _unknown = BroadcastControlResult(
  success: false,
  errorCode: BroadcastControlErrorCode.networkError,
);

const BroadcastControlResult _refused = BroadcastControlResult(
  success: false,
  errorCode: BroadcastControlErrorCode.forbidden,
  outcome: BroadcastControlOutcome.rejected,
);

/// A program on a fake server: answers both the reading of the program and
/// the extension.
class _Server extends BroadcastControlRepository {
  _Server(this._async);

  final FakeAsync _async;

  DateTime endAt = _start.add(_thirtyMinutes);
  DateTime beginAt = _start.subtract(_thirtyMinutes);
  ProgramStatus? status = ProgramStatus.onAir;
  bool isReadable = true;
  bool reportsEndAt = true;
  bool reportsServerTime = true;
  Duration readLatency = Duration.zero;
  Duration latency = Duration.zero;

  BroadcastControlResult Function(_Server server) respond = (_Server s) =>
      s.extendAndAccept();

  int reads = 0;
  final List<({String programId, String userSession, int minutes})> sends =
      <({String programId, String userSession, int minutes})>[];

  void extend() => endAt = endAt.add(_thirtyMinutes);

  BroadcastControlResult extendAndAccept() {
    extend();
    return BroadcastControlResult(
      success: true,
      endTime: endAt.millisecondsSinceEpoch ~/ 1000,
    );
  }

  Future<ProgramInfo> read({
    required String programId,
    required String userSession,
  }) async {
    reads += 1;
    if (readLatency > Duration.zero) {
      await Future<void>.delayed(readLatency);
    }
    if (!isReadable) {
      throw TimeoutException('unreadable');
    }
    return ProgramInfo(
      viewUri: Uri.parse('https://example.invalid/view'),
      programStatus: status,
      beginAt: beginAt,
      endAt: reportsEndAt ? endAt : null,
      serverTime: reportsServerTime ? _start.add(_async.elapsed) : null,
    );
  }

  @override
  Future<BroadcastControlResult> extendBroadcast({
    required String programId,
    required String userSession,
    int minutes = 30,
  }) async {
    sends.add((
      programId: programId,
      userSession: userSession,
      minutes: minutes,
    ));
    if (latency > Duration.zero) {
      await Future<void>.delayed(latency);
    }
    return respond(this);
  }
}

/// The comment screen's side: owns a controller and records what it reports.
class _Host {
  _Host(
    FakeAsync async,
    _Server server, {
    BroadcastExtensionGuard? guard,
    Duration clockError = Duration.zero,
  }) {
    controller = AutoExtendBroadcastController(
      repository: server,
      guard: guard ?? BroadcastExtensionGuard(readProgramInfo: server.read),
      emitMessage: (AppMessage message) {
        if (throwsOnMessage) {
          throw StateError('no timeline');
        }
        messages.add(message);
      },
      onEndTimeUpdated: updatedEnds.add,
      successMessageBuilder: (int minutes) => '成功 +$minutes 分',
      failureMessage: '失敗',
      unconfirmedMessage: '確認できません',
      clock: () => _start.add(async.elapsed).add(clockError),
    );
    addTearDown(controller.dispose);
    _endAt = server.endAt;
  }

  late final AutoExtendBroadcastController controller;
  late final DateTime _endAt;
  bool throwsOnMessage = false;
  final List<AppMessage> messages = <AppMessage>[];
  final List<DateTime> updatedEnds = <DateTime>[];

  List<String> get contents =>
      messages.map((AppMessage message) => message.content).toList();

  /// Without [endAt], passes the end time from before any extension, as a host
  /// that refreshes late would.
  void update({
    bool enabled = true,
    String programId = 'lv1',
    String userSession = 'sess',
    DateTime? endAt,
  }) {
    controller.update(
      enabled: enabled,
      programId: programId,
      userSession: userSession,
      endAt: endAt ?? _endAt,
    );
  }
}
