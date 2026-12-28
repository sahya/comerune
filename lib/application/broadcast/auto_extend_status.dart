/// What the automatic extension is doing, for telling the user (Issue #888).
enum AutoExtendPhase {
  /// Switched OFF, or the broadcast ended or was disconnected by the user.
  off,

  /// The user is not logged in, so nothing can be sent.
  loginRequired,

  /// The end time could not be found out yet, so nothing can be planned.
  endTimeUnknown,

  /// Waits until [AutoExtendStatus.extendAt].
  scheduled,

  /// It is time to extend, and the program is being checked first; or the end
  /// time is being looked up for the first time.
  checking,

  /// An extension was sent, and whether it was applied is being checked.
  confirming,

  /// It could not be found out whether the extension was applied.
  unconfirmed,

  /// The broadcast was not extended, and it is not tried again.
  failed,

  /// The broadcast was not extended, because the server allows no more.
  limitReached,

  /// The server says that the broadcast has ended.
  ended,
}

class AutoExtendStatus {
  const AutoExtendStatus(this.phase, {this.extendAt, this.endAt});

  final AutoExtendPhase phase;

  /// Whether an extension may still come, or its result is still awaited.
  bool get isPending => switch (phase) {
    AutoExtendPhase.endTimeUnknown ||
    AutoExtendPhase.scheduled ||
    AutoExtendPhase.checking ||
    AutoExtendPhase.confirming => true,
    AutoExtendPhase.off ||
    AutoExtendPhase.loginRequired ||
    AutoExtendPhase.unconfirmed ||
    AutoExtendPhase.failed ||
    AutoExtendPhase.limitReached ||
    AutoExtendPhase.ended => false,
  };

  /// When the broadcast will be extended. Only for
  /// [AutoExtendPhase.scheduled].
  final DateTime? extendAt;

  /// When the broadcast ends. Only for [AutoExtendPhase.failed] and
  /// [AutoExtendPhase.limitReached].
  final DateTime? endAt;
}
