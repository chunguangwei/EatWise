import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/analytics/scroll_depth_tracker.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/time/calendar_day.dart';
import 'package:eatwise/core/widgets/adaptive_layout.dart';
import 'package:eatwise/features/fasting/domain/nutrition_types.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/health/application/activity_summary_provider.dart';
import 'package:eatwise/features/health/application/exercise_goals_controller.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/health/presentation/health_widgets.dart';
import 'package:eatwise/features/nutrition/application/nutrition_data_controller.dart';
import 'package:eatwise/features/nutrition/presentation/daily_energy_card.dart';
import 'package:eatwise/features/nutrition/presentation/date_switcher.dart';
import 'package:eatwise/features/nutrition/presentation/pro_details.dart';
import 'package:eatwise/features/nutrition/presentation/signal_cards.dart';
import 'package:eatwise/features/nutrition/presentation/trend_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// M4 数据页（/data Tab，PRD M4 / 设计稿 §4.2-③）：
/// 顶部日期切换 + 一句话总结（H2 温和语气）→ 信号灯四卡（三重编码 +
/// 一句话建议）→ 专业数据折叠 → 近 7 日趋势图（区段间距 32）。
///
/// 当日无记录 → 空态引导去记录（CTA 跳 /record），不渲染误导性信号灯
/// （D-05 / §3.2）；目标走 D-04 兜底时给出补全资料提示。
class NutritionDataPage extends ConsumerStatefulWidget {
  const NutritionDataPage({super.key});

  @override
  ConsumerState<NutritionDataPage> createState() => _NutritionDataPageState();
}

class _NutritionDataPageState extends ConsumerState<NutritionDataPage> {
  @override
  void initState() {
    super.initState();
    // 数据页曝光（§3.4 analytics_page_expose；页面级，session 内去重 §4.1）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 阶段 D：已开启运动数据同步时刷新今日消耗（未开启静默返回）。
      ref.read(healthSyncControllerProvider.notifier).refresh();
      final selected = ref.read(selectedDateProvider);
      final now = DateTime.now();
      final dateOffset = calendarDaysBetween(selected, now);
      ref
          .read(analyticsServiceProvider)
          .trackExpose(
            'analytics_page_expose',
            dedupeKey: 'analytics:page:$dateOffset',
            properties: <String, Object?>{
              'date_offset': dateOffset,
              'has_record': ref.read(daySignalsProvider).hasData,
            },
          );
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;

    final intake = ref.watch(dayIntakeProvider);
    final signal = ref.watch(daySignalsProvider);
    final goal = ref.watch(nutritionGoalProvider);
    final tone = ref.watch(daySummaryProvider);
    final mealSegment = ref.watch(mealSegmentProvider);
    final isLocalEstimate =
        ref.watch(dayCacheProvider).valueOrNull?.isLocalEstimate ?? false;
    // 信号卡曝光去重日期键（§4.1：attribute_date 变化重计）。
    final dateOffset = calendarDaysBetween(
      ref.watch(selectedDateProvider),
      DateTime.now(),
    );

    final today =
        dateOnly(ref.watch(selectedDateProvider)) ==
        dateOnly(ref.watch(nutritionNowProvider));
    final summaryText = switch (tone) {
      DaySummaryTone.inProgress => t.nutrition.data.summary.inProgress,
      DaySummaryTone.empty => t.nutrition.data.summary.empty,
      DaySummaryTone.allGreen => t.nutrition.data.summary.allGreen,
      DaySummaryTone.hasYellow ||
      DaySummaryTone.hasRed => _rangeSummary(t, signal.verdicts, today),
    };

    return Scaffold(
      backgroundColor: colors.bgPrimary,
      appBar: AppBar(
        backgroundColor: colors.bgPrimary,
        title: Text(t.home.tab.data, style: textStyles.textXl),
      ),
      body: SafeArea(
        // 数据页滚动深度（§4.2 scroll_depth，page=analytics）。
        child: ScrollDepthTracker(
          page: 'analytics',
          child: AdaptiveSections(
            splitWidth: 624,
            padding: const EdgeInsets.all(AppSpacing.s4),
            header: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: const DateSwitcher(),
                ),
              ),
              const SizedBox(height: AppSpacing.s4),
            ],
            primary: <Widget>[
              DailyEnergyCard(
                intakeKcal: intake != null && intake.entryCount > 0
                    ? intake.kcal
                    : null,
                targetKcal: goal.targetKcal,
                historical:
                    dateOnly(ref.watch(selectedDateProvider)) !=
                    dateOnly(ref.watch(nutritionNowProvider)),
              ),
              const SizedBox(height: AppSpacing.s6),
              // 一句话总结（H2，温和品牌语气）。
              if (signal.hasData)
                Text(
                  summaryText,
                  style: textStyles.textXl.copyWith(color: colors.textPrimary),
                ),
              // D-04 兜底目标 → 引导补全资料（点击跳「我的-身体档案」）。
              if (goal.usedFallback) ...<Widget>[
                if (signal.hasData) const SizedBox(height: AppSpacing.s4),
                _HintBanner(
                  icon: Icons.info_outline_rounded,
                  text: t.nutrition.data.summary.fallbackGoal,
                  onTap: () => context.push('/settings/body-profile'),
                ),
              ],
              // 本地预估角标（§2.6：isLocalEstimate 时注明待云端校准）。
              if (signal.hasData && isLocalEstimate) ...<Widget>[
                const SizedBox(height: AppSpacing.s1),
                Text(
                  t.nutrition.data.localEstimate,
                  style: textStyles.textXs.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.s6),
              // 信号灯区：无记录走空态，不出现误导性信号灯（D-05）。
              if (signal.hasData && intake != null)
                SignalCardsGrid(
                  intake: intake,
                  signal: signal,
                  goal: goal,
                  mealSegment: mealSegment,
                  today: today,
                  exposureDateKey: '$dateOffset',
                  onCardTap: (nutrient, verdict) {
                    // 信号灯卡点击（§3.4 signal_card_click）。
                    ref
                        .read(analyticsServiceProvider)
                        .track(
                          'signal_card_click',
                          properties: <String, Object?>{
                            'nutrient': _nutrientEventValue(nutrient),
                            'signal_level': verdict.displayLevel(today),
                          },
                        );
                  },
                )
              else
                FilledButton.icon(
                  onPressed: () => context.go('/record'),
                  icon: const Icon(Icons.add_rounded),
                  label: Text(t.home.data.cta),
                ),
              if (signal.hasData && intake != null) ...<Widget>[
                const SizedBox(height: AppSpacing.s6),
                ProDetailsSection(intake: intake, goal: goal),
              ],
              const SizedBox(height: AppSpacing.s6),
            ],
            secondary: <Widget>[
              TrendChartSection(
                showRecordAction: signal.hasData && intake != null,
              ),
              const SizedBox(height: AppSpacing.s4),
              const _HealthBurnSection(),
              TextButton.icon(
                onPressed: () => context.push('/data/reports'),
                icon: const Icon(Icons.insights_rounded),
                label: Text(t.reports.entry),
              ),
              // 合规 §5.1：「非医疗建议」数据页底部常驻。
              const SizedBox(height: AppSpacing.s6),
              Text(
                t.legal.disclaimer.short,
                style: textStyles.textXs.copyWith(color: colors.textSecondary),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _rangeSummary(
    Translations t,
    Map<NutrientType, SignalVerdict> verdicts,
    bool today,
  ) {
    final names = t.record.nutrition;
    final high = <String>[], low = <String>[];
    for (final item in verdicts.entries) {
      final verdict = item.value;
      if (verdict.zone == SignalZone.green || today && verdict.belowRange) {
        continue;
      }
      final name = switch (item.key) {
        NutrientType.kcal => names.kcal,
        NutrientType.protein => names.protein,
        NutrientType.carb => names.carb,
        NutrientType.fat => names.fat,
      };
      (verdict.belowRange ? low : high).add(name);
    }
    final sep = LocaleSettings.currentLocale == AppLocale.en ? ', ' : '、';
    final labels = t.nutrition.data.summary;
    return [
      if (high.isNotEmpty) labels.aboveRange(items: high.join(sep)),
      if (low.isNotEmpty) labels.belowRange(items: low.join(sep)),
    ].join('\n');
  }

  /// NutrientType → 事件字典 nutrient 枚举（§3.4：kcal → calorie）。
  static String _nutrientEventValue(NutrientType nutrient) {
    return switch (nutrient) {
      NutrientType.kcal => 'calorie',
      NutrientType.protein => 'protein',
      NutrientType.carb => 'carb',
      NutrientType.fat => 'fat',
    };
  }
}

/// 兜底/提示横幅（温和语气，非警告；onTap 非空时可点击并带跳转箭头）。
class _HintBanner extends StatelessWidget {
  const _HintBanner({required this.icon, required this.text, this.onTap});

  final IconData icon;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    return Material(
      color: colors.brandPrimary.withValues(alpha: 0.08),
      borderRadius: radii.rMd,
      child: InkWell(
        key: const ValueKey<String>('nutrition.data.hintBanner'),
        borderRadius: radii.rMd,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.s3),
          child: Row(
            children: <Widget>[
              Icon(icon, size: 18, color: colors.brandPrimary),
              const SizedBox(width: AppSpacing.s2),
              Expanded(
                child: Text(
                  text,
                  style: textStyles.textSm.copyWith(color: colors.textPrimary),
                ),
              ),
              if (onTap != null)
                Icon(
                  Icons.chevron_right,
                  size: 18,
                  color: colors.textSecondary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 只展示今天的活动；历史营养日期不能配上今天的系统健康汇总。
/// 首页与本页共享 activitySummaryProvider；无系统数据时使用手动记录。
class _HealthBurnSection extends ConsumerWidget {
  const _HealthBurnSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final state = ref.watch(healthSyncControllerProvider);
    // 历史摄入不能与今天的设备活动混在一起展示。
    if (dateOnly(ref.watch(selectedDateProvider)) !=
        dateOnly(ref.watch(nutritionNowProvider))) {
      return const SizedBox.shrink();
    }
    final activity = ref.watch(activitySummaryProvider);
    final steps = activity.steps;
    final burnKcal = activity.burnKcal;
    final unsupported = state.status == HealthSyncStatus.unsupported;
    if (burnKcal == null && steps == null && !unsupported) {
      return const SizedBox.shrink();
    }
    final goals = ref.watch(exerciseGoalsProvider);
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s6),
      child: TodayBurnCard(
        steps: steps,
        burnKcal: burnKcal,
        estimated: false,
        sourceNote: burnKcal == null
            ? null
            : activity.systemEnergy
            ? t.nutrition.data.burn.systemSource
            : t.nutrition.data.burn.manualSource,
        manualKcal: activity.systemEnergy ? activity.manualKcal : null,
        burnGoalKcal: goals.burnGoalKcal,
        stepsGoal: goals.stepsGoal,
        stepsGuide: unsupported && steps == null
            ? t.nutrition.data.burn.manualGuide
            : null,
      ),
    );
  }
}
