import 'dart:async';

import 'package:fake_async/fake_async.dart';

import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/domain/models/follow_program.dart';

/// When the fake time of a test starts.
final DateTime fakeBroadcastStart = DateTime.utc(2026, 1, 1, 12);

const Duration _thirtyMinutes = Duration(minutes: 30);

/// A program on a fake server: answers both the reading of the program and
/// the extension.
class FakeBroadcastServer extends BroadcastControlRepository {
  FakeBroadcastServer(this._async);

  final FakeAsync _async;

  DateTime endAt = fakeBroadcastStart.add(_thirtyMinutes);
  DateTime beginAt = fakeBroadcastStart.subtract(_thirtyMinutes);
  ProgramStatus? status = ProgramStatus.onAir;
  bool isReadable = true;
  bool reportsEndAt = true;
  bool reportsServerTime = true;
  Duration readLatency = Duration.zero;
  Duration latency = Duration.zero;

  BroadcastControlResult Function(FakeBroadcastServer server) respond = (
    FakeBroadcastServer s,
  ) => s.extendAndAccept();

  int reads = 0;
  final List<({String programId, String userSession, int minutes})> sends =
      <({String programId, String userSession, int minutes})>[];

  /// Applies the last extension that was sent.
  void extend() => endAt = endAt.add(Duration(minutes: sends.last.minutes));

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
      serverTime: reportsServerTime
          ? fakeBroadcastStart.add(_async.elapsed)
          : null,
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
