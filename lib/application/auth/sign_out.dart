import 'dart:developer' as developer;

import '../../data/auth/user_session_store.dart';
import 'oauth_auth_controller.dart';

/// Logs the user out of every login the app keeps.
///
/// Clears, in order:
///
/// 1. the WebView login session (`user_session` cookie in [sessionStore]),
/// 2. the WebView's own cookies ([clearWebViewCookies]),
/// 3. the OAuth tokens, when OAuth is wired up ([oauth]; Issue #1053).
///
/// The OAuth tokens are cleared even when clearing the WebView cookies
/// throws (that error is still rethrown), so a half logout never leaves
/// the tokens behind. A failure to clear the OAuth tokens does not stop
/// the logout: the cookie session is already gone, and only the error type
/// is logged.
///
/// [onSessionCleared] is called right after the first step, so that whatever
/// still uses the old login can stop even when a later step is slow or fails.
Future<void> signOutEverywhere({
  required UserSessionStore sessionStore,
  required Future<void> Function() clearWebViewCookies,
  void Function()? onSessionCleared,
  OAuthAuthController? oauth,
}) async {
  await sessionStore.clear();
  onSessionCleared?.call();
  try {
    await clearWebViewCookies();
  } finally {
    await _clearOAuthTokens(oauth);
  }
}

Future<void> _clearOAuthTokens(OAuthAuthController? oauth) async {
  if (oauth == null) {
    return;
  }
  try {
    await oauth.signOut();
  } on Object catch (error) {
    developer.log(
      'Failed to clear OAuth tokens on logout: ${error.runtimeType}',
      name: 'signOutEverywhere',
    );
  }
}
