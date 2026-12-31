import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/features/account/application/weight_unit_controller.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/account/presentation/profile_number_field.dart';
import 'package:eatwise/features/fasting/domain/fasting_types.dart';
import 'package:eatwise/features/fasting/domain/weight_loss_plan.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 减重目标字段组（阶段 B：onboarding 目标页与「我的-身体档案」共用控件）。
///
/// 目标体重 + 目标日期（快捷 4/8/12 周 + 自定义日期）；均可留空/清空，
/// 非空体重做取值域校验（25–300 kg，[isValidTargetWeightKg]），非法输入通过
/// [onChanged] 上报 isValid=false 由父级禁用提交。
///
/// 目标体重与身体档案/记录弹窗同款「公斤/斤」切换（共用 weightUnitProvider
/// 偏好）——存储与校验一律 kg（斤 ÷2）。
class WeightGoalFields extends ConsumerStatefulWidget {
  const WeightGoalFields({
    super.key,
    this.units,
    required this.today,
    required this.onChanged,
    this.initialWeightKg,
    this.initialDate,
  });

  /// 计算基准日（快捷周数与日期 picker 的下界；测试注入固定时钟）。
  final LocalDate today;

  /// 初始目标体重（kg）。
  final double? initialWeightKg;

  /// 初始目标日期。
  final LocalDate? initialDate;

  /// 取值变化回调（weightKg/date 均可空 = 清空；isValid 为整体可提交性）。
  final void Function(double? weightKg, LocalDate? date, bool isValid)
  onChanged;

  final WeightFormUnits? units;

  @override
  ConsumerState<WeightGoalFields> createState() => _WeightGoalFieldsState();
}

class _WeightGoalFieldsState extends ConsumerState<WeightGoalFields> {
  final _weightFocus = FocusNode();
  late WeightUnit _unit;
  late final TextEditingController _weightController;
  late LocalDate? _date = widget.initialDate;

  /// 目标日期取值域：明天 ~ 2 年内（与服务端 DTO 校验同口径）。
  DateTime get _firstDate =>
      DateTime.utc(widget.today.year, widget.today.month, widget.today.day + 1);

  DateTime get _lastDate =>
      DateTime.utc(widget.today.year + 2, widget.today.month, widget.today.day);

  @override
  void initState() {
    super.initState();
    _unit = widget.units?.unit ?? ref.read(weightUnitProvider);
    // 存储值一律 kg：选斤时预填换算后的斤数。
    final w = widget.initialWeightKg;
    _weightController = TextEditingController(
      text: w == null ? '' : formatWeightForUnit(w, _unit),
    );
    widget.units?.target = _weightController;
    _preserved = _weightController.text;
    widget.units?.precisionChecks[_weightController] = () => !_tooPrecise;
    widget.units?.fields[_weightController] = _applyUnit;
    widget.units?.focus[_weightController] = _weightFocus;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _emit();
    });
  }

  @override
  void dispose() {
    widget.units?.precisionChecks.remove(_weightController);
    widget.units?.fields.remove(_weightController);
    widget.units?.focus.remove(_weightController);
    _weightFocus.dispose();
    _weightController.dispose();
    super.dispose();
  }

  /// 当前输入换算为存储单位 kg（选斤时 ÷2；非法/留空返回 null）。
  double? get _weightKg {
    final raw = _weightController.text.trim();
    if (raw.isEmpty) return null;
    final value = parseWeightNumber(raw);
    if (value == null) return null;
    return _unit == WeightUnit.jin ? jinToKg(value) : value;
  }

  late String _preserved;
  bool get _tooPrecise =>
      excessWeightPrecision(_weightController.text, _unit, _preserved);

  String? _weightError(Translations t) {
    if (_tooPrecise) return t.onboarding.profile.weightPrecision;
    final raw = _weightController.text.trim();
    if (raw.isEmpty) return null;
    // 校验按存储单位 kg（25–300）：斤输入先换算再判定。
    if (incompleteWeight(raw)) return t.onboarding.profile.weightIncomplete;
    if (!canConvertWeight(raw) && double.tryParse(raw) == null) {
      return t.onboarding.profile.weightFormat;
    }
    final kg = _weightKg;
    if (kg == null || !isValidTargetWeightKg(kg)) {
      return _unit == WeightUnit.jin
          ? t.onboarding.goal.targetWeightInvalidJin
          : t.onboarding.goal.targetWeightInvalid;
    }
    return null;
  }

  /// 切换公斤/斤：写偏好（weightUnitProvider 为单一事实源，本控件与同页
  /// 其他体重输入经 listen 同步换算，三处输入共用）。
  void _onUnitChanged(WeightUnit unit) {
    if (unit == _unit) return;
    if (widget.units?.change(unit, manual: true) == false ||
        _tooPrecise ||
        !canSwitchWeight(_weightController.text, _unit, target: true)) {
      return;
    }
    ref.read(weightUnitProvider.notifier).setUnit(unit);
    _applyUnit(unit); // 偏好已由他处更改时，本字段可能仍保留原单位。
  }

  /// 应用新单位：已输入的数值按旧单位换算成 kg 后以新单位重填
  /// （非法输入保留原文，交由校验提示）。
  void _applyUnit(WeightUnit unit) {
    if (_tooPrecise ||
        !canSwitchWeight(_weightController.text, _unit, target: true)) {
      return;
    }
    if (unit == _unit) return;
    // 输入值按旧单位解释：旧单位是斤则先 ÷2 回到 kg，再以新单位重填。
    final parsed = parseWeightNumber(_weightController.text.trim());
    final kg = parsed == null
        ? null
        : (_unit == WeightUnit.jin ? jinToKg(parsed) : parsed);
    setState(() => _unit = unit);
    if (kg != null) {
      _preserved = formatWeightForUnit(kg, unit);
      _weightController.text = _preserved;
    }
    _emit();
  }

  void _emit() {
    final t = Translations.of(context);
    widget.onChanged(_weightKg, _date, _weightError(t) == null);
  }

  void _setDate(LocalDate? date) {
    setState(() => _date = date);
    _emit();
  }

  Future<void> _pickDate() async {
    final t = Translations.of(context);
    final date = _date;
    final requested = date == null
        ? _firstDate
        : DateTime.utc(date.year, date.month, date.day);
    final initial = requested.isBefore(_firstDate)
        ? _firstDate
        : requested.isAfter(_lastDate)
        ? _lastDate
        : requested;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: _firstDate,
      lastDate: _lastDate,
      // 自定义日期受服务端 ≤2 年约束（picker 下界为本地明天）。
      helpText: t.onboarding.goal.customDate,
      confirmText: t.common.action.confirm,
      cancelText: t.common.action.cancel,
    );
    if (mounted && picked != null) {
      _setDate(LocalDate(picked.year, picked.month, picked.day));
    }
  }

  @override
  Widget build(BuildContext context) {
    // 单位偏好为单一事实源：同页其他体重输入切换时此处同步换算。
    ref.listen<WeightUnit>(weightUnitProvider, (prev, next) {
      if (widget.units case final units?) {
        units.change(next);
      } else {
        _applyUnit(next);
      }
    });
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Offstage(
          offstage:
              widget.units != null &&
              MediaQuery.orientationOf(context) == Orientation.landscape &&
              View.of(context).viewInsets.bottom > 0,
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _unit == WeightUnit.jin
                      ? t.onboarding.goal.targetWeightLabelJin
                      : t.onboarding.goal.targetWeightLabel,
                  style: textStyles.textSm.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
              SegmentedButton<WeightUnit>(
                key: const ValueKey<String>('goal.weightUnit'),
                segments: <ButtonSegment<WeightUnit>>[
                  ButtonSegment<WeightUnit>(
                    value: WeightUnit.kg,
                    label: Text(t.onboarding.profile.weightUnitKg),
                  ),
                  ButtonSegment<WeightUnit>(
                    value: WeightUnit.jin,
                    label: Text(t.onboarding.profile.weightUnitJin),
                  ),
                ],
                selected: <WeightUnit>{_unit},
                onSelectionChanged: (selection) =>
                    _onUnitChanged(selection.first),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.s1),
        ProfileNumberField(
          suggestion: _tooPrecise
              ? suggestedWeight(_weightController.text, _unit, target: true)
              : null,
          node: _weightFocus,
          inputKey: const ValueKey<String>('goal.targetWeight'),
          controller: _weightController,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          onChanged: (_) {
            setState(() {}); // 触发错误文案刷新
            _emit();
          },
          style: textStyles.textBase,
          decoration: InputDecoration(
            hintText: _unit == WeightUnit.jin
                ? t.onboarding.goal.targetWeightHintJin
                : t.onboarding.goal.targetWeightHint,
            errorText: _weightError(t),
            filled: true,
            fillColor: colors.bgSecondary,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: colors.border),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: colors.border),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.s4),
        Text(
          t.onboarding.goal.targetDateLabel,
          style: textStyles.textSm.copyWith(color: colors.textSecondary),
        ),
        const SizedBox(height: AppSpacing.s2),
        Wrap(
          spacing: AppSpacing.s2,
          runSpacing: AppSpacing.s2,
          children: <Widget>[
            for (final weeks in const <int>[4, 8, 12])
              ChoiceChip(
                key: ValueKey<String>('goal.quickWeeks.$weeks'),
                label: Text(t.onboarding.goal.quickWeeks(weeks: weeks)),
                selected:
                    _date != null &&
                    daysBetweenLocalDate(widget.today, _date!) == weeks * 7,
                onSelected: (_) => _setDate(widget.today.addDays(weeks * 7)),
              ),
            ActionChip(
              key: const ValueKey<String>('goal.customDate'),
              label: Text(t.onboarding.goal.customDate),
              onPressed: _pickDate,
            ),
            if (_date != null)
              ActionChip(
                key: const ValueKey<String>('goal.clearDate'),
                avatar: const Icon(Icons.close, size: 16),
                label: Text(t.onboarding.goal.clearDate),
                onPressed: () => _setDate(null),
              ),
          ],
        ),
        if (_date != null) ...<Widget>[
          const SizedBox(height: AppSpacing.s2),
          Text(
            formatLocalDate(context, _date!),
            key: const ValueKey<String>('goal.datePreview'),
            style: textStyles.textSm.copyWith(color: colors.actionPrimary),
          ),
        ],
      ],
    );
  }
}

/// 本地日期展示格式化（zh-CN：2026年12月1日；其他：ISO yyyy-MM-dd）。
String formatLocalDate(BuildContext context, LocalDate date) {
  final locale = Localizations.localeOf(context).languageCode;
  if (locale == 'zh') return '${date.year}年${date.month}月${date.day}日';
  return date.toIsoString();
}
