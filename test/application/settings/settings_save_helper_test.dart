import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/settings/settings_save_helper.dart';
import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/comment_speech/src/models/replace_rule.dart';
import 'package:comerune/domain/models/app_settings.dart';

import '../../helpers/in_memory_shared_preferences.dart';
import '../../helpers/recording_settings_store.dart';

void main() {
  late SharedPreferencesSettingsStore inner;

  setUp(() {
    inner = SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());
  });

  group('updateStoredSettings', () {
    test('saves the change and completes with the saved settings', () async {
      final AppSettings saved = await updateStoredSettings(
        inner,
        (AppSettings s) => s.copyWith(queueLimit: 12),
      );

      expect(saved.queueLimit, 12);
      expect((await inner.load()).queueLimit, 12);
    });

    test('keeps what was saved since the caller loaded the settings', () async {
      const ReplaceRule rule = ReplaceRule(pattern: 'T', replacement: 't');
      await inner.save(
        AppSettings.defaults.copyWith(
          dictionaryRules: const <ReplaceRule>[rule],
        ),
      );

      await updateStoredSettings(
        inner,
        (AppSettings s) => s.copyWith(queueLimit: 12),
      );

      expect((await inner.load()).dictionaryRules, const <ReplaceRule>[rule]);
    });

    test('loses no change when several are made at once', () async {
      final DelegatingSettingsStore store = DelegatingSettingsStore(
        inner: inner,
      );

      final List<AppSettings> saved =
          await Future.wait<AppSettings>(<Future<AppSettings>>[
            updateStoredSettings(
              store,
              (AppSettings s) => s.copyWith(queueLimit: 12),
            ),
            updateStoredSettings(
              store,
              (AppSettings s) => s.copyWith(omitUrl: !s.omitUrl),
            ),
            updateStoredSettings(
              store,
              (AppSettings s) => s.copyWith(voicevoxSpeed: 1.2),
            ),
            updateStoredSettings(
              store,
              (AppSettings s) => s.copyWith(voicevoxSpeed: 1.4),
            ),
          ]);

      final AppSettings loaded = await inner.load();
      expect(loaded.queueLimit, 12);
      expect(loaded.omitUrl, !AppSettings.defaults.omitUrl);
      expect(loaded.voicevoxSpeed, 1.4);
      expect(saved.last.voicevoxSpeed, 1.4);
      // The ones that arrived during the first are written together.
      expect(store.saveAttempts, 2);
    });

    test('writes nothing when the change returns its argument', () async {
      final DelegatingSettingsStore store = DelegatingSettingsStore(
        inner: inner,
      );

      await updateStoredSettings(store, (AppSettings s) => s);

      expect(store.saveAttempts, 0);
    });

    test('rethrows after logging once when store.save throws', () async {
      final DelegatingSettingsStore store = DelegatingSettingsStore(
        inner: inner,
        saveError: StateError('boom'),
      );

      final List<String> printed = <String>[];
      await withCapturedDebugPrint(printed, () async {
        await expectLater(
          updateStoredSettings(
            store,
            (AppSettings s) => s.copyWith(queueLimit: 12),
          ),
          throwsA(isA<StateError>()),
        );
      });

      final String joined = printed.join('\n');
      expect(
        printed.where(
          (String l) => l.contains('updateStoredSettings: save FAILED'),
        ),
        hasLength(1),
      );
      // Never the payload itself (user-authored content).
      expect(joined, isNot(contains('AppSettings(')));
    });

    test('a failed update does not block the next one', () async {
      final _ThrowOnceSettingsStore store = _ThrowOnceSettingsStore(inner);

      await withCapturedDebugPrint(<String>[], () async {
        final Future<AppSettings> first = updateStoredSettings(
          store,
          (AppSettings s) => s.copyWith(queueLimit: 12),
        );
        final Future<AppSettings> second = updateStoredSettings(
          store,
          (AppSettings s) => s.copyWith(voicevoxSpeed: 1.4),
        );
        await expectLater(first, throwsA(isA<StateError>()));
        await second;
      });

      expect((await inner.load()).voicevoxSpeed, 1.4);
    });
  });

  group('updateStoredSettingsUnawaited', () {
    test('swallows the failure and logs instead of escaping', () async {
      final RecordingSettingsStore store = RecordingSettingsStore(
        loadError: StateError('boom'),
      );

      final List<String> printed = <String>[];
      final List<Object> unhandled = <Object>[];
      await withCapturedDebugPrint(printed, () async {
        await runZonedGuarded(() async {
          updateStoredSettingsUnawaited(
            store,
            (AppSettings s) => s.copyWith(queueLimit: 12),
          );
          await Future<void>.delayed(Duration.zero);
        }, (Object e, StackTrace _) => unhandled.add(e));
      });

      expect(store.saveCallCount, 0);
      expect(unhandled, isEmpty);
      expect(printed.join('\n'), contains('updateStoredSettings: load FAILED'));
    });
  });
}

/// Fails the first [save] only.
class _ThrowOnceSettingsStore extends DelegatingSettingsStore {
  _ThrowOnceSettingsStore(SettingsStore inner) : super(inner: inner);

  @override
  Future<void> save(AppSettings settings) {
    if (saveAttempts == 0) {
      saveAttempts += 1;
      return Future<void>.error(StateError('boom'));
    }
    return super.save(settings);
  }
}
