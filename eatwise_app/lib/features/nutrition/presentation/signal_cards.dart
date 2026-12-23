import 'dart:math' as math;

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/exposure_tracker.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/fasting/domain/daily_nutrition.dart';
import 'package:eatwise/features/fasting/domain/nutrient_value.dart';
import 'package:eatwise/features/fasting/domain/nutrition_goal.dart';
import 'package:eatwise/features/fasting/domain/nutrition_types.dart';
import 'package:eatwise/features/nutrition/application/advice_text.dart';
import 'package:flutter/material.dart';

/// 信号灯四卡栅格（设计稿 §4.2-③ `grid auto-fit minmax(150px,1fr)` 的
/// 移动端适配版：最小卡宽 150 是网页画布口径，在窄屏安卓（320–347 逻辑
/// 宽，走查 v1.13.3 实锤退化成 1 卡/行）不适用，降到 136 后 320dp 手机
/// 也能两列），蛋白/碳水/脂肪/热量，每卡三重编码（色+图标+文字，M8
/// 硬性）+ Inter 大数值（已摄入/目标）。
class SignalCardsGrid extends StatelessWidget {
  const SignalCardsGrid({
    required this.intake,
    required this.signal,
    required this.goal,
    required this.mealSegment,
    this.today = true,
    this.onCardTap,
    this.exposureDateKey = '',
    super.key,
  });

  /// 当日累计摄入（hasData=true 时非空）。
  final DailyIntake intake;

  /// 当日信号灯判定结果。
  final DailySignal signal;

  /// 每日营养目标（D-04）。
  final NutritionGoal goal;

  /// 当前餐段（建议模板 `{meal_action}` 插值）。
  final MealSegment mealSegment;
  final bool today;

  /// 卡片点击回调（M4 埋点 signal_card_click 接线；可空）。
  final void Function(NutrientType nutrient, SignalVerdict verdict)? onCardTap;

  /// 曝光去重日期键（§4.1：attribute_date 变化重计；空串表示不区分日期）。
  final String exposureDateKey;

  /// 栅格最小卡宽。〔移动适配修正 v1.13.3〕设计稿 150 为网页画布口径：
  /// 安卓手机页面左右 padding 16×2 后可用宽 288–328，150 口径在 ≤347
  /// 逻辑宽机型上 floor 出 1 列（走查实锤「每卡一行」，iOS ≥375 恰好 2
  /// 列没暴露）。136 = 150 的近似下限，保 320dp 机 2 列、iPad 4 列。
  static const double minCardWidth = 136;

  String _template(NutrientType nutrient) {
    final verdict = signal.verdicts[nutrient]!;
    if (!today) {
      if (verdict.belowRange) return 'nutrition.data.summary.historyAdvice';
      return verdict.zone == SignalZone.green
          ? 'nutrition.data.summary.historyGreen'
          : 'nutrition.data.summary.historyHigh';
    }
    if (verdict.belowRange) return 'nutrition.data.summary.progressAdvice';
    return adviceKeyFor(
      nutrient,
      verdict.subZone,
      zeroIntake: _actualOf(nutrient) == 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    final nutrients = NutrientType.values;
    return LayoutBuilder(
      builder: (context, constraints) {
        // 默认最小宽 136；随系统字号增加卡宽，避免放大字体后仍硬塞两列。
        final cols = math.max(
          1,
          ((constraints.maxWidth + AppSpacing.s4) /
                  (minCardWidth *
                          MediaQuery.textScalerOf(context).scale(14) /
                          14 +
                      AppSpacing.s4))
              .floor(),
        );
        final rows = <Widget>[];
        for (var i = 0; i < nutrients.length; i += cols) {
          final chunk = nutrients.sublist(
            i,
            math.min(i + cols, nutrients.length),
          );
          rows.add(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (var j = 0; j < chunk.length; j++) ...<Widget>[
                    if (j > 0) const SizedBox(width: AppSpacing.s4),
                    Expanded(
                      // 信号灯卡曝光（§3.4 signal_card_expose；组件级
                      // ≥50%+500ms，§4.1；一句话建议并入本事件不单设）。
                      // 去重键含 nutrient+signal_level+日期——内容变化重计。
                      child: ExposureTracker(
                        eventName: 'signal_card_expose',
                        dedupeKey:
                            'analytics:signal:${chunk[j].name}:${signal.verdicts[chunk[j]]!.displayLevel(today)}:$exposureDateKey',
                        properties: <String, Object?>{
                          'nutrient': _nutrientEventValue(chunk[j]),
                          'signal_level': signal.verdicts[chunk[j]]!
                              .displayLevel(today),
                          'advice_template_id': _template(chunk[j]),
                        },
                        child: SignalCard(
                          onOpen: () => onCardTap?.call(
                            chunk[j],
                            signal.verdicts[chunk[j]]!,
                          ),
                          today: today,
                          nutrient: chunk[j],
                          actual: _actualOf(chunk[j]),
                          target: _targetOf(chunk[j]),
                          verdict: signal.verdicts[chunk[j]]!,
                          mealSegment: mealSegment,
                        ),
                      ),
                    ),
                  ],
                  // 末行不足列数时补占位，保持列宽一致。
                  for (var k = chunk.length; k < cols; k++) ...<Widget>[
                    const SizedBox(width: AppSpacing.s4),
                    const Spacer(),
                  ],
                ],
              ),
            ),
          );
          if (i + cols < nutrients.length) {
            rows.add(const SizedBox(height: AppSpacing.s4));
          }
        }
        return Column(children: rows);
      },
    );
  }

  double _actualOf(NutrientType n) => switch (n) {
    NutrientType.kcal => intake.kcal,
    NutrientType.protein => intake.proteinG,
    NutrientType.carb => intake.carbG,
    NutrientType.fat => intake.fatG,
  };

  int _targetOf(NutrientType n) => switch (n) {
    NutrientType.kcal => goal.targetKcal,
    NutrientType.protein => goal.proteinG,
    NutrientType.carb => goal.carbG,
    NutrientType.fat => goal.fatG,
  };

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

/// 单张信号卡（走查反馈紧凑版）：营养名 + 大数值（已摄入/目标）+
/// 三重编码落区徽标。一句话建议不再占卡面（卡片过大主因），收进徽标：
/// 点小徽标弹详情对话框读全警示/建议文案。
class SignalCard extends StatelessWidget {
  const SignalCard({
    required this.nutrient,
    required this.actual,
    required this.target,
    required this.verdict,
    required this.mealSegment,
    this.today = true,
    this.onOpen,
    super.key,
  });

  final NutrientType nutrient;
  final VoidCallback? onOpen;
  final double actual;
  final int target;
  final SignalVerdict verdict;
  final MealSegment mealSegment;
  final bool today;

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;

    final name = switch (nutrient) {
      NutrientType.kcal => t.record.nutrition.kcal,
      NutrientType.protein => t.record.nutrition.protein,
      NutrientType.carb => t.record.nutrition.carb,
      NutrientType.fat => t.record.nutrition.fat,
    };
    final unit = nutrient == NutrientType.kcal
        ? t.record.nutrition.kcalUnit
        : t.record.nutrition.gramUnit;
    final (zoneColor, zoneIcon, zoneLabel) = today && verdict.belowRange
        ? (
            colors.textSecondary,
            Icons.timelapse,
            t.nutrition.data.summary.progressLabel,
          )
        : switch (verdict.zone) {
            SignalZone.green => (
              colors.signalGreen,
              Icons.check_circle,
              t.nutrition.signalCard.zone.green,
            ),
            SignalZone.yellow => (
              colors.signalYellow,
              Icons.error,
              t.nutrition.signalCard.zone.yellow,
            ),
            SignalZone.red => (
              colors.signalRed,
              Icons.cancel,
              t.nutrition.signalCard.zone.red,
            ),
          };
    // 黄灯图标色（v1.16.0）：signalYellow 上白卡仅 1.44:1，图标取
    // signalYellowText；徽标底色保持 zoneColor。
    final zoneIconColor = today && verdict.belowRange
        ? zoneColor
        : verdict.zone == SignalZone.yellow
        ? colors.signalYellowText
        : zoneColor;
    final advice = verdict.belowRange
        ? (today
              ? t.nutrition.data.summary.progressAdvice
              : t.nutrition.data.summary.historyAdvice)
        : !today
        ? (verdict.zone == SignalZone.green
              ? t.nutrition.data.summary.historyGreen
              : t.nutrition.data.summary.historyHigh)
        : adviceTextFor(
            t,
            nutrient: nutrient,
            subZone: verdict.subZone,
            zeroIntake: actual == 0,
            mealAction: mealActionTextFor(t, mealSegment),
          );

    final high =
        !verdict.belowRange &&
        verdict.zone != SignalZone.green &&
        target > 0 &&
        actual > target;
    final summary = t.nutrition.data.summary;
    final detail = [
      if (high)
        summary.excess(
          percent: formatNutrientValue(actual * 100 / target),
          amount: formatNutrientValue(actual - target),
          unit: unit,
        ),
      if (high && actual >= target * 2)
        switch (nutrient) {
          NutrientType.kcal => summary.unusualKcal,
          NutrientType.protein => summary.unusualProtein,
          NutrientType.carb => summary.unusualCarb,
          NutrientType.fat => summary.unusualFat,
        }
      else
        advice,
    ].join('\n\n');
    void openAdviceDialog() {
      onOpen?.call();
      showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          key: ValueKey<String>('signal.advice.$nutrient'),
          title: Row(
            children: <Widget>[
              Icon(zoneIcon, color: zoneIconColor, size: 20),
              const SizedBox(width: AppSpacing.s2),
              Expanded(
                child: Text(
                  '$name · $zoneLabel',
                  style: textStyles.textLg,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          scrollable: true,
          content: Text(detail, style: textStyles.textBase),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(t.common.action.confirm),
            ),
          ],
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: openAdviceDialog,
      child: Semantics(
        button: true,
        label: '$name $zoneLabel',
        child: Material(
          color: colors.bgSecondary,
          borderRadius: radii.rLg,
          child: Container(
            padding: const EdgeInsets.all(AppSpacing.s4),
            decoration: AppSurfaces.card(colors, shadows, onMaterial: true),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  name,
                  style: textStyles.textSm.copyWith(color: colors.textPrimary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: AppSpacing.s1),
                // 主数值保留完整位数；极长值缩放，正常大字体由栅格减列承接。
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    formatNutrientValue(actual),
                    style: textStyles.text3xl.copyWith(
                      color: colors.textPrimary,
                    ),
                    maxLines: 1,
                  ),
                ),
                // 目标行窄屏（2 列 ~136dp）整体缩放，不省略号（同 pro 表
                // v1.13.3 手法）。
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '/ ${t.nutrition.data.proDetails.target} $target $unit',
                    style: textStyles.textXs.copyWith(
                      color: colors.textSecondary,
                    ),
                    maxLines: 1,
                    softWrap: false,
                  ),
                ),
                const SizedBox(height: AppSpacing.s2),
                // 三重编码：色 + 图标 + 文字（绝不单靠颜色，PRD M8）；点徽标
                // 弹详情对话框读一句话建议（卡片瘦身，警示信息按需查看）。
                Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(
                    key: ValueKey<String>('signal.zone.$nutrient'),

                    child: Ink(
                      height: 44,
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s2,
                      ),
                      decoration: BoxDecoration(
                        color: zoneColor.withValues(alpha: 0.16),
                        borderRadius: radii.rFull,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(zoneIcon, color: zoneIconColor, size: 16),
                          const SizedBox(width: AppSpacing.s1),
                          Flexible(
                            child: Text(
                              zoneLabel,
                              style: textStyles.textXs.copyWith(
                                color: colors.textPrimary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          // 提示图标取落区文字色（黄灯用 signalYellowText 保证
                          // 白卡可读）——旧 textSecondary 灰与正文同色，可点击
                          // 感知弱（走查）。
                          Icon(
                            Icons.info_outline_rounded,
                            color: zoneIconColor,
                            size: 14,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
