import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_broadcast_controller.dart';
import 'package:comerune/application/broadcast/auto_extend_status.dart';
import 'package:comerune/application/broadcast/broadcast_extension_guard.dart';
import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/follow_program.dart';

import '../../helpers/fake_broadcast_server.dart';

const Duration _thirtyMinutes = Duration(minutes: 30);

void main() {
  group('AutoExtendBroadcastController', () {
    test('does nothing when disabled', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async);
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
        final FakeBroadcastServer server = FakeBroadcastServer(async);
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
        final FakeBroadcastServer server = FakeBroadcastServer(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 26));

        expect(host.updatedEnds, hasLength(1));
        expect(
          host.updatedEnds.single.isAtSameMomentAs(
            fakeBroadcastStart.add(const Duration(minutes: 60)),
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
        final FakeBroadcastServer server = FakeBroadcastServer(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 55));
        expect(server.sends, hasLength(1));

        async.elapse(const Duration(minutes: 1));
        expect(server.sends, hasLength(2));
        expect(
          server.endAt,
          fakeBroadcastStart.add(const Duration(minutes: 90)),
        );
        expect(host.contents, <String>['成功 +30 分', '成功 +30 分']);
      });
    });

    test('goes on when the host fails to take a message', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async);
        final _Host host = _Host(async, server)..throwsOnMessage = true;

        host.update();
        async.elapse(const Duration(minutes: 26));
        expect(server.sends, hasLength(1));
        // Heard before the message, so a notification still comes (Issue #888).
        expect(host.results.single.outcome, AutoExtendOutcome.extended);
        expect(host.results.single.minutes, 30);
        expect(
          host.results.single.endAt!.isAtSameMomentAs(server.endAt),
          isTrue,
        );

        host.throwsOnMessage = false;
        async.elapse(const Duration(minutes: 30));
        expect(server.sends, hasLength(2));
        expect(host.contents, <String>['成功 +30 分']);
      });
    });

    test('disable cancels any scheduled timer', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async);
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
        final FakeBroadcastServer server = FakeBroadcastServer(async);
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(const Duration(minutes: 10));
        server.endAt = fakeBroadcastStart.add(const Duration(minutes: 60));
        host.update(endAt: server.endAt);

        async.elapse(const Duration(minutes: 45));
        expect(server.reads, 0);

        async.elapse(const Duration(minutes: 1));
        expect(server.sends, hasLength(1));
      });
    });

    test('past threshold endAt checks immediately', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async)
          ..endAt = fakeBroadcastStart.add(const Duration(minutes: 1));
        final _Host host = _Host(async, server);

        host.update();
        async.elapse(Duration.zero);

        expect(server.sends, hasLength(1));
      });
    });

    test('pause cancels timer; resume re-schedules', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async);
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
        final FakeBroadcastServer server = FakeBroadcastServer(async);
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

    test('empty programId/userSession skips scheduling', () {
      fakeAsync((FakeAsync async) {
        final FakeBroadcastServer server = FakeBroadcastServer(async);
        final _Host host = _Host(async, server);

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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final _Host host = _Host(async, server);

          host.update();
          server.endAt = fakeBroadcastStart.add(const Duration(minutes: 60));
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
            final FakeBroadcastServer server = FakeBroadcastServer(async)
              ..status = status;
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..isReadable = false;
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..isReadable = false;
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
        final Map<String, void Function(FakeBroadcastServer server)> cases =
            <String, void Function(FakeBroadcastServer server)>{
              'no end time': (FakeBroadcastServer s) => s.reportsEndAt = false,
              'no server time': (FakeBroadcastServer s) =>
                  s.reportsServerTime = false,
              'end before begin': (FakeBroadcastServer s) =>
                  s.beginAt = fakeBroadcastStart.add(const Duration(hours: 2)),
              'more than a day left': (FakeBroadcastServer s) =>
                  s.endAt = fakeBroadcastStart.add(const Duration(days: 3)),
            };
        cases.forEach((
          String name,
          void Function(FakeBroadcastServer server) breakIt,
        ) {
          fakeAsync((FakeAsync async) {
            final FakeBroadcastServer server = FakeBroadcastServer(async);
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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) {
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) {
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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          server.respond = (FakeBroadcastServer s) =>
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) => _unknown;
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) {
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) =>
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) => _refused;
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

      test('a refusal because of the limit is told apart, until the end time '
          'moves', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (_) => _limited;
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 29));
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['上限']);
          expect(host.results.single.outcome, AutoExtendOutcome.limitReached);
          expect(host.results.single.endAt, server.endAt);
          expect(host.controller.status.endAt, server.endAt);

          // The limit does not stop another try, whose answer may differ.
          server.respond = (_) => _refused;
          host.update(enabled: false);
          host.update();
          async.elapse(Duration.zero);
          expect(server.sends, hasLength(2));
          expect(host.contents.last, '失敗');
          expect(host.phase, AutoExtendPhase.failed);

          server.respond = (_) => _limited;
          host.update(enabled: false);
          host.update();
          async.elapse(Duration.zero);
          expect(host.phase, AutoExtendPhase.limitReached);
          server
            ..endAt = server.endAt.add(_thirtyMinutes)
            ..respond = (_) => _refused;
          host.update(endAt: server.endAt);
          expect(host.phase, AutoExtendPhase.scheduled);
          async.elapse(_thirtyMinutes);
          expect(host.phase, AutoExtendPhase.failed);
        });
      });

      test('a refusal after an unknown result does not count as failed', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          server.respond = (FakeBroadcastServer s) =>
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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          server.respond = (FakeBroadcastServer s) => s.sends.length <= 3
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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 26));
          expect(server.sends, hasLength(1));

          // Both the host and the server go back to the time before it.
          server.endAt = fakeBroadcastStart.add(_thirtyMinutes);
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
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 25));
          host.update(
            endAt: fakeBroadcastStart.add(const Duration(minutes: 60)),
          );
          host.update(endAt: fakeBroadcastStart.add(_thirtyMinutes));
          host.controller.pause();
          host.controller.resume();
          async.elapse(const Duration(minutes: 4));

          expect(server.sends, isEmpty);
        });
      });

      test('opening the screen again while the result is unknown', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..respond = (FakeBroadcastServer s) {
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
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
            final FakeBroadcastServer server = FakeBroadcastServer(async)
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
            final FakeBroadcastServer server = FakeBroadcastServer(async)
              ..latency = const Duration(seconds: 5)
              ..respond = (FakeBroadcastServer s) => _unknown;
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..latency = const Duration(seconds: 5)
            ..respond = (FakeBroadcastServer s) {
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
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..readLatency = const Duration(seconds: 5);
          final _Host host = _Host(async, server);

          host.update();
          async.elapse(const Duration(minutes: 25, seconds: 21));
          expect(server.reads, 1);
          host.update(
            programId: 'lv2',
            endAt: fakeBroadcastStart.add(const Duration(hours: 3)),
          );
          async.elapse(const Duration(minutes: 1));

          expect(server.sends, isEmpty);
        });
      });
    });

    group('looks up an end time that nobody knows (Issue #888)', () {
      test('and extends in time', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final _Host host = _Host(async, server, tellsStart: true);

          host.updateWithoutEnd();
          expect(host.phase, AutoExtendPhase.checking);
          async.elapse(const Duration(seconds: 4));
          expect(server.reads, 0, reason: 'the host may tell it soon');
          async.elapse(const Duration(seconds: 1));
          expect(host.phase, AutoExtendPhase.scheduled);

          async.elapse(const Duration(minutes: 25, seconds: 14));
          expect((server.reads, server.sends.length), (1, 0));
          async.elapse(const Duration(seconds: 1));
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['ON 1520', '成功 +30 分']);
        });
      });

      test('extends at once when less than 5 min are left', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..endAt = fakeBroadcastStart.add(const Duration(minutes: 3));
          final _Host host = _Host(async, server);

          host.updateWithoutEnd();
          async.elapse(const Duration(seconds: 5));
          expect(server.sends, hasLength(1));
          expect(host.phase, AutoExtendPhase.scheduled);
        });
      });

      test('less and less often while it fails, but never too late', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..endAt = fakeBroadcastStart.add(const Duration(minutes: 65))
            ..isReadable = false;
          final _Host host = _Host(async, server);

          host.updateWithoutEnd();
          async.elapse(const Duration(seconds: 35));
          expect(server.reads, 3);
          expect(host.phase, AutoExtendPhase.endTimeUnknown);
          async.elapse(const Duration(minutes: 59, seconds: 25));
          expect(server.reads, 19);
          expect(host.messages, isEmpty);

          server.isReadable = true;
          async.elapse(const Duration(minutes: 5));
          expect(server.sends, hasLength(1));
          expect(host.contents, <String>['成功 +30 分']);
        });
      });

      test('stops when the broadcast has ended', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..status = ProgramStatus.ended;
          final _Host host = _Host(async, server);

          host.updateWithoutEnd();
          async.elapse(const Duration(hours: 1));
          expect(server.reads, 1);
          expect(host.phase, AutoExtendPhase.ended);
          expect(host.messages, isEmpty);
        });
      });

      test('not when the host tells it, when OFF or in the background', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final _Host host = _Host(async, server);

          host.updateWithoutEnd();
          host.controller.pause();
          async.elapse(const Duration(minutes: 1));
          host.controller.resume();
          host.updateWithoutEnd(enabled: false);
          async.elapse(const Duration(minutes: 1));
          host.updateWithoutEnd();
          async.elapse(const Duration(seconds: 4));
          host.update();
          async.elapse(const Duration(minutes: 1));

          expect(server.reads, 0);
          expect(host.phase, AutoExtendPhase.scheduled);
        });
      });

      test('a slow first read does not hold back the start message', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..readLatency = const Duration(minutes: 1);
          final _Host host = _Host(async, server, tellsStart: true);

          host.updateWithoutEnd();
          async.elapse(const Duration(seconds: 30));
          expect(host.contents, <String>['ON null']);
        });
      });
    });

    group('tells what it is doing (Issue #888)', () {
      test('from waiting to extended', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..readLatency = const Duration(seconds: 2)
            ..latency = const Duration(seconds: 2);
          final _Host host = _Host(async, server);
          int changes = 0;
          host.controller.statusChanges.addListener(() => changes += 1);
          expect(host.phase, AutoExtendPhase.off);

          host.update();
          expect(changes, 0, reason: 'the host may be building');
          async.flushMicrotasks();
          expect(changes, 1);
          expect(host.phase, AutoExtendPhase.scheduled);
          expect(
            host.controller.status.extendAt,
            server.endAt.subtract(const Duration(minutes: 4, seconds: 40)),
          );

          async.elapse(const Duration(minutes: 25, seconds: 21));
          expect(host.phase, AutoExtendPhase.checking);
          async.elapse(const Duration(seconds: 2));
          expect(host.phase, AutoExtendPhase.confirming);
          changes = 0;
          async.elapse(const Duration(seconds: 2));
          expect(host.phase, AutoExtendPhase.scheduled);
          expect(changes, isPositive);

          host.update(enabled: false);
          expect(host.phase, AutoExtendPhase.off);
        });
      });

      test('why it cannot plan', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..isReadable = false;
          final _Host host = _Host(async, server);

          host.updateWithoutEnd(userSession: '');
          expect(host.phase, AutoExtendPhase.loginRequired);

          host.updateWithoutEnd();
          async.elapse(const Duration(seconds: 5));
          expect(host.phase, AutoExtendPhase.endTimeUnknown);
        });
      });

      test('how it ended without an extension', () {
        final Map<AutoExtendPhase, void Function(FakeBroadcastServer)> cases =
            <AutoExtendPhase, void Function(FakeBroadcastServer)>{
              AutoExtendPhase.failed: (FakeBroadcastServer s) =>
                  s.respond = (_) => _refused,
              AutoExtendPhase.limitReached: (FakeBroadcastServer s) =>
                  s.respond = (_) => _limited,
              AutoExtendPhase.unconfirmed: (FakeBroadcastServer s) =>
                  s.respond = (_) => _unknown,
              AutoExtendPhase.ended: (FakeBroadcastServer s) =>
                  s.status = ProgramStatus.ended,
            };
        cases.forEach((
          AutoExtendPhase phase,
          void Function(FakeBroadcastServer) prepare,
        ) {
          fakeAsync((FakeAsync async) {
            final FakeBroadcastServer server = FakeBroadcastServer(async);
            prepare(server);
            final _Host host = _Host(async, server);
            host.update();
            async.elapse(const Duration(minutes: 28));
            expect(host.phase, phase);

            // Extended by hand: back to waiting.
            host.update(endAt: server.endAt.add(const Duration(minutes: 30)));
            expect(host.phase, AutoExtendPhase.scheduled);
          });
        });
      });

      test('gives up on a program that cannot be read', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async)
            ..isReadable = false;
          final _Host host = _Host(async, server);
          host.update();

          async.elapse(const Duration(minutes: 28));
          expect(host.phase, AutoExtendPhase.checking);
          async.elapse(const Duration(minutes: 1, seconds: 30));
          expect(host.phase, AutoExtendPhase.failed);
          expect(host.controller.status.endAt, server.endAt);

          // Extended by hand, but the response does not tell the new end time.
          // Calling it a failure would make the user extend it again.
          final BroadcastExtensionGuard guard = host.controller.guard;
          final BroadcastExtensionRecord record = guard.startSending(
            'lv1',
            null,
            isManual: true,
          );
          guard
            ..finishSending(record, const BroadcastControlResult(success: true))
            ..markReported(record);
          expect(host.phase, AutoExtendPhase.confirming);
        });
      });
    });

    group('tells once per program that it is ON (Issue #888)', () {
      test('with the time, and not again from another screen', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final BroadcastExtensionGuard guard = BroadcastExtensionGuard(
            readProgramInfo: server.read,
          );
          for (int i = 0; i < 2; i++) {
            final _Host host = _Host(
              async,
              server,
              guard: guard,
              tellsStart: true,
            );
            host.update();
            expect(host.messages, isEmpty, reason: 'the host may be building');
            async.elapse(const Duration(minutes: 1));
            expect(host.contents, <String>[if (i == 0) 'ON 1520']);
            host.controller.dispose();
          }
        });
      });

      test('without an end time, only after waiting for it', () {
        fakeAsync((FakeAsync async) {
          for (final bool arrives in <bool>[true, false]) {
            final FakeBroadcastServer server = FakeBroadcastServer(async)
              ..isReadable = false;
            final _Host host = _Host(async, server, tellsStart: true);

            host.updateWithoutEnd();
            async.elapse(const Duration(seconds: 29));
            expect(host.messages, isEmpty);
            if (arrives) {
              host.update();
            }
            async.elapse(const Duration(seconds: 1));
            expect(host.contents, <String>[arrives ? 'ON 1520' : 'ON null']);
            host.controller.dispose();
          }
        });
      });

      test('not when OFF, already told, or about to extend', () {
        fakeAsync((FakeAsync async) {
          final FakeBroadcastServer server = FakeBroadcastServer(async);
          final BroadcastExtensionGuard guard = BroadcastExtensionGuard(
            readProgramInfo: server.read,
          );
          final _Host host = _Host(
            async,
            server,
            guard: guard,
            tellsStart: true,
          );
          host.update(enabled: false);
          async.elapse(const Duration(minutes: 1));
          guard.markStartMessageDone('lv1');
          host.update();
          async.elapse(const Duration(minutes: 1));
          expect(host.messages, isEmpty);
          host.controller.dispose();

          final _Host late = _Host(async, server, tellsStart: true);
          async.elapse(const Duration(minutes: 23, seconds: 30));
          late.update();
          async.elapse(const Duration(seconds: 1));
          expect(late.contents, <String>['成功 +30 分']);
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

const BroadcastControlResult _limited = BroadcastControlResult(
  success: false,
  errorCode: BroadcastControlErrorCode.extensionLimit,
  outcome: BroadcastControlOutcome.rejected,
);

/// The comment screen's side: owns a controller and records what it reports.
class _Host {
  _Host(
    FakeAsync async,
    FakeBroadcastServer server, {
    BroadcastExtensionGuard? guard,
    Duration clockError = Duration.zero,
    bool tellsStart = false,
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
      onResult: results.add,
      successMessageBuilder: (int minutes, _) => '成功 +$minutes 分',
      failureMessageBuilder: (_) => '失敗',
      limitMessageBuilder: (_) => '上限',
      unconfirmedMessage: '確認できません',
      startMessageBuilder: tellsStart
          ? (DateTime? extendAt) =>
                'ON ${extendAt?.difference(fakeBroadcastStart).inSeconds}'
          : null,
      clock: () => fakeBroadcastStart.add(async.elapsed).add(clockError),
    );
    addTearDown(controller.dispose);
    _endAt = server.endAt;
  }

  late final AutoExtendBroadcastController controller;
  late final DateTime _endAt;
  bool throwsOnMessage = false;
  final List<AppMessage> messages = <AppMessage>[];
  final List<DateTime> updatedEnds = <DateTime>[];
  final List<AutoExtendResult> results = <AutoExtendResult>[];

  AutoExtendPhase get phase => controller.status.phase;

  List<String> get contents =>
      messages.map((AppMessage message) => message.content).toList();

  /// As a host that does not know when the program ends.
  void updateWithoutEnd({bool enabled = true, String userSession = 'sess'}) =>
      controller.update(
        enabled: enabled,
        programId: 'lv1',
        userSession: userSession,
        endAt: null,
      );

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
