import 'package:flutter/material.dart';

import '../../application/settings/settings_save_helper.dart';
import '../../application/settings/settings_store.dart';
import '../../comment_speech/src/models/replace_rule.dart';
import '../../domain/models/app_settings.dart';
import '../widgets/confirm_dialog.dart';
import 'dictionary_rule_form.dart';

/// Screen that displays and manages the list of dictionary replacement rules.
///
/// Users can add, edit, toggle, and delete rules from this screen.
/// Changes are persisted via [SettingsStore].
class DictionaryRulesScreen extends StatefulWidget {
  const DictionaryRulesScreen({super.key, required this.settingsStore});

  final SettingsStore settingsStore;

  @override
  State<DictionaryRulesScreen> createState() => _DictionaryRulesScreenState();
}

class _DictionaryRulesScreenState extends State<DictionaryRulesScreen> {
  List<ReplaceRule> _rules = const <ReplaceRule>[];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadRules();
  }

  Future<void> _loadRules() async {
    final AppSettings settings = await widget.settingsStore.load();
    if (!mounted) {
      return;
    }
    setState(() {
      _rules = List<ReplaceRule>.from(settings.dictionaryRules);
      _isLoading = false;
    });
  }

  /// Applies [change] to the stored rules, not to the ones on the screen: a
  /// comment command may have changed them since the screen was opened
  /// (Issue #1155).
  Future<void> _changeRules(
    void Function(List<ReplaceRule> rules) change,
  ) async {
    final AppSettings saved = await updateStoredSettings(widget.settingsStore, (
      AppSettings current,
    ) {
      final List<ReplaceRule> rules = List<ReplaceRule>.from(
        current.dictionaryRules,
      );
      change(rules);
      return current.copyWith(dictionaryRules: rules);
    });
    if (!mounted) {
      return;
    }
    setState(() {
      _rules = saved.dictionaryRules;
    });
  }

  /// Finds in [rules] the rule that the screen shows as [rule] at [index].
  /// Returns -1 when it was removed in the meantime.
  static int _findRule(List<ReplaceRule> rules, ReplaceRule rule, int index) {
    // Two rules can be equal, so the same position comes first.
    if (index < rules.length && rules[index] == rule) {
      return index;
    }
    final int sameRule = rules.indexOf(rule);
    if (sameRule >= 0) {
      return sameRule;
    }
    // Its reading may have changed.
    return rules.indexWhere((ReplaceRule r) => r.pattern == rule.pattern);
  }

  Future<void> _toggleRule(int index) async {
    final ReplaceRule rule = _rules[index];
    await _changeRules((List<ReplaceRule> rules) {
      final int i = _findRule(rules, rule, index);
      if (i < 0) {
        return;
      }
      rules[i] = ReplaceRule(
        pattern: rules[i].pattern,
        replacement: rules[i].replacement,
        enabled: !rule.enabled,
      );
    });
  }

  Future<void> _deleteRule(int index) async {
    final ReplaceRule rule = _rules[index];
    final bool? confirmed = await showConfirmDialog(
      context: context,
      title: 'ルール削除',
      content: 'パターン「${rule.pattern}」を削除しますか？',
      confirmLabel: '削除',
      confirmButtonKey: const Key('rule-delete-confirm-button'),
    );

    if (confirmed != true || !mounted) {
      return;
    }

    await _changeRules((List<ReplaceRule> rules) {
      final int i = _findRule(rules, rule, index);
      if (i >= 0) {
        rules.removeAt(i);
      }
    });

    if (!mounted) {
      return;
    }

    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('「${rule.pattern}」を削除しました')));
  }

  Future<void> _addRule() async {
    final ReplaceRule? result = await Navigator.of(context).push(
      MaterialPageRoute<ReplaceRule>(
        builder: (_) => const DictionaryRuleForm(),
      ),
    );

    if (result == null || !mounted) {
      return;
    }

    await _changeRules((List<ReplaceRule> rules) => rules.add(result));
  }

  Future<void> _editRule(int index) async {
    final ReplaceRule rule = _rules[index];
    final ReplaceRule? result = await Navigator.of(context).push(
      MaterialPageRoute<ReplaceRule>(
        builder: (_) => DictionaryRuleForm(rule: rule),
      ),
    );

    if (result == null || !mounted) {
      return;
    }

    await _changeRules((List<ReplaceRule> rules) {
      final int i = _findRule(rules, rule, index);
      if (i >= 0) {
        rules[i] = result;
      } else {
        // Removed in the meantime. What the user entered must not be lost.
        rules.add(result);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('読み上げ辞書'),
        actions: <Widget>[
          IconButton(
            key: const Key('dictionary-add-button'),
            icon: const Icon(Icons.add),
            tooltip: 'ルール追加',
            onPressed: _addRule,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _rules.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  key: Key('dictionary-rules-empty'),
                  '辞書ルールは登録されていません',
                  style: TextStyle(fontSize: 14),
                ),
              ),
            )
          : ListView.separated(
              key: const Key('dictionary-rules-list'),
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: _rules.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (BuildContext context, int index) {
                final ReplaceRule rule = _rules[index];
                final bool isProtected = isDefaultNicoDictionaryRule(rule);
                return ListTile(
                  key: Key('dictionary-rule-tile-$index'),
                  leading: Switch(
                    key: Key('dictionary-rule-toggle-$index'),
                    value: rule.enabled,
                    onChanged: (_) => _toggleRule(index),
                  ),
                  title: Text(
                    rule.pattern,
                    style: TextStyle(
                      fontSize: 14,
                      color: rule.enabled ? null : Colors.grey,
                    ),
                  ),
                  subtitle: Text(
                    rule.replacement,
                    style: TextStyle(
                      fontSize: 12,
                      color: rule.enabled ? null : Colors.grey,
                    ),
                  ),
                  trailing: IconButton(
                    key: Key('dictionary-rule-delete-$index'),
                    icon: Icon(
                      isProtected ? Icons.lock_outline : Icons.delete_outline,
                    ),
                    tooltip: isProtected
                        ? '既定の辞書ルールは削除できません。設定画面で無効化してください'
                        : '削除',
                    onPressed: isProtected ? null : () => _deleteRule(index),
                  ),
                  onTap: isProtected ? null : () => _editRule(index),
                );
              },
            ),
    );
  }
}
