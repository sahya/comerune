import 'ndgr_client.dart';
import 'session_ws_client.dart';

/// Upper bounds for each step of one attempt to connect to a program
/// (Issue #1035).
///
/// A server that accepts a request but never answers must not stop the
/// attempt, or neither the next retry nor FAILED is ever reached. Each step
/// therefore has its own limit, and [overall] is only a safety net for work
/// that has none (reading the stored session, closing old connections).
///
/// [overall] must stay above [stepsTotal], or an attempt that is slow but
/// still moving would be cut off. A unit test checks this.
abstract final class ConnectionAttemptTimeBudget {
  /// Program info API: opening the connection.
  static const Duration programInfoConnect = Duration(seconds: 10);

  /// Program info API: from sending the request to the response headers.
  static const Duration programInfoResponse = Duration(seconds: 10);

  /// Program info API: from the response headers to the end of the body.
  static const Duration programInfoBody = Duration(seconds: 10);

  /// The watch page, read at most once when the program info API gives no
  /// comment server (the whole fetch, every redirect included).
  static const Duration watchPageFetch = Duration(seconds: 20);

  /// Opening the session WebSocket.
  static const Duration sessionWsConnect =
      SessionWsClient.defaultConnectTimeout;

  /// Waiting for the session WebSocket to name the comment server.
  static const Duration endpointResolve =
      SessionWsClient.defaultEndpointResolveTimeout;

  /// NDGR: opening the connection.
  static const Duration ndgrConnect = NdgrClient.defaultConnectionTimeout;

  /// NDGR: from sending the first request to its response headers.
  static const Duration ndgrResponse = NdgrClient.defaultResponseTimeout;

  /// Opening the legacy comment WebSocket. Used instead of the NDGR steps, and
  /// shorter than they are, so it is not part of [stepsTotal].
  static const Duration legacyConnect = Duration(seconds: 10);

  /// Sum of the steps above on the longest path: the program info API gives no
  /// URL, and the session WebSocket named by the watch page leads to NDGR.
  static Duration get stepsTotal =>
      programInfoConnect +
      programInfoResponse +
      programInfoBody +
      watchPageFetch +
      sessionWsConnect +
      endpointResolve +
      ndgrConnect +
      ndgrResponse;

  /// The longest one whole attempt may take ([stepsTotal] is 95 s).
  static const Duration overall = Duration(seconds: 120);
}
