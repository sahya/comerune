/// What is known about whether the server applied a broadcast control
/// operation.
///
/// "Failed" is not enough for an operation that adds up, such as extending by
/// 30 minutes: sending it again after a lost response extends twice.
enum BroadcastControlOutcome {
  /// The server said it applied the operation. The response may still lack the
  /// new times: without [BroadcastControlResult.endTime], read the program
  /// again before relying on the old one.
  accepted,

  /// The server refused the operation, so nothing changed.
  rejected,

  /// The request never left the device, so nothing changed.
  notSent,

  /// The request may have reached the server, and it is not known whether it
  /// was applied (timeout, lost connection, server error, unreadable
  /// response). Check the state of the program before sending it again.
  unknown,
}

/// Result of a broadcast control operation (start, stop, or extend).
class BroadcastControlResult {
  /// Without [outcome], a failure counts as [BroadcastControlOutcome.unknown],
  /// the reading that never leads to sending an operation twice.
  const BroadcastControlResult({
    required this.success,
    this.startTime,
    this.endTime,
    this.errorCode,
    this.errorMessage,
    BroadcastControlOutcome? outcome,
  }) : assert(
         outcome == null ||
             success == (outcome == BroadcastControlOutcome.accepted),
         'outcome must be accepted exactly when success is true',
       ),
       outcome =
           outcome ??
           (success
               ? BroadcastControlOutcome.accepted
               : BroadcastControlOutcome.unknown);

  /// Whether the operation completed successfully.
  final bool success;

  /// Whether the server applied the operation, as far as is known.
  final BroadcastControlOutcome outcome;

  /// Unix timestamp (seconds) when the broadcast started.
  final int? startTime;

  /// Unix timestamp (seconds) when the broadcast ends (or ended). Can be null
  /// even on success.
  final int? endTime;

  /// Error code from the API or one set on the client.
  ///
  /// See [BroadcastControlErrorCode] for the canonical set of known codes.
  final String? errorCode;

  /// Human-readable error description.
  ///
  /// Used for logging / debugging. The presentation layer maps user-visible
  /// messages from [errorCode] via `broadcastControlErrorMessage`, so the raw
  /// `errorMessage` does not need to be localised.
  final String? errorMessage;

  /// Whether the error indicates the program already ended (HTTP 409).
  bool get isAlreadyEnded => errorCode == BroadcastControlErrorCode.conflict;
}

/// Canonical error-code strings used by [BroadcastControlResult.errorCode].
///
/// Centralizing these avoids drift between the data layer (which produces
/// them) and the presentation layer (which maps them to user-facing
/// messages). The values are the wire strings we return to callers; they
/// are stable and safe to depend on.
///
/// Mirrors `CommentPostErrorCode` for symmetry between the two niconico
/// repositories.
class BroadcastControlErrorCode {
  const BroadcastControlErrorCode._();

  /// Client-side rejection: `programId` or `userSession` was empty.
  ///
  /// Distinguished from [malformedInput] so the UI can surface a
  /// sign-in prompt only in the truly-empty case.
  static const String invalidParams = 'INVALID_PARAMS';

  /// Client-side rejection: `programId` or `userSession` contained
  /// characters that could be used for CRLF header injection or lv path
  /// injection (see
  /// `NiconicoAuthedHttpClient.isValidAuthHeaderValue` /
  /// `NiconicoAuthedHttpClient.isValidLv`).
  ///
  /// Distinguished from [invalidParams] so the UI can surface a
  /// "malformed input" message instead of a misleading sign-in prompt
  /// when the fields are non-empty but structurally bad.
  static const String malformedInput = 'MALFORMED_INPUT';

  /// HTTP 400 — malformed request from the server's perspective.
  static const String badRequest = 'BAD_REQUEST';

  /// HTTP 401 — session missing or expired.
  static const String unauthorized = 'UNAUTHORIZED';

  /// HTTP 403 — caller does not have permission to control this program.
  static const String forbidden = 'FORBIDDEN';

  /// The server refused to extend the program any further. Set on the client:
  /// the server uses [forbidden] for this too, and only its message tells the
  /// two apart (Issue #888).
  static const String extensionLimit = 'EXTENSION_LIMIT';

  /// HTTP 404 — program not found (ended / private / typo).
  static const String notFound = 'NOT_FOUND';

  /// HTTP 409 — state conflict (e.g. program already ended).
  static const String conflict = 'CONFLICT';

  /// Transport-level exception (socket / timeout / TLS).
  static const String networkError = 'NETWORK_ERROR';
}
