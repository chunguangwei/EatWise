import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/fasting/presentation/today_budget_row.dart';
import 'package:eatwise/features/health/application/exercise_log_providers.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/health/data/health_gateway.dart';
import 'package:eatwise/features/health/presentation/health_sync_section.dart';
import 'package:eatwise/features/health/presentation/health_widgets.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class _FakeHealthGateway implements HealthGateway {
  bool supported = true;
  bool granted = false;
  bool grantResult = true;
  bool revoked = false;
  int? steps = 6200;
  double? activeEnergyKcal = 245;
  double? weightKg = 66.5;

  int channelCalls = 0;
  int stepsReads = 0;
  int energyReads = 0;
  int weightReads = 0;

  @override
  Future<bool> isSupported() async {
    channelCalls++;
    return supported;
  }

  @override
  Future<bool> hasAuthorization() async {
    channelCalls++;
    return granted;
  }

  @override
  Future<bool> requestAuthorization() async {
    channelCalls++;
    granted = grantResult;
    return grantResult;
  }

  @override
  Future<void> revokeAuthorization() async {
    channelCalls++;
    revoked = true;
    granted = false;
  }

  @override
  Future<int?> getTodaySteps(DateTime now) async {
    channelCalls++;
    stepsReads++;
    return steps;
  }

  @override
  Future<double?> getTodayActiveEnergyKcal(DateTime now) async {
    channelCalls++;
    energyReads++;
    return activeEnergyKcal;
  }

  @override
  Future<WeightSample?> getLatestWeight(DateTime now) async {
    channelCalls++;
    weightReads++;
    return weightKg == null
        ? null
        : (kg: weightKg!, measuredAt: now.subtract(const Duration(days: 2)));
  }
}

/// 阶段 D widget 覆盖：设置页「运动数据」区块（单独同意弹窗、开关状态机、
/// 今日预览、一键填入体重记录）与数据页「今日消耗」卡渲染。
void main() {
  late SharedPreferences prefs;
  late InMemoryExerciseSyncConsentStore consentStore;
  late _FakeHealthGateway gateway;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
    consentStore = InMemoryExerciseSyncConsentStore();
    gateway = _FakeHealthGateway();
  });

  tearDown(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  final account = StateProvider((ref) => 'A');
  final allowed = StateProvider((ref) => true);
  Future<void> pumpSection(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: <Override>[
            sharedPreferencesProvider.overrideWithValue(prefs),
            authUserIdProvider.overrideWith((ref) => ref.watch(account)),
            healthAllowedProvider.overrideWith((ref) => ref.watch(allowed)),

            exerciseSyncConsentStoreProvider.overrideWithValue(consentStore),
            healthGatewayProvider.overrideWithValue(gateway),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const Scaffold(
              body: SingleChildScrollView(child: HealthSyncSection()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpHomeMetrics(WidgetTester tester) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: <Override>[
            sharedPreferencesProvider.overrideWithValue(prefs),
            exerciseSyncConsentStoreProvider.overrideWithValue(consentStore),
            healthGatewayProvider.overrideWithValue(gateway),
            todayExerciseKcalProvider.overrideWith(
              (ref) => Stream<double>.value(0),
            ),
            todayExerciseStepsProvider.overrideWith(
              (ref) => Stream<int>.value(0),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const Scaffold(
              body: SingleChildScrollView(child: TodayMetricGrid()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('已授权冷启动：首页指标自动消费一次恢复结果', (tester) async {
    await consentStore.setConsented(true);
    gateway.granted = true;
    await pumpHomeMetrics(tester);
    await tester.pumpAndSettle();

    expect(find.text('245'), findsOneWidget);
    expect(find.text('6200'), findsOneWidget);
    expect(gateway.channelCalls, 5);
    expect(gateway.stepsReads, 1);
    expect(gateway.energyReads, 1);
    expect(gateway.weightReads, 1);
  });

  testWidgets('未授权冷启动：首页不读健康通道，保持无数据占位', (tester) async {
    await pumpHomeMetrics(tester);
    await tester.pumpAndSettle();

    expect(gateway.channelCalls, 0);
    expect(find.text('—'), findsNWidgets(2));
  });

  Switch syncSwitch(WidgetTester tester) =>
      tester.widget<Switch>(find.byType(Switch));

  testWidgets('开启前弹单独同意；暂不同意 → 不开关、不落同意', (tester) async {
    await pumpSection(tester);
    expect(syncSwitch(tester).value, isFalse);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    // 单独同意弹窗（GDPR Art.9）：范围/用途/本地处理/可撤回四要素。
    expect(find.text('开启运动数据同步？'), findsOneWidget);
    expect(find.textContaining('不会上传到服务器'), findsOneWidget);

    await tester.tap(find.text('暂不同意'));
    await tester.pumpAndSettle();
    expect(syncSwitch(tester).value, isFalse);
    expect(consentStore.consented, isFalse);
  });

  testWidgets('同意并开启 → 已连接 + 今日预览（步数/消耗/体重）', (tester) async {
    await pumpSection(tester);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    expect(consentStore.consented, isTrue);
    expect(syncSwitch(tester).value, isTrue);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.textContaining('步数 6200'), findsOneWidget);
    expect(find.textContaining('活动消耗 245 kcal'), findsOneWidget);
    expect(find.textContaining('最新体重 66.5 kg'), findsOneWidget);
  });

  testWidgets('设备不支持 → 状态行明示', (tester) async {
    gateway.supported = false;
    await pumpSection(tester);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    expect(find.textContaining('设备不支持'), findsOneWidget);
  });

  testWidgets('确认体重前可取消，覆盖保留体脂率并排队', (tester) async {
    await pumpSection(tester);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    final now = DateTime.now();
    final date =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HealthSyncSection)),
    );
    final store = container.read(weightLogStoreProvider);
    await store.save(date, 70, bodyFatPct: 21);
    for (final button in ['取消', '确定']) {
      await tester.ensureVisible(find.text('填入今日体重记录'));
      await tester.tap(find.text('填入今日体重记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('同步到当前账号'), findsOneWidget);
      expect(store.loadRange(date, date)[date], 70);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
    }
    final row = store.loadEntries(date, date)[date]!;
    expect(row.bodyFatPct, 21);
    expect(row.synced, isFalse);
    final stored = store.loadRange(date, date);
    expect(stored[date], closeTo(66.5, 0.001));
    expect(find.textContaining('已填入今日体重记录'), findsOneWidget);
  });

  testWidgets('部分健康数据缺失可见，刷新后显示新样本', (tester) async {
    gateway.weightKg = null;
    await pumpSection(tester);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(find.textContaining('近 30 天暂无体重数据'), findsOneWidget);
    gateway.weightKg = 67;
    await tester.tap(find.text('重新读取'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最新体重 67.0 kg'), findsOneWidget);
    expect(find.textContaining('近 30 天暂无体重数据'), findsNothing);
  });
  for (final change in ['account', 'consent', 'edit']) {
    testWidgets('体重确认期间变更 $change 不写入旧值', (tester) async {
      await pumpSection(tester);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      await tester.tap(find.text('同意并开启'));
      await tester.pumpAndSettle();
      final c = ProviderScope.containerOf(
        tester.element(find.byType(HealthSyncSection)),
      );
      final store = c.read(weightLogStoreProvider);
      await tester.ensureVisible(find.text('填入今日体重记录'));
      await tester.tap(find.text('填入今日体重记录'));
      await tester.pumpAndSettle();
      if (change == 'account') c.read(account.notifier).state = 'B';
      if (change == 'consent') c.read(allowed.notifier).state = false;
      if (change == 'edit') {
        await store.save(DateTime.now().toIso8601String().substring(0, 10), 72);
      }
      await tester.pumpAndSettle();
      if (change == 'edit') {
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
      }
      expect(find.byType(AlertDialog), findsNothing);
      expect(store.revision, change == 'edit' ? 1 : 0);
      if (change == 'account') {
        expect(c.read(weightLogStoreProvider).revision, 0);
      }
    });
  }
  testWidgets('关闭同步：撤销授权 + 清同意 + 提示', (tester) async {
    await pumpSection(tester);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(gateway.revoked, isTrue);
    expect(consentStore.consented, isFalse);
    expect(syncSwitch(tester).value, isFalse);
    expect(find.textContaining('已关闭运动数据同步'), findsOneWidget);
  });

  group('TodayBurnCard（数据页今日消耗卡）', () {
    Future<void> pumpCard(
      WidgetTester tester, {
      int? steps = 6200,
      double? burnKcal = 245,
      bool estimated = false,
      double? intakeKcal = 1500,
      double? burnGoalKcal,
      int? stepsGoal,
    }) async {
      await tester.pumpWidget(
        TranslationProvider(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: TodayBurnCard(
                steps: steps,
                burnKcal: burnKcal,
                estimated: estimated,
                burnGoalKcal: burnGoalKcal,
                stepsGoal: stepsGoal,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('活动能量 + 步数 + 结余（摄入−消耗）', (tester) async {
      await pumpCard(tester);
      expect(find.text('今日活动'), findsOneWidget);
      expect(find.text('245 kcal'), findsOneWidget);
      expect(find.text('6200'), findsOneWidget);
      expect(find.textContaining('+1255'), findsNothing);
      expect(find.textContaining('结余'), findsNothing);
    });

    testWidgets('步数粗估兜底时标注估算', (tester) async {
      await pumpCard(tester, burnKcal: 120, estimated: true);
      expect(find.textContaining('按步数估算'), findsOneWidget);
    });

    testWidgets('当日无摄入记录 → 不出结余行', (tester) async {
      await pumpCard(tester, intakeKcal: null);
      expect(find.textContaining('结余'), findsNothing);
    });

    testWidgets('英文渲染', (tester) async {
      await LocaleSettings.setLocale(AppLocale.en);
      await pumpCard(tester);
      expect(find.text("Today's activity"), findsOneWidget);
      expect(find.textContaining('+1255'), findsNothing);
      expect(find.textContaining('结余'), findsNothing);
    });

    testWidgets('薄荷走查 P2：消耗目标环（X/目标 Y）+ 步数进度行', (tester) async {
      await pumpCard(tester, burnKcal: 100, burnGoalKcal: 200, stepsGoal: 5000);
      // 环中心百分比 + 环下 X/目标 千卡。
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('100 / 200 千卡'), findsOneWidget);
      // 步数目标进度文本行。
      expect(find.text('6200 / 5000 步'), findsOneWidget);
    });

    testWidgets('超目标：弧封顶 100%，文案展示真实 X/目标', (tester) async {
      await pumpCard(tester, burnGoalKcal: 200);
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('245 / 200 千卡'), findsOneWidget);
    });

    testWidgets('无目标参数 → 保持原布局（无环无进度行）', (tester) async {
      await pumpCard(tester);
      expect(
        find.descendant(
          of: find.byType(TodayBurnCard),
          matching: find.byType(CustomPaint),
        ),
        findsNothing,
      );
      expect(find.textContaining('/'), findsNothing);
    });

    testWidgets('英文目标环渲染', (tester) async {
      await LocaleSettings.setLocale(AppLocale.en);
      await pumpCard(tester, burnKcal: 100, burnGoalKcal: 200, stepsGoal: 5000);
      expect(find.text('100 / 200 kcal'), findsOneWidget);
      expect(find.text('6200 / 5000 steps'), findsOneWidget);
    });
  });

  group('每日目标设置（薄荷走查 P2）', () {
    testWidgets('运动数据区块展示默认目标（200 千卡 / 5000 步）', (tester) async {
      await pumpSection(tester);
      expect(find.text('每日消耗目标'), findsOneWidget);
      expect(find.text('200 千卡'), findsOneWidget);
      expect(find.text('每日步数目标'), findsOneWidget);
      expect(find.text('5000 步'), findsOneWidget);
    });

    testWidgets('修改步数目标：即时生效并持久化', (tester) async {
      await pumpSection(tester);
      await tester.tap(find.text('每日步数目标'));
      await tester.pumpAndSettle();

      expect(find.text('设置每日步数目标'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '8000');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      expect(find.text('8000 步'), findsOneWidget);
      expect(prefs.getInt('health.stepsGoal.v1'), 8000);
    });

    testWidgets('修改消耗目标：即时生效并持久化', (tester) async {
      await pumpSection(tester);
      await tester.tap(find.text('每日消耗目标'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '350');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      expect(find.text('350 千卡'), findsOneWidget);
      expect(prefs.getDouble('health.burnGoalKcal.v1'), 350);
    });

    testWidgets('越界输入：行内报错不落盘', (tester) async {
      await pumpSection(tester);
      await tester.tap(find.text('每日步数目标'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '100');
      await tester.tap(find.text('确定'));
      await tester.pump();

      expect(find.text('请输入范围内的有效数值'), findsOneWidget);
      expect(prefs.getInt('health.stepsGoal.v1'), isNull);
      // 关闭弹窗后仍是默认值。
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('5000 步'), findsOneWidget);
    });
  });
}
