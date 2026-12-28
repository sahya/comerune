import 'dart:async';

import '../../data/connection/program_info_resolver.dart';
import '../../domain/models/broadcast_control_result.dart';
import '../../domain/models/follow_program.dart';

/// Reads the program information from the server. Throws when it cannot.
typedef BroadcastProgramInfoReader =
    Future<ProgramInfo> Function({
      required String programId,
      required String userSession,
    });

/// Remembers, for each program, the latest end time seen and the last
/// extension that was sent, automatic or manual, so that one is not sent on
/// top of another by mistake (Issue #888).
///
/// Extending means "30 minutes more", so sending it again adds up. Keep one
/// instance for as long as the app runs: the comment screen can be closed and
/// opened again while the result of an extension is still unknown.
class BroadcastExtensionGuard {
  BroadcastExtensionGuard({
    required this.readProgramInfo,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// End times closer than this are the same end time.
  static const Duration _sameEndTolerance = Duration(minutes: 1);

  /// An end time further away than this is taken for a wrong value.
  static const Duration _maxPlausibleRemaining = Duration(hours: 24);

  /// How long the server may take to show an extension. Until then, an
  /// unchanged end time does not mean that it was not applied.
  static const Duration _timeToShow = Duration(minutes: 1);

  final BroadcastProgramInfoReader readProgramInfo;
  final DateTime Function() _clock;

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

  /// Notes the end time in [info]. Returns whether [info] can be relied on: it
  /// has to say that the program is on air and when it ends.
  bool noteProgramInfo(String programId, ProgramInfo info) {
    final DateTime? endAt = info.endAt;
    final DateTime? serverTime = info.serverTime;
    final DateTime? beginAt = info.beginAt;
    if (info.programStatus != ProgramStatus.onAir ||
        endAt == null ||
        serverTime == null ||
        (beginAt != null && !endAt.isAfter(beginAt)) ||
        endAt.difference(serverTime) > _maxPlausibleRemaining) {
      return false;
    }
    noteEndAt(programId, endAt);
    return true;
  }

  /// The end times that the server refused to move because of its limit.
  final Map<String, DateTime> _limitedEndAt = <String, DateTime>{};

  /// Whether the server said that [programId] cannot be extended any further.
  /// Only for telling the user, not for deciding whether to send.
  bool isAtLimit(String programId) {
    final DateTime? endAt = _limitedEndAt[programId];
    return endAt != null && !isLater(endAt, _latestEndAt[programId]);
  }

  /// Notes why the server refused the shortest extension. For a longer one, the
  /// limit does not mean that a shorter one would be refused too.
  void noteRefusal(String programId, BroadcastControlResult result) {
    final DateTime? endAt = _latestEndAt[programId];
    if (result.errorCode == BroadcastControlErrorCode.extensionLimit &&
        endAt != null) {
      _limitedEndAt[programId] = endAt;
    } else {
      _limitedEndAt.remove(programId);
    }
  }

  /// The last extension sent for [programId], or `null` when none was, or
  /// when it is certain that it changed nothing.
  BroadcastExtensionRecord? recordOf(String programId) => _records[programId];

  /// Whether the end time moved after [record] was sent.
  bool hasMoved(String programId, BroadcastExtensionRecord record) =>
      isLater(record.endAt, _latestEndAt[programId]);

  /// Whether [record] no longer matters to an end time that was just read: that
  /// one already includes the extension, if it was applied.
  bool isSettled(String programId, BroadcastExtensionRecord record) {
    if (record.endAt != null) {
      return hasMoved(programId, record);
    }
    return hadTimeToShow(record);
  }

  /// Whether [to] is a later end time than [from], and not the same one with
  /// a small difference. `false` when either is not known.
  static bool isLater(DateTime? from, DateTime? to) =>
      from != null && to != null && to.difference(from) >= _sameEndTolerance;

  /// Notes that an extension of [endAt] is about to be sent. Call it before
  /// sending: until [finishSending], the result counts as unknown.
  ///
  /// [endAt] is `null` when the end time is not known, which only a manual
  /// extension accepts.
  BroadcastExtensionRecord startSending(
    String programId,
    DateTime? endAt, {
    bool isManual = false,
  }) {
    final BroadcastExtensionRecord? last = _records[programId];
    final bool isRepeat =
        !isManual &&
        last != null &&
        last.endAt != null &&
        !hasMoved(programId, last);
    final BroadcastExtensionRecord record = isRepeat
        ? last
        : BroadcastExtensionRecord._(
            programId: programId,
            endAt: endAt,
            previous: last,
          );
    _records[programId] = record;
    record
      .._sendCount += 1
      .._isManual = isManual
      .._isReported = false
      .._isDoubtTold = false
      .._response = Completer<void>();
    return record;
  }

  /// Notes the [result] of the extension started with [startSending].
  void finishSending(
    BroadcastExtensionRecord record,
    BroadcastControlResult result,
  ) {
    switch (result.outcome) {
      case BroadcastControlOutcome.accepted:
        record._state = BroadcastExtensionState.accepted;
        _noteNewEndAt(record, result.endTime);
      case BroadcastControlOutcome.rejected:
        if (record.isManual) {
          // What was asked for may be too much, while the automatic extension
          // still goes through.
          _withdraw(record);
        } else if (record._sendCount == 1) {
          // After an unknown first result, the refusal says nothing about the
          // first one, so the result stays unknown.
          record._state = BroadcastExtensionState.refused;
        }
      case BroadcastControlOutcome.notSent:
        record._sendCount -= 1;
        if (record._sendCount == 0) {
          _withdraw(record);
        }
      case BroadcastControlOutcome.unknown:
        break;
    }
    record
      .._previous = null
      .._answeredAt = _clock();
    record._response?.complete();
    record._response = null;
  }

  /// Goes back to what was known before [record], which changed nothing.
  void _withdraw(BroadcastExtensionRecord record) {
    if (!identical(_records[record.programId], record)) {
      return;
    }
    final BroadcastExtensionRecord? previous = record._previous;
    if (previous == null) {
      _records.remove(record.programId);
    } else {
      _records[record.programId] = previous;
    }
  }

  void _noteNewEndAt(BroadcastExtensionRecord record, int? endTimeSec) {
    if (endTimeSec == null) {
      return;
    }
    final Duration sinceEpoch = Duration(seconds: endTimeSec);
    final Duration limit =
        Duration(
          milliseconds: (record.endAt ?? _clock()).millisecondsSinceEpoch,
        ) +
        _maxPlausibleRemaining;
    if (sinceEpoch <= limit) {
      noteEndAt(
        record.programId,
        DateTime.fromMillisecondsSinceEpoch(sinceEpoch.inMilliseconds),
      );
    }
  }

  /// Whether the server would show [record] by now, if it was applied. `false`
  /// while the response is awaited.
  bool hadTimeToShow(BroadcastExtensionRecord record) {
    final DateTime? answeredAt = record._answeredAt;
    if (record.isSending || answeredAt == null) {
      return false;
    }
    final Duration sinceAnswer = _clock().difference(answeredAt);
    // Negative when the device clock was set back; do not wait for it.
    return sinceAnswer.isNegative || sinceAnswer >= _timeToShow;
  }

  /// Gives up on finding out whether [record] was applied.
  void markUnconfirmed(BroadcastExtensionRecord record) {
    record._state = BroadcastExtensionState.unconfirmed;
  }

  void markReported(BroadcastExtensionRecord record) {
    record._isReported = true;
  }

  /// Notes that the user, asking for an extension, was told that the result of
  /// [record] is not known, and may now decide to send another one anyway.
  void markDoubtTold(BroadcastExtensionRecord record) {
    record._isDoubtTold = true;
  }

  final Set<String> _startMessageDone = <String>{};

  /// Whether the user knows that the automatic extension is ON for this program.
  bool isStartMessageDone(String programId) =>
      _startMessageDone.contains(programId);

  void markStartMessageDone(String programId) =>
      _startMessageDone.add(programId);

  /// Allows another try after a refusal. Nothing was applied, and the user may
  /// have removed the cause, for example by logging in again.
  void forgetRefusal(String programId) {
    if (_records[programId]?.state == BroadcastExtensionState.refused) {
      _records.remove(programId);
    }
  }
}

/// The minutes between two end times, for telling the user.
int extendedMinutes(DateTime from, DateTime to) =>
    (to.difference(from).inSeconds / Duration.secondsPerMinute).round();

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

/// An extension that was sent. Only [BroadcastExtensionGuard] changes it.
class BroadcastExtensionRecord {
  BroadcastExtensionRecord._({
    required this.programId,
    required this.endAt,
    required BroadcastExtensionRecord? previous,
  }) : _previous = previous;

  final String programId;

  /// The end time that the extension was meant to move, if it was known.
  final DateTime? endAt;

  /// Restored when this one turns out to have changed nothing.
  BroadcastExtensionRecord? _previous;

  /// Whether the user sent it from the menu, rather than the timer.
  bool get isManual => _isManual;
  bool _isManual = false;

  /// How often it was sent, without the times that never left the device.
  int get sendCount => _sendCount;
  int _sendCount = 0;

  /// Whether a response is still awaited.
  bool get isSending => _response != null;

  /// Completes when the response came, or failed to come.
  Future<void> get answered => _response?.future ?? Future<void>.value();
  Completer<void>? _response;

  DateTime? _answeredAt;

  BroadcastExtensionState get state => _state;
  BroadcastExtensionState _state = BroadcastExtensionState.unresolved;

  /// Whether nobody has given up yet on seeing the end time move.
  bool get isOpen =>
      state == BroadcastExtensionState.unresolved ||
      state == BroadcastExtensionState.accepted;

  /// See [BroadcastExtensionGuard.markDoubtTold].
  bool get isDoubtTold => _isDoubtTold;
  bool _isDoubtTold = false;

  /// Whether the user was told the final result.
  bool get isReported => _isReported;
  bool _isReported = false;
}
