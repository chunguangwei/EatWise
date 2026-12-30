import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/fasting/domain/fasting_plan.dart';
import 'package:eatwise/features/fasting/presentation/fasting_cycle_store.dart';
import 'package:eatwise/features/fasting/presentation/fasting_home_page.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/fasting/presentation/plan_progress_bar.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/health/data/health_gateway.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:visibility_detector/visibility_detector.dart';

import '../tz_test_helper.dart';
import 'fasting_presentation_test_helper.dart';

/// 薄荷走查 P0 widget 测试：首页「今日预算」行（无记录/正常/超支/带运动）
/// 与「方案进度」条（未设目标不渲染/正常/未记录体重）。
void main() {
  late final tz.Location bjt;

  setUpAll(() async {
    await initTestTimeZones();
    bjt = tz.getLocation('Asia/Shanghai');
  });

  late FakeClock clock;
  late InMemoryFastingCycleStore cycleStore;
  late RecordingFastingScheduler scheduler;
  late SharedPreferences prefs;
  DailyNutritionCache? todayCache;
  HealthSyncController? healthController;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    prefs = await seedActivePlanPrefs(startedAtUtc: bjtUtc(27, 12));
    clock = FakeClock(bjtUtc(28, 0)); // 本地 08:00，断食中
    cycleStore = InMemoryFastingCycleStore();
    scheduler = RecordingFastingScheduler(
      service: FakeNotificationService(),
      locationResolver: () => bjt,
    );
    todayCache = null;
    healthController = null;
  });

  Future<void> pumpHome(WidgetTester tester, {ProfileQueue? queue}) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      initialLocation: '/',
      routes: <RouteBase>[
        GoRoute(
          path: '/settings/body-profile',
          builder: (c, s) =>
              Scaffold(body: Text('review=${s.uri.queryParameters["review"]}')),
        ),
        GoRoute(path: '/', builder: (c, s) => const FastingHomePage()),
        GoRoute(
          path: '/record',
          builder: (c, s) => const Scaffold(body: Text('RECORD_STUB')),
        ),
        GoRoute(
          path: '/data',
          builder: (c, s) => const Scaffold(body: Text('DATA_STUB')),
        ),
      ],
    );
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: <Override>[
            if (queue != null) profileQueueProvider.overrideWithValue(queue),
            healthAllowedProvider.overrideWithValue(true),
            sharedPreferencesProvider.overrideWithValue(prefs),
            fastingCycleStoreProvider.overrideWithValue(cycleStore),
            fastingNotificationSchedulerProvider.overrideWithValue(scheduler),
            fastingClockProvider.overrideWithValue(clock.call),
            deviceLocationProvider.overrideWithValue(bjt),
            todayNutritionCacheProvider.overrideWith(
              (ref) => Stream<DailyNutritionCache?>.value(todayCache),
            ),
            if (healthController != null)
              healthSyncControllerProvider.overrideWith(
                (ref) => healthController!,
              ),
          ],
          child: MaterialApp.router(
            theme: AppTheme.light(),
            routerConfig: router,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  DailyNutritionCache cacheWithKcal(double kcal) {
    return DailyNutritionCache(
      userId: 'anonymous',
      date: '2026-07-28',
      entryCount: 2,
      kcal: kcal,
      proteinG: 50,
      carbG: 100,
      fatG: 30,
      isLocalEstimate: true,
      updatedAtUtc: '2026-07-28T00:00:00Z',
    );
  }

  group('今日指标网格（UI 换代 v2：仅运动消耗/步数两卡）', () {
    testWidgets('无记录：两卡标签存在，运动/步数显示 —', (tester) async {
      await pumpHome(tester);

      // 两卡标签齐备（热量/饮水已上移至仪表图例）。
      expect(find.text('运动消耗'), findsOneWidget);
      expect(find.text('今日步数'), findsOneWidget);
      // 无数据时显示 —（不是 0）。
      expect(find.text('—'), findsNWidgets(2)); // 运动 + 步数各一个

      await unmount(tester);
    });

    testWidgets('正常：热量数据不影响两卡（热量已在图例）', (tester) async {
      todayCache = cacheWithKcal(800);
      await pumpHome(tester);

      // 热量数据存在，但不在 MetricGrid 里（已上移至图例），两卡不受影响。
      expect(find.text('运动消耗'), findsOneWidget);
      expect(find.text('今日步数'), findsOneWidget);

      await unmount(tester);
    });

    testWidgets('带运动：运动消耗卡展示合并值 250 + 合计说明', (tester) async {
      todayCache = cacheWithKcal(800);
      healthController = await readyHealthController(
        steps: 8000,
        activeEnergyKcal: 250,
      );
      await pumpHome(tester);

      expect(find.text('250'), findsOneWidget);
      expect(find.text('采用系统汇总，手动记录不重复叠加'), findsOneWidget);
      // 步数卡：系统步数 8000 + 目标进度行（默认目标 5000 步）。
      expect(find.text('8000'), findsOneWidget);
      expect(find.textContaining('/ 5000 步'), findsOneWidget);

      await unmount(tester);
    });

    testWidgets('窄屏：两卡渲染不溢出、说明行完整不截断', (tester) async {
      // 280 逻辑宽：MetricCard 大数字 FittedBox 收缩、说明行 maxLines=2，
      // 必须完整呈现（真机「运…」走查同类回归）。
      tester.view.physicalSize = const Size(280 * 3, 640 * 3);
      tester.view.devicePixelRatio = 3;
      todayCache = cacheWithKcal(1916);
      healthController = await readyHealthController(
        steps: 8000,
        activeEnergyKcal: 250,
      );
      await pumpHome(tester);

      // 两卡标签 + 数值完整渲染。
      expect(find.text('运动消耗'), findsOneWidget);
      expect(find.text('250'), findsOneWidget);
      expect(find.text('今日步数'), findsOneWidget);
      expect(find.text('8000'), findsOneWidget);
      expect(find.text('250'), findsOneWidget);
      // 说明行完整不截（运动消耗的说明文案较长）。
      expect(find.text('采用系统汇总，手动记录不重复叠加'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await unmount(tester);
    });
  });

  group('方案进度条', () {
    // 指标网格的 MetricCard 也渲染 LinearProgressIndicator——进度条断言
    // 必须锚定 PlanProgressBar 子树（UI 重构后全树按类型查找会误中）。
    Finder planLpi() => find.descendant(
      of: find.byType(PlanProgressBar),
      matching: find.byType(LinearProgressIndicator),
    );

    testWidgets('未设目标：不渲染（保持首页简洁）', (tester) async {
      await pumpHome(tester);

      expect(find.textContaining('已减'), findsNothing);
      expect(planLpi(), findsNothing); // 组件在树但空渲染（目标未设）

      await unmount(tester);
    });

    testWidgets('档案体重清空后保留差额但隐藏百分比', (tester) async {
      SharedPreferencesOnboardingStore(
        prefs,
      ).saveProfile(const OnboardingProfile(targetWeightKg: 70));
      await WeightLogStore(prefs).save('2026-07-28', 76);
      await pumpHome(tester);
      expect(find.text('第 1 周 · 距目标还有 6.0 公斤'), findsOneWidget);
      expect(planLpi(), findsNothing);
      await unmount(tester);
    });
    testWidgets('正常：第 1 周 · 距目标还有 6.0 公斤（80→76，目标 70）', (tester) async {
      SharedPreferencesOnboardingStore(
        prefs,
      ).saveProfile(const OnboardingProfile(weightKg: 80, targetWeightKg: 70));
      await WeightLogStore(prefs).save('2026-07-28', 76);
      await pumpHome(tester);

      expect(find.text('第 1 周 · 距目标还有 6.0 公斤'), findsOneWidget);
      final indicator = tester.widget<LinearProgressIndicator>(planLpi());
      expect(indicator.value, moreOrLessEquals(0.4, epsilon: 1e-6));

      await unmount(tester);
    });

    testWidgets('未记录体重：已减 0.0 kg（按档案体重计）', (tester) async {
      SharedPreferencesOnboardingStore(
        prefs,
      ).saveProfile(const OnboardingProfile(weightKg: 80, targetWeightKg: 70));
      await pumpHome(tester);

      expect(find.text('第 1 周 · 距目标还有 10.0 公斤'), findsOneWidget);
      final indicator = tester.widget<LinearProgressIndicator>(planLpi());
      expect(indicator.value, 0.0);

      await unmount(tester);
    });

    for (final target in [80.0, 85.0]) {
      testWidgets('目标 $target 不显示虚假的减重进度', (tester) async {
        SharedPreferencesOnboardingStore(
          prefs,
        ).saveProfile(OnboardingProfile(weightKg: 80, targetWeightKg: target));
        await WeightLogStore(prefs).save('2026-07-28', 81);
        await pumpHome(tester);
        expect(find.text('当前 81.0 kg · 目标 $target kg'), findsOneWidget);
        expect(planLpi(), target == 80 ? findsNothing : findsOneWidget);
        await unmount(tester);
      });
    }

    for (final target in [75.25, null]) {
      testWidgets('计划冲突直接进入核对，含离线清空目标 $target', (tester) async {
        SharedPreferencesOnboardingStore(
          prefs,
        ).saveProfile(OnboardingProfile(weightKg: 80, targetWeightKg: target));
        await pumpHome(tester, queue: ProfileQueue.conflict);
        final action = find.textContaining('体重计划有冲突');
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(find.text('review=1'), findsOneWidget);
        await unmount(tester);
      });
    }

    testWidgets('首页仅在档案上传确认后短暂反馈', (tester) async {
      SharedPreferencesOnboardingStore(
        prefs,
      ).saveProfile(const OnboardingProfile(weightKg: 80, targetWeightKg: 75));
      await pumpHome(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(PlanProgressBar).first),
        listen: false,
      );
      final status = find.byKey(const ValueKey('plan.syncStatus'));
      expect(status, findsNothing);
      container.read(profileAckProvider.notifier).state = DateTime.now();
      await tester.pump();
      expect(status, findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      expect(status, findsNothing);
      await unmount(tester);
    });

    testWidgets('目标带亚克小数时展示值之差与剩余斤数一致', (tester) async {
      await prefs.setString('profile.weightUnit', 'jin');
      SharedPreferencesOnboardingStore(prefs).saveProfile(
        const OnboardingProfile(weightKg: 80, targetWeightKg: 75.3867),
      );
      await WeightLogStore(prefs).save('2026-07-28', 77.875);
      await pumpHome(tester);
      expect(find.text('当前 155.75 斤 · 目标 150.774 斤'), findsOneWidget);
      expect(find.textContaining('距目标还有 4.976 斤'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('斤偏好同步换算当前、目标与剩余，不改变达标判断', (tester) async {
      await prefs.setString('profile.weightUnit', 'jin');
      SharedPreferencesOnboardingStore(prefs).saveProfile(
        const OnboardingProfile(weightKg: 70, targetWeightKg: 76.55),
      );
      await WeightLogStore(prefs).save('2026-07-28', 76.5);
      await pumpHome(tester);
      expect(find.text('当前 153.0 斤 · 目标 153.1 斤'), findsOneWidget);
      expect(find.textContaining('距目标还有 0.1 斤'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('显示小数增重目标与差值，未达到时不提示达标', (tester) async {
      SharedPreferencesOnboardingStore(prefs).saveProfile(
        const OnboardingProfile(weightKg: 70, targetWeightKg: 76.55),
      );
      await WeightLogStore(prefs).save('2026-07-28', 76.5);
      await pumpHome(tester);
      expect(find.text('当前 76.5 kg · 目标 76.55 kg'), findsOneWidget);
      expect(find.textContaining('距目标还有 0.05 公斤'), findsOneWidget);
      expect(find.textContaining('已达到目标体重'), findsNothing);
      await unmount(tester);
    });

    for (final reached in [false, true]) {
      testWidgets('距离一克与达标终点标记区分 reached=$reached', (tester) async {
        SharedPreferencesOnboardingStore(prefs).saveProfile(
          const OnboardingProfile(weightKg: 80, targetWeightKg: 76.504),
        );
        await WeightLogStore(
          prefs,
        ).save('2026-07-28', reached ? 76.504 : 76.505);
        await pumpHome(tester);
        final indicator = tester.widget<LinearProgressIndicator>(planLpi());
        expect(indicator.semanticsValue, reached ? '100%' : '99%');
        expect(
          find.descendant(
            of: find.byType(PlanProgressBar),
            matching: find.byIcon(
              reached ? Icons.check_circle_rounded : Icons.circle_outlined,
            ),
          ),
          findsOneWidget,
        );
        await unmount(tester);
      });
    }
    testWidgets('涨称负向：距目标还差 11.0 kg，进度条归零', (tester) async {
      SharedPreferencesOnboardingStore(
        prefs,
      ).saveProfile(const OnboardingProfile(weightKg: 80, targetWeightKg: 70));
      await WeightLogStore(prefs).save('2026-07-28', 81);
      await pumpHome(tester);

      expect(find.text('第 1 周 · 距目标还有 11.0 公斤'), findsOneWidget);
      final indicator = tester.widget<LinearProgressIndicator>(planLpi());
      expect(indicator.value, 0.0);

      await unmount(tester);
    });

    testWidgets('周数锚定减重目标设定日：换方案不回第 1 周（v1.16.2 走查）', (tester) async {
      // 目标 12 天前设定（锚点注入假时钟），方案今天才换过——旧口径按方案
      // startedAtUtc 会显示第 1 周，新口径锚定目标设定日显示第 2 周。
      SharedPreferencesOnboardingStore(
        prefs,
        nowUtc: () => bjtUtc(16, 0), // 2026-07-16 设定目标
      ).saveProfile(const OnboardingProfile(weightKg: 80, targetWeightKg: 70));
      await WeightLogStore(prefs).save('2026-07-28', 76);
      // 方案「刚换过」：startedAtUtc 改写为今天（seed 默认是 07-27，这里显式
      // 重置为当天模拟换方案/下行采纳）。
      SharedPreferencesOnboardingStore(prefs).saveActivePlan(
        ActivePlanSnapshot(
          plan: FastingPlan.plan16x8,
          initialState: 'fasting',
          targetUtc: bjtUtc(28, 4),
          startedAtUtc: bjtUtc(28, 0),
        ),
      );
      await pumpHome(tester);

      expect(find.text('第 2 周 · 距目标还有 6.0 公斤'), findsOneWidget);

      await unmount(tester);
    });
  });
}

/// 测试健康网关（不触平台通道；固定返回注入的今日数据）。
final class _StubHealthGateway implements HealthGateway {
  _StubHealthGateway({this.steps, this.activeEnergyKcal});

  final int? steps;
  final double? activeEnergyKcal;

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<bool> hasAuthorization() async => true;

  @override
  Future<bool> requestAuthorization() async => true;

  @override
  Future<void> revokeAuthorization() async {}

  @override
  Future<int?> getTodaySteps(DateTime now) async => steps;

  @override
  Future<double?> getTodayActiveEnergyKcal(DateTime now) async =>
      activeEnergyKcal;

  @override
  Future<WeightSample?> getLatestWeight(DateTime now) async => null;
}

/// 经 enable() 真实链路走到 ready 态的控制器（stub 网关返回固定快照）。
Future<HealthSyncController> readyHealthController({
  int? steps,
  double? activeEnergyKcal,
}) async {
  final controller = HealthSyncController(
    gateway: _StubHealthGateway(
      steps: steps,
      activeEnergyKcal: activeEnergyKcal,
    ),
    consentStore: InMemoryExerciseSyncConsentStore(),
  );
  await controller.enable();
  return controller;
}
