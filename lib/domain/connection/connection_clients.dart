import '../models/comment_post_result.dart';

export '../models/comment_post_result.dart';

enum SessionWsEventType {
  disconnected,
  broadcastEnded,

  /// The server closed the connection and gave no reason that the app knows
  /// (Issue #1037).
  unknownDisconnectReason,
}

class SessionWsEvent {
  const SessionWsEvent(this.type);

  final SessionWsEventType type;
}

enum SessionWsConnectFailureKind {
  connectFailed,
  endpointResolveTimeout,
  endpointParseFailed,
  broadcastEnded,

  /// See [SessionWsEventType.unknownDisconnectReason].
  unknownDisconnectReason,

  /// No program has this ID.
  programNotFound,

  /// The program needs a login: the user is not logged in, or the session
  /// has expired.
  loginRequired,

  /// The user is not allowed to watch the program.
  notWatchable,
}

class SessionWsConnectException implements Exception {
  const SessionWsConnectException(this.kind, {this.cause});

  final SessionWsConnectFailureKind kind;
  final Object? cause;
}

abstract class SessionWsClient {
  Stream<SessionWsEvent> get events;

  Future<SessionEndpoints> connectAndResolveEndpoints();

  Future<CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  });

  Future<void> disconnect();
}

enum NdgrEventType {
  disconnected,
  stalled,
  broadcastEnded,

  /// A message arrived from the live part of the stream. Past comments
  /// fetched at the start of a connection do not count.
  liveMessageReceived,
}

class NdgrResumeCursor {
  const NdgrResumeCursor({this.at, this.next});

  final String? at;
  final String? next;
}

class NdgrEvent {
  const NdgrEvent(this.type, {this.resumeCursor});

  final NdgrEventType type;
  final NdgrResumeCursor? resumeCursor;
}

abstract class NdgrClient {
  Stream<NdgrEvent> get events;

  Future<void> connect(Uri viewApiUri, {NdgrResumeCursor? resumeCursor});

  Future<void> disconnect();
}

enum LegacyCommentEventType { disconnected, liveMessageReceived }

class LegacyCommentEvent {
  const LegacyCommentEvent(this.type);

  final LegacyCommentEventType type;
}

abstract class LegacyCommentClient {
  Stream<LegacyCommentEvent> get events;

  Future<void> connect(Uri wsUrl);

  Future<void> disconnect();
}

class SessionEndpoints {
  const SessionEndpoints({this.ndgrViewApiUri, this.legacyWsUrl});

  final Uri? ndgrViewApiUri;
  final Uri? legacyWsUrl;
}
