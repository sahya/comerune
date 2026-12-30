import 'dart:async';
import 'dart:io';

import '../../app_logging.dart';
import '../../domain/connection/session_ws_client.dart';
import '../../domain/models/comment_post_result.dart';
import 'comment_post_time_budget.dart';
import 'watch_page_web_socket_url_resolver.dart';

/// Posts a normal comment over the session WebSocket, opening a fresh
/// comment-only connection when there is no usable one (Issue #1029).
///
/// Every network step is bounded by [CommentPostTimeBudget], so the network
/// part of a post takes at most [CommentPostTimeBudget.total]:
///
/// 1. fetching the watch page for the authenticated WebSocket URL
/// 2. disposing the previous client
/// 3. opening the WebSocket
/// 4. waiting for `postCommentResult`
///
/// On-device steps (reading the stored session, [post]'s `adoptClient`
/// callback) are not bounded.
///
/// Every [post] reads the stored session first. Nothing is sent without one,
/// or over a connection that was opened without a login or with another one:
/// the user may have logged out, or switched accounts, since it was opened.
///
/// A comment is sent at most once per [post] call. When the watch page
/// cannot be read, the connection falls back to cookie authentication
/// before anything is sent, so the fallback never sends a second copy.
class CommentPostWsConnector {
  CommentPostWsConnector({
    required Future<String> Function() userSessionProvider,
    Uri? watchPageBaseUri,
    HttpClient Function()? httpClientFactory,
    SessionWsChannelFactory? channelFactory,
    Duration disposePreviousTimeout = CommentPostTimeBudget.disposePrevious,
    Duration watchPageFetchTimeout = CommentPostTimeBudget.watchPageFetch,
    Duration connectTimeout = CommentPostTimeBudget.connect,
    Duration responseTimeout = CommentPostTimeBudget.response,
  }) : _userSessionProvider = userSessionProvider,
       _watchPageResolver = WatchPageWebSocketUrlResolver(
         watchPageBaseUri: watchPageBaseUri,
         httpClientFactory: httpClientFactory,
         fetchTimeout: watchPageFetchTimeout,
       ),
       _channelFactory = channelFactory,
       _disposePreviousTimeout = disposePreviousTimeout,
       _connectTimeout = connectTimeout,
       _responseTimeout = responseTimeout;

  static const String _sessionHeader = 'X-Niconico-Session';

  final Future<String> Function() _userSessionProvider;
  final WatchPageWebSocketUrlResolver _watchPageResolver;

  /// `null` uses the real WebSocket, bounded by [_connectTimeout].
  final SessionWsChannelFactory? _channelFactory;
  final Duration _disposePreviousTimeout;
  final Duration _connectTimeout;
  final Duration _responseTimeout;

  /// Posts [text] through [current] when it is connected with the stored
  /// session. Otherwise opens a new comment-only client in place of
  /// [current], disposes [current] and posts through the new one.
  ///
  /// Returns [CommentPostErrorCode.unauthorized] without sending anything
  /// when no session is stored, or when the server gave [current] a guest
  /// URL, which it does when the stored session has expired. Nothing is sent
  /// either when the stored session cannot be read
  /// ([CommentPostErrorCode.networkError]).
  ///
  /// [adoptClient] receives the new client before it connects, so the
  /// caller can keep it as its active client (and dispose it on
  /// disconnect) even while the connection is being opened.
  /// If it throws, the client is never connected and nothing is sent.
  Future<CommentPostResult> post({
    required String lv,
    required String text,
    required int vpos,
    required bool isAnonymous,
    required SessionWsClient? current,
    required FutureOr<void> Function(SessionWsClient client) adoptClient,
  }) async {
    if (lv.isEmpty) {
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'lv is empty',
      );
    }

    final String userSession;
    try {
      userSession = await _userSessionProvider();
    } on Object catch (error) {
      appDebugLog(
        '[CommentPostWsConnector] post: reading the session failed: '
        '${error.runtimeType}',
      );
      return const CommentPostResult(
        success: false,
        errorCode: CommentPostErrorCode.networkError,
        errorMessage: 'Stored session could not be read',
      );
    }
    if (userSession.trim().isEmpty) {
      return _loginRequired;
    }

    SessionWsClient? client = current;
    if (client == null ||
        client.isDisposed ||
        !client.isConnected ||
        !_isOpenedWith(client, userSession)) {
      client = null;
      try {
        client = await _openClient(
          lv: lv,
          userSession: userSession,
          previous: current,
          adoptClient: adoptClient,
        );
      } on Object catch (error) {
        appDebugLog(
          '[CommentPostWsConnector] post: WS connect failed: '
          '${SessionWsLogSanitizer.sanitizeText('$error')}',
        );
      }
      if (client == null || client.isDisposed || !client.isConnected) {
        return const CommentPostResult(
          success: false,
          errorCode: CommentPostErrorCode.networkError,
          errorMessage: 'WebSocket not connected',
        );
      }
    } else if (_isGuest(client)) {
      return _loginRequired;
    }
    return client.postComment(text: text, vpos: vpos, isAnonymous: isAnonymous);
  }

  Future<SessionWsClient> _openClient({
    required String lv,
    required String userSession,
    required SessionWsClient? previous,
    required FutureOr<void> Function(SessionWsClient client) adoptClient,
  }) async {
    // `null` on any failure, including the fetch deadline; the client
    // then connects with cookie auth instead.
    final WatchPageWebSocketUrlResult result = await _watchPageResolver.resolve(
      lv: lv,
      userSession: userSession,
    );
    Uri? resolvedWsUri = result.url;
    if (resolvedWsUri != null && _isAnonymousWsUri(resolvedWsUri)) {
      appDebugLog(
        '[CommentPostWsConnector] anonymous token despite user_session; '
        'falling back to cookie auth',
      );
      resolvedWsUri = null;
    }

    final SessionWsClient client = SessionWsClient(
      lv: lv,
      webSocketUri: resolvedWsUri,
      channelFactory: _channelFactory,
      startWatchingMode: SessionWsStartWatchingMode.commentOnly,
      connectHeaders: <String, String>{
        'Cookie': 'user_session=$userSession',
        _sessionHeader: userSession,
      },
      connectTimeout: _connectTimeout,
      postCommentTimeout: _responseTimeout,
      // Comment-only: a post timeout means the socket is dead, so drop it
      // and reconnect on the next post. The fallback (full-mode) client is
      // shared with endpoint resolution and must not opt in.
      disconnectOnPostTimeout: true,
    );
    await adoptClient(client);
    if (previous != null) {
      // Only after the caller has replaced it: [previous] may be the
      // connection for watching, and its end would start a reconnect.
      //
      // A half-open socket can make close() slow; never let it stall the
      // post. A late close has no user-visible effect.
      await previous.dispose().timeout(
        _disposePreviousTimeout,
        onTimeout: () {},
      );
    }
    await client.connect();
    return client;
  }

  static const CommentPostResult _loginRequired = CommentPostResult(
    success: false,
    errorCode: CommentPostErrorCode.unauthorized,
    errorMessage: 'Login is required to post',
  );

  static bool _isOpenedWith(SessionWsClient client, String userSession) =>
      client.connectHeaders[_sessionHeader] == userSession;

  static bool _isGuest(SessionWsClient client) {
    final Uri? uri = client.webSocketUri;
    return uri != null && _isAnonymousWsUri(uri);
  }

  static bool _isAnonymousWsUri(Uri uri) {
    final String? token = uri.queryParameters['audience_token'];
    return token != null && token.contains('anonymous');
  }
}
