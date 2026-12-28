import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/broadcast/auto_extend_broadcast_controller.dart';
import 'package:comerune/application/broadcast/auto_extend_status.dart';
import 'package:comerune/application/broadcast/broadcast_extension_guard.dart';
import 'package:comerune/application/broadcast/manual_broadcast_extender.dart';
import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/domain/models/app_message.dart';

import '../../helpers/fake_broadcast_server.dart';

void main() {
  group('ManualBroadcastExtender', () {
    test('sends what was asked', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async);

        user.press(minutes: 60);
        async.flushMicrotasks();

        expect(user.server.sends.single, (
          programId: 'lv1',
          userSession: 'sess',
          minutes: 60,
        ));
        expect(user.results, <String>['extended 60']);
        expect(
          user.guard.latestEndAt('lv1')!.isAtSameMomentAs(_at(90)),
          isTrue,
        );
      });
    });

    test('may be used again and again on purpose', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async);

        user.press();
        async.flushMicrotasks();
        user.press();
        async.flushMicrotasks();

        expect(user.server.sends, hasLength(2));
        expect(user.results, <String>['extended 30', 'extended 30']);
      });
    });

    test('works when the end time is not known', () {
      for (final bool isReadable in <bool>[true, false]) {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async, knowsEndAt: false);
          user.server.isReadable = isReadable;

          user.press();
          async.flushMicrotasks();

          expect(user.server.sends, hasLength(1), reason: '$isReadable');
          expect(user.results, <String>['extended 30']);
        });
      }
    });

    test('a program that cannot be read does not hold it up for long', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async, knowsEndAt: false);
        user.server.readLatency = const Duration(minutes: 10);

        user.press();
        async.elapse(const Duration(seconds: 5));

        expect(user.results, <String>['extended 30']);
      });
    });

    test('an extension from another device is not taken for its own', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async);
        user.server
          ..endAt = _at(60)
          ..respond = (_) => _unknown;

        user.press();
        async.flushMicrotasks();
        expect(user.results, <String>['unconfirmed']);

        async.elapse(const Duration(minutes: 1));
        user.server.respond = (FakeBroadcastServer s) => s.extendAndAccept();
        user.press();
        async.flushMicrotasks();
        expect(user.results.last, 'extended 30');
        expect(user.server.endAt, _at(90));
      });
    });

    test('does not claim success when the end time before is not sure', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async);
        user.server
          ..endAt = _at(60)
          ..isReadable = false
          ..respond = (FakeBroadcastServer s) {
            s.isReadable = true;
            return _unknown;
          };

        user.press();
        async.flushMicrotasks();

        expect(user.results, <String>['unconfirmed']);
      });
    });

    test('a refused or unsent one failed, and may be tried again', () {
      for (final BroadcastControlResult result in <BroadcastControlResult>[
        _refused,
        _notSent,
      ]) {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server.respond = (_) => result;

          user.press();
          async.flushMicrotasks();
          user.press();
          async.flushMicrotasks();

          expect(user.server.sends, hasLength(2));
          expect(user.results, <String>['failed', 'failed']);
          expect(user.guard.recordOf('lv1'), isNull);
        });
      }
    });

    test('the limit is certain only for the shortest extension', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async);
        user.server.respond = (_) => _limited;

        user.press(minutes: 60);
        async.flushMicrotasks();
        expect(user.results, <String>['overLimit 60']);
        expect(user.guard.isAtLimit('lv1'), isFalse);

        user.press();
        async.flushMicrotasks();
        expect(user.results.last, 'limitReached');
        expect(user.endAts, <DateTime>[_at(30), _at(30)]);
        expect(user.guard.isAtLimit('lv1'), isTrue);
        expect(user.server.sends, hasLength(2));

        user.guard.noteEndAt('lv1', _at(60));
        expect(user.guard.isAtLimit('lv1'), isFalse);
      });
    });

    test('the limit is told without the end time when that is not known', () {
      fakeAsync((FakeAsync async) {
        final _Broadcaster user = _Broadcaster(async, knowsEndAt: false);
        user.server
          ..isReadable = false
          ..respond = (_) => _limited;

        user.press();
        async.flushMicrotasks();
        expect(user.results, <String>['limitReached']);
        expect(user.endAts, isEmpty);
      });
    });

    group('with an unknown result', () {
      test('finds out right away when the program shows it', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server.respond = (FakeBroadcastServer s) {
            s.extend();
            throw StateError('boom');
          };

          user.press(minutes: 60);
          async.flushMicrotasks();

          expect(user.results, <String>['extended 60']);
        });
      });

      test('does not send again within a minute', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server.respond = (_) => _unknown;

          user.press();
          async.elapse(const Duration(seconds: 59));
          user.press();
          async.flushMicrotasks();

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['unconfirmed', 'stillChecking']);
        });
      });

      test('does not send again when the first one went through', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server.respond = (_) => _unknown;

          user.press();
          async.elapse(const Duration(seconds: 40));
          user.server.extend();
          // The host may learn it before the user opens the dialog again.
          user.guard.noteEndAt('lv1', user.server.endAt);
          async.elapse(const Duration(minutes: 5));
          user.press();
          async.flushMicrotasks();
          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['unconfirmed', 'alreadyExtended 30']);

          // Now the user knows, so the next one is meant.
          user.server.respond = (FakeBroadcastServer s) => s.extendAndAccept();
          user.press();
          async.flushMicrotasks();
          expect(user.server.sends, hasLength(2));
          expect(user.results.last, 'extended 30');
        });
      });

      test('sends again once the program shows it did not go through', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server.respond = (_) => _unknown;

          user.press();
          async.elapse(const Duration(minutes: 1));
          user.server.respond = (FakeBroadcastServer s) => s.extendAndAccept();
          user.press();
          async.flushMicrotasks();

          expect(user.server.sends, hasLength(2));
          expect(user.results, <String>['unconfirmed', 'extended 30']);
        });
      });

      test('says so once more, then leaves the decision to the user', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async);
          user.server
            ..respond = ((_) => _unknown)
            ..isReadable = false;

          user.press();
          async.elapse(const Duration(minutes: 1));
          user.press();
          async.flushMicrotasks();
          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['unconfirmed', 'unconfirmed']);

          user.press();
          async.flushMicrotasks();
          expect(user.server.sends, hasLength(2));
        });
      });
    });

    group('together with the automatic extension', () {
      test('the automatic one waits for the response to the manual one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.latency = const Duration(seconds: 90);

          async.elapse(const Duration(minutes: 25, seconds: 10));
          user.press();
          async.elapse(const Duration(seconds: 45));
          // After the read for the manual one, it looked twice, and saw each
          // time that it has to wait.
          expect(user.server.reads, 3);
          expect(user.server.sends, hasLength(1));
          expect(user.results, isEmpty);

          async.elapse(const Duration(minutes: 5));
          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['extended 30']);
          expect(user.messages, isEmpty);
        });
      });

      test('the automatic one does not send while the manual one is open', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) {
            Timer(const Duration(seconds: 50), s.extend);
            return _unknown;
          };

          async.elapse(const Duration(minutes: 25, seconds: 10));
          user.press();
          async.elapse(const Duration(minutes: 5));

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['unconfirmed']);
          // It was not the automatic one that extended the broadcast.
          expect(user.messages, isEmpty);
        });
      });

      test(
        'the automatic one sends when the manual one did not go through',
        () {
          fakeAsync((FakeAsync async) {
            final _Broadcaster user = _Broadcaster(async)..switchOn();
            user.server.respond = (FakeBroadcastServer s) =>
                s.sends.length == 1 ? _unknown : s.extendAndAccept();

            async.elapse(const Duration(minutes: 25, seconds: 10));
            user.press();
            async.elapse(const Duration(minutes: 3));

            expect(user.server.sends, hasLength(2));
            expect(user.messages, <String>['自動 +30']);
          });
        },
      );

      test('one sent without a known end time does not stop the next', () {
        for (final bool isAccepted in <bool>[true, false]) {
          fakeAsync((FakeAsync async) {
            final _Broadcaster user = _Broadcaster(async)..switchOn();
            user.server
              ..isReadable = false
              ..respond = (FakeBroadcastServer s) {
                s.extendAndAccept();
                return isAccepted
                    ? const BroadcastControlResult(success: true)
                    : _unknown;
              };
            user.press();
            async.elapse(const Duration(minutes: 20));
            user.server
              ..isReadable = true
              ..respond = (FakeBroadcastServer s) => s.extendAndAccept();

            async.elapse(const Duration(minutes: 35));
            expect(user.server.sends, hasLength(1));
            async.elapse(const Duration(minutes: 1));
            expect(user.server.sends, hasLength(2), reason: '$isAccepted');
            expect(user.messages, <String>['自動 +30']);
          });
        }
      });

      test('one sent without a known end time holds the next up a minute', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server
            ..isReadable = false
            ..respond = (_) => _unknown;
          async.elapse(const Duration(minutes: 25, seconds: 10));
          user.press();
          async.flushMicrotasks();
          user.server
            ..isReadable = true
            ..respond = (FakeBroadcastServer s) => s.extendAndAccept();

          async.elapse(const Duration(seconds: 59));
          expect(user.server.sends, hasLength(1));
          async.elapse(const Duration(seconds: 30));
          expect(user.server.sends, hasLength(2));
        });
      });

      test('asking in vain does not stop the automatic one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) {
            s.isReadable = false;
            return _unknown;
          };
          async.elapse(const Duration(minutes: 26, seconds: 30));
          user.press();
          async.flushMicrotasks();
          expect(user.results, <String>['unconfirmed']);
          expect(user.server.sends, hasLength(1));

          user.server
            ..isReadable = true
            ..respond = (FakeBroadcastServer s) => s.extendAndAccept();
          async.elapse(const Duration(minutes: 2));
          expect(user.server.sends, hasLength(2));
          expect(user.messages, <String>['自動 +30']);
        });
      });

      test('the automatic one starts while the manual one still reads', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.readLatency = const Duration(seconds: 3);

          async.elapse(const Duration(minutes: 25, seconds: 22));
          user.press();
          async.elapse(const Duration(seconds: 10));

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['alreadyExtended 30']);
        });
      });

      test('a refused manual one does not stop the automatic one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) =>
              s.sends.last.minutes == 180 ? _refused : s.extendAndAccept();

          async.elapse(const Duration(minutes: 20));
          user.press(minutes: 180);
          async.elapse(const Duration(minutes: 6));

          expect(user.server.sends, hasLength(2));
          expect(user.results, <String>['failed']);
          expect(user.messages, <String>['自動 +30']);
        });
      });

      test('says so when a manual one stays open until the end', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server
            ..respond = ((_) => _unknown)
            ..isReadable = false;

          async.elapse(const Duration(minutes: 25, seconds: 10));
          user.press();
          async.elapse(const Duration(minutes: 5));

          expect(user.server.sends, hasLength(1));
          expect(user.messages, <String>['自動 不明']);
        });
      });

      test('a manual extension moves the automatic one to the new end', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();

          async.elapse(const Duration(minutes: 20));
          user.press();
          async.flushMicrotasks();
          user.switchOn();
          final int reads = user.server.reads;
          async.elapse(const Duration(minutes: 35));
          expect(user.server.reads, reads);
          expect(user.server.sends, hasLength(1));

          async.elapse(const Duration(minutes: 1));
          expect(user.server.sends, hasLength(2));
          expect(user.messages, <String>['自動 +30']);
        });
      });

      test('the manual one waits for the automatic one, and is not sent', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.latency = const Duration(seconds: 8);

          async.elapse(const Duration(minutes: 25, seconds: 21));
          expect(user.server.sends, hasLength(1));
          user.press();
          async.elapse(const Duration(seconds: 6));
          expect(user.server.sends, hasLength(1));
          expect(user.results, isEmpty);

          async.elapse(const Duration(seconds: 2));
          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['alreadyExtended 30']);
          expect(user.messages, <String>['自動 +30']);
        });
      });

      test('the manual one is not sent while the automatic one is open', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) {
            Timer(const Duration(seconds: 50), s.extend);
            return _unknown;
          };

          async.elapse(const Duration(minutes: 25, seconds: 25));
          user.press();
          async.elapse(const Duration(minutes: 5));

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['stillChecking']);
          expect(user.messages, <String>['自動 +30']);
        });
      });

      test(
        'an accepted automatic one that does not show asks for a decision',
        () {
          fakeAsync((FakeAsync async) {
            final _Broadcaster user = _Broadcaster(async)..switchOn();
            user.server.respond = (_) =>
                const BroadcastControlResult(success: true);

            async.elapse(const Duration(minutes: 25, seconds: 25));
            user.controller.pause();
            async.elapse(const Duration(minutes: 1));
            final int sends = user.server.sends.length;
            user.press();
            async.flushMicrotasks();
            expect(user.server.sends, hasLength(sends));
            expect(user.results, <String>['unconfirmed']);

            user.press();
            async.flushMicrotasks();
            expect(user.server.sends, hasLength(sends + 1));
          });
        },
      );

      test('the manual one is sent when the automatic one was refused', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) =>
              s.sends.length == 1 ? _refused : s.extendAndAccept();

          async.elapse(const Duration(minutes: 26));
          user.press();
          async.flushMicrotasks();

          expect(user.messages, <String>['自動 失敗']);
          expect(user.results, <String>['extended 30']);
        });
      });

      test('the limit that the manual one meets shows in the status', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (FakeBroadcastServer s) =>
              s.sends.length == 1 ? _refused : _limited;

          async.elapse(const Duration(minutes: 26));
          expect(user.controller.status.phase, AutoExtendPhase.failed);
          user.press();
          async.flushMicrotasks();

          expect(user.controller.status.phase, AutoExtendPhase.limitReached);
        });
      });

      test('does not wait for ever for the automatic one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.latency = const Duration(hours: 1);

          async.elapse(const Duration(minutes: 25, seconds: 25));
          user.press();
          async.elapse(const Duration(seconds: 15));

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['stillChecking']);
        });
      });

      test('a lost response does not hold up the next one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.latency = const Duration(hours: 1);
          async.elapse(const Duration(minutes: 25, seconds: 25));

          // It went through, only the response does not arrive.
          user.server.endAt = _at(60);
          user.press();
          async.elapse(const Duration(seconds: 15));
          expect(user.results, <String>['alreadyExtended 30']);

          user.server.latency = Duration.zero;
          user.press();
          async.elapse(const Duration(seconds: 15));
          expect(user.server.sends, hasLength(2));
          expect(user.results.last, 'extended 30');
        });
      });

      test('a manual one the user knows of is not taken for automatic', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.isReadable = false;

          user.press();
          async.flushMicrotasks();
          expect(user.results, <String>['extended 30']);
          user.switchOn();
          async.elapse(const Duration(minutes: 60));

          expect(user.server.sends, hasLength(1));
          expect(user.messages, <String>['自動 失敗']);
        });
      });

      test('extended while the dialog was open: the user decides again', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();

          async.elapse(const Duration(minutes: 25));
          final DateTime? knownEndAt = user.guard.latestEndAt('lv1');
          async.elapse(const Duration(minutes: 1));
          expect(user.messages, <String>['自動 +30']);
          user.press(knownEndAt: knownEndAt);
          async.flushMicrotasks();

          expect(user.server.sends, hasLength(1));
          expect(user.results, <String>['alreadyExtended 30']);
        });
      });

      test('a failed manual one does not allow a third automatic one', () {
        fakeAsync((FakeAsync async) {
          final _Broadcaster user = _Broadcaster(async)..switchOn();
          user.server.respond = (_) => _unknown;
          async.elapse(const Duration(minutes: 28));
          expect(user.server.sends, hasLength(2));
          expect(user.messages, <String>['自動 不明']);

          user.server.respond = (_) => _refused;
          user.press();
          async.flushMicrotasks();
          expect(user.results, <String>['failed']);
          user.controller
            ..pause()
            ..resume();
          async.elapse(const Duration(minutes: 1));

          expect(user.server.sends, hasLength(3));
        });
      });
    });
  });
}

DateTime _at(int minutes) => fakeBroadcastStart.add(Duration(minutes: minutes));

const BroadcastControlResult _unknown = BroadcastControlResult(success: false);

const BroadcastControlResult _refused = BroadcastControlResult(
  success: false,
  outcome: BroadcastControlOutcome.rejected,
);

const BroadcastControlResult _limited = BroadcastControlResult(
  success: false,
  errorCode: BroadcastControlErrorCode.extensionLimit,
  outcome: BroadcastControlOutcome.rejected,
);

const BroadcastControlResult _notSent = BroadcastControlResult(
  success: false,
  outcome: BroadcastControlOutcome.notSent,
);

/// A broadcaster whose program ends after 30 minutes, with both ways to
/// extend it.
class _Broadcaster {
  _Broadcaster(FakeAsync async, {bool knowsEndAt = true})
    : server = FakeBroadcastServer(async) {
    DateTime clock() => fakeBroadcastStart.add(async.elapsed);
    guard = BroadcastExtensionGuard(readProgramInfo: server.read, clock: clock);
    if (knowsEndAt) {
      guard.noteEndAt('lv1', server.endAt);
    }
    controller = AutoExtendBroadcastController(
      repository: server,
      guard: guard,
      emitMessage: (AppMessage message) => messages.add(message.content),
      onEndTimeUpdated: (_) {},
      successMessageBuilder: (int minutes, _) => '自動 +$minutes',
      failureMessageBuilder: (_) => '自動 失敗',
      limitMessageBuilder: (_) => '自動 上限',
      unconfirmedMessage: '自動 不明',
      clock: clock,
    );
    addTearDown(controller.dispose);
  }

  final FakeBroadcastServer server;
  late final BroadcastExtensionGuard guard;
  late final AutoExtendBroadcastController controller;
  final List<String> results = <String>[];
  final List<DateTime> endAts = <DateTime>[];
  final List<String> messages = <String>[];

  /// Turns the automatic extension ON. Called again, it only passes on the
  /// end time, as the host does after a manual extension.
  void switchOn() => controller.update(
    enabled: true,
    programId: 'lv1',
    userSession: 'sess',
    endAt: guard.latestEndAt('lv1'),
  );

  /// Opens the dialog and confirms it. [knownEndAt] is given when the dialog
  /// was opened earlier.
  void press({int minutes = 30, DateTime? knownEndAt}) {
    unawaited(
      ManualBroadcastExtender(repository: server, guard: guard)
          .extend(
            programId: 'lv1',
            userSession: 'sess',
            minutes: minutes,
            knownEndAt: knownEndAt ?? guard.latestEndAt('lv1'),
          )
          .then((ManualExtensionResult result) {
            final String minutes = result.minutes == 0
                ? ''
                : ' ${result.minutes}';
            results.add('${result.status.name}$minutes');
            if (result.endAt case final DateTime endAt) {
              endAts.add(endAt);
            }
          }),
    );
  }
}
