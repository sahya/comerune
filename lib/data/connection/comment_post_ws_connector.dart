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
/// 1. disposing the previous client
/// 2. fetching the watch page for the authenticated WebSocket URL
/// 3. opening the WebSocket
/// 4. waiting for `postCommentResult`
///
/// On-device steps (reading the stored session, [post]'s `adoptClient`
/// callback) are not bounded.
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

  final Future<String> Function() _userSessionProvider;
  final WatchPageWebSocketUrlResolver _watchPageResolver;

  /// `null` uses the real WebSocket, bounded by [_connectTimeout].
  final SessionWsChannelFactory? _channelFactory;
  final Duration _disposePreviousTimeout;
  final Duration _connectTimeout;
  final Duration _responseTimeout;

  /// Posts [text] through [current] when it is connected. Otherwise
  /// disposes [current], opens a new comment-only client and posts
  /// through it.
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

    SessionWsClient? client = current;
    if (client == null || client.isDisposed || !client.isConnected) {
      client = null;
      try {
        client = await _openClient(
          lv: lv,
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
    }
    return client.postComment(text: text, vpos: vpos, isAnonymous: isAnonymous);
  }

  Future<SessionWsClient> _openClient({
    required String lv,
    required SessionWsClient? previous,
    required FutureOr<void> Function(SessionWsClient client) adoptClient,
  }) async {
    if (previous != null) {
      // A half-open socket can make close() slow; never let it stall the
      // post. A late close has no user-visible effect.
      await previous.dispose().timeout(
        _disposePreviousTimeout,
        onTimeout: () {},
      );
    }

    final String userSession = await _userSessionProvider();

    Uri? resolvedWsUri;
    if (userSession.isNotEmpty) {
      // `null` on any failure, including the fetch deadline; the client
      // then connects with cookie auth instead.
      final WatchPageWebSocketUrlResult result = await _watchPageResolver
          .resolve(lv: lv, userSession: userSession);
      resolvedWsUri = result.url;

      if (resolvedWsUri != null && _isAnonymousWsUri(resolvedWsUri)) {
        appDebugLog(
          '[CommentPostWsConnector] anonymous token despite user_session; '
          'falling back to cookie auth',
        );
        resolvedWsUri = null;
      }
    }

    final Map<String, String>? connectHeaders = userSession.isNotEmpty
        ? <String, String>{
            'Cookie': 'user_session=$userSession',
            'X-Niconico-Session': userSession,
          }
        : null;

    final SessionWsClient client = SessionWsClient(
      lv: lv,
      webSocketUri: resolvedWsUri,
      channelFactory: _channelFactory,
      startWatchingMode: SessionWsStartWatchingMode.commentOnly,
      connectHeaders: connectHeaders,
      connectTimeout: _connectTimeout,
      postCommentTimeout: _responseTimeout,
      // Comment-only: a post timeout means the socket is dead, so drop it
      // and reconnect on the next post. The fallback (full-mode) client is
      // shared with endpoint resolution and must not opt in.
      disconnectOnPostTimeout: true,
    );
    await adoptClient(client);
    await client.connect();
    return client;
  }

  static bool _isAnonymousWsUri(Uri uri) {
    final String? token = uri.queryParameters['audience_token'];
    return token != null && token.contains('anonymous');
  }
}
