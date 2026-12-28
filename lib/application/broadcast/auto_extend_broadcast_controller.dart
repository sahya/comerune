import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../app_logging.dart';
import '../../data/broadcast/broadcast_control_repository.dart';
import '../../data/connection/program_info_resolver.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/follow_program.dart';
import 'auto_extend_status.dart';
import 'broadcast_extension_guard.dart';

/// Issue #876: a clock abstraction so the controller can be tested with
/// `fake_async` without bringing in a third-party clock package. The
/// production default reads the real system wall clock.
typedef AutoExtendClock = DateTime Function();

/// Issue #876: source of truth for the controller's tunable thresholds.
/// Kept as a separate immutable object so future Issue (per-user
/// configuration) can swap values without rewriting the controller.
class AutoExtendBroadcastConfig {
  const AutoExtendBroadcastConfig({
    this.thresholdBeforeEnd = const Duration(minutes: 5),
    this.checkBeforeEnd = const Duration(minutes: 4, seconds: 40),
    this.giveUpBeforeEnd = const Duration(minutes: 1),
    this.recheckInterval = const Duration(seconds: 30),
    this.firstLookupDelay = const Duration(seconds: 5),
    this.maxLookupInterval = const Duration(minutes: 4),
    this.extendMinutes = 30,
    this.maxSends = 2,
    this.confirmReads = 2,
  });

  /// 残りがこれより長いときは延長を送らない。Issue #876 では 5 分固定。
  final Duration thresholdBeforeEnd;

  /// 番組情報の確認を始める残り時間。[thresholdBeforeEnd] より少し短くし、
  /// 5 分ちょうどに延長するほかの配信ツールがあれば、その結果を先に見つける。
  final Duration checkBeforeEnd;

  /// 番組情報を読めないまま残りがこれ以下になったら、読み直しをやめて知らせる。
  final Duration giveUpBeforeEnd;

  /// 番組情報を読み直す間隔。
  final Duration recheckInterval;

  /// 終了時刻が分からないとき、番組情報を最初に読むまでの時間。上位から少し遅れ
  /// て届くことが多いので、すぐには読まない。読めなければ、間を倍に広げながら
  /// [maxLookupInterval] まで延ばして読み直す。
  final Duration firstLookupDelay;

  /// 終了時刻を探す間隔の上限。[checkBeforeEnd] より短くし、読めるようになれば
  /// 終了前に間に合うようにする。
  final Duration maxLookupInterval;

  /// 自動延長 API に渡す `minutes`。Issue #876 では 30 分固定。
  final int extendMinutes;

  /// 1 つの終了時刻につき延長を送る回数の上限。2 回目を送るのは、1 回目の
  /// 結果が分からず、終了時刻が延びていないことを確かめた後だけ。
  final int maxSends;

  /// 延長が通っていないとみなすまでに、終了時刻が変わっていないことを確かめる
  /// 回数。
  final int confirmReads;
}

/// Issue #876: timer-driven auto-extension orchestrator.
///
/// 責務:
/// - Switch ON の間、終了の少し前に番組情報を読み直し、放送中で残り 5 分以下と
///   確かめられたときだけ `extendBroadcast` を呼ぶ（Issue #888）。
/// - 上位が終了時刻を知らないときは、番組情報から探す。
/// - 延長は「あと 30 分足す」指示で、重ねて送るとその分延びる。結果が分からない
///   ときは、終了時刻が延びたかを読み直して判断する。
/// - 終了時刻が延びたら `onEndTimeUpdated` で上位に通知し、次を予約する。
/// - 成功・失敗・確認できなかったことを、コメ欄のメッセージとして emit する。
///   失敗しても Switch は OFF にしない。
/// - Switch OFF / 配信終了 / [pause] で Timer をキャンセル。
///
/// 状態の所有:
/// - 「Switch ON/OFF」「programId」「userSession」と、上位が知っている
///   「endAt」は、変化のたびに [update] で渡される。渡された endAt は、いつ
///   確かめるかを決めるためだけに使う。
/// - 「これまでに見た最新の終了時刻」「送った延長」は、画面を開き直しても
///   消えないよう [BroadcastExtensionGuard] が持つ。
class AutoExtendBroadcastController {
  AutoExtendBroadcastController({
    required this.repository,
    required this.guard,
    required this.emitMessage,
    required this.onEndTimeUpdated,
    required this.successMessageBuilder,
    required this.failureMessageBuilder,
    required this.limitMessageBuilder,
    required this.unconfirmedMessage,
    this.startMessageBuilder,
    this.onResult,
    AutoExtendBroadcastConfig config = const AutoExtendBroadcastConfig(),
    AutoExtendClock? clock,
  }) : _config = config,
       _clock = clock ?? DateTime.now;

  final BroadcastControlRepository repository;

  final BroadcastExtensionGuard guard;

  /// コメ欄にシステムメッセージを emit するためのコールバック。null
  /// (= host が TimelineStore を持たない構成) の場合は drop される
  /// 設計を想定し、呼出元で null-safe に渡すこと。
  final void Function(AppMessage message) emitMessage;

  /// 自動延長で延びた後の `endAt` を上位に通知するコールバック。
  final void Function(DateTime newEndAt) onEndTimeUpdated;

  /// 成功時にコメ欄へ流すシステムメッセージの文字列ビルダー。引数は
  /// 終了時刻が実際に延びた分数と、新しい終了時刻。
  /// 文字列の所有・i18n 責務は host (presentation 層) に残し、本
  /// application 層は文字列リテラルを持たない設計。
  final String Function(int minutes, DateTime newEndAt) successMessageBuilder;

  /// 失敗時にコメ欄へ流すシステムメッセージの文字列ビルダー。引数は、延びな
  /// かった終了時刻。
  final String Function(DateTime endAt) failureMessageBuilder;

  /// [failureMessageBuilder] の代わりに、これ以上延長できないと分かったときに使う。
  final String Function(DateTime endAt) limitMessageBuilder;

  /// 延長を送ったが、延びたかどうかを確かめられなかったときのメッセージ。
  final String unconfirmedMessage;

  /// ON のまま番組を開いたときに、番組ごとに 1 回だけコメ欄へ流すメッセージ。
  /// 引数は延長する時刻で、終了時刻が分からないときは null。渡さなければ流さ
  /// ない。
  final String Function(DateTime? extendAt)? startMessageBuilder;

  /// 延長の結果が決まるたびに、[emitMessage] に加えて呼ぶ。画面が見えていない
  /// とき、host が通知で知らせるため。
  final void Function(AutoExtendResult result)? onResult;

  static const String _logName = 'AutoExtendBroadcastController';

  final AutoExtendBroadcastConfig _config;
  final AutoExtendClock _clock;

  /// Waits for the next check: near the end time, or one recheck interval.
  Timer? _timer;

  /// Waits for telling that the Switch is ON; see [startMessageBuilder].
  Timer? _startMessageTimer;

  /// Why nothing more happens for the current end time, unless the record in
  /// [guard] says so.
  bool _hasGivenUp = false;
  bool _hasProgramEnded = false;

  /// How often the program was read in vain to find an end time that nobody
  /// knows.
  int _failedLookups = 0;

  final _StatusChanges _statusChanges = _StatusChanges();
  bool _isStatusChangePending = false;

  bool _disposed = false;
  bool _paused = false;

  bool _enabled = false;
  String _programId = '';
  String _userSession = '';

  /// Goes up whenever a check in progress must no longer act, because the
  /// controller was paused, disposed or given another state.
  int _generation = 0;

  bool _isChecking = false;

  /// The end time that was the latest when the Timer was last armed.
  DateTime? _scheduledEndAt;

  /// Reads in a row that showed the end time unchanged after an extension was
  /// sent. Negative while the next read must not count, because it may come
  /// right after the sending.
  int _unchangedReads = -1;

  /// Server clock minus device clock, as of the last read.
  Duration _clockOffset = Duration.zero;

  /// Notifies when [status] may have changed. Never during a build of the host,
  /// which calls [update] from there.
  Listenable get statusChanges => _statusChanges;

  /// What to tell the user now.
  AutoExtendStatus get status {
    if (!_enabled) {
      return const AutoExtendStatus(AutoExtendPhase.off);
    }
    if (_programId.isEmpty || _userSession.isEmpty) {
      return const AutoExtendStatus(AutoExtendPhase.loginRequired);
    }
    final DateTime? endAt = guard.latestEndAt(_programId);
    if (endAt == null) {
      if (_hasProgramEnded) {
        return const AutoExtendStatus(AutoExtendPhase.ended);
      }
      return _failedLookups == 0
          ? const AutoExtendStatus(AutoExtendPhase.checking)
          : const AutoExtendStatus(AutoExtendPhase.endTimeUnknown);
    }
    final DateTime extendAt = endAt.subtract(_config.checkBeforeEnd);
    final bool isDue = !_now().isBefore(extendAt);
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record != null && !guard.isSettled(_programId, record)) {
      if (record.state == BroadcastExtensionState.refused) {
        return _failedStatus(endAt);
      }
      if (record.state == BroadcastExtensionState.unconfirmed) {
        return const AutoExtendStatus(AutoExtendPhase.unconfirmed);
      }
      // An accepted one that the user knows of matters only as long as the new
      // end time does not show.
      if (!record.isReported || isDue) {
        return const AutoExtendStatus(AutoExtendPhase.confirming);
      }
    }
    if (_hasProgramEnded) {
      return const AutoExtendStatus(AutoExtendPhase.ended);
    }
    if (_hasGivenUp) {
      return _failedStatus(endAt);
    }
    return isDue
        ? const AutoExtendStatus(AutoExtendPhase.checking)
        : AutoExtendStatus(AutoExtendPhase.scheduled, extendAt: extendAt);
  }

  AutoExtendStatus _failedStatus(DateTime endAt) => AutoExtendStatus(
    guard.isAtLimit(_programId)
        ? AutoExtendPhase.limitReached
        : AutoExtendPhase.failed,
    endAt: endAt,
  );

  /// Whether [pause] stopped it.
  bool get isPaused => _paused;

  /// Test-only accessor for white-box assertions. Returns whether the
  /// controller currently has a scheduled Timer waiting to fire.
  bool get hasScheduledTimerForTesting => _timer != null;

  bool get _isActive =>
      !_disposed &&
      !_paused &&
      _enabled &&
      _programId.isNotEmpty &&
      _userSession.isNotEmpty;

  /// Apply the latest desired state. Called by the screen state on:
  /// - Switch toggle
  /// - widget rebuild with a different `endAt` (e.g. after manual extend
  ///   propagated `BroadcastControlResult.endTime` upstream)
  /// - programId / userSession change
  ///
  /// Redundant calls are no-ops, and so is an [endAt] that is missing or older
  /// than one already seen.
  void update({
    required bool enabled,
    required String programId,
    required String userSession,
    required DateTime? endAt,
  }) {
    if (_disposed) {
      return;
    }
    if (programId.isNotEmpty && endAt != null) {
      guard.noteEndAt(programId, endAt);
    }
    final bool targetChanged =
        _enabled != enabled ||
        _programId != programId ||
        _userSession != userSession;
    final bool isSwitchedOff = _enabled && !enabled && _programId == programId;
    _enabled = enabled;
    _programId = programId;
    _userSession = userSession;
    if (targetChanged) {
      _cancelCheck();
      guard.forgetRefusal(programId);
      _reschedule();
      if (isSwitchedOff && _hasOpenResult()) {
        _timer = Timer(Duration.zero, _reportOpenResult);
      }
    } else if (guard.latestEndAt(programId) != _scheduledEndAt) {
      _reschedule();
    }
    _notifyStatus();
  }

  /// Cancels the Timer without forgetting the desired state. Call when the app
  /// is no longer visible and nothing keeps it going in the background.
  void pause() {
    if (_disposed || _paused) {
      return;
    }
    _paused = true;
    _cancelCheck();
  }

  /// Restores Timer scheduling using the last applied state. Does nothing
  /// unless [pause] was called.
  void resume() {
    if (_disposed || !_paused) {
      return;
    }
    _paused = false;
    _reschedule();
  }

  /// Releases the Timer. Safe to call multiple times.
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _cancelCheck();
    _statusChanges.dispose();
  }

  // ---- Internal ----

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
    _startMessageTimer?.cancel();
    _startMessageTimer = null;
  }

  /// Also stops a check that is waiting for the server from acting on the
  /// answer. A request already sent cannot be taken back; [guard] still learns
  /// its outcome.
  void _cancelCheck() {
    _generation += 1;
    _isChecking = false;
    _cancelTimer();
  }

  /// The server clock, as far as is known.
  DateTime _now() => _clock().add(_clockOffset);

  /// Arms the Timer for the latest end time. When none is known, arms it for
  /// looking it up. A check in progress arms it by itself when it is done.
  void _reschedule() {
    if (_isChecking) {
      return;
    }
    _cancelTimer();
    _unchangedReads = -1;
    final DateTime? endAt = guard.latestEndAt(_programId);
    _scheduledEndAt = endAt;
    _hasGivenUp = false;
    _hasProgramEnded = false;
    _failedLookups = 0;
    _armStartMessage(endAt);
    if (!_isActive) {
      return;
    }
    if (endAt == null) {
      _timer = Timer(_lookupDelay(), _check);
      return;
    }
    Duration delay = endAt.subtract(_config.checkBeforeEnd).difference(_now());
    if (delay.isNegative || _hasResultToReport()) {
      // A zero-delay Timer rather than a synchronous call, so the host's
      // setState pipeline can settle first (avoids re-entering setState
      // during build).
      delay = Duration.zero;
    }
    _timer = Timer(delay, _check);
  }

  /// Doubles with every failure: nothing may ever come of it, for as long as the
  /// broadcast goes on.
  Duration _lookupDelay() {
    Duration delay = _config.firstLookupDelay;
    for (
      int i = 0;
      i < _failedLookups && delay < _config.maxLookupInterval;
      i++
    ) {
      delay *= 2;
    }
    return delay < _config.maxLookupInterval
        ? delay
        : _config.maxLookupInterval;
  }

  Future<void> _check() async {
    _timer = null;
    _isChecking = true;
    _notifyStatus();
    final int generation = _generation;
    final DateTime? endAtBefore = guard.latestEndAt(_programId);
    _NextStep next;
    try {
      next = await _checkOnce(generation);
    } on Object catch (error) {
      // Only a host callback can throw here. Go on, so that one failure does
      // not stop the extension for the rest of the broadcast.
      appDebugLogLazy(
        () => '[$_logName] the check failed: ${error.runtimeType}',
      );
      next = _NextStep.recheck;
    }
    if (generation != _generation) {
      return;
    }
    _isChecking = false;
    switch (next) {
      case _NextStep.recheck:
        _timer = Timer(_config.recheckInterval, _check);
      case _NextStep.lookUpAgain:
        _failedLookups += 1;
        _timer = Timer(_lookupDelay(), _check);
      case _NextStep.reschedule:
        _reschedule();
      case _NextStep.stop:
        // The host may have reported a later end time in the meantime.
        if (guard.latestEndAt(_programId) != endAtBefore) {
          _reschedule();
        }
    }
    _notifyStatus();
  }

  /// Reads the program once and extends it if that is due. Whether to send is
  /// decided only by what the server says now, never by the end time the host
  /// passed in, which may be out of date.
  Future<_NextStep> _checkOnce(int generation) async {
    if (_hasResultToReport()) {
      return _reportResult();
    }
    final ProgramInfo? info = await _readProgramInfo();
    if (generation != _generation) {
      return _NextStep.stop;
    }
    if (info?.programStatus == ProgramStatus.ended) {
      _hasProgramEnded = true;
      return _NextStep.stop;
    }
    final Duration? remaining = _noteReading(info);
    if (_hasResultToReport()) {
      return _reportResult();
    }
    if (guard.latestEndAt(_programId) == null) {
      return _NextStep.lookUpAgain;
    }
    if (remaining == null || remaining <= Duration.zero) {
      return _recheckOrGiveUp();
    }
    if (remaining > _config.thresholdBeforeEnd) {
      return _NextStep.reschedule;
    }

    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record == null || guard.isSettled(_programId, record)) {
      return _send(generation);
    }
    if (!record.isOpen) {
      return _NextStep.stop;
    }
    if (record.isSending) {
      // Sent by the user, or from a screen that was closed since.
      _unchangedReads = -1;
      return _NextStep.recheck;
    }
    _unchangedReads += 1;
    if (_unchangedReads < _config.confirmReads) {
      return _NextStep.recheck;
    }
    if (record.state == BroadcastExtensionState.unresolved &&
        record.sendCount < _config.maxSends) {
      return _send(generation);
    }
    guard.markUnconfirmed(record);
    return _reportResult();
  }

  Future<ProgramInfo?> _readProgramInfo() async {
    try {
      return await guard.readProgramInfo(
        programId: _programId,
        userSession: _userSession,
      );
    } on Object catch (error) {
      appDebugLogLazy(
        () => '[$_logName] reading the program failed: ${error.runtimeType}',
      );
      return null;
    }
  }

  /// Takes over the end time and the clock of [info], and returns the time
  /// left, or `null` when [info] cannot be relied on.
  Duration? _noteReading(ProgramInfo? info) {
    if (info == null || !guard.noteProgramInfo(_programId, info)) {
      return null;
    }
    final DateTime serverTime = info.serverTime!;
    _clockOffset = serverTime.difference(_clock());
    return guard.latestEndAt(_programId)!.difference(serverTime);
  }

  _NextStep _recheckOrGiveUp() {
    final DateTime endAt = guard.latestEndAt(_programId)!;
    if (endAt.difference(_now()) > _config.giveUpBeforeEnd) {
      return _NextStep.recheck;
    }
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record != null &&
        !guard.hasMoved(_programId, record) &&
        !(record.isReported && guard.isSettled(_programId, record))) {
      if (record.isOpen) {
        guard.markUnconfirmed(record);
        return _reportResult();
      }
      return _NextStep.stop;
    }
    _hasGivenUp = true;
    _emitNotExtended(endAt);
    return _NextStep.stop;
  }

  Future<_NextStep> _send(int generation) async {
    final String programId = _programId;
    final BroadcastExtensionRecord record = guard.startSending(
      programId,
      guard.latestEndAt(programId)!,
    );
    _notifyStatus();
    BroadcastControlResult result;
    try {
      result = await repository.extendBroadcast(
        programId: programId,
        userSession: _userSession,
        minutes: _config.extendMinutes,
      );
    } on Object catch (error) {
      // The repository maps failures into a result; anything that escapes may
      // have happened after sending, so the outcome is unknown.
      appDebugLogLazy(
        () => '[$_logName] extendBroadcast threw: ${error.runtimeType}',
      );
      result = const BroadcastControlResult(success: false);
    }
    // Noted even when this check was cancelled, so that the next one, maybe
    // from another screen, knows about it.
    guard.finishSending(record, result);
    if (result.outcome == BroadcastControlOutcome.rejected) {
      guard.noteRefusal(programId, result);
    }
    _notifyStatus();
    if (generation != _generation) {
      // The Switch was turned OFF or the app was hidden meanwhile. What the
      // extension did still has to be told; a check that started since then
      // does so itself.
      if (!_disposed && !_isChecking && _programId == programId) {
        if (_hasResultToReport()) {
          _reportResult();
        } else if (!_enabled && _hasOpenResult()) {
          _reportOpenResult();
        }
      }
      return _NextStep.stop;
    }
    _unchangedReads = 0;
    if (_hasResultToReport()) {
      return _reportResult();
    }
    return result.outcome == BroadcastControlOutcome.notSent
        ? _recheckOrGiveUp()
        : _NextStep.recheck;
  }

  /// Whether the last extension came to a result the user was not told about,
  /// possibly while the app was in the background or the screen was closed.
  bool _hasResultToReport() {
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record == null || record.isManual || record.isReported) {
      return false;
    }
    return record.state == BroadcastExtensionState.refused ||
        record.state == BroadcastExtensionState.unconfirmed ||
        guard.hasMoved(_programId, record);
  }

  /// Whether an extension was sent whose result is not known yet.
  bool _hasOpenResult() {
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    return record != null &&
        !record.isManual &&
        !record.isReported &&
        !record.isSending;
  }

  /// Tells the user, after the Switch was turned OFF, about the extension from
  /// [_hasOpenResult]. Nothing looks its result up any more, but the broadcast
  /// may go on longer than the user expects.
  void _reportOpenResult() {
    _timer = null;
    if (!_hasResultToReport()) {
      guard.markUnconfirmed(guard.recordOf(_programId)!);
    }
    _reportResult();
  }

  /// Tells the user the result; see [_hasResultToReport].
  _NextStep _reportResult() {
    final BroadcastExtensionRecord record = guard.recordOf(_programId)!;
    guard.markReported(record);
    if (record.state == BroadcastExtensionState.refused) {
      _emitNotExtended(guard.latestEndAt(_programId) ?? record.endAt!);
      return _NextStep.stop;
    }
    if (!guard.hasMoved(_programId, record)) {
      _emitFailure(
        unconfirmedMessage,
        const AutoExtendResult(AutoExtendOutcome.unconfirmed),
      );
      return _NextStep.stop;
    }
    final DateTime endAt = guard.latestEndAt(_programId)!;
    onEndTimeUpdated(endAt);
    _emitSuccess(extendedMinutes(record.endAt!, endAt), endAt);
    return _NextStep.reschedule;
  }

  void _emitSuccess(int minutes, DateTime newEndAt) {
    onResult?.call(
      AutoExtendResult(
        AutoExtendOutcome.extended,
        endAt: newEndAt,
        minutes: minutes,
      ),
    );
    final DateTime now = _clock();
    emitMessage(
      AppMessage(
        id: buildAutoExtendSuccessNotificationId(
          epochMilliseconds: now.millisecondsSinceEpoch,
          sequence: _nextSequence(),
        ),
        timestamp: now,
        content: successMessageBuilder(minutes, newEndAt),
        type: AppMessageType.notification,
      ),
    );
  }

  void _emitNotExtended(DateTime endAt) {
    final bool isAtLimit = guard.isAtLimit(_programId);
    _emitFailure(
      isAtLimit ? limitMessageBuilder(endAt) : failureMessageBuilder(endAt),
      AutoExtendResult(
        isAtLimit ? AutoExtendOutcome.limitReached : AutoExtendOutcome.failed,
        endAt: endAt,
      ),
    );
  }

  void _emitFailure(String content, AutoExtendResult result) {
    onResult?.call(result);
    final DateTime now = _clock();
    emitMessage(
      AppMessage(
        id: buildAutoExtendFailureNotificationId(
          epochMilliseconds: now.millisecondsSinceEpoch,
          sequence: _nextSequence(),
        ),
        timestamp: now,
        content: content,
        type: AppMessageType.notification,
      ),
    );
  }

  /// Prepares to tell that the Switch is ON. It stays ON for the next
  /// broadcast, so the user may have forgotten about it.
  void _armStartMessage(DateTime? endAt) {
    if (startMessageBuilder == null ||
        !_isActive ||
        guard.isStartMessageDone(_programId)) {
      return;
    }
    // The end time often arrives a little later. A Timer even when it is known,
    // because the host may be building.
    _startMessageTimer = Timer(
      endAt == null ? _config.recheckInterval : Duration.zero,
      _emitStartMessage,
    );
  }

  void _emitStartMessage() {
    _startMessageTimer = null;
    guard.markStartMessageDone(_programId);
    final AutoExtendStatus status = this.status;
    final bool isLookingUp =
        status.phase == AutoExtendPhase.checking &&
        guard.latestEndAt(_programId) == null;
    if (status.phase != AutoExtendPhase.scheduled &&
        status.phase != AutoExtendPhase.endTimeUnknown &&
        !isLookingUp) {
      // About to extend, which will be told in a moment, or ended.
      return;
    }
    final DateTime now = _clock();
    emitMessage(
      AppMessage(
        id: buildAutoExtendStartNotificationId(
          epochMilliseconds: now.millisecondsSinceEpoch,
          sequence: _nextSequence(),
        ),
        timestamp: now,
        content: startMessageBuilder!(status.extendAt),
        type: AppMessageType.notification,
      ),
    );
  }

  void _notifyStatus() {
    if (_isStatusChangePending) {
      return;
    }
    _isStatusChangePending = true;
    scheduleMicrotask(() {
      _isStatusChangePending = false;
      if (!_disposed) {
        _statusChanges.notify();
      }
    });
  }

  int _sequence = 0;
  int _nextSequence() => _sequence++;
}

enum AutoExtendOutcome {
  extended,
  failed,

  /// Not extended, because the server allows no more.
  limitReached,

  unconfirmed,
}

/// How an extension went, for telling the user outside of the comment list.
class AutoExtendResult {
  const AutoExtendResult(this.outcome, {this.endAt, this.minutes = 0});

  final AutoExtendOutcome outcome;

  /// When the broadcast ends now. `null` only when [outcome] is
  /// [AutoExtendOutcome.unconfirmed].
  final DateTime? endAt;

  /// By how much the broadcast was extended.
  final int minutes;
}

class _StatusChanges extends ChangeNotifier {
  void notify() => notifyListeners();
}

/// What the controller does after one check.
enum _NextStep {
  /// Read the program again after the recheck interval.
  recheck,

  /// The end time is still not known. Read the program again, after a longer and
  /// longer wait.
  lookUpAgain,

  /// Wait for the next end time.
  reschedule,

  /// Nothing more to do until the state changes.
  stop,
}
