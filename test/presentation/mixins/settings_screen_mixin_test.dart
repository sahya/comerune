import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/comment_speech/src/models/replace_rule.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/presentation/mixins/settings_screen_mixin.dart';
import 'package:comerune/presentation/screens/comment_display_settings_screen.dart';

import '../../helpers/in_memory_shared_preferences.dart';
import '../../helpers/recording_settings_store.dart';
import '../../helpers/throwing_settings_store.dart';

void main() {
  group('SettingsScreenMixin', () {
    group('error state', () {
      testWidgets('shows error UI when settingsStore.load() throws', (
        WidgetTester tester,
      ) async {
        final ThrowingSettingsStore store = ThrowingSettingsStore();

        await tester.pumpWidget(
          MaterialApp(home: _ErrorTestScreen(settingsStore: store)),
        );
        await tester.pumpAndSettle();

        expect(find.text('設定の読み込みに失敗しました'), findsOneWidget);
        expect(find.text('再試行'), findsOneWidget);
      });

      testWidgets('shows error UI when settingsStore.load() throws an Error '
          '(legacy persisted parse failure)', (WidgetTester tester) async {
        // 旧バージョンが保存した SharedPreferences の値を新バージョンが
        // パースできず `StateError` 等を投げるシナリオを再現する。
        // `Error` 系を捕捉できないと `settings`/`settingsError` ともに null
        // のままになり、画面が CircularProgressIndicator で固まる。
        final ThrowingSettingsStore store = ThrowingSettingsStore(
          errorToThrow: StateError('simulated legacy parse failure'),
        );

        await tester.pumpWidget(
          MaterialApp(home: _ErrorTestScreen(settingsStore: store)),
        );
        await tester.pumpAndSettle();

        // The error UI must render — NOT the spinner.
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('設定の読み込みに失敗しました'), findsOneWidget);
        expect(find.text('再試行'), findsOneWidget);
      });

      group('catches Error subclasses', () {
        // `on Object catch` の契約が `Error` 階層全般に対して成り立つかを
        // 担保する回帰テスト群。`on Exception catch` のままだと `Error` 系
        // （`TypeError` / `RangeError` / `ArgumentError` / `AssertionError`
        // 等）を素通りしてしまい、`settings`/`settingsError` が共に null
        // のままになり画面が CircularProgressIndicator で固まる。
        // 各 variant を個別 testWidgets として宣言することで、CI の失敗報告
        // でどの Error 種別が落ちたか即座に判別できる。
        Future<void> runErrorVariant(
          WidgetTester tester,
          Object thrownError,
        ) async {
          final ThrowingSettingsStore store = ThrowingSettingsStore(
            errorToThrow: thrownError,
          );
          await tester.pumpWidget(
            MaterialApp(home: _ErrorTestScreen(settingsStore: store)),
          );
          await tester.pumpAndSettle();
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.text('設定の読み込みに失敗しました'), findsOneWidget);
        }

        testWidgets(
          'TypeError',
          (WidgetTester tester) => runErrorVariant(tester, TypeError()),
        );
        testWidgets(
          'RangeError',
          (WidgetTester tester) =>
              runErrorVariant(tester, RangeError('out of range')),
        );
        testWidgets(
          'ArgumentError',
          (WidgetTester tester) =>
              runErrorVariant(tester, ArgumentError('bad arg')),
        );
        testWidgets(
          'AssertionError',
          (WidgetTester tester) => runErrorVariant(
            tester,
            AssertionError('simulated assertion violation'),
          ),
        );
      });

      testWidgets('tapping retry clears error and retries load', (
        WidgetTester tester,
      ) async {
        final ThrowingSettingsStore store = ThrowingSettingsStore();

        await tester.pumpWidget(
          MaterialApp(home: _ErrorTestScreen(settingsStore: store)),
        );
        await tester.pumpAndSettle();

        // Error UI should be visible.
        expect(find.text('設定の読み込みに失敗しました'), findsOneWidget);

        // Make the store succeed on next load.
        store.shouldThrow = false;

        await tester.tap(find.text('再試行'));
        await tester.pumpAndSettle();

        // Error UI should be gone and settings should be loaded.
        expect(find.text('設定の読み込みに失敗しました'), findsNothing);
        expect(find.text('再試行'), findsNothing);
        expect(find.text('設定読み込み完了'), findsOneWidget);
      });
    });

    group('initialSettings', () {
      testWidgets(
        'uses initialSettings directly without calling loadSettings',
        (WidgetTester tester) async {
          final InMemorySharedPreferences prefs = InMemorySharedPreferences();
          final SharedPreferencesSettingsStore store =
              SharedPreferencesSettingsStore(prefs: prefs);

          // Store has default settings (showUserName = true).
          // Provide initialSettings with showUserName = false to verify
          // that the screen uses initialSettings and not the store.
          final AppSettings initial = AppSettings.defaults.copyWith(
            showUserName: false,
          );

          await tester.pumpWidget(
            MaterialApp(
              home: CommentDisplaySettingsScreen(
                settingsStore: store,
                initialSettings: initial,
              ),
            ),
          );
          await tester.pumpAndSettle();

          // The switch should reflect the provided initialSettings value.
          final SwitchListTile showNameTile = tester.widget(
            find.byKey(const Key('show-user-name-switch')),
          );
          expect(showNameTile.value, isFalse);
        },
      );
    });

    group('markChanged', () {
      testWidgets('markChanged sets hasChanges to true', (
        WidgetTester tester,
      ) async {
        final ThrowingSettingsStore store = ThrowingSettingsStore()
          ..shouldThrow = false;
        final GlobalKey<_ErrorTestScreenState> screenKey =
            GlobalKey<_ErrorTestScreenState>();

        await tester.pumpWidget(
          MaterialApp(
            home: _ErrorTestScreen(key: screenKey, settingsStore: store),
          ),
        );
        await tester.pumpAndSettle();

        // Before calling markChanged, hasChanges should be false.
        expect(screenKey.currentState!.publicHasChanges, isFalse);

        // Call markChanged directly.
        screenKey.currentState!.triggerMarkChanged();

        // After calling markChanged, hasChanges should be true.
        expect(screenKey.currentState!.publicHasChanges, isTrue);
      });
    });

    group('PopScope', () {
      testWidgets('returns false when no changes were made', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

        bool? popResult;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (BuildContext context) {
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () async {
                        final bool? result = await Navigator.of(context)
                            .push<bool>(
                              MaterialPageRoute<bool>(
                                builder: (_) => CommentDisplaySettingsScreen(
                                  settingsStore: store,
                                ),
                              ),
                            );
                        popResult = result;
                      },
                      child: const Text('open'),
                    ),
                  ),
                );
              },
            ),
          ),
        );

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // Verify we are on the settings screen.
        expect(find.text('コメント表示設定'), findsOneWidget);

        // Navigate back without making changes.
        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(popResult, isFalse);
      });

      testWidgets('returns true when changes were made via updateAndSave', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

        bool? popResult;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (BuildContext context) {
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () async {
                        final bool? result = await Navigator.of(context)
                            .push<bool>(
                              MaterialPageRoute<bool>(
                                builder: (_) => CommentDisplaySettingsScreen(
                                  settingsStore: store,
                                ),
                              ),
                            );
                        popResult = result;
                      },
                      child: const Text('open'),
                    ),
                  ),
                );
              },
            ),
          ),
        );

        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // Toggle a switch to trigger updateAndSave.
        final SwitchListTile tile = tester.widget(
          find.byKey(const Key('show-user-name-switch')),
        );
        tile.onChanged!.call(!tile.value);
        await tester.pumpAndSettle();

        // Navigate back.
        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(popResult, isTrue);
      });
    });

    testWidgets('a failed save is logged and does not escape the screen', (
      WidgetTester tester,
    ) async {
      final DelegatingSettingsStore store = DelegatingSettingsStore(
        inner: SharedPreferencesSettingsStore(
          prefs: InMemorySharedPreferences(),
        ),
        saveError: StateError('boom'),
      );
      await tester.pumpWidget(
        MaterialApp(home: CommentDisplaySettingsScreen(settingsStore: store)),
      );
      await tester.pumpAndSettle();
      final Finder tile = find.byKey(const Key('show-user-name-switch'));
      final bool before = tester.widget<SwitchListTile>(tile).value;

      final List<String> printed = <String>[];
      await withCapturedDebugPrint(printed, () async {
        tester.widget<SwitchListTile>(tile).onChanged!(!before);
        await tester.pumpAndSettle();
      });

      expect(tester.takeException(), isNull);
      expect(tester.widget<SwitchListTile>(tile).value, !before);
      expect(printed.join('\n'), contains('updateStoredSettings: save FAILED'));
    });

    group('settings changed elsewhere while the screen is open', () {
      const ReplaceRule taught = ReplaceRule(pattern: 'T', replacement: 'ティー');

      Future<SharedPreferencesSettingsStore> openScreen(
        WidgetTester tester,
        List<ReplaceRule> rules,
      ) async {
        final SharedPreferencesSettingsStore store =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());
        await store.save(AppSettings.defaults.copyWith(dictionaryRules: rules));
        await tester.pumpWidget(
          MaterialApp(home: CommentDisplaySettingsScreen(settingsStore: store)),
        );
        await tester.pumpAndSettle();
        return store;
      }

      Future<void> toggle(WidgetTester tester, String key) async {
        final SwitchListTile tile = tester.widget(find.byKey(Key(key)));
        tile.onChanged!.call(!tile.value);
      }

      testWidgets('changing another setting keeps an added rule', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openScreen(
          tester,
          const <ReplaceRule>[],
        );
        await store.save(
          (await store.load()).copyWith(
            dictionaryRules: const <ReplaceRule>[taught],
          ),
        );

        await toggle(tester, 'show-user-name-switch');
        await tester.pumpAndSettle();

        final AppSettings saved = await store.load();
        expect(saved.showUserName, isNot(AppSettings.defaults.showUserName));
        expect(saved.dictionaryRules, const <ReplaceRule>[taught]);
      });

      testWidgets(
        'changing another setting does not bring back a removed rule',
        (WidgetTester tester) async {
          final SharedPreferencesSettingsStore store = await openScreen(
            tester,
            const <ReplaceRule>[taught],
          );
          await store.save(
            (await store.load()).copyWith(
              dictionaryRules: const <ReplaceRule>[],
            ),
          );

          await toggle(tester, 'show-user-name-switch');
          await tester.pumpAndSettle();

          expect((await store.load()).dictionaryRules, isEmpty);
        },
      );
    });
  });
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

/// Minimal StatefulWidget that uses [SettingsScreenMixin] for testing
/// error state behaviour.
class _ErrorTestScreen extends StatefulWidget {
  const _ErrorTestScreen({super.key, required this.settingsStore});

  final SettingsStore settingsStore;

  @override
  State<_ErrorTestScreen> createState() => _ErrorTestScreenState();
}

class _ErrorTestScreenState extends State<_ErrorTestScreen>
    with SettingsScreenMixin {
  @override
  SettingsStore get settingsStore => widget.settingsStore;

  @override
  void initState() {
    super.initState();
    loadSettings();
  }

  /// Expose [markChanged] for testing.
  void triggerMarkChanged() => markChanged();

  /// Expose [hasChanges] for testing.
  bool get publicHasChanges => hasChanges;

  @override
  Widget build(BuildContext context) {
    if (settingsError != null) {
      return Scaffold(body: buildSettingsError(context));
    }
    if (settings == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return const Scaffold(body: Center(child: Text('設定読み込み完了')));
  }
}
