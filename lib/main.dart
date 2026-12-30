import 'dart:async';
import 'dart:developer';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_logging.dart';
import 'application/app_update/app_update_gate.dart';
import 'application/app_update/update_prompt_store.dart';
import 'application/app_update/version_update_checker.dart';
import 'application/auth/oauth_auth_controller.dart';
import 'application/auth/oauth_auth_scope.dart';
import 'application/broadcast/auto_extend_background.dart';
import 'application/broadcast/broadcast_extension_guard.dart';
import 'application/comment_post/comment_post_controller.dart';
import 'application/filter/broadcaster_ng_migrator.dart';
import 'application/foreground_service/foreground_service_controller.dart';
import 'application/migration/app_migration_runner.dart';
import 'application/onboarding/onboarding_store.dart';
import 'application/settings/settings_store.dart';
import 'application/settings/shared_preferences_adapter.dart';
import 'application/speech/speech_availability_notifier.dart';
import 'application/statistics/recent_broadcast_stats_holder.dart';
import 'application/statistics/statistics_store.dart';
import 'application/upgrade/upgrade_initializer.dart';
import 'application/timeline/timeline_store.dart';
import 'data/app_update/github_release_repository.dart';
import 'data/auth/oauth_bff/oauth_bff_auth_service.dart';
import 'data/auth/oauth_bff/oauth_bff_client.dart';
import 'data/auth/oauth_bff/oauth_bff_config.dart';
import 'data/auth/oauth_bff/oauth_state_generator.dart';
import 'data/auth/oauth_bff/oauth_state_store.dart';
import 'data/auth/oauth_bff/oauth_token_store.dart';
import 'data/auth/user_session_store.dart';
import 'data/comment/live_comment_repository.dart';
import 'data/comment_log/broadcast_history_store.dart';
import 'data/comment_log/comment_log_writer.dart';
import 'data/connection/comment_post_ws_connector.dart';
import 'data/connection/program_info_resolver.dart';
import 'data/connection/timeshift_view_uri_resolver.dart';
import 'data/connection/watch_page_web_socket_url_resolver.dart';
import 'data/broadcaster/broadcaster_name_store.dart';
import 'data/filter/broadcaster_ng_store.dart';
import 'data/broadcast/auto_extend_alert_channel.dart';
import 'data/broadcast/broadcast_control_repository.dart';
import 'data/follow/follow_program_repository.dart';
import 'data/follow/my_program_repository.dart';
import 'data/foreground_service/foreground_service_manager.dart';
import 'data/niconico/broadcaster_embed_resolver.dart';
import 'data/connection/web_socket_channel_legacy_web_socket.dart';
import 'data/user/file_user_attribute_store.dart';
import 'data/user/user_attribute_store.dart';
import 'data/user/user_attribute_store_migrator.dart';
import 'data/user/user_name_resolver.dart';
import 'application/timeshift_fetch/program_notice_dialog_gate.dart';
import 'application/timeshift_fetch/timeshift_fetch_controller.dart';
import 'application/timeshift_fetch/timeshift_fetch_starter.dart';
import 'domain/connection/connection_attempt_time_budget.dart';
import 'domain/connection/connection_clients.dart' as reconnect;
import 'domain/connection/connection_supervisor.dart';
import 'domain/connection/legacy_comment_client.dart' as legacy_impl;
import 'domain/connection/ndgr_client.dart' as ndgr_impl;
import 'domain/connection/ndgr_timeshift_client.dart';
import 'domain/connection/session_ws_client.dart' as session_impl;
import 'domain/models/app_message.dart';
import 'domain/models/app_settings.dart';
import 'domain/models/app_update.dart';
import 'domain/models/user_name_resolution.dart';
import 'presentation/screens/onboarding_screen.dart';
import 'presentation/widgets/app_update_dialogs.dart';
import 'presentation/select/select_screen.dart';
import 'presentation/strings/app_strings.dart';
import 'presentation/theme/app_theme.dart';
import 'extension/extension_loader.dart';
import 'extension/extension_registry.dart';
import 'extension/extension_scope.dart';

/// 終わった放送（タイムシフト）のコメントを取得するかどうか。
///
/// 終わった放送では、programinfo から viewUri が取れないことがある。そのときは
/// [TimeshiftViewUriResolver] で取得してから `fetchInitial` を呼ぶ。
/// 取得できないときは、理由に応じた案内をコメント欄に出す。
///
/// 緊急停止用。`false` にすると取得せず、「未対応」ダイアログを lv ごとに
/// 1 度だけ出す。
///
/// ライブで見ていた放送が再接続中に終わったときは、フラグに関係なく、
/// 取得も案内もしない。判定は [TimeshiftFetchStarter.onTimeshiftDetected]
/// が [ConnectionSupervisor.hasStreamedSinceConnectionStart] を見て行う。
/// この判定の理由と代償:
/// - 取り直すと、受信済みのコメントをもう一度受信する。
/// - NDGR のコメントは、通常はライブとタイムシフトで ID が揃うので、画面には
///   二重に出ない。旧方式（legacy）のコメントは ID が揃わないので、二重に出る。
/// - 取り直さないので、再接続中に取りこぼしたコメントは埋まらない。
const bool kTimeshiftFetchEnabled = true;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Route Flutter framework errors (assertions, build errors) to Logcat
  // using debugPrint so they appear under the `flutter` tag consistently.
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugPrint(
      '[FlutterError] ${details.exceptionAsString()}\n'
      '${details.stack}',
    );
  };

  // Catch uncaught async errors (e.g. from microtasks, Future callbacks)
  // that don't go through FlutterError.
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('[PlatformDispatcher.onError] $error\n$stack');
    return false; // propagate to default handler
  };

  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final SharedPreferencesLike prefsAdapter = SharedPreferencesAdapter(prefs);

  // Clear ephemeral keys (transient runtime state) on APK update.
  // Runs before migrations so that stale ephemeral values do not
  // interfere with data transformations.
  //
  // Note: in-memory caches in `CommentPostController` /
  // `MyProgramRepository` (broadcaster status, tool-fallback null) are
  // NOT cleared here because Android kills the process on APK upgrade,
  // so the controllers below are constructed with empty caches by
  // definition. The runtime invalidation hooks live at the events that
  // can flip broadcaster status mid-session — `_endBroadcastFromMenu`
  // in `comment_screen` — see #752 for the broader rationale.
  final UpgradeInitializer upgradeInitializer = UpgradeInitializer(
    prefs: prefsAdapter,
  );
  await upgradeInitializer.run();

  final Directory appDocDir = await getApplicationDocumentsDirectory();
  final Directory tempDir = await getTemporaryDirectory();
  final UserSessionStore userSessionStore = SecureUserSessionStore(
    prefs: prefs,
  );
  // Settings store is constructed below, after the BroadcasterNgStore is
  // available, so the export/import flow can include the per-broadcaster
  // NG layout (Issue #727).

  final CommentLogWriter commentLogWriter = FileCommentLogWriter(
    directory: Directory('${appDocDir.path}/comment_logs'),
    tempDirectory: Directory('${tempDir.path}/comment_logs'),
  );
  // File-based user attribute store. Each write calls fsync via
  // `File.writeAsString(flush: true)`, and SelectScreen flushes pending
  // writes on lifecycle pause.  This replaces SharedPreferences which
  // the pub.dev docs advise against using for critical data, and gives
  // a cleaner per-broadcaster file layout for future extensibility.
  final FileUserAttributeStore fileUserAttributeStore = FileUserAttributeStore(
    root: Directory('${appDocDir.path}/user_attributes'),
  );
  // One-shot migration from legacy SharedPreferences storage. No-op after
  // the first successful run (tracked via the `usercolor.migratedToFile`
  // marker key).
  await UserAttributeStoreMigrator(
    prefs: prefsAdapter,
    fileStore: fileUserAttributeStore,
  ).run();
  final UserAttributeStore userAttributeStore = fileUserAttributeStore;

  // Per-broadcaster NG store (Issue #727). Models the same template +
  // per-broadcaster duplication pattern used for user attributes, so the
  // user's existing global NG settings remain effective for newly-seen
  // broadcasters while still allowing per-broadcaster divergence.
  //
  // The migrator seeds the new layout once per install. The seed list of
  // broadcaster IDs is read from the legacy `usercolor._index` key in
  // SharedPreferences — this is the most accurate "broadcasters the user
  // has interacted with" signal available at startup without forcing the
  // file-based user attribute store to expose its index publicly.
  // Failures inside the migrator are logged and do not block startup.
  final BroadcasterNgStore broadcasterNgStore =
      SharedPreferencesBroadcasterNgStore(prefs: prefsAdapter);
  // Issue #727 follow-up: persistent cache of `broadcasterId → display name`.
  // Populated opportunistically when the app resolves broadcaster names
  // (see `_onBroadcasterNameResolved` below) and read by the NG picker
  // tile titles so the user can recognise broadcasters by name.
  final BroadcasterNameStore broadcasterNameStore =
      SharedPreferencesBroadcasterNameStore(prefs: prefsAdapter);
  // Issue #766: 過去放送のコメント統計を再アクセスできる履歴ビュー。
  // 端末ローカルにのみ保存し、設定 Export/Import からは意図的に除外する。
  final BroadcastHistoryStore broadcastHistoryStore =
      SharedPreferencesBroadcastHistoryStore(prefs: prefsAdapter);
  await BroadcasterNgMigrator.migrateIfNeeded(
    prefs: prefsAdapter,
    store: broadcasterNgStore,
    knownBroadcasterIds:
        SharedPreferencesUserAttributeStore.readKnownBroadcasterIdsFromPrefs(
          prefsAdapter,
        ),
  );

  // Settings store is wired with the broadcaster NG store so the
  // export/import flow understands the new per-broadcaster + template
  // layout (Issue #727).
  final SettingsStore settingsStore = SharedPreferencesSettingsStore(
    prefs: prefsAdapter,
    tempDirectory: tempDir,
    broadcasterNgStore: broadcasterNgStore,
  );
  final AppSettings initialSettings = await settingsStore.load();

  // Run one-time migration tasks when the app version changes.
  // Awaited so that migrations complete before the app reads settings or
  // user data that a migration might alter.
  final AppMigrationRunner migrationRunner = AppMigrationRunner(
    prefs: prefsAdapter,
  );
  await migrationRunner.run();

  // Remove user attribute entries not accessed for over 1 year.
  unawaited(userAttributeStore.cleanup());

  // Issue #833: Remove broadcaster name cache entries not accessed for
  // over 2 years. Retention is intentionally longer than user attribute
  // cleanup so seasonal / annual broadcasters keep their cached display
  // names. Failures are non-fatal but logged so a sustained issue
  // (e.g. disk full) is not silently swallowed.
  unawaited(
    broadcasterNameStore.cleanup().catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      log(
        'BroadcasterNameStore.cleanup() failed at startup',
        name: 'main',
        error: error,
        stackTrace: stackTrace,
      );
      return 0;
    }),
  );

  final OnboardingStore onboardingStore = SharedPreferencesOnboardingStore(
    prefs: prefsAdapter,
  );

  // GitHub Releases 連動のバージョン更新通知・強制更新。
  //
  // ## 多層ガードレール
  // 1. **ビルド時オプトイン** (層 1): `--dart-define=APP_UPDATE_ENABLED=true`
  //    が無いと checker / store を構築しない。既定は false。
  //    - 直接配布 APK（GitHub Releases 経由のサイドロード）は CI / Makefile で
  //      明示的に true を渡す
  //    - Play Store 向け AAB（`make build-release-aab`）は既定の false のため
  //      機能 OFF。Google Play デベロッパーポリシー違反を構造的に防ぐ
  // 2. **ランタイム判定** (層 2): 起動時 / 手動確認時に
  //    `PackageInfo.installerStore` を見て、管理ストア（Play Store / F-Droid
  //    等）由来のインストールなら何もしない（[isAppUpdateAllowedForInstaller]）。
  //    層 1 を誤って true でビルドして公開しても、層 2 が catch する
  // 3. **fail-open** (層 3): 取得失敗・非 Android・現在版不正は no-op
  const bool kAppUpdateEnabled = bool.fromEnvironment(
    'APP_UPDATE_ENABLED',
    defaultValue: false,
  );
  final UpdatePromptStore? updatePromptStore = kAppUpdateEnabled
      ? UpdatePromptStore(prefs: prefsAdapter)
      : null;
  final VersionUpdateChecker? versionUpdateChecker = kAppUpdateEnabled
      ? VersionUpdateChecker(
          repository: GithubReleaseRepository(),
          isSupportedPlatform: Platform.isAndroid,
        )
      : null;

  ForegroundServiceManager? foregroundServiceManager;
  if (Platform.isAndroid) {
    foregroundServiceManager = ForegroundServiceManager();
    foregroundServiceManager.init();
  }

  // OAuth + App Links + BFF login orchestrator. Constructed once at app
  // startup so the App Links listener it attaches in initState lives for
  // the app lifetime — callbacks delivered while the user is anywhere in
  // the app must not get lost.
  //
  // The underlying config is read from --dart-define values
  // (NICONICO_OAUTH_CLIENT_ID / OAUTH_BFF_HOST / OAUTH_AUTHORIZE_ENDPOINT).
  // When any are missing, OAuthAuthController.isFullyConfigured returns
  // false and UI screens hide the OAuth login entry point — the
  // controller is still safe to construct in that state.
  final OAuthBffConfig oauthConfig = OAuthBffConfig.production();
  final OAuthAuthController oauthAuthController = OAuthAuthController(
    service: OAuthBffAuthService(
      config: oauthConfig,
      stateGenerator: SecureOAuthStateGenerator(),
      stateStore: SecureOAuthStateStore(),
      tokenStore: SecureOAuthTokenStore(),
      bffClient: OAuthBffClient(tokenEndpoint: oauthConfig.bffTokenEndpoint),
    ),
  );

  // Safe to call even with no integrations installed: the loader
  // silently completes with an empty registry. The populated registry
  // is then handed to ComeruneApp so an ExtensionScope can publish
  // it to the rest of the widget tree.
  final ExtensionLoader extensionLoader = ExtensionLoader();
  await extensionLoader.loadAll();

  runApp(
    ComeruneApp(
      settingsStore: settingsStore,
      initialSettings: initialSettings,
      userSessionStore: userSessionStore,
      commentLogWriter: commentLogWriter,
      userAttributeStore: userAttributeStore,
      broadcasterNgStore: broadcasterNgStore,
      broadcasterNameStore: broadcasterNameStore,
      broadcastHistoryStore: broadcastHistoryStore,
      foregroundServiceManager: foregroundServiceManager,
      onboardingStore: onboardingStore,
      oauthAuthController: oauthAuthController,
      extensionRegistry: extensionLoader.registry,
      versionUpdateChecker: versionUpdateChecker,
      updatePromptStore: updatePromptStore,
    ),
  );
}

class ComeruneApp extends StatefulWidget {
  const ComeruneApp({
    super.key,
    required this.settingsStore,
    required this.initialSettings,
    required this.userSessionStore,
    this.commentLogWriter,
    this.userAttributeStore,
    this.broadcasterNgStore,
    this.broadcasterNameStore,
    this.broadcastHistoryStore,
    this.foregroundServiceManager,
    required this.onboardingStore,
    required this.oauthAuthController,
    this.extensionRegistry,
    this.versionUpdateChecker,
    this.updatePromptStore,
  });

  final SettingsStore settingsStore;
  final AppSettings initialSettings;
  final UserSessionStore userSessionStore;
  final CommentLogWriter? commentLogWriter;
  final UserAttributeStore? userAttributeStore;
  final BroadcasterNgStore? broadcasterNgStore;

  /// Issue #727 follow-up: persistent cache of broadcaster display names
  /// keyed by broadcaster (user) ID. Optional so legacy embedders that do
  /// not wire the store keep working — the picker simply falls back to
  /// rendering raw IDs in that case.
  final BroadcasterNameStore? broadcasterNameStore;

  /// Issue #766: optional integration. When provided, the comment screen
  /// records each ended broadcast's stats summary into this store and the
  /// settings screen exposes a "放送履歴" entry. When null (legacy
  /// embedders / tests that do not need it), recording is skipped and the
  /// settings tile is hidden.
  final BroadcastHistoryStore? broadcastHistoryStore;
  final ForegroundServiceManager? foregroundServiceManager;
  final OnboardingStore onboardingStore;
  final OAuthAuthController oauthAuthController;

  /// Optional integration registry populated by `ExtensionLoader`
  /// before runApp. Tests may omit this; an empty registry is then
  /// used so descendants that look it up via [ExtensionScope] still
  /// see a valid (empty) registry rather than throwing.
  final ExtensionRegistry? extensionRegistry;

  /// GitHub Releases 連動の更新判定。null（最小テストハーネス等）の場合は
  /// 更新確認を行わない optional integration。
  final VersionUpdateChecker? versionUpdateChecker;

  /// 任意更新通知の「後で」見送り版を記録するストア。null の場合は
  /// 更新確認を行わない。
  final UpdatePromptStore? updatePromptStore;

  @override
  State<ComeruneApp> createState() => _ComeruneAppState();
}

class _ComeruneAppState extends State<ComeruneApp> {
  /// Issue #767: memory-only holder for the previous broadcast's stats
  /// snapshot. Lives at the app level so it survives lv switches and is
  /// recycled the next time the user broadcasts something else.
  final RecentBroadcastStatsHolder _recentBroadcastStatsHolder =
      RecentBroadcastStatsHolder();
  late final TimelineStore _timelineStore;
  late final StatisticsStore _statisticsStore;
  late final _SessionWsClientAdapter _sessionWsClient;
  late final _NdgrClientAdapter _ndgrClient;
  late final _LegacyCommentClientAdapter _legacyCommentClient;
  late final ConnectionSupervisor _connectionSupervisor;
  late final StreamSubscription<AppMessage> _ndgrMessageSubscription;
  late final StreamSubscription<AppMessage> _legacyMessageSubscription;
  late final StreamSubscription<int?> _ndgrViewerCountSubscription;

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  String _currentLv = '';

  /// The program opened last, until the user leaves it. Preparing the same one
  /// again is a reconnect, with the comment screen still showing its info.
  String? _openedLv;

  // 「未対応」と「番組が見つからない」のダイアログを出してよいかの判定と、
  // 提示済みの記録。
  final ProgramNoticeDialogGate _programNoticeDialogGate =
      ProgramNoticeDialogGate();
  // initState で initialSettings.pastCommentFetchCount.historyCount に
  // 上書きされるため値そのものは一時的なもの。AppSettings.defaults と
  // 整合を取るため 500 を初期値としている。
  int _ndgrHistoryCount = 500;
  final ValueNotifier<String?> _programTitleNotifier = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<String?> _broadcasterNameNotifier =
      ValueNotifier<String?>(null);
  final ValueNotifier<String?> _supplierUserIdNotifier = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<DateTime?> _beginAtNotifier = ValueNotifier<DateTime?>(
    null,
  );
  // Issue #465: separate from _beginAtNotifier so the vpos reference can
  // differ from the display-time reference (N Air uses
  // programSchedule.vposBaseTime for vpos calculation, which can drift
  // from beginAt on extended / rehearsal broadcasts).
  final ValueNotifier<DateTime?> _vposBaseAtNotifier = ValueNotifier<DateTime?>(
    null,
  );
  late final ValueNotifier<AppThemeMode> _themeModeNotifier;
  // Issue #739: cross-component view of the "broadcast-end grace" toggle.
  // Owned by main so [_foregroundServiceController] can read the latest
  // value at the moment of `ConnectionStatus.ended` even after the user
  // changes the setting in the TTS settings screen.
  late final ValueNotifier<bool> _playRemainingAfterEndedNotifier;
  // Issue #694: cross-screen Android TTS availability source. Lives for the
  // lifetime of the app so the comment screen and the TTS settings screen
  // share the same view of the latest check result.
  final SpeechAvailabilityNotifier _androidTtsAvailability =
      SpeechAvailabilityNotifier();
  late final UserNameResolver _userNameResolver;
  late final BroadcasterEmbedResolver _broadcasterEmbedResolver;
  late final FollowProgramRepository _followProgramRepository;
  late final MyProgramRepository _myProgramRepository;
  late final BroadcastControlRepository _broadcastControlRepository;
  late final LiveCommentRepository _liveCommentRepository;
  late final CommentPostController _commentPostController;
  late final NdgrTimeshiftClient _timeshiftClient;
  late final TimeshiftFetchController _timeshiftFetchController;
  final WatchPageWebSocketUrlResolver _watchPageWebSocketUrlResolver =
      WatchPageWebSocketUrlResolver();
  // Closed by _SessionWsClientAdapter.dispose.
  final ProgramInfoResolver _programInfoResolver = ProgramInfoResolver();
  // Issue #888: アプリが動いている間は 1 つだけ持ち、同じ終了時刻で 2 回
  // 延長しないための記録を保つ。
  late final BroadcastExtensionGuard _broadcastExtensionGuard =
      BroadcastExtensionGuard(
        readProgramInfo:
            ({required String programId, required String userSession}) =>
                _programInfoResolver.resolve(
                  lv: programId,
                  userSession: userSession,
                ),
      );
  late final TimeshiftViewUriResolver _timeshiftViewUriResolver =
      TimeshiftViewUriResolver(
        watchPageResolver: _watchPageWebSocketUrlResolver,
      );
  // The comment-post path also bounds the whole watch-page fetch, so a
  // stalled page cannot keep a post "sending" (Issue #1029). The timeshift
  // path above keeps only the per-step limits.
  late final TimeshiftFetchStarter _timeshiftFetchStarter;
  ForegroundServiceController? _foregroundServiceController;

  // Issue #888: whether the automatic extension goes on in the background. Only
  // where there is a foreground service.
  AutoExtendBackground? _autoExtendBackground;
  AppLifecycleListener? _appLifecycleListener;

  // Captured on first access (Dart `late final` semantics) so a
  // fresh empty registry is allocated on tests that omit
  // `widget.extensionRegistry`, while production (which always passes
  // a registry from main()) sees the real one. Stable for the
  // State's lifetime — subsequent rebuilds with a different
  // `widget.extensionRegistry` continue to expose the originally
  // captured instance, which matches the post-`loadAll` freeze
  // contract from X1.
  late final ExtensionRegistry _extensionRegistry =
      widget.extensionRegistry ?? ExtensionRegistry();

  /// 起動時に最大 1 回だけ更新を確認し、必要に応じて UI を提示する。
  ///
  /// fail-open: 非対象 OS・取得失敗・現在版解析不能時は何も出さない。
  /// 任意更新は「後で」で見送った版を再表示しない。強制更新は閉じられない
  /// ブロック画面を表示する。
  Future<void> _runStartupUpdateCheck() async {
    final VersionUpdateChecker? checker = widget.versionUpdateChecker;
    final UpdatePromptStore? promptStore = widget.updatePromptStore;
    if (checker == null || promptStore == null) {
      return;
    }
    final UpdateStatus status;
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      // 層 2: 管理ストア（Play Store 等）由来なら何もしない。
      // ビルド時に APP_UPDATE_ENABLED=true で構築されていてもここで止める。
      if (!isAppUpdateAllowedForInstaller(info.installerStore)) {
        log(
          'startup update check skipped: installerStore '
          '"${info.installerStore}" is a managed store',
          name: 'AppUpdate',
        );
        return;
      }
      final UpdateCheckResult result = await checker.check(info.version);
      status = result.status;
    } on Exception catch (e) {
      // 取得経路は内部で握りつぶす設計だが、念のため最終防衛で起動を
      // 妨げない。`Error` は伝搬させる。
      log('startup update check failed (${e.runtimeType})', name: 'AppUpdate');
      return;
    }
    if (status.isNone || !mounted) {
      return;
    }
    final NavigatorState? navigator = _navigatorKey.currentState;
    if (navigator == null) {
      return;
    }
    await presentUpdateStatus(
      context: navigator.context,
      status: status,
      promptStore: promptStore,
    );
  }

  @override
  void initState() {
    super.initState();
    if (!widget.onboardingStore.isCompleted()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final NavigatorState? navigator = _navigatorKey.currentState;
        if (navigator != null) {
          showOnboardingDialog(
            context: navigator.context,
            onboardingStore: widget.onboardingStore,
          );
        }
      });
    } else if (widget.versionUpdateChecker != null &&
        widget.updatePromptStore != null) {
      // 初回起動はオンボーディングを優先し、更新確認は次回起動から。
      // ダイアログの重なりを避けるためオンボーディング完了時のみ実行。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_runStartupUpdateCheck());
      });
    }
    _ndgrHistoryCount =
        widget.initialSettings.pastCommentFetchCount.historyCount;
    _themeModeNotifier = ValueNotifier<AppThemeMode>(
      widget.initialSettings.themeMode,
    )..addListener(_onThemeModeChanged);

    _playRemainingAfterEndedNotifier = ValueNotifier<bool>(
      widget.initialSettings.playRemainingAfterEnded,
    );

    _userNameResolver = UserNameResolver();
    _broadcasterEmbedResolver = BroadcasterEmbedResolver();
    _followProgramRepository = FollowProgramRepository();
    _myProgramRepository = MyProgramRepository();
    _broadcastControlRepository = BroadcastControlRepository();
    _liveCommentRepository = LiveCommentRepository();
    _commentPostController = CommentPostController(
      liveCommentRepository: _liveCommentRepository,
      myProgramRepository: _myProgramRepository,
      wsCommentSender:
          ({
            required String text,
            required int vpos,
            required bool isAnonymous,
          }) {
            return _connectionSupervisor.postComment(
              text: text,
              vpos: vpos,
              isAnonymous: isAnonymous,
            );
          },
    );
    _timelineStore = TimelineStore(
      capacity: widget.initialSettings.pastCommentFetchCount.displayCapacity,
    );
    _statisticsStore = StatisticsStore();
    _sessionWsClient = _SessionWsClientAdapter(
      lvProvider: () => _currentLv,
      userSessionProvider: () => widget.userSessionStore.load(),
      programInfoResolver: _programInfoResolver,
      commentPostConnector: CommentPostWsConnector(
        userSessionProvider: () => widget.userSessionStore.load(),
      ),
      onProgramTitleResolved: (String title) {
        _programTitleNotifier.value = title;
      },
      onSupplierUserIdResolved: (String userId) {
        _supplierUserIdNotifier.value = userId;
        _userNameResolver.requestResolve(userId);
      },
      onBroadcasterNameResolved: (String? userId, String name) {
        _broadcasterNameNotifier.value = name;
        if (userId != null) {
          _userNameResolver.seedCache(userId, name);
        }
        // Issue #727 follow-up: persist `broadcasterId → name` so the NG
        // picker can render friendly tile titles for broadcasters the
        // user has previously connected to. Fire-and-forget; we do not
        // block UI on cache writes. The store's [setName] is itself a
        // no-op when either argument is empty.
        final BroadcasterNameStore? nameStore = widget.broadcasterNameStore;
        if (nameStore != null && userId != null && userId.isNotEmpty) {
          unawaited(nameStore.setName(userId, name));
        }
      },
      onBeginAtResolved: (DateTime beginAt) {
        _beginAtNotifier.value = beginAt;
      },
      onVposBaseAtResolved: (DateTime vposBaseAt) {
        _vposBaseAtNotifier.value = vposBaseAt;
      },
      // Issue #639 cause 4 / #654: programinfo が「ended」を返した放送
      // （タイムシフト）では、過去コメントを NDGR HTTP 経由で取得する。
      // viewApiUri が null なら視聴 WebSocket から取得し直してから始める。
      // 取得を始めるかどうかの判断（二重起動の防止を含む）は
      // TimeshiftFetchStarter が行う。
      onTimeshiftDetected: (Uri? viewApiUri) {
        unawaited(_timeshiftFetchStarter.onTimeshiftDetected(viewApiUri));
      },
      // Issue #1069: 番組情報が 404 でも視聴ページが使える終了番組があるため、
      // 404 のときは視聴ページを読む。番組情報と視聴ページがどちらも 404
      // なら、理由を案内する。
      // Issue #1109: 番組情報を取れないときは、視聴ページにある認証つき URL で
      // 視聴 WebSocket につなぐ。
      watchPageLookup: WatchPageWebSocketUrlResolver(
        fetchTimeout: ConnectionAttemptTimeBudget.watchPageFetch,
      ).resolve,
      onProgramNotFound: () {
        if (mounted) {
          _showProgramNotFoundDialogIfNeeded();
        }
      },
      // Issue #1064: 未ログイン（またはセッション切れ）で終了番組を開くと、
      // 番組情報が 401 になり、タイムシフトの取得を始められない。視聴ページで
      // 終了番組と分かったときは、ログインが必要だと案内する。
      onLoginRequiredForEndedProgram: () {
        if (mounted) {
          _timeshiftFetchStarter.onLoginRequired();
        }
      },
    );
    _ndgrClient = _NdgrClientAdapter(
      client: ndgr_impl.NdgrClient(),
      historyCountProvider: () => _ndgrHistoryCount,
    );
    _legacyCommentClient = _LegacyCommentClientAdapter(
      client: legacy_impl.LegacyCommentClient(
        webSocketConnector: WebSocketChannelLegacyWebSocket.connect,
      ),
    );

    _connectionSupervisor = ConnectionSupervisor(
      sessionWsClient: _sessionWsClient,
      ndgrClient: _ndgrClient,
      legacyCommentClient: _legacyCommentClient,
    );

    _timeshiftClient = NdgrTimeshiftClient();
    _timeshiftFetchController = TimeshiftFetchController(
      client: _timeshiftClient,
      onMessages: (List<AppMessage> messages) {
        // Drop messages of a program the user has already left.
        if (_timeshiftFetchStarter.acceptsMessages) {
          _timelineStore.addAll(messages);
        }
      },
      // Issue #1068: stop once older comments would only be dropped.
      remainingTimelineCapacity: () => _timelineStore.remainingCapacity,
    );
    _timeshiftFetchStarter = TimeshiftFetchStarter(
      enabled: kTimeshiftFetchEnabled,
      currentLv: () => _currentLv,
      // Issue #1017: a broadcast watched live that ended while reconnecting.
      hasStreamedLive: () =>
          _connectionSupervisor.hasStreamedSinceConnectionStart,
      status: () => _timeshiftFetchController.status,
      fetchInitial: _timeshiftFetchController.fetchInitial,
      cancelAndReset: _timeshiftFetchController.cancelAndReset,
      cancel: _timeshiftFetchController.cancel,
      // Issue #1068: a minimum, because the select screen sets the live
      // capacity again on every connect and reconnect.
      setMinimumTimelineCapacity: _timelineStore.setMinimumCapacity,
      lookUpViewUri: (String lv) async => _timeshiftViewUriResolver.resolve(
        lv: lv,
        userSession: await widget.userSessionStore.load(),
      ),
      onUnsupported: _showTimeshiftUnsupportedDialogIfNeeded,
    );

    if (widget.foregroundServiceManager != null) {
      _foregroundServiceController = ForegroundServiceController(
        foregroundServiceManager: widget.foregroundServiceManager!,
        connectionSupervisor: _connectionSupervisor,
        programTitleNotifier: _programTitleNotifier,
        // Issue #739: read the live "grace on broadcast-end" preference at
        // the moment the controller decides whether to grace.
        playRemainingAfterEnded: () => _playRemainingAfterEndedNotifier.value,
      );
      _appLifecycleListener = AppLifecycleListener(
        onResume: _foregroundServiceController!.onAppResumed,
      );
      _autoExtendBackground = AutoExtendBackground(
        isServiceRunning: widget.foregroundServiceManager!.running,
        alerts: const AutoExtendAlertChannel(),
      );
    }

    _ndgrMessageSubscription = _ndgrClient.messages.listen((
      AppMessage message,
    ) {
      // Silent timestamp update — for a new comment, `_ingestLiveMessage`
      // below already triggers a rebuild of CommentScreen (via
      // `_timelineStore.add` / `_statisticsStore.recordComment` and the
      // ListenableBuilder in select_screen), so the StatusBar's `最終受信`
      // text picks up the fresh value without an extra supervisor-level
      // notify (which would re-run wakelock / auto-save plumbing per
      // comment). Duplicates re-delivered on reconnect trigger no rebuild;
      // the value is shown on the next new comment or status change.
      _connectionSupervisor.recordReceivedAt(notify: false);
      _ingestLiveMessage(message);
    });
    _legacyMessageSubscription = _legacyCommentClient.messages.listen((
      AppMessage message,
    ) {
      _connectionSupervisor.recordReceivedAt(notify: false);
      _ingestLiveMessage(message);
    });
    _ndgrViewerCountSubscription = _ndgrClient.viewerCounts.listen(
      _statisticsStore.updateViewerCount,
    );

    // Subscribe to App Links so the OIDC callback delivered by Android
    // after the user returns from the browser is routed into the
    // OAuthBffAuthService. Idempotent inside the controller; safe even
    // if the OAuth login entry point is hidden (the flow simply never
    // gets triggered, and no callback arrives).
    unawaited(widget.oauthAuthController.attach());
  }

  /// Adds a live (NDGR / legacy) comment to the timeline and counts it in
  /// the statistics only when the timeline accepted it as new.
  ///
  /// The NDGR stream re-delivers recent history comments after every
  /// reconnect; [TimelineStore.add] drops those by id, and gating
  /// [StatisticsStore.recordComment] on its result keeps the
  /// "総コメント数" display from being inflated (Issue #1034).
  void _ingestLiveMessage(AppMessage message) {
    if (_timelineStore.add(message)) {
      _statisticsStore.recordComment(message);
    }
  }

  /// 「タイムシフト未対応」ダイアログを出す。
  ///
  /// [kTimeshiftFetchEnabled] を `false`（緊急停止）にしたときだけ使う。
  /// 今回の接続でライブとして視聴していた場合は出さない、同じ lv では
  /// 1 度だけ、などの条件は [_showProgramNoticeDialogIfNeeded] を参照。
  void _showTimeshiftUnsupportedDialogIfNeeded() {
    _showProgramNoticeDialogIfNeeded(
      dialogKey: const Key('timeshift-unsupported-dialog'),
      confirmKey: const Key('timeshift-unsupported-dialog-confirm'),
      title: AppStrings.timeshift.unsupportedDialogTitle,
      body: AppStrings.timeshift.unsupportedDialogBody,
      confirmLabel: AppStrings.timeshift.unsupportedDialogConfirm,
    );
  }

  /// Issue #1069: 番組情報と視聴ページがどちらも 404（その ID の番組が
  /// 無い）のときに、理由を案内する。
  ///
  /// 同じ lv では 1 度だけ、などの条件は [_showProgramNoticeDialogIfNeeded] と
  /// 共通にする（番組が無ければタイムシフトの案内は出ないため、提示済みの
  /// 記録を共有しても重ならない）。
  void _showProgramNotFoundDialogIfNeeded() {
    _showProgramNoticeDialogIfNeeded(
      dialogKey: const Key('program-not-found-dialog'),
      confirmKey: const Key('program-not-found-dialog-confirm'),
      title: AppStrings.connection.programNotFoundDialogTitle,
      body: AppStrings.connection.programNotFoundDialogBody,
      confirmLabel: AppStrings.connection.programNotFoundDialogConfirm,
    );
  }

  /// 番組の案内ダイアログを出す共通の本体。
  /// [_showTimeshiftUnsupportedDialogIfNeeded]、
  /// [_showProgramNotFoundDialogIfNeeded] から呼ばれる。
  ///
  /// 出してよいかの判定と「提示済み」の記録は [ProgramNoticeDialogGate] が行う
  /// （出さない条件もそちらを参照）。
  ///
  /// Navigator がまだ使えないときも出さない。このときは lv を「提示済み」と
  /// して記録したうえで、内部構造を露出しないログだけ残して抜ける
  /// （`AGENTS.md` の「Optional Reference Two-Stage Fallback」方針）。
  void _showProgramNoticeDialogIfNeeded({
    required Key dialogKey,
    required Key confirmKey,
    required String title,
    required String body,
    required String confirmLabel,
  }) {
    if (!_programNoticeDialogGate.tryAcquire(
      lv: _currentLv,
      hasStreamedLive: _connectionSupervisor.hasStreamedSinceConnectionStart,
    )) {
      return;
    }

    final NavigatorState? navigator = _navigatorKey.currentState;
    if (navigator == null || !navigator.mounted) {
      log('Skipped program notice dialog (no navigator yet)', name: 'App');
      return;
    }

    // ダイアログの非同期表示中に lv が切り替わっても問題ないよう、
    // 状態は引数経由で閉じ込める。表示失敗時は黙ってスキップ。
    unawaited(
      showDialog<void>(
        context: navigator.context,
        builder: (BuildContext dialogContext) {
          return AlertDialog(
            key: dialogKey,
            title: Text(title),
            content: Text(body),
            actions: <Widget>[
              TextButton(
                key: confirmKey,
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(confirmLabel),
              ),
            ],
          );
        },
      ).catchError((Object error, StackTrace stackTrace) {
        log(
          'Failed to present program notice dialog',
          name: 'App',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  @override
  void dispose() {
    _appLifecycleListener?.dispose();
    _autoExtendBackground?.dispose();
    _foregroundServiceController?.dispose();
    unawaited(_ndgrMessageSubscription.cancel());
    unawaited(_legacyMessageSubscription.cancel());
    unawaited(_ndgrViewerCountSubscription.cancel());
    _connectionSupervisor.dispose();
    unawaited(_sessionWsClient.dispose());
    unawaited(_ndgrClient.dispose());
    unawaited(_legacyCommentClient.dispose());
    _timelineStore.dispose();
    _statisticsStore.dispose();
    _userNameResolver.dispose();
    _broadcasterEmbedResolver.dispose();
    // Dispose the CommentPostController before its dependencies so any
    // in-flight postComment / ensureBroadcasterStatus future sees the
    // disposed flag before we close the underlying HttpClients.
    _commentPostController.dispose();
    // Stop acting on view URI lookups that are still running.
    _timeshiftFetchStarter.dispose();
    _timeshiftFetchController.dispose();
    _timeshiftClient.dispose();
    _followProgramRepository.dispose();
    _myProgramRepository.dispose();
    _broadcastControlRepository.dispose();
    _liveCommentRepository.dispose();
    _programTitleNotifier.dispose();
    _broadcasterNameNotifier.dispose();
    _supplierUserIdNotifier.dispose();
    _beginAtNotifier.dispose();
    _vposBaseAtNotifier.dispose();
    _themeModeNotifier
      ..removeListener(_onThemeModeChanged)
      ..dispose();
    _playRemainingAfterEndedNotifier.dispose();
    _androidTtsAvailability.dispose();
    _recentBroadcastStatsHolder.dispose();
    // Detach the App Links listener and close the OAuth BFF http.Client.
    // dispose() returns a Future but State.dispose() is sync — the
    // teardown is fire-and-forget at app shutdown, which is safe because
    // the process is about to be torn down by Android.
    unawaited(widget.oauthAuthController.dispose());
    super.dispose();
  }

  void _onThemeModeChanged() {
    setState(() {});
  }

  /// The user stopped the connection, which also leaves the comment screen.
  Future<void> _onUserStopped() {
    _openedLv = null;
    return _timeshiftFetchStarter.onUserStopped();
  }

  Future<void> _prepareConnection(String lv, AppSettings settings) async {
    final bool isReconnect = _openedLv == lv;
    _openedLv = lv;
    _currentLv = lv;
    // Issue #654: 別の番組へ切り替えたら、前の番組のタイムシフト取得を止めて
    // 状態を戻す（同じ番組への再接続では、取得済みの状態を保つ）。
    unawaited(_timeshiftFetchStarter.onProgramChanged(lv));
    // 異なる lv へ切り替わったタイミングでタイムシフト関連ダイアログの
    // 提示履歴をリセットし、次回の検出で再度ユーザに案内できるようにする。
    _programNoticeDialogGate.onProgramChanged(lv);
    // Issue #1064: 開き直すあいだに番組が終わっていることがあるため、
    // 「終了番組ではない」と分かった記録は、番組を開くたびに忘れる。
    _programInfoResolver.forgetWatchPageChecks();
    if (!isReconnect) {
      _programTitleNotifier.value = null;
      _broadcasterNameNotifier.value = null;
      _beginAtNotifier.value = null;
      _vposBaseAtNotifier.value = null;
    }
    // Cleared on a reconnect too: SelectScreen binds the nicknames and colors
    // to a broadcaster when the ID arrives, which an unchanged value would not
    // tell it.
    _supplierUserIdNotifier.value = null;
    _ndgrHistoryCount = settings.pastCommentFetchCount.historyCount;
    // TimelineStore の capacity は _SelectScreen 側が接続開始 / 再接続の直前に
    // pastCommentFetchCount.displayCapacity で更新する。ここで二重に呼ぶと
    // 責務が分散するため、本メソッドでは NDGR 取得数の更新に専念する。
    // 統計のリセットは、TimelineStore.clear() と必ず同時に行う必要がある
    // （ライブコメントは TimelineStore が新規と判定したときだけ数えるため。
    // Issue #1034）。そのため _SelectScreen 側の lv 切り替え時の clear と
    // 一緒に行う。同じ lv への手動再接続では、どちらも行わない。
    await _forgetProgramNoticeIfLoginChanged();
  }

  /// Issue #1064: ログイン状態（user_session）が前回の接続準備から変わって
  /// いたら、番組の案内を出した lv の記録を消す。読み込みに失敗した
  /// ときは何もしない（記録が残るだけで、接続は続けられる）。
  Future<void> _forgetProgramNoticeIfLoginChanged() async {
    // user_session の値そのものは渡さず、ハッシュだけを渡す。
    final int sessionKey;
    try {
      sessionKey = (await widget.userSessionStore.load()).hashCode;
    } on Object catch (error) {
      log('Failed to read the login state: ${error.runtimeType}', name: 'App');
      return;
    }
    _programNoticeDialogGate.onLoginStateChecked(sessionKey);
  }

  @override
  Widget build(BuildContext context) {
    final AppThemeMode currentMode = _themeModeNotifier.value;
    return WithForegroundTask(
      child: ExtensionScope(
        registry: _extensionRegistry,
        child: OAuthAuthScope(
          controller: widget.oauthAuthController,
          child: MaterialApp(
            title: 'comerune',
            theme: AppTheme.themeDataFor(currentMode),
            darkTheme: currentMode == AppThemeMode.system
                ? AppTheme.themeDataFor(AppThemeMode.dark)
                : null,
            themeMode: currentMode == AppThemeMode.system
                ? ThemeMode.system
                : ThemeMode.light,
            navigatorKey: _navigatorKey,
            home: SelectScreen(
              connectionSupervisor: _connectionSupervisor,
              timelineStore: _timelineStore,
              statisticsStore: _statisticsStore,
              settingsStore: widget.settingsStore,
              initialSettings: widget.initialSettings,
              onPrepareConnection: _prepareConnection,
              userSessionStore: widget.userSessionStore,
              programTitleNotifier: _programTitleNotifier,
              userNameResolution: UserNameResolution(
                resolve: _userNameResolver.getCachedName,
                requestResolve: _userNameResolver.requestResolve,
                seedCache: _userNameResolver.seedCache,
                listenable: _userNameResolver,
              ),
              broadcasterNameNotifier: _broadcasterNameNotifier,
              supplierUserIdNotifier: _supplierUserIdNotifier,
              beginAtNotifier: _beginAtNotifier,
              vposBaseAtNotifier: _vposBaseAtNotifier,
              commentLogWriter: widget.commentLogWriter,
              themeModeNotifier: _themeModeNotifier,
              followProgramRepository: _followProgramRepository,
              myProgramRepository: _myProgramRepository,
              broadcastControlRepository: _broadcastControlRepository,
              broadcastExtensionGuard: _broadcastExtensionGuard,
              autoExtendBackground: _autoExtendBackground,
              userAttributeStore: widget.userAttributeStore,
              broadcasterNgStore: widget.broadcasterNgStore,
              broadcasterNameStore: widget.broadcasterNameStore,
              recentBroadcastStatsHolder: _recentBroadcastStatsHolder,
              broadcastHistoryStore: widget.broadcastHistoryStore,
              commentPostController: _commentPostController,
              timeshiftFetchController: _timeshiftFetchController,
              timeshiftUnavailableReason:
                  _timeshiftFetchStarter.unavailableReason,
              onUserStopped: _onUserStopped,
              androidTtsAvailability: _androidTtsAvailability,
              broadcasterEmbedResolver: _broadcasterEmbedResolver,
              playRemainingAfterEndedSink: _playRemainingAfterEndedNotifier,
              // Issue #739: when the comment screen finishes draining its speech
              // queue inside the grace window, signal the FGS controller so its
              // parallel grace timer can end early too instead of waiting out
              // the full 30 s. No-op when the FGS controller is not configured.
              onSpeechGraceEnded:
                  _foregroundServiceController?.notifyQueueDrained,
              versionUpdateChecker: widget.versionUpdateChecker,
              updatePromptStore: widget.updatePromptStore,
            ),
          ),
        ),
      ),
    );
  }
}

/// Gives tests the private adapter, with fakes for what it talks to.
@visibleForTesting
reconnect.SessionWsClient createSessionWsClientAdapterForTest({
  required String Function() lvProvider,
  required ProgramInfoResolver programInfoResolver,
  required CommentPostWsConnector commentPostConnector,
  session_impl.SessionWsChannelFactory? sessionChannelFactory,
  required Future<String> Function() userSessionProvider,
  void Function()? onProgramNotFound,
  void Function()? onLoginRequiredForEndedProgram,
  ProgramInfoWatchPageLookup? watchPageLookup,
  void Function(Uri? viewApiUri)? onTimeshiftDetected,
  void Function(String title)? onProgramTitleResolved,
  void Function(String userId)? onSupplierUserIdResolved,
  void Function(String? userId, String name)? onBroadcasterNameResolved,
  void Function(DateTime beginAt)? onBeginAtResolved,
  void Function(DateTime vposBaseAt)? onVposBaseAtResolved,
}) => _SessionWsClientAdapter(
  lvProvider: lvProvider,
  userSessionProvider: userSessionProvider,
  programInfoResolver: programInfoResolver,
  commentPostConnector: commentPostConnector,
  sessionChannelFactory: sessionChannelFactory,
  onProgramNotFound: onProgramNotFound,
  onLoginRequiredForEndedProgram: onLoginRequiredForEndedProgram,
  watchPageLookup: watchPageLookup,
  onTimeshiftDetected: onTimeshiftDetected,
  onProgramTitleResolved: onProgramTitleResolved,
  onSupplierUserIdResolved: onSupplierUserIdResolved,
  onBroadcasterNameResolved: onBroadcasterNameResolved,
  onBeginAtResolved: onBeginAtResolved,
  onVposBaseAtResolved: onVposBaseAtResolved,
);

class _SessionWsClientAdapter implements reconnect.SessionWsClient {
  _SessionWsClientAdapter({
    required String Function() lvProvider,
    required Future<String> Function() userSessionProvider,
    required ProgramInfoResolver programInfoResolver,
    required CommentPostWsConnector commentPostConnector,
    session_impl.SessionWsChannelFactory? sessionChannelFactory,
    void Function(String title)? onProgramTitleResolved,
    void Function(String userId)? onSupplierUserIdResolved,
    void Function(String? userId, String name)? onBroadcasterNameResolved,
    void Function(DateTime beginAt)? onBeginAtResolved,
    void Function(DateTime vposBaseAt)? onVposBaseAtResolved,
    void Function(Uri? viewApiUri)? onTimeshiftDetected,
    ProgramInfoWatchPageLookup? watchPageLookup,
    void Function()? onProgramNotFound,
    void Function()? onLoginRequiredForEndedProgram,
  }) : _lvProvider = lvProvider,
       _userSessionProvider = userSessionProvider,
       _programInfoResolver = programInfoResolver,
       _commentPostConnector = commentPostConnector,
       _sessionChannelFactory = sessionChannelFactory,
       _onProgramTitleResolved = onProgramTitleResolved,
       _onSupplierUserIdResolved = onSupplierUserIdResolved,
       _onBroadcasterNameResolved = onBroadcasterNameResolved,
       _onBeginAtResolved = onBeginAtResolved,
       _onVposBaseAtResolved = onVposBaseAtResolved,
       _onTimeshiftDetected = onTimeshiftDetected,
       _watchPageLookup = watchPageLookup,
       _onProgramNotFound = onProgramNotFound,
       _onLoginRequiredForEndedProgram = onLoginRequiredForEndedProgram;

  final String Function() _lvProvider;
  final Future<String> Function() _userSessionProvider;
  final ProgramInfoResolver _programInfoResolver;
  final CommentPostWsConnector _commentPostConnector;

  /// `null` uses the real WebSocket.
  final session_impl.SessionWsChannelFactory? _sessionChannelFactory;
  final void Function(String title)? _onProgramTitleResolved;
  final void Function(String userId)? _onSupplierUserIdResolved;
  final void Function(String? userId, String name)? _onBroadcasterNameResolved;
  final void Function(DateTime beginAt)? _onBeginAtResolved;
  final void Function(DateTime vposBaseAt)? _onVposBaseAtResolved;
  final void Function(Uri? viewApiUri)? _onTimeshiftDetected;

  /// Reads the watch page when programinfo fails: to tell why (Issue #1069),
  /// and to get the WebSocket URL for the fallback (Issue #1109).
  final ProgramInfoWatchPageLookup? _watchPageLookup;
  final void Function()? _onProgramNotFound;

  /// Called when programinfo answers 401 for an ended program (Issue #1064).
  final void Function()? _onLoginRequiredForEndedProgram;
  final StreamController<reconnect.SessionWsEvent> _eventsController =
      StreamController<reconnect.SessionWsEvent>.broadcast();

  session_impl.SessionWsClient? _activeClient;
  StreamSubscription<session_impl.SessionWsEvent>? _activeSubscription;
  Completer<reconnect.SessionEndpoints>? _pendingEndpointsCompleter;
  reconnect.SessionWsConnectException? _lastSessionFailure;

  /// Advances on every [disconnect]: when the connection stops or ends, and
  /// at the start of every [connectAndResolveEndpoints]. A program info
  /// lookup that finishes after that belongs to an attempt nobody waits for
  /// any more, maybe for another program, so its results are dropped
  /// (Issue #1048).
  int _attemptGeneration = 0;

  @override
  Stream<reconnect.SessionWsEvent> get events => _eventsController.stream;

  @override
  Future<reconnect.SessionEndpoints> connectAndResolveEndpoints() async {
    // Read before waiting: another attempt or a stop that comes in during
    // the wait must make this attempt the replaced one.
    final Future<void> disconnected = disconnect();
    final int attempt = _attemptGeneration;
    await disconnected;

    final String lv = _lvProvider();
    if (lv.isEmpty) {
      throw StateError('lv is empty');
    }
    // Throws when this attempt was replaced or the user opened another
    // program, before any result reaches the screen (Issue #1048). The
    // supervisor ignores the failure of a replaced connection.
    void throwIfSuperseded() {
      if (attempt != _attemptGeneration || _lvProvider() != lv) {
        throw const reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.connectFailed,
          cause: 'Connection attempt was superseded',
        );
      }
    }

    // Try N Air approach: programinfo API → viewUri directly.
    // Even if viewUri resolution fails (e.g. rooms missing), the exception
    // may carry the program title so we emit it for the fallback path.
    // We attempt this even without user_session — the API may return the
    // title (and possibly viewUri) for public broadcasts without auth.
    final String userSession = await _userSessionProvider();
    throwIfSuperseded();
    // One attempt reads the watch page at most once, so that it stays within
    // [ConnectionAttemptTimeBudget]: the fallback below uses the page that the
    // program info lookup has read.
    final ProgramInfoWatchPageLookup? watchPageLookup = _watchPageLookup;
    Future<WatchPageWebSocketUrlResult>? watchPage;
    Future<WatchPageWebSocketUrlResult> readWatchPageOnce({
      required String lv,
      required String userSession,
    }) => watchPage ??= watchPageLookup!(lv: lv, userSession: userSession);

    // Reported instead of the fallback's own failure (Issue #1035).
    reconnect.SessionWsConnectFailureKind? permanentFailureKind;
    String? programInfoTitle;
    try {
      final ProgramInfo programInfo = await _programInfoResolver.resolve(
        lv: lv,
        userSession: userSession,
        watchPageLookup: watchPageLookup == null ? null : readWatchPageOnce,
      );
      throwIfSuperseded();
      // Notify callbacks in dependency order:
      //   1. title — no dependencies, shown first in the UI header.
      //   2. beginAt — no dependencies, enables elapsed-time display
      //      as soon as comments start arriving.
      //   3. vposBaseAt — no dependencies; authoritative reference for
      //      comment vpos (Issue #465). Emitted adjacent to beginAt so
      //      the comment-post pipeline sees both at once and does not
      //      fall back to beginAt for a frame when both are available.
      //   4. broadcasterName — emitted even when supplierUserId is absent.
      //      If supplierUserId exists, this also seeds the name cache so
      //      the subsequent supplierUserId callback can skip a redundant
      //      HTTP resolve.
      //   5. supplierUserId — triggers name resolution; the cache is
      //      already warm if broadcasterName was available.
      if (programInfo.title != null) {
        _onProgramTitleResolved?.call(programInfo.title!);
      }
      if (programInfo.beginAt != null) {
        _onBeginAtResolved?.call(programInfo.beginAt!);
      }
      if (programInfo.vposBaseAt != null) {
        _onVposBaseAtResolved?.call(programInfo.vposBaseAt!);
      }
      if (programInfo.broadcasterName != null) {
        _onBroadcasterNameResolved?.call(
          programInfo.supplierUserId,
          programInfo.broadcasterName!,
        );
      }
      if (programInfo.supplierUserId != null) {
        _onSupplierUserIdResolved?.call(programInfo.supplierUserId!);
      }
      // Issue #639 cause 2: for ended broadcasts (timeshift) notify the
      // caller so they can route fetching through the NDGR timeshift HTTP
      // flow. The view URI may be `null` here because ended broadcasts can
      // return `rooms=[]` (Issue #654).
      if (programInfo.isTimeshift) {
        _onTimeshiftDetected?.call(programInfo.viewUri);
      }
      appDebugLog(
        '[SessionWsClientAdapter] Resolved NDGR endpoint via programinfo API '
        '(status: ${programInfo.programStatus?.name ?? 'unknown'})',
      );
      // Issue #639 follow-up: when the broadcast is already ended,
      // short-circuit the live NDGR streaming path. Both
      // `NdgrClient` (live) and `NdgrTimeshiftClient` (HTTP) would
      // otherwise race on the same viewUri — independent HttpClient
      // instances, same host, same query shape — which risks:
      //   - server-side rate limits (HTTP 429) on duplicated fetches
      //   - contradictory UI state (`ndgrStreamFailed` snackbar while
      //     timeshift panel shows a different error classification)
      //   - wasted bandwidth for the ~N00 ms until the live path
      //     receives the ended signal on its first chunk
      // Throwing `broadcastEnded` routes ConnectionSupervisor directly
      // to `ConnectionStatus.ended` via `endBroadcast()` without
      // attempting to stream. The timeshift fetch started via
      // `onTimeshiftDetected` above continues independently.
      if (programInfo.isTimeshift) {
        throw const reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.broadcastEnded,
        );
      }
      // The resolver guarantees a viewUri for non-ended programs. Guard
      // anyway so a contract break falls back to the WebSocket handshake
      // below instead of crashing.
      final Uri? viewUri = programInfo.viewUri;
      if (viewUri == null) {
        throw ProgramInfoResolveException(
          'Program info returned no viewUri for a non-ended program',
          title: programInfo.title,
        );
      }
      return reconnect.SessionEndpoints(ndgrViewApiUri: viewUri);
    } on reconnect.SessionWsConnectException {
      // Re-throw our own signalling exception so it is not swallowed by
      // the broad fallback handlers below. ConnectionSupervisor maps
      // `broadcastEnded` into `endBroadcast()` directly.
      rethrow;
    } on ProgramInfoResolveException catch (error) {
      throwIfSuperseded();
      programInfoTitle = error.title;
      if (programInfoTitle != null) {
        _onProgramTitleResolved?.call(programInfoTitle);
      }
      if (error.broadcasterName != null) {
        _onBroadcasterNameResolved?.call(null, error.broadcasterName!);
      }
      // Issue #1069: tell the user why nothing arrives. No program has this
      // ID, so the WebSocket fallback below is not tried (Issue #1035).
      if (error.programNotFound) {
        _onProgramNotFound?.call();
        appDebugLog('[SessionWsClientAdapter] No program has this ID');
        throw reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.programNotFound,
          cause: error,
        );
      }
      // Issue #1064: the program has ended and its comments need a login.
      // Ask the user to log in, and end the connection as for any ended
      // program instead of trying the live WebSocket.
      if (error.loginRequiredForEndedProgram) {
        if (_lvProvider() == lv) {
          _onLoginRequiredForEndedProgram?.call();
        }
        appDebugLog(
          '[SessionWsClientAdapter] programinfo needs a login for an ended '
          'program',
        );
        throw const reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.broadcastEnded,
        );
      }
      permanentFailureKind = error.permanentFailureKind;
      appDebugLog(
        '[SessionWsClientAdapter] programinfo resolution failed, '
        'falling back to WebSocket: $error',
      );
    } on Object catch (error) {
      // Log only the type: the message can contain the response body
      // (FormatException) or the URL (HttpException).
      appDebugLog(
        '[SessionWsClientAdapter] Unexpected error during programinfo '
        'resolution, falling back to WebSocket: ${error.runtimeType}',
      );
      throwIfSuperseded();
    }

    // Fallback: the WebSocket handshake. The server refuses a URL that has
    // only the program ID, so the watch page's authenticated URL is used
    // (Issue #1109). Without one, the ID-only URL is still tried, and its
    // failure is handled as before.
    Uri? webSocketUrl;
    if (watchPageLookup != null) {
      final WatchPageWebSocketUrlResult page = await readWatchPageOnce(
        lv: lv,
        userSession: userSession,
      );
      throwIfSuperseded();
      // Without a login, programinfo tells nothing about the program, but the
      // page does.
      final String? pageTitle = page.programTitle;
      if (programInfoTitle == null && pageTitle != null) {
        _onProgramTitleResolved?.call(pageTitle);
      }
      // The user ID is left out: it also decides whose nicknames and colors
      // are saved, which the name alone does not.
      if (page.broadcasterName != null) {
        _onBroadcasterNameResolved?.call(null, page.broadcasterName!);
      }
      if (page.programEnded) {
        // As for an ended program that programinfo does know.
        _onTimeshiftDetected?.call(null);
        throw const reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.broadcastEnded,
        );
      }
      // Not for an ended program: the screen counts up to when it was opened.
      if (page.beginAt != null) {
        _onBeginAtResolved?.call(page.beginAt!);
      }
      if (page.vposBaseAt != null) {
        _onVposBaseAtResolved?.call(page.vposBaseAt!);
      }
      webSocketUrl = page.url;
      appDebugLog(
        '[SessionWsClientAdapter] watch page for the fallback: '
        '${page.status.name}',
      );
      if (webSocketUrl != null) {
        // The page lets this user watch, so a failure from here on is not
        // about the login or the right to watch.
        permanentFailureKind = null;
      }
    }
    final session_impl.SessionWsClient client = session_impl.SessionWsClient(
      lv: lv,
      webSocketUri: webSocketUrl,
      channelFactory: _sessionChannelFactory,
      connectHeaders: webSocketUrl == null || userSession.trim().isEmpty
          ? null
          : <String, String>{
              'Cookie': 'user_session=$userSession',
              'X-Niconico-Session': userSession,
            },
    );
    final Completer<reconnect.SessionEndpoints> completer =
        Completer<reconnect.SessionEndpoints>();

    _activeClient = client;
    _pendingEndpointsCompleter = completer;
    _lastSessionFailure = null;
    _activeSubscription = client.events.listen(
      (session_impl.SessionWsEvent event) {
        _handleClientEvent(event, completer);
      },
      onError: (Object error, StackTrace stackTrace) {
        final reconnect.SessionWsConnectException failure =
            reconnect.SessionWsConnectException(
              reconnect.SessionWsConnectFailureKind.connectFailed,
              cause: error,
            );
        _recordSessionFailure(failure);
        _completeEndpointError(completer, failure, stackTrace: stackTrace);
      },
    );

    await client.connect();
    try {
      return await completer.future;
    } on reconnect.SessionWsConnectException catch (error) {
      // What the server said on the WebSocket is newer than what programinfo
      // answered, so it wins.
      if (permanentFailureKind == null ||
          error.kind == reconnect.SessionWsConnectFailureKind.broadcastEnded ||
          error.kind ==
              reconnect.SessionWsConnectFailureKind.unknownDisconnectReason) {
        rethrow;
      }
      throw reconnect.SessionWsConnectException(
        permanentFailureKind,
        cause: error.cause,
      );
    }
  }

  @override
  Future<void> disconnect() async {
    _attemptGeneration += 1;
    final StreamSubscription<session_impl.SessionWsEvent>? subscription =
        _activeSubscription;
    _activeSubscription = null;
    await subscription?.cancel();

    final Completer<reconnect.SessionEndpoints>? completer =
        _pendingEndpointsCompleter;
    _pendingEndpointsCompleter = null;
    final reconnect.SessionWsConnectException? lastFailure =
        _lastSessionFailure;
    _lastSessionFailure = null;
    if (completer != null && !completer.isCompleted) {
      _completeEndpointError(
        completer,
        lastFailure ??
            const reconnect.SessionWsConnectException(
              reconnect.SessionWsConnectFailureKind.connectFailed,
              cause: 'Session WS disconnected before endpoint resolution',
            ),
      );
    }

    final session_impl.SessionWsClient? client = _activeClient;
    _activeClient = null;
    if (client != null) {
      await client.dispose();
    }
  }

  @override
  Future<reconnect.CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  }) {
    final int attempt = _attemptGeneration;
    return _commentPostConnector.post(
      lv: _lvProvider(),
      text: text,
      vpos: vpos,
      isAnonymous: isAnonymous,
      current: _activeClient,
      adoptClient: (session_impl.SessionWsClient client) =>
          _adoptCommentPostClient(client, attempt: attempt),
    );
  }

  /// Makes the comment-only client opened by [_commentPostConnector] the
  /// active client, so [disconnect] disposes it, and logs its errors.
  ///
  /// Throws when the connection was replaced or stopped since the post began
  /// ([attempt]): the active client then belongs to the newer attempt, and the
  /// post must leave it alone (Issue #1036).
  Future<void> _adoptCommentPostClient(
    session_impl.SessionWsClient client, {
    required int attempt,
  }) async {
    if (attempt != _attemptGeneration) {
      throw StateError('The connection changed while a post was opening');
    }
    final StreamSubscription<session_impl.SessionWsEvent>? previous =
        _activeSubscription;
    _activeClient = client;
    _activeSubscription = client.events.listen((
      session_impl.SessionWsEvent event,
    ) {
      if (event.error != null || event.errorDetail != null) {
        // The raw error can embed the WebSocket URL with its token query;
        // errorDetail.toString() is already sanitized.
        final Object? error = event.error;
        final String errorText = error == null
            ? ''
            : ' error='
                  '${session_impl.SessionWsLogSanitizer.sanitizeText('$error')}';
        appDebugLog(
          '[SessionWsClientAdapter] WS event: ${event.type.name}'
          '${event.errorDetail != null ? ' detail=${event.errorDetail}' : ''}'
          '$errorText',
        );
      }
    });
    await previous?.cancel();
  }

  Future<void> dispose() async {
    await disconnect();
    _programInfoResolver.dispose();
    await _eventsController.close();
  }

  void _handleClientEvent(
    session_impl.SessionWsEvent event,
    Completer<reconnect.SessionEndpoints> completer,
  ) {
    switch (event.type) {
      case session_impl.SessionWsEventType.connected:
      case session_impl.SessionWsEventType.debugLog:
        break;
      case session_impl.SessionWsEventType.ndgrEndpointResolved:
        final Uri? uri = Uri.tryParse(event.ndgrViewUri ?? '');
        if (uri == null) {
          final reconnect.SessionWsConnectException
          failure = reconnect.SessionWsConnectException(
            reconnect.SessionWsConnectFailureKind.endpointParseFailed,
            cause:
                'Invalid NDGR endpoint URI: ${event.ndgrViewUri ?? '(empty)'}',
          );
          _recordSessionFailure(failure);
          _completeEndpointError(completer, failure);
          break;
        }
        if (!completer.isCompleted) {
          completer.complete(reconnect.SessionEndpoints(ndgrViewApiUri: uri));
        }
        break;
      case session_impl.SessionWsEventType.legacyEndpointResolved:
        final Uri? uri = Uri.tryParse(event.legacyWebSocketUrl ?? '');
        if (uri == null) {
          final reconnect.SessionWsConnectException
          failure = reconnect.SessionWsConnectException(
            reconnect.SessionWsConnectFailureKind.endpointParseFailed,
            cause:
                'Invalid legacy endpoint URI: ${event.legacyWebSocketUrl ?? '(empty)'}',
          );
          _recordSessionFailure(failure);
          _completeEndpointError(completer, failure);
          break;
        }
        if (!completer.isCompleted) {
          completer.complete(reconnect.SessionEndpoints(legacyWsUrl: uri));
        }
        break;
      case session_impl.SessionWsEventType.disconnected:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.connectFailed,
        );
        _recordSessionFailure(failure);
        _completeEndpointError(completer, failure);
        _emitSessionEvent(
          const reconnect.SessionWsEvent(
            reconnect.SessionWsEventType.disconnected,
          ),
        );
        break;
      case session_impl.SessionWsEventType.broadcastEnded:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.broadcastEnded,
        );
        _recordSessionFailure(failure);
        _completeEndpointError(completer, failure);
        _emitSessionEvent(
          const reconnect.SessionWsEvent(
            reconnect.SessionWsEventType.broadcastEnded,
          ),
        );
        break;
      case session_impl.SessionWsEventType.failed:
      case session_impl.SessionWsEventType.error:
        final reconnect.SessionWsConnectException failure = _failureFromEvent(
          event,
          fallbackKind: reconnect.SessionWsConnectFailureKind.connectFailed,
        );
        _recordSessionFailure(failure);
        if (completer.isCompleted) {
          final bool isUnknownReason =
              failure.kind ==
              reconnect.SessionWsConnectFailureKind.unknownDisconnectReason;
          _emitSessionEvent(
            reconnect.SessionWsEvent(
              isUnknownReason
                  ? reconnect.SessionWsEventType.unknownDisconnectReason
                  : reconnect.SessionWsEventType.disconnected,
            ),
          );
        } else {
          _completeEndpointError(
            completer,
            failure,
            stackTrace: event.stackTrace,
          );
        }
        break;
    }
  }

  void _completeEndpointError(
    Completer<reconnect.SessionEndpoints> completer,
    Object error, {
    StackTrace? stackTrace,
  }) {
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }

  void _emitSessionEvent(reconnect.SessionWsEvent event) {
    if (_eventsController.isClosed) {
      return;
    }
    _eventsController.add(event);
  }

  void _recordSessionFailure(reconnect.SessionWsConnectException failure) {
    _lastSessionFailure = failure;
  }

  reconnect.SessionWsConnectException _failureFromEvent(
    session_impl.SessionWsEvent event, {
    required reconnect.SessionWsConnectFailureKind fallbackKind,
  }) {
    return _mapSessionErrorCodeToConnectException(
      event.errorCode,
      fallbackKind: fallbackKind,
      cause: _eventCause(event),
    );
  }

  Object? _eventCause(session_impl.SessionWsEvent event) {
    final session_impl.SessionWsErrorDetail? errorDetail = event.errorDetail;
    if (errorDetail != null) {
      return errorDetail.cause ?? errorDetail.toString();
    }

    return event.error ?? event.debugMessage;
  }

  reconnect.SessionWsConnectException _mapSessionErrorCodeToConnectException(
    session_impl.SessionWsErrorCode? errorCode, {
    required reconnect.SessionWsConnectFailureKind fallbackKind,
    Object? cause,
  }) {
    switch (errorCode) {
      case session_impl.SessionWsErrorCode.endpointResolveFailed:
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.endpointResolveTimeout,
          cause:
              cause ??
              _defaultCauseForKind(
                reconnect.SessionWsConnectFailureKind.endpointResolveTimeout,
              ),
        );
      case session_impl.SessionWsErrorCode.connectFailed:
      case session_impl.SessionWsErrorCode.keepaliveResponseFailed:
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.connectFailed,
          cause:
              cause ??
              _defaultCauseForKind(
                reconnect.SessionWsConnectFailureKind.connectFailed,
              ),
        );
      case session_impl.SessionWsErrorCode.unknownBroadcastEndEvent:
        // The cause reaches the screen in debug mode, so the reason, which the
        // server chooses, is only logged (Issue #1037).
        return reconnect.SessionWsConnectException(
          reconnect.SessionWsConnectFailureKind.unknownDisconnectReason,
          cause: _defaultCauseForKind(
            reconnect.SessionWsConnectFailureKind.unknownDisconnectReason,
          ),
        );
      case null:
        return reconnect.SessionWsConnectException(
          fallbackKind,
          cause: cause ?? _defaultCauseForKind(fallbackKind),
        );
    }
  }

  String _defaultCauseForKind(reconnect.SessionWsConnectFailureKind kind) {
    switch (kind) {
      case reconnect.SessionWsConnectFailureKind.connectFailed:
        return 'Session WS connection failed';
      case reconnect.SessionWsConnectFailureKind.endpointResolveTimeout:
        return 'Session endpoint resolution timed out';
      case reconnect.SessionWsConnectFailureKind.endpointParseFailed:
        return 'Session endpoint format was invalid';
      case reconnect.SessionWsConnectFailureKind.broadcastEnded:
        return 'Broadcast ended while resolving endpoints';
      case reconnect.SessionWsConnectFailureKind.programNotFound:
        return 'No program has this ID';
      case reconnect.SessionWsConnectFailureKind.loginRequired:
        return 'The program needs a login';
      case reconnect.SessionWsConnectFailureKind.notWatchable:
        return 'The user is not allowed to watch the program';
      case reconnect.SessionWsConnectFailureKind.unknownDisconnectReason:
        return 'The server disconnected for an unknown reason';
    }
  }
}

class _NdgrClientAdapter implements reconnect.NdgrClient {
  _NdgrClientAdapter({
    required ndgr_impl.NdgrClient client,
    required int Function() historyCountProvider,
  }) : _client = client,
       _historyCountProvider = historyCountProvider {
    _clientEventsSubscription = _client.events.listen(
      _handleClientEvent,
      onError: (_, _) {
        _emitDisconnected();
      },
    );
  }

  final ndgr_impl.NdgrClient _client;
  final int Function() _historyCountProvider;
  final StreamController<reconnect.NdgrEvent> _eventsController =
      StreamController<reconnect.NdgrEvent>.broadcast();
  final StreamController<AppMessage> _messagesController =
      StreamController<AppMessage>.broadcast();
  final StreamController<int?> _viewerCountController =
      StreamController<int?>.broadcast();
  late final StreamSubscription<ndgr_impl.NdgrClientEvent>
  _clientEventsSubscription;

  Future<void>? _activeConnectFuture;
  Completer<void>? _pendingStartupCompleter;
  bool _disconnectRequested = false;

  Stream<AppMessage> get messages => _messagesController.stream;
  Stream<int?> get viewerCounts => _viewerCountController.stream;

  @override
  Stream<reconnect.NdgrEvent> get events => _eventsController.stream;

  @override
  Future<void> connect(
    Uri viewApiUri, {
    reconnect.NdgrResumeCursor? resumeCursor,
  }) async {
    await disconnect();

    final ndgr_impl.NdgrAt at = _resumeCursorToAt(resumeCursor);
    final int historyCount = _historyCountProvider();
    final Completer<void> startupCompleter = Completer<void>();

    _disconnectRequested = false;
    _pendingStartupCompleter = startupCompleter;
    _activeConnectFuture = _runConnect(
      viewApiUri,
      historyCount: historyCount,
      at: at,
    );
    unawaited(_activeConnectFuture);
    await startupCompleter.future;
  }

  @override
  Future<void> disconnect() async {
    _disconnectRequested = true;
    _completeStartupErrorIfPending(
      StateError('NDGR disconnected before streaming started'),
    );
    await _client.stop();

    final Future<void>? activeConnectFuture = _activeConnectFuture;
    if (activeConnectFuture != null) {
      await activeConnectFuture;
    }
    _activeConnectFuture = null;
    _disconnectRequested = false;
  }

  Future<void> dispose() async {
    await disconnect();
    await _clientEventsSubscription.cancel();
    _client.dispose();
    await _eventsController.close();
    await _messagesController.close();
    await _viewerCountController.close();
  }

  Future<void> _runConnect(
    Uri viewApiUri, {
    required int historyCount,
    required ndgr_impl.NdgrAt at,
  }) async {
    try {
      await _client.connect(viewApiUri, historyCount: historyCount, at: at);
    } catch (_) {
      _completeStartupErrorIfPending(StateError('Failed to start NDGR stream'));
      _emitDisconnected();
      return;
    }

    _completeStartupErrorIfPending(
      StateError('NDGR stream disconnected before startup completed'),
    );
    _emitDisconnected();
  }

  void _handleClientEvent(ndgr_impl.NdgrClientEvent event) {
    switch (event.type) {
      case ndgr_impl.NdgrClientEventType.connected:
        _completeStartupIfPending();
        break;
      case ndgr_impl.NdgrClientEventType.message:
        _completeStartupIfPending();
        final AppMessage? message = event.message;
        if (message == null || _messagesController.isClosed) {
          return;
        }
        _messagesController.add(message);
        if (!event.isHistory && !_eventsController.isClosed) {
          _eventsController.add(
            const reconnect.NdgrEvent(
              reconnect.NdgrEventType.liveMessageReceived,
            ),
          );
        }
        break;
      case ndgr_impl.NdgrClientEventType.stalled:
        _completeStartupIfPending();
        if (_eventsController.isClosed) {
          return;
        }
        final String? at = _client.lastNextAt?.asQueryValue();
        _eventsController.add(
          reconnect.NdgrEvent(
            reconnect.NdgrEventType.stalled,
            resumeCursor: reconnect.NdgrResumeCursor(at: at, next: at),
          ),
        );
        break;
      case ndgr_impl.NdgrClientEventType.statistics:
        if (!_viewerCountController.isClosed) {
          _viewerCountController.add(event.viewerCount);
        }
        break;
      case ndgr_impl.NdgrClientEventType.broadcastEnded:
        if (!_eventsController.isClosed) {
          _eventsController.add(
            const reconnect.NdgrEvent(reconnect.NdgrEventType.broadcastEnded),
          );
        }
        break;
    }
  }

  ndgr_impl.NdgrAt _resumeCursorToAt(reconnect.NdgrResumeCursor? resumeCursor) {
    final String? rawAt = resumeCursor?.at ?? resumeCursor?.next;
    if (rawAt == null || rawAt.isEmpty || rawAt == 'now') {
      return ndgr_impl.NdgrAt.now;
    }

    final int? parsed = int.tryParse(rawAt);
    if (parsed == null || parsed < 0) {
      return ndgr_impl.NdgrAt.now;
    }

    return ndgr_impl.NdgrAt.timestamp(parsed);
  }

  void _emitDisconnected() {
    if (_disconnectRequested || _eventsController.isClosed) {
      return;
    }

    _eventsController.add(
      const reconnect.NdgrEvent(reconnect.NdgrEventType.disconnected),
    );
  }

  void _completeStartupIfPending() {
    final Completer<void>? completer = _pendingStartupCompleter;
    if (completer == null || completer.isCompleted) {
      return;
    }
    completer.complete();
    _pendingStartupCompleter = null;
  }

  void _completeStartupErrorIfPending(Object error) {
    final Completer<void>? completer = _pendingStartupCompleter;
    if (completer == null || completer.isCompleted) {
      return;
    }
    completer.completeError(error);
    _pendingStartupCompleter = null;
  }
}

class _LegacyCommentClientAdapter implements reconnect.LegacyCommentClient {
  _LegacyCommentClientAdapter({required legacy_impl.LegacyCommentClient client})
    : _client = client {
    _messageSubscription = _client.messages.listen((AppMessage message) {
      if (_messagesController.isClosed) {
        return;
      }
      _messagesController.add(message);
      if (_isDisconnecting || _eventsController.isClosed) {
        return;
      }
      _eventsController.add(
        const reconnect.LegacyCommentEvent(
          reconnect.LegacyCommentEventType.liveMessageReceived,
        ),
      );
    });

    _errorSubscription = _client.errors.listen((_) {
      if (_isDisconnecting || _eventsController.isClosed) {
        return;
      }
      _eventsController.add(
        const reconnect.LegacyCommentEvent(
          reconnect.LegacyCommentEventType.disconnected,
        ),
      );
    });
  }

  final legacy_impl.LegacyCommentClient _client;
  final StreamController<reconnect.LegacyCommentEvent> _eventsController =
      StreamController<reconnect.LegacyCommentEvent>.broadcast();
  final StreamController<AppMessage> _messagesController =
      StreamController<AppMessage>.broadcast();
  late final StreamSubscription<AppMessage> _messageSubscription;
  late final StreamSubscription<legacy_impl.LegacyCommentClientError>
  _errorSubscription;

  bool _isDisconnecting = false;

  Stream<AppMessage> get messages => _messagesController.stream;

  @override
  Stream<reconnect.LegacyCommentEvent> get events => _eventsController.stream;

  @override
  Future<void> connect(Uri wsUrl) async {
    await disconnect();
    await _client.connect(wsUrl.toString());
  }

  @override
  Future<void> disconnect() async {
    _isDisconnecting = true;
    try {
      await _client.disconnect();
    } finally {
      _isDisconnecting = false;
    }
  }

  Future<void> dispose() async {
    await disconnect();
    await _messageSubscription.cancel();
    await _errorSubscription.cancel();
    await _client.dispose();
    await _eventsController.close();
    await _messagesController.close();
  }
}
