import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_logging.dart';
import '../../application/settings/settings_save_helper.dart';
import '../../application/settings/settings_store.dart';
import '../../application/speech/speech_availability_notifier.dart';
import '../../comment_speech/comment_speech.dart';
import '../../domain/models/app_settings.dart';
import '../../domain/models/voicevox_model_info.dart';
import '../mixins/settings_screen_mixin.dart';
import '../strings/app_strings.dart';
import '../widgets/settings_widgets.dart';
import 'dictionary_rules_screen.dart';
import 'voice_library_screen.dart';

enum _NemoStylePreset { standard, energetic, calm }

void _debugLogLazy(String Function() messageBuilder) {
  appDebugLogLazy(messageBuilder);
}

void _errorLog(String message, {Object? error, StackTrace? stackTrace}) {
  appErrorLog(
    name: 'TtsSettings',
    message: message,
    error: error,
    stackTrace: stackTrace,
  );
}

/// 「読み上げるメッセージ種別」のトグル 1 つ分の定義。
///
/// トグルと、見出しの下に出すオンの種別の一覧が、同じ定義を使う。
@immutable
class _ReadMessageTypeSpec {
  const _ReadMessageTypeSpec({
    required this.key,
    required this.shortName,
    required this.title,
    required this.subtitle,
    required this.get,
    required this.set,
  });

  final Key key;

  /// 見出しの下に出す短い名前。「表示するメッセージ種別」の名前とそろえる。
  final String shortName;
  final String title;
  final String subtitle;
  final bool Function(AppSettings settings) get;
  final AppSettings Function(AppSettings settings, bool value) set;
}

final List<_ReadMessageTypeSpec> _readMessageTypeSpecs = <_ReadMessageTypeSpec>[
  _ReadMessageTypeSpec(
    key: const Key('read-operator-comment-switch'),
    shortName: '運営',
    title: '運営コメントを読み上げる',
    subtitle: '本文のみ読み上げます',
    get: (AppSettings s) => s.readOperatorComment,
    set: (AppSettings s, bool value) => s.copyWith(readOperatorComment: value),
  ),
  _ReadMessageTypeSpec(
    key: const Key('read-system-message-switch'),
    shortName: 'システム',
    title: 'システムメッセージを読み上げる',
    subtitle: '市場の商品登録などのお知らせを読み上げます',
    get: (AppSettings s) => s.readSystemMessage,
    set: (AppSettings s, bool value) => s.copyWith(readSystemMessage: value),
  ),
  _ReadMessageTypeSpec(
    key: const Key('read-emotion-switch'),
    shortName: 'エモーション',
    title: 'エモーションを読み上げる',
    subtitle: '数が多いと、通常のコメントの読み上げが遅れたり抜けたりすることがあります',
    get: (AppSettings s) => s.readEmotion,
    set: (AppSettings s, bool value) => s.copyWith(readEmotion: value),
  ),
  _ReadMessageTypeSpec(
    key: const Key('read-gift-comment-switch'),
    shortName: 'ギフト',
    title: 'ギフトコメントを読み上げる',
    subtitle: '本文のみ読み上げます',
    get: (AppSettings s) => s.readGiftComment,
    set: (AppSettings s, bool value) => s.copyWith(readGiftComment: value),
  ),
  _ReadMessageTypeSpec(
    key: const Key('read-nicoad-comment-switch'),
    shortName: 'ニコニ広告',
    title: 'ニコニ広告コメントを読み上げる',
    subtitle: '本文のみ読み上げます',
    get: (AppSettings s) => s.readNicoadComment,
    set: (AppSettings s, bool value) => s.copyWith(readNicoadComment: value),
  ),
];

class TtsSettingsScreen extends StatefulWidget {
  const TtsSettingsScreen({
    super.key,
    required this.settingsStore,
    this.platform,
    this.initialSettings,
    this.androidTtsAvailability,
  });

  final SettingsStore settingsStore;
  final CommentSpeechPlatform? platform;

  /// Pre-loaded settings from the parent screen.
  final AppSettings? initialSettings;

  /// Issue #694: cross-screen Android TTS availability notifier. When
  /// non-null, every check this screen runs is also published to the
  /// notifier so the comment screen's AppBar icon stays in sync.
  final SpeechAvailabilityNotifier? androidTtsAvailability;

  @override
  State<TtsSettingsScreen> createState() => _TtsSettingsScreenState();
}

class _TtsSettingsScreenState extends State<TtsSettingsScreen>
    with SettingsScreenMixin {
  static const int _queueLimitMin = 1;
  static const int _queueLimitMax = 100;
  static const int _maxDelayMin = 1;
  static const int _maxDelayMax = 60;
  static const double _energeticPresetSpeed = 1.3;
  static const double _energeticPresetPitch = 0.08;
  static const double _energeticPresetIntonation = 1.3;
  static const double _energeticPresetVolume = 1.0;
  static const double _calmPresetSpeed = 1.0;
  static const double _calmPresetPitch = -0.02;
  static const double _calmPresetIntonation = 0.9;
  static const double _calmPresetVolume = 1.0;
  static const double _standardPresetSpeed = 1.0;
  static const double _standardPresetPitch = 0.0;
  static const double _standardPresetIntonation = 1.0;
  static const double _standardPresetVolume = 1.0;

  late final TextEditingController _queueLimitController;
  late final TextEditingController _maxDelayController;

  late final FocusNode _queueLimitFocusNode;
  late final FocusNode _maxDelayFocusNode;

  @override
  SettingsStore get settingsStore => widget.settingsStore;

  List<VoicevoxModelInfo>? _voicevoxModels;
  Set<int> _nemoSpeakerIds = <int>{};
  String? _queueLimitError;
  String? _maxDelayError;
  bool _isLoadingModel = false;
  bool? _androidTtsAvailable;

  /// The save that started last. It never fails: errors are only logged.
  Future<AppSettings?>? _lastSave;

  /// Model IDs allowed in the speaker dropdown.
  /// Uses the shared constant from voicevox_model_info.dart.
  static const Set<String> _allowedModelIds = supportedVoicevoxModelIds;

  static const Map<int, String> _nemoSpeakerNames = <int, String>{
    10000: '男声2',
    10001: '男声1',
    10002: '男声3',
    10003: '女声4',
    10004: '女声3',
    10005: '女声1',
    10006: '女声6',
    10007: '女声2',
    10008: '女声5',
  };

  /// Generation counter to discard stale model-load results when the user
  /// changes the speaker multiple times in quick succession.
  int _speakerChangeGeneration = 0;

  @override
  void initState() {
    super.initState();
    _queueLimitController = TextEditingController();
    _maxDelayController = TextEditingController();

    _queueLimitFocusNode = FocusNode()..addListener(_onQueueLimitFocusChanged);
    _maxDelayFocusNode = FocusNode()..addListener(_onMaxDelayFocusChanged);

    if (widget.initialSettings != null) {
      _initFromSettings(widget.initialSettings!);
    } else {
      loadSettings();
    }
  }

  @override
  void dispose() {
    _queueLimitFocusNode
      ..removeListener(_onQueueLimitFocusChanged)
      ..dispose();
    _maxDelayFocusNode
      ..removeListener(_onMaxDelayFocusChanged)
      ..dispose();
    _queueLimitController.dispose();
    _maxDelayController.dispose();
    super.dispose();
  }

  /// Initialises state from pre-loaded settings and starts model loading.
  void _initFromSettings(AppSettings loaded) {
    onSettingsLoaded(loaded);
    settings = loaded;
    if (widget.platform != null) {
      unawaited(_refreshVoicevoxModels());
    }
  }

  @override
  void onSettingsLoaded(AppSettings loaded) {
    _queueLimitController.text = loaded.queueLimit.toString();
    _maxDelayController.text = loaded.maxDelaySeconds.toString();
    if (loaded.speechEngine == SpeechEngine.androidTts) {
      unawaited(_checkAndroidTtsAvailability());
    }
  }

  @override
  Future<void> loadSettings() async {
    try {
      final AppSettings loaded = await settingsStore.load();
      if (!mounted) {
        return;
      }

      onSettingsLoaded(loaded);

      if (widget.platform != null) {
        await _refreshVoicevoxModels();
      }

      setState(() {
        settingsError = null;
        settings = loaded;
      });
    } on Object catch (e, stackTrace) {
      // `SettingsScreenMixin.loadSettings()` と同じ理由で `Exception` だけでなく
      // `Error` 系（`StateError` / `TypeError` 等、破損した永続化値のパースで
      // 投げられ得る）も捕捉する。ここで `settingsError` を設定しないと
      // `settings` が null のままになり、画面が CircularProgressIndicator で
      // 固まってしまう（更新インストール時に再現）。
      _errorLog(
        'Failed to load TTS settings',
        error: e,
        stackTrace: stackTrace,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        settingsError = e.toString();
      });
    }
  }

  Future<void> _refreshVoicevoxModels() async {
    final platform = widget.platform;
    if (platform == null) return;
    try {
      final rawList = await platform.getAvailableModels();
      final allModels = rawList
          .map((m) => VoicevoxModelInfo.fromMap(m))
          .toList();
      final Set<int> nemoSpeakerIds = <int>{};
      for (final VoicevoxModelInfo model in allModels) {
        if (model.modelId == 'n0') {
          nemoSpeakerIds.addAll(model.speakerIds);
        }
      }
      if (!mounted) return;
      setState(() {
        _voicevoxModels = allModels;
        _nemoSpeakerIds = nemoSpeakerIds;
      });
    } on Object {
      // Model listing failed — set empty list so that the loading
      // placeholder is replaced by the fallback dropdown rather than
      // staying in a permanent loading state.
      if (!mounted) return;
      if (_voicevoxModels == null) {
        setState(() {
          _voicevoxModels = const [];
        });
      }
    }
  }

  /// Load the VVM model corresponding to [speakerId] into the native engine.
  ///
  /// Returns `true` when the model was loaded successfully, `false` otherwise.
  Future<bool> _loadModelForSpeaker(
    int speakerId, {
    int? fallbackCurrentSpeakerId,
  }) async {
    final platform = widget.platform;
    final models = _voicevoxModels;
    if (platform == null || models == null) return false;

    // Find which model contains this speaker ID.
    VoicevoxModelInfo? model;
    for (final m in models) {
      if (m.speakerIds.contains(speakerId)) {
        model = m;
        break;
      }
    }
    if (model == null) return false;
    final VoicevoxModelInfo selectedModel = model;

    try {
      _debugLogLazy(
        () =>
            '[TtsSettings] loadModel begin: speaker=$speakerId modelId=${selectedModel.modelId}',
      );
      await ensureEngineReadyForModelLoad(
        platform,
        logTag: '[TtsSettings]',
        pollInterval: voicevoxReadyPollInterval,
        maxPollAttempts: voicevoxReadyMaxPollAttempts,
      );
      int? currentSpeakerId;
      try {
        final SpeechRuntimeStatus status = await platform.getStatus();
        currentSpeakerId = status.currentSpeakerId;
        _debugLogLazy(
          () =>
              '[TtsSettings] status-check(skip-guard): currentSpeaker=$currentSpeakerId '
              'targetSpeaker=$speakerId modelId=${selectedModel.modelId}',
        );
      } on Object catch (e) {
        // Fallback to loading the model when status refresh fails.
        _errorLog(
          '[TtsSettings] loadModel decision=load_model '
          'reason=status_refresh_failed '
          'speaker=$speakerId modelId=${selectedModel.modelId}',
          error: e,
        );
      }
      if (currentSpeakerId == null && fallbackCurrentSpeakerId != null) {
        currentSpeakerId = fallbackCurrentSpeakerId;
        _debugLogLazy(
          () =>
              '[TtsSettings] status-check(skip-guard): using settings fallback '
              'currentSpeaker=$currentSpeakerId targetSpeaker=$speakerId',
        );
      }
      if (currentSpeakerId != null &&
          _isSpeakerInSameModel(currentSpeakerId, speakerId, models)) {
        _debugLogLazy(
          () =>
              '[TtsSettings] loadModel decision=skip_same_model '
              'currentSpeaker=$currentSpeakerId '
              'and targetSpeaker=$speakerId are in same modelId=${selectedModel.modelId}',
        );
        return true;
      }
      _debugLogLazy(
        () =>
            '[TtsSettings] loadModel decision=load_model '
            'speaker=$speakerId modelId=${selectedModel.modelId}',
      );
      await platform.loadModel(selectedModel.modelId);
      _debugLogLazy(
        () =>
            '[TtsSettings] loadModel success: speaker=$speakerId modelId=${selectedModel.modelId}',
      );
      return true;
    } on Object catch (e) {
      _errorLog(
        '[TtsSettings] loadModel FAILED: speaker=$speakerId modelId=${selectedModel.modelId}',
        error: e,
      );
      return false;
    }
  }

  bool _isSpeakerInSameModel(
    int currentSpeakerId,
    int targetSpeakerId,
    List<VoicevoxModelInfo> models,
  ) {
    String? currentModelId;
    String? targetModelId;

    for (final VoicevoxModelInfo m in models) {
      if (currentModelId == null && m.speakerIds.contains(currentSpeakerId)) {
        currentModelId = m.modelId;
      }
      if (targetModelId == null && m.speakerIds.contains(targetSpeakerId)) {
        targetModelId = m.modelId;
      }
      if (currentModelId != null && targetModelId != null) {
        break;
      }
    }

    return currentModelId != null &&
        targetModelId != null &&
        currentModelId == targetModelId;
  }

  /// Handle speaker change: save immediately, load the model, then push
  /// settings to the engine only after the model is ready.
  Future<void> _onSpeakerChanged(AppSettings current, int newSpeaker) async {
    if (newSpeaker == current.voicevoxSpeaker) {
      _debugLogLazy(
        () =>
            '[TtsSettings] speaker change decision=no_op_same_speaker '
            'fromSpeaker=${current.voicevoxSpeaker} toSpeaker=$newSpeaker',
      );
      return;
    }

    final int previousSpeaker = current.voicevoxSpeaker;
    final int generation = ++_speakerChangeGeneration;
    _debugLogLazy(
      () =>
          '[TtsSettings] speaker change requested: '
          'fromSpeaker=$previousSpeaker toSpeaker=$newSpeaker '
          'generation=$generation',
    );

    // Optimistically update the UI and persist the new speaker.
    AppSettings change(AppSettings s) =>
        s.copyWith(voicevoxSpeaker: newSpeaker);
    markChanged();
    setState(() {
      settings = change(settings!);
      _isLoadingModel = true;
    });
    unawaited(saveChange(change));

    final bool success = await _loadModelForSpeaker(
      newSpeaker,
      fallbackCurrentSpeakerId: previousSpeaker,
    );

    // If another speaker change happened while we were loading, discard this
    // result -- the newer change takes precedence.
    if (generation != _speakerChangeGeneration) {
      _debugLogLazy(
        () =>
            '[TtsSettings] speaker change discarded stale result: '
            'reason=stale_generation '
            'fromSpeaker=$previousSpeaker toSpeaker=$newSpeaker '
            'generation=$generation latestGeneration=$_speakerChangeGeneration',
      );
      return;
    }
    if (!mounted) {
      _debugLogLazy(
        () =>
            '[TtsSettings] speaker change discarded result: '
            'reason=widget_unmounted '
            'fromSpeaker=$previousSpeaker toSpeaker=$newSpeaker '
            'generation=$generation latestGeneration=$_speakerChangeGeneration',
      );
      return;
    }

    if (success) {
      setState(() {
        _isLoadingModel = false;
      });
      _debugLogLazy(
        () =>
            '[TtsSettings] speaker change applied: '
            'fromSpeaker=$previousSpeaker toSpeaker=$newSpeaker',
      );
      unawaited(_pushSavedSettingsToEngine());
    } else {
      // Revert to the previous speaker and notify the user.
      AppSettings revert(AppSettings s) =>
          s.copyWith(voicevoxSpeaker: previousSpeaker);
      setState(() {
        settings = revert(settings!);
        _isLoadingModel = false;
      });
      unawaited(saveChange(revert));
      _debugLogLazy(
        () =>
            '[TtsSettings] speaker change reverted: '
            'fromSpeaker=$previousSpeaker toSpeaker=$newSpeaker '
            'revertedToSpeaker=$previousSpeaker',
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            key: Key('speaker-load-error-snackbar'),
            content: Text('話者の読み込みに失敗しました。前の話者に戻します。'),
          ),
        );
      }
    }
  }

  void _onQueueLimitFocusChanged() {
    if (_queueLimitFocusNode.hasFocus) {
      return;
    }
    _saveQueueLimit();
  }

  void _onMaxDelayFocusChanged() {
    if (_maxDelayFocusNode.hasFocus) {
      return;
    }
    _saveMaxDelaySeconds();
  }

  /// Saves a number that is still being edited, then closes the screen.
  ///
  /// The field would lose the focus, and save, only after the screen closed.
  /// The previous screen reads the settings right then, so it would miss the
  /// change, and could write the old number back later.
  Future<void> _saveEditsAndClose() async {
    _saveQueueLimit();
    _saveMaxDelaySeconds();
    // Going back must not hang when writing is slow.
    await _lastSave?.timeout(const Duration(seconds: 1), onTimeout: () => null);
    if (!mounted) {
      return;
    }
    // Close only this screen: going back twice, or another screen opened on
    // top in the meantime, must not close a different one.
    if (ModalRoute.of(context)?.isCurrent ?? true) {
      Navigator.of(context).pop(hasChanges);
    }
  }

  @override
  Future<AppSettings?> saveChange(SettingsChange change) =>
      _lastSave = super.saveChange(change);

  @override
  void updateAndSave(SettingsChange change) {
    super.updateAndSave(change);
    final AppSettings next = settings!;
    _debugLogLazy(
      () =>
          '[TtsSettings] save: autoRead=${next.autoReadEnabled}, '
          'engine=${next.speechEngine}, speaker=${next.voicevoxSpeaker}, '
          'speed=${next.voicevoxSpeed}',
    );
    unawaited(_pushSavedSettingsToEngine());
  }

  /// Pushes the saved settings rather than those of this screen: rules may
  /// have been added to the dictionary since it was opened (Issue #1155).
  Future<void> _pushSavedSettingsToEngine() async {
    _pushSettingsToEngine(await _lastSave ?? settings!);
  }

  /// Push the current settings to the native speech engine so that changes
  /// (speed, pitch, intonation, volume, speaker, etc.) take effect immediately
  /// without requiring the user to navigate back.
  void _pushSettingsToEngine(AppSettings settings) {
    final platform = widget.platform;
    if (platform == null) return;

    unawaited(
      platform.updateSettings(settings.toSpeechSettings()).catchError((
        Object e,
      ) {
        _errorLog('[TtsSettings] pushSettings FAILED', error: e);
      }),
    );
  }

  Future<void> _checkAndroidTtsAvailability() async {
    final platform = widget.platform;
    if (platform == null) {
      setState(() => _androidTtsAvailable = null);
      // Cannot determine availability without a platform — leave the
      // cross-screen notifier untouched so a previously-known value (e.g.
      // last successful check) is not overwritten with `unknown`.
      return;
    }
    try {
      final available = await platform.checkAndroidTtsAvailability();
      // Issue #694: publish to the cross-screen notifier so other screens
      // (notably the comment screen AppBar) reflect the same result
      // without re-running the check.
      widget.androidTtsAvailability?.publish(available: available);
      if (!mounted) return;
      setState(() => _androidTtsAvailable = available);
    } on Object catch (e, stackTrace) {
      // Mirror the comment screen's logging so root-cause diagnosis does
      // not depend on which screen ran the check (Issue #694 review #4).
      _errorLog(
        '[TtsSettings] checkAndroidTtsAvailability FAILED',
        error: e,
        stackTrace: stackTrace,
      );
      // Treat a thrown check as unavailable for cross-screen consumers —
      // the user-visible outcome is the same.
      widget.androidTtsAvailability?.publishUnavailable();
      if (!mounted) return;
      setState(() => _androidTtsAvailable = false);
    }
  }

  void _applyVoicevoxPreset({
    required double speed,
    required double pitch,
    required double intonation,
    required double volume,
  }) {
    updateAndSave(
      (AppSettings s) => s.copyWith(
        voicevoxSpeed: speed,
        voicevoxPitch: pitch,
        voicevoxIntonation: intonation,
        voicevoxVolume: volume,
      ),
    );
    // Clear pre-mute volume when user applies a preset with non-zero volume.
    if (volume > 0) {
      unawaited(widget.settingsStore.savePreMuteVolume(null));
    }
  }

  void _saveQueueLimit() {
    final AppSettings? current = settings;
    if (current == null) {
      return;
    }

    final int? parsed = int.tryParse(_queueLimitController.text.trim());
    if (parsed == null) {
      setState(() {
        _queueLimitError = '数値を入力してください';
        // TODO(issue-12-followup): バリデーション失敗時の表示値は、
        // 「直前に保存済みの値へ復帰」仕様にするかを仕様側で再整理する。
      });
      return;
    }

    if (parsed < _queueLimitMin || parsed > _queueLimitMax) {
      setState(() {
        _queueLimitError = '$_queueLimitMin〜$_queueLimitMax の範囲で入力してください';
        // TODO(issue-12-followup): バリデーション失敗時の表示値復帰仕様を定義後、
        // ここで controller 値のロールバックを実装する。
      });
      return;
    }

    setState(() {
      _queueLimitError = null;
      _queueLimitController.text = parsed.toString();
    });

    if (parsed == current.queueLimit) {
      return;
    }

    updateAndSave((AppSettings s) => s.copyWith(queueLimit: parsed));
  }

  void _saveMaxDelaySeconds() {
    final AppSettings? current = settings;
    if (current == null) {
      return;
    }

    final int? parsed = int.tryParse(_maxDelayController.text.trim());
    if (parsed == null) {
      setState(() {
        _maxDelayError = '数値を入力してください';
        // TODO(issue-12-followup): バリデーション失敗時の表示値は、
        // 「直前に保存済みの値へ復帰」仕様にするかを仕様側で再整理する。
      });
      return;
    }

    if (parsed < _maxDelayMin || parsed > _maxDelayMax) {
      setState(() {
        _maxDelayError = '$_maxDelayMin〜$_maxDelayMax の範囲で入力してください';
        // TODO(issue-12-followup): バリデーション失敗時の表示値復帰仕様を定義後、
        // ここで controller 値のロールバックを実装する。
      });
      return;
    }

    setState(() {
      _maxDelayError = null;
      _maxDelayController.text = parsed.toString();
    });

    if (parsed == current.maxDelaySeconds) {
      return;
    }

    updateAndSave((AppSettings s) => s.copyWith(maxDelaySeconds: parsed));
  }

  String _buildCreditText(int speakerId) {
    final List<VoicevoxModelInfo>? models = _voicevoxModels;
    if (models != null) {
      for (final model in models) {
        if (model.speakerIds.contains(speakerId)) {
          return 'Credit: ${model.displayName}';
        }
      }
    }
    // Nemo speaker IDs: 10000..10008
    if (speakerId >= 10000 && speakerId <= 10008) {
      return 'Credit: VOICEVOX Nemo';
    }
    return 'Credit: VOICEVOX';
  }

  String _buildPerformanceHint(AppSettings settings) {
    final bool isAudioQuery =
        settings.voicevoxSynthesisMode == SynthesisMode.audioQuery;
    final bool isAudioTrack =
        settings.voicevoxPlayerType == VoicevoxPlayerType.audioTrack;

    if (isAudioQuery && isAudioTrack) {
      return '応答が速く、声の調整も可能な構成です';
    } else if (!isAudioQuery && isAudioTrack) {
      return '最速ですが、話速・音高などの調整はできません';
    } else if (isAudioQuery && !isAudioTrack) {
      return '声の調整ができますが、応答はやや遅くなります';
    } else {
      return '調整なしで互換再生です。特殊な端末向けです';
    }
  }

  /// 通常のコメント以外の種別ごとの読み上げトグルを、折りたたみにまとめる。
  ///
  /// 閉じたままでも設定が分かるように、オンの種別の名前を見出しの下に出す。
  Widget _buildReadMessageTypesTile(AppSettings settings) {
    return ExpansionTile(
      key: const Key('read-message-types-tile'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(left: 16, top: 4, bottom: 4),
      title: Text(AppStrings.ttsSettings.readMessageTypesTitle),
      subtitle: Text(
        AppStrings.ttsSettings.readMessageTypesSummary(<String>[
          for (final _ReadMessageTypeSpec spec in _readMessageTypeSpecs)
            if (spec.get(settings)) spec.shortName,
        ]),
      ),
      children: <Widget>[
        for (final _ReadMessageTypeSpec spec in _readMessageTypeSpecs)
          SwitchListTile(
            key: spec.key,
            title: Text(spec.title),
            subtitle: Text(spec.subtitle),
            contentPadding: EdgeInsets.zero,
            value: spec.get(settings),
            onChanged: (bool value) =>
                updateAndSave((AppSettings s) => spec.set(s, value)),
          ),
      ],
    );
  }

  Widget _buildPerformanceSection(AppSettings settings) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('音声処理', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        _buildPerformanceTips(),
        const SizedBox(height: 8),
        Text('音声合成', style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 4),
        SegmentedButton<SynthesisMode>(
          key: const Key('synthesis-mode-selector'),
          segments: const <ButtonSegment<SynthesisMode>>[
            ButtonSegment<SynthesisMode>(
              value: SynthesisMode.audioQuery,
              label: Text('高品質（調整あり）'),
            ),
            ButtonSegment<SynthesisMode>(
              value: SynthesisMode.oneShot,
              label: Text('低遅延（調整なし）'),
            ),
          ],
          selected: <SynthesisMode>{settings.voicevoxSynthesisMode},
          onSelectionChanged: (Set<SynthesisMode> selected) {
            updateAndSave(
              (AppSettings s) =>
                  s.copyWith(voicevoxSynthesisMode: selected.first),
            );
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<VoicevoxPlayerType>(
          key: const Key('player-type-dropdown'),
          initialValue: settings.voicevoxPlayerType,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: '再生方式',
          ),
          items: const <DropdownMenuItem<VoicevoxPlayerType>>[
            DropdownMenuItem<VoicevoxPlayerType>(
              value: VoicevoxPlayerType.audioTrack,
              child: Text('低遅延モード（推奨）'),
            ),
            DropdownMenuItem<VoicevoxPlayerType>(
              value: VoicevoxPlayerType.mediaPlayer,
              child: Text('互換モード'),
            ),
          ],
          onChanged: (VoicevoxPlayerType? value) {
            if (value != null) {
              updateAndSave(
                (AppSettings s) => s.copyWith(voicevoxPlayerType: value),
              );
            }
          },
        ),
        const SizedBox(height: 4),
        Text(
          _buildPerformanceHint(settings),
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.outline,
          ),
        ),
      ],
    );
  }

  // NOTE: この内容の詳細版は docs/voicevox-performance-guide.md にあります。
  // 両方を更新する場合は整合性を確認してください。
  Widget _buildPerformanceTips() {
    final TextStyle? captionStyle = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: Theme.of(context).colorScheme.outline);
    return ExpansionTile(
      key: const Key('performance-tips-tile'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      shape: const Border(),
      collapsedShape: const Border(),
      title: Text('応答が遅いと感じたら', style: captionStyle),
      children: <Widget>[
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            '端末のCPUで音声を合成しているため、'
            '以下の状況では遅くなることがあります。'
            '\n\n'
            '\u2022 動画視聴中 / ライブ配信中'
            '\n  → 「低遅延（調整なし）」モードに切り替える'
            '\n  → 不要なアプリを閉じる'
            '\n  → 配信時は画質を下げる'
            '\n\n'
            '\u2022 端末が熱いとき'
            '\n  → しばらく休ませる'
            '\n\n'
            'それでも改善しない場合は、端末の性能が不足している'
            '可能性があります。新しい端末で改善することがあります。',
            style: captionStyle,
          ),
        ),
      ],
    );
  }

  Widget _buildVoicevoxSpeakerDropdown(AppSettings settings) {
    final List<VoicevoxModelInfo>? models = _voicevoxModels;
    final int fallbackSpeakerId = AppSettings.defaults.voicevoxSpeaker;

    // Models still loading — show a disabled placeholder without resetting.
    // This prevents the saved speaker from being overwritten during the
    // async model refresh triggered by _initFromSettings().
    if (models == null && widget.platform != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<int>(
            key: const Key('voicevox-speaker-dropdown'),
            initialValue: settings.voicevoxSpeaker,
            decoration: const InputDecoration(
              labelText: '話者',
              border: OutlineInputBorder(),
            ),
            items: [
              DropdownMenuItem<int>(
                value: settings.voicevoxSpeaker,
                child: const Text('読み込み中…'),
              ),
            ],
            onChanged: null,
          ),
          Semantics(
            label: '話者モデルを読み込み中',
            child: const Padding(
              padding: EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(
                key: Key('speaker-loading-indicator'),
              ),
            ),
          ),
        ],
      );
    }

    // When models are available, build items from downloaded/bundled models.
    // Only show speakers from allowed models (Nemo, 春日部つむぎ, 波音リツ).
    if (models != null && models.isNotEmpty) {
      final List<DropdownMenuItem<int>> items = [];
      for (final model in models) {
        if (!_allowedModelIds.contains(model.modelId)) {
          continue;
        }
        if (model.downloadState != ModelDownloadState.downloaded &&
            !model.isBundled) {
          continue;
        }
        final List<int> orderedSpeakerIds = _orderedSpeakerIds(model);
        for (final speakerId in orderedSpeakerIds) {
          // 0.vvm には複数話者が同梱されているが、ドロップダウンには
          // サポート対象のスタイル（_additionalSpeakerStyles）のみ表示する。
          if (model.modelId != 'n0' &&
              !_additionalSpeakerStyles.containsKey(speakerId)) {
            continue;
          }
          items.add(
            DropdownMenuItem<int>(
              value: speakerId,
              child: Text(_speakerMenuLabel(model, speakerId)),
            ),
          );
        }
      }

      // If the current speaker is not in the list, add a fallback entry
      // to avoid a Flutter assertion error.
      final bool currentInList = items.any(
        (item) => item.value == settings.voicevoxSpeaker,
      );
      if (!currentInList && items.isNotEmpty) {
        // Defer the state update to avoid calling setState during build.
        final int firstSpeaker = items.first.value!;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            updateAndSave(
              (AppSettings s) => s.copyWith(voicevoxSpeaker: firstSpeaker),
            );
          }
        });
      }

      if (items.isEmpty) {
        final String fallbackName =
            _nemoSpeakerNames[fallbackSpeakerId] ?? '不明';
        items.add(
          DropdownMenuItem<int>(
            value: fallbackSpeakerId,
            child: Text('Nemo | $fallbackName (ID:$fallbackSpeakerId)'),
          ),
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<int>(
            key: const Key('voicevox-speaker-dropdown'),
            initialValue: currentInList
                ? settings.voicevoxSpeaker
                : items.first.value,
            decoration: const InputDecoration(
              labelText: '話者',
              border: OutlineInputBorder(),
            ),
            items: items,
            onChanged: _isLoadingModel
                ? null
                : (int? value) {
                    if (value == null) return;
                    _onSpeakerChanged(settings, value);
                  },
          ),
          if (_isLoadingModel)
            Semantics(
              label: '話者モデルを読み込み中',
              child: const Padding(
                padding: EdgeInsets.only(top: 4),
                child: LinearProgressIndicator(
                  key: Key('speaker-loading-indicator'),
                ),
              ),
            ),
        ],
      );
    }

    // Fallback: static dropdown when platform is not available.
    final bool fallbackCurrentInList =
        settings.voicevoxSpeaker == fallbackSpeakerId;
    if (!fallbackCurrentInList) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          updateAndSave(
            (AppSettings s) => s.copyWith(voicevoxSpeaker: fallbackSpeakerId),
          );
        }
      });
    }

    return DropdownButtonFormField<int>(
      key: const Key('voicevox-speaker-dropdown'),
      initialValue: fallbackCurrentInList
          ? settings.voicevoxSpeaker
          : fallbackSpeakerId,
      decoration: const InputDecoration(
        labelText: '話者',
        border: OutlineInputBorder(),
      ),
      items: <DropdownMenuItem<int>>[
        DropdownMenuItem<int>(
          value: fallbackSpeakerId,
          child: Text(
            'Nemo | ${_nemoSpeakerNames[fallbackSpeakerId] ?? '不明'} (ID:$fallbackSpeakerId)',
          ),
        ),
      ],
      onChanged: (int? value) {
        if (value == null) return;
        updateAndSave((AppSettings s) => s.copyWith(voicevoxSpeaker: value));
      },
    );
  }

  /// Speaker style names for 春日部つむぎ and 波音リツ models.
  static const Map<int, String> _additionalSpeakerStyles = <int, String>{
    8: 'ノーマル',
    9: 'ノーマル',
    65: 'クイーン',
  };

  String _speakerMenuLabel(VoicevoxModelInfo model, int speakerId) {
    if (model.modelId == 'n0') {
      // TTS設定のプルダウンは横幅が限られるため、接頭辞を短くして
      // 話者名/ID（後半）が見切れにくい表示を優先する。
      // なお、規約同意と紐づく正式名は Credit や VoiceLibrary 側で保持する。
      final String? speakerName = _nemoSpeakerNames[speakerId];
      if (speakerName != null) {
        return 'Nemo | $speakerName (ID:$speakerId)';
      }
      return 'Nemo | Unknown (ID:$speakerId)';
    }
    final String? styleName = _additionalSpeakerStyles[speakerId];
    if (styleName != null) {
      return '${model.displayName} | $styleName (ID:$speakerId)';
    }
    return '${model.displayName} (ID:$speakerId)';
  }

  List<int> _orderedSpeakerIds(VoicevoxModelInfo model) {
    if (model.modelId != 'n0') {
      return model.speakerIds;
    }
    final List<int> ordered = List<int>.from(model.speakerIds);
    ordered.sort(_compareNemoSpeakerOrder);
    return ordered;
  }

  int _compareNemoSpeakerOrder(int a, int b) {
    final RegExp pattern = RegExp(r'^(男声|女声)(\d+)$');

    final Match? aMatch = pattern.firstMatch(_nemoSpeakerNames[a] ?? '');
    final Match? bMatch = pattern.firstMatch(_nemoSpeakerNames[b] ?? '');
    if (aMatch == null || bMatch == null) {
      return a.compareTo(b);
    }

    final String aType = aMatch.group(1)!;
    final String bType = bMatch.group(1)!;
    final int aTypeRank = aType == '女声' ? 0 : 1;
    final int bTypeRank = bType == '女声' ? 0 : 1;

    if (aTypeRank != bTypeRank) {
      return aTypeRank.compareTo(bTypeRank);
    }

    final int aIndex = int.parse(aMatch.group(2)!);
    final int bIndex = int.parse(bMatch.group(2)!);
    if (aIndex != bIndex) {
      return aIndex.compareTo(bIndex);
    }
    return a.compareTo(b);
  }

  bool _isNemoPresetVisible(AppSettings settings) {
    // Style presets only affect audioQuery parameters (speed, pitch, etc.)
    // which are ignored in oneShot mode.
    if (settings.voicevoxSynthesisMode != SynthesisMode.audioQuery) {
      return false;
    }
    final int speakerId = settings.voicevoxSpeaker;
    if (_nemoSpeakerNames.containsKey(speakerId)) {
      return true;
    }
    return _nemoSpeakerIds.contains(speakerId);
  }

  bool _matchesNemoPreset(
    AppSettings settings, {
    required double speed,
    required double pitch,
    required double intonation,
    required double volume,
  }) {
    const double epsilon = 0.0001;
    return (settings.voicevoxSpeed - speed).abs() <= epsilon &&
        (settings.voicevoxPitch - pitch).abs() <= epsilon &&
        (settings.voicevoxIntonation - intonation).abs() <= epsilon &&
        (settings.voicevoxVolume - volume).abs() <= epsilon;
  }

  _NemoStylePreset _currentNemoStyleValue(AppSettings settings) {
    if (_matchesNemoPreset(
      settings,
      speed: _energeticPresetSpeed,
      pitch: _energeticPresetPitch,
      intonation: _energeticPresetIntonation,
      volume: _energeticPresetVolume,
    )) {
      return _NemoStylePreset.energetic;
    }
    if (_matchesNemoPreset(
      settings,
      speed: _calmPresetSpeed,
      pitch: _calmPresetPitch,
      intonation: _calmPresetIntonation,
      volume: _calmPresetVolume,
    )) {
      return _NemoStylePreset.calm;
    }
    return _NemoStylePreset.standard;
  }

  void _applyNemoStyle(AppSettings settings, _NemoStylePreset styleValue) {
    switch (styleValue) {
      case _NemoStylePreset.energetic:
        _applyVoicevoxPreset(
          speed: _energeticPresetSpeed,
          pitch: _energeticPresetPitch,
          intonation: _energeticPresetIntonation,
          volume: _energeticPresetVolume,
        );
        return;
      case _NemoStylePreset.calm:
        _applyVoicevoxPreset(
          speed: _calmPresetSpeed,
          pitch: _calmPresetPitch,
          intonation: _calmPresetIntonation,
          volume: _calmPresetVolume,
        );
        return;
      case _NemoStylePreset.standard:
        _applyVoicevoxPreset(
          speed: _standardPresetSpeed,
          pitch: _standardPresetPitch,
          intonation: _standardPresetIntonation,
          volume: _standardPresetVolume,
        );
        return;
    }
  }

  Widget _buildNemoStyleDropdown(AppSettings settings) {
    return DropdownButtonFormField<_NemoStylePreset>(
      key: const Key('voicevox-style-dropdown'),
      initialValue: _currentNemoStyleValue(settings),
      decoration: const InputDecoration(
        labelText: 'スタイル',
        border: OutlineInputBorder(),
      ),
      items: const <DropdownMenuItem<_NemoStylePreset>>[
        DropdownMenuItem<_NemoStylePreset>(
          value: _NemoStylePreset.standard,
          child: Text('標準'),
        ),
        DropdownMenuItem<_NemoStylePreset>(
          value: _NemoStylePreset.energetic,
          child: Text('元気'),
        ),
        DropdownMenuItem<_NemoStylePreset>(
          value: _NemoStylePreset.calm,
          child: Text('落ち着き'),
        ),
      ],
      onChanged: _isLoadingModel
          ? null
          : (_NemoStylePreset? value) {
              if (value == null) return;
              _applyNemoStyle(settings, value);
            },
    );
  }

  Widget _buildAndroidTtsSection(AppSettings settings) {
    final bool? available = _androidTtsAvailable;
    // Show the "checking" indicator only when a real check is in flight.
    // When [widget.platform] is null we can never actually check, so we fall
    // through to the ready description instead of showing a spinner that
    // would never resolve.
    final bool isChecking = available == null && widget.platform != null;
    return SettingsSection(
      key: const Key('android-tts-section'),
      title: 'Android標準TTS',
      children: <Widget>[
        if (isChecking) ...[
          Row(
            key: const Key('android-tts-checking'),
            children: <Widget>[
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Text(
                '音声データを確認中…',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ] else if (available == false) ...[
          Card(
            key: const Key('android-tts-warning'),
            color: Theme.of(context).colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.warning_amber_rounded,
                        color: Theme.of(context).colorScheme.onErrorContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '日本語の音声データが利用できません',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onErrorContainer,
                                fontWeight: FontWeight.bold,
                              ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '端末の設定から日本語の音声データをインストールしてください。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: OutlinedButton.icon(
                      key: const Key('open-tts-settings-btn'),
                      onPressed: () async {
                        try {
                          await widget.platform?.openAndroidTtsSettings();
                        } on Object catch (e) {
                          _errorLog('Failed to open TTS settings', error: e);
                        }
                      },
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const Text('端末のTTS設定を開く'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
        ] else ...[
          Text(
            '端末の「設定 > システム > 言語と入力 > テキスト読み上げ」で日本語音声データがインストールされている必要があります。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.outline,
            ),
          ),
        ],
        const SizedBox(height: 12),
        SettingsDoubleSliderField(
          key: const Key('android-tts-speed-slider'),
          label: '話速',
          min: 0.5,
          max: 2.0,
          divisions: 15,
          value: settings.androidTtsSpeed,
          onChanged: (double value) {
            updateAndSave(
              (AppSettings s) => s.copyWith(androidTtsSpeed: value),
            );
          },
        ),
        SettingsDoubleSliderField(
          key: const Key('android-tts-pitch-slider'),
          label: '音高',
          min: 0.5,
          max: 2.0,
          divisions: 15,
          value: settings.androidTtsPitch,
          onChanged: (double value) {
            updateAndSave(
              (AppSettings s) => s.copyWith(androidTtsPitch: value),
            );
          },
        ),
        SettingsDoubleSliderField(
          key: const Key('android-tts-volume-slider'),
          label: '音量',
          min: 0.0,
          max: speechVolumeMax,
          divisions: 30,
          value: settings.androidTtsVolume,
          onChanged: (double value) {
            updateAndSave(
              (AppSettings s) => s.copyWith(androidTtsVolume: value),
            );
            // Issue #697 review: clear the Android-TTS pre-mute slot when
            // the user manually moves the slider above 0, mirroring the
            // VOICEVOX slider behaviour. Without this the next app launch
            // would re-detect a non-null pre-mute value and restart in
            // muted state even though the user has already restored a
            // working volume.
            if (value > 0) {
              unawaited(widget.settingsStore.savePreMuteAndroidTtsVolume(null));
            }
          },
        ),
        if (settings.androidTtsVolume > 1.0)
          const _VolumeBoostNote(
            key: Key('android-tts-volume-boost-note'),
            text: '1.0より大きくすると、音が割れることがあります。端末によっては大きくなりません。',
          ),
        // Issue #714 (UX-3): show the indicator only inside the section
        // that matches the currently active engine. PR #707 made the
        // AppBar mute zero BOTH pre-mute slots simultaneously, so the
        // previous OR-condition rendered the same hint in both sections
        // ("コメント画面でミュート中です" 二重表示)。Gating on the active
        // engine plus the engine-specific pre-mute slot keeps the
        // indicator unique to the visible engine and unambiguous.
        if (settings.speechEngine == SpeechEngine.androidTts &&
            widget.settingsStore.loadPreMuteAndroidTtsVolume() != null)
          const _MutedFromCommentScreenIndicator(
            key: Key('android-tts-mute-indicator'),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppSettings? settings = this.settings;

    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, bool? result) {
        if (!didPop) {
          unawaited(_saveEditsAndClose());
        }
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('読み上げ設定')),
        body: settingsError != null
            ? buildSettingsError(context)
            : settings == null
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                key: const Key('tts-settings-list'),
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                children: <Widget>[
                  SettingsSection(
                    title: '読み上げ',
                    children: <Widget>[
                      SwitchListTile(
                        key: const Key('auto-read-switch'),
                        title: const Text('自動読み上げ'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.autoReadEnabled,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(autoReadEnabled: value),
                          );
                        },
                      ),
                      SwitchListTile(
                        key: const Key('read-user-name-switch'),
                        title: const Text('名前を読み上げる'),
                        subtitle: const Text('ONにすると「コメント、名前」の形式で読み上げます'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.readUserName,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) => s.copyWith(readUserName: value),
                          );
                        },
                      ),
                      _buildReadMessageTypesTile(settings),
                      // Issue #739: 配信終了時に残コメントを読み終えるための
                      // grace 期間 ON/OFF。grace 値（30秒）はハードコード。
                      SwitchListTile(
                        key: const Key('play-remaining-after-ended-switch'),
                        title: const Text('配信終了後も残コメントを読み上げる'),
                        subtitle: const Text('配信が終わった後、最大30秒は残ったコメントを読み続けます'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.playRemainingAfterEnded,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(playRemainingAfterEnded: value),
                          );
                        },
                      ),
                      // Issue #1014: OFF（既定）は他アプリの音を下げずに
                      // 重ねて再生、ON は読み上げ中だけ他アプリの音を下げる。
                      SwitchListTile(
                        key: const Key('duck-other-audio-switch'),
                        title: const Text('読み上げ中は他のアプリの音を下げる'),
                        subtitle: const Text(
                          'ONにすると、読み上げ中は音楽や動画の音が小さくなります（一時停止するアプリもあります）',
                        ),
                        contentPadding: EdgeInsets.zero,
                        value: settings.duckOtherAudio,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(duckOtherAudio: value),
                          );
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SettingsSection(
                    title: '読み上げエンジン',
                    children: <Widget>[
                      SegmentedButton<SpeechEngine>(
                        key: const Key('speech-engine-selector'),
                        segments: const <ButtonSegment<SpeechEngine>>[
                          ButtonSegment<SpeechEngine>(
                            value: SpeechEngine.voicevox,
                            label: Text('VOICEVOX'),
                          ),
                          ButtonSegment<SpeechEngine>(
                            value: SpeechEngine.androidTts,
                            label: Text('Android標準'),
                          ),
                        ],
                        selected: <SpeechEngine>{settings.speechEngine},
                        onSelectionChanged: (Set<SpeechEngine> selected) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(speechEngine: selected.first),
                          );
                          if (selected.first == SpeechEngine.androidTts) {
                            unawaited(_checkAndroidTtsAvailability());
                          } else {
                            setState(() => _androidTtsAvailable = null);
                            // Issue #694 review: when leaving Android TTS,
                            // clear the cross-screen notifier so a stale
                            // unavailable result from the previous engine
                            // does not flicker the comment screen icon back
                            // to ERROR after the user switches back later.
                            widget.androidTtsAvailability?.reset();
                          }
                        },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        settings.speechEngine == SpeechEngine.androidTts
                            ? '端末標準のTTSエンジンを使用します。低遅延・低負荷ですが、音声の表現力はVOICEVOXより劣ります。'
                            : 'VOICEVOX Core による高品質な音声合成を使用します。',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                  if (settings.speechEngine == SpeechEngine.androidTts) ...[
                    const SizedBox(height: 12),
                    _buildAndroidTtsSection(settings),
                  ],
                  if (settings.speechEngine == SpeechEngine.voicevox) ...[
                    const SizedBox(height: 12),
                    SettingsSection(
                      key: const Key('voicevox-section'),
                      title: 'VOICEVOX',
                      children: <Widget>[
                        _buildVoicevoxSpeakerDropdown(settings),
                        if (widget.platform != null) ...[
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerRight,
                            child: OutlinedButton.icon(
                              key: const Key('voicevox-add-speaker-btn'),
                              onPressed: () async {
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => VoiceLibraryScreen(
                                      platform: widget.platform!,
                                      settingsStore: widget.settingsStore,
                                    ),
                                  ),
                                );
                                await _refreshVoicevoxModels();
                              },
                              icon: const Icon(Icons.add),
                              label: const Text('話者を追加'),
                            ),
                          ),
                        ],
                        if (_isNemoPresetVisible(settings)) ...[
                          const SizedBox(height: 8),
                          _buildNemoStyleDropdown(settings),
                        ],
                        const SizedBox(height: 16),
                        _buildPerformanceSection(settings),
                        const SizedBox(height: 16),
                        Text(
                          '声の調整',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 8),
                        if (settings.voicevoxSynthesisMode ==
                            SynthesisMode.audioQuery) ...[
                          SettingsDoubleSliderField(
                            key: const Key('voicevox-speed-slider'),
                            label: '話速',
                            min: 0.5,
                            max: 2.0,
                            divisions: 15,
                            value: settings.voicevoxSpeed,
                            onChanged: (double value) {
                              updateAndSave(
                                (AppSettings s) =>
                                    s.copyWith(voicevoxSpeed: value),
                              );
                            },
                          ),
                          SettingsDoubleSliderField(
                            key: const Key('voicevox-pitch-slider'),
                            label: '音高',
                            min: -0.15,
                            max: 0.15,
                            divisions: 30,
                            value: settings.voicevoxPitch,
                            onChanged: (double value) {
                              updateAndSave(
                                (AppSettings s) =>
                                    s.copyWith(voicevoxPitch: value),
                              );
                            },
                          ),
                          SettingsDoubleSliderField(
                            key: const Key('voicevox-intonation-slider'),
                            label: '抑揚',
                            min: 0.0,
                            max: 2.0,
                            divisions: 20,
                            value: settings.voicevoxIntonation,
                            onChanged: (double value) {
                              updateAndSave(
                                (AppSettings s) =>
                                    s.copyWith(voicevoxIntonation: value),
                              );
                            },
                          ),
                        ],
                        SettingsDoubleSliderField(
                          key: const Key('voicevox-volume-slider'),
                          label: '音量',
                          min: 0.0,
                          max: speechVolumeMax,
                          divisions: 30,
                          value: settings.voicevoxVolume,
                          onChanged: (double value) {
                            updateAndSave(
                              (AppSettings s) =>
                                  s.copyWith(voicevoxVolume: value),
                            );
                            // Clear pre-mute volume when user manually
                            // changes volume, so mute icon stays in sync.
                            if (value > 0) {
                              unawaited(
                                widget.settingsStore.savePreMuteVolume(null),
                              );
                            }
                          },
                        ),
                        if (settings.voicevoxVolume > 1.0)
                          const _VolumeBoostNote(
                            key: Key('voicevox-volume-boost-note'),
                            text: '1.0より大きくすると、音が割れることがあります。',
                          ),
                        // Issue #714 (UX-3): mirror the Android TTS
                        // section — only render the indicator when the
                        // VOICEVOX engine is active AND its own pre-mute
                        // slot is set, so the hint never appears in two
                        // sections simultaneously (二重表示 解消)。
                        if (settings.speechEngine == SpeechEngine.voicevox &&
                            widget.settingsStore.loadPreMuteVolume() != null)
                          const _MutedFromCommentScreenIndicator(
                            key: Key('voicevox-mute-indicator'),
                          ),
                        const SizedBox(height: 12),
                        Text(
                          _buildCreditText(settings.voicevoxSpeaker),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: Theme.of(context).colorScheme.outline,
                              ),
                        ),
                      ],
                    ),
                  ], // end of if (speechEngine == voicevox)
                  const SizedBox(height: 12),
                  SettingsSection(
                    title: '読み上げキュー',
                    children: <Widget>[
                      TextFormField(
                        key: const Key('queue-limit-field'),
                        controller: _queueLimitController,
                        focusNode: _queueLimitFocusNode,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: 'キュー上限',
                          border: const OutlineInputBorder(),
                          errorText: _queueLimitError,
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const Key('max-delay-field'),
                        controller: _maxDelayController,
                        focusNode: _maxDelayFocusNode,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: '最大遅延（秒）',
                          border: const OutlineInputBorder(),
                          errorText: _maxDelayError,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SettingsSection(
                    title: '読み上げフィルタ',
                    children: <Widget>[
                      SwitchListTile(
                        key: const Key('slash-prefix-skip-switch'),
                        title: const Text('「/」で読み上げスキップ'),
                        subtitle: const Text('/ で始まるコメントを読み上げない'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.slashPrefixSkipEnabled,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(slashPrefixSkipEnabled: value),
                          );
                        },
                      ),
                      SwitchListTile(
                        key: const Key('star-prefix-hiding-switch'),
                        title: const Text('「☆」で本文非表示'),
                        subtitle: const Text(
                          '☆ で始まるコメントの本文を隠す（タップで展開可能）。読み上げもしない',
                        ),
                        contentPadding: EdgeInsets.zero,
                        value: settings.starPrefixHidingEnabled,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(starPrefixHidingEnabled: value),
                          );
                        },
                      ),
                      SwitchListTile(
                        key: const Key('omit-url-switch'),
                        title: const Text('URLを省略する'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.omitUrl,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) => s.copyWith(omitUrl: value),
                          );
                        },
                      ),
                      SwitchListTile(
                        key: const Key('suppress-duplicate-switch'),
                        title: const Text('連投抑制'),
                        contentPadding: EdgeInsets.zero,
                        value: settings.suppressDuplicate,
                        onChanged: (bool value) {
                          updateAndSave(
                            (AppSettings s) =>
                                s.copyWith(suppressDuplicate: value),
                          );
                        },
                      ),
                      ListTile(
                        key: const Key('dictionary-rules-tile'),
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.book),
                        title: const Text('読み上げ辞書'),
                        subtitle: Text(
                          settings.dictionaryRules.isEmpty
                              ? '未登録'
                              : '${settings.dictionaryRules.length}件登録中',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          await Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => DictionaryRulesScreen(
                                settingsStore: widget.settingsStore,
                              ),
                            ),
                          );
                          await loadSettings();
                          if (this.settings != null) {
                            _pushSettingsToEngine(this.settings!);
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ),
      ),
    );
  }
}

/// Note below a volume slider that is set above 1.0, so that distorted sound
/// is not mistaken for a malfunction.
class _VolumeBoostNote extends StatelessWidget {
  const _VolumeBoostNote({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: Theme.of(context).colorScheme.outline,
      ),
    );
  }
}

/// Inline hint that says "コメント画面でミュート中です" with a `volume_off` icon.
///
/// Shared between the VOICEVOX and Android TTS volume sections so the two
/// indicators cannot drift apart when the wording, icon, or surrounding
/// padding is later tweaked (Issue #697 cycle-2 review).
class _MutedFromCommentScreenIndicator extends StatelessWidget {
  const _MutedFromCommentScreenIndicator({super.key});

  @override
  Widget build(BuildContext context) {
    final Color hintColor = Theme.of(context).colorScheme.outline;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: <Widget>[
          Icon(Icons.volume_off, size: 16, color: hintColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'コメント画面でミュート中です',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: hintColor),
            ),
          ),
        ],
      ),
    );
  }
}
