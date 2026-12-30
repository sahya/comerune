import 'package:comerune/application/timeshift_fetch/program_notice_dialog_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ProgramNoticeDialogGate', () {
    late ProgramNoticeDialogGate gate;

    setUp(() {
      gate = ProgramNoticeDialogGate();
    });

    bool tryAcquire(String lv, {bool hasStreamedLive = false}) =>
        gate.tryAcquire(lv: lv, hasStreamedLive: hasStreamedLive);

    test('does not allow a dialog while no program is open', () {
      expect(tryAcquire(''), isFalse);
      expect(tryAcquire('lv1'), isTrue);
    });

    test('allows only one dialog for the same program', () {
      expect(tryAcquire('lv1'), isTrue);
      expect(tryAcquire('lv1'), isFalse);
      expect(tryAcquire('lv1'), isFalse);
    });

    test('does not allow a dialog after streaming live, and does not record '
        'it: a new connection to the same program allows one', () {
      gate.onProgramChanged('lv1');
      expect(tryAcquire('lv1', hasStreamedLive: true), isFalse);
      expect(tryAcquire('lv1', hasStreamedLive: true), isFalse);

      gate.onProgramChanged('lv1');
      expect(tryAcquire('lv1'), isTrue);
      expect(tryAcquire('lv1'), isFalse);
    });

    test('streaming live keeps an earlier record of the same program', () {
      expect(tryAcquire('lv1'), isTrue);
      expect(tryAcquire('lv1', hasStreamedLive: true), isFalse);
      expect(tryAcquire('lv1'), isFalse);
    });

    test('a reconnect to the same program keeps the record', () {
      gate.onProgramChanged('lv1');
      expect(tryAcquire('lv1'), isTrue);

      gate.onProgramChanged('lv1');
      expect(tryAcquire('lv1'), isFalse);
    });

    test('switching to another program forgets the record, also for the '
        'program it was made for', () {
      gate.onProgramChanged('lv1');
      expect(tryAcquire('lv1'), isTrue);

      gate.onProgramChanged('lv2');
      expect(tryAcquire('lv2'), isTrue);
      expect(tryAcquire('lv2'), isFalse);

      // No dialog is shown for lv3, so only the switch can forget lv2.
      gate.onProgramChanged('lv3');
      gate.onProgramChanged('lv2');
      expect(tryAcquire('lv2'), isTrue);
    });

    test('a changed login state forgets the record', () {
      gate.onLoginStateChecked(1);
      expect(tryAcquire('lv1'), isTrue);

      gate.onLoginStateChecked(2);
      expect(tryAcquire('lv1'), isTrue);
      expect(tryAcquire('lv1'), isFalse);

      // Compared with the latest state, not with the first one.
      gate.onLoginStateChecked(1);
      expect(tryAcquire('lv1'), isTrue);
    });

    test('an unchanged login state keeps the record', () {
      gate.onLoginStateChecked(1);
      expect(tryAcquire('lv1'), isTrue);

      gate.onLoginStateChecked(1);
      expect(tryAcquire('lv1'), isFalse);
    });

    test('the first login state check keeps the record', () {
      expect(tryAcquire('lv1'), isTrue);

      gate.onLoginStateChecked(1);
      expect(tryAcquire('lv1'), isFalse);
    });
  });
}
