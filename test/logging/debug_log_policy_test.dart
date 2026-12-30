import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('debug log policy', () {
    test('high-frequency files avoid interpolated direct appDebugLog calls', () {
      const List<String> targets = <String>[
        'lib/data/follow/my_program_repository.dart',
        'lib/data/follow/favorite_user_live_checker.dart',
      ];

      final RegExp directInterpolatedDebugLog = RegExp(
        r'appDebugLog\([^)]*\$',
        multiLine: true,
      );

      for (final String path in targets) {
        final String content = File(path).readAsStringSync();
        expect(
          directInterpolatedDebugLog.hasMatch(content),
          isFalse,
          reason:
              'Use appDebugLogLazy for interpolated messages in high-frequency file: $path',
        );
      }
    });

    test('select screen avoids interpolated _debugLog wrapper calls', () {
      const String path = 'lib/presentation/select/select_screen.dart';
      final String content = File(path).readAsStringSync();
      final RegExp interpolatedWrapperCall = RegExp(
        r'_debugLog\([^)]*\$',
        multiLine: true,
      );

      expect(
        interpolatedWrapperCall.hasMatch(content),
        isFalse,
        reason:
            'Use _debugLogLazy for interpolated messages in SelectScreen high-frequency logs',
      );
    });

    test('MyProgramRepository contains cache Hit/Miss/Expire log labels', () {
      const String path = 'lib/data/follow/my_program_repository.dart';
      final String content = File(path).readAsStringSync();

      expect(
        content.contains('cache=Hit'),
        isTrue,
        reason: 'MyProgramRepository should log cache=Hit for logcat tracing',
      );
      expect(
        content.contains('cache=Miss'),
        isTrue,
        reason: 'MyProgramRepository should log cache=Miss for logcat tracing',
      );
      expect(
        content.contains('cache=Expire'),
        isTrue,
        reason:
            'MyProgramRepository should log cache=Expire for logcat tracing',
      );
    });

    test('SessionWsClient logs only through the debug-build helpers', () {
      const String path = 'lib/domain/connection/session_ws_client.dart';

      expect(
        File(path).readAsStringSync(),
        isNot(contains('debugPrint(')),
        reason:
            'debugPrint also prints in release builds, and the connect line '
            'holds the program ID; use appDebugLog or appDebugLogLazy',
      );
    });

    test('only the handlers of uncaught errors use debugPrint in release '
        'builds', () {
      // The guard is at most this many lines above the call.
      const int guardDistance = 3;
      final RegExp guard = RegExp(r'if \(kDebugMode\)|assert\(\(\) \{');
      final List<String> unguarded = <String>[];
      for (final File file
          in Directory('lib')
              .listSync(recursive: true)
              .whereType<File>()
              .where((File file) => file.path.endsWith('.dart'))) {
        final String path = file.path.replaceAll(r'\', '/');
        if (path == 'lib/app_logging.dart') {
          continue;
        }
        final List<String> lines = file.readAsLinesSync();
        for (int i = 0; i < lines.length; i++) {
          if (!lines[i].contains('debugPrint(')) {
            continue;
          }
          final int from = i < guardDistance ? 0 : i - guardDistance;
          if (!guard.hasMatch(lines.sublist(from, i + 1).join('\n'))) {
            unguarded.add(path);
          }
        }
      }

      expect(
        unguarded,
        <String>['lib/main.dart', 'lib/main.dart'],
        reason:
            'debugPrint also prints in release builds; see rule 8 in '
            '.ai/log_optimization_guidelines.md',
      );
    });

    test('keywords in docs/logcat-guide.md exist in the code', () {
      final List<String> sources = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File file) => file.path.endsWith('.dart'))
          .map((File file) => file.readAsStringSync())
          .toList();
      // The keyword cell of a table row such as "| 必須 | `keyword` | × | … |".
      final RegExp keywordCell = RegExp(
        r'^\| (?:必須|任意) \| (.+?) \| [○×] \|',
        multiLine: true,
      );
      final RegExp codeSpan = RegExp('`([^`]+)`');
      final Iterable<String> keywords = keywordCell
          .allMatches(File('docs/logcat-guide.md').readAsStringSync())
          .expand((RegExpMatch row) => codeSpan.allMatches(row[1]!))
          .map((RegExpMatch span) => span[1]!);

      // appErrorLog adds "[name] " itself, so the code holds the name and the
      // message separately.
      final RegExp named = RegExp(r'^\[(\w+)\] (.+)$');
      bool isLogged(String keyword) {
        final RegExpMatch? parts = named.firstMatch(keyword);
        return sources.any(
          (String source) =>
              source.contains(keyword) ||
              parts != null &&
                  source.contains('appErrorLog(') &&
                  source.contains("'${parts[1]}'") &&
                  source.contains(parts[2]!),
        );
      }

      expect(keywords, hasLength(greaterThan(20)));
      expect(
        keywords.where((String keyword) => !isLogged(keyword)),
        isEmpty,
        reason: 'Update docs/logcat-guide.md when a listed log message changes',
      );
    });
  });
}
