import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/chart_labels.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/core/widgets/quiet_tabs.dart';
import 'package:eatwise/features/account/application/weight_unit_controller.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/reports/application/report_aggregation.dart'
    show TrendBucket, TrendPoint;
import 'package:eatwise/features/reports/application/reports_controller.dart';
import 'package:eatwise/features/reports/domain/weight_curve_unlock.dart';
import 'package:eatwise/features/reports/domain/weight_progress.dart';
import 'package:eatwise/features/reports/presentation/fasting_trend_grid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart' show DateFormat;

/// M6 趋势图区（PRD M6 / 设计稿信息图 ⑦）：
/// 三维切换（体重/热量/断食）× 四档时间范围（7/30/90/365 天）。
///
/// 2026-09-30 长期趋势改造，解决两个长期存在的展示缺陷：
/// - **断食维度此前只有达标/未达标二元格，没有时长趋势**：`actualSec` 一直
///   有存储，但 14:10 达标与 18:6 达标在格子上完全一样，用户看不出自己的
///   断食时长在变长还是变短。现断食维度拆「时长 / 坚持度」双视图，时长走
///   折线（与体重/热量同一套 painter），坚持度保留三态格。
/// - **窗口上限 30 天**：补 90 天（按周聚合）与 1 年（按自然月聚合）两档，
///   长窗口不再逐日画点（365 个点会糊成噪声），分桶均值可横向比较。
///
/// 空数据走引导空态（四态规范 3.2.2：主文案 + CTA），不渲染空坐标轴。
class ReportTrendSection extends ConsumerStatefulWidget {
  const ReportTrendSection({super.key});

  @override
  ConsumerState<ReportTrendSection> createState() => _ReportTrendSectionState();
}

/// 断食维度的两个视图。
enum _FastingView { duration, consistency }

class _ReportTrendSectionState extends ConsumerState<ReportTrendSection> {
  _FastingView _fastingView = _FastingView.duration;

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    final trend = t.reports.trend;

    final dimension = ref.watch(reportDimensionProvider);
    final range = ref.watch(reportRangeProvider);
    final points = ref.watch(trendPointsProvider);
    final jin =
        dimension == ReportDimension.weight &&
        ref.watch(weightUnitProvider) == WeightUnit.jin;
    final strings = Translations.of(context);
    final body = strings.settings.bodyProfile;
    final queue = dimension == ReportDimension.weight
        ? ref.watch(profileQueueProvider)
        : ProfileQueue.empty;
    final synced =
        dimension == ReportDimension.weight &&
        queue == ProfileQueue.empty &&
        ref.watch(recentProfileAckProvider);
    final conflict = queue == ProfileQueue.conflict;
    String goalLine(double kg) => jin
        ? body.lineJin(value: weightText(displayJin(kg)))
        : trend.targetLine(kg: weightText(kg));
    final hasAny = points.any((p) => p.value != null);

    // 断食·坚持度视图：短窗口三态格，长窗口达标率折线。
    final isFastingConsistency =
        dimension == ReportDimension.fasting &&
        _fastingView == _FastingView.consistency;

    // 阶段 C：体重维度叠加目标体重参考线 + 差值文案（未设置目标不画）。
    final targetKg = dimension == ReportDimension.weight
        ? ref.watch(weightTargetProvider)
        : null;
    final weights = targetKg == null
        ? null
        : ref.watch(reportWeightProvider).valueOrNull;
    final latestWeight = weights == null || weights.isEmpty
        ? null
        : weights[weights.keys.reduce((a, b) => a.compareTo(b) > 0 ? a : b)];
    final remaining = targetKg == null || latestWeight == null
        ? null
        : remainingWeightKg(
            ref.watch(weightPlanProvider)?.start,
            latestWeight,
            targetKg,
          );
    // P3 体重曲线解锁钩子：记录 <3 条时图表盖半透明遮罩引导继续记录。
    final weightUnlockRemaining = dimension == ReportDimension.weight
        ? weightRecordsToUnlock(ref.watch(weightRecordCountProvider))
        : 0;

    final end = ref.watch(reportsNowProvider);
    final locale = Localizations.localeOf(context).toString();

    // 绘制序列：坚持度长窗口取达标率，其余取分桶均值。
    final drawPoints = isFastingConsistency && range.isLongRange
        ? ref.watch(fastingQualifiedRatePointsProvider)
        : points;
    final values = drawPoints
        .map((p) => jin && p.value != null ? displayJin(p.value!) : p.value)
        .toList(growable: false);
    final labels = _labelsFor(drawPoints, range, locale);

    final isRate = isFastingConsistency && range.isLongRange;
    final unit = isRate
        ? '%'
        : switch (dimension) {
            ReportDimension.weight =>
              jin ? strings.onboarding.profile.weightUnitJin : trend.unit.kg,
            ReportDimension.kcal => trend.unit.kcal,
            ReportDimension.fasting => trend.unit.hour,
          };
    // 达标率序列按百分比展示（0..1 → 0..100）。
    final drawValues = isRate
        ? values.map((v) => v == null ? null : v * 100).toList(growable: false)
        : values;
    final latestDrawIndex = drawValues.lastIndexWhere((value) => value != null);
    final latestDrawValue = latestDrawIndex < 0
        ? null
        : drawValues[latestDrawIndex]!;
    final showLatestMetric =
        latestDrawValue != null &&
        !(isFastingConsistency && !range.isLongRange);

    return Container(
      padding: const EdgeInsets.all(AppSpacing.s4),
      decoration: AppSurfaces.card(colors, shadows),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            trend.title,
            style: textStyles.textLg.copyWith(
              color: colors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: AppSpacing.s2),
          AppQuietTabs<ReportDimension>(
            values: const <ReportDimension>[
              ReportDimension.weight,
              ReportDimension.kcal,
              ReportDimension.fasting,
            ],
            selected: dimension,
            labelOf: (value) => switch (value) {
              ReportDimension.weight => trend.dim.weight,
              ReportDimension.kcal => trend.dim.kcal,
              ReportDimension.fasting => trend.dim.fasting,
            },
            onSelected: ref.read(reportDimensionProvider.notifier).select,
          ),
          AppQuietTabs<ReportRange>(
            values: const <ReportRange>[
              ReportRange.d7,
              ReportRange.d30,
              ReportRange.d90,
              ReportRange.d365,
            ],
            selected: range,
            labelOf: (value) => switch (value) {
              ReportRange.d7 => trend.range.d7,
              ReportRange.d30 => trend.range.d30,
              ReportRange.d90 => trend.range.d90,
              ReportRange.d365 => trend.range.d365,
            },
            onSelected: ref.read(reportRangeProvider.notifier).select,
          ),
          if (synced || queue == ProfileQueue.pending)
            Semantics(
              liveRegion: true,
              child: Text(
                synced ? body.syncedSave : body.pendingSave,
                key: const ValueKey('trend.syncStatus'),
                style: textStyles.textSm.copyWith(color: colors.textPrimary),
              ),
            ),
          if (conflict || queue == ProfileQueue.blocked)
            TextButton.icon(
              key: const ValueKey('trend.resolve'),
              onPressed: () => context.push(
                conflict
                    ? '/settings/body-profile?review=1'
                    : '/settings/body-profile',
              ),
              icon: const Icon(Icons.sync_problem_rounded),
              label: Text(conflict ? body.reviewConflict : body.saveRejected),
            ),
          if (dimension == ReportDimension.fasting)
            AppQuietTabs<_FastingView>(
              values: const <_FastingView>[
                _FastingView.duration,
                _FastingView.consistency,
              ],
              selected: _fastingView,
              labelOf: (value) => switch (value) {
                _FastingView.duration => trend.fastingView.duration,
                _FastingView.consistency => trend.fastingView.consistency,
              },
              onSelected: (value) => setState(() => _fastingView = value),
            ),
          if (showLatestMetric) ...<Widget>[
            if (dimension == ReportDimension.weight && range.isLongRange)
              Text(
                Translations.of(context).settings.bodyProfile.latestMetric,
                style: textStyles.textSm.copyWith(color: colors.textSecondary),
              ),
            if (dimension == ReportDimension.weight &&
                weights != null &&
                weights.isNotEmpty)
              Text(
                trend.measuredOn(
                  date: weights.keys.reduce(
                    (a, b) => a.compareTo(b) > 0 ? a : b,
                  ),
                ),
              ),
            const SizedBox(height: AppSpacing.s3),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: <Widget>[
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      dimension == ReportDimension.weight &&
                              latestWeight != null
                          ? weightText(
                              jin ? displayJin(latestWeight) : latestWeight,
                            )
                          : latestDrawValue.toStringAsFixed(
                              latestDrawValue == latestDrawValue.roundToDouble()
                                  ? 0
                                  : dimension == ReportDimension.kcal || isRate
                                  ? 0
                                  : 1,
                            ),
                      style: textStyles.textDisplay.copyWith(
                        color: colors.textPrimary,
                      ),
                      maxLines: 1,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.s1),
                Text(
                  unit,
                  style: textStyles.textSm.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.s4),
          if (!hasAny)
            _TrendEmpty(dimension: dimension)
          // 断食·坚持度 + 短窗口：三态格（连续性直读，无记录 ≠ 断签）。
          else if (isFastingConsistency && !range.isLongRange)
            FastingTrendGrid(
              states: ref.watch(fastingDayStatesProvider),
              end: end,
            )
          else ...<Widget>[
            // 单位图例放布局层（图表上方），不画进 Canvas——绘图层左上角
            // 会与首点（x=0）数值标签重叠。达标率视图无单位，标「达标率」。
            Text(
              isRate ? trend.qualifiedRate : trend.unitLegend(unit: unit),
              style: textStyles.textXs.copyWith(color: colors.textSecondary),
              maxLines: 1,
            ),
            if (targetKg != null)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s2),
                child: Text(
                  goalLine(targetKg),
                  style: textStyles.textSm.copyWith(color: colors.textPrimary),
                ),
              ),
            const SizedBox(height: AppSpacing.s4),
            SizedBox(
              height: 184 + MediaQuery.textScalerOf(context).scale(24),
              width: double.infinity,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  CustomPaint(
                    painter: ReportTrendPainter(
                      values: drawValues,
                      labels: labels,
                      lineColor: isRate
                          ? colors.ringExercise
                          : colors.brandPrimary,
                      labelColor: colors.textSecondary,
                      labelStyle: textStyles.textXs,
                      textScaler: MediaQuery.textScalerOf(context),
                      fractionDigits:
                          dimension == ReportDimension.kcal || isRate ? 0 : 1,
                      // 体重保留 min-max 量程（零基线会压平 60~80kg 曲线）；
                      // 热量/断食时长/达标率零基线，杜绝「14h 贴图底被当 0」。
                      zeroBaseline: dimension != ReportDimension.weight,
                      targetValue: jin && targetKg != null
                          ? displayJin(targetKg)
                          : targetKg,
                      targetColor: colors.brandAccent,
                      targetLabel: targetKg == null ? null : goalLine(targetKg),
                    ),
                  ),
                  // 解锁钩子遮罩（半透明，曲线隐约可见但数值不可读）。
                  if (weightUnlockRemaining > 0)
                    Container(
                      decoration: BoxDecoration(
                        color: colors.bgPrimary.withValues(alpha: 0.72),
                        borderRadius: radii.rMd,
                      ),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.all(AppSpacing.s4),
                      child: Text(
                        trend.weightUnlock(count: weightUnlockRemaining),
                        style: textStyles.textSm.copyWith(
                          color: colors.textSecondary,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                ],
              ),
            ),
            // 长窗口分桶说明：避免用户把「周均值」误读成「某一天」。
            if (range.isLongRange)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s2),
                child: Text(
                  range.bucket == TrendBucket.month
                      ? trend.bucketNote.month
                      : trend.bucketNote.week,
                  style: textStyles.textXs.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
            // 断食·时长视图：说明补签不计时长（否则用户会觉得数字对不上）。
            if (dimension == ReportDimension.fasting &&
                _fastingView == _FastingView.duration)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s2),
                child: Text(
                  trend.makeupExcluded,
                  style: textStyles.textXs.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
            // 当前体重与目标差值（最新一条记录 vs 目标）。
            if (remaining != null)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s2),
                child: Text(
                  remaining > 0
                      ? jin
                            ? body.goalJin(
                                value: weightText(displayJin(remaining)),
                              )
                            : trend.toGoal(kg: weightText(remaining))
                      : trend.goalReached,
                  style: textStyles.textSm.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  /// 底部稀疏日期标签：逐日窗口按「每 N 天一个」，分桶窗口每桶一个标签。
  List<String?> _labelsFor(
    List<TrendPoint> points,
    ReportRange range,
    String locale,
  ) {
    if (range.isLongRange) {
      // 分桶：桶数本就不多（90 天≈13 周、365 天≈12 月），隔一个标一个。
      final every = points.length > 8 ? 2 : 1;
      return List<String?>.generate(points.length, (i) {
        if (i % every != 0 && i != points.length - 1) return null;
        return range.bucket == TrendBucket.month
            ? DateFormat.yM(locale).format(points[i].start)
            : DateFormat.Md(locale).format(points[i].start);
      });
    }
    final every = (points.length / 5).ceil();
    return List<String?>.generate(points.length, (i) {
      if (i % every != 0 && i != points.length - 1) return null;
      return DateFormat.Md(locale).format(points[i].start);
    });
  }
}

/// 趋势空态：引导文案 + 按维度给 CTA（不渲染空坐标轴）。
class _TrendEmpty extends StatelessWidget {
  const _TrendEmpty({required this.dimension});

  final ReportDimension dimension;

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final trend = t.reports.trend;

    // 体重录入入口〔遗留〕record 模块落地前先跳记录页。
    final (cta, route) = switch (dimension) {
      ReportDimension.weight => (trend.ctaWeight, '/record'),
      ReportDimension.kcal => (trend.ctaRecord, '/record'),
      ReportDimension.fasting => (trend.ctaFast, '/'),
    };

    return SizedBox(
      width: double.infinity,
      child: Column(
        children: <Widget>[
          const SizedBox(height: AppSpacing.s4),
          Icon(Icons.show_chart, color: colors.textSecondary, size: 32),
          const SizedBox(height: AppSpacing.s2),
          Text(
            trend.empty,
            style: textStyles.textSm.copyWith(color: colors.textSecondary),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.s3),
          FilledButton(
            onPressed: () => context.go(route),
            style: FilledButton.styleFrom(
              backgroundColor: colors.actionPrimary,
              foregroundColor: colors.onActionPrimary,
              minimumSize: const Size(0, AppSpacing.s12),
            ),
            child: Text(
              cta,
              style: textStyles.textBase.copyWith(
                color: colors.onActionPrimary,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.s4),
        ],
      ),
    );
  }
}

/// 趋势图：独立数值带 + 折线 + 日期带，优先保留最新值并避让相邻文字。
/// 无记录日（null）跳过不连线段（断点处理）。
class ReportTrendPainter extends CustomPainter {
  ReportTrendPainter({
    required this.values,
    required this.labels,
    required this.lineColor,
    required this.labelColor,
    required this.labelStyle,
    this.textScaler = TextScaler.noScaling,
    this.fractionDigits = 0,
    this.targetValue,
    this.targetColor,
    this.targetLabel,
    this.zeroBaseline = false,
  });

  final List<double?> values;

  /// 与 values 等长；null 表示该点不画日期标签（30 天档稀疏化）。
  final List<String?> labels;
  final Color lineColor;
  final Color labelColor;
  final TextStyle labelStyle;
  final TextScaler textScaler;
  final int fractionDigits;

  /// 目标参考线值（阶段 C：体重维度传目标体重；null 不画）。
  final double? targetValue;

  /// 目标参考线颜色。
  final Color? targetColor;

  /// 目标参考线描述（布局层单独展示，避免盖住曲线）。
  final String? targetLabel;

  /// Y 轴从零起画（热量/断食时长/达标率）：min-max 归一化会把「16h→14h」
  /// 的小幅波动渲染成「跌到图底=0」的视觉假象（2026-10-04 wcg 三轮
  /// 「趋势 0 值」最终根因——数据早已修复，图一直被误读）。体重仍走
  /// min-max（零基线会把 60~80kg 压成顶部一条平线，不可读）。
  final bool zeroBaseline;

  /// 数值标签格式：整数不带小数位（14 而非 14.0），非整数按
  /// [fractionDigits]（保底 1 位）。
  String _fmt(double v) => v == v.roundToDouble()
      ? v.toStringAsFixed(0)
      : !zeroBaseline
      ? weightText(v)
      : v.toStringAsFixed(fractionDigits == 0 ? 1 : fractionDigits);

  @override
  void paint(Canvas canvas, Size size) {
    final present = values.whereType<double>().toList();
    if (present.isEmpty) return;
    var maxV = present.reduce((a, b) => a > b ? a : b);
    var minV = present.reduce((a, b) => a < b ? a : b);
    // 目标线纳入纵向量程，保证参考线可见（不裁剪出图外）。
    final target = targetValue;
    if (target != null) {
      if (target > maxV) maxV = target;
      if (target < minV) minV = target;
    }
    // 零基线维度（热量/断食时长/达标率）：下界钉 0，波动按真实比例呈现。
    if (zeroBaseline && minV > 0) minV = 0;
    // 全相等时给 10% 的纵向余量，避免除零与贴边。
    final span = (maxV - minV) == 0
        ? (maxV == 0 ? 1.0 : maxV * 0.2)
        : maxV - minV;
    final labelHeight = textScaler.scale(12) * 1.4;
    final chartBottom = size.height - labelHeight - 16;
    final chartTop = labelHeight + 24;

    double xOf(int i) => values.length == 1
        ? size.width / 2
        : 8 + (size.width - 16) * i / (values.length - 1);

    Offset pointOf(int i) {
      final v = values[i]!;
      final y = chartBottom - (v - minV) / span * (chartBottom - chartTop);
      return Offset(xOf(i), y);
    }

    // 目标参考虚线（阶段 C：体重目标；先于折线绘制，置于底层）。
    final targetColor = this.targetColor;
    if (target != null && targetColor != null) {
      final targetY =
          chartBottom - (target - minV) / span * (chartBottom - chartTop);
      final dashPaint = Paint()
        ..color = targetColor
        ..strokeWidth = 1;
      const dashWidth = 6.0;
      const dashGap = 4.0;
      for (var x = 0.0; x < size.width; x += dashWidth + dashGap) {
        final end = x + dashWidth;
        canvas.drawLine(
          Offset(x, targetY),
          Offset(end > size.width ? size.width : end, targetY),
          dashPaint,
        );
      }
    }

    // Quiet reference lines separate the plotting area from both label bands.
    final gridPaint = Paint()
      ..color = labelColor.withValues(alpha: 0.12)
      ..strokeWidth = 1;
    for (var row = 0; row <= 2; row++) {
      final y = chartTop + (chartBottom - chartTop) * row / 2;
      canvas.drawLine(Offset(8, y), Offset(size.width - 8, y), gridPaint);
    }
    // 折线（只连接两侧都有值的相邻点）。
    final linePaint = Paint()
      ..color = lineColor
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (var i = 0; i < values.length - 1; i++) {
      if (values[i] != null && values[i + 1] != null) {
        canvas.drawLine(pointOf(i), pointOf(i + 1), linePaint);
      }
    }
    final dotPaint = Paint()..color = lineColor;
    for (var i = 0; i < values.length; i++) {
      if (values[i] != null) canvas.drawCircle(pointOf(i), 3, dotPaint);
    }
    // Values live in their own band, never on top of the line or target.
    final valueLayout = ChartLabelLayout(
      width: size.width,
      style: labelStyle.copyWith(color: lineColor, fontWeight: FontWeight.w600),
      textScaler: textScaler,
    );
    final lastIndex = values.lastIndexWhere((v) => v != null);
    for (final i in {lastIndex, ...chartLabelPriority(values.length)}) {
      final value = values[i];
      if (value == null || (values.length > 10 && i != lastIndex)) continue;
      valueLayout.paint(canvas, _fmt(value), pointOf(i).dx, 0);
    }
    final dateLayout = ChartLabelLayout(
      width: size.width,
      style: labelStyle.copyWith(color: labelColor),
      textScaler: textScaler,
    );
    for (final i in chartLabelPriority(labels.length)) {
      final label = labels[i];
      if (label == null) continue;
      final x = values.length == 1
          ? size.width / 2
          : 8 + (size.width - 16) * i / (values.length - 1);
      dateLayout.paint(canvas, label, x, size.height - labelHeight);
    }
  }

  @override
  bool shouldRepaint(ReportTrendPainter oldDelegate) {
    return oldDelegate.values != values ||
        oldDelegate.labels != labels ||
        oldDelegate.labelColor != labelColor ||
        oldDelegate.labelStyle != labelStyle ||
        oldDelegate.textScaler != textScaler ||
        oldDelegate.lineColor != lineColor ||
        oldDelegate.zeroBaseline != zeroBaseline ||
        oldDelegate.fractionDigits != fractionDigits ||
        oldDelegate.targetColor != targetColor ||
        oldDelegate.targetValue != targetValue ||
        oldDelegate.targetLabel != targetLabel;
  }
}
