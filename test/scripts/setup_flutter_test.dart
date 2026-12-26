// Tests for the pinned version and the archive checksum verification in
// `scripts/setup-flutter.sh`.
//
// Like `setup_voicevox_libs_test.dart`, the script is sourced in a bash
// subprocess (sourcing only defines the functions), so nothing is downloaded.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _scriptPath = 'scripts/setup-flutter.sh';
const String _workflowPath = '.github/workflows/test.yml';

// SHA-256("abc") from FIPS 180-2 Appendix B.1.
const String _abcSha256 =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

bool _hasBash() {
  if (Platform.isWindows) {
    return false;
  }
  try {
    return Process.runSync('bash', <String>[
          '-c',
          'command -v sha256sum',
        ]).exitCode ==
        0;
  } on ProcessException {
    return false;
  }
}

/// Sources the script, then runs [snippet] in the same bash process.
/// Positional arguments are available to [snippet] as `$1`, `$2`, ...
ProcessResult _runWithScript(String snippet, [List<String> args = const []]) {
  return Process.runSync('bash', <String>[
    '-c',
    'source "$_scriptPath"; $snippet',
    'setup-flutter-test',
    ...args,
  ]);
}

void main() {
  final String? skipReason = _hasBash()
      ? null
      : 'bash or sha256sum is not available';

  group('setup-flutter.sh', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('setup-flutter-test-');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('pins the same Flutter version and SHA-256 as CI', () {
      final String workflow = File(_workflowPath).readAsStringSync();
      final String? version = RegExp(
        r'^\s*flutter-version: (\S+)$',
        multiLine: true,
      ).firstMatch(workflow)?.group(1);
      final String? sha256 = RegExp(
        r'bundle SHA-256: ([0-9a-f]{64})$',
        multiLine: true,
      ).firstMatch(workflow)?.group(1);

      final ProcessResult result = _runWithScript(
        r'echo "$FLUTTER_VERSION $FLUTTER_SHA256"',
      );

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(version, isNotNull);
      expect(sha256, isNotNull);
      expect((result.stdout as String).trim(), '$version $sha256');
    }, skip: skipReason);

    test('accepts an archive whose digest matches the pin', () {
      final File archive = File('${tempDir.path}/flutter.tar.xz')
        ..writeAsStringSync('abc');

      final ProcessResult result = _runWithScript(
        'FLUTTER_SHA256="$_abcSha256"; verify_archive "\$1"',
        <String>[archive.path],
      );

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(archive.existsSync(), isTrue);
    }, skip: skipReason);

    test('rejects and deletes an archive whose digest differs', () {
      final File archive = File('${tempDir.path}/flutter.tar.xz')
        ..writeAsStringSync('not the published archive');

      final ProcessResult result = _runWithScript(
        'verify_archive "\$1"',
        <String>[archive.path],
      );

      expect(result.exitCode, isNot(0));
      expect(result.stderr as String, contains('SHA-256 mismatch'));
      expect(archive.existsSync(), isFalse);
    }, skip: skipReason);

    test('verifies the archive before extracting it', () {
      final String source = File(_scriptPath).readAsStringSync();
      final int verify = source.indexOf('verify_archive "\$archive"');
      final int extract = source.indexOf('tar -xf "\$archive"');

      expect(verify, greaterThanOrEqualTo(0));
      expect(extract, greaterThan(verify));
    });
  });
}
