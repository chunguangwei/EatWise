import 'package:dio/dio.dart';
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/notification/notification_types.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/fasting/application/fasting_notification_scheduler.dart';
import 'package:eatwise/features/fasting/data/fasting_plan_api.dart';
import 'package:eatwise/features/fasting/data/fasting_plan_sync.dart';
import 'package:eatwise/features/fasting/domain/fasting_engine.dart';
import 'package:eatwise/features/fasting/domain/fasting_plan.dart';
import 'package:eatwise/features/fasting/domain/fasting_types.dart';
import 'package:eatwise/features/fasting/presentation/fasting_cycle_store.dart';
import 'package:eatwise/features/fasting/presentation/fasting_home_page.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/nutrition/application/nutrition_data_controller.dart'
    show nutritionNowProvider, selectedDateProvider;
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart';
import 'package:eatwise/features/streak/application/streak_local_store.dart';
import 'package:eatwise/features/streak/data/streak_api.dart';
import 'package:eatwise/features/streak/domain/streak_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:visibility_detector/visibility_detector.dart';

import '../../../core/widgets/status_bar_test_helper.dart';
import '../../../support/review_capture.dart';
import '../tz_test_helper.dart';
import 'fasting_presentation_test_helper.dart';

/// 断食计时主页 widget 测试：断食/进食两态渲染、倒计时 tick、归属日文案、
/// 结束断食/延长动作链路、无方案 CTA、mini signal-card 空态与三态、
/// reduced-motion 降级、双语切换。
void main() {
  late final tz.Location bjt;

  setUpAll(loadReviewFont);
  setUpAll(() async {
    await initTestTimeZones();
    bjt = tz.getLocation('Asia/Shanghai');
  });

  late FakeClock clock;
  late InMemoryFastingCycleStore cycleStore;
  late RecordingFastingScheduler scheduler;
  late SharedPreferences prefs;
  DailyNutritionCache? todayCache;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    // 组件级曝光埋点（ExposureTracker）：即时分发可视回调，避免插件默认
    // 500ms 聚合 Timer 在卸载时未决。
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    prefs = await seedActivePlanPrefs(startedAtUtc: bjtUtc(27, 12));
    clock = FakeClock(bjtUtc(28, 0)); // 本地 08:00，断食中，剩 4h
    cycleStore = InMemoryFastingCycleStore();
    scheduler = RecordingFastingScheduler(
      service: FakeNotificationService(),
      locationResolver: () => bjt,
    );
    todayCache = null;
  });

  GoRouter buildRouter() {
    return GoRouter(
      initialLocation: '/',
      routes: <RouteBase>[
        GoRoute(path: '/', builder: (c, s) => const FastingHomePage()),
        GoRoute(
          path: '/record',
          builder: (c, s) => const Scaffold(body: Text('RECORD_STUB')),
        ),
        GoRoute(
          path: '/data',
          builder: (c, s) => const Scaffold(body: Text('DATA_STUB')),
        ),
        GoRoute(
          path: '/onboarding',
          builder: (c, s) => const Scaffold(body: Text('ONBOARDING_STUB')),
        ),
      ],
    );
  }

  Future<void> pumpHome(
    WidgetTester tester, {
    bool reduceMotion = false,
    ThemeData? theme,
    double? textScaler,
    bool statusBarViewport = false,
    List<Override> extraOverrides = const <Override>[],
  }) async {
    if (statusBarViewport) {
      // 真机走查基线：360x640 小屏 + 大字体 1.3 + 顶部 24pt 状态栏。
      simulateStatusBarViewport(tester);
    } else {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
    }
    if (textScaler != null) {
      // 经平台通道注入字号缩放——旧写法 MediaQuery(data: MediaQueryData(...))
      // 整包覆盖会把视图 padding（状态栏）一并清零，顶部重叠永远测不出来。
      tester.platformDispatcher.textScaleFactorTestValue = textScaler;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    }
    Widget app = TranslationProvider(
      child: ProviderScope(
        overrides: <Override>[
          healthAllowedProvider.overrideWithValue(true),
          sharedPreferencesProvider.overrideWithValue(prefs),
          fastingCycleStoreProvider.overrideWithValue(cycleStore),
          fastingNotificationSchedulerProvider.overrideWithValue(scheduler),
          fastingClockProvider.overrideWithValue(clock.call),
          deviceLocationProvider.overrideWithValue(bjt),
          todayNutritionCacheProvider.overrideWith(
            (ref) => Stream<DailyNutritionCache?>.value(todayCache),
          ),
          ...extraOverrides,
        ],
        child: MaterialApp.router(
          theme: reviewTheme(theme ?? AppTheme.light()),
          routerConfig: buildRouter(),
        ),
      ),
    );
    if (reduceMotion) {
      app = MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: app,
      );
    }
    await tester.pumpWidget(app);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 卸载页面：取消每秒 tick 的周期 Timer，避免收尾判定 Timer 未决。
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  for (final scale in [1.0, 2.0]) {
    testWidgets('横屏有通知引导时计时和主操作同屏，旋转恢复 $scale', (tester) async {
      scheduler.service.permission = NotificationPermissionStatus.denied;
      await pumpHome(
        tester,
        textScaler: scale,
        extraOverrides: [
          localNotificationServiceProvider.overrideWithValue(scheduler.service),
        ],
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(568, 300);
      await tester.pump();
      final clockText = find.text('04:00');
      final action = find.text('结束断食');
      expect(clockText.hitTestable(), findsOneWidget);
      expect(action.hitTestable(), findsOneWidget);
      expect(find.text('延长').hitTestable(), findsOneWidget);
      expect(
        tester.getCenter(clockText).dx,
        lessThan(tester.getRect(action).left),
      );
      await captureReview(tester, 'landscape-home-$scale');
      tester.view.physicalSize = const Size(420, 390);
      await tester.pump();
      expect(clockText.hitTestable(), findsOneWidget);
      expect(action.hitTestable(), findsOneWidget);
      expect(find.text('延长').hitTestable(), findsOneWidget);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pump();
      expect(find.text('去开启').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final dark in [false, true]) {
      testWidgets('首页方案与操作区 $platform dark=$dark', (tester) async {
        final theme = (dark ? AppTheme.dark() : AppTheme.light()).copyWith(
          platform: platform,
        );
        await pumpHome(tester, theme: theme);
        final button = tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, '延长'),
        );
        final style = button.style!;
        final bg = style.backgroundColor!.resolve({})!;
        final fg = style.foregroundColor!.resolve({})!;
        expect(bg, isNot(Colors.white));
        expect(contrastRatio(bg, fg), greaterThanOrEqualTo(4.5));
        expect(find.text('断食 16 小时 · 进食窗口 12:00–20:00'), findsOneWidget);
        expect(find.text('结束断食').hitTestable(), findsOneWidget);
        await unmount(tester);
      });
    }
  }

  testWidgets('断食中：绿弧环 + 倒计时 + 状态文案 + 归属日 + 双按钮可用', (tester) async {
    await pumpHome(tester);

    expect(find.text('04:00'), findsOneWidget); // 断食态 HH:MM 大字
    expect(find.text(':00'), findsOneWidget); // :SS 小字后缀
    expect(find.text('断食剩余'), findsOneWidget);
    expect(find.text('本次断食计入 7月28日'), findsOneWidget);
    expect(find.text('断食 16 小时 · 进食窗口 12:00–20:00'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '结束断食'))
          .onPressed,
      isNotNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '延长'))
          .onPressed,
      isNotNull,
    );
    // 空态信号卡（今日无记录，不出现误导性信号灯）；指标网格加高后
    // 落在视口外，先滚动到可见。
    await tester.scrollUntilVisible(find.text('今天还没记录，记一笔后信号灯会亮起来'), 100);
    expect(find.text('今天还没记录，记一笔后信号灯会亮起来'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('通知权限被回收（重装）：启动不弹窗，用户点击横幅后才申请并补排', (tester) async {
    // 模拟 Android 13+ 重装后 POST_NOTIFICATIONS 被回收：重排降级、不排程。
    scheduler.service.permission = NotificationPermissionStatus.denied;
    await pumpHome(
      tester,
      extraOverrides: <Override>[
        localNotificationServiceProvider.overrideWithValue(scheduler.service),
      ],
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 重排降级只显示横幅。
    expect(
      scheduler.service.calls.where((c) => c == 'requestPermission').length,
      0,
    );
    expect(find.text('开启通知，到点提醒你进食、断食与喝水'), findsOneWidget);
    expect(scheduler.service.scheduled, isEmpty); // 未授权不排程

    // 用户在系统弹窗中授权：点「去开启」→ 申请通过 → 立刻补排 → 横幅消失。
    scheduler.service.permission = NotificationPermissionStatus.granted;
    await tester.tap(find.text('去开启'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      scheduler.service.calls.where((c) => c == 'requestPermission').length,
      1,
    );
    expect(scheduler.rescheduleCalls.length, greaterThanOrEqualTo(2));
    expect(scheduler.service.scheduled, isNotEmpty); // 断食提醒已补排
    expect(find.text('开启通知，到点提醒你进食、断食与喝水'), findsNothing);

    await unmount(tester);
  });

  testWidgets('拒绝通知后留在首页，重新创建应用只显示通知设置入口', (tester) async {
    scheduler.service.permission = NotificationPermissionStatus.denied;
    final overrides = [
      localNotificationServiceProvider.overrideWithValue(scheduler.service),
    ];
    await pumpHome(tester, extraOverrides: overrides);
    await tester.tap(find.text('去开启'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('通知设置'), findsOneWidget);
    await unmount(tester);
    await pumpHome(tester, extraOverrides: overrides);
    expect(find.text('通知设置'), findsOneWidget);
    expect(
      scheduler.service.calls.where((c) => c == 'requestPermission'),
      hasLength(1),
    );
    await unmount(tester);
  });

  testWidgets('无方案用户：启动同样对账重排（喝水提醒兜底链不断）', (tester) async {
    // 清掉活动方案 → NO_PLAN 分支也要触发 appForeground 重排（断食侧
    // 清空、喝水侧按 16:8 兜底窗口照排——此前该分支不重排，无方案用户
    // 的喝水提醒永远不会被排程）。
    await prefs.clear();
    await pumpHome(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      scheduler.rescheduleCalls.any(
        (c) => c.plan == null && c.reason == RescheduleReason.appForeground,
      ),
      isTrue,
    );
    // 权限正常（默认 granted）时横幅不出现。
    expect(find.text('开启通知，到点提醒你进食、断食与喝水'), findsNothing);

    await unmount(tester);
  });

  testWidgets('服务端判分断签：本地达标但服务端 streak 骤降 → SnackBar 带日期告知一次', (tester) async {
    // 本地推演 2 天连胜（07-26/27 已达标并结算），服务端权威 streak=0
    // （服务端把本地认为达标的周期判了不达标）——本地无断签弹窗可解释。
    final store = InMemoryStreakLocalStore();
    final engine = StreakEngine();
    engine.applyDayAchieved('2026-07-26', today: '2026-07-28');
    engine.applyDayAchieved('2026-07-27', today: '2026-07-28');
    engine.lastSettledDate = '2026-07-27';
    store.saveEngine(engine);
    final api = _FixedStreakApi(
      const ServerStreakView(
        currentStreak: 0,
        longestStreak: 2,
        lastQualifiedDate: '2026-07-25',
        mendCardStock: 2,
        mendCardGrantsThisMonth: 2,
        mendCardExpiresAt: '2026-07-31',
        mendCardUsableWindowDays: 7,
        mendCardStatus: 'available',
      ),
    );

    await pumpHome(
      tester,
      extraOverrides: <Override>[
        streakLocalStoreProvider.overrideWithValue(store),
        streakApiProvider.overrideWithValue(api),
        streakTodayProvider.overrideWithValue(() => '2026-07-28'),
      ],
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 告知日 = 服务端最后达标日（07-25）的次日。
    expect(find.text('7 月 26 日断食未达标，连胜已按服务端记录重新计算'), findsOneWidget);
    // SnackBar 展示即消费：状态里的待告知位已清除（防下一帧重弹）。
    expect(
      ProviderScope.containerOf(
        tester.element(find.byType(FastingHomePage)),
      ).read(streakControllerProvider).serverBreakNoticeDate,
      isNull,
    );

    await unmount(tester);
  });

  testWidgets('进食中：显示记餐入口和下次断食时间（T11）', (tester) async {
    clock.now = bjtUtc(28, 6); // 本地 14:00，进食中
    await pumpHome(tester);

    expect(find.text('06:00'), findsOneWidget); // 进食态无秒倒计时（HH:MM）
    expect(find.text('06:00:00'), findsNothing);
    expect(find.text('进食窗剩余'), findsOneWidget);
    expect(find.text('已用时'), findsOneWidget);
    expect(find.text('2.0'), findsOneWidget);
    expect(find.text('/8 小时'), findsOneWidget);
    expect(find.text('4.0'), findsNothing);
    // 进食态无进行中断食：归属日文案用将来时（走查 B-9）。
    expect(find.text('下一段断食将计入 7月29日'), findsOneWidget);
    expect(find.textContaining('本次断食计入'), findsNothing);
    expect(find.text('20:00 开始断食'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '去记录'), findsWidgets);
    expect(find.text('延长'), findsNothing);
    await unmount(tester);
  });

  testWidgets('每秒 tick：倒计时逐秒刷新', (tester) async {
    clock.now = bjtUtc(28, 3, 59, 58); // 本地 11:59:58，剩 2s
    await pumpHome(tester);
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text(':02'), findsOneWidget);

    clock.now = bjtUtc(28, 3, 59, 59);
    await tester.pump(const Duration(seconds: 1)); // 触发 ticker
    expect(find.text(':01'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('结束断食：调领域逻辑 + 触发 reschedule + 破壳庆祝（达标）', (tester) async {
    clock.now = bjtUtc(28, 3, 46); // 提前 14min，容差内达标
    await pumpHome(tester);

    await tester.tap(find.text('结束断食'));
    await tester.pump();
    // 两步确认弹窗（P3）：确认后才执行结束逻辑
    await tester.tap(find.text('确认结束'));
    await tester.pump();
    // 破壳庆祝：文案切「断食完成！…」
    expect(find.text('断食完成！身体悄悄做了次大扫除 ✨'), findsOneWidget);
    expect(
      scheduler.rescheduleCalls.last.reason,
      RescheduleReason.manualEndFast,
    );

    // 动画播完自动收尾 → 进食态
    await tester.pump(const Duration(milliseconds: 1300));
    await tester.pump();
    expect(find.text('断食完成！身体悄悄做了次大扫除 ✨'), findsNothing);
    expect(find.text('进食窗剩余'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('延长：+30min 徽标 + reschedule(extensionApplied)；4h 上限置灰', (
    tester,
  ) async {
    await pumpHome(tester);

    await tester.tap(find.text('延长'));
    await tester.pump();
    expect(find.text('已延长 +30 分钟'), findsOneWidget);
    expect(find.text('延长剩余'), findsOneWidget);
    expect(find.text('12.0'), findsOneWidget);
    expect(find.text('/16.5 小时'), findsOneWidget);
    expect(
      scheduler.rescheduleCalls.last.reason,
      RescheduleReason.extensionApplied,
    );
    expect(scheduler.rescheduleCalls.last.extensionMinutes, 30);

    await unmount(tester);

    // 已达 4h 上限的持久化周期：按钮 disabled + 提示（T7）
    cycleStore.saveActiveCycle(
      ActiveCycleSnapshot(
        startUtc: bjtUtc(27, 12),
        plannedEndUtc: bjtUtc(28, 8),
        eatWindowEndUtc: bjtUtc(28, 16),
        extendedMinutes: 240,
      ),
    );
    await pumpHome(tester);
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '延长'))
          .onPressed,
      isNull,
    );
    expect(find.text('单次最多延长 4 小时'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('无方案态：引导 CTA 卡跳 /onboarding', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
    await pumpHome(tester);

    expect(find.text('还未开始断食方案'), findsOneWidget);
    await tester.tap(find.text('选择你的断食方案'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('ONBOARDING_STUB'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('首页今日营养入口清除数据页的历史日期选择', (tester) async {
    await pumpHome(
      tester,
      extraOverrides: <Override>[
        nutritionNowProvider.overrideWithValue(DateTime(2026, 7, 28, 8)),
      ],
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(FastingHomePage)),
    );
    container.read(selectedDateProvider.notifier).prevDay();
    expect(container.read(selectedDateProvider), DateTime(2026, 7, 27));

    final todayCard = find.text('今天还没记录，记一笔后信号灯会亮起来');
    await tester.scrollUntilVisible(todayCard, 100);
    await tester.tap(todayCard);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('DATA_STUB'), findsOneWidget);
    expect(container.read(selectedDateProvider), DateTime(2026, 7, 28));
    await unmount(tester);
  });

  testWidgets('mini signal-card 今日偏低显示进度', (tester) async {
    // 目标：热量 2000 / 蛋白 100 / 碳水 200 / 脂肪 60（seedActivePlanPrefs）
    // 摄入：热量 2000（100% 绿）/ 蛋白 80（80% 黄）/ 碳水 100（50% 红）
    todayCache = const DailyNutritionCache(
      userId: 'u',
      date: '2026-07-28',
      entryCount: 3,
      kcal: 2000,
      proteinG: 80,
      carbG: 100,
      fatG: 60,
      isLocalEstimate: true,
      updatedAtUtc: '2026-07-28T00:00:00Z',
    );
    await pumpHome(tester);

    // 指标网格加高后信号卡落在视口外，先滚到底部。
    await tester.scrollUntilVisible(find.text('达标'), 100);
    expect(find.text('达标'), findsOneWidget); // 绿：热量
    expect(find.text('记录中'), findsNWidgets(2));
    expect(find.text('警示'), findsNothing);
    expect(find.text('蛋白质'), findsOneWidget);
    expect(find.text('碳水'), findsOneWidget);
    // "热量" 文本现在在图例（GaugeLegendRow）和 MiniSignalCards 各一个，
    // 锚定 MiniSignalCards 子树断言。
    expect(
      find.descendant(
        of: find.byType(MiniSignalCards),
        matching: find.text('热量'),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    expect(find.byIcon(Icons.timelapse), findsNWidgets(2));
    expect(find.byIcon(Icons.cancel), findsNothing);

    await unmount(tester);
  });

  testWidgets('reduced-motion：庆祝降级为静态徽章淡入，点按关闭', (tester) async {
    clock.now = bjtUtc(28, 3, 46);
    await pumpHome(tester, reduceMotion: true);

    await tester.tap(find.text('结束断食'));
    await tester.pump();
    await tester.tap(find.text('确认结束'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400)); // 淡入完成
    expect(find.text('断食完成 ✨'), findsOneWidget);
    // 无迸发动画文案（完整动效路径的标题不出现）
    expect(find.text('断食完成！身体悄悄做了次大扫除 ✨'), findsNothing);

    await tester.tap(find.text('断食完成 ✨'));
    await tester.pump();
    expect(find.text('断食完成 ✨'), findsNothing);
    expect(find.text('进食窗剩余'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('双语切换：英文界面渲染（D-15）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpHome(tester);

    expect(find.text('Fasted'), findsOneWidget);
    expect(find.text('End fast'), findsOneWidget);
    expect(find.text('Extend'), findsOneWidget);
    expect(find.text('This fast counts toward Jul 28'), findsOneWidget);
    expect(
      find.text('16-hour fast · Eating window 12:00–20:00'),
      findsOneWidget,
    );

    await unmount(tester);
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  testWidgets('大字体回归：390×844 + textScaler 1.3 无溢出（真机 iPhone 13 反馈）', (
    tester,
  ) async {
    // 视口 1170×2532@3 = 390×844 逻辑尺寸（iPhone 13），系统大字体 1.3。
    await pumpHome(tester, textScaler: 1.3);

    // 倒计时经 FittedBox(scaleDown) 收缩在环内径内，不产生 overflow 异常。
    expect(find.byType(CountdownText), findsOneWidget);
    expect(find.text('04:00'), findsOneWidget);

    final boxWidth = tester.getSize(find.byType(CountdownText)).width;
    expect(boxWidth, lessThanOrEqualTo(CountdownText.maxWidth));

    await unmount(tester);
  });

  testWidgets('大字体回归：textScaler 1.5 亦无溢出', (tester) async {
    await pumpHome(tester, textScaler: 1.5);

    expect(find.byType(CountdownText), findsOneWidget);
    final boxWidth = tester.getSize(find.byType(CountdownText)).width;
    expect(boxWidth, lessThanOrEqualTo(CountdownText.maxWidth));

    await unmount(tester);
  });

  testWidgets('状态栏重叠回归：标题与问候语副标题不侵入状态栏（360x640 + 大字体 1.3）', (tester) async {
    // 真机走查「晚上好被顶部切掉一半」点位：模拟 24pt 状态栏，断言页首
    // 问候语顶边在状态栏之下（v1.16.0 起首页无 AppBar，问候语即页首；
    // ListView 可滚动，大字体不裁切）。
    await pumpHome(tester, statusBarViewport: true);

    expectBelowStatusBar(tester, find.text('早上好'));

    await unmount(tester);
  });

  testWidgets('超长时间：>99h 三位小时（123:45:56）scaleDown 不溢出', (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: Center(
              child: CountdownText(seconds: 123 * 3600 + 45 * 60 + 56),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('123:45'), findsOneWidget);
    expect(find.text(':56'), findsOneWidget);
    final boxWidth = tester.getSize(find.byType(CountdownText)).width;
    expect(boxWidth, lessThanOrEqualTo(CountdownText.maxWidth));
  });

  testWidgets('待生效方案横幅：pending 方案可见 + 取消后消失（走查 Bug1）', (tester) async {
    SharedPreferencesOnboardingStore(prefs).savePendingPlan(
      PendingPlan(
        plan: const FastingPlan(
          id: '14:10',
          eatStartMinutes: 10 * 60,
          eatEndMinutes: 20 * 60,
        ),
        effectiveDate: const LocalDate(2026, 7, 29),
        effectiveUtc: bjtUtc(29, 0),
      ),
    );
    await pumpHome(tester);

    expect(
      find.byKey(const ValueKey<String>('fasting.pendingPlanBanner')),
      findsOneWidget,
    );
    expect(find.text('待生效方案 · 14:10 (10:00–20:00)'), findsOneWidget);
    expect(find.text('将于 7月29日 0:00 自动生效'), findsOneWidget);

    // 取消 → 确认弹窗 → 确认后 pending 清除、横幅消失。
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('取消后将继续使用当前方案，本次换方案不再生效。'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      find.byKey(const ValueKey<String>('fasting.pendingPlanBanner')),
      findsNothing,
    );
    expect(SharedPreferencesOnboardingStore(prefs).loadPendingPlan(), isNull);
    await unmount(tester);
  });

  testWidgets('待生效操作在 320 宽大字体下至少 44px 高且不横向溢出', (tester) async {
    SharedPreferencesOnboardingStore(prefs).savePendingPlan(
      PendingPlan(
        plan: const FastingPlan(
          id: '14:10',
          eatStartMinutes: 10 * 60,
          eatEndMinutes: 20 * 60,
        ),
        effectiveDate: const LocalDate(2026, 7, 29),
        effectiveUtc: bjtUtc(29, 0),
      ),
    );
    await pumpHome(tester, textScaler: 1.3);
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    await tester.pump();

    for (final key in <String>[
      'fasting.pendingPlan.edit',
      'fasting.pendingPlan.apply',
      'fasting.pendingPlan.cancel',
    ]) {
      final action = find.byKey(ValueKey<String>(key));
      expect(tester.getSize(action).height, greaterThanOrEqualTo(44));
      expect(tester.getRect(action).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(action).right, lessThanOrEqualTo(320));
    }
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('无 pending 时不渲染横幅（回归）', (tester) async {
    await pumpHome(tester);
    expect(
      find.byKey(const ValueKey<String>('fasting.pendingPlanBanner')),
      findsNothing,
    );
    await unmount(tester);
  });
  testWidgets('待生效方案「立即应用」：确认后马上生效并替换当前方案', (tester) async {
    SharedPreferencesOnboardingStore(prefs).savePendingPlan(
      PendingPlan(
        plan: const FastingPlan(
          id: '14:10',
          eatStartMinutes: 10 * 60,
          eatEndMinutes: 20 * 60,
        ),
        effectiveDate: const LocalDate(2026, 7, 29),
        effectiveUtc: bjtUtc(29, 0),
      ),
    );
    await pumpHome(tester);
    expect(
      find.byKey(const ValueKey<String>('fasting.pendingPlanBanner')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('fasting.pendingPlan.apply')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // pending 清空、横幅消失；方案标签切换为已应用的 14:10。
    expect(SharedPreferencesOnboardingStore(prefs).loadPendingPlan(), isNull);
    expect(
      find.byKey(const ValueKey<String>('fasting.pendingPlanBanner')),
      findsNothing,
    );
    expect(find.text('断食 14 小时 · 进食窗口 10:00–20:00'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('待生效方案「修改」：编辑器确认（同窗口）后横幅保留并重排 + 置脏上行', (tester) async {
    SharedPreferencesOnboardingStore(prefs).savePendingPlan(
      PendingPlan(
        plan: const FastingPlan(
          id: '14:10',
          eatStartMinutes: 10 * 60,
          eatEndMinutes: 20 * 60,
        ),
        effectiveDate: const LocalDate(2026, 7, 29),
        effectiveUtc: bjtUtc(29, 0),
      ),
    );
    final planSync = _RecordingPlanSync(prefs);
    await pumpHome(
      tester,
      extraOverrides: <Override>[
        fastingPlanSyncProvider.overrideWithValue(planSync),
      ],
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('fasting.pendingPlan.edit')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 编辑器直接确认（草稿初值 = pending 窗口）。
    await tester.tap(
      find.byKey(const ValueKey<String>('fasting.windowEditor.confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('新方案已更新，将按原定时间生效'), findsOneWidget);
    final pending = SharedPreferencesOnboardingStore(prefs).loadPendingPlan()!;
    // 生效日按登记口径重算为本地次日（nowUtcProvider 未固定 → 真实明天）。
    final tomorrow = DateTime.now().toUtc().add(const Duration(hours: 32));
    expect(
      pending.effectiveDate.toIsoString(),
      '${tomorrow.year}-${tomorrow.month.toString().padLeft(2, '0')}-'
      '${tomorrow.day.toString().padLeft(2, '0')}',
    );
    // 2026-10-01 补齐：编辑 pending 方案与登记同口径立即置脏上行，
    // 服务端不停留在登记时的旧窗口。
    expect(planSync.dirtyPlans.single.eatStartMinutes, 10 * 60);
    expect(planSync.dirtyPlans.single.eatEndMinutes, 20 * 60);
    await unmount(tester);
  });
}

/// 方案上行记录桩（编辑 pending 方案置脏断言用）：只记录不真正 PUT。
final class _RecordingPlanSync extends FastingPlanSync {
  _RecordingPlanSync(SharedPreferences prefs)
    : super(api: FastingPlanApi(Dio()), prefs: prefs, userId: () => 'u1');

  final List<FastingPlan> dirtyPlans = <FastingPlan>[];

  @override
  void markDirtyAndTryFlush(FastingPlan plan) {
    dirtyPlans.add(plan);
  }
}

/// S1/S3 桩：返回固定 streak 视图（服务端判分断签告知用例）。
final class _FixedStreakApi extends StreakApi {
  _FixedStreakApi(this.view) : super(Dio());

  final ServerStreakView view;

  @override
  Future<ServerStreakView> fetchStreak() async => view;

  @override
  Future<List<ServerMilestone>> fetchMilestones() async =>
      const <ServerMilestone>[];
}
