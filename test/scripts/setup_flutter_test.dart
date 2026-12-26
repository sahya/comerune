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

bool _canRunScript() {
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
/// [home] replaces HOME, so the real `~/tools/flutter` is never touched.
ProcessResult _runWithScript(
  String snippet, {
  required Directory home,
  List<String> args = const <String>[],
}) {
  return Process.runSync(
    'bash',
    <String>[
      '-c',
      'source "$_scriptPath"; $snippet',
      'setup-flutter-test',
      ...args,
    ],
    environment: <String, String>{'HOME': home.path},
  );
}

/// Runs `main` as if the script were executed from this repository. Sourcing
/// derives PROJECT_DIR from `$0`, which is not the script's path here.
ProcessResult _runMain({required Directory home}) {
  return _runWithScript(r'PROJECT_DIR="$PWD"; main', home: home);
}

/// Installs a stand-in for `flutter` under [home]. It prints
/// [versionOutput] for `--version`, or fails when that is null.
File _installFakeFlutter(Directory home, {String? versionOutput}) {
  final File bin = File('${home.path}/tools/flutter/bin/flutter')
    ..createSync(recursive: true)
    ..writeAsStringSync('''
#!/usr/bin/env bash
if [ "\$1" = "--version" ]; then
  ${versionOutput == null ? 'exit 1' : 'echo "$versionOutput"'}
else
  echo "fake flutter \$*"
fi
''');
  Process.runSync('chmod', <String>['+x', bin.path]);
  return bin;
}

void main() {
  final String? skipReason = _canRunScript()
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
        home: tempDir,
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
        home: tempDir,
        args: <String>[archive.path],
      );

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(archive.existsSync(), isTrue);
    }, skip: skipReason);

    test('rejects and deletes an archive whose digest differs', () {
      final File archive = File('${tempDir.path}/flutter.tar.xz')
        ..writeAsStringSync('not the published archive');

      final ProcessResult result = _runWithScript(
        'verify_archive "\$1"',
        home: tempDir,
        args: <String>[archive.path],
      );

      expect(result.exitCode, isNot(0));
      expect(result.stderr as String, contains('SHA-256 mismatch'));
      expect(archive.existsSync(), isFalse);
    }, skip: skipReason);

    test('warns about another installed version and leaves it alone', () {
      final File flutter = _installFakeFlutter(
        tempDir,
        versionOutput: 'Flutter 3.29.3 • channel stable',
      );
      final String before = flutter.readAsStringSync();

      final ProcessResult result = _runMain(home: tempDir);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout as String, contains('already installed: 3.29.3'));
      expect(result.stderr as String, contains('WARNING'));
      expect(flutter.readAsStringSync(), before);
    }, skip: skipReason);

    test('reports an installed SDK whose version cannot be read', () {
      _installFakeFlutter(tempDir);

      final ProcessResult result = _runMain(home: tempDir);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout as String, contains('unknown version'));
      expect(result.stdout as String, contains('fake flutter pub get'));
      expect(result.stderr as String, contains('WARNING'));
    }, skip: skipReason);

    test('does not download the Linux SDK on another platform', () {
      final ProcessResult result = _runWithScript(r'''
uname() { echo "Darwin arm64"; }
curl() { echo "curl was called"; return 1; }
main
''', home: tempDir);

      expect(result.exitCode, isNot(0));
      expect(result.stdout as String, isNot(contains('curl was called')));
      expect(result.stderr as String, contains('Darwin arm64'));
      expect(Directory('${tempDir.path}/tools').existsSync(), isFalse);
    }, skip: skipReason);

    test('an interrupted extraction does not look like an installed SDK', () {
      // The archive holds bin/flutter first, then is cut off mid-file.
      final ProcessResult result = _runWithScript(r'''
src="$HOME/src"
mkdir -p "$src/flutter/bin"
printf '#!/usr/bin/env bash\n' > "$src/flutter/bin/flutter"
chmod +x "$src/flutter/bin/flutter"
head -c 300000 /dev/zero > "$src/flutter/rest"
tar -C "$src" -cf "$src/full.tar" flutter/bin flutter/rest
head -c 100000 "$src/full.tar" > "$src/cut.tar"
FLUTTER_SHA256="$(sha256sum "$src/cut.tar" | awk '{ print $1 }')"
uname() { echo "Linux x86_64"; }
curl() {
  while [ "$1" != "-o" ]; do shift; done
  cp "$HOME/src/cut.tar" "$2"
}
main
''', home: tempDir);

      expect(result.exitCode, isNot(0));
      expect(result.stdout as String, contains('Extracting'));
      expect(
        Directory('${tempDir.path}/tools').listSync(),
        isEmpty,
        reason: 'Neither an SDK nor a temporary folder may be left behind',
      );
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
