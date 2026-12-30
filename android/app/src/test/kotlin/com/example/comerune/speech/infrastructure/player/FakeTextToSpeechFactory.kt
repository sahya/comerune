package com.example.comerune.speech.infrastructure.player

import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * Test seam that lets unit tests observe how [AndroidTtsSpeaker] drives the
 * [TextToSpeechFactory] / [TextToSpeechAdapter] pair without pulling in the
 * Android framework. Each [create] call records the engine it produced so
 * tests can assert on init / shutdown ordering.
 *
 * The fake fires the init callback **asynchronously** via
 * [completePendingInit] / [completeAllPendingInits] so tests can interleave
 * actions between `factory.create(...)` and the init completion — matching
 * how the real `TextToSpeech` constructor defers its callback.
 */
internal class FakeTextToSpeechFactory(
    private val defaultLanguageResult: Int = TextToSpeech.LANG_AVAILABLE,
) : TextToSpeechFactory {

    val createdEngines: MutableList<FakeTextToSpeechAdapter> = CopyOnWriteArrayList()

    val createCount: Int get() = createdEngines.size

    /**
     * When true, [create] reports [TextToSpeech.ERROR] before it returns, as
     * the real constructor does when no TTS engine can be bound (issue #983).
     */
    @Volatile
    var failInitSynchronously: Boolean = false

    /**
     * Engines whose init callback has not yet fired. Tests call
     * [completePendingInit] to drive them to SUCCESS (or other status).
     */
    private val pending: MutableList<PendingInit> = CopyOnWriteArrayList()

    private data class PendingInit(
        val engine: FakeTextToSpeechAdapter,
        val onInit: (Int) -> Unit,
    )

    override fun create(onInit: (Int) -> Unit): TextToSpeechAdapter {
        val engine = FakeTextToSpeechAdapter(defaultLanguageResult = defaultLanguageResult)
        createdEngines.add(engine)
        if (failInitSynchronously) {
            onInit(TextToSpeech.ERROR)
            return engine
        }
        pending.add(PendingInit(engine, onInit))
        return engine
    }

    /**
     * Fires the init callback for the oldest still-pending engine.
     * Returns the engine whose init was completed, or `null` if none is
     * pending.
     */
    fun completePendingInit(status: Int = TextToSpeech.SUCCESS): FakeTextToSpeechAdapter? {
        if (pending.isEmpty()) return null
        val next = pending.removeAt(0)
        next.onInit(status)
        return next.engine
    }

    /** Fires init callbacks for every engine created so far. */
    fun completeAllPendingInits(status: Int = TextToSpeech.SUCCESS) {
        while (completePendingInit(status) != null) {
            // loop
        }
    }

    fun hasPendingInit(): Boolean = pending.isNotEmpty()
}

/**
 * Records every call the production code makes against the adapter so
 * tests can assert the exact sequence (setLanguage → setSpeechRate →
 * setPitch → setOnUtteranceProgressListener → …) as well as shutdown().
 */
internal class FakeTextToSpeechAdapter(
    private val defaultLanguageResult: Int = TextToSpeech.LANG_AVAILABLE,
) : TextToSpeechAdapter {

    private val shutdownCounter = AtomicInteger(0)
    private val stopCounter = AtomicInteger(0)
    private val setLanguageCalls: MutableList<Locale> = CopyOnWriteArrayList()
    private val setSpeechRateCalls: MutableList<Float> = CopyOnWriteArrayList()
    private val setPitchCalls: MutableList<Float> = CopyOnWriteArrayList()
    private val setAudioAttributesCalls: MutableList<SpeechAudioAttributesProfile> =
        CopyOnWriteArrayList()
    private val speakCalls: MutableList<SpeakInvocation> = CopyOnWriteArrayList()
    private val progressListeners: MutableList<UtteranceProgressListener> = CopyOnWriteArrayList()

    data class SpeakInvocation(
        val text: String,
        val queueMode: Int,
        val utteranceId: String,
        val volume: Float,
        val audioSessionId: Int?,
    )

    @Volatile
    private var pendingLanguageResult: Int = defaultLanguageResult

    /** Override to simulate a failing [setSpeechAudioAttributes] call. */
    @Volatile
    var audioAttributesResult: Int = TextToSpeech.SUCCESS

    /**
     * When true, [stop] throws a RuntimeException so tests can verify
     * AndroidTtsSpeaker.stop() swallows native engine exceptions and still
     * resumes the pending continuation (issue #962 round 1 review hardening).
     */
    @Volatile
    var throwOnStop: Boolean = false

    /**
     * Whether the engine service is bound. When false, calls fail the way
     * the platform fails them after losing the service at runtime ("not
     * bound to TTS engine", issue #983).
     */
    @Volatile
    var connected: Boolean = true

    /** Overrides what [speak] returns while [connected]. */
    @Volatile
    var speakResult: Int = TextToSpeech.SUCCESS

    /** Runs when the progress listener is registered (issue #983). */
    var onProgressListenerSet: () -> Unit = {}

    val shutdownCount: Int get() = shutdownCounter.get()

    val stopCount: Int get() = stopCounter.get()

    val languages: List<Locale> get() = setLanguageCalls.toList()

    val speechRates: List<Float> get() = setSpeechRateCalls.toList()

    val pitches: List<Float> get() = setPitchCalls.toList()

    val audioAttributesCalls: List<SpeechAudioAttributesProfile>
        get() = setAudioAttributesCalls.toList()

    val speakInvocations: List<SpeakInvocation>
        get() = speakCalls.toList()

    val registeredProgressListeners: List<UtteranceProgressListener>
        get() = progressListeners.toList()

    /** utteranceIds passed to [speak], in call order. */
    val speakUtteranceIds: List<String>
        get() = speakCalls.map { it.utteranceId }

    /** Overrides the value [setLanguage] returns on the next invocation. */
    fun setLanguageResultOverride(result: Int) {
        pendingLanguageResult = result
    }

    override fun setLanguage(locale: Locale): Int {
        setLanguageCalls.add(locale)
        return pendingLanguageResult
    }

    override fun isLanguageAvailable(locale: Locale): Int =
        if (connected) defaultLanguageResult else TextToSpeech.LANG_NOT_SUPPORTED

    override fun setSpeechRate(rate: Float): Int {
        setSpeechRateCalls.add(rate)
        return TextToSpeech.SUCCESS
    }

    override fun setPitch(pitch: Float): Int {
        setPitchCalls.add(pitch)
        return TextToSpeech.SUCCESS
    }

    override fun setSpeechAudioAttributes(profile: SpeechAudioAttributesProfile): Int {
        setAudioAttributesCalls.add(profile)
        return audioAttributesResult
    }

    override fun speak(
        text: String,
        queueMode: Int,
        volume: Float,
        audioSessionId: Int?,
        utteranceId: String,
    ): Int {
        speakCalls.add(SpeakInvocation(text, queueMode, utteranceId, volume, audioSessionId))
        return if (connected) speakResult else TextToSpeech.ERROR
    }

    override fun stop(): Int {
        stopCounter.incrementAndGet()
        if (throwOnStop) {
            throw RuntimeException("simulated native TTS stop() failure")
        }
        return TextToSpeech.SUCCESS
    }

    override fun shutdown() {
        shutdownCounter.incrementAndGet()
    }

    override fun setOnUtteranceProgressListener(listener: UtteranceProgressListener): Int {
        progressListeners.add(listener)
        onProgressListenerSet()
        return TextToSpeech.SUCCESS
    }
}
