package com.example.comerune.speech.domain.model

/**
 * VOICEVOX synthesis mode.
 *
 * - [AUDIO_QUERY]: Two-step AudioQuery → Synthesis path. Supports speed/pitch/
 *   intonation/volume parameters. Higher quality but slower.
 * - [ONE_SHOT]: Single-step TTS path. Faster but ignores speed/pitch/
 *   intonation (fixed at engine defaults). The volume still applies: it is
 *   changed in the audio afterwards.
 */
enum class SynthesisMode {
    AUDIO_QUERY,
    ONE_SHOT;

    companion object {
        fun fromString(value: String?): SynthesisMode =
            when (value?.uppercase()) {
                "ONE_SHOT" -> ONE_SHOT
                else -> AUDIO_QUERY
            }
    }
}

/**
 * Identifies which TTS engine to use for speech synthesis/playback.
 *
 * - [VOICEVOX]: On-device neural TTS via VOICEVOX Core (synthesize to WAV → play).
 * - [ANDROID_TTS]: Android platform TextToSpeech API (direct speak, no WAV step).
 */
enum class EngineType {
    VOICEVOX,
    ANDROID_TTS;

    companion object {
        fun fromString(value: String?): EngineType =
            when (value?.lowercase()) {
                "android_tts" -> ANDROID_TTS
                else -> VOICEVOX
            }
    }
}

/**
 * Loudest speech volume the user can choose, as a multiplier (1.0 = as
 * synthesized). Keep in sync with `speechVolumeMax` on the Flutter side.
 */
const val MAX_SPEECH_VOLUME = 3f

/**
 * User-configurable speech settings.
 *
 * In [SynthesisMode.AUDIO_QUERY] mode, the audio parameters (speed, pitch,
 * intonation, volume) are applied to the AudioQuery before synthesis.
 * In [SynthesisMode.ONE_SHOT] mode, the engine ignores them and uses its
 * built-in defaults; only the volume is applied, to the synthesized audio.
 */
data class SpeechSettings(
    val enabled: Boolean = true,
    val engineType: EngineType = EngineType.VOICEVOX,
    val synthesisMode: SynthesisMode = SynthesisMode.AUDIO_QUERY,
    val speakerId: Int = 10004, // VOICEVOX Nemo・女声3（AppSettings.voicevoxSpeaker と同期）
    val speedScale: Float = 1.15f,
    val pitchScale: Float = 0.0f,
    val intonationScale: Float = 1.0f,
    val volumeScale: Float = 0.7f,
    val prePhonemeLength: Float = 0.1f,
    val postPhonemeLength: Float = 0.1f,
    val maxTextLength: Int = 50,
    val maxQueueSize: Int = 20,
    val duplicateWindowMs: Long = 5000L,
    val skipEmojiOnly: Boolean = true,
    val skipUrlOnly: Boolean = true,
    val replaceUrlWith: String = "URL省略",
    val trimLongTextSuffix: String = "、以下省略",
    val dictionaryRules: List<ReplaceRule> = emptyList(),
    val ngWords: List<String> = emptyList(),
    val playerType: String = "audio_track",
    val androidTtsSpeed: Float = 1.0f,
    val androidTtsPitch: Float = 1.0f,
    val androidTtsVolume: Float = 1.0f,
    // Issue #965: safety-net timeout for a single Android TTS utterance.
    // Configurable so slow devices / long comments can be tuned without code
    // changes. Default mirrors AndroidTtsSpeaker's historical safety value.
    val speakTimeoutMs: Long = 15_000L,
    // Issue #1014: when true, comerune requests AudioFocus while speaking so
    // other media is ducked/paused. Default false mixes with other media
    // (Issue #931 behaviour). Only the plugin layer reads this value (it
    // switches the AudioFocus controller); SpeechControllerImpl ignores it.
    val duckOtherAudio: Boolean = false,
)

data class ReplaceRule(
    val pattern: String,
    val replacement: String,
    val enabled: Boolean = true
)
