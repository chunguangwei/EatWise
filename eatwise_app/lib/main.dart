import 'dart:async';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/app/router/app_router.dart';
import 'package:eatwise/core/analytics/analytics_environment.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/analytics/page_stay_tracker.dart';
import 'package:eatwise/core/llm/llm_config_store.dart';
import 'package:eatwise/core/llm/ondevice/ondevice_model_manager.dart';
import 'package:eatwise/core/llm/ondevice/ondevice_providers.dart';
import 'package:eatwise/core/network/api_config.dart';
import 'package:eatwise/core/network/cert_pinning.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/network/token_store.dart';
import 'package:eatwise/core/notification/local_notification_service.dart';
import 'package:eatwise/core/notification/notification_types.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/food_seed_loader.dart';
import 'package:eatwise/core/storage/providers.dart';
import 'package:eatwise/core/sync/foreground_sync_observer.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/core/time/timezone_bootstrap.dart';
import 'package:eatwise/core/update/update_dialog.dart';
import 'package:eatwise/core/update/update_providers.dart';
import 'package:eatwise/core/widget_bridge/home_widget_gateway.dart';
import 'package:eatwise/core/widget_bridge/widget_deep_link.dart';
import 'package:eatwise/core/widgets/adaptive_layout.dart';
import 'package:eatwise/features/auth/application/auth_gate.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/fasting/application/fasting_notification_texts.dart';
import 'package:eatwise/features/fasting/data/fasting_plan_sync.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/home/presentation/fold_companion.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/legal/application/privacy_gate.dart';
import 'package:eatwise/features/legal/data/privacy_consent_store.dart';
import 'package:eatwise/features/moderation/data/admin_pending_alert.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/onboarding_gate.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/record/application/water_reminder_planner.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_providers.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart'
    show weightPlanProvider;
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:eatwise/features/settings/application/settings_prefs_sync.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/social/data/draft_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final environment = AnalyticsEnvironment();
  final environmentReady = environment.initialize();
  // D-15：默认跟随系统语言；设置内手动切换的偏好在此恢复（即时生效）。
  await LocaleSettings.useDeviceLocale();
  final prefs = await SharedPreferences.getInstance();
  restoreLocalePreference(prefs);
  // 时区装配（D-07：UTC 存储本地渲染，M2 引擎锚点换算依赖）：装载数据 +
  // 把 tz.local 设为设备 IANA 时区——只 init 不 set 时 tz.local
  // 恒 UTC，餐次预判/归属日/X-Timezone 三口径全部错位（真机走查根因）。
  // 失败不阻断启动：bootstrapTimezone 内部回落 UTC。
  Uint8List? tzfBytes;
  try {
    final data = await rootBundle.load('packages/timezone/data/latest_all.tzf');
    tzfBytes = data.buffer.asUint8List();
  } on Object {
    // 防御：时区数据缺失按 UTC 渲染，引导主流程不阻断。
  }
  bootstrapTimezone(tzfBytes);
  await refreshSystemTimezone();
  // 会话恢复后再按 uid 读取引导完成态，避免旧全局键提前迁入 anonymous。
  final gate = OnboardingGate(completed: false);
  // D-18：首启隐私门禁（§4.1：未同意主隐私政策 → /legal/consent，
  // 同意前 AnalyticsService 保持 suppressed，ConsentStore 缺省 false）。
  final privacyGate = PrivacyGate(
    agreed: SharedPreferencesPrivacyConsentStore(prefs).hasAgreedCurrentPolicy,
  );
  // M3/M7：本地数据库（drift，D-17；SQLCipher 加密接入点见规格-数据同步 §7.2）。
  final docsDir = await getApplicationDocumentsDirectory();
  final db = AppDatabase.openAt(docsDir.path);
  // 生产自签名证书锁定（仅 API 指向 https://wcg.polin.tech 时启用，http 开发
  // 地址跳过）；资产缺失/解析失败不阻断启动，回落系统 CA 默认校验。
  Uint8List? pinnedCertDer;
  if (shouldPinCert(ApiConfig().baseUrl)) {
    try {
      pinnedCertDer = await loadPinnedCertDer();
    } on Object {
      // 防御：证书资产异常时不阻断启动，TLS 失败由既有错误映射呈现。
    }
  }
  // D-16：首次启动导入双语食物库种子（幂等，按版本号跳过）；
  // 资产缺失/解析失败不阻断启动，食物搜索降级为仅已导入数据。
  try {
    await FoodSeedLoader(db: db, prefs: prefs).ensureSeeded();
  } on Object {
    // 防御：种子导入失败时手动录入与已入库数据仍可用。
  }
  // M2：本地通知服务初始化（D-09；失败不阻断计时主流程，权限拒绝走
  // App 内横幅降级，合规 §3）。渠道文案走 i18n（D-15）。
  final notificationService = LocalNotificationService();
  try {
    await notificationService.initialize(
      channel: fastingReminderChannel(LocaleSettings.currentLocale.buildSync()),
      extraChannels: <NotificationChannelConfig>[
        waterReminderChannel(LocaleSettings.currentLocale.buildSync()),
        moderationAlertChannel(LocaleSettings.currentLocale.buildSync()),
      ],
    );
  } on Object {
    // 防御：通知插件初始化失败时计时照常，提醒功能降级。
  }
  // D-13：登录门禁（独立标志，与引导门禁协调）；令牌存 Keychain/Keystore
  // （契约 §6.2）。启动恢复会话：有 refreshToken 即登录态，accessToken
  // 过期由拦截器 401 refresh 无感续期。
  final authGate = AuthGate();
  // session 清理回调需引用 container 自身：先留位后赋值，回避自引用。
  void Function()? handleSessionCleared;
  await environmentReady;
  final container = ProviderContainer(
    overrides: <Override>[
      draftPathProvider.overrideWithValue(
        '${(await getApplicationSupportDirectory()).path}/community_drafts.db',
      ),
      analyticsEnvironmentProvider.overrideWith((ref) {
        ref.onDispose(environment.dispose);
        return environment;
      }),
      sharedPreferencesProvider.overrideWithValue(prefs),
      // 用户自定义 LLM 配置存储：apiKey 走 Keychain/Keystore，其余走 prefs。
      llmConfigStoreProvider.overrideWithValue(
        LocalLlmConfigStore(prefs: prefs),
      ),
      onboardingGateProvider.overrideWithValue(gate),
      privacyGateProvider.overrideWithValue(privacyGate),
      appDatabaseProvider.overrideWithValue(db),
      localNotificationServiceProvider.overrideWithValue(notificationService),
      tokenStoreProvider.overrideWithValue(SecureTokenStore()),
      pinnedCertDerProvider.overrideWithValue(pinnedCertDer),
      authGateProvider.overrideWithValue(authGate),
      // refresh 失败清会话 → 强制回登录页。
      apiSessionClearedHandlerProvider.overrideWithValue(
        () => handleSessionCleared?.call(),
      ),
      // 首页信号卡数据源：record 仓储当日聚合流（本地预估，§2.6）。
      todayNutritionCacheProvider.overrideWith((ref) {
        ref.watch(localDayProvider);
        final now = ref.read(localDayClockProvider)();
        return ref.watch(recordRepositoryProvider).watchDailyNutrition(now);
      }),
    ],
  );
  SystemTimezoneObserver(
    onRefresh: () => container.read(localDayProvider.notifier).refresh(),
  ).start();
  handleSessionCleared = () =>
      container.read(authControllerProvider.notifier).onSessionCleared();
  await container.read(authControllerProvider.notifier).restore();
  gate.completed = container
      .read(onboardingStoreProvider)
      .isOnboardingCompleted;
  // 埋点采集层（D-01 北极星口径 / D-18：默认未授权不采集，授权入口见
  // ConsentStore，隐私弹窗 UI 留 TODO）：定时 flush + 启动重放离线队列 +
  // 前后台会话切分；未授权时下列事件均为 suppressed no-op。
  final analytics = container.read(analyticsServiceProvider)..start();
  WidgetsBinding.instance.addObserver(analytics);
  analytics.trackAppOpen(launchType: 'cold');
  if (authGate.loggedIn) {
    // §2.1：App 启动触发一轮同步（先上行 pending 再增量下行）。
    unawaited(container.read(recordSyncEngineProvider).syncNow());
    // D-21：恢复会话后下行用户级偏好（远端新才覆盖本地，失败静默）。
    unawaited(container.read(settingsPrefsSyncProvider).pull());
    // 重装/换机恢复：本地无生效方案时下行回填服务端当前方案（失败静默）。
    try {
      unawaited(container.read(fastingPlanSyncProvider)?.pull());
    } on Object {
      // 防御：方案同步未装配时跳过。
    }
  }
  // 订阅 pending 与登录变化；容器销毁时清理 timer 与所有监听。
  container.read(_foregroundSyncLifecycleProvider);
  // 冷启动引擎预热（真机反馈：重启后端侧开关持久化为开但没人触发
  // 预热，首拍仍吃视觉重建数秒）——等首个模型快照落地后「开关开 +
  // 模型 ready」即后台 load（只 load 不推理，失败静默不阻断启动）。
  unawaited(
    prewarmOnDeviceEngineOnStartup(
      firstSnapshot: container.read(onDeviceModelSnapshotProvider.future),
      isEnabled: () => container.read(onDeviceAiEnabledProvider),
      modelPath: container.read(onDeviceModelManagerProvider).modelPath,
      isModelReady: () =>
          container.read(onDeviceModelManagerProvider).snapshot.status ==
          OnDeviceModelStatus.ready,
      gateway: container.read(onDeviceLlmGatewayProvider),
    ),
  );
  runApp(
    TranslationProvider(
      child: UncontrolledProviderScope(
        container: container,
        child: EatWiseApp(
          gate: gate,
          authGate: authGate,
          privacyGate: privacyGate,
          widgetDeepLink: WidgetDeepLinkService(
            gateway: const HomeWidgetPluginGateway(),
          ),
          // 应用内更新：启动静默检查一次（节流 ≥24h，有更新才弹窗）。
          updateCheckEnabled: true,
        ),
      ),
    ),
  );
}

final _authenticatedProfile = Provider((ref) {
  if (ref.watch(authUserIdProvider) == 'anonymous' ||
      !ref.watch(healthAllowedProvider)) {
    return const AsyncData<Never?>(null);
  }
  return ref.watch(userMeProvider);
});

/// 同步触发器与 ProviderContainer 同生命周期，不在页面切换时重复注册。
final _foregroundSyncLifecycleProvider = Provider<void>((ref) {
  final authGate = ref.read(authGateProvider);
  ref.listen(_authenticatedProfile, (_, next) {
    final me = next.asData?.value;
    if (me != null &&
        authGate.loggedIn &&
        me.id == ref.read(authUserIdProvider)) {
      ref.read(settingsPrefsSyncProvider).receiveWeightUnit(me);
    }
    if (me != null &&
        authGate.loggedIn &&
        ref.read(healthAllowedProvider) &&
        restoreWeightPlan(
          ref.read(sharedPreferencesProvider),
          ref.read(authUserIdProvider),
          me,
        )) {
      ref.invalidate(weightPlanProvider);
      ref.read(profileRevisionProvider.notifier).state++;
      ref.invalidate(nutritionGoalProvider);
    }
  });
  void refreshPlan() {
    if (authGate.loggedIn && ref.read(healthAllowedProvider)) {
      ref.invalidate(userMeProvider);
    }
  }

  // 保留主动切页和恢复前台刷新。静止时按前台周期对账，避免打断在途请求。
  final planTimer = Timer.periodic(const Duration(seconds: 30), (_) {
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        authGate.loggedIn &&
        ref.read(healthAllowedProvider) &&
        !ref.read(userMeProvider).isLoading) {
      refreshPlan();
    }
  });
  ref.onDispose(planTimer.cancel);
  final healthLifecycle = AppLifecycleListener(
    onResume: () {
      refreshPlan();
      if (!ref.read(exerciseSyncConsentStoreProvider).consented) return;
      final health = ref.read(healthSyncControllerProvider);
      if (health.status != HealthSyncStatus.connecting) {
        unawaited(ref.read(healthSyncControllerProvider.notifier).refresh());
      }
    },
  );
  ref.onDispose(healthLifecycle.dispose);
  late final ForegroundSyncObserver observer;
  observer = ForegroundSyncObserver(
    isLoggedIn: () => authGate.loggedIn,
    hasPending: () =>
        ref.read(healthAllowedProvider) &&
        ((ref.read(recordPendingCountProvider).value ?? 0) > 0 ||
            ref.read(weightPendingProvider) ||
            ref.read(profileQueueProvider) == ProfileQueue.pending),
    initialState:
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    triggerSync: () => unawaited(ref.read(recordSyncEngineProvider).syncNow()),
    onReconnect: () {
      refreshPlan();
      final engine = ref.read(recordSyncEngineProvider);
      unawaited(
        engine.retryOnReconnect(
          () =>
              observer.canRetry &&
              identical(engine, ref.read(recordSyncEngineProvider)),
        ),
      );
    },
  );
  final links = Connectivity().onConnectivityChanged.listen(
    (links) {
      observer.networkChanged(
        links.any((link) => link != ConnectivityResult.none),
      );
    },
    onError: (Object _) {
      /* periodic retry remains available */
    },
  );
  ref.onDispose(() => unawaited(links.cancel()));
  WidgetsBinding.instance.addObserver(observer);
  authGate.addListener(observer.updateConditions);
  ref.listen(profileQueueProvider, (_, _) => observer.updateConditions());
  ref.listen(weightPendingProvider, (_, _) => observer.updateConditions());
  ref.listen(recordPendingCountProvider, (_, _) => observer.updateConditions());
  ref.listen(healthAllowedProvider, (was, allowed) {
    observer.updateConditions();
    if (allowed && authGate.loggedIn) {
      refreshPlan();
      unawaited(ref.read(recordSyncEngineProvider).syncNow());
    }
  });
  observer.updateConditions();
  ref.onDispose(() {
    authGate.removeListener(observer.updateConditions);
    WidgetsBinding.instance.removeObserver(observer);
    observer.dispose();
  });
});

class EatWiseApp extends StatefulWidget {
  const EatWiseApp({
    super.key,
    this.gate,
    this.authGate,
    this.privacyGate,
    this.widgetDeepLink,
    this.updateCheckEnabled = false,
  });

  /// 新手引导门禁；缺省按「已完成」处理（保留 M0 演示冒烟路径）。
  final OnboardingGate? gate;

  /// 登录门禁（D-13）；缺省视为已登录（保留既有测试/演示路径）。
  final AuthGate? authGate;

  /// 首启隐私门禁（D-18）；缺省视为已同意（保留既有测试/演示路径）。
  final PrivacyGate? privacyGate;

  /// 小组件点击深链服务（§4.5：点击进首页）；缺省不启用（测试路径）。
  final WidgetDeepLinkService? widgetDeepLink;

  /// 启动静默更新检查开关（默认关，避免既有测试触发网络；main() 显式开启）。
  final bool updateCheckEnabled;

  @override
  State<EatWiseApp> createState() => _EatWiseAppState();
}

class _EatWiseAppState extends State<EatWiseApp> {
  late final GoRouter _router;
  PageStayTracker? _pageStayTracker;

  @override
  void initState() {
    super.initState();
    // 页面停留采集（§4.2）：PageStayTracker 挂 GoRouter observer 层，
    // 退后台/回前台分段计时（WidgetsBindingObserver）。
    final container = ProviderScope.containerOf(context, listen: false);
    final tracker = container.read(pageStayTrackerProvider);
    _pageStayTracker = tracker;
    _router = createAppRouter(
      gate: widget.gate ?? OnboardingGate(completed: true),
      authGate: widget.authGate,
      privacyGate: widget.privacyGate,
      observers: <NavigatorObserver>[tracker],
    );
    tracker.locationResolver = () => _router.state.matchedLocation;
    WidgetsBinding.instance.addObserver(tracker);
    // 小组件点击深链 → 首页（设计规范 §4.5，冷/热启动两路）。
    widget.widgetDeepLink?.start(onOpenHome: () => _router.go('/'));
    // 应用内更新：首帧后静默检查一次（节流 ≥24h，有更新才弹窗，异常静默）。
    if (widget.updateCheckEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkForUpdate());
    }
  }

  Future<void> _checkForUpdate() async {
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final result = await container
          .read(updateCoordinatorProvider)
          .checkOnStartup();
      if (!mounted || result == null) return;
      final dialogContext = _router.routerDelegate.navigatorKey.currentContext;
      if (dialogContext == null || !dialogContext.mounted) return;
      unawaited(
        showUpdateDialog(
          dialogContext,
          result,
          launcher: container.read(updateLauncherProvider),
          downloader: container.read(updateDownloaderProvider),
        ),
      );
    } on Object {
      // 静默：更新检查失败不影响启动主流程。
    }
  }

  @override
  void dispose() {
    final tracker = _pageStayTracker;
    if (tracker != null) WidgetsBinding.instance.removeObserver(tracker);
    unawaited(widget.widgetDeepLink?.dispose() ?? Future<void>.value());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 主题：亮/暗/跟随系统（设计稿 §2.1，Token 见 core/theme）；
    // 设置页切换即时生效（themeModeProvider）。
    return Consumer(
      builder: (context, ref, _) {
        return MaterialApp.router(
          // 系统任务切换器可见的 App 名，走 i18n（D-15）。
          onGenerateTitle: (context) => Translations.of(context).common.appName,
          routerConfig: _router,
          builder: (context, child) => AppViewport(
            companion: FoldCompanion(router: _router),
            child: child!,
          ),
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: ref.watch(themeModeProvider),
          // i18n（slang，D-15）。
          locale: TranslationProvider.of(context).flutterLocale,
          supportedLocales: AppLocaleUtils.supportedLocales,
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
        );
      },
    );
  }
}
