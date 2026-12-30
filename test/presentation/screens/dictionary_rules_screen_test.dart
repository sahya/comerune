import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/comment_speech/src/models/replace_rule.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/domain/models/teach_command.dart';
import 'package:comerune/domain/models/teach_command_handler.dart';
import 'package:comerune/presentation/screens/dictionary_rules_screen.dart';

import '../../helpers/in_memory_shared_preferences.dart';

void main() {
  group('DictionaryRulesScreen', () {
    testWidgets('shows loading then displays rule list', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: r'[wｗ]{3,}', replacement: 'わらわら'),
          ReplaceRule(pattern: r'8{3,}', replacement: 'ぱちぱちぱち'),
        ],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));

      // Loading indicator is shown initially.
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await tester.pumpAndSettle();

      // Rules are displayed.
      expect(find.byKey(const Key('dictionary-rules-list')), findsOneWidget);
      expect(find.text(r'[wｗ]{3,}'), findsOneWidget);
      expect(find.text('わらわら'), findsOneWidget);
      expect(find.text(r'8{3,}'), findsOneWidget);
      expect(find.text('ぱちぱちぱち'), findsOneWidget);
    });

    testWidgets('shows empty message when no rules exist', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('dictionary-rules-empty')), findsOneWidget);
      expect(find.text('辞書ルールは登録されていません'), findsOneWidget);
    });

    testWidgets('toggle rule enabled state and persist', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: 'test', replacement: 'テスト'),
        ],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Toggle the switch (initially enabled).
      final Finder toggle = find.byKey(const Key('dictionary-rule-toggle-0'));
      expect(toggle, findsOneWidget);

      await tester.tap(toggle);
      await tester.pumpAndSettle();

      // Verify persistence: rule should now be disabled.
      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules.length, 1);
      expect(loaded.dictionaryRules[0].enabled, false);
    });

    testWidgets('built-in rules cannot be deleted but can be disabled', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final ReplaceRule builtInRule = defaultNicoDictionaryRules.firstWhere(
        (ReplaceRule rule) => rule.pattern == '初見',
      );
      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: <ReplaceRule>[builtInRule],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      final IconButton deleteButton = tester.widget(
        find.byKey(const Key('dictionary-rule-delete-0')),
      );
      expect(deleteButton.onPressed, isNull);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);

      final ListTile tile = tester.widget(
        find.byKey(const Key('dictionary-rule-tile-0')),
      );
      expect(tile.onTap, isNull);

      await tester.tap(find.byKey(const Key('dictionary-rule-toggle-0')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('dictionary-rule-tile-0')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rule-form-body')), findsNothing);

      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules, hasLength(1));
      expect(loaded.dictionaryRules.first.enabled, isFalse);
    });

    testWidgets('delete rule with confirmation dialog', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: 'aaa', replacement: 'bbb'),
          ReplaceRule(pattern: 'ccc', replacement: 'ddd'),
        ],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Tap delete for the first rule.
      await tester.tap(find.byKey(const Key('dictionary-rule-delete-0')));
      await tester.pumpAndSettle();

      // Confirm dialog appears.
      expect(find.text('ルール削除'), findsOneWidget);
      expect(find.text('パターン「aaa」を削除しますか？'), findsOneWidget);

      // Tap confirm.
      await tester.tap(find.byKey(const Key('rule-delete-confirm-button')));
      await tester.pumpAndSettle();

      // First rule should be removed.
      expect(find.text('aaa'), findsNothing);
      expect(find.text('ccc'), findsOneWidget);

      // Snackbar feedback.
      expect(find.text('「aaa」を削除しました'), findsOneWidget);

      // Verify persistence.
      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules.length, 1);
      expect(loaded.dictionaryRules[0].pattern, 'ccc');
    });

    testWidgets('cancel delete dialog does not remove rule', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: 'keep', replacement: 'kept'),
        ],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('dictionary-rule-delete-0')));
      await tester.pumpAndSettle();

      // Tap cancel.
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();

      // Rule should still be present.
      expect(find.text('keep'), findsOneWidget);

      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules.length, 1);
    });

    testWidgets('add new rule via form', (WidgetTester tester) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Tap add button.
      await tester.tap(find.byKey(const Key('dictionary-add-button')));
      await tester.pumpAndSettle();

      // Fill in the form.
      await tester.enterText(
        find.byKey(const Key('rule-pattern-field')),
        r'[wｗ]+',
      );
      await tester.enterText(
        find.byKey(const Key('rule-replacement-field')),
        'わら',
      );

      // Save.
      await tester.tap(find.byKey(const Key('rule-form-save-button')));
      await tester.pumpAndSettle();

      // Rule should appear in the list.
      expect(find.text(r'[wｗ]+'), findsOneWidget);
      expect(find.text('わら'), findsOneWidget);

      // Verify persistence.
      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules.length, 1);
      expect(loaded.dictionaryRules[0].pattern, r'[wｗ]+');
      expect(loaded.dictionaryRules[0].replacement, 'わら');
      expect(loaded.dictionaryRules[0].enabled, true);
    });

    testWidgets('edit existing rule via form', (WidgetTester tester) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: 'old', replacement: 'ancient'),
        ],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Tap the rule tile to edit.
      await tester.tap(find.byKey(const Key('dictionary-rule-tile-0')));
      await tester.pumpAndSettle();

      // Verify form is pre-filled.
      expect(find.widgetWithText(TextFormField, 'old'), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'ancient'), findsOneWidget);

      // Edit the pattern field.
      await tester.enterText(
        find.byKey(const Key('rule-pattern-field')),
        'new',
      );
      await tester.enterText(
        find.byKey(const Key('rule-replacement-field')),
        'modern',
      );

      // Save.
      await tester.tap(find.byKey(const Key('rule-form-save-button')));
      await tester.pumpAndSettle();

      // Updated rule should appear.
      expect(find.text('new'), findsOneWidget);
      expect(find.text('modern'), findsOneWidget);
      expect(find.text('old'), findsNothing);
      expect(find.text('ancient'), findsNothing);

      // Verify persistence.
      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules.length, 1);
      expect(loaded.dictionaryRules[0].pattern, 'new');
      expect(loaded.dictionaryRules[0].replacement, 'modern');
    });

    testWidgets('invalid regex pattern shows error and blocks save', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Tap add button.
      await tester.tap(find.byKey(const Key('dictionary-add-button')));
      await tester.pumpAndSettle();

      // Enter an invalid regex pattern.
      await tester.enterText(
        find.byKey(const Key('rule-pattern-field')),
        '[invalid',
      );
      await tester.enterText(
        find.byKey(const Key('rule-replacement-field')),
        'test',
      );

      // Try to save.
      await tester.tap(find.byKey(const Key('rule-form-save-button')));
      await tester.pumpAndSettle();

      // Error message should appear.
      expect(find.text('無効な正規表現パターンです'), findsOneWidget);

      // Should still be on the form screen (not navigated back).
      expect(find.byKey(const Key('rule-form-body')), findsOneWidget);

      // Nothing should be persisted.
      final AppSettings loaded = await store.load();
      expect(loaded.dictionaryRules, isEmpty);
    });

    testWidgets('empty pattern shows error and blocks save', (
      WidgetTester tester,
    ) async {
      final SharedPreferencesSettingsStore store =
          SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

      final AppSettings initial = AppSettings.defaults.copyWith(
        dictionaryRules: const <ReplaceRule>[],
      );
      await store.save(initial);

      await tester.pumpWidget(_buildScreen(store));
      await tester.pumpAndSettle();

      // Tap add button.
      await tester.tap(find.byKey(const Key('dictionary-add-button')));
      await tester.pumpAndSettle();

      // Leave pattern empty and try to save.
      await tester.tap(find.byKey(const Key('rule-form-save-button')));
      await tester.pumpAndSettle();

      // Error message should appear.
      expect(find.text('パターンを入力してください'), findsOneWidget);

      // Should still be on the form screen.
      expect(find.byKey(const Key('rule-form-body')), findsOneWidget);
    });

    group('rules changed elsewhere while the screen is open', () {
      const ReplaceRule ruleA = ReplaceRule(pattern: 'A', replacement: 'エー');
      const ReplaceRule ruleB = ReplaceRule(pattern: 'B', replacement: 'ビー');
      const ReplaceRule taught = ReplaceRule(pattern: 'T', replacement: 'ティー');

      Future<SharedPreferencesSettingsStore> openThenChangeRules(
        WidgetTester tester,
        List<ReplaceRule> changed, {
        List<ReplaceRule> initial = const <ReplaceRule>[ruleA, ruleB],
      }) async {
        final SharedPreferencesSettingsStore store =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());
        await store.save(
          AppSettings.defaults.copyWith(dictionaryRules: initial),
        );
        await tester.pumpWidget(_buildScreen(store));
        await tester.pumpAndSettle();
        final AppSettings current = await store.load();
        await store.save(current.copyWith(dictionaryRules: changed));
        return store;
      }

      testWidgets('toggling a rule keeps an added rule', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          const <ReplaceRule>[ruleA, ruleB, taught],
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-toggle-1')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, <ReplaceRule>[
          ruleA,
          const ReplaceRule(pattern: 'B', replacement: 'ビー', enabled: false),
          taught,
        ]);
        expect(find.text('ティー'), findsOneWidget);
      });

      testWidgets('toggling a rule keeps its changed reading', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          const <ReplaceRule>[
            ruleA,
            ReplaceRule(pattern: 'B', replacement: '新しい読み'),
          ],
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-toggle-1')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, const <ReplaceRule>[
          ruleA,
          ReplaceRule(pattern: 'B', replacement: '新しい読み', enabled: false),
        ]);
      });

      testWidgets('toggling a removed rule does not bring it back', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          const <ReplaceRule>[ruleA],
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-toggle-1')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, const <ReplaceRule>[
          ruleA,
        ]);
        expect(find.text('ビー'), findsNothing);
      });

      testWidgets('deleting a rule removes that rule, not its position', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          const <ReplaceRule>[ruleB, taught],
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-delete-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('rule-delete-confirm-button')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, const <ReplaceRule>[
          taught,
        ]);
      });

      testWidgets('deleting a rule deletes it with its changed reading', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          _teach('B', '新しい読み', const <ReplaceRule>[ruleA, ruleB]),
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-delete-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('rule-delete-confirm-button')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, const <ReplaceRule>[
          ruleA,
        ]);
        expect(find.text('「B」を削除しました'), findsOneWidget);
      });

      testWidgets('editing a removed rule keeps what was entered', (
        WidgetTester tester,
      ) async {
        final SharedPreferencesSettingsStore store = await openThenChangeRules(
          tester,
          const <ReplaceRule>[ruleA, taught],
        );

        await tester.tap(find.byKey(const Key('dictionary-rule-tile-1')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('rule-replacement-field')),
          '入力した読み',
        );
        await tester.tap(find.byKey(const Key('rule-form-save-button')));
        await tester.pumpAndSettle();

        expect((await store.load()).dictionaryRules, const <ReplaceRule>[
          ruleA,
          taught,
          ReplaceRule(pattern: 'B', replacement: '入力した読み'),
        ]);
      });

      group('with two readings for the same word', () {
        const ReplaceRule readingA = ReplaceRule(
          pattern: 'abc',
          replacement: '読みA',
        );
        const ReplaceRule readingB = ReplaceRule(
          pattern: 'abc',
          replacement: '読みB',
        );

        Future<void> deleteFirstRule(WidgetTester tester) async {
          await tester.tap(find.byKey(const Key('dictionary-rule-delete-0')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('rule-delete-confirm-button')));
          await tester.pumpAndSettle();
        }

        testWidgets('deleting a removed reading keeps the other one', (
          WidgetTester tester,
        ) async {
          final SharedPreferencesSettingsStore store =
              await openThenChangeRules(
                tester,
                _unteach('abc', const <ReplaceRule>[readingA, readingB]),
                initial: const <ReplaceRule>[readingA, readingB],
              );

          await deleteFirstRule(tester);

          expect((await store.load()).dictionaryRules, const <ReplaceRule>[
            readingB,
          ]);
          expect(find.text('読みA'), findsNothing);
          expect(find.text('読みB'), findsOneWidget);
          expect(find.text('「abc」を削除しました'), findsNothing);
          expect(find.text(_alreadyChangedNotice), findsOneWidget);
        });

        testWidgets('toggling a removed reading keeps the other one', (
          WidgetTester tester,
        ) async {
          final SharedPreferencesSettingsStore store =
              await openThenChangeRules(
                tester,
                _unteach('abc', const <ReplaceRule>[readingA, readingB]),
                initial: const <ReplaceRule>[readingA, readingB],
              );

          await tester.tap(find.byKey(const Key('dictionary-rule-toggle-0')));
          await tester.pumpAndSettle();

          expect((await store.load()).dictionaryRules, const <ReplaceRule>[
            readingB,
          ]);
          expect(find.text('読みA'), findsNothing);
          expect(find.text(_alreadyChangedNotice), findsOneWidget);
        });

        testWidgets('editing a removed reading keeps the other one', (
          WidgetTester tester,
        ) async {
          final SharedPreferencesSettingsStore store =
              await openThenChangeRules(
                tester,
                _unteach('abc', const <ReplaceRule>[readingA, readingB]),
                initial: const <ReplaceRule>[readingA, readingB],
              );

          await tester.tap(find.byKey(const Key('dictionary-rule-tile-0')));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const Key('rule-replacement-field')),
            '入力した読み',
          );
          await tester.tap(find.byKey(const Key('rule-form-save-button')));
          await tester.pumpAndSettle();

          expect((await store.load()).dictionaryRules, const <ReplaceRule>[
            readingB,
            ReplaceRule(pattern: 'abc', replacement: '入力した読み'),
          ]);
          expect(
            find.text('「abc」は先に変更されていたため、新しいルールとして追加しました'),
            findsOneWidget,
          );
        });

        testWidgets('deleting a replaced reading deletes nothing', (
          WidgetTester tester,
        ) async {
          final List<ReplaceRule> taught = _teach(
            'abc',
            '新しい読み',
            const <ReplaceRule>[readingA, readingB],
          );
          final SharedPreferencesSettingsStore store =
              await openThenChangeRules(
                tester,
                taught,
                initial: const <ReplaceRule>[readingA, readingB],
              );

          await deleteFirstRule(tester);

          expect((await store.load()).dictionaryRules, taught);
          expect(find.text('新しい読み'), findsOneWidget);
          expect(find.text(_alreadyChangedNotice), findsOneWidget);
        });

        testWidgets('deleting a reading that was enabled again deletes it', (
          WidgetTester tester,
        ) async {
          const List<ReplaceRule> initial = <ReplaceRule>[
            ReplaceRule(pattern: 'abc', replacement: '読みA', enabled: false),
            readingB,
          ];
          final SharedPreferencesSettingsStore store =
              await openThenChangeRules(
                tester,
                _teach('abc', '読みA', initial),
                initial: initial,
              );

          await deleteFirstRule(tester);

          expect((await store.load()).dictionaryRules, const <ReplaceRule>[
            readingB,
          ]);
          expect(find.text('「abc」を削除しました'), findsOneWidget);
        });
      });
    });
  });
}

const String _alreadyChangedNotice = '「abc」は先に変更されていたため、操作できませんでした。一覧を更新しました';

List<ReplaceRule> _teach(
  String pattern,
  String replacement,
  List<ReplaceRule> rules,
) => TeachCommandHandler.executeTeach(
  command: TeachCommand(pattern: pattern, replacement: replacement),
  currentRules: rules,
  containsNgWord: (_) => false,
).updatedRules!;

List<ReplaceRule> _unteach(String pattern, List<ReplaceRule> rules) =>
    TeachCommandHandler.executeUnteach(
      command: UnteachCommand(pattern: pattern),
      currentRules: rules,
    ).updatedRules!;

Widget _buildScreen(SettingsStore settingsStore) {
  return MaterialApp(home: DictionaryRulesScreen(settingsStore: settingsStore));
}
