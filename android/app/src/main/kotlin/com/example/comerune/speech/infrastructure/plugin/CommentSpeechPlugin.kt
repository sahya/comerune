package com.example.comerune.speech.infrastructure.plugin

import android.content.Context
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import com.example.comerune.BuildConfig
import com.example.comerune.speech.domain.controller.SpeechController
import com.example.comerune.speech.domain.controller.SpeechControllerImpl
import com.example.comerune.speech.domain.engine.VoicevoxEngine
import com.example.comerune.speech.domain.model.RawComment
import com.example.comerune.speech.domain.model.ReplaceRule
import com.example.comerune.speech.domain.model.SpeechRuntimeStatus
import com.example.comerune.speech.domain.model.SpeechSettings
import com.example.comerune.speech.domain.model.SubmitResult
import com.example.comerune.speech.domain.model.EngineType
import com.example.comerune.speech.domain.model.SynthesisMode
import com.example.comerune.speech.domain.model.VoicevoxModelManifest
import com.example.comerune.speech.domain.normalizer.DefaultCommentNormalizer
import com.example.comerune.speech.domain.normalizer.InMemoryDuplicateDetector
import com.example.comerune.speech.domain.queue.InMemorySpeechQueueManager
import com.example.comerune.speech.domain.repository.VoicevoxModelRepository
import com.example.comerune.speech.domain.settings.InMemorySettingsRepository
import com.example.comerune.speech.domain.player.AudioFocusGuard
import com.example.comerune.speech.infrastructure.audio.AndroidCallStateProvider
import com.example.comerune.speech.infrastructure.engine.VoicevoxEngineImpl
import com.example.comerune.speech.infrastructure.event.FlutterSpeechEventEmitter
import com.example.comerune.speech.infrastructure.player.AndroidAudioFocusGuard
import com.example.comerune.speech.infrastructure.player.AndroidTtsSpeaker
import com.example.comerune.speech.infrastructure.player.DefaultTextToSpeechFactory
import com.example.comerune.speech.infrastructure.player.HandlerDelayedRunner
import com.example.comerune.speech.infrastructure.player.LoudnessEnhancerBooster
import com.example.comerune.speech.infrastructure.player.NoOpAudioFocusController
import com.example.comerune.speech.infrastructure.player.RealAudioFocusController
import com.example.comerune.speech.infrastructure.player.SwitchableAudioFocusController
import com.example.comerune.speech.infrastructure.player.applyDuckOtherAudioMode
import com.example.comerune.speech.infrastructure.player.SwitchableWavPlayer
import com.example.comerune.speech.infrastructure.repository.VoicevoxModelRepositoryImpl
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper

class CommentSpeechPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    companion object {
        private const val TAG = "CommentSpeechPlugin"
        const val METHOD_CHANNEL = "com.example.comerune.speech/methods"
        const val EVENT_CHANNEL = "com.example.comerune.speech/events"

        /**
         * Logs only in debug builds. Never pass comment text, in any build:
         * logs are attached to bug reports.
         */
        private inline fun debugLog(message: () -> String) {
            if (BuildConfig.DEBUG) Log.d(TAG, message())
        }
    }

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var controller: SpeechController? = null
    private var eventEmitter: FlutterSpeechEventEmitter? = null
    private var pluginScope: CoroutineScope? = null
    private var modelRepository: VoicevoxModelRepository? = null
    private var engine: VoicevoxEngine? = null
    private var switchablePlayer: SwitchableWavPlayer? = null
    private var androidTtsSpeaker: AndroidTtsSpeaker? = null
    private var audioFocusGuard: AudioFocusGuard? = null
    private var audioFocusController: SwitchableAudioFocusController? = null
    private var applicationContext: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val messenger = binding.binaryMessenger

        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL).also {
            it.setStreamHandler(this)
        }

        val context = binding.applicationContext
        applicationContext = context
        val presetNgWords = loadPresetNgWords(context)
        val duplicateDetector = InMemoryDuplicateDetector()
        val normalizer = DefaultCommentNormalizer(duplicateDetector, presetNgWords = presetNgWords)
        val queueManager = InMemorySpeechQueueManager(maxSize = 20)
        val settingsRepository = InMemorySettingsRepository()
        val emitter = FlutterSpeechEventEmitter()
        val voicevoxEngine = VoicevoxEngineImpl(context)
        voicevoxEngine.onDownloadEvent = { event -> emitter.emit(event) }
        // Issue #931 / #1014: by default comerune mixes its TTS with
        // concurrent media instead of requesting AudioFocus. When the user
        // enables "duck other audio" in settings, the switchable controller
        // routes requests to the real AudioManager so other media is ducked
        // while comerune speaks. The mode arrives via `updateSettings`.
        // Mute-during-a-call is handled by [CallStateProvider] checks inside
        // SpeechControllerImpl and applies to both modes.
        // RealAudioFocusController needs API 26 (AudioFocusRequest). On older
        // devices the setting has no effect and speech keeps mixing.
        val duckingController = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            RealAudioFocusController(
                context.getSystemService(Context.AUDIO_SERVICE) as AudioManager,
            )
        } else {
            NoOpAudioFocusController()
        }
        val switchableFocusController = SwitchableAudioFocusController(
            duckController = duckingController,
        )
        audioFocusController = switchableFocusController
        val focusGuard: AudioFocusGuard = AndroidAudioFocusGuard(
            controller = switchableFocusController,
            delayedRunner = HandlerDelayedRunner(Handler(Looper.getMainLooper())),
        )
        audioFocusGuard = focusGuard
        val callStateProvider = AndroidCallStateProvider(context)
        val player = SwitchableWavPlayer(context, focusGuard)
        switchablePlayer = player

        val ttsSpeaker = AndroidTtsSpeaker(
            factory = DefaultTextToSpeechFactory(context),
            audioFocusGuard = focusGuard,
            loudnessBooster = LoudnessEnhancerBooster(
                context.getSystemService(Context.AUDIO_SERVICE) as AudioManager,
            ),
        )
        androidTtsSpeaker = ttsSpeaker

        eventEmitter = emitter
        engine = voicevoxEngine

        val repository = VoicevoxModelRepositoryImpl(context)
        modelRepository = repository

        controller = SpeechControllerImpl(
            normalizer = normalizer,
            queueManager = queueManager,
            engine = voicevoxEngine,
            player = player,
            settingsRepository = settingsRepository,
            eventEmitter = emitter,
            duplicateDetector = duplicateDetector,
            ttsSpeaker = ttsSpeaker,
            callStateProvider = callStateProvider,
        )

        pluginScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null

        eventChannel?.setStreamHandler(null)
        eventChannel = null

        controller?.release()
        controller = null

        pluginScope?.cancel()
        pluginScope = null

        eventEmitter?.setEventSink(null)
        eventEmitter = null

        modelRepository = null
        engine = null
        switchablePlayer = null
        androidTtsSpeaker = null
        // Abandon the shared focus token now that no consumer is left.
        // Player release() above only unsubscribes their listeners; the
        // plugin owns the guard's lifecycle.
        audioFocusGuard?.release()
        audioFocusGuard = null
        audioFocusController = null
        applicationContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        debugLog { "[onMethodCall] method=${call.method}" }
        val ctrl = controller
        if (ctrl == null) {
            Log.e(TAG, "[onMethodCall] controller is null — plugin not attached")
            result.error("NOT_INITIALIZED", "Plugin not attached to engine", null)
            return
        }

        when (call.method) {
            "initialize" -> {
                debugLog { "[onMethodCall] → initialize" }
                handleAsync(result) {
                    val initResult = ctrl.initialize()
                    if (initResult.isSuccess) {
                        // If manifest has bundled models, ensure they are available and loaded.
                        val repo = modelRepository
                        val eng = engine
                        if (repo != null && eng != null) {
                            for (model in VoicevoxModelManifest.models.filter { it.isBundled }) {
                                repo.ensureBundledModel(model)
                                val modelFile = repo.getModelFile(model.modelId)
                                if (modelFile != null) {
                                    val loadResult = eng.loadModel(modelFile.absolutePath)
                                    if (loadResult.isFailure) {
                                        Log.w(
                                            TAG,
                                            "Failed to load bundled model ${model.modelId}: ${loadResult.exceptionOrNull()?.message}"
                                        )
                                    }
                                }
                            }
                        }
                    }
                    // Initialize Android TTS after VOICEVOX (best-effort).
                    val ttsSpeaker = androidTtsSpeaker
                    if (ttsSpeaker != null) {
                        val ttsResult = ttsSpeaker.initialize()
                        if (ttsResult.isFailure) {
                            Log.w(TAG, "Android TTS init failed: ${ttsResult.exceptionOrNull()?.message}")
                        }
                    }
                    initResult
                }
            }
            "start" -> {
                debugLog { "[onMethodCall] → start" }
                handleAsync(result) { ctrl.start() }
            }
            "stop" -> {
                val clearQueue = call.argument<Boolean>("clearQueue") ?: false
                debugLog { "[onMethodCall] → stop(clearQueue=$clearQueue)" }
                handleAsync(result) { ctrl.stop(clearQueue) }
            }
            "skip" -> handleAsync(result) { ctrl.skip() }
            "clearQueue" -> handleAsync(result) { ctrl.clearQueue() }
            "submitComment" -> {
                val rawComment = parseRawComment(call, result) ?: return
                debugLog { "[onMethodCall] → submitComment id=${rawComment.id}, chars=${rawComment.text.length}" }
                handleAsync(result) {
                    val submitResult = ctrl.submitComment(rawComment)
                    // Not the whole result: it holds the comment text.
                    debugLog {
                        val summary = submitResult.fold(
                            onSuccess = {
                                "accepted=${it.accepted}, skipped=${it.skipped}, " +
                                    "skipReason=${it.skipReason}, queue=${it.queueSize}"
                            },
                            onFailure = { "failed: ${it.javaClass.simpleName}" }
                        )
                        "[onMethodCall] submitComment result: $summary"
                    }
                    submitResult.map { it.toMap() }
                }
            }
            "updateSettings" -> {
                val settings = parseSpeechSettings(call)
                debugLog { "[onMethodCall] → updateSettings enabled=${settings.enabled}, speaker=${settings.speakerId}, speed=${settings.speedScale}, playerType=${settings.playerType}" }
                switchablePlayer?.switchPlayerType(settings.playerType)
                applyDuckOtherAudio(settings.duckOtherAudio)
                handleAsync(result) { ctrl.updateSettings(settings) }
            }
            "getStatus" -> {
                debugLog { "[onMethodCall] → getStatus" }
                handleAsync(result) {
                    val status = ctrl.getStatus()
                    debugLog { "[onMethodCall] getStatus result: engine=${status.engineState}, player=${status.playerState}, queue=${status.queueSize}" }
                    Result.success(status.toMap())
                }
            }
            "release" -> {
                debugLog { "[onMethodCall] → release" }
                try {
                    ctrl.release()
                    result.success(mapOf("ok" to true))
                } catch (e: Exception) {
                    Log.e(TAG, "[onMethodCall] release FAILED: ${e.message}")
                    result.error(
                        "RELEASE_ERROR",
                        e.message ?: "Unknown error during release",
                        null
                    )
                }
            }
            "getAvailableModels" -> {
                val repo = modelRepository
                if (repo == null) {
                    result.error("NOT_INITIALIZED", "Model repository not available", null)
                } else {
                    result.success(repo.getAvailableModels().map { it.toMap() })
                }
            }
            "downloadModel" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId == null) {
                    result.error("INVALID_ARGUMENT", "Required field 'modelId' is missing", null)
                    return
                }
                val repo = modelRepository
                val emitter = eventEmitter
                val eng = engine
                if (repo == null || eng == null) {
                    result.error("NOT_INITIALIZED", "Plugin not fully initialized", null)
                    return
                }
                val modelInfo = VoicevoxModelManifest.findByModelId(modelId)
                handleAsync(result) {
                    val prepareResult = eng.prepareForModelDownload()
                    if (prepareResult.isFailure) {
                        val error = prepareResult.exceptionOrNull() ?: RuntimeException("Unknown error")
                        emitter?.emit(
                            mapOf(
                                "type" to "model_download_failed",
                                "payload" to mapOf(
                                    "modelId" to modelId,
                                    "error" to (error.message ?: "Unknown error")
                                )
                            )
                        )
                        return@handleAsync Result.failure(error)
                    }

                    emitter?.emit(
                        mapOf(
                            "type" to "model_download_started",
                            "payload" to mapOf(
                                "modelId" to modelId,
                                "fileName" to (modelInfo?.vvmFileName ?: "")
                            )
                        )
                    )
                    val downloadResult = repo.downloadModel(modelId) { bytesDownloaded, totalBytes ->
                        emitter?.emit(
                            mapOf(
                                "type" to "model_download_progress",
                                "payload" to mapOf(
                                    "modelId" to modelId,
                                    "bytesDownloaded" to bytesDownloaded,
                                    "totalBytes" to totalBytes
                                )
                            )
                        )
                    }
                    if (downloadResult.isSuccess) {
                        emitter?.emit(
                            mapOf(
                                "type" to "model_download_completed",
                                "payload" to mapOf("modelId" to modelId)
                            )
                        )
                    } else {
                        emitter?.emit(
                            mapOf(
                                "type" to "model_download_failed",
                                "payload" to mapOf(
                                    "modelId" to modelId,
                                    "error" to (downloadResult.exceptionOrNull()?.message ?: "Unknown error")
                                )
                            )
                        )
                    }
                    downloadResult
                }
            }
            "deleteModel" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId == null) {
                    result.error("INVALID_ARGUMENT", "Required field 'modelId' is missing", null)
                    return
                }
                val repo = modelRepository
                val emitter = eventEmitter
                if (repo == null) {
                    result.error("NOT_INITIALIZED", "Model repository not available", null)
                    return
                }
                val deleteResult = repo.deleteModel(modelId)
                if (deleteResult.isSuccess) {
                    // Clear the engine's loaded-model tracking so that a
                    // subsequent loadModel() will not skip the native load.
                    engine?.clearLoadedModel(modelId)
                    emitter?.emit(
                        mapOf(
                            "type" to "model_deleted",
                            "payload" to mapOf("modelId" to modelId)
                        )
                    )
                    result.success(mapOf("ok" to true))
                } else {
                    result.error(
                        "DELETE_ERROR",
                        deleteResult.exceptionOrNull()?.message ?: "Unknown error",
                        null
                    )
                }
            }
            "getDownloadedModels" -> {
                val repo = modelRepository
                if (repo == null) {
                    result.error("NOT_INITIALIZED", "Model repository not available", null)
                } else {
                    val downloadedIds = VoicevoxModelManifest.models
                        .filter { repo.isModelDownloaded(it.modelId) }
                        .map { it.modelId }
                    result.success(downloadedIds)
                }
            }
            "loadModel" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId == null) {
                    result.error("INVALID_ARGUMENT", "Required field 'modelId' is missing", null)
                    return
                }
                val repo = modelRepository
                val eng = engine
                if (repo == null || eng == null) {
                    result.error("NOT_INITIALIZED", "Plugin not fully initialized", null)
                    return
                }
                val modelFile = repo.getModelFile(modelId)
                if (modelFile == null) {
                    Log.w(TAG, "loadModel request failed: modelId=$modelId reason=model_file_not_found")
                    result.error(
                        "MODEL_NOT_FOUND",
                        "Model $modelId is not downloaded",
                        null
                    )
                    return
                }
                handleAsync(result) {
                    val engineStateBefore = eng.currentState()
                    debugLog {
                        "loadModel request: modelId=$modelId path=${modelFile.absolutePath} " +
                            "exists=${modelFile.exists()} size=${modelFile.length()} " +
                            "engineStateBefore=$engineStateBefore"
                    }
                    val loadResult = eng.loadModel(modelFile.absolutePath)
                    val engineStateAfter = eng.currentState()
                    if (loadResult.isSuccess) {
                        Log.i(
                            TAG,
                            "loadModel success: modelId=$modelId engineStateAfter=$engineStateAfter"
                        )
                    } else {
                        Log.w(
                            TAG,
                            "loadModel failed: modelId=$modelId engineStateAfter=$engineStateAfter " +
                                "error=${loadResult.exceptionOrNull()?.message}"
                        )
                    }
                    loadResult
                }
            }
            "cancelDownload" -> {
                val modelId = call.argument<String>("modelId")
                if (modelId == null) {
                    result.error("INVALID_ARGUMENT", "Required field 'modelId' is missing", null)
                    return
                }
                val repo = modelRepository
                if (repo == null) {
                    result.error("NOT_INITIALIZED", "Model repository not available", null)
                    return
                }
                repo.cancelDownload(modelId)
                result.success(mapOf("ok" to true))
            }
            "checkAndroidTtsAvailability" -> {
                val speaker = androidTtsSpeaker
                if (speaker == null) {
                    result.success(mapOf("available" to false, "error" to "not_initialized"))
                } else {
                    // The speaker is only initialized lazily inside the
                    // "initialize" handler, which is triggered by VOICEVOX
                    // flows. For users who never touch VOICEVOX, isReady()
                    // would remain false and the availability check would
                    // wrongly report Japanese voice data as missing. Kick
                    // off initialization on demand so the check reflects
                    // the real system state. Call it even when isReady() is
                    // true: initialize() also reconnects an engine that was
                    // lost at runtime (issue #983).
                    handleAsync(result) {
                        val initResult = speaker.initialize()
                        if (initResult.isFailure) {
                            Log.w(
                                TAG,
                                "Android TTS init via availability check failed: " +
                                    (initResult.exceptionOrNull()?.message ?: "unknown")
                            )
                        }
                        Result.success(mapOf("available" to speaker.isReady()))
                    }
                }
            }
            "openAndroidTtsSettings" -> {
                val ctx = applicationContext
                if (ctx == null) {
                    result.error("NOT_INITIALIZED", "Context not available", null)
                    return
                }
                try {
                    val intent = android.content.Intent("com.android.settings.TTS_SETTINGS")
                    intent.flags = android.content.Intent.FLAG_ACTIVITY_NEW_TASK
                    ctx.startActivity(intent)
                    result.success(mapOf("ok" to true))
                } catch (e: Exception) {
                    result.error("SETTINGS_ERROR", e.message ?: "Failed to open TTS settings", null)
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventEmitter?.setEventSink(
            if (events != null) { event -> events.success(event) } else null
        )
    }

    override fun onCancel(arguments: Any?) {
        eventEmitter?.setEventSink(null)
    }

    // --- Argument parsing ---

    private fun parseRawComment(
        call: MethodCall,
        result: MethodChannel.Result
    ): RawComment? {
        val id = call.argument<String>("id")
        if (id == null) {
            result.error(
                "INVALID_ARGUMENT",
                "Required field 'id' is missing or not a String",
                null
            )
            return null
        }

        val text = call.argument<String>("text")
        if (text == null) {
            result.error(
                "INVALID_ARGUMENT",
                "Required field 'text' is missing or not a String",
                null
            )
            return null
        }

        val postedAtEpochMs = call.argument<Number>("postedAtEpochMs")
        if (postedAtEpochMs == null) {
            result.error(
                "INVALID_ARGUMENT",
                "Required field 'postedAtEpochMs' is missing or not a number",
                null
            )
            return null
        }

        return RawComment(
            id = id,
            text = text,
            userId = call.argument<String>("userId"),
            postedAtEpochMs = postedAtEpochMs.toLong(),
            score = call.argument<Number>("score")?.toInt(),
            isOwner = call.argument<Boolean>("isOwner") ?: false
        )
    }

    @Suppress("UNCHECKED_CAST")
    private fun parseSpeechSettings(call: MethodCall): SpeechSettings {
        val rawRules = call.argument<List<Map<String, Any?>>>("dictionaryRules")
        val dictionaryRules = rawRules?.mapNotNull { map ->
            val pattern = map["pattern"] as? String ?: return@mapNotNull null
            val replacement = map["replacement"] as? String ?: return@mapNotNull null
            val enabled = map["enabled"] as? Boolean ?: true
            ReplaceRule(pattern = pattern, replacement = replacement, enabled = enabled)
        } ?: emptyList()

        val ngWords = call.argument<List<String>>("ngWords") ?: emptyList()

        return SpeechSettings(
            enabled = call.argument<Boolean>("enabled") ?: true,
            engineType = EngineType.fromString(call.argument<String>("engineType")),
            synthesisMode = SynthesisMode.fromString(call.argument<String>("synthesisMode")),
            speakerId = call.argument<Number>("speakerId")?.toInt() ?: 10000,
            speedScale = call.argument<Number>("speedScale")?.toFloat() ?: 1.15f,
            pitchScale = call.argument<Number>("pitchScale")?.toFloat() ?: 0.0f,
            intonationScale = call.argument<Number>("intonationScale")?.toFloat() ?: 1.0f,
            volumeScale = call.argument<Number>("volumeScale")?.toFloat() ?: 0.7f,
            prePhonemeLength = call.argument<Number>("prePhonemeLength")?.toFloat() ?: 0.1f,
            postPhonemeLength = call.argument<Number>("postPhonemeLength")?.toFloat() ?: 0.1f,
            maxTextLength = call.argument<Number>("maxTextLength")?.toInt() ?: 50,
            maxQueueSize = (call.argument<Number>("maxQueueSize")?.toInt() ?: 20).coerceAtLeast(1),
            duplicateWindowMs = (call.argument<Number>("duplicateWindowMs")?.toLong() ?: 5000L).coerceAtLeast(0L),
            skipEmojiOnly = call.argument<Boolean>("skipEmojiOnly") ?: true,
            skipUrlOnly = call.argument<Boolean>("skipUrlOnly") ?: true,
            replaceUrlWith = call.argument<String>("replaceUrlWith") ?: "URL省略",
            trimLongTextSuffix = call.argument<String>("trimLongTextSuffix") ?: "、以下省略",
            dictionaryRules = dictionaryRules,
            ngWords = ngWords,
            playerType = call.argument<String>("playerType") ?: "audio_track",
            androidTtsSpeed = call.argument<Number>("androidTtsSpeed")?.toFloat() ?: 1.0f,
            androidTtsPitch = call.argument<Number>("androidTtsPitch")?.toFloat() ?: 1.0f,
            androidTtsVolume = call.argument<Number>("androidTtsVolume")?.toFloat() ?: 1.0f,
            // Issue #965: optional configurable timeout. Older Flutter
            // binaries that do not yet send this key fall back to the
            // shared default, preserving PR #963's behaviour. The shared
            // floor is also enforced inside AndroidTtsSpeaker.setSpeakTimeoutMs
            // as defence-in-depth. Default / floor are sourced from
            // AndroidTtsSpeaker so the two layers cannot drift.
            speakTimeoutMs = (
                call.argument<Number>("speakTimeoutMs")?.toLong()
                    ?: AndroidTtsSpeaker.DEFAULT_SPEAK_TIMEOUT_MS
                )
                .coerceAtLeast(AndroidTtsSpeaker.MIN_SPEAK_TIMEOUT_MS),
            // Issue #1014: older Flutter binaries that do not send this key
            // keep the v1.3.0 behaviour (mix with other media).
            duckOtherAudio = call.argument<Boolean>("duckOtherAudio") ?: false,
        )
    }

    /** Issue #1014: apply the "duck other audio" mode. See [applyDuckOtherAudioMode]. */
    private fun applyDuckOtherAudio(enabled: Boolean) {
        val controller = audioFocusController ?: return
        val guard = audioFocusGuard ?: return
        if (applyDuckOtherAudioMode(controller, guard, enabled)) {
            debugLog { "[applyDuckOtherAudio] duckOtherAudio=$enabled" }
        }
    }

    // --- Serialization extensions ---

    private fun SubmitResult.toMap(): Map<String, Any?> = mapOf(
        "accepted" to accepted,
        "skipped" to skipped,
        "normalizedText" to normalizedText,
        "skipReason" to skipReason,
        "queueSize" to queueSize
    )

    private fun SpeechRuntimeStatus.toMap(): Map<String, Any?> = mapOf(
        "enabled" to enabled,
        "engineState" to engineState.name,
        "playerState" to playerState.name,
        "queueSize" to queueSize,
        "currentCommentId" to currentCommentId,
        "currentText" to currentText,
        "currentSpeakerId" to currentSpeakerId,
        // Issue #915: native worker-loop intent. Old Flutter binaries that
        // do not yet read this key default to `false` on the Dart side,
        // matching the conservative pre-existing default of the mirror.
        "started" to started
    )

    // --- Preset NG word loading ---

    private fun loadPresetNgWords(context: Context): List<String> {
        return try {
            val json = context.assets.open("preset_ng_words.json")
                .bufferedReader()
                .use { it.readText() }
            val words = PresetNgWordsParser.parseFlatWords(json)
            Log.i(TAG, "Loaded ${words.size} preset NG words")
            words
        } catch (e: Exception) {
            Log.w(TAG, "Failed to load preset NG words: ${e.message}")
            emptyList()
        }
    }

    // --- Async helper ---

    private fun handleAsync(
        result: MethodChannel.Result,
        block: suspend () -> Result<Any?>
    ) {
        val scope = pluginScope
        if (scope == null) {
            result.error("NOT_INITIALIZED", "Plugin coroutine scope not available", null)
            return
        }

        scope.launch {
            try {
                val outcome = block()
                outcome.fold(
                    onSuccess = { value ->
                        if (value is Map<*, *>) {
                            result.success(value)
                        } else {
                            result.success(mapOf("ok" to true))
                        }
                    },
                    onFailure = { e ->
                        result.error(
                            "SPEECH_ERROR",
                            e.message ?: "Unknown error",
                            null
                        )
                    }
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                result.error(
                    "SPEECH_ERROR",
                    e.message ?: "Unknown error",
                    null
                )
            }
        }
    }
}
