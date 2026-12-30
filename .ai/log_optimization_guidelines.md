# Debug Log Optimization Guidelines

## Overview

Release builds must avoid unnecessary CPU cost from debug logging.
The `app_logging.dart` module provides two functions:

- `appDebugLog(String message)` -- evaluates the string argument on every call,
  even when logging is disabled in release builds.
- `appDebugLogLazy(String Function() messageBuilder)` -- defers string
  construction; the lambda is only called when `kAppDebugLogEnabled` is true.

Keywords used for on-device investigation are listed in [docs/logcat-guide.md](../docs/logcat-guide.md); update that file when you change a listed message.

## Rules

### 1. Use `appDebugLogLazy` for interpolated messages

When a log message contains string interpolation (`$variable` or
`${expression}`), always use the lazy variant so the interpolation is skipped in
release builds:

```dart
// Bad -- string is built even in release
appDebugLog('[Repo] fetched count=${items.length}');

// Good -- lambda is not invoked in release
appDebugLogLazy(() => '[Repo] fetched count=${items.length}');
```

### 2. Plain literals may use `appDebugLog`

Static string literals without interpolation have negligible cost and may use
the direct function:

```dart
appDebugLog('[Repo] fallback path entered');
```

### 3. Hot-path logging

Code that runs on every poll cycle, every frame callback, or inside loops
should use `appDebugLogLazy` regardless of interpolation, to avoid even the
function-call overhead in release builds when the guard short-circuits.

### 4. Wrapper functions

Files that use a local `_debugLog` / `_debugLogLazy` wrapper must follow the
same rules. The wrapper should delegate to `appDebugLogLazy` when its callers
pass interpolated strings.

### 5. Sensitive data

Never log raw session tokens, user IDs, or credentials. Mask or omit values
that could identify a user (see `_maskUserIdForLog` in
`favorite_user_live_checker.dart` for the established pattern).

`appErrorLog` prints the text of `error` in debug builds. A `FormatException`
can hold part of a response body or a header value, so when the failing call
sends the session or parses a response, log only `error.runtimeType` in the
message (see `follow_program_repository.dart`). The text of an `HttpException`
or a `WebSocketException` can hold a signed URL, so the same applies to
`developer.log` in the clients that connect to the comment server.

### 6. Cache operation labels

Repository-level caches that suppress redundant network requests should include
a structured label in their log messages to simplify logcat filtering:

- `cache=Hit` -- cached result returned, network skipped
- `cache=Miss` -- no cached result, network request issued
- `cache=Expire` -- cached result expired, network request issued

Example:

```dart
appDebugLogLazy(
  () => '[MyProgramRepository] tool-fallback cache=Hit '
      '(age=${elapsed.inSeconds}s, ttl=${ttl.inSeconds}s)',
);
```

### 7. Error logs

`appErrorLog` puts `[name]` in front of the message; do not write it yourself.
For what `error` may hold, see rule 5.

### 8. No direct `debugPrint`

`debugPrint` also prints in release builds. Use `appDebugLog`,
`appDebugLogLazy` or `appErrorLog`. Where the helpers cannot be used, put
`debugPrint` directly inside `if (kDebugMode)` or `assert`. The only calls that
print in release builds are the two handlers for uncaught errors in
`lib/main.dart`.

### 9. Kotlin logs

Wrap debug logs in `if (BuildConfig.DEBUG)`: `Log.d` alone also prints in
release builds. Do not log comment text, in any build.

## Enforcement

The `test/logging/debug_log_policy_test.dart` file contains regression tests
that verify high-frequency files do not use `appDebugLog` with interpolated
strings. When adding a new data-layer file with debug logging, consider adding
it to the test target list. The same file checks that the keywords in
`docs/logcat-guide.md` still exist in the code, and that no `debugPrint` prints
in release builds (rule 8).
