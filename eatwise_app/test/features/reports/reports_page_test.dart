import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/providers.dart';
import 'package:eatwise/core/storage/sync_status.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:eatwise/features/reports/presentation/reports_page.dart';
import 'package:eatwise/features/reports/presentation/trend_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// M6 报告页 widget 测试：三维切换、7/30 切换、空态引导、周报卡、双语。
void main() {
  final now = DateTime(2026, 7, 28, 14); // 周二

  late AppDatabase db;
  late SharedPreferences prefs;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
    SharedPreferencesOnboardingStore(prefs).saveNutritionGoal(
      NutritionGoalSnapshot(
        targetKcal: 2000,
        proteinG: 100,
        carbG: 200,
        fatG: 60,
        usedFallback: false,
        configVersion: '1.0.0',
      ),
    );
    db = AppDatabase.memory();
    addTearDown(() async {
      await db.close();
    });
  });

  Future<void> seedNutrition(String date, double kcal, {int entries = 2}) {
    return db
        .into(db.dailyNutritionCaches)
        .insert(
          DailyNutritionCachesCompanion(
            userId: const Value('anonymous'),
            date: Value(date),
            entryCount: Value(entries),
            kcal: Value(kcal),
            proteinG: const Value(100),
            carbG: const Value(200),
            fatG: const Value(60),
            updatedAtUtc: Value(now.toUtc().toIso8601String()),
          ),
        );
  }

  Future<void> seedFast(String date, int hours, {bool qualified = true}) {
    return db
        .into(db.fastingRecords)
        .insert(
          FastingRecordsCompanion(
            localId: Value('anonymous-$date'),
            userId: const Value('anonymous'),
            attributionDate: Value(date),
            startUtc: const Value(0),
            endUtc: Value(hours * 3600),
            actualSec: Value(hours * 3600),
            plannedSec: Value(hours * 3600),
            extendedMinutes: const Value(0),
            result: const Value('completed'),
            qualified: Value(qualified),
            clientRequestId: Value('req-$date'),
            syncStatus: const Value(SyncStatus.synced),
            createdAtUtc: Value(now.toUtc().toIso8601String()),
          ),
        );
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    double width = 390,
    ProfileQueue? queue,
  }) async {
    tester.view.physicalSize = Size(width * 3, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: <Override>[
            if (queue != null) profileQueueProvider.overrideWithValue(queue),
            healthAllowedProvider.overrideWithValue(true),
            sharedPreferencesProvider.overrideWithValue(prefs),
            appDatabaseProvider.overrideWithValue(db),
            reportsNowProvider.overrideWithValue(now),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            // 与 main.dart 对齐：slang locale + 官方 delegates，
            // DateFormat 才能按当前语言取到日期符号（zh_CN 等）。
            locale: LocaleSettings.currentLocale.flutterLocale,
            supportedLocales: AppLocaleUtils.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: const ReportsPage(),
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
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
  }

  /// 趋势折线 CustomPaint（按 painter 类型，排除 Material 内部 CustomPaint）。
  Finder findTrendPainter() => find.byWidgetPredicate(
    (w) => w is CustomPaint && w.painter is ReportTrendPainter,
  );

  testWidgets('全无数据：趋势/成长轨迹/周报各自走引导空态，无空坐标轴', (tester) async {
    await pumpPage(tester);

    void expectActionButtons() {
      final buttons = tester
          .widgetList<FilledButton>(find.byType(FilledButton))
          .toList();
      expect(buttons, isNotEmpty);
      for (final button in buttons) {
        expect(
          button.style!.backgroundColor!.resolve(<WidgetState>{}),
          AppColors.light.actionPrimary,
        );
        expect(
          button.style!.foregroundColor!.resolve(<WidgetState>{}),
          AppColors.light.onActionPrimary,
        );
        final label = tester.widget<Text>(
          find
              .descendant(
                of: find.byWidget(button),
                matching: find.byType(Text),
              )
              .first,
        );
        expect(label.style!.color, AppColors.light.onActionPrimary);
      }
    }

    expectActionButtons();

    // 上周小结卡（页顶）：0 记录 → 引导文案。
    expect(find.text('上周小结'), findsOneWidget);
    expect(find.text('先记录几天，下周这时见'), findsOneWidget);

    // 趋势空态（默认热量维度 → CTA 去记录）。
    expect(find.text('数据曲线正在热身，多记几天它就跑起来啦'), findsOneWidget);
    expect(find.text('去记录'), findsWidgets);
    // 成长轨迹空态。
    expect(find.text('还没有足迹，先记一笔或完成一次断食吧'), findsOneWidget);
    // 无折线渲染（按 painter 类型判定，排除 Material 内部 CustomPaint）。
    expect(findTrendPainter(), findsNothing);

    // 周报与月报在首屏外，滚动露出（Sliver 懒加载）。
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pump();
    expectActionButtons();
    // 周报空态。
    expect(find.text('周报还差一点点数据，记一笔或完成一次断食就生成啦'), findsOneWidget);
    // 月报卡：月份标题 + 空态引导。
    expect(find.text('2026年7月'), findsOneWidget);
    expect(find.text('本月暂无记录'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('三维切换：断食/体重空态 CTA 随维度变化', (tester) async {
    await pumpPage(tester);

    await tester.tap(find.text('断食时长'));
    await tester.pump();
    expect(find.text('去断食'), findsOneWidget);

    await tester.tap(find.text('体重'));
    await tester.pump();
    expect(find.text('记体重'), findsOneWidget);
    expect(find.text('去断食'), findsNothing);

    await unmount(tester);
  });

  testWidgets('7/30 天切换：成长轨迹卡标题联动', (tester) async {
    await pumpPage(tester);

    expect(find.text('7 天成长轨迹'), findsOneWidget);
    await tester.tap(find.text('30 天'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('30 天成长轨迹'), findsOneWidget);

    await unmount(tester);
  });

  /// 断食趋势格单元（按 key 前缀，排除 Material 内部组件）。
  Finder findFastingDayCells() => find.byWidgetPredicate(
    (w) =>
        w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('fasting-day-'),
  );

  Color cellColor(WidgetTester tester, String dateKey) {
    final container = tester.widget<Container>(
      find.byKey(ValueKey<String>('fasting-day-$dateKey')),
    );
    return (container.decoration! as BoxDecoration).color!;
  }

  testWidgets('断食维度三态格：达标绿/未达标红/无记录灰 + 图例（无记录≠断签）', (tester) async {
    await seedFast('2026-07-26', 16);
    await seedFast('2026-07-27', 14, qualified: false);
    await pumpPage(tester);

    await tester.tap(find.text('断食时长'));
    await tester.pump();
    // 2026-09-30：断食维度默认「时长」折线视图，三态格在「坚持度」视图。
    await tester.tap(find.text('坚持度'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 坚持度 + 短窗口：折线不渲染，改三态格（7 天 = 7 格）。
    expect(findTrendPainter(), findsNothing);
    expect(findFastingDayCells(), findsNWidgets(7));
    // 7/26 达标绿（ringExercise）、7/27 未达标珊瑚红（signalRed）、
    // 7/25 无记录轨道灰（textSecondary × 0.12，MultiRingProgress 同口径）。
    expect(cellColor(tester, '2026-07-26'), AppColors.light.ringExercise);
    expect(cellColor(tester, '2026-07-27'), AppColors.light.signalRed);
    expect(
      cellColor(tester, '2026-07-25'),
      AppColors.light.textSecondary.withValues(alpha: 0.12),
    );
    // 今天（7/28）无记录 → 灰格而非断签红。
    expect(
      cellColor(tester, '2026-07-28'),
      AppColors.light.textSecondary.withValues(alpha: 0.12),
    );
    // 三态图例。
    expect(find.text('达标'), findsOneWidget);
    expect(find.text('未达标'), findsOneWidget);
    expect(find.text('无记录'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('断食维度 30 天窗口：30 格压缩日历，窗口起点对齐 30 天前', (tester) async {
    await seedFast('2026-07-26', 16);
    await pumpPage(tester);

    await tester.tap(find.text('断食时长'));
    await tester.pump();
    await tester.tap(find.text('坚持度'));
    await tester.pump();
    await tester.tap(find.text('30 天'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(findFastingDayCells(), findsNWidgets(30));
    // now = 2026-07-28，30 天窗口 = 6/29 ~ 7/28。
    expect(
      find.byKey(const ValueKey<String>('fasting-day-2026-06-29')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('fasting-day-2026-07-28')),
      findsOneWidget,
    );
    expect(cellColor(tester, '2026-07-26'), AppColors.light.ringExercise);
    // 6/29 无记录 → 灰格。
    expect(
      cellColor(tester, '2026-06-29'),
      AppColors.light.textSecondary.withValues(alpha: 0.12),
    );

    await unmount(tester);
  });

  testWidgets('有数据：折线渲染 + 成长轨迹数值 + 周报统计', (tester) async {
    await seedNutrition('2026-07-26', 2000, entries: 3);
    await seedNutrition('2026-07-28', 1600);
    await seedFast('2026-07-26', 16);
    await seedFast('2026-07-27', 14, qualified: false);
    await WeightLogStore(prefs).save('2026-07-26', 65.0);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    await pumpPage(tester);

    // 上周小结卡（上周 7/20～7/26）：达标 1 天（7/26）、记录 1 天（7/26，
    // 2000 kcal = 目标 → 范围内）；体重仅 7/26 一条落在上周 → 无体重句。
    expect(find.text('上周小结'), findsOneWidget);
    expect(find.text('达标 1 天'), findsOneWidget);
    expect(find.text('记录 1 天'), findsOneWidget);
    expect(find.text('平均 2000 · 目标 2000 千卡'), findsOneWidget);
    expect(find.text('上周断食达标 1 天；平均每日摄入 2000 千卡，在目标范围内。'), findsOneWidget);
    expect(find.text('仅供健康生活方式参考'), findsOneWidget);
    expect(find.text('先记录几天，下周这时见'), findsNothing);

    // 折线渲染，无趋势空态。
    expect(findTrendPainter(), findsOneWidget);
    expect(find.text('数据曲线正在热身，多记几天它就跑起来啦'), findsNothing);
    // 成长轨迹四格。
    expect(find.text('断食达标'), findsOneWidget);
    expect(find.text('1 天'), findsOneWidget); // 仅 7/26 达标
    expect(find.text('记录天数'), findsOneWidget);
    expect(find.text('2 天'), findsOneWidget); // 7/26、7/28
    expect(find.text('15.0 小时'), findsOneWidget); // (16+14)/2
    expect(find.text('-0.6 公斤'), findsOneWidget); // 体重 Δ
    // 周报卡在首屏外（上周小结卡占位），滚动露出。
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pump();
    // 周报（本周 7/27～7/28）：记录 2 条，绿占比 75%（热量 80% 黄）。
    expect(find.text('记录 2 条'), findsOneWidget);
    expect(find.text('绿灯占比 75%'), findsOneWidget);
    expect(find.textContaining('周报还差一点点数据'), findsNothing);

    await unmount(tester);
  });

  testWidgets('窄屏 320：成长轨迹四格 2×2 长值不截断（真机走查）', (tester) async {
    // 「15.0 小时」这类长值：单行四等分时代被 ellipsis clamp 到格宽；
    // 2×2 网格下格宽充足。截断判定用宽度一致性——截断时 RenderBox 宽度
    // =约束宽（随屏宽变），未截断=文本固有宽（与屏宽无关）。320 与 800
    // 两档同宽即证明窄屏未被 clamp。
    await seedNutrition('2026-07-26', 2000, entries: 3);
    await seedNutrition('2026-07-28', 1600);
    await seedFast('2026-07-26', 16);
    await seedFast('2026-07-27', 14, qualified: false);

    Future<double> valueWidthAt(double w) async {
      await pumpPage(tester, width: w);
      await tester.dragUntilVisible(
        find.text('15.0 小时'),
        find.byType(ListView),
        const Offset(0, -300),
      );
      final size = (tester.getSize(find.text('15.0 小时'))).width;
      await unmount(tester);
      return size;
    }

    final wide = await valueWidthAt(800);
    final narrow = await valueWidthAt(320);
    expect(narrow, wide);
    expect(tester.takeException(), isNull);
  });

  for (final queue in [ProfileQueue.pending, ProfileQueue.conflict]) {
    testWidgets('体重趋势空数据也显示档案状态 $queue', (tester) async {
      await pumpPage(tester, queue: queue);
      final status = find.byKey(
        ValueKey(
          queue == ProfileQueue.pending ? 'trend.syncStatus' : 'trend.resolve',
        ),
      );
      expect(status, findsNothing);
      await tester.tap(find.text('体重'));
      await tester.pump();
      expect(status, findsOneWidget);
      await unmount(tester);
    });
  }

  testWidgets('体重维度目标线：未设置目标时不画虚线、无差值文案', (tester) async {
    await WeightLogStore(prefs).save('2026-07-26', 65.0);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    await pumpPage(tester);
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final painter =
        tester.widget<CustomPaint>(findTrendPainter()).painter
            as ReportTrendPainter;
    expect(painter.targetValue, isNull);
    expect(find.textContaining('距目标'), findsNothing);

    await unmount(tester);
  });

  testWidgets('体重维度目标线：设置目标后展示差值文案 + painter 目标虚线', (tester) async {
    await WeightLogStore(prefs).save('2026-07-26', 65.0);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    // 设置目标体重（本地档案）→ 差值文案 + 目标虚线。
    SharedPreferencesOnboardingStore(prefs).saveProfile(
      const OnboardingProfile(weightKg: 64.4, targetWeightKg: 60.0),
    );
    await pumpPage(tester);
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('距目标还有 4.4 公斤'), findsOneWidget);
    final painter =
        tester.widget<CustomPaint>(findTrendPainter()).painter
            as ReportTrendPainter;
    expect(painter.targetValue, 60.0);
    expect(painter.targetLabel, '目标 60.0 公斤');

    await unmount(tester);
  });

  testWidgets('Y 轴零基线：热量/断食时长零基线、体重保留 min-max（防 14h 贴底误读）', (tester) async {
    await seedNutrition('2026-07-28', 1800);
    await seedFast('2026-07-27', 14);
    await seedFast('2026-07-28', 16);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    await pumpPage(tester);

    // 默认热量维度 → 零基线（min-max 会把 16h→14h 的小波动渲染成贴图底
    // 的「跌到 0」假象，wcg 三轮「趋势 0 值」最终根因）；单位图例独立标注
    // （布局层文本，不画进 Canvas——绘图层左上角与首点数值标签重叠）。
    var painter =
        tester.widget<CustomPaint>(findTrendPainter()).painter
            as ReportTrendPainter;
    expect(painter.zeroBaseline, isTrue);
    expect(find.text('单位：千卡'), findsOneWidget);

    // 断食时长 → 零基线 + 小时图例。
    await tester.tap(find.text('断食时长'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    painter =
        tester.widget<CustomPaint>(findTrendPainter()).painter
            as ReportTrendPainter;
    expect(painter.zeroBaseline, isTrue);
    expect(find.text('单位：小时'), findsOneWidget);

    // 体重 → 保留 min-max（零基线会把 60~80kg 压成顶部平线）+ 公斤图例。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    painter =
        tester.widget<CustomPaint>(findTrendPainter()).painter
            as ReportTrendPainter;
    expect(painter.zeroBaseline, isFalse);
    expect(find.text('单位：公斤'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('P3 体重曲线解锁钩子：<3 条盖遮罩文案，≥3 条正常显示曲线', (tester) async {
    // 2 条记录 → 遮罩「再记录 1 次体重，解锁完整曲线」（曲线仍渲染在遮罩下）。
    await WeightLogStore(prefs).save('2026-07-26', 65.0);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    await pumpPage(tester);
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('再记录 1 次体重，解锁完整曲线'), findsOneWidget);
    expect(findTrendPainter(), findsOneWidget);

    // 补到 3 条 → 遮罩消失（计数经 reportWeightProvider 失效联动重算，
    // 与体重录入链路 light_record_section 的失效口径一致）。
    await WeightLogStore(prefs).save('2026-07-27', 64.7);
    ProviderScope.containerOf(
      tester.element(find.byType(ReportsPage)),
    ).invalidate(reportWeightProvider);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('解锁完整曲线'), findsNothing);
    expect(findTrendPainter(), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('月报卡：月份切换（未来月不可达）+ 四项统计 + 切到空月走空态', (tester) async {
    await seedNutrition('2026-07-26', 2000, entries: 3);
    await seedNutrition('2026-07-28', 1600);
    await seedFast('2026-07-26', 16);
    await seedFast('2026-07-27', 14, qualified: false);
    await WeightLogStore(prefs).save('2026-07-26', 65.0);
    await WeightLogStore(prefs).save('2026-07-28', 64.4);
    await pumpPage(tester);

    // 月报卡在首屏外，滚动露出（累计成果卡插入后位置更低）。
    await tester.drag(find.byType(ListView), const Offset(0, -1000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 当月（2026-07）四项统计。
    expect(find.text('断食达标 1 天'), findsOneWidget); // 仅 7/26 达标
    expect(find.text('记录 3 天'), findsOneWidget); // 断食 7/26、7/27 ∪ 饮食 7/26、7/28
    expect(find.text('平均断食 15 小时'), findsOneWidget); // (16+14)/2
    expect(find.text('月均热量 1800 千卡 · 目标 2000 千卡'), findsOneWidget);
    expect(find.text('蛋白质 100g · 碳水 200g · 脂肪 60g'), findsOneWidget);
    expect(find.text('体重变化 −0.6 kg'), findsOneWidget);

    // 下一月是未来月（now=2026-07-28）→ 禁用；上一月可切。
    final nextButton = find.ancestor(
      of: find.byIcon(Icons.chevron_right),
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(nextButton).onPressed, isNull);
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('2026年6月'), findsOneWidget);
    // 6 月无数据 → 空态。
    expect(find.text('本月暂无记录'), findsOneWidget);
    expect(find.text('断食达标 1 天'), findsNothing);

    // 从 6 月可以回到 7 月。
    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('2026年7月'), findsOneWidget);
    expect(find.text('断食达标 1 天'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('英文渲染：维度/范围/周报双语', (tester) async {
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpPage(tester);

    // 上周小结卡（页顶）英文空态。
    expect(find.text('Last-week recap'), findsOneWidget);
    expect(
      find.text('Log a few days first — see you here next week'),
      findsOneWidget,
    );

    expect(find.text('Growth trends'), findsOneWidget);
    expect(find.text('Weight'), findsOneWidget);
    expect(find.text('Calories'), findsOneWidget);
    expect(find.text('Fasting'), findsOneWidget);
    expect(find.text('7D'), findsOneWidget);
    expect(find.text('30D'), findsOneWidget);
    expect(find.text('90d'), findsOneWidget);
    expect(find.text('1y'), findsOneWidget);
    expect(find.text('7-day journey'), findsOneWidget);
    expect(
      find.text(
        'Your trends are warming up — log a few days to get them moving.',
      ),
      findsOneWidget,
    );

    // 周报与月报在首屏外，滚动露出（累计成果卡插入后位置更低）。
    await tester.drag(find.byType(ListView), const Offset(0, -1000));
    await tester.pump();
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('July 2026'), findsOneWidget);
    expect(find.text('No records this month yet'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await unmount(tester);
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });
}
