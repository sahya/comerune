package com.example.comerune.speech.domain.audio

/**
 * Reports whether the device is currently engaged in a phone call.
 *
 * The user chooses whether speech plays over other media (the default) or
 * lowers it (Issue #1014, SwitchableAudioFocusController). Only the second
 * requests AudioFocus, so only then does the platform tell the app that a
 * call took the focus. To stay silent during a call in both modes, this
 * provider is checked before each utterance, and the utterance is skipped
 * (Issue #931).
 */
interface CallStateProvider {
    fun isInCall(): Boolean
}
