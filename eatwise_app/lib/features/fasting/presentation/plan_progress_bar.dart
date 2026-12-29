import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart'
    show fastingClockProvider;
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart'
    show ReportDimension, reportDimensionProvider, weightPlanProvider;
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:eatwise/features/reports/domain/weight_progress.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// 最新一条体重记录（kg）。
final FutureProvider<double?> latestWeightLogProvider = FutureProvider<double?>(
  (ref) {
    ref.watch(weightLogRevisionProvider);
    final store = ref.watch(weightLogStoreProvider);
    final entries = store.loadEntries(
      '2000-01-01',
      localDayKey(ref.watch(localDayProvider)),
    );
    if (entries.isEmpty) return null;
    final latestDate = entries.keys.reduce(
      (a, b) => a.compareTo(b) >= 0 ? a : b,
    );
    return entries[latestDate]!.kg;
  },
);

/// 最早一条体重记录的日期（UTC epoch 秒，本地零点；无记录为 null）。
final FutureProvider<int?> earliestWeightLogUtcProvider = FutureProvider<int?>((
  ref,
) {
  ref.watch(weightLogRevisionProvider);
  final store = ref.watch(weightLogStoreProvider);
  final entries = store.loadEntries(
    '2000-01-01',
    localDayKey(ref.watch(localDayProvider)),
  );
  if (entries.isEmpty) return null;
  final earliestDate = entries.keys.reduce(
    (a, b) => a.compareTo(b) <= 0 ? a : b,
  );
  return DateTime.parse(earliestDate).millisecondsSinceEpoch ~/ 1000;
});

/// 计划进度优先采用目标设定日，旧计划按最早体重记录或方案日期回退。
class PlanProgressBar extends ConsumerWidget {
  const PlanProgressBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;

    final profile = ref.watch(weightPlanProvider);
    final store = ref.watch(onboardingStoreProvider);
    final targetKg = profile?.target;
    if (targetKg == null) return const SizedBox.shrink();

    final latestKg = ref.watch(latestWeightLogProvider).valueOrNull;
    final startKg = profile!.start ?? latestKg;
    if (startKg == null) return const SizedBox.shrink();

    final currentKg = latestKg ?? startKg;
    final lostKg = (weightGrams(startKg) - weightGrams(currentKg)) / 1000;
    final goalKg = (weightGrams(startKg) - weightGrams(targetKg)) / 1000;
    final remaining = remainingWeightKg(profile.start, currentKg, targetKg);
    // 周数：减重目标设定锚点起算（口径见文件头注释）；锚点缺失/未来
    // （防御）按第 1 周。
    final anchorUtc =
        store.loadTargetWeightSetAtUtc() ??
        ref.watch(earliestWeightLogUtcProvider).valueOrNull ??
        store.loadActivePlan()?.startedAtUtc;
    ref.watch(localDayProvider);
    final nowUtc = ref.watch(fastingClockProvider)();
    final week = weightPlanWeek(
      DateTime.fromMillisecondsSinceEpoch(nowUtc * 1000),
      anchorUtc == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(anchorUtc * 1000),
    );

    final progress = goalKg == 0 ? null : (lostKg / goalKg).clamp(0.0, 1.0);
    final summary = t.fasting.home.weightComparison(
      current: weightText(currentKg),
      target: weightText(targetKg),
    );
    final detail = remaining == 0
        ? t.reports.trend.goalReached
        : t.reports.trend.toGoal(kg: weightText(remaining));
    final text = t.fasting.home.weightWeek(week: week, detail: detail);
    final reached = remaining == 0;
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          ref
              .read(reportDimensionProvider.notifier)
              .select(ReportDimension.weight);
          context.push('/data/reports?weight=1');
        },
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: AppSurfaces.card(
            colors,
            Theme.of(context).extension<AppShadows>()!,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      summary,
                      style: textStyles.textSm.copyWith(
                        color: colors.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    color: colors.textSecondary,
                    size: 18,
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Row(
                children: [
                  if (reached) ...[
                    Icon(
                      Icons.check_circle_rounded,
                      size: 16,
                      color: colors.actionPrimary,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      text,
                      style: textStyles.textSm.copyWith(
                        color: reached
                            ? colors.actionPrimary
                            : colors.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              if (progress != null) ...[
                const SizedBox(height: AppSpacing.s1),
                // 保留实际比例，未达标时用独立的终点标记区分接近与达标。
                Row(
                  children: [
                    Expanded(
                      child: LinearProgressIndicator(
                        value: progress,
                        semanticsLabel: '$summary · $text',
                        semanticsValue: '${(progress * 100).floor()}%',
                        minHeight: 5,
                        borderRadius: radii.rFull,
                        backgroundColor: colors.border.withValues(alpha: .3),
                        valueColor: AlwaysStoppedAnimation<Color>(
                          colors.brandPrimary,
                        ),
                      ),
                    ),
                    if (!reached) ...[
                      const SizedBox(width: 4),
                      Icon(
                        Icons.circle_outlined,
                        size: 10,
                        color: colors.textSecondary,
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
