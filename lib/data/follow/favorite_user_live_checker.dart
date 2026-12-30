import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../app_logging.dart';
import '../../domain/models/follow_program.dart';

/// Checks whether favorite users are currently broadcasting on niconico.
///
/// Uses the broadcast-history API:
/// `GET https://live.nicovideo.jp/front/api/v2/user-broadcast-history?providerId={userId}&providerType=user&isIncludeNonPublic=false&offset=0&limit=1&withTotalCount=false`
///
/// Fetches only the most recent broadcast (`limit=1`) and checks whether its
/// status is `ON_AIR`. This is lightweight (small JSON response) and does not
/// require authentication.
///
/// Battery-efficiency features:
/// - **Concurrency throttling**: At most [maxConcurrentRequests] HTTP requests
///   run in parallel, reducing CPU/radio wake-ups.
/// - **Result caching**: The last known on-air map is cached for
///   [minInterval]. Calls within that window return the cache immediately.
/// - **Staggered requests**: Users already known to be on-air are checked
///   less frequently (every other cycle) to halve redundant traffic.
///
/// A failed check (no connection, HTTP error, unreadable response) says
/// nothing about the broadcast, so a user known to be on-air stays in the
/// result for up to [maxRetainedFailures] failed checks in a row.
class FavoriteUserLiveChecker {
  FavoriteUserLiveChecker({
    HttpClient? httpClient,
    Random? random,
    this.maxConcurrentRequests = 3,
    this.minInterval = const Duration(seconds: 10),
  }) : _httpClient = httpClient ?? HttpClient(),
       _random = random ?? Random() {
    _httpClient.connectionTimeout = const Duration(seconds: 10);
  }

  static const String _providerType = 'user';

  /// How many failed checks in a row keep a user in the result. The limit
  /// stops a broadcast that ended while offline from being listed for long.
  static const int maxRetainedFailures = 3;

  /// The schedule status value indicating an active broadcast.
  static const String _statusOnAir = 'ON_AIR';

  static const Duration _responseTimeout = Duration(seconds: 10);

  static const String _defaultUserAgent =
      'Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome Mobile Safari/537.36';

  final HttpClient _httpClient;

  /// Maximum number of HTTP requests that run concurrently.
  final int maxConcurrentRequests;

  /// Minimum interval between full network checks. Calls arriving before this
  /// window elapses return the cached result.
  final Duration minInterval;

  /// Result of the last network check, including the users retained after a
  /// failed one.
  Map<String, FollowProgram> _cachedOnAirMap = const <String, FollowProgram>{};

  /// When the last network check completed.
  DateTime? _lastCheckTime;

  /// Counter used to skip re-checking already-on-air users every other cycle.
  int _pollCycleCounter = 0;

  /// Failed checks in a row of the users retained in [_cachedOnAirMap].
  Map<String, int> _failureCounts = const <String, int>{};

  /// Checks broadcast status for the given [userIds].
  ///
  /// Returns a map of userId to [FollowProgram] for users who are currently
  /// broadcasting. Users who are not broadcasting are omitted. When a check
  /// fails, the user's previous status is kept (see [maxRetainedFailures]).
  ///
  /// When called within [minInterval] of the previous check, returns the
  /// cached result without making network requests.
  Future<Map<String, FollowProgram>> checkBroadcastStatus(
    Set<String> userIds,
  ) async {
    if (userIds.isEmpty) {
      _cachedOnAirMap = const <String, FollowProgram>{};
      _failureCounts = const <String, int>{};
      return const <String, FollowProgram>{};
    }

    // Return cached result when the minimum interval has not elapsed.
    if (_lastCheckTime != null &&
        DateTime.now().difference(_lastCheckTime!) < minInterval) {
      appDebugLogLazy(
        () =>
            '[FavoriteUserLiveChecker] returning cached result: count=${_cachedOnAirMap.length}',
      );
      return Map<String, FollowProgram>.of(_cachedOnAirMap);
    }

    appDebugLogLazy(
      () =>
          '[FavoriteUserLiveChecker] checking favorite users: count=${userIds.length}',
    );

    _pollCycleCounter++;

    // Split users into those that need checking this cycle.
    // Users already known to be on-air are only re-checked on even cycles,
    // halving redundant traffic for stable broadcasts. After a failed check
    // the status is uncertain, so those users are checked every cycle.
    final Set<String> usersToCheck = <String>{};
    for (final String userId in userIds) {
      final bool knownOnAir = _cachedOnAirMap.containsKey(userId);
      if (!knownOnAir ||
          _pollCycleCounter.isEven ||
          _failureCounts.containsKey(userId)) {
        usersToCheck.add(userId);
      }
    }

    appDebugLogLazy(
      () =>
          '[FavoriteUserLiveChecker] checking ${usersToCheck.length} of ${userIds.length} users (cycle=$_pollCycleCounter)',
    );

    // Run requests with concurrency throttling.
    final Map<String, _CheckResult> freshResults = await _checkWithThrottling(
      usersToCheck,
    );

    // Merge: start from the previous cache (filtered to current favorites),
    // then overlay fresh results. Users that were skipped this cycle, or whose
    // check failed, retain their cached on-air status.
    final Map<String, FollowProgram> merged = <String, FollowProgram>{};
    final Map<String, int> failureCounts = <String, int>{};
    for (final String userId in userIds) {
      final _CheckResult? fresh = freshResults[userId];
      if (fresh != null && !fresh.isFailure) {
        final FollowProgram? program = fresh.program;
        if (program != null) {
          merged[userId] = program;
        }
        continue;
      }
      final FollowProgram? cached = _cachedOnAirMap[userId];
      if (cached == null) {
        continue;
      }
      if (fresh != null) {
        final int failures = (_failureCounts[userId] ?? 0) + 1;
        if (failures > maxRetainedFailures) {
          continue;
        }
        failureCounts[userId] = failures;
      }
      merged[userId] = cached;
    }

    _cachedOnAirMap = merged;
    _failureCounts = failureCounts;
    _lastCheckTime = DateTime.now();

    appDebugLogLazy(
      () =>
          '[FavoriteUserLiveChecker] on-air favorites resolved: count=${merged.length}',
    );
    return Map<String, FollowProgram>.of(merged);
  }

  /// Invalidates the cached result so the next [checkBroadcastStatus] call
  /// will always perform network requests.
  void invalidateCache() {
    _lastCheckTime = null;
  }

  /// Runs HTTP checks for [userIds] with at most [maxConcurrentRequests]
  /// concurrent requests.
  Future<Map<String, _CheckResult>> _checkWithThrottling(
    Set<String> userIds,
  ) async {
    if (userIds.isEmpty) {
      return const <String, _CheckResult>{};
    }

    final List<String> queue = userIds.toList();
    final Map<String, _CheckResult> results = <String, _CheckResult>{};
    // Shared index incremented by each worker. Safe because Dart is
    // single-threaded: `index++` completes atomically before yielding
    // at the next `await`.
    int index = 0;

    Future<void> worker() async {
      while (true) {
        final int myIndex = index++;
        if (myIndex >= queue.length) {
          break;
        }
        final String userId = queue[myIndex];
        results[userId] = await _checkSingleUser(userId);
      }
    }

    final int workerCount = maxConcurrentRequests.clamp(1, queue.length);
    await Future.wait(
      List<Future<void>>.generate(workerCount, (_) => worker()),
    );

    return results;
  }

  /// Default backoff duration used when a 429 response lacks a Retry-After
  /// header.
  static const Duration _defaultRetryAfter = Duration(seconds: 2);

  /// Maximum Retry-After value we honour. Anything larger is treated as a
  /// permanent failure for this cycle to avoid blocking the worker too long.
  static const Duration _maxRetryAfter = Duration(seconds: 10);

  /// Maximum random jitter added to the retry delay to spread concurrent
  /// retries across time and avoid a thundering-herd effect.
  static const int _jitterMaxMs = 1000;

  final Random _random;

  Future<_CheckResult> _checkSingleUser(String userId) async {
    final String maskedUserId = _maskUserIdForLog(userId);
    try {
      final Uri uri = _buildUri(userId);
      final HttpClientResponse response = await _sendRequest(uri);

      if (response.statusCode == 429) {
        final Duration retryAfter = _parseRetryAfter(response);
        await response.drain<void>();

        if (retryAfter > _maxRetryAfter) {
          appDebugLogLazy(
            () =>
                '[FavoriteUserLiveChecker] user=$maskedUserId rate-limited (retry-after=${retryAfter.inSeconds}s > max), giving up',
          );
          return const _CheckResult.failure();
        }

        // Add random jitter to avoid thundering-herd retries.
        final int jitterMs = _random.nextInt(_jitterMaxMs);
        final Duration delay = retryAfter + Duration(milliseconds: jitterMs);
        appDebugLogLazy(
          () =>
              '[FavoriteUserLiveChecker] user=$maskedUserId rate-limited, retrying after ${delay.inMilliseconds}ms',
        );
        await Future<void>.delayed(delay);

        // Single retry — if this also fails, give up.
        final HttpClientResponse retryResponse = await _sendRequest(uri);
        // `await` keeps body-read errors inside this try/catch.
        return await _handleResponse(retryResponse, userId, maskedUserId);
      }

      return await _handleResponse(response, userId, maskedUserId);
    } on Exception catch (e) {
      appErrorLog(
        name: 'FavoriteUserLiveChecker',
        message:
            'Error checking broadcast status for favorite user $maskedUserId',
        error: e,
      );
    }
    return const _CheckResult.failure();
  }

  Uri _buildUri(String userId) {
    return Uri(
      scheme: 'https',
      host: 'live.nicovideo.jp',
      path: '/front/api/v2/user-broadcast-history',
      queryParameters: <String, String>{
        'providerId': userId,
        'providerType': _providerType,
        'isIncludeNonPublic': 'false',
        'offset': '0',
        'limit': '1',
        'withTotalCount': 'false',
      },
    );
  }

  Future<HttpClientResponse> _sendRequest(Uri uri) async {
    final HttpClientRequest request = await _httpClient.getUrl(uri);
    request.headers.set('User-Agent', _defaultUserAgent);
    return request.close().timeout(_responseTimeout);
  }

  Future<_CheckResult> _handleResponse(
    HttpClientResponse response,
    String userId,
    String maskedUserId,
  ) async {
    if (response.statusCode != 200) {
      appDebugLogLazy(
        () =>
            '[FavoriteUserLiveChecker] user=$maskedUserId http=${response.statusCode}',
      );
      await response.drain<void>();
      return const _CheckResult.failure();
    }

    final String body = await response.transform(utf8.decoder).join();
    return _parseResponse(userId, body);
  }

  /// Parses the `Retry-After` header from an HTTP response.
  ///
  /// Returns the parsed [Duration] if the header contains a valid number of
  /// seconds, or [_defaultRetryAfter] if the header is missing or unparseable.
  static Duration _parseRetryAfter(HttpClientResponse response) {
    final String? value = response.headers.value('retry-after');
    if (value != null) {
      final int? seconds = int.tryParse(value);
      if (seconds != null && seconds > 0) {
        return Duration(seconds: seconds);
      }
    }
    return _defaultRetryAfter;
  }

  /// Parses the broadcast-history API response. The result holds a program if
  /// the most recent one is currently ON_AIR, and is a failure if the response
  /// does not tell the status.
  _CheckResult _parseResponse(String userId, String body) {
    final String maskedUserId = _maskUserIdForLog(userId);
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        return const _CheckResult.failure();
      }

      final Object? data = decoded['data'];
      if (data is! Map<String, dynamic>) {
        return const _CheckResult.failure();
      }

      final Object? programsList = data['programsList'];
      if (programsList is! List) {
        return const _CheckResult.failure();
      }
      if (programsList.isEmpty) {
        return const _CheckResult.notOnAir();
      }

      final Object? first = programsList[0];
      if (first is! Map<String, dynamic>) {
        return const _CheckResult.failure();
      }

      final Object? program = first['program'];
      if (program is! Map<String, dynamic>) {
        return const _CheckResult.failure();
      }

      final Object? schedule = program['schedule'];
      if (schedule is! Map<String, dynamic>) {
        return const _CheckResult.failure();
      }

      final Object? status = schedule['status'];
      if (status is! String) {
        return const _CheckResult.failure();
      }
      if (status != _statusOnAir) {
        appDebugLogLazy(
          () =>
              '[FavoriteUserLiveChecker] user=$maskedUserId status=$status (not on-air)',
        );
        return const _CheckResult.notOnAir();
      }

      final String? programId = _extractNestedValue(first['id']);
      if (programId == null) {
        return const _CheckResult.failure();
      }

      final Object? rawTitle = program['title'];
      final String title = rawTitle is String ? rawTitle : '';

      appDebugLogLazy(
        () =>
            '[FavoriteUserLiveChecker] user=$maskedUserId on-air program=$programId',
      );

      // Guard against non-numeric map keys (e.g. stray "co0"-style values
      // entered via the favorites settings UI) so they are never persisted
      // as a user attribute key. The API only returns data for valid
      // numeric IDs in practice, but validating here keeps the invariant
      // local to the place where providerUserId is populated.
      final int? parsedUserId = int.tryParse(userId);
      final String? numericUserId = (parsedUserId != null && parsedUserId > 0)
          ? userId
          : null;

      return _CheckResult.onAir(
        FollowProgram(
          programId: programId,
          title: title,
          providerName: _extractProviderName(first),
          providerIconUrl: _extractProviderIconUrl(first),
          providerUserId: numericUserId,
          communityName: _extractCommunityName(first),
          beginAt: _extractTimestamp(schedule['beginTime']),
          endAt: _extractTimestamp(schedule['scheduledEndTime']),
          status: ProgramStatus.onAir,
        ),
      );
    } on FormatException catch (e) {
      appErrorLog(
        name: 'FavoriteUserLiveChecker',
        // Only the type: the text can hold a part of the response.
        message:
            'Error parsing broadcast history for user $maskedUserId: '
            '${e.runtimeType}',
      );
    }
    return const _CheckResult.failure();
  }

  static String _extractProviderName(Map<String, dynamic> item) {
    final Object? provider = item['programProvider'];
    if (provider is Map<String, dynamic>) {
      final Object? name = provider['name'];
      if (name is String && name.isNotEmpty) {
        return name;
      }
    }
    return '';
  }

  static String? _extractProviderIconUrl(Map<String, dynamic> item) {
    final Object? provider = item['programProvider'];
    if (provider is Map<String, dynamic>) {
      final Object? icons = provider['icons'];
      if (icons is Map<String, dynamic>) {
        final Object? uri50 = icons['uri50x50'];
        if (uri50 is String && uri50.isNotEmpty) {
          return uri50;
        }
        final Object? uri150 = icons['uri150x150'];
        if (uri150 is String && uri150.isNotEmpty) {
          return uri150;
        }
      }
    }
    return null;
  }

  static String? _extractCommunityName(Map<String, dynamic> item) {
    final Object? socialGroup = item['socialGroup'];
    if (socialGroup is Map<String, dynamic>) {
      final Object? isDeleted = socialGroup['isDeleted'];
      final bool deleted =
          isDeleted is Map<String, dynamic> && isDeleted['value'] == true;
      if (!deleted) {
        final Object? name = socialGroup['name'];
        if (name is String && name.isNotEmpty) {
          return name;
        }
      }
    }
    return null;
  }

  /// Extracts a [DateTime] from a `{ "seconds": <int> }` timestamp object.
  static DateTime? _extractTimestamp(Object? obj) {
    if (obj is Map<String, dynamic>) {
      final Object? seconds = obj['seconds'];
      if (seconds is int) {
        return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
      }
    }
    return null;
  }

  /// Extracts the string value from a nested `{ "value": "..." }` object,
  /// or returns the value directly if it is already a string.
  static String? _extractNestedValue(Object? obj) {
    if (obj is String && obj.isNotEmpty) {
      return obj;
    }
    if (obj is Map<String, dynamic>) {
      final Object? value = obj['value'];
      if (value is String && value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }

  String _maskUserIdForLog(String userId) {
    if (userId.length <= 2) {
      return '**';
    }
    final String first = userId.substring(0, 1);
    final String last = userId.substring(userId.length - 1);
    return '$first***$last';
  }

  void dispose() {
    _httpClient.close();
  }
}

/// What one check of a user told about their broadcast.
class _CheckResult {
  const _CheckResult.onAir(FollowProgram this.program) : isFailure = false;

  const _CheckResult.notOnAir() : program = null, isFailure = false;

  /// The check did not tell whether the user is broadcasting.
  const _CheckResult.failure() : program = null, isFailure = true;

  /// The current broadcast, or `null` when there is none or it is unknown.
  final FollowProgram? program;

  final bool isFailure;
}
