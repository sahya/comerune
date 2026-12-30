package com.example.comerune.speech.infrastructure.player

import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import com.example.comerune.speech.domain.model.MAX_SPEECH_VOLUME
import com.example.comerune.speech.domain.model.PlayerState
import com.example.comerune.speech.domain.player.AudioFocusGuard
import com.example.comerune.speech.domain.player.TtsSpeakException
import com.example.comerune.speech.domain.player.TtsSpeaker
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume

/**
 * Wraps [android.speech.tts.TextToSpeech] with coroutine-friendly init /
 * speak / release semantics.
 *
 * Blocking native calls are kept off the caller's (typically
 * [Dispatchers.Main.immediate]) dispatcher:
 *   - the [TextToSpeech] constructor (blocks ~100 ms while the system TTS
 *     engine is picked up) is dispatched to [ioDispatcher];
 *   - [TextToSpeech.shutdown] is offloaded to a short-lived daemon thread
 *     from [release] because the caller (`onDetachedFromEngine`) is not a
 *     suspend boundary and must return promptly.
 *
 * [factory] supplies the underlying [TextToSpeechAdapter] so that JVM unit
 * tests can swap in a fake implementation without pulling in Android
 * framework types.
 *
 * @param loudnessBooster makes volumes above 1.0 louder. Without it, or when
 *   it is unavailable on the device, they are spoken at 1.0.
 * @param ioDispatcher dispatcher used for the blocking TTS constructor.
 *   Defaults to [Dispatchers.IO]; override in tests with a deterministic
 *   dispatcher when needed.
 * @param initTimeoutMs upper bound for one engine initialization. Override in
 *   tests to avoid waiting for the default.
 */
internal class AndroidTtsSpeaker(
    private val factory: TextToSpeechFactory,
    private val audioFocusGuard: AudioFocusGuard? = null,
    private val loudnessBooster: SpeechLoudnessBooster? = null,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val initTimeoutMs: Long = DEFAULT_INIT_TIMEOUT_MS,
) : TtsSpeaker {

    companion object {
        private const val TAG = "AndroidTtsSpeaker"
        // Issue #962: previously 60s. The worker now relies on stop() resuming
        // the speak continuation for prompt interruption; the timeout stays as
        // a safety net for cases where neither stop() nor the
        // UtteranceProgressListener delivers a terminal event (e.g. native TTS
        // engine wedges).
        //
        // Issue #965: this default is overridable via [setSpeakTimeoutMs] so
        // slow devices / long utterances can extend the safety net without
        // changing code. The default is preserved to keep PR #963's 15s
        // behaviour for unchanged callers.
        // Visibility intentionally [internal]: CommentSpeechPlugin reads these
        // when parsing the Flutter-side speak-timeout value so the default /
        // floor live in exactly one place. Do not lower visibility further.
        internal const val DEFAULT_SPEAK_TIMEOUT_MS = 15_000L

        // Sanity floor for setSpeakTimeoutMs: a 0ms / negative value would
        // immediately trip withTimeoutOrNull and wedge the queue worker into
        // a tight failure loop. 1s is well below any realistic utterance
        // and still leaves the safety net active.
        internal const val MIN_SPEAK_TIMEOUT_MS = 1_000L

        // Issue #983: every speech start waits for initialize(), and Android
        // does not promise to report the result when the engine process dies
        // while it is being bound. Same length as the speak() safety net.
        private const val DEFAULT_INIT_TIMEOUT_MS = 15_000L
    }

    private var tts: TextToSpeechAdapter? = null

    private val speechAudioAttributesProfile = defaultSpeechAudioAttributesProfile()

    /**
     * Listener registered against [audioFocusGuard] (when present) so
     * losses on the shared session immediately silence the system TTS.
     * Stops on permanent loss; transient losses are also stopped because
     * Android's TextToSpeech does not support a true pause/resume —
     * stopping is the safest user-visible response.
     */
    private val focusListener: AudioFocusGuard.FocusChangeListener =
        AudioFocusGuard.FocusChangeListener { event ->
            when (event) {
                AudioFocusGuard.FocusEvent.LOSS,
                AudioFocusGuard.FocusEvent.LOSS_TRANSIENT,
                AudioFocusGuard.FocusEvent.LOSS_TRANSIENT_CAN_DUCK -> {
                    val current = tts
                    try {
                        current?.stop()
                    } catch (e: Exception) {
                        Log.w(TAG, "engine.stop() during focus loss failed: ${e.message}")
                    }
                    speaking = false
                    state = PlayerState.STOPPED
                    // Issue #964: claim first, then resume. A progress
                    // callback on the native TTS worker thread can be ending
                    // the same utterance right now; whichever of us claims it
                    // is the only one holding a continuation to resume, so
                    // the other simply has nothing to do.
                    claimInFlight()?.resume(
                        Result.failure(TtsSpeakException.FocusLost()),
                    )
                }
                AudioFocusGuard.FocusEvent.GAIN -> {
                    // Re-acquire is requested per-speak(); nothing to do
                    // here because TextToSpeech cannot resume mid-utterance.
                }
            }
        }

    @Volatile
    private var ready = false

    @Volatile
    private var speaking = false

    @Volatile
    private var state = PlayerState.IDLE

    @Volatile
    private var speechRate = 1.0f

    @Volatile
    private var pitch = 1.0f

    @Volatile
    private var volume = 1.0f

    // Issue #965: configurable safety-net timeout. Updated by
    // [setSpeakTimeoutMs] and read by the active [speak] call.
    @Volatile
    private var speakTimeoutMs: Long = DEFAULT_SPEAK_TIMEOUT_MS

    /**
     * The utterance the in-flight [speak] handed to the engine, paired with
     * the continuation that call is suspended on.
     *
     * The two are one object because every path that ends a speak needs
     * both. The [UtteranceProgressListener] callbacks compare `id` first, to
     * ignore stale events from a previously-flushed utterance: with
     * QUEUE_FLUSH the platform may still deliver onDone/onError for the
     * cancelled utterance after a new speak() has installed its own
     * continuation, and resuming on a stale id would wrongly fail/complete
     * the current speak (issue #737). Keeping the id in the same object as
     * the continuation makes it impossible for the two to drift apart.
     */
    private class InFlightUtterance(
        val utteranceId: String,
        val continuation: CancellableContinuation<Result<Unit>>,
    )

    // Issue #964: "resume exactly once" is a property of this reference, not
    // something each terminal path checks for itself. stop(), the focus-loss
    // listener, the progress callbacks, the timeout and the cancellation
    // handler all end a speak, and several can run concurrently on different
    // threads (the native TTS worker delivers callbacks off the caller's
    // dispatcher). None of them reads-then-clears; each *claims* via
    // [claimInFlight], which hands the continuation to exactly one caller and
    // gives every other caller null.
    //
    // Two @Volatile fields could not provide that. Volatility makes each
    // field's writes visible, but the read-check-resume sequence across them
    // is not atomic, so two threads could both observe an active continuation
    // and both call resume() — which kotlinx.coroutines answers by throwing
    // IllegalStateException("Already resumed") out of whichever thread lost.
    private val inFlight = AtomicReference<InFlightUtterance?>(null)

    /**
     * Detaches whatever utterance is in flight and returns its continuation,
     * or `null` when there is none — including when another terminal path
     * claimed it first.
     *
     * Used by the caller-driven paths ([stop], the focus-loss listener,
     * [release]), which end the current utterance whatever its id.
     */
    private fun claimInFlight(): CancellableContinuation<Result<Unit>>? =
        inFlight.getAndSet(null)?.continuation

    /**
     * Detaches the in-flight utterance only if it is still [utteranceId],
     * returning its continuation.
     *
     * `null` covers both ways an event can fail to own the current speak: a
     * stale callback for an utterance already flushed (issue #737), and a
     * callback that lost the claim to another terminal path. Callers treat
     * them the same — resume nothing, and leave [speaking] / [state] to
     * whoever did claim it.
     */
    private fun claimInFlight(
        utteranceId: String?,
    ): CancellableContinuation<Result<Unit>>? {
        while (true) {
            val current = inFlight.get() ?: return null
            if (current.utteranceId != utteranceId) return null
            // Re-check under CAS: a concurrent claim between the read above
            // and here must win outright rather than let us return a
            // continuation someone else is already resuming.
            if (inFlight.compareAndSet(current, null)) return current.continuation
        }
    }

    /**
     * Whether [utteranceId] is the utterance currently in flight, without
     * detaching it. For progress callbacks that report on an utterance
     * without ending it (`onStart`).
     */
    private fun isInFlight(utteranceId: String?): Boolean =
        utteranceId != null && inFlight.get()?.utteranceId == utteranceId

    // Registered last: the listener body reads [tts] and claims [inFlight],
    // so it must not be reachable from the shared guard until those fields
    // are initialized. A focus change can arrive on another thread as soon
    // as addListener returns.
    init {
        audioFocusGuard?.addListener(focusListener)
    }

    // Signals to an in-flight initialize() that the caller has released the
    // speaker and any freshly-constructed TextToSpeech must be shut down
    // instead of reported as ready. release() is not suspend, so it cannot
    // take `initMutex`; this flag closes the initialize()/release() race
    // without requiring release() to block.
    @Volatile
    private var released = false

    // Serializes initialize() so concurrent callers (e.g. eager VOICEVOX init +
    // availability check from the settings screen) do not spawn multiple
    // TextToSpeech instances and leak the first one.
    private val initMutex = Mutex()

    override suspend fun initialize(): Result<Unit> = initMutex.withLock {
        // Clear the released flag so a release()-then-initialize() sequence
        // can succeed. We only observe `released` inside this mutex or the
        // single-threaded TTS init callback, so the reset does not race with
        // a concurrent release() that raced our lock acquisition — such a
        // release() simply sets the flag back to true before we touch TTS.
        released = false
        if (ready) {
            if (isEngineConnected()) return@withLock Result.success(Unit)
            Log.w(TAG, "TTS engine connection was lost; rebinding")
            detachLostEngine()
        }
        withTimeoutOrNull(initTimeoutMs) { doInitialize() } ?: run {
            state = PlayerState.ERROR
            Log.w(TAG, "TTS init timed out after ${initTimeoutMs}ms")
            Result.failure(IllegalStateException("TTS init timed out"))
        }
    }

    /**
     * Asks the engine itself whether it can still speak Japanese (issue #983).
     *
     * After the engine service goes away (engine app updated, crashed or
     * disabled) a [TextToSpeech] instance cannot be relied on to rebind by
     * itself: its calls fail with "not bound to TTS engine" while [ready]
     * stays true.
     *
     * Asking is deliberate, instead of remembering that a speak() failed:
     * speak() also fails for a single rejected text, a synthesis error or a
     * timeout, and rebinding for those would cut off a working engine. This
     * query answers LANG_NOT_SUPPORTED when unbound, and unlike stop() it
     * does not interrupt an utterance. [ready] already required Japanese, so
     * the answer cannot be negative while the engine is usable.
     */
    private suspend fun isEngineConnected(): Boolean = withContext(ioDispatcher) {
        try {
            val result = tts?.isLanguageAvailable(Locale.JAPANESE)
            result != null && result >= TextToSpeech.LANG_AVAILABLE
        } catch (e: Exception) {
            Log.w(TAG, "TTS engine connection check failed: ${e.message}")
            false
        }
    }

    // The lost engine will never report on the utterance it was given, so
    // end that speak() now instead of leaving it to the safety timeout.
    private fun detachLostEngine() {
        ready = false
        speaking = false
        state = PlayerState.ERROR
        claimInFlight()?.resume(
            Result.failure(
                TtsSpeakException.EngineError("TTS engine connection was lost"),
            ),
        )
    }

    // The `TextToSpeech` constructor and any companion shutdown of the
    // previous engine can block the caller for ~100 ms on Android. Run the
    // initialization bootstrap on [ioDispatcher] so the plugin's
    // `Dispatchers.Main.immediate` scope stays responsive during app start
    // and settings-screen availability checks.
    private suspend fun doInitialize(): Result<Unit> = withContext(ioDispatcher) {
        suspendCancellableCoroutine { cont ->
            // Defensively shutdown any lingering TextToSpeech from a previous
            // failed init; otherwise we leak the native instance when a caller
            // retries (e.g. the settings screen re-invoking the availability
            // check after voice data is installed).
            tts?.let { previous ->
                try {
                    previous.shutdown()
                } catch (e: Exception) {
                    Log.w(TAG, "Error shutting down previous TTS: ${e.message}")
                }
                tts = null
            }
            val abandoned = AtomicBoolean(false)
            lateinit var newEngine: TextToSpeechAdapter
            newEngine = factory.create { status ->
                // An engine shut down before it was bound can still connect
                // and report later. By then [tts] may hold its replacement,
                // which this result says nothing about.
                if (abandoned.get()) {
                    shutdownAbandonedEngine(newEngine)
                    return@create
                }
                // If release() fired while the native TTS was initializing,
                // drop the fresh instance instead of leaking it. Without this
                // check, the engine silently becomes ready-to-go even though
                // the caller has already asked us to release.
                if (released) {
                    abortInitDueToRelease(newEngine, cont)
                    return@create
                }
                val currentEngine = tts
                if (currentEngine == null) {
                    // Also reached when no engine can be bound at all: the
                    // constructor then reports ERROR before it returns.
                    Log.w(TAG, "TTS init ended without an engine, status=$status")
                    if (cont.isActive) {
                        cont.resume(
                            Result.failure(
                                IllegalStateException("TTS engine was released during init")
                            )
                        )
                    }
                    return@create
                }
                if (status == TextToSpeech.SUCCESS) {
                    val result = currentEngine.setLanguage(Locale.JAPANESE)
                    if (result == TextToSpeech.LANG_MISSING_DATA ||
                        result == TextToSpeech.LANG_NOT_SUPPORTED
                    ) {
                        Log.w(TAG, "Japanese not available, status=$result")
                        ready = false
                        if (cont.isActive) {
                            cont.resume(
                                Result.failure(
                                    IllegalStateException("Japanese TTS not available")
                                )
                            )
                        }
                        return@create
                    }
                    currentEngine.setSpeechRate(speechRate)
                    currentEngine.setPitch(pitch)
                    // Apply the same focus profile (USAGE_ASSISTANT / SPEECH)
                    // we use for the WAV pipeline. Without this, the
                    // platform may treat system TTS output as
                    // USAGE_UNKNOWN and silence it during DND or
                    // battery-saver focus restrictions (#736).
                    val attributesResult =
                        currentEngine.setSpeechAudioAttributes(speechAudioAttributesProfile)
                    if (attributesResult != TextToSpeech.SUCCESS) {
                        Log.w(
                            TAG,
                            "setAudioAttributes failed (result=$attributesResult). " +
                                "Continuing with engine defaults; voice may be ducked or routed " +
                                "to an unexpected stream on this device.",
                        )
                    }
                    currentEngine.setOnUtteranceProgressListener(
                        object : UtteranceProgressListener() {
                            // Every callback keys off the in-flight utterance
                            // first. With QUEUE_FLUSH, a freshly-cancelled
                            // utterance can still emit onStart/onDone/onError
                            // after speak() has moved on to a new id; acting
                            // on a stale event would corrupt the current
                            // speak's result. See issue #737.
                            //
                            // The terminal callbacks below claim the
                            // utterance rather than test-then-clear it, so
                            // exactly one of them (or stop() / focus loss /
                            // the timeout) ever resumes a given speak —
                            // issue #964.
                            override fun onStart(id: String?) {
                                if (!isInFlight(id)) return
                                speaking = true
                                state = PlayerState.PLAYING
                            }

                            override fun onDone(id: String?) {
                                val cont = claimInFlight(id) ?: return
                                speaking = false
                                state = PlayerState.IDLE
                                cont.resume(Result.success(Unit))
                            }

                            // Override required by UtteranceProgressListener stub even though
                            // the single-arg form is deprecated since API 21 (two-arg form below).
                            // Kotlin 2.3 surfaces OVERRIDE_DEPRECATION despite @Deprecated.
                            @Deprecated("Deprecated in API")
                            @Suppress("OVERRIDE_DEPRECATION")
                            override fun onError(id: String?) {
                                val cont = claimInFlight(id) ?: return
                                speaking = false
                                state = PlayerState.ERROR
                                cont.resume(
                                    Result.failure(
                                        TtsSpeakException.EngineError(
                                            "TTS error for $id"
                                        )
                                    )
                                )
                            }

                            override fun onError(id: String?, errorCode: Int) {
                                val cont = claimInFlight(id) ?: return
                                speaking = false
                                state = PlayerState.ERROR
                                cont.resume(
                                    Result.failure(
                                        TtsSpeakException.EngineError(
                                            "TTS error code=$errorCode for $id"
                                        )
                                    )
                                )
                            }

                            // Issue #962: TextToSpeech.stop() can deliver
                            // onStop on API 23+. Resume the in-flight speak()
                            // with a failure so the queue worker advances
                            // immediately. AndroidTtsSpeaker.stop() also
                            // resumes synchronously for the same reason, so
                            // this callback is belt-and-suspenders: whichever
                            // path claims the utterance first decides the
                            // result.
                            override fun onStop(id: String?, interrupted: Boolean) {
                                val cont = claimInFlight(id) ?: return
                                speaking = false
                                state = PlayerState.STOPPED
                                // Issue #966: a platform-delivered onStop
                                // reflects a caller-driven stop
                                // (TextToSpeech.stop() was invoked by us in
                                // [stop] / invokeOnCancellation, or by an
                                // external component on API 23+). Surfacing
                                // it as the same [TtsSpeakException.UserStopped]
                                // as the synchronous stop() path lets the
                                // controller skip the `speech_failed` emit so
                                // the UI does not flip to ERROR.
                                cont.resume(
                                    Result.failure(
                                        TtsSpeakException.UserStopped(),
                                    ),
                                )
                            }
                        }
                    )
                    // Only after the listener is set: when reconnecting, the
                    // queue worker is running and speaks as soon as this is
                    // true, and it must not miss the completion callback.
                    state = PlayerState.IDLE
                    ready = true
                    Log.i(TAG, "Initialized successfully")
                    if (cont.isActive) {
                        cont.resume(Result.success(Unit))
                    }
                } else {
                    Log.e(TAG, "Initialization failed, status=$status")
                    ready = false
                    state = PlayerState.ERROR
                    if (cont.isActive) {
                        cont.resume(
                            Result.failure(
                                IllegalStateException("TTS init failed: $status")
                            )
                        )
                    }
                }
            }
            tts = newEngine

            // Close the window between `tts = newEngine` and the init
            // callback firing: if release() ran during the TextToSpeech
            // constructor or this stash, the callback may still claim the
            // engine is ready. Shut it down here so no live native instance
            // outlives release().
            if (released) {
                abortInitDueToRelease(newEngine, cont)
                return@suspendCancellableCoroutine
            }

            cont.invokeOnCancellation {
                abandoned.set(true)
                shutdownAbandonedEngine(newEngine)
                tts = null
                ready = false
            }
        }
    }

    // Must not throw: it also runs inside a cancellation handler, where an
    // exception would crash the app.
    private fun shutdownAbandonedEngine(abandonedEngine: TextToSpeechAdapter) {
        try {
            abandonedEngine.shutdown()
        } catch (e: Exception) {
            Log.w(TAG, "Error shutting down abandoned TTS: ${e.message}")
        }
    }

    // Shared cleanup for the two doInitialize() spots where a concurrent
    // release() can invalidate the freshly-constructed TextToSpeech: both
    // call sites must shutdown newEngine, clear `tts` only if it still
    // points to newEngine, and fail the init continuation with the same
    // message. Extracting this avoids two copies of the cleanup drifting
    // apart over time (noted by the Round 1 "保守性仙人" review).
    private fun abortInitDueToRelease(
        newEngine: TextToSpeechAdapter,
        cont: CancellableContinuation<Result<Unit>>,
    ) {
        try {
            newEngine.shutdown()
        } catch (e: Exception) {
            Log.w(TAG, "Error shutting down TTS during release race: ${e.message}")
        }
        if (tts === newEngine) {
            tts = null
        }
        ready = false
        if (cont.isActive) {
            cont.resume(
                Result.failure(
                    IllegalStateException("TTS engine released during init")
                )
            )
        }
    }

    private val engine: TextToSpeechAdapter?
        get() = tts

    override suspend fun speak(text: String, utteranceId: String): Result<Unit> {
        val engine = this.engine
        if (engine == null || !ready) {
            return Result.failure(IllegalStateException("TTS not initialized"))
        }

        // Acquire shared audio focus before handing the text to the system
        // TTS engine. Without this, Android's focus policy can silence the
        // engine in DND / battery-saver / focus-loss scenarios with no
        // error surfaced (#736). Failures here propagate to the caller so
        // the queue can move on instead of waiting for an utterance that
        // will never come.
        val guard = audioFocusGuard
        if (guard != null) {
            val focusResult = guard.acquire()
            if (focusResult.isFailure) {
                return Result.failure(
                    focusResult.exceptionOrNull()
                        ?: IllegalStateException("Audio focus request denied"),
                )
            }
        }

        // The platform accepts at most 1.0; the booster adds the rest.
        val requestedVolume = volume
        val boostedSessionId = loudnessBooster?.sessionFor(requestedVolume)

        // Snapshot the configurable timeout so a concurrent
        // setSpeakTimeoutMs() does not change the value mid-suspend.
        val timeoutMs = speakTimeoutMs
        val result = withTimeoutOrNull(timeoutMs) {
            suspendCancellableCoroutine { cont ->
                // Publish the utteranceId/continuation pair before handing
                // the text to the engine: the progress callbacks key off it,
                // and the platform can report on the utterance as soon as
                // speak() returns (issue #737).
                //
                // This is the one place that writes [inFlight] without
                // claiming, because an installer has nothing to claim from.
                // It therefore assumes speak() is not called concurrently:
                // overlapping calls would orphan the earlier continuation,
                // leaving that speak() to its safety timeout. The queue
                // worker guarantees this — SpeechControllerImpl runs
                // processItem() (and so speak()) under `processingMutex` —
                // so keep any new caller on that same serialized path.
                //
                // Observed rather than assumed: if the assumption ever
                // breaks, the symptom is one utterance stalling for the
                // whole timeout, which is hard to trace back here from a
                // bug report. Log it instead of throwing, so a stray
                // overlapping call degrades to a slow utterance rather than
                // taking down the queue worker.
                val displaced = inFlight.getAndSet(InFlightUtterance(utteranceId, cont))
                if (displaced != null) {
                    Log.w(
                        TAG,
                        "speak($utteranceId) displaced in-flight " +
                            "${displaced.utteranceId}; that call now waits " +
                            "for its safety timeout",
                    )
                }

                val speakResult = engine.speak(
                    text = text,
                    queueMode = TextToSpeech.QUEUE_FLUSH,
                    volume = requestedVolume.coerceAtMost(1.0f),
                    audioSessionId = boostedSessionId,
                    utteranceId = utteranceId,
                )
                if (speakResult != TextToSpeech.SUCCESS) {
                    val pending = claimInFlight(utteranceId)
                    speaking = false
                    state = PlayerState.ERROR
                    pending?.resume(
                        Result.failure(
                            TtsSpeakException.EngineError(
                                "TTS speak() returned error: $speakResult"
                            )
                        )
                    )
                }

                cont.invokeOnCancellation {
                    // Claim by id: a cancellation delivered after a later
                    // speak() installed its own utterance must not detach
                    // that one and leave it waiting on the safety timeout.
                    claimInFlight(utteranceId)
                    // Issue #965: mirror the defensive try/catch around
                    // engine.stop() used by stop() / release() / focusListener /
                    // the timeout cleanup below. A native exception on the
                    // cancel path would otherwise leak out of the cancellation
                    // handler and leave [speaking] / [state] inconsistent.
                    try {
                        engine.stop()
                    } catch (e: Exception) {
                        Log.w(TAG, "engine.stop() during cancel cleanup failed: ${e.message}")
                    }
                    speaking = false
                    state = PlayerState.STOPPED
                }
            }
        }

        // Release focus with a grace window so back-to-back utterances
        // do not duck/unduck the rest of the system between every comment.
        guard?.scheduleRelease()

        if (result == null) {
            claimInFlight(utteranceId)
            // Issue #965: wrap engine.stop() so a native exception during
            // timeout cleanup cannot leak past the cleanup block and leave
            // [speaking] / [state] inconsistent. Mirrors the defensive
            // try/catch already in stop() / release() / focusListener.
            try {
                engine.stop()
            } catch (e: Exception) {
                Log.w(TAG, "engine.stop() during timeout cleanup failed: ${e.message}")
            }
            speaking = false
            state = PlayerState.ERROR
            Log.w(TAG, "speak() timed out after ${timeoutMs}ms for $utteranceId")
            return Result.failure(TtsSpeakException.Timeout(timeoutMs))
        }

        return result
    }

    override suspend fun stop(): Result<Unit> {
        // Issue #962: take the in-flight continuation here and resume it
        // below, so the queue worker leaves speak() immediately. Previously
        // this path discarded the continuation and only called engine.stop();
        // the listener's id check then dropped the resulting onStop/onDone
        // too, and the worker sat in suspendCancellableCoroutine until the
        // 60s safety timeout fired.
        val pending = claimInFlight()
        try {
            engine?.stop()
        } catch (e: Exception) {
            Log.w(TAG, "engine.stop() failed: ${e.message}")
        }
        speaking = false
        state = PlayerState.STOPPED
        // Issue #964: the claim above is what makes this resume safe. A
        // listener callback (onDone/onError/onStop) on the native TTS worker
        // thread can be ending the same utterance concurrently, but only one
        // of us gets the continuation back — the other gets null. Whoever
        // claims it decides the result the caller sees (success on onDone,
        // failure on onError/onStop, UserStopped here), and stop() stays
        // unconditional and idempotent either way.
        //
        // Regression test:
        //   AndroidTtsSpeakerTest.`concurrent stop and onDone do not
        //   double-resume the speak continuation`.
        pending?.resume(
            Result.failure(TtsSpeakException.UserStopped()),
        )
        return Result.success(Unit)
    }

    override fun isReady(): Boolean = ready

    override fun isSpeaking(): Boolean = speaking

    override fun currentState(): PlayerState = state

    override fun setSpeechRate(rate: Float) {
        speechRate = rate.coerceIn(0.1f, 4.0f)
        engine?.setSpeechRate(speechRate)
    }

    override fun setPitch(pitch: Float) {
        this.pitch = pitch.coerceIn(0.1f, 4.0f)
        engine?.setPitch(this.pitch)
    }

    override fun setVolume(volume: Float) {
        this.volume = volume.coerceIn(0.0f, MAX_SPEECH_VOLUME)
    }

    override fun setSpeakTimeoutMs(timeoutMs: Long) {
        // Clamp to a safe floor — a 0ms / negative value would immediately
        // trip withTimeoutOrNull and wedge the worker into a failure loop.
        this.speakTimeoutMs = timeoutMs.coerceAtLeast(MIN_SPEAK_TIMEOUT_MS)
    }

    override fun release() {
        // Set `released` first so that any initialize() coroutine still
        // racing with us observes the flag before it finishes wiring up a
        // fresh TextToSpeech instance. The follow-up shutdown of the
        // currently-stashed engine is a best-effort: initialize() also
        // checks `released` after storing newEngine and will clean up the
        // instance we could not see yet.
        released = true
        // Detach without resuming, as before: the engine is going away, so
        // an in-flight speak() is left to its safety timeout.
        claimInFlight()
        ready = false
        speaking = false
        state = PlayerState.IDLE
        val engineToShutdown = tts
        tts = null
        // Unsubscribe from the shared guard so it does not retain this
        // torn-down speaker. We deliberately do NOT call guard.release()
        // because the guard is shared with the WAV players and their
        // playback may still need the focus token. Their release path
        // (or a scheduleRelease() that fires after them) will abandon
        // focus when no consumer is left.
        audioFocusGuard?.removeListener(focusListener)
        // stop() is non-blocking per Android docs, keep it on the caller's
        // thread so any in-flight utterance is cancelled immediately.
        try {
            engineToShutdown?.stop()
        } catch (e: Exception) {
            Log.w(TAG, "Error during stop(): ${e.message}")
        }
        loudnessBooster?.release()
        // shutdown() can block for ~100 ms while the native TTS service
        // unbinds. release() is called from onDetachedFromEngine which is
        // synchronous, so we offload the blocking part to a short-lived
        // daemon thread — fire-and-forget is safe because no one observes
        // completion (the speaker is already marked not-ready above).
        if (engineToShutdown != null) {
            Thread {
                try {
                    engineToShutdown.shutdown()
                } catch (e: Exception) {
                    Log.w(TAG, "Error during background shutdown(): ${e.message}")
                }
            }.apply {
                name = "AndroidTtsSpeaker-shutdown"
                isDaemon = true
                start()
            }
        }
    }
}
