import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../application/speech/speech_availability_notifier.dart';
import '../../comment_speech/comment_speech.dart';
import '../theme/app_theme.dart';

class MuteBanner extends StatelessWidget {
  const MuteBanner({super.key, required this.themeColors, this.onTap});

  final AppThemeColors themeColors;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        color: themeColors.statusConnected.withAlpha(25),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.volume_off,
              size: 16,
              color: themeColors.statusConnected,
            ),
            const SizedBox(width: 6),
            Text(
              'ミュート中（タップで解除）',
              style: TextStyle(
                fontSize: 12,
                color: themeColors.statusConnected,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// View-model produced by [speechIconViewFor]. Concrete pixel-level
/// inputs to the AppBar speech-status icon, derived purely from the
/// engine state machine inputs — no `BuildContext`, no `setState`, no
/// theme lookups beyond the [AppThemeColors] passed in. Unit-testable
/// in isolation (Issue #717 / ARCH-2).
@immutable
class SpeechIconView {
  const SpeechIconView({
    required this.icon,
    required this.color,
    required this.tooltip,
    required this.isError,
  });

  final IconData icon;
  final Color color;
  final String tooltip;

  /// True when the icon represents an error state (either local
  /// `engineState == error` or `treatAsError` from the cross-screen
  /// notifier). Used by [SpeechStatusIcon] to gate `canToggleMute`.
  final bool isError;
}

/// Pure state-decision function for the AppBar speech-status icon.
/// Extracted from `SpeechStatusIcon._buildIcon` (Issue #717 / ARCH-2)
/// so the priority ladder
/// (ERROR → !initialized → !started → isMuted → ready) can be unit
/// tested without pumping a widget tree.
///
/// Behaviour parity with the previous inline if/else chain is preserved:
/// * ERROR is checked first so a failure dominates the visual signal,
///   even if the engine never reached `_speechStarted == true` (Issue
///   #682's "the user must be able to notice the failure").
/// * [treatAsError] is the cross-screen availability override (Issue
///   #694). When `true`, the icon renders ERROR even if the local
///   `engineState` is still `unknown`/`ready`.
/// * The tooltip distinguishes Android TTS errors (which point at
///   read-aloud settings) from generic errors (which do not). The
///   distinction is signalled by [isAndroidTtsEngine] — the caller
///   passes `androidTtsAvailability != null` since that notifier is
///   only injected for the Android TTS engine.
/// * [hasRetryAffordance] (Issue #713 / UX-2): when true, the error
///   tooltip is rewritten to advertise the inline retry path
///   ("タップで再試行"). Defaults to false to preserve the legacy
///   tooltip wording for callers that have not wired a retry callback.
SpeechIconView speechIconViewFor({
  required SpeechEngineState engineState,
  required bool isStarted,
  required bool isInitialized,
  required bool isMuted,
  required bool treatAsError,
  required AppThemeColors themeColors,
  required bool isAndroidTtsEngine,
  bool hasRetryAffordance = false,
}) {
  final bool isError = engineState == SpeechEngineState.error || treatAsError;
  if (isError) {
    // Issue #713 (UX-2): when the host wires a retry handler the
    // tooltip advertises the new tappable affordance. The Android-TTS
    // hint is preserved so users still know where to read the detailed
    // warning if the inline retry doesn't recover the engine.
    final String tooltip;
    if (hasRetryAffordance) {
      tooltip = isAndroidTtsEngine
          ? '読み上げ: エラー（タップで再試行 / 読み上げ設定で詳細）'
          : '読み上げ: エラー（タップで再試行）';
    } else {
      tooltip = isAndroidTtsEngine
          ? '読み上げ: エラー（読み上げ設定で詳細を確認してください）'
          : '読み上げ: エラー';
    }
    return SpeechIconView(
      icon: Icons.error_outline,
      color: themeColors.statusDisconnected,
      tooltip: tooltip,
      isError: true,
    );
  }
  if (!isInitialized) {
    return SpeechIconView(
      icon: Icons.hourglass_top,
      color: themeColors.subtleTextColor,
      tooltip: '読み上げ: 初期化中',
      isError: false,
    );
  }
  if (!isStarted) {
    return SpeechIconView(
      icon: Icons.pause_circle_outline,
      color: themeColors.subtleTextColor,
      tooltip: '読み上げ: 停止中',
      isError: false,
    );
  }
  if (isMuted) {
    return SpeechIconView(
      icon: Icons.volume_off,
      color: themeColors.statusConnected,
      tooltip: 'ミュート解除',
      isError: false,
    );
  }
  return SpeechIconView(
    icon: Icons.volume_up,
    color: themeColors.statusConnected,
    tooltip: 'ミュート',
    isError: false,
  );
}

class SpeechStatusIcon extends StatelessWidget {
  const SpeechStatusIcon({
    super.key,
    required this.engineState,
    required this.isStarted,
    required this.isInitialized,
    required this.isMuted,
    required this.themeColors,
    this.onTap,
    this.onRetry,
    this.androidTtsAvailability,
  });

  final SpeechEngineState engineState;
  final bool isStarted;
  final bool isInitialized;
  final bool isMuted;
  final AppThemeColors themeColors;
  final VoidCallback? onTap;

  /// Issue #713 (UX-2): callback fired when the user taps the icon
  /// while the engine is in ERROR. The host wires this to a re-init
  /// flow (`_initializedEngineType = null; _initializeAndStartSpeech()`)
  /// so the user can recover without leaving the screen. Multi-tap
  /// protection is provided by the host's existing `_speechInitializing`
  /// guard inside the init method.
  final VoidCallback? onRetry;

  /// Issue #694: Android-TTS-only cross-screen availability source. When
  /// non-null and the latest publish was [SpeechAvailability.unavailable],
  /// the icon renders ERROR even though `engineState` itself may still be
  /// READY (because nothing on this screen has tried to speak yet).
  /// VOICEVOX and the no-notifier case are unaffected.
  final SpeechAvailabilityNotifier? androidTtsAvailability;

  @override
  Widget build(BuildContext context) {
    final SpeechAvailabilityNotifier? notifier = androidTtsAvailability;
    if (notifier == null) {
      return _buildIcon(context, treatAsError: false);
    }
    return AnimatedBuilder(
      animation: notifier,
      builder: (BuildContext context, Widget? _) {
        return _buildIcon(context, treatAsError: notifier.isUnavailable);
      },
    );
  }

  Widget _buildIcon(BuildContext context, {required bool treatAsError}) {
    // Issue #713 (UX-2): the pure view function takes
    // `hasRetryAffordance` so the error tooltip advertises the new
    // retry path when the host wires [onRetry]. When false (no
    // host-side retry handler), the tooltip falls back to the
    // settings-side recovery instruction.
    final SpeechIconView view = speechIconViewFor(
      engineState: engineState,
      isStarted: isStarted,
      isInitialized: isInitialized,
      isMuted: isMuted,
      treatAsError: treatAsError,
      themeColors: themeColors,
      isAndroidTtsEngine: androidTtsAvailability != null,
      hasRetryAffordance: onRetry != null,
    );
    final IconData icon = view.icon;
    final Color color = view.color;
    final String tooltip = view.tooltip;
    final bool canToggleMute = isInitialized && isStarted && !view.isError;
    // Issue #713 (UX-2): in ERROR state the mute toggle is disabled by
    // design (canToggleMute is false), but the icon should still be
    // interactive when [onRetry] is wired so the user has a one-tap
    // recovery path from the AppBar.
    final bool canRetry = view.isError && onRetry != null;

    if (canToggleMute && onTap != null) {
      return Semantics(
        label: isMuted ? '読み上げミュート中' : '読み上げ有効',
        button: true,
        enabled: true,
        child: IconButton(
          icon: Icon(icon, size: 24, color: color),
          tooltip: tooltip,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          onPressed: () {
            onTap!();
            HapticFeedback.lightImpact();
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(isMuted ? 'ミュート解除しました' : 'ミュートしました'),
                duration: const Duration(seconds: 2),
              ),
            );
          },
        ),
      );
    }

    if (canRetry) {
      return Semantics(
        // Mirror the `tooltip` text exactly so screen-reader users and
        // sighted hover users hear / see the same wording (sage UX/UI
        // OPTIONAL #1).
        label: tooltip,
        button: true,
        enabled: true,
        child: IconButton(
          key: const Key('speech-status-icon-retry'),
          icon: Icon(icon, size: 24, color: color),
          tooltip: tooltip,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          onPressed: () {
            HapticFeedback.lightImpact();
            onRetry!();
          },
        ),
      );
    }

    return Semantics(
      label: tooltip,
      enabled: false,
      child: Tooltip(
        message: tooltip,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Opacity(
            opacity: 0.5,
            child: Icon(icon, size: 24, color: color),
          ),
        ),
      ),
    );
  }
}
