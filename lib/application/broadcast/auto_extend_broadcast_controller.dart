import 'dart:async';

import '../../app_logging.dart';
import '../../data/broadcast/broadcast_control_repository.dart';
import '../../data/connection/program_info_resolver.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/follow_program.dart';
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
    this.maxPlausibleRemaining = const Duration(hours: 24),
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

  /// 残りがこれより長い終了時刻は、おかしい値として使わない。
  final Duration maxPlausibleRemaining;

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
/// - 延長は「あと 30 分足す」指示で、重ねて送るとその分延びる。結果が分からない
///   ときは、終了時刻が延びたかを読み直して判断する。
/// - 終了時刻が延びたら `onEndTimeUpdated` で上位に通知し、次を予約する。
/// - 成功・失敗・確認できなかったことを、コメ欄のメッセージとして emit する。
///   失敗しても Switch は OFF にしない。
/// - Switch OFF / 配信終了 / アプリ background 移行で Timer をキャンセル。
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
    required this.failureMessage,
    required this.unconfirmedMessage,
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
  /// 終了時刻が実際に延びた分数。
  /// 文字列の所有・i18n 責務は host (presentation 層) に残し、本
  /// application 層は文字列リテラルを持たない設計。
  final String Function(int minutes) successMessageBuilder;

  /// 失敗時にコメ欄へ流すシステムメッセージ。i18n 済の表示文字列を
  /// host から渡す（理由は [successMessageBuilder] と同じ）。
  final String failureMessage;

  /// 延長を送ったが、延びたかどうかを確かめられなかったときのメッセージ。
  final String unconfirmedMessage;

  static const String _logName = 'AutoExtendBroadcastController';

  final AutoExtendBroadcastConfig _config;
  final AutoExtendClock _clock;

  /// Waits for the next check: near the end time, or one recheck interval.
  Timer? _timer;
  bool _disposed = false;
  bool _paused = false;

  bool _enabled = false;
  String _programId = '';
  String _userSession = '';

  /// Goes up whenever a check in progress must no longer act, because the
  /// controller was paused, disposed or given another state.
  int _generation = 0;

  bool _isChecking = false;

  /// Reads in a row that showed the end time unchanged after an extension was
  /// sent. Negative while the next read must not count, because it may come
  /// right after the sending.
  int _unchangedReads = -1;

  /// Server clock minus device clock, as of the last read.
  Duration _clockOffset = Duration.zero;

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
    final DateTime? previousEndAt = guard.latestEndAt(programId);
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
    } else if (guard.latestEndAt(programId) != previousEndAt) {
      _reschedule();
    }
  }

  /// Cancels the Timer without forgetting the desired state. Call when the app
  /// is no longer visible.
  void pause() {
    if (_disposed || _paused) {
      return;
    }
    _paused = true;
    _cancelCheck();
  }

  /// Restores Timer scheduling using the last applied state. Call from
  /// `AppLifecycleState.resumed`.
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
  }

  // ---- Internal ----

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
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

  /// Arms the Timer for the latest end time. A check in progress arms it by
  /// itself when it is done.
  void _reschedule() {
    if (_isChecking) {
      return;
    }
    _cancelTimer();
    _unchangedReads = -1;
    final DateTime? endAt = guard.latestEndAt(_programId);
    if (!_isActive || endAt == null) {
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

  Future<void> _check() async {
    _timer = null;
    _isChecking = true;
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
      case _NextStep.reschedule:
        _reschedule();
      case _NextStep.stop:
        // The host may have reported a later end time in the meantime.
        if (guard.latestEndAt(_programId) != endAtBefore) {
          _reschedule();
        }
    }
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
      return _NextStep.stop;
    }
    final Duration? remaining = _noteReading(info);
    if (_hasResultToReport()) {
      return _reportResult();
    }
    if (remaining == null || remaining <= Duration.zero) {
      return _recheckOrGiveUp();
    }
    if (remaining > _config.thresholdBeforeEnd) {
      return _NextStep.reschedule;
    }

    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record == null || guard.hasMoved(_programId, record)) {
      return _send(generation);
    }
    switch (record.state) {
      case BroadcastExtensionState.refused:
      case BroadcastExtensionState.unconfirmed:
        return _NextStep.stop;
      case BroadcastExtensionState.unresolved:
      case BroadcastExtensionState.accepted:
        break;
    }
    if (record.isSending) {
      // Sent from a screen that was closed since; its response is awaited.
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
    final DateTime? endAt = info?.endAt;
    final DateTime? serverTime = info?.serverTime;
    final DateTime? beginAt = info?.beginAt;
    if (info?.programStatus != ProgramStatus.onAir ||
        endAt == null ||
        serverTime == null ||
        (beginAt != null && !endAt.isAfter(beginAt)) ||
        endAt.difference(serverTime) > _config.maxPlausibleRemaining) {
      return null;
    }
    _clockOffset = serverTime.difference(_clock());
    guard.noteEndAt(_programId, endAt);
    return guard.latestEndAt(_programId)!.difference(serverTime);
  }

  _NextStep _recheckOrGiveUp() {
    final DateTime endAt = guard.latestEndAt(_programId)!;
    if (endAt.difference(_now()) > _config.giveUpBeforeEnd) {
      return _NextStep.recheck;
    }
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record != null && !guard.hasMoved(_programId, record)) {
      if (!record.isReported) {
        guard.markUnconfirmed(record);
        return _reportResult();
      }
      return _NextStep.stop;
    }
    _emitFailure(failureMessage);
    return _NextStep.stop;
  }

  Future<_NextStep> _send(int generation) async {
    final String programId = _programId;
    final BroadcastExtensionRecord record = guard.startSending(
      programId,
      guard.latestEndAt(programId)!,
    );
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
    guard.finishSending(record, result.outcome);
    _noteNewEndAt(record, result);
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

  void _noteNewEndAt(
    BroadcastExtensionRecord record,
    BroadcastControlResult result,
  ) {
    final int? endTimeSec = result.endTime;
    if (!result.success || endTimeSec == null) {
      return;
    }
    final Duration sinceEpoch = Duration(seconds: endTimeSec);
    final Duration limit =
        Duration(milliseconds: record.endAt.millisecondsSinceEpoch) +
        _config.maxPlausibleRemaining;
    if (sinceEpoch <= limit) {
      guard.noteEndAt(
        record.programId,
        DateTime.fromMillisecondsSinceEpoch(sinceEpoch.inMilliseconds),
      );
    }
  }

  /// Whether the last extension came to a result the user was not told about,
  /// possibly while the app was in the background or the screen was closed.
  bool _hasResultToReport() {
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    if (record == null || record.isReported) {
      return false;
    }
    return record.state == BroadcastExtensionState.refused ||
        record.state == BroadcastExtensionState.unconfirmed ||
        guard.hasMoved(_programId, record);
  }

  /// Whether an extension was sent whose result is not known yet.
  bool _hasOpenResult() {
    final BroadcastExtensionRecord? record = guard.recordOf(_programId);
    return record != null && !record.isReported && !record.isSending;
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
      _emitFailure(failureMessage);
      return _NextStep.stop;
    }
    if (!guard.hasMoved(_programId, record)) {
      _emitFailure(unconfirmedMessage);
      return _NextStep.stop;
    }
    final DateTime endAt = guard.latestEndAt(_programId)!;
    onEndTimeUpdated(endAt);
    final int seconds = endAt.difference(record.endAt).inSeconds;
    _emitSuccess((seconds / Duration.secondsPerMinute).round());
    return _NextStep.reschedule;
  }

  void _emitSuccess(int minutes) {
    final DateTime now = _clock();
    emitMessage(
      AppMessage(
        id: buildAutoExtendSuccessNotificationId(
          epochMilliseconds: now.millisecondsSinceEpoch,
          sequence: _nextSequence(),
        ),
        timestamp: now,
        content: successMessageBuilder(minutes),
        type: AppMessageType.notification,
      ),
    );
  }

  void _emitFailure(String content) {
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

  int _sequence = 0;
  int _nextSequence() => _sequence++;
}

/// What the controller does after one check.
enum _NextStep {
  /// Read the program again after the recheck interval.
  recheck,

  /// Wait for the next end time.
  reschedule,

  /// Nothing more to do until the state changes.
  stop,
}
