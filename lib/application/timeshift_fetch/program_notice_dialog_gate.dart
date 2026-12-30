import 'dart:developer';

/// Decides whether a notice dialog about the open program may be shown, and
/// remembers which program (lv) already had one, so a reconnect to the same program
/// does not show it again (Issue #639).
///
/// One record is shared by both notices shown as a dialog: "unsupported"
/// (Issue #639) and "program not found" (Issue #1069). Why the comments could
/// not be fetched is not a dialog and does not use this class; see
/// `TimeshiftFetchStarter.unavailableReason`.
///
/// Knows nothing about the screen: the caller presents the dialog. The
/// record is made by [tryAcquire] before the caller does so, and stays even
/// when the caller then finds that it cannot present anything.
class ProgramNoticeDialogGate {
  String? _shownLv;
  int? _loginStateKey;

  /// Whether a notice dialog may be shown now for the open program [lv].
  /// When it may, [lv] is recorded as already shown.
  ///
  /// Returns `false` when:
  ///
  /// - No program is open ([lv] is empty).
  /// - The current connection was streaming live ([hasStreamedLive]): a
  ///   broadcast watched live just ended while reconnecting, so only the
  ///   "broadcast ended" status is shown (Issue #1017). [lv] is not
  ///   recorded, so when the user opens the ended program again and a
  ///   notice is needed, it is shown once then. `TimeshiftFetchStarter`
  ///   normally stops "unsupported" earlier on the same condition; "program
  ///   not found" is stopped only here.
  /// - A notice was already shown for the same [lv], whichever it was.
  bool tryAcquire({required String lv, required bool hasStreamedLive}) {
    if (lv.isEmpty) {
      return false;
    }
    if (hasStreamedLive) {
      log(
        'Skipped program notice dialog (broadcast ended while live)',
        name: 'App',
      );
      return false;
    }
    if (_shownLv == lv) {
      return false;
    }
    _shownLv = lv;
    return true;
  }

  /// Call when a connection is prepared for [lv]. Forgets the record when
  /// [lv] is another program; a reconnect to the same program keeps it.
  void onProgramChanged(String lv) {
    if (_shownLv != lv) {
      _shownLv = null;
    }
  }

  /// Call with a key of the login state each time a connection is prepared.
  /// Forgets the record when the key differs from the previous call, so that
  /// opening the same program again after logging in or out can show a notice
  /// once more if it is still needed (Issue #1064). The first call only
  /// remembers the key.
  ///
  /// [loginStateKey] must be a hash, never the session value itself.
  void onLoginStateChecked(int loginStateKey) {
    final int? previous = _loginStateKey;
    _loginStateKey = loginStateKey;
    if (previous != null && previous != loginStateKey) {
      _shownLv = null;
    }
  }
}
