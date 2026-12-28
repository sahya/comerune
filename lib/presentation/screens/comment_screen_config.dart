import 'package:flutter/foundation.dart';

import '../../application/settings/settings_store.dart';
import '../../application/speech/speech_availability_notifier.dart';
import '../../application/timeline/timeline_store.dart';
import '../../comment_speech/comment_speech.dart';
import '../../data/comment_log/comment_log_writer.dart';
import '../../domain/comment_log/comment_log_stats.dart';
import '../../domain/comment_log/recent_broadcast_stats.dart';
import '../../domain/connection/connection_method.dart';
import '../../domain/matchers/ng_matcher.dart';
import '../../domain/models/app_message.dart';
import '../../domain/models/app_settings.dart';
import '../../domain/models/ng_preset_category.dart';

/// Program-level metadata for the comment screen.
@immutable
class CommentProgramInfo {
  const CommentProgramInfo({
    required this.lv,
    this.programTitle,
    this.broadcasterName,
    this.broadcasterUserId,
    this.broadcasterIconUrl,
    this.beginAt,
    this.vposBaseAt,
    this.endAt,
    this.isOwnProgramOnAir = false,
    this.connectionMethod,
  });

  /// The live program ID (e.g. "lv348712105").
  final String lv;

  /// The broadcast title.
  final String? programTitle;

  /// The broadcaster's display name.
  final String? broadcasterName;

  /// The broadcaster's user ID.
  final String? broadcasterUserId;

  /// The broadcaster's icon URL.
  final String? broadcasterIconUrl;

  /// When the broadcast started.
  final DateTime? beginAt;

  /// Authoritative vpos base time from
  /// `data.programSchedule.vposBaseTime` (Issue #465). When non-null
  /// this takes precedence over [beginAt] for comment vpos calculation;
  /// when null the existing [beginAt] fallback keeps the previous
  /// behaviour. Extended / rehearsal broadcasts can have
  /// [vposBaseAt] drift from [beginAt] by several seconds, which
  /// otherwise shows up as this client's comments being mis-ordered
  /// against other viewers server-side.
  final DateTime? vposBaseAt;

  /// Issue #876: program scheduled end time. Sourced from
  /// `FollowProgram.endAt` upstream and refreshed via the
  /// [CommentCallbacks.onBroadcastEndTimeExtended] feedback path when a
  /// manual or auto extension succeeds. Used by the auto-extend
  /// controller to schedule the "残り 5 分前" timer.
  final DateTime? endAt;

  /// Whether this is the user's own program and it is on air, as far as the
  /// host has found out. It may become `true` while the screen is open, when
  /// the user opened the program before starting it (Issue #888). `false` says
  /// nothing: the host may not have looked, or may have failed to.
  final bool isOwnProgramOnAir;

  /// The connection method used to connect to the program.
  final ConnectionMethod? connectionMethod;
}

/// Statistics display configuration and live data.
@immutable
class CommentStatisticsConfig {
  const CommentStatisticsConfig({
    this.enabled = false,
    this.viewerCommentEnabled = true,
    this.activeUserEnabled = true,
    this.highlightPickupEnabled = false,
    this.viewerCount,
    this.totalCommentCount = 0,
    this.activeUserCount = 0,
  });

  /// Whether statistics display is enabled.
  final bool enabled;

  /// Whether viewer/comment count is shown.
  final bool viewerCommentEnabled;

  /// Whether active user count is shown.
  final bool activeUserEnabled;

  /// Whether highlight pickup is shown at broadcast end.
  final bool highlightPickupEnabled;

  /// Current viewer count (null when unavailable).
  final int? viewerCount;

  /// Total number of comments received.
  final int totalCommentCount;

  /// Number of active users in recent window.
  final int activeUserCount;
}

/// Groups callback parameters for [CommentScreen].
@immutable
class CommentCallbacks {
  const CommentCallbacks({
    required this.onStopAllConnections,
    required this.onReconnectSameLv,
    required this.onDifferentLvConnected,
    this.onOpenSettings,
    this.onToggleNgUser,
    this.onDictionaryRulesChanged,
    this.onSpeechMuteToggled,
    this.onUserColorChanged,
    this.onUserColorRemoved,
    this.onNicknameChanged,
    this.onNicknameRemoved,
    this.onSortOrderChanged,
    this.onAutoExtendBroadcastChanged,
    this.onBroadcastEndTimeExtended,
    this.onAutoExtendSystemMessage,
    this.onRecentBroadcastStatsCaptured,
    this.onBroadcastEndedStats,
  });

  final Future<void> Function() onStopAllConnections;
  final Future<void> Function() onReconnectSameLv;
  final Future<void> Function(String previousLv, String nextLv)
  onDifferentLvConnected;
  final Future<void> Function()? onOpenSettings;

  /// Called to toggle NG status for a user.
  final void Function(String userId)? onToggleNgUser;

  /// Called when dictionary rules are updated by a teach/unteach command.
  final void Function(AppSettings updated)? onDictionaryRulesChanged;

  /// Called when the user taps the speech status icon to toggle mute.
  final VoidCallback? onSpeechMuteToggled;

  /// Called when the user sets a custom comment color for a user.
  final void Function(String userId, int colorValue)? onUserColorChanged;

  /// Called when the user removes a custom comment color.
  final void Function(String userId)? onUserColorRemoved;

  /// Called when a nickname is set or updated for a user.
  final void Function(String userId, String nickname)? onNicknameChanged;

  /// Called when a nickname is removed for a user.
  final void Function(String userId)? onNicknameRemoved;

  /// Called when the user toggles the comment scroll order via the
  /// AppBar sort button. The argument is the **new** sort order after the
  /// toggle. The composition root is responsible for persisting this via
  /// [SettingsStore.save]. Issue #774.
  final void Function(CommentSortOrder)? onSortOrderChanged;

  /// Called when the broadcaster toggles the "自動延長" Switch in the
  /// AppBar overflow menu. The argument is the **new** ON/OFF state
  /// after the toggle. The composition root is responsible for
  /// persisting this via [SettingsStore.save].
  ///
  /// PR1 範囲では Switch 状態の永続化のみ。Timer 動作は Issue #876
  /// で配線される（このコールバックを subscribe する controller を
  /// 経由する形になる予定）。
  final void Function(bool enabled)? onAutoExtendBroadcastChanged;

  /// Issue #876: invoked when the broadcast's scheduled end time is
  /// extended (manually via the dialog or automatically by the timer).
  /// The composition root is responsible for refreshing the upstream
  /// `FollowProgram.endAt` so the `endAt` prop flowing back into
  /// [CommentScreen] reflects the new value. This in turn lets the
  /// auto-extend controller re-schedule its next firing.
  ///
  /// The argument is the **new** end time (after extension). When null
  /// the callback is a no-op so legacy embedders / minimally-wired
  /// hosts continue to work without behavior regression.
  final void Function(DateTime newEndAt)? onBroadcastEndTimeExtended;

  /// Issue #876: invoked when the auto-extend controller wants to surface
  /// a client-side notification on the comment timeline (success /
  /// failure). The composition root is expected to forward the message
  /// to its `TimelineStore` so the row is rendered with the auto-extend
  /// theme color.
  ///
  /// When null the controller silently drops the message (host that
  /// does not own a TimelineStore — typically tests).
  final void Function(AppMessage message)? onAutoExtendSystemMessage;

  /// Issue #767: optional integration. Invoked once per finalised
  /// broadcast at the moment the comment screen builds its end-of-broadcast
  /// stats panel. The composition root is expected to capture the snapshot
  /// into a memory-only "previous broadcast" holder so the user can
  /// re-open it from the next broadcast's status detail view. The comment
  /// screen does not own the holding concern. When null this is a no-op
  /// so legacy embedders / minimal test harnesses do not need to wire it.
  final RecentBroadcastStatsCallback? onRecentBroadcastStatsCaptured;

  /// Issue #766: optional integration. Invoked once per broadcast at the
  /// moment the comment screen finalises its end-of-broadcast stats panel
  /// (i.e. when `_pendingStats` becomes non-null). The composition root is
  /// expected to forward the snapshot to a persistent history store when
  /// the user is the broadcaster. The comment screen itself does not own
  /// the persistence concern — when null this is a no-op so legacy
  /// embedders / tests that do not need history keep working.
  final BroadcastEndedStatsCallback? onBroadcastEndedStats;
}

/// Issue #766: callback signature for [CommentCallbacks.onBroadcastEndedStats].
typedef BroadcastEndedStatsCallback =
    void Function(BroadcastEndedStatsSnapshot snapshot);

/// Issue #766: snapshot of a finished broadcast's stats handed to the
/// [CommentCallbacks.onBroadcastEndedStats] callback. Carries only the
/// summary the history store needs — no raw message bodies.
@immutable
class BroadcastEndedStatsSnapshot {
  const BroadcastEndedStatsSnapshot({
    required this.lv,
    required this.endedAt,
    required this.totalComments,
    required this.uniqueUserCount,
    required this.durationSeconds,
    this.programTitle,
    this.broadcasterUserId,
    this.broadcasterName,
    this.beginAt,
    this.peakMinuteOffset,
    this.peakMinuteCount = 0,
    this.peaks = const <BroadcastEndedStatsPeak>[],
    this.isBroadcaster = false,
  });

  final String lv;
  final DateTime endedAt;
  final int totalComments;
  final int uniqueUserCount;
  final int durationSeconds;
  final String? programTitle;
  final String? broadcasterUserId;
  final String? broadcasterName;
  final DateTime? beginAt;
  final int? peakMinuteOffset;
  final int peakMinuteCount;
  final List<BroadcastEndedStatsPeak> peaks;

  /// True when the local user is the broadcaster of this program. Issue
  /// #766 records only the user's own broadcasts; viewer-only sessions
  /// must be skipped by the callback receiver.
  final bool isBroadcaster;

  /// Issue #766: build a snapshot from the just-finalised stats and
  /// program metadata. Centralises the DTO-construction logic so the
  /// `comment_screen` build method does not need to know the field
  /// layout. `peakOffset` is derived deterministically from
  /// `commentsPerMinute` (smallest-key tiebreak) so restarts and tests
  /// see the same value.
  static BroadcastEndedStatsSnapshot buildFromStats({
    required String lv,
    required CommentLogStats stats,
    required DateTime endedAt,
    required bool isBroadcaster,
    String? programTitle,
    String? broadcasterUserId,
    String? broadcasterName,
    DateTime? beginAt,
    List<HighlightPeak> highlightPeaks = const <HighlightPeak>[],
  }) {
    int? peakOffset;
    if (stats.peakMinuteCount > 0 && stats.peakMinuteLabel != null) {
      for (final MapEntry<int, int> entry in stats.commentsPerMinute.entries) {
        if (entry.value == stats.peakMinuteCount) {
          if (peakOffset == null || entry.key < peakOffset) {
            peakOffset = entry.key;
          }
        }
      }
    }
    return BroadcastEndedStatsSnapshot(
      lv: lv,
      endedAt: endedAt,
      totalComments: stats.totalComments,
      uniqueUserCount: stats.uniqueUserCount,
      durationSeconds: stats.duration.inSeconds,
      programTitle: programTitle,
      broadcasterUserId: broadcasterUserId,
      broadcasterName: broadcasterName,
      beginAt: beginAt,
      peakMinuteOffset: peakOffset,
      peakMinuteCount: stats.peakMinuteCount,
      peaks: highlightPeaks
          .map(
            (HighlightPeak p) => BroadcastEndedStatsPeak(
              minuteOffset: p.minuteOffset,
              label: p.label,
              commentCount: p.commentCount,
            ),
          )
          .toList(growable: false),
      isBroadcaster: isBroadcaster,
    );
  }
}

/// One representative peak inside a [BroadcastEndedStatsSnapshot]. Mirrors
/// `HighlightPeak` from the comment_log domain but drops the raw
/// representative messages so the history layer never persists comment
/// bodies.
@immutable
class BroadcastEndedStatsPeak {
  const BroadcastEndedStatsPeak({
    required this.minuteOffset,
    required this.label,
    required this.commentCount,
  });

  final int minuteOffset;
  final String label;
  final int commentCount;
}

/// Issue #767: callback signature for
/// [CommentCallbacks.onRecentBroadcastStatsCaptured]. The receiver is
/// expected to inspect [RecentBroadcastStats.isBroadcaster] and only
/// persist (in memory) when the local user owns the broadcast.
typedef RecentBroadcastStatsCallback =
    void Function(RecentBroadcastStats snapshot);

/// Content-based filtering and per-user rendering attributes for
/// [CommentScreen].
///
/// Responsible for hiding messages based on *who/what* sent them (blocked
/// users, banned words, star-prefixed bodies, slash-prefixed speech skip) and
/// for carrying per-user display attributes (color / nickname) plus the
/// "emphasize gift/nicoad" rendering toggle.
///
/// Sibling class: [MessageTypeVisibilityConfig] handles message *category* toggles
/// (運営 / system / emotion / gift / nicoad list visibility). Kept separate so
/// each responsibility can evolve independently. See issue #457.
@immutable
class ContentFilterConfig {
  const ContentFilterConfig({
    this.ngUserIds = const <String>{},
    this.ngWords = const <String>[],
    this.presetNgWords = const <String>[],
    this.presetCategories = const <NgPresetCategory>[],
    this.starPrefixHidingEnabled = false,
    this.slashPrefixSkipEnabled = true,
    this.emphasizeGiftNicoadComment = true,
    this.userColorMap = const <String, int>{},
    this.userNicknameMap = const <String, String>{},
    this.ngProtectionNotificationEnabled = false,
    this.ngDisplayPreferences = NgDisplayPreferences.defaults,
  });

  /// Set of user IDs marked as NG (blocked).
  final Set<String> ngUserIds;

  /// List of NG words for content-based filtering (case-insensitive).
  final List<String> ngWords;

  /// System preset NG words (non-user editable in UI).
  ///
  /// When empty, the widget attempts to load `preset_ng_words.json` from assets.
  final List<String> presetNgWords;

  /// Structured preset NG categories injection seam (Issue #628).
  ///
  /// When non-empty, the widget uses these categories directly and derives
  /// the flat preset NG word list via [NgPresetCategory.flattenWords]. This
  /// takes precedence over [presetNgWords] and skips the asset-load
  /// fallback. Empty (the default) preserves the pre-#628 behavior:
  /// callers that only inject [presetNgWords] continue to work as before,
  /// and callers that inject neither still fall back to the bundled
  /// `preset_ng_words.json` asset.
  final List<NgPresetCategory> presetCategories;

  /// When true, comments starting with `☆` have their body hidden
  /// and can be revealed by tapping.
  final bool starPrefixHidingEnabled;

  /// When true, comments starting with `/` are skipped by the TTS engine
  /// (they remain visible in the comment list).
  final bool slashPrefixSkipEnabled;

  /// When true, gift / ニコニ広告 (nicoad) comments are rendered with a
  /// subtle shaded background and a leading type icon. When false, they are
  /// displayed with the default chat styling.
  ///
  /// This only affects rendering; gift/nicoad list visibility is governed by
  /// [MessageTypeVisibilityConfig.showGiftComment] / [MessageTypeVisibilityConfig.showNicoadComment].
  final bool emphasizeGiftNicoadComment;

  /// Per-user comment color map. Keys are user IDs, values are ARGB32 ints.
  final Map<String, int> userColorMap;

  /// Per-user nickname (コテハン) map. Keys are user IDs, values are nicknames.
  final Map<String, String> userNicknameMap;

  /// When true, the comment screen announces via snackbar + AppBar badge
  /// every time a comment is hidden by NG word or NG user filtering.
  ///
  /// When false (default), filtering stays silent.
  final bool ngProtectionNotificationEnabled;

  /// Per-subcategory display allow-list wired to the preset NG matcher.
  ///
  /// Introduced in #615. Defaults to [NgDisplayPreferences.defaults]
  /// (all `false`), which preserves the pre-#615 behavior where every
  /// preset NG match silently hides the comment.
  final NgDisplayPreferences ngDisplayPreferences;
}

/// Message-type visibility toggles for [CommentScreen].
///
/// Controls whether entire message categories (運営 / system / emotion /
/// gift / nicoad) are shown in the comment list. See sibling class
/// [ContentFilterConfig] for content-based filtering. See issue #457.
@immutable
class MessageTypeVisibilityConfig {
  const MessageTypeVisibilityConfig({
    this.showOperatorComment = true,
    this.showSystemMessage = true,
    this.showEmotion = true,
    this.showGiftComment = true,
    this.showNicoadComment = true,
  });

  /// Whether operator (運営) comments are displayed. Defaults to true.
  ///
  /// Does not affect reading aloud; see
  /// `CommentSpeechConfig.readOperatorComment`.
  final bool showOperatorComment;

  /// Whether system messages (e.g. ichiba) are displayed. Defaults to true.
  ///
  /// Does not affect reading aloud; see `CommentSpeechConfig.readSystemMessage`.
  final bool showSystemMessage;

  /// Whether emotion notifications are displayed. Defaults to true.
  ///
  /// Does not affect reading aloud; see `CommentSpeechConfig.readEmotion`.
  final bool showEmotion;

  /// Whether gift comments are displayed in the comment list. Defaults to true.
  ///
  /// When false, gift messages are suppressed from the comment list entirely.
  /// This does not affect the TTS read-aloud pipeline, which is governed
  /// separately by `CommentSpeechConfig.readGiftComment`.
  final bool showGiftComment;

  /// Whether ニコニ広告 (nicoad) comments are displayed in the comment list.
  /// Defaults to true.
  ///
  /// When false, nicoad messages are suppressed from the comment list entirely.
  /// This does not affect the TTS read-aloud pipeline, which is governed
  /// separately by `CommentSpeechConfig.readNicoadComment`.
  final bool showNicoadComment;
}

/// Groups comment-log parameters for [CommentScreen].
@immutable
class CommentLogConfig {
  const CommentLogConfig({
    this.commentLogWriter,
    this.autoSaveCommentLog = false,
    this.autoSaveCommentLogPath = '',
  });

  final CommentLogWriter? commentLogWriter;
  final bool autoSaveCommentLog;
  final String autoSaveCommentLogPath;
}

/// Groups speech (VoiceVox) parameters for [CommentScreen].
@immutable
class CommentSpeechConfig {
  const CommentSpeechConfig({
    this.speechPlatform,
    this.speechSettings = const SpeechSettings(enabled: false),
    this.readUserName = false,
    this.readOperatorComment = false,
    this.readSystemMessage = false,
    this.readEmotion = false,
    this.readGiftComment = false,
    this.readNicoadComment = false,
    this.settingsStore,
    this.isSpeechMuted = false,
    this.androidTtsAvailability,
    this.playRemainingAfterEnded = true,
    this.onSpeechGraceEnded,
    this.timelineStore,
  });

  /// The platform channel bridge for VoiceVox speech synthesis.
  /// Null when the speech plugin is not available.
  final CommentSpeechPlatform? speechPlatform;

  /// VoiceVox speech configuration. [SpeechSettings.enabled] reflects
  /// whether auto-read is active with the VoiceVox engine.
  final SpeechSettings speechSettings;

  /// When true, the user name is prepended to the comment text for TTS.
  final bool readUserName;

  /// When true, operator (運営) comments are read aloud by TTS. Defaults to
  /// false.
  ///
  /// Only the message body is spoken, after the NG word, star-prefix and
  /// slash-prefix filters. Independent of
  /// [MessageTypeVisibilityConfig.showOperatorComment], which controls list
  /// visibility.
  final bool readOperatorComment;

  /// When true, system messages (e.g. ichiba) are read aloud by TTS. Defaults
  /// to false. Same filters as [readOperatorComment]; independent of
  /// [MessageTypeVisibilityConfig.showSystemMessage].
  final bool readSystemMessage;

  /// When true, emotion notifications are read aloud by TTS. Defaults to
  /// false. Same filters as [readOperatorComment]; independent of
  /// [MessageTypeVisibilityConfig.showEmotion].
  ///
  /// Only one emotion is handed to the speech engine at a time; the ones
  /// that arrive meanwhile are dropped, so a burst cannot hold up chat.
  final bool readEmotion;

  /// When true, gift messages are read aloud by TTS. Defaults to false.
  ///
  /// Only the message body (`message.content`) is spoken — no additional
  /// formatting or user-name prefixing is applied. This is independent of
  /// [MessageTypeVisibilityConfig.showGiftComment], which controls list visibility.
  final bool readGiftComment;

  /// When true, ニコニ広告 (nicoad) messages are read aloud by TTS.
  /// Defaults to false.
  ///
  /// Only the message body (`message.content`) is spoken — no additional
  /// formatting or user-name prefixing is applied. This is independent of
  /// [MessageTypeVisibilityConfig.showNicoadComment], which controls list visibility.
  final bool readNicoadComment;

  /// Settings store for persisting teach command dictionary changes.
  final SettingsStore? settingsStore;

  /// Whether the speech output is currently muted.
  final bool isSpeechMuted;

  /// Cross-screen single source of truth for Android TTS availability
  /// (Issue #694). Optional — when null, the AppBar speech-status icon
  /// falls back to the previous behaviour where availability detection in
  /// other screens (e.g. TTS settings) does not propagate here.
  ///
  /// When provided AND `speechSettings.engineType == SpeechEngineType.androidTts`,
  /// the comment screen treats `SpeechAvailability.unavailable` as a
  /// `engineState == 'ERROR'` for icon-rendering purposes, so the user sees
  /// the failure state immediately on returning from settings without
  /// having to reconnect to the program.
  final SpeechAvailabilityNotifier? androidTtsAvailability;

  /// Issue #739: when true, [ConnectionStatus.ended] does not stop the
  /// speech queue immediately. Instead the comment screen waits up to 30
  /// seconds for the queue to drain, so the last few comments before a
  /// broadcast end are still read out. Defaults to `true` — the same
  /// default used by [AppSettings.playRemainingAfterEnded].
  ///
  /// Has no effect on `failed` / `stopped`, which always stop immediately.
  final bool playRemainingAfterEnded;

  /// Issue #739: optional callback fired when the comment screen's grace
  /// window ends (timeout, queue drained, or speech disabled mid-grace).
  /// Wired by the app composition root to
  /// [ForegroundServiceController.notifyQueueDrained] so the FGS notification
  /// can drop early when speech actually finishes or is cancelled, instead of
  /// waiting out the controller's own 30 s timer.
  ///
  /// Null in test harnesses that do not need to assert FGS coordination.
  final VoidCallback? onSpeechGraceEnded;

  /// Issue #758 / #762: optional reactive source for the speech submit
  /// pipeline.
  ///
  /// When provided, [CommentScreen] subscribes to this store via
  /// [ChangeNotifier.addListener] and submits new comments for speech the
  /// instant a mutation fires `notifyListeners()` — both in foreground
  /// (immediate, no waiting for the next widget rebuild) and in background
  /// (no longer waiting up to 2 s for the previous periodic poll).
  ///
  /// PR #721 made [TimelineStore.messages] return a cached snapshot that
  /// is re-published just before `notifyListeners()`, so the listener sees
  /// the new entry on the very first read inside the callback.
  ///
  /// Null in test harnesses that do not exercise the reactive submit path;
  /// in that case the screen falls back to the foreground-only submit
  /// triggered from [State.didUpdateWidget] when `widget.messages` changes.
  final TimelineStore? timelineStore;
}
