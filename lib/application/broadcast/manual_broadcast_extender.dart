import 'dart:async';

import '../../app_logging.dart';
import '../../data/broadcast/broadcast_control_repository.dart';
import '../../data/connection/program_info_resolver.dart';
import 'broadcast_extension_guard.dart';

/// How an extension that the user asked for ended.
enum ManualExtensionStatus {
  /// The broadcast was extended.
  extended,

  /// Nothing was sent, because the broadcast had been extended already without
  /// the user knowing.
  alreadyExtended,

  /// The broadcast was not extended.
  failed,

  /// The broadcast was not extended, because the server allows no more.
  limitReached,

  /// The broadcast was not extended by as much as asked for, because of the
  /// limit. A shorter extension may still go through.
  overLimit,

  /// It is not known whether an extension, this one or the one before, was
  /// applied.
  unconfirmed,

  /// Nothing was sent, because the result of the extension before is still
  /// being waited for.
  stillChecking,
}

class ManualExtensionResult {
  const ManualExtensionResult(this.status, {this.minutes = 0, this.endAt});

  final ManualExtensionStatus status;

  /// How much longer the broadcast is, when it is known to be extended. For
  /// [ManualExtensionStatus.overLimit], how much was asked for.
  final int minutes;

  /// When the broadcast ends, if known. Only for
  /// [ManualExtensionStatus.limitReached] and
  /// [ManualExtensionStatus.overLimit].
  final DateTime? endAt;
}

/// Sends the extensions that the user asks for (Issue #888).
///
/// Shares a [BroadcastExtensionGuard] with the automatic extension, so that
/// neither sends while the other waits for a response or does not know what
/// its extension did.
class ManualBroadcastExtender {
  const ManualBroadcastExtender({
    required this.repository,
    required this.guard,
  });

  final BroadcastControlRepository repository;
  final BroadcastExtensionGuard guard;

  /// The shortest extension that the user can choose.
  static const int shortestMinutes = 30;

  /// The user is waiting in front of the dialog, so give up on reading soon.
  static const Duration _readTimeout = Duration(seconds: 5);

  /// Longer than a request to extend normally takes to fail.
  static const Duration _answerTimeout = Duration(seconds: 15);

  /// Extends the program by [minutes], unless that might extend it twice.
  ///
  /// [knownEndAt] is the end time that this app knew when the user started to
  /// choose. If the app saw it move since then, the user has to decide again.
  Future<ManualExtensionResult> extend({
    required String programId,
    required String userSession,
    required int minutes,
    required DateTime? knownEndAt,
  }) async {
    // When this takes too long, [_checkEarlier] finds that it is still awaited.
    await guard
        .recordOf(programId)
        ?.answered
        .timeout(_answerTimeout, onTimeout: () {});

    final ManualExtensionResult? earlier = await _checkEarlier(
      programId,
      userSession,
    );
    if (earlier != null) {
      return earlier;
    }
    final DateTime? endAt = guard.latestEndAt(programId);
    if (BroadcastExtensionGuard.isLater(knownEndAt, endAt)) {
      return ManualExtensionResult(
        ManualExtensionStatus.alreadyExtended,
        minutes: extendedMinutes(knownEndAt!, endAt!),
      );
    }

    // The broadcast may have been extended from another device. Without the
    // end time of right now, that would look like the result of this one.
    final BroadcastExtensionRecord? last = guard.recordOf(programId);
    final bool isRead = await _read(programId, userSession);
    final bool isAwaited =
        last != null && last.isSending && !guard.hasMoved(programId, last);
    if (isAwaited || !identical(guard.recordOf(programId), last)) {
      // The automatic one was sent in the meantime.
      return extend(
        programId: programId,
        userSession: userSession,
        minutes: minutes,
        knownEndAt: knownEndAt,
      );
    }
    return _send(
      programId,
      userSession,
      minutes,
      isRead ? guard.latestEndAt(programId) : null,
    );
  }

  /// Settles an earlier extension whose result the user does not know. Returns
  /// `null` when nothing speaks against sending another one.
  Future<ManualExtensionResult?> _checkEarlier(
    String programId,
    String userSession,
  ) async {
    final BroadcastExtensionRecord? record = guard.recordOf(programId);
    if (record == null ||
        !record.isOpen ||
        record.isReported ||
        record.isDoubtTold) {
      return null;
    }
    bool isRead = false;
    if (!guard.hasMoved(programId, record)) {
      isRead = await _read(programId, userSession);
    }
    if (guard.hasMoved(programId, record)) {
      guard.markReported(record);
      return ManualExtensionResult(
        ManualExtensionStatus.alreadyExtended,
        minutes: extendedMinutes(record.endAt!, guard.latestEndAt(programId)!),
      );
    }
    if (!guard.hadTimeToShow(record)) {
      return const ManualExtensionResult(ManualExtensionStatus.stillChecking);
    }
    if (!isRead ||
        record.endAt == null ||
        record.state == BroadcastExtensionState.accepted) {
      guard.markDoubtTold(record);
      return const ManualExtensionResult(ManualExtensionStatus.unconfirmed);
    }
    return null;
  }

  Future<ManualExtensionResult> _send(
    String programId,
    String userSession,
    int minutes,
    DateTime? endAt,
  ) async {
    final BroadcastExtensionRecord record = guard.startSending(
      programId,
      endAt,
      isManual: true,
    );
    BroadcastControlResult result;
    try {
      result = await repository.extendBroadcast(
        programId: programId,
        userSession: userSession,
        minutes: minutes,
      );
    } on Object catch (error) {
      // What escapes the repository may have happened after sending.
      appDebugLogLazy(
        () =>
            '[ManualBroadcastExtender] extendBroadcast threw: '
            '${error.runtimeType}',
      );
      result = const BroadcastControlResult(success: false);
    }
    guard.finishSending(record, result);

    switch (result.outcome) {
      case BroadcastControlOutcome.accepted:
        guard.markReported(record);
        return ManualExtensionResult(
          ManualExtensionStatus.extended,
          minutes: minutes,
        );
      case BroadcastControlOutcome.rejected:
        final bool isShortest = minutes <= shortestMinutes;
        if (isShortest) {
          guard.noteRefusal(programId, result);
        }
        if (result.errorCode == BroadcastControlErrorCode.extensionLimit) {
          return ManualExtensionResult(
            isShortest
                ? ManualExtensionStatus.limitReached
                : ManualExtensionStatus.overLimit,
            minutes: isShortest ? 0 : minutes,
            endAt: guard.latestEndAt(programId),
          );
        }
        return const ManualExtensionResult(ManualExtensionStatus.failed);
      case BroadcastControlOutcome.notSent:
        return const ManualExtensionResult(ManualExtensionStatus.failed);
      case BroadcastControlOutcome.unknown:
        break;
    }
    await _read(programId, userSession);
    if (guard.hasMoved(programId, record)) {
      guard.markReported(record);
      return ManualExtensionResult(
        ManualExtensionStatus.extended,
        minutes: extendedMinutes(record.endAt!, guard.latestEndAt(programId)!),
      );
    }
    return const ManualExtensionResult(ManualExtensionStatus.unconfirmed);
  }

  /// Reads the program and notes its end time. Returns whether that worked.
  Future<bool> _read(String programId, String userSession) async {
    try {
      final ProgramInfo info = await guard
          .readProgramInfo(programId: programId, userSession: userSession)
          .timeout(_readTimeout);
      return guard.noteProgramInfo(programId, info);
    } on Object catch (error) {
      appDebugLogLazy(
        () =>
            '[ManualBroadcastExtender] reading the program failed: '
            '${error.runtimeType}',
      );
      return false;
    }
  }
}
