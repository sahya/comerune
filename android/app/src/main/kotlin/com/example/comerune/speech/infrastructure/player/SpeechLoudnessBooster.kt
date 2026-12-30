package com.example.comerune.speech.infrastructure.player

import android.media.AudioManager
import android.media.audiofx.AudioEffect
import android.media.audiofx.LoudnessEnhancer
import android.util.Log
import kotlin.math.log10
import kotlin.math.roundToInt

/**
 * Makes system TTS louder than the platform's own maximum volume (1.0).
 * Swapped with a fake in JVM unit tests.
 */
internal interface SpeechLoudnessBooster {
    /**
     * Returns the audio session to speak in so that the output is amplified to
     * [volume], or `null` to speak without amplification: [volume] is 1.0 or
     * less, or the device cannot amplify. Never throws.
     */
    fun sessionFor(volume: Float): Int?

    /** Frees the effect. [sessionFor] may be called again afterwards. */
    fun release()
}

/**
 * Attaches a [LoudnessEnhancer] to an audio session of its own, so only speech
 * played in that session is amplified. The effect compresses peaks instead of
 * cutting them off.
 */
internal class LoudnessEnhancerBooster(
    private val audioManager: AudioManager,
) : SpeechLoudnessBooster {
    private companion object {
        const val TAG = "LoudnessEnhancerBooster"
    }

    private class Boost(val sessionId: Int, val enhancer: LoudnessEnhancer)

    private var boost: Boost? = null

    @Synchronized
    override fun sessionFor(volume: Float): Int? {
        if (volume <= 1f) {
            release()
            return null
        }
        return try {
            val current = boost ?: create().also { boost = it }
            current.enhancer.setTargetGain(volumeToGainMillibels(volume))
            val result = current.enhancer.setEnabled(true)
            check(result == AudioEffect.SUCCESS) { "setEnabled failed: $result" }
            current.sessionId
        } catch (e: RuntimeException) {
            // Some devices have no such effect. Speaking at 1.0 is better than
            // not speaking. The next utterance tries again.
            Log.w(TAG, "Cannot amplify speech; using the normal volume: ${e.message}")
            release()
            null
        }
    }

    @Synchronized
    override fun release() {
        boost?.enhancer?.release()
        boost = null
    }

    private fun create(): Boost {
        val sessionId = audioManager.generateAudioSessionId()
        check(sessionId != AudioManager.ERROR) { "no audio session available" }
        return Boost(sessionId, LoudnessEnhancer(sessionId))
    }
}

/** Converts an amplitude multiplier to millibels (100 mB = 1 dB). */
internal fun volumeToGainMillibels(volume: Float): Int = (2000 * log10(volume)).roundToInt()
