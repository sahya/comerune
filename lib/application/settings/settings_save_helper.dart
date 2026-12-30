import 'dart:async';

import '../../app_logging.dart';
import '../../domain/models/app_settings.dart';
import 'settings_store.dart';

/// Logger name used when [updateStoredSettings] fails. Exposed as a top-level
/// constant so tests and grep-based audits can find every
/// settings-persistence error log line without depending on a private string.
const String settingsSaveHelperLoggerName = 'SettingsSaveHelper';

/// Returns a copy of [current] with one change made by the user.
///
/// It must take every other value from [current]. A value copied from
/// settings that were loaded earlier would undo what was saved since then.
typedef SettingsChange = AppSettings Function(AppSettings current);

/// Applies [change] to the settings that are stored now, and saves them.
///
/// This is how a screen saves a setting. [SettingsStore.save] writes every
/// setting, so saving the settings a screen loaded when it was opened would
/// undo what was changed elsewhere in the meantime, e.g. a word that a
/// comment command added to the dictionary (Issue #1155).
///
/// Updates of the same [store] run one after another. Those that arrive while
/// one is being written are written together, so dragging a slider does not
/// build up a queue. Nothing is written when [change] returns its argument.
///
/// Completes with the saved settings. A failure is logged via [appErrorLog]
/// and rethrown. The [AppSettings] payload is deliberately NOT included in
/// the log message: settings can carry user-authored content (NG word list,
/// favorite user IDs, dictionary rules, etc.) which must not be written to
/// logs.
Future<AppSettings> updateStoredSettings(
  SettingsStore store,
  SettingsChange change,
) {
  final _SettingsUpdateQueue queue = _queues[store] ??= _SettingsUpdateQueue(
    store,
  );
  return queue.add(change);
}

/// Fire-and-forget variant of [updateStoredSettings] for callers that cannot
/// `await` (synchronous UI handlers, optimistic in-memory updates).
///
/// A failure is only logged, because the call site has no place to surface
/// it.
void updateStoredSettingsUnawaited(SettingsStore store, SettingsChange change) {
  updateStoredSettings(store, change).ignore();
}

final Expando<_SettingsUpdateQueue> _queues = Expando<_SettingsUpdateQueue>();

class _SettingsUpdateQueue {
  _SettingsUpdateQueue(this._store);

  final SettingsStore _store;
  List<_PendingUpdate> _pending = <_PendingUpdate>[];
  bool _isRunning = false;

  Future<AppSettings> add(SettingsChange change) {
    final _PendingUpdate update = _PendingUpdate(change);
    _pending.add(update);
    if (!_isRunning) {
      unawaited(_run());
    }
    return update.completer.future;
  }

  Future<void> _run() async {
    _isRunning = true;
    while (_pending.isNotEmpty) {
      final List<_PendingUpdate> updates = _pending;
      _pending = <_PendingUpdate>[];
      await _write(updates);
    }
    _isRunning = false;
  }

  /// Never throws: the callers get the error through their futures.
  Future<void> _write(List<_PendingUpdate> updates) async {
    String step = 'load';
    try {
      final AppSettings latest = await _store.load();
      step = 'change';
      AppSettings next = latest;
      for (final _PendingUpdate update in updates) {
        next = update.change(next);
      }
      step = 'save';
      if (!identical(next, latest)) {
        await _store.save(next);
      }
      for (final _PendingUpdate update in updates) {
        update.completer.complete(next);
      }
    } on Object catch (error, stackTrace) {
      appErrorLog(
        name: settingsSaveHelperLoggerName,
        message: 'updateStoredSettings: $step FAILED',
        error: error,
        stackTrace: stackTrace,
      );
      for (final _PendingUpdate update in updates) {
        update.completer.completeError(error, stackTrace);
      }
    }
  }
}

class _PendingUpdate {
  _PendingUpdate(this.change);

  final SettingsChange change;
  final Completer<AppSettings> completer = Completer<AppSettings>();
}
