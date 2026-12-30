package com.example.comerune.speech.infrastructure.engine

import android.content.Context
import android.util.Log
import com.example.comerune.BuildConfig
import com.example.comerune.speech.domain.engine.VoicevoxEngine
import com.example.comerune.speech.domain.model.MAX_SPEECH_VOLUME
import com.example.comerune.speech.domain.model.SpeechRequest
import com.example.comerune.speech.domain.model.SynthesisMode
import com.example.comerune.speech.domain.model.TtsEngineState
import com.example.comerune.speech.domain.model.VoicevoxModelManifest
import com.example.comerune.speech.domain.model.WavSynthesisResult
import com.example.comerune.speech.infrastructure.integrity.DownloadedAssetGuard
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.GZIPInputStream
import kotlin.math.abs
import kotlin.math.sign

/**
 * Real implementation of [VoicevoxEngine] backed by VOICEVOX Core 0.16.2 via JNI.
 *
 * [initialize] only uses local assets and never performs network downloads.
 * Asset downloads are user-triggered via [prepareForModelDownload].
 *
 * @param context Android application context used for file storage.
 *                Must be an application context to avoid activity lifecycle leaks.
 */
class VoicevoxEngineImpl(private val context: Context) : VoicevoxEngine {

    companion object {
        private const val TAG = "VoicevoxEngineImpl"
        private const val VOICEVOX_DIR = "voicevox"
        private const val OPEN_JTALK_DICT_DIR_NAME = "open_jtalk_dic_utf_8-1.11"
        private const val VVM_DIR_NAME = "voicevox_models"

        private const val FULL_SCALE = 32767f

        /** Level, relative to full scale, above which [softLimit] acts. */
        private const val SOFT_LIMIT_START = 0.75f

        /**
         * Apply speech parameters to an AudioQuery JSON string.
         *
         * Exposed as a companion function for testability — no instance
         * state is required.
         *
         * @throws org.json.JSONException if [audioQueryJson] is not valid JSON
         */
        internal fun applyParametersToAudioQuery(
            audioQueryJson: String,
            request: SpeechRequest
        ): String {
            val json = JSONObject(audioQueryJson)
            json.put("speedScale", sanitize(request.speedScale, 1.15f).toDouble())
            json.put("pitchScale", sanitize(request.pitchScale, 0.0f).toDouble())
            json.put("intonationScale", sanitize(request.intonationScale, 1.0f).toDouble())
            // Anything above 1.0 is applied afterwards by [applyVolumeToWav]:
            // the engine would cut the peaks off flat, which sounds harsh.
            json.put(
                "volumeScale",
                sanitize(request.volumeScale, 0.7f).coerceAtMost(1f).toDouble()
            )
            json.put("prePhonemeLength", sanitize(request.prePhonemeLength, 0.1f).toDouble())
            json.put("postPhonemeLength", sanitize(request.postPhonemeLength, 0.1f).toDouble())
            return json.toString()
        }

        /**
         * The part of [volumeScale] that [applyParametersToAudioQuery] leaves
         * out: the volume itself above 1.0, otherwise 1.0 (nothing to add).
         */
        internal fun gainAboveQueryVolume(volumeScale: Float): Float =
            sanitize(volumeScale, 1f).coerceAtLeast(1f)

        /**
         * Return [fallback] when [value] is NaN or infinite.
         *
         * Fallback values must match the defaults in [SpeechSettings].
         */
        private fun sanitize(value: Float, fallback: Float): Float =
            if (value.isNaN() || value.isInfinite()) fallback else value

        /**
         * Apply [volumeScale] to the PCM samples in a 16-bit WAV byte array.
         *
         * Scans for the "data" chunk, then multiplies each 16-bit little-endian
         * sample by [volumeScale] (0 to [MAX_SPEECH_VOLUME]). Above 1.0 the
         * peaks are rounded off by [softLimit] so they stay within 16 bits.
         *
         * Returns the original [wavBytes] unmodified if volumeScale is
         * effectively 1.0, or if the WAV format cannot be parsed.
         */
        internal fun applyVolumeToWav(wavBytes: ByteArray, volumeScale: Float): ByteArray {
            if (wavBytes.size < 44) return wavBytes
            val clamped = volumeScale.coerceIn(0f, MAX_SPEECH_VOLUME)
            if ((clamped - 1.0f).let { it > -0.001f && it < 0.001f }) return wavBytes

            val dataOffset = findDataChunkOffset(wavBytes) ?: return wavBytes
            val result = wavBytes.copyOf()

            var i = dataOffset
            while (i + 1 < result.size) {
                val lo = result[i].toInt() and 0xFF
                val hi = result[i + 1].toInt()
                val sample = (hi shl 8) or lo
                val amplified =
                    if (clamped > 1f) softLimit(sample * clamped, clamped) else sample * clamped
                val scaled = amplified.toInt().coerceIn(-32768, 32767)
                result[i] = (scaled and 0xFF).toByte()
                result[i + 1] = ((scaled shr 8) and 0xFF).toByte()
                i += 2
            }
            return result
        }

        /**
         * Rounds off an [amplified] sample instead of cutting it off at the
         * 16-bit limit, which would add harsh distortion.
         *
         * Samples up to [SOFT_LIMIT_START] are left as they are. Above it the
         * curve flattens so that a full-scale input multiplied by [gain] lands
         * exactly on full scale. As [gain] approaches 1.0 the curve becomes a
         * straight line, so raising the volume never makes a sample quieter.
         */
        private fun softLimit(amplified: Float, gain: Float): Float {
            val level = abs(amplified) / FULL_SCALE
            if (level <= SOFT_LIMIT_START) return amplified
            val room = 1f - SOFT_LIMIT_START
            val over = (level - SOFT_LIMIT_START) / room
            val maxOver = (gain - SOFT_LIMIT_START) / room
            val limited = over * (1f + over / (maxOver * maxOver)) / (1f + over)
            return (SOFT_LIMIT_START + room * limited) * FULL_SCALE * sign(amplified)
        }

        private fun findDataChunkOffset(wavBytes: ByteArray): Int? {
            var pos = 12
            while (pos + 8 <= wavBytes.size) {
                val id = String(wavBytes, pos, 4, Charsets.US_ASCII)
                val size = ((wavBytes[pos + 4].toInt() and 0xFF)) or
                        ((wavBytes[pos + 5].toInt() and 0xFF) shl 8) or
                        ((wavBytes[pos + 6].toInt() and 0xFF) shl 16) or
                        ((wavBytes[pos + 7].toInt() and 0xFF) shl 24)
                if (id == "data") return pos + 8
                if (size < 0) return null
                pos += 8 + size
            }
            return null
        }

        internal fun buildMissingAssetsMessage(hasDict: Boolean, hasAnyVvm: Boolean): String? {
            if (hasDict && hasAnyVvm) {
                return null
            }
            val missing = mutableListOf<String>()
            if (!hasDict) {
                missing += "open_jtalk 辞書"
            }
            if (!hasAnyVvm) {
                missing += "音声モデル"
            }
            return "VOICEVOXの初期化に必要なデータが未準備です（不足: ${missing.joinToString("・")}）。" +
                "話者ライブラリでモデルをダウンロードしてください。"
        }

        internal fun buildPrepareForModelDownloadFailure(exception: Exception): RuntimeException {
            val message = when (exception) {
                is IOException ->
                    "VOICEVOX辞書のダウンロードに失敗しました。ネットワーク接続を確認してください。"
                else ->
                    exception.message ?: "Unknown dictionary download error"
            }
            return RuntimeException(message, exception)
        }

        internal suspend fun runPrepareForModelDownload(
            previousState: TtsEngineState,
            updateEngineState: (TtsEngineState, String) -> Unit,
            prepareAction: suspend () -> Unit
        ): Result<Unit> {
            return try {
                prepareAction()
                updateEngineState(previousState, "prepare_download_completed")
                Result.success(Unit)
            } catch (e: CancellationException) {
                updateEngineState(previousState, "prepare_download_cancelled_restore")
                throw e
            } catch (e: Exception) {
                updateEngineState(previousState, "prepare_download_failed_restore")
                Result.failure(buildPrepareForModelDownloadFailure(e))
            }
        }

        /**
         * Decide whether [initialize] may run given the current [state].
         *
         * Issue #970: VOICEVOX synthesis runs on a coroutine that calls into the JNI
         * synthesizer, which has no cancellation point — the native call holds a shared
         * lock until it returns. If the user disposes the comment screen while a
         * synthesis is in flight, the worker is torn down but the engine state stays at
         * [TtsEngineState.SYNTHESIZING]. When the screen is re-opened the plugin calls
         * `initialize()` again, and the previous strict guard rejected with
         * "Cannot initialize from state: SYNTHESIZING" — visible to the user as a
         * PlatformException dialog.
         *
         * The soft-cancel approach: treat [TtsEngineState.SYNTHESIZING] and
         * [TtsEngineState.INITIALIZING] as recoverable. The native `nativeInitialize`
         * acquires an exclusive lock and will serialize naturally behind any in-flight
         * `nativeSynthesis`. The stale synthesize() coroutine's `finally` block already
         * skips the READY restore when it observes state != SYNTHESIZING, so flipping
         * state here is safe — the abandoned result is simply discarded.
         */
        internal fun evaluateInitializeStartState(
            state: TtsEngineState
        ): InitializeStartDecision = when (state) {
            TtsEngineState.READY -> InitializeStartDecision.ALREADY_READY
            TtsEngineState.UNINITIALIZED,
            TtsEngineState.ERROR,
            // SYNTHESIZING: in-flight synth was abandoned by dispose race (#970).
            // INITIALIZING: a previous initialize coroutine was cancelled before
            // it could publish READY or ERROR. Both are recoverable via soft cancel.
            TtsEngineState.SYNTHESIZING,
            TtsEngineState.INITIALIZING -> InitializeStartDecision.PROCEED
            TtsEngineState.DOWNLOADING,
            TtsEngineState.EXTRACTING -> InitializeStartDecision.REJECT
        }

        /**
         * Decide how [initialize]'s native-side setup should run.
         *
         * Issue #979: when [previousState] is SYNTHESIZING or INITIALIZING and
         * the engine has already recorded loaded models, the native synthesizer
         * is still alive and the models are still loaded on the native side.
         * Re-running `nativeInitialize` and `nativeLoadModel` in that situation
         * causes the second `nativeLoadModel` call to return false ("Failed to
         * load voice model: n0.vvm") because the native cache rejects a model
         * that is already loaded.
         *
         * For UNINITIALIZED / ERROR we always perform a full init. For
         * READY / DOWNLOADING / EXTRACTING this function is never reached
         * (those are handled by [evaluateInitializeStartState]); we still
         * default them to FULL_INIT as a safe fallback.
         */
        internal fun evaluateNativeInitializePlan(
            previousState: TtsEngineState,
            hasLoadedModels: Boolean
        ): NativeInitializePlan {
            val isSoftCancelRecovery = previousState == TtsEngineState.SYNTHESIZING ||
                previousState == TtsEngineState.INITIALIZING
            return if (isSoftCancelRecovery && hasLoadedModels) {
                NativeInitializePlan.SKIP_NATIVE_INIT
            } else {
                NativeInitializePlan.FULL_INIT
            }
        }

        /**
         * Increment this when remote assets change to force re-download.
         * The effective version used for comparison also includes the app's
         * versionCode so that APK upgrades automatically invalidate cached
         * assets (see [getEffectiveAssetVersion]).
         */
        private const val ASSET_VERSION = "1"
        private const val VERSION_FILE = ".asset_version"

        private const val OPEN_JTALK_DICT_URL =
            "https://github.com/r9y9/open_jtalk/releases/download/v1.11.1/open_jtalk_dic_utf_8-1.11.tar.gz"

        /**
         * SHA-256 of the archive at [OPEN_JTALK_DICT_URL]. The archive is only
         * extracted when its digest matches; update together with the URL.
         */
        private const val OPEN_JTALK_DICT_SHA256 =
            "fe6ba0e43542cef98339abdffd903e062008ea170b04e7e2a35da805902f382a"
        private const val CONNECT_TIMEOUT_MS = 30_000
        private const val READ_TIMEOUT_MS = 120_000
        private const val PROGRESS_REPORT_INTERVAL_BYTES = 1_048_576L // 1 MB
    }

    @Volatile
    private var state: TtsEngineState = TtsEngineState.UNINITIALIZED

    /**
     * Lock for state transitions and synthesis count updates (release, synthesize,
     * clearLoadedModel).
     *
     * ## Lock hierarchy
     *
     * This class uses two independent locks:
     * - [mutex] (coroutine Mutex) — guards lifecycle operations: initialize,
     *   loadModel, prepareForModelDownload. These are suspend functions that may
     *   perform slow I/O (native calls, file access).
     * - [stateLock] (JVM monitor) — guards fast, non-suspend state mutations:
     *   synthesize entry/exit, release, clearLoadedModel.
     *
     * The two locks are intentionally independent. [mutex] is never held while
     * acquiring [stateLock] within the same call path, and vice versa.
     * [loadModel] reads [loadedModelPaths]/[loadedModelIds] under [mutex] only,
     * while [clearLoadedModel] writes them under [stateLock] only. This is safe
     * because:
     * 1. Both sets are [ConcurrentHashMap]-backed, so individual operations are
     *    thread-safe.
     * 2. [loadModel] uses a native probe ([isModelAlreadyLoadedBySpeakerProbe])
     *    as a second check, preventing stale tracking from causing incorrect
     *    skip decisions.
     * 3. [clearLoadedModel] only invalidates tracking — it does not unload the
     *    model from the native synthesizer — so the worst outcome of a race is
     *    a redundant native load, which is idempotent.
     *
     * Native-level thread safety is provided by [g_mutex] (C++ shared_mutex)
     * in voicevox_jni.cpp: lifecycle ops take exclusive locks, synthesis ops
     * take shared locks.
     */
    private val stateLock = Any()

    /** Mutex for lifecycle operations (initialize, loadModel, prepareForModelDownload). */
    private val mutex = Mutex()

    /**
     * Number of synthesis calls currently in flight.
     * Used to derive [TtsEngineState.SYNTHESIZING] without blocking
     * concurrent synthesis — the native VOICEVOX Core synthesizer is
     * internally thread-safe for `const` operations.
     */
    private val activeSynthesisCount = AtomicInteger(0)

    private val loadedModelPaths: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private val loadedModelIds: MutableSet<String> = ConcurrentHashMap.newKeySet()

    private class MissingAssetsException(message: String) : IllegalStateException(message)

    /**
     * Outcome of evaluating [TtsEngineState] at the entry of [initialize].
     *
     * - [ALREADY_READY] — engine is already initialized; [initialize] returns success
     *   without doing any work.
     * - [PROCEED] — start initialization (fresh, error recovery, or soft cancel of an
     *   abandoned in-flight synthesis).
     * - [REJECT] — refuse with `IllegalStateException`; the engine is in a transitional
     *   state that should not be re-entered.
     *
     * Declared at class scope (not inside the [companion object]) so it can be
     * referenced from tests as `VoicevoxEngineImpl.InitializeStartDecision`. Kotlin's
     * companion-member shortcut applies to functions and properties, not to nested
     * classifiers.
     */
    internal enum class InitializeStartDecision { ALREADY_READY, PROCEED, REJECT }

    /**
     * Outcome of evaluating whether the native synthesizer and model cache
     * must be re-primed at the start of [initialize].
     *
     * - [FULL_INIT] — fresh start or recovery from ERROR. Clear the Kotlin
     *   tracking sets, call `nativeInitialize`, and load every VVM file.
     * - [SKIP_NATIVE_INIT] — soft cancel recovery (SYNTHESIZING /
     *   INITIALIZING) where the native side is still initialized and at
     *   least one model is recorded as loaded. Keep the tracking sets,
     *   skip `nativeInitialize`, and only call `nativeLoadModel` for VVM
     *   files whose modelId is not already in [loadedModelIds].
     *
     * Declared at class scope (not inside the [companion object]) so it can
     * be referenced from tests as `VoicevoxEngineImpl.NativeInitializePlan`.
     */
    internal enum class NativeInitializePlan { FULL_INIT, SKIP_NATIVE_INIT }

    /**
     * Optional callback invoked during asset download to report progress.
     * The map follows the same structure as [com.example.comerune.speech.domain.event.SpeechEvents].
     */
    var onDownloadEvent: ((Map<String, Any?>) -> Unit)? = null

    override suspend fun initialize(): Result<Unit> =
        mutex.withLock {
            val previousState: TtsEngineState = when (evaluateInitializeStartState(state)) {
                InitializeStartDecision.ALREADY_READY ->
                    return@withLock Result.success(Unit)
                InitializeStartDecision.REJECT ->
                    return@withLock Result.failure(
                        IllegalStateException(
                            "Cannot initialize from state: $state"
                        )
                    )
                InitializeStartDecision.PROCEED -> {
                    // Issue #970: when recovering from SYNTHESIZING (dispose race) or
                    // INITIALIZING (cancelled prior init), log so post-mortem can
                    // distinguish soft cancel from a clean start.
                    val recovering = state == TtsEngineState.SYNTHESIZING ||
                        state == TtsEngineState.INITIALIZING
                    if (recovering) {
                        Log.i(
                            TAG,
                            "initialize: recovering from $state via soft cancel"
                        )
                    }
                    // Atomic soft-cancel: flip state to INITIALIZING and reset the
                    // synthesis counter under [stateLock]. If we reset the counter
                    // outside the lock, an in-flight synthesize()'s finally block
                    // could decrement after the reset (count → -1) and a subsequent
                    // synthesize() would never observe count == 0, leaving the
                    // engine stuck in SYNTHESIZING (Issue #970 regression).
                    //
                    // Doing the flip under [stateLock] also pairs cleanly with
                    // synthesize()'s entry block (which guards state + count under
                    // the same lock) and its finally block (which checks
                    // state == SYNTHESIZING before restoring READY). A stale
                    // finally that runs after this point will observe
                    // state == INITIALIZING and skip the restore entirely.
                    val prior = synchronized(stateLock) {
                        val priorLocal = state
                        state = TtsEngineState.INITIALIZING
                        activeSynthesisCount.set(0)
                        priorLocal
                    }
                    if (prior != TtsEngineState.INITIALIZING) {
                        Log.i(
                            TAG,
                            "Engine state changed: $prior -> ${TtsEngineState.INITIALIZING} (initialize_started)"
                        )
                    }
                    prior
                }
            }
            // Issue #979: only clear the Kotlin tracking sets when a full
            // native re-init will run. For soft cancel recovery the native
            // synthesizer is still alive and its model cache must stay
            // aligned with our tracking sets, or the subsequent
            // `nativeLoadModel` calls return false ("Failed to load voice
            // model: n0.vvm") because the native cache rejects an already
            // loaded model.
            val initialPlan = evaluateNativeInitializePlan(
                previousState = previousState,
                hasLoadedModels = loadedModelIds.isNotEmpty()
            )
            if (initialPlan == NativeInitializePlan.FULL_INIT) {
                loadedModelPaths.clear()
                loadedModelIds.clear()
            } else {
                Log.i(
                    TAG,
                    "initialize: skipping native re-init (soft cancel recovery), " +
                        "loadedModelIds=${loadedModelIds.size}"
                )
            }

            try {
                withContext(Dispatchers.IO) {
                    val baseDir = File(context.filesDir, VOICEVOX_DIR)
                    val dictDir = File(baseDir, OPEN_JTALK_DICT_DIR_NAME)
                    val modelDir = File(baseDir, VVM_DIR_NAME)

                    ensureLocalAssetsAvailable(dictDir, modelDir)
                    updateEngineState(TtsEngineState.INITIALIZING, "assets_ready")

                    if (initialPlan == NativeInitializePlan.FULL_INIT) {
                        Log.i(TAG, "Calling NativeVoicevoxBridge.nativeInitialize(${dictDir.absolutePath})")
                        val initialized = NativeVoicevoxBridge.nativeInitialize(
                            dictDir.absolutePath
                        )
                        Log.i(TAG, "nativeInitialize returned: $initialized")
                        if (!initialized) {
                            throw RuntimeException(
                                "NativeVoicevoxBridge.nativeInitialize failed"
                            )
                        }
                    } else {
                        Log.i(
                            TAG,
                            "nativeInitialize skipped: already initialized (soft cancel recovery)"
                        )
                    }

                    val vvmFiles = modelDir.listFiles { file ->
                        file.extension == "vvm"
                    }
                    Log.i(TAG, "VVM files found: ${vvmFiles?.map { it.name } ?: "null"}")
                    if (vvmFiles.isNullOrEmpty()) {
                        Log.w(TAG, "No .vvm files found in ${modelDir.absolutePath}")
                    } else {
                        for (vvm in vvmFiles) {
                            val normalizedPath = normalizeModelPath(vvm.absolutePath)
                            val modelId = extractModelId(normalizedPath)
                            // Issue #979: skip VVM files whose modelId is
                            // already tracked as loaded. Mirrors the
                            // idempotent guard in [loadModel] and is required
                            // when the native synthesizer kept its model
                            // cache across a soft cancel recovery — the
                            // second nativeLoadModel call would otherwise
                            // return false.
                            //
                            // Unlike [loadModel] this path does NOT call
                            // [isModelAlreadyLoadedBySpeakerProbe]: this
                            // skip only fires under SKIP_NATIVE_INIT
                            // (FULL_INIT clears [loadedModelIds] before the
                            // loop), which already requires soft cancel +
                            // tracked loaded models — the native cache is
                            // assumed live.
                            //
                            // A stale-tracking scenario (the skip fires but
                            // the native cache is in fact gone) is NOT
                            // caught inside this initialize(): the skip
                            // simply `continue`s and does not throw, so the
                            // surrounding try/catch never fires here. The
                            // mismatch surfaces at the next synthesize()
                            // call, which fails and drives the engine into
                            // ERROR. The subsequent initialize() then sees
                            // previousState=ERROR and falls into FULL_INIT
                            // for clean recovery.
                            if (modelId != null && loadedModelIds.contains(modelId)) {
                                Log.i(
                                    TAG,
                                    "initialize skip: reason=already_loaded_id " +
                                        "modelId=$modelId modelPath=$normalizedPath"
                                )
                                continue
                            }
                            Log.i(
                                TAG,
                                "Loading voice model: $normalizedPath (${vvm.length()} bytes)"
                            )
                            val loaded = NativeVoicevoxBridge.nativeLoadModel(normalizedPath)
                            Log.i(TAG, "nativeLoadModel(${vvm.name}) returned: $loaded")
                            if (!loaded) {
                                throw RuntimeException(
                                    "Failed to load voice model: ${vvm.name}"
                                )
                            }
                            markModelLoaded(normalizedPath, modelId)
                        }
                    }
                }

                updateEngineState(TtsEngineState.READY, "initialize_completed")
                Log.i(TAG, "VOICEVOX engine initialized successfully")
                Result.success(Unit)
            } catch (e: Throwable) {
                updateEngineState(TtsEngineState.ERROR, "initialize_failed")
                loadedModelPaths.clear()
                loadedModelIds.clear()
                Log.e(TAG, "Initialization failed", e)
                val message = when (e) {
                    is MissingAssetsException ->
                        e.message ?: "VOICEVOXの必須データが未準備です。"
                    is IOException ->
                        "VOICEVOX初期化に必要なローカルデータへアクセスできませんでした。"
                    is UnsatisfiedLinkError ->
                        "VOICEVOXネイティブライブラリの読み込みに失敗しました。このデバイスのアーキテクチャはサポートされていない可能性があります。"
                    else ->
                        e.message ?: "Unknown initialization error"
                }
                Result.failure(RuntimeException(message, e))
            }
        }

    override suspend fun prepareForModelDownload(): Result<Unit> =
        mutex.withLock {
            val previousState = state
            runPrepareForModelDownload(
                previousState = previousState,
                updateEngineState = ::updateEngineState
            ) {
                withContext(Dispatchers.IO) {
                    val baseDir = File(context.filesDir, VOICEVOX_DIR)
                    val dictDir = File(baseDir, OPEN_JTALK_DICT_DIR_NAME)
                    ensureDictionaryAvailableForDownload(baseDir, dictDir)
                }
            }
        }

    override suspend fun synthesize(request: SpeechRequest): Result<WavSynthesisResult> {
        // Guard + count increment must be atomic to prevent race with release().
        // No lifecycle mutex needed — concurrent synthesis is safe because
        // VOICEVOX Core's synthesizer accepts `const` pointers and is
        // internally thread-safe. The C++ shared_mutex allows parallel reads.
        synchronized(stateLock) {
            val currentState = state
            if (currentState != TtsEngineState.READY &&
                currentState != TtsEngineState.SYNTHESIZING
            ) {
                return Result.failure(
                    IllegalStateException(
                        "Engine is not ready. Current state: $currentState"
                    )
                )
            }
            activeSynthesisCount.incrementAndGet()
            state = TtsEngineState.SYNTHESIZING
        }

        return try {
            val wavBytes = withContext(Dispatchers.IO) {
                when (request.synthesisMode) {
                    SynthesisMode.AUDIO_QUERY -> synthesizeViaAudioQuery(request)
                    SynthesisMode.ONE_SHOT -> synthesizeViaOneShot(request)
                }
            }

            Result.success(
                WavSynthesisResult(
                    wavBytes = wavBytes,
                    text = request.text,
                    durationEstimateMs = estimateDurationFromWav(wavBytes)
                )
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Synthesis failed", e)
            Result.failure(e)
        } finally {
            synchronized(stateLock) {
                if (activeSynthesisCount.decrementAndGet() == 0) {
                    // Restore READY only when no synthesis is in flight
                    // and release() hasn't been called concurrently.
                    if (state == TtsEngineState.SYNTHESIZING) {
                        state = TtsEngineState.READY
                    }
                }
            }
        }
    }

    /**
     * Synthesize WAV via the AudioQuery path, which allows applying
     * volumeScale, speedScale, pitchScale, intonationScale, and
     * pre/postPhonemeLength parameters at the synthesis level.
     *
     * This prevents audio clipping that occurs with the TTS one-shot API,
     * which ignores these parameters and leaves the volume to be changed in
     * the finished audio.
     *
     * @throws RuntimeException if AudioQuery creation or synthesis fails
     */
    private fun synthesizeViaAudioQuery(request: SpeechRequest): ByteArray {
        val audioQueryJson = NativeVoicevoxBridge.nativeCreateAudioQuery(
            text = request.text,
            speakerId = request.speakerId
        ) ?: throw RuntimeException(
            "AudioQuery creation returned null (text length=${request.text.length})"
        )

        val modifiedJson = applyParametersToAudioQuery(
            audioQueryJson,
            request
        )

        val wav = NativeVoicevoxBridge.nativeSynthesis(
            audioQueryJson = modifiedJson,
            speakerId = request.speakerId
        ) ?: throw RuntimeException(
            "Synthesis from AudioQuery returned null (text length=${request.text.length})"
        )
        // The query already carries the volume up to 1.0; add only the rest.
        return applyVolumeToWav(wav, gainAboveQueryVolume(request.volumeScale))
    }

    /**
     * Synthesize WAV via the TTS one-shot API.
     *
     * This is faster than the AudioQuery path but does **not** support
     * speed/pitch/intonation — those are fixed at the engine's built-in
     * defaults. The volume is applied to the synthesized WAV instead.
     *
     * @throws RuntimeException if TTS synthesis fails
     */
    private fun synthesizeViaOneShot(request: SpeechRequest): ByteArray {
        val wav = NativeVoicevoxBridge.nativeTts(
            text = request.text,
            speakerId = request.speakerId,
            speedScale = request.speedScale,
            pitchScale = request.pitchScale,
            intonationScale = request.intonationScale,
            volumeScale = request.volumeScale,
            prePhonemeLength = request.prePhonemeLength,
            postPhonemeLength = request.postPhonemeLength
        ) ?: throw RuntimeException(
            "TTS one-shot returned null (text length=${request.text.length})"
        )
        // VOICEVOX Core 0.16.2 の TTS one-shot API はパラメータを無視するため、
        // WAV の PCM データに直接 volumeScale を適用する。
        return applyVolumeToWav(wav, request.volumeScale)
    }

    /**
     * Apply [volumeScale] to the PCM samples in a 16-bit WAV byte array.
     *
     * Visible as a companion function for testability.
     */
    private fun applyVolumeToWav(wavBytes: ByteArray, volumeScale: Float): ByteArray =
        Companion.applyVolumeToWav(wavBytes, volumeScale)

    /**
     * Apply speech parameters to an AudioQuery JSON object.
     *
     * The AudioQuery JSON from VOICEVOX contains fields like
     * `speedScale`, `pitchScale`, `intonationScale`, `volumeScale`,
     * `prePhonemeLength`, `postPhonemeLength` at the top level.
     * This method overrides them with the values from [request].
     *
     * @throws org.json.JSONException if [audioQueryJson] is not valid JSON
     */
    private fun applyParametersToAudioQuery(
        audioQueryJson: String,
        request: SpeechRequest
    ): String = Companion.applyParametersToAudioQuery(audioQueryJson, request)

    override suspend fun loadModel(modelPath: String): Result<Unit> =
        mutex.withLock {
            if (state != TtsEngineState.READY) {
                return@withLock Result.failure(
                    IllegalStateException("Cannot load model from state: $state")
                )
            }
            val normalizedPath = normalizeModelPath(modelPath)
            val modelId = extractModelId(normalizedPath)
            val alreadyLoadedByPath = loadedModelPaths.contains(normalizedPath)
            val alreadyLoadedById = modelId != null && loadedModelIds.contains(modelId)
            if (alreadyLoadedByPath || alreadyLoadedById) {
                // Verify that the native synthesizer actually has this model loaded.
                // The tracking sets can become stale (e.g. after deleteModel followed
                // by re-download) so we probe the native engine before skipping.
                // Note: The probe calls nativeCreateAudioQuery which has some overhead,
                // but loadModel is only called on speaker change or after model download
                // so the frequency is low enough to be acceptable.
                val nativeHasModel = isModelAlreadyLoadedBySpeakerProbe(modelId)
                if (nativeHasModel) {
                    val reason = when {
                        alreadyLoadedByPath && alreadyLoadedById -> "already_loaded_path_and_id"
                        alreadyLoadedByPath -> "already_loaded_path"
                        else -> "already_loaded_id"
                    }
                    Log.i(
                        TAG,
                        "loadModel skip: reason=$reason modelId=${modelId ?: "unknown"} modelPath=$normalizedPath"
                    )
                    return@withLock Result.success(Unit)
                }
                // Tracking says loaded but native doesn't have it — clear stale
                // tracking and fall through to actually load the model.
                Log.w(
                    TAG,
                    "loadModel stale tracking detected: modelId=${modelId ?: "unknown"} " +
                        "modelPath=$normalizedPath — clearing and reloading"
                )
                loadedModelPaths.remove(normalizedPath)
                if (modelId != null) {
                    loadedModelIds.remove(modelId)
                }
            }

            try {
                withContext(Dispatchers.IO) {
                    Log.i(TAG, "Loading model: $normalizedPath")
                    val loaded = NativeVoicevoxBridge.nativeLoadModel(normalizedPath)
                    // Re-check state after native call: release() can run
                    // concurrently (it bypasses coroutine mutex) and destroy
                    // the native synthesizer. If that happened, discard the
                    // result to avoid recording stale tracking data.
                    if (state != TtsEngineState.READY) {
                        Log.w(
                            TAG,
                            "loadModel aborted: engine state changed to $state during native call, modelId=${modelId ?: "unknown"}"
                        )
                        throw IllegalStateException(
                            "Engine released during model load (state=$state)"
                        )
                    }
                    if (!loaded) {
                        Log.w(
                            TAG,
                            "loadModel nativeLoadModel returned false: modelId=${modelId ?: "unknown"} modelPath=$normalizedPath"
                        )
                        val recoveredAsAlreadyLoaded =
                            isModelAlreadyLoadedBySpeakerProbe(modelId)
                        if (recoveredAsAlreadyLoaded) {
                            // Re-check: release() may have run during the probe.
                            if (state != TtsEngineState.READY) {
                                throw IllegalStateException(
                                    "Engine released during probe (state=$state)"
                                )
                            }
                            markModelLoaded(normalizedPath, modelId)
                            Log.i(
                                TAG,
                                "loadModel fallback: reason=already_loaded_by_probe modelId=${modelId ?: "unknown"} modelPath=$normalizedPath"
                            )
                            return@withContext
                        }
                        Log.w(
                            TAG,
                            "loadModel fallback: reason=probe_not_loaded modelId=${modelId ?: "unknown"} modelPath=$normalizedPath"
                        )
                        throw RuntimeException("Failed to load model: $normalizedPath")
                    }
                    markModelLoaded(normalizedPath, modelId)
                    Log.i(
                        TAG,
                        "Model loaded successfully: modelId=${modelId ?: "unknown"} path=$normalizedPath"
                    )
                }
                Result.success(Unit)
            } catch (e: Throwable) {
                Log.e(TAG, "loadModel failed", e)
                Result.failure(e)
            }
        }

    override fun isReady(): Boolean =
        state == TtsEngineState.READY || state == TtsEngineState.SYNTHESIZING

    override fun currentState(): TtsEngineState = state

    override fun clearLoadedModel(modelId: String) {
        // Use stateLock to ensure both sets are modified atomically,
        // consistent with release() which also holds stateLock.
        // Safe to call in any engine state — if the engine has been released
        // the sets are already empty so this is a harmless no-op.
        synchronized(stateLock) {
            if (state == TtsEngineState.UNINITIALIZED) {
                if (BuildConfig.DEBUG) {
                    Log.d(
                        TAG,
                        "clearLoadedModel: modelId=$modelId skipped (engine uninitialized)"
                    )
                }
                return
            }
            val removedPath = loadedModelPaths.removeAll { path ->
                extractModelId(path) == modelId
            }
            val removedId = loadedModelIds.remove(modelId)
            Log.i(
                TAG,
                "clearLoadedModel: modelId=$modelId removedPath=$removedPath removedId=$removedId"
            )
        }
    }

    override fun release() {
        // Since release() is non-suspend, we use a @Volatile flag + native-level
        // g_mutex (exclusive lock) for thread safety instead of the coroutine Mutex.
        // Any in-flight synthesis calls will see state == UNINITIALIZED in their
        // finally block and skip the READY restore. The native nativeRelease()
        // acquires an exclusive lock, so it waits for in-flight synthesis to finish.
        val alreadyReleased = synchronized(stateLock) {
            if (state == TtsEngineState.UNINITIALIZED) {
                true
            } else {
                state = TtsEngineState.UNINITIALIZED
                activeSynthesisCount.set(0)
                loadedModelPaths.clear()
                loadedModelIds.clear()
                false
            }
        }
        if (alreadyReleased) {
            Log.i(TAG, "VOICEVOX engine already released, skipping")
            return
        }
        try {
            NativeVoicevoxBridge.nativeRelease()
            Log.i(TAG, "VOICEVOX engine released")
        } catch (e: Throwable) {
            Log.w(TAG, "nativeRelease failed (native library may not have loaded): ${e.message}")
        }
    }

    // ── Asset download ──────────────────────────────────────────────────

    /**
     * Return a version string that combines [ASSET_VERSION] with the app's
     * `versionCode`. This ensures that an APK upgrade (which changes
     * versionCode) invalidates cached assets even when [ASSET_VERSION]
     * itself has not been bumped.
     */
    private fun getEffectiveAssetVersion(): String {
        val versionCode = try {
            val packageInfo =
                context.packageManager.getPackageInfo(context.packageName, 0)
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
                packageInfo.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                packageInfo.versionCode.toLong()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to read versionCode, falling back to 0", e)
            0L
        }
        return "${ASSET_VERSION}_$versionCode"
    }

    /**
     * Ensure required local assets exist for initialization.
     *
     * This method does not perform network downloads; missing assets should be
     * prepared via [prepareForModelDownload].
     */
    private fun ensureLocalAssetsAvailable(dictDir: File, modelDir: File) {
        val hasDict = dictDir.exists() && (dictDir.listFiles()?.isNotEmpty() == true)
        val hasAnyVvm = modelDir.exists() && (modelDir.listFiles()?.any { it.extension == "vvm" } == true)

        Log.i(
            TAG,
            "Local asset readiness: hasDict=$hasDict hasAnyVvm=$hasAnyVvm"
        )

        if (hasDict && hasAnyVvm) {
            return
        }

        val message = buildMissingAssetsMessage(hasDict = hasDict, hasAnyVvm = hasAnyVvm)
            ?: "VOICEVOXの初期化に必要なデータが未準備です。"
        throw MissingAssetsException(message)
    }

    /**
     * Ensure the OpenJTalk dictionary is present for model download flows.
     * Dictionary download is user-triggered and happens only from explicit
     * model download actions.
     */
    private fun ensureDictionaryAvailableForDownload(baseDir: File, dictDir: File) {
        val effectiveVersion = getEffectiveAssetVersion()
        val versionFile = File(baseDir, VERSION_FILE)
        val currentVersion = if (versionFile.exists()) {
            versionFile.readText().trim()
        } else {
            null
        }
        val hasDict = dictDir.exists() && (dictDir.listFiles()?.isNotEmpty() == true)
        val versionMatches = currentVersion == effectiveVersion

        if (hasDict && versionMatches) {
            Log.i(TAG, "Dictionary already prepared (version $effectiveVersion)")
            return
        }

        if (!baseDir.exists() && !baseDir.mkdirs()) {
            throw IOException("Failed to create directory: ${baseDir.absolutePath}")
        }

        if (dictDir.exists()) {
            dictDir.deleteRecursively()
            Log.i(TAG, "Cleared stale dictionary directory: ${dictDir.absolutePath}")
        }

        updateEngineState(
            TtsEngineState.DOWNLOADING,
            "download_dict:$OPEN_JTALK_DICT_DIR_NAME"
        )
        emitDownloadEvent("download_started", OPEN_JTALK_DICT_DIR_NAME)
        downloadAndExtractTarGz(
            url = OPEN_JTALK_DICT_URL,
            expectedSha256 = OPEN_JTALK_DICT_SHA256,
            targetDir = dictDir,
            stripPrefix = OPEN_JTALK_DICT_DIR_NAME,
            displayName = OPEN_JTALK_DICT_DIR_NAME
        )

        versionFile.writeText(effectiveVersion)
        emitDownloadEvent("download_completed", "")
        Log.i(TAG, "Dictionary prepared (version $effectiveVersion)")
    }

    private fun normalizeModelPath(path: String): String = try {
        File(path).canonicalPath
    } catch (_: IOException) {
        File(path).absolutePath
    }

    private fun extractModelId(modelPath: String): String? =
        File(modelPath).nameWithoutExtension
            .takeIf { it.isNotBlank() }

    private fun markModelLoaded(modelPath: String, modelId: String?) {
        loadedModelPaths.add(modelPath)
        if (!modelId.isNullOrBlank()) {
            loadedModelIds.add(modelId)
        }
    }

    // TODO: Replace this probe with a dedicated native API (e.g.
    //  voicevox_synthesizer_is_model_loaded) if VOICEVOX Core adds one in a
    //  future release. The current approach uses nativeCreateAudioQuery as an
    //  indirect check, which is heavier than necessary.
    private fun isModelAlreadyLoadedBySpeakerProbe(modelId: String?): Boolean {
        if (modelId.isNullOrBlank()) {
            return false
        }

        val probeSpeakerId = VoicevoxModelManifest.findByModelId(modelId)
            ?.speakerIds
            ?.firstOrNull()
            ?: return false

        return try {
            val probeQuery = NativeVoicevoxBridge.nativeCreateAudioQuery(
                text = "ロード確認",
                speakerId = probeSpeakerId
            )
            val alreadyLoaded = !probeQuery.isNullOrEmpty()
            Log.i(
                TAG,
                "loadModel probe: modelId=$modelId speakerId=$probeSpeakerId alreadyLoaded=$alreadyLoaded"
            )
            alreadyLoaded
        } catch (e: Throwable) {
            Log.w(
                TAG,
                "loadModel probe failed: modelId=$modelId speakerId=$probeSpeakerId error=${e.message}"
            )
            false
        }
    }

    /**
     * Download a tar.gz archive from [url], extract it to [targetDir],
     * stripping the leading [stripPrefix] directory from entry paths.
     * Extraction only starts after the archive matches [expectedSha256].
     */
    private fun downloadAndExtractTarGz(
        url: String,
        expectedSha256: String,
        targetDir: File,
        stripPrefix: String,
        displayName: String
    ) {
        targetDir.mkdirs()
        val tempFile = File.createTempFile("download_", ".tar.gz", targetDir.parentFile)
        try {
            // Download to temp file
            val connection = openConnection(url)
            try {
                val totalBytes = connection.contentLengthLong
                connection.inputStream.use { input ->
                    tempFile.outputStream().use { output ->
                        copyWithProgress(input, output, totalBytes, displayName)
                    }
                }
                Log.i(TAG, "Downloaded $displayName (${tempFile.length()} bytes)")
            } finally {
                connection.disconnect()
            }

            DownloadedAssetGuard.verifySha256(tempFile, expectedSha256)

            // Extract tar.gz
            updateEngineState(
                TtsEngineState.EXTRACTING,
                "extract:$displayName"
            )
            GZIPInputStream(tempFile.inputStream()).use { gzip ->
                extractTar(gzip, targetDir, stripPrefix)
            }
            Log.i(TAG, "Extracted $displayName to ${targetDir.absolutePath}")
        } finally {
            tempFile.delete()
        }
    }

    /**
     * Open an HTTP connection to [url], following redirects (GitHub releases
     * redirect from the release URL to an S3-backed CDN).
     */
    private fun openConnection(url: String): java.net.HttpURLConnection {
        var currentUrl = url
        var redirectCount = 0
        val maxRedirects = 5

        while (true) {
            val connection = java.net.URL(currentUrl)
                .openConnection() as java.net.HttpURLConnection
            connection.connectTimeout = CONNECT_TIMEOUT_MS
            connection.readTimeout = READ_TIMEOUT_MS
            connection.instanceFollowRedirects = false

            val responseCode = connection.responseCode
            if (responseCode in 300..399) {
                val location = connection.getHeaderField("Location")
                    ?: throw IOException("Redirect without Location header from $currentUrl")
                connection.disconnect()
                redirectCount++
                if (redirectCount > maxRedirects) {
                    throw IOException("Too many redirects (>$maxRedirects) starting from $url")
                }
                currentUrl = location
            } else if (responseCode == java.net.HttpURLConnection.HTTP_OK) {
                return connection
            } else {
                connection.disconnect()
                throw IOException("HTTP $responseCode from $currentUrl")
            }
        }
    }

    /**
     * Copy [input] to [output], emitting download progress events periodically.
     */
    private fun copyWithProgress(
        input: InputStream,
        output: java.io.OutputStream,
        totalBytes: Long,
        displayName: String
    ) {
        val buf = ByteArray(8192)
        var bytesDownloaded = 0L
        var lastReportedAt = 0L

        while (true) {
            val read = input.read(buf)
            if (read < 0) break
            output.write(buf, 0, read)
            bytesDownloaded += read

            if (bytesDownloaded - lastReportedAt >= PROGRESS_REPORT_INTERVAL_BYTES) {
                lastReportedAt = bytesDownloaded
                onDownloadEvent?.invoke(
                    mapOf(
                        "type" to "download_progress",
                        "payload" to mapOf(
                            "bytesDownloaded" to bytesDownloaded,
                            "totalBytes" to totalBytes,
                            "fileName" to displayName
                        )
                    )
                )
            }
        }
    }

    // ── Tar extraction ──────────────────────────────────────────────────

    /**
     * Extract a TAR archive from [inputStream] into [targetDir].
     * Entry paths that start with [stripPrefix]/ have that prefix removed.
     *
     * This is a minimal TAR parser supporting regular files ('0', NUL) and
     * directories ('5'). It handles the standard 512-byte header format
     * used by GNU tar / POSIX ustar.
     */
    private fun extractTar(inputStream: InputStream, targetDir: File, stripPrefix: String) {
        val header = ByteArray(512)
        while (true) {
            val bytesRead = readFully(inputStream, header)
            if (bytesRead < 512) break

            // Two consecutive zero-filled blocks mark end-of-archive
            if (header.all { it == 0.toByte() }) break

            // Parse header fields
            val rawName = parseString(header, 0, 100)
            val sizeStr = parseString(header, 124, 12)
            val size = if (sizeStr.isNotEmpty()) sizeStr.toLong(8) else 0L
            val typeFlag = header[156].toInt().toChar()

            // ustar prefix field (bytes 345-500)
            val ustarPrefix = parseString(header, 345, 155)
            val fullName = if (ustarPrefix.isNotEmpty()) "$ustarPrefix/$rawName" else rawName

            // Strip leading prefix directory
            val relativeName = if (fullName.startsWith("$stripPrefix/")) {
                fullName.removePrefix("$stripPrefix/")
            } else {
                fullName
            }

            if (relativeName.isEmpty() || relativeName == "/") {
                skipBytes(inputStream, roundUpTo512(size))
                continue
            }

            // Security: reject paths that escape the target directory
            val targetFile = File(targetDir, relativeName).canonicalFile
            if (!DownloadedAssetGuard.isWithinDirectory(targetFile, targetDir)) {
                Log.w(TAG, "Skipping tar entry with path traversal: $relativeName")
                skipBytes(inputStream, roundUpTo512(size))
                continue
            }

            when (typeFlag) {
                '5', 'D' -> targetFile.mkdirs()
                '0', '\u0000' -> {
                    targetFile.parentFile?.mkdirs()
                    targetFile.outputStream().use { output ->
                        var remaining = size
                        val copyBuf = ByteArray(8192)
                        while (remaining > 0) {
                            val toRead = minOf(remaining.toInt(), copyBuf.size)
                            val read = inputStream.read(copyBuf, 0, toRead)
                            if (read <= 0) break
                            output.write(copyBuf, 0, read)
                            remaining -= read
                        }
                    }
                    // Skip padding to 512-byte boundary
                    val padding = roundUpTo512(size) - size
                    if (padding > 0) skipBytes(inputStream, padding)
                }
                else -> skipBytes(inputStream, roundUpTo512(size))
            }
        }
    }

    private fun parseString(buffer: ByteArray, offset: Int, length: Int): String =
        String(buffer, offset, length, Charsets.US_ASCII).trim('\u0000', ' ')

    /**
     * Read exactly [buffer].size bytes from [inputStream], returning the actual
     * number of bytes read. Returns less than the buffer size only at EOF.
     */
    private fun readFully(inputStream: InputStream, buffer: ByteArray): Int {
        var offset = 0
        while (offset < buffer.size) {
            val read = inputStream.read(buffer, offset, buffer.size - offset)
            if (read < 0) break
            offset += read
        }
        return offset
    }

    private fun roundUpTo512(size: Long): Long = ((size + 511) / 512) * 512

    private fun skipBytes(inputStream: InputStream, count: Long) {
        var remaining = count
        val buf = ByteArray(8192)
        while (remaining > 0) {
            val toSkip = minOf(remaining.toInt(), buf.size)
            val read = inputStream.read(buf, 0, toSkip)
            if (read <= 0) break
            remaining -= read
        }
    }

    // ── Helpers ─────────────────────────────────────────────────────────

    private fun emitDownloadEvent(type: String, fileName: String) {
        onDownloadEvent?.invoke(
            mapOf("type" to type, "payload" to mapOf("fileName" to fileName))
        )
    }

    private fun updateEngineState(next: TtsEngineState, reason: String) {
        val current = state
        if (current == next) return
        state = next
        Log.i(TAG, "Engine state changed: $current -> $next ($reason)")
    }

    /**
     * Estimate WAV playback duration from the WAV header.
     * Returns null if the header cannot be parsed.
     *
     * WAV format: bytes 24-27 = sample rate (little-endian uint32),
     *             bytes 28-31 = byte rate (little-endian uint32).
     * Duration = (total data size) / byte rate * 1000 ms.
     */
    private fun estimateDurationFromWav(wavBytes: ByteArray): Long? {
        if (wavBytes.size < 44) return null

        val byteRate = ((wavBytes[28].toInt() and 0xFF)) or
                ((wavBytes[29].toInt() and 0xFF) shl 8) or
                ((wavBytes[30].toInt() and 0xFF) shl 16) or
                ((wavBytes[31].toInt() and 0xFF) shl 24)

        if (byteRate <= 0) return null

        // Data size is total minus the 44-byte standard header
        val dataSize = wavBytes.size - 44
        return (dataSize.toLong() * 1000L) / byteRate.toLong()
    }
}
