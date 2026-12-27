import '../../data/connection/program_info_resolver.dart';
import '../../domain/models/broadcast_control_result.dart';

/// Reads the program information from the server. Throws when it cannot.
typedef BroadcastProgramInfoReader =
    Future<ProgramInfo> Function({
      required String programId,
      required String userSession,
    });

/// Remembers, for each program, the latest end time seen and the automatic
/// extension that was sent, so that one end time is never extended twice
/// (Issue #888).
///
/// Extending means "30 minutes more", so sending it again adds up. Keep one
/// instance for as long as the app runs: the comment screen can be closed and
/// opened again while the result of an extension is still unknown.
class BroadcastExtensionGuard {
  BroadcastExtensionGuard({required this.readProgramInfo});

  /// End times closer than this are the same end time.
  static const Duration _sameEndTolerance = Duration(minutes: 1);

  final BroadcastProgramInfoReader readProgramInfo;

  final Map<String, DateTime> _latestEndAt = <String, DateTime>{};
  final Map<String, BroadcastExtensionRecord> _records =
      <String, BroadcastExtensionRecord>{};

  /// The latest end time seen for [programId], or `null` when none was.
  DateTime? latestEndAt(String programId) => _latestEndAt[programId];

  /// Notes an end time that came from any source. An older value is ignored:
  /// the end of a program on air only moves later, so it is out of date.
  void noteEndAt(String programId, DateTime endAt) {
    final DateTime? latest = _latestEndAt[programId];
    if (latest == null || endAt.isAfter(latest)) {
      _latestEndAt[programId] = endAt;
    }
  }

  /// The last extension sent for [programId], or `null` when none was, or
  /// when it is certain that it never left the device.
  BroadcastExtensionRecord? recordOf(String programId) => _records[programId];

  /// Whether the end time moved after [record] was sent.
  bool hasMoved(String programId, BroadcastExtensionRecord record) {
    final DateTime? latest = _latestEndAt[programId];
    return latest != null &&
        latest.difference(record.endAt) >= _sameEndTolerance;
  }

  /// Notes that an extension of [endAt] is about to be sent. Call it before
  /// sending: until [finishSending], the result counts as unknown.
  BroadcastExtensionRecord startSending(String programId, DateTime endAt) {
    BroadcastExtensionRecord? record = _records[programId];
    if (record == null || hasMoved(programId, record)) {
      record = BroadcastExtensionRecord._(programId: programId, endAt: endAt);
      _records[programId] = record;
    }
    record._sendCount += 1;
    record._isSending = true;
    return record;
  }

  /// Notes the [outcome] of the extension started with [startSending].
  void finishSending(
    BroadcastExtensionRecord record,
    BroadcastControlOutcome outcome,
  ) {
    record._isSending = false;
    switch (outcome) {
      case BroadcastControlOutcome.accepted:
        record._state = BroadcastExtensionState.accepted;
      case BroadcastControlOutcome.rejected:
        // After an unknown first result, the refusal says nothing about the
        // first one, so the result stays unknown.
        if (record._sendCount == 1) {
          record._state = BroadcastExtensionState.refused;
        }
      case BroadcastControlOutcome.notSent:
        record._sendCount -= 1;
        if (record._sendCount == 0 &&
            identical(_records[record.programId], record)) {
          _records.remove(record.programId);
        }
      case BroadcastControlOutcome.unknown:
        break;
    }
  }

  /// Gives up on finding out whether [record] was applied.
  void markUnconfirmed(BroadcastExtensionRecord record) {
    record._state = BroadcastExtensionState.unconfirmed;
  }

  void markReported(BroadcastExtensionRecord record) {
    record._isReported = true;
  }

  /// Allows another try after a refusal. Nothing was applied, and the user may
  /// have removed the cause, for example by logging in again.
  void forgetRefusal(String programId) {
    if (_records[programId]?.state == BroadcastExtensionState.refused) {
      _records.remove(programId);
    }
  }
}

enum BroadcastExtensionState {
  /// Sent, and it is not known whether the server applied it.
  unresolved,

  /// The server said it applied it, but the new end time may not be known yet.
  accepted,

  /// The server refused it, so nothing changed.
  refused,

  /// It could not be found out whether the server applied it.
  unconfirmed,
}

/// An automatic extension that was sent. Only [BroadcastExtensionGuard]
/// changes it.
class BroadcastExtensionRecord {
  BroadcastExtensionRecord._({required this.programId, required this.endAt});

  final String programId;

  /// The end time that the extension was meant to move.
  final DateTime endAt;

  /// How often it was sent, without the times that never left the device.
  int get sendCount => _sendCount;
  int _sendCount = 0;

  /// Whether a response is still awaited.
  bool get isSending => _isSending;
  bool _isSending = false;

  BroadcastExtensionState get state => _state;
  BroadcastExtensionState _state = BroadcastExtensionState.unresolved;

  /// Whether the user was told the result.
  bool get isReported => _isReported;
  bool _isReported = false;
}
