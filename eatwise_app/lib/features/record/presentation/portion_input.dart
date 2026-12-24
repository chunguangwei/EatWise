import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:flutter/material.dart';

/// 份量（克）输入框统一装饰（真机走查：填充底+无边框的样式不像输入框，
/// 用户不知道份量可点改）。
///
/// 明确输入框形态：可见描边（[AppColors.border]）+「克/g」单位后缀 +
/// 标签上浮；点击即聚焦弹键盘（TextField 默认）。食物详情弹层 / 记录页
/// 结果卡 / 拍照明细行三处份量录入共用，校验语义（空/≤0 → 确认禁用 +
/// 行内提示）由调用方维持不变。
InputDecoration portionInputDecoration({
  required Translations t,
  required AppColors colors,
  required AppRadii radii,
  String? helperText,
  Color? invalidColor,
  bool dense = false,
  Color? fillColor,
  bool showLabel = true,
}) {
  return InputDecoration(
    labelText: showLabel ? t.record.amount.label : null,
    // 份量必填行内引导（空/非法时提示，与确认禁用态联动）。
    helperText: helperText,
    helperStyle: invalidColor == null ? null : TextStyle(color: invalidColor),
    floatingLabelStyle: invalidColor == null
        ? null
        : TextStyle(color: invalidColor),
    helperMaxLines: 2,
    suffixText: t.record.nutrition.gramUnit,
    isDense: dense,
    filled: true,
    fillColor: fillColor ?? colors.bgSecondary,
    border: OutlineInputBorder(
      borderRadius: radii.rMd,
      // 可见描边（不再 BorderSide.none）：输入框形态可感知。
      borderSide: BorderSide(color: invalidColor ?? colors.border),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: radii.rMd,
      borderSide: BorderSide(color: invalidColor ?? colors.border),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: radii.rMd,
      borderSide: BorderSide(
        color: invalidColor ?? colors.brandPrimary,
        width: 2,
      ),
    ),
  );
}

/// Use the same actions in the details sheet and the inline portion editor.
class PortionActions extends StatelessWidget {
  const PortionActions({
    required this.confirm,
    required this.onAnother,
    required this.compact,
    super.key,
  });
  final Widget confirm;
  final VoidCallback? onAnother;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final label = Translations.of(context).record.page.addAnother;
    final colors = Theme.of(context).extension<AppColors>()!;
    return LayoutBuilder(
      builder: (context, bounds) {
        final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
        final showLabel =
            !compact &&
            bounds.maxWidth >= 332 * scale.clamp(1.0, 2.0) &&
            scale <= 1.4;
        final shortLabel =
            compact && bounds.maxWidth >= 408 * scale.clamp(1.0, 2.0);
        return Row(
          children: [
            Expanded(child: confirm),
            const SizedBox(width: AppSpacing.s2),
            if (shortLabel)
              Tooltip(
                message: label,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colors.actionPrimary,
                    side: onAnother == null ? BorderSide.none : null,
                    minimumSize: const Size(0, AppSpacing.s12),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: onAnother,
                  icon: const Icon(Icons.playlist_add),
                  label: Text(
                    Translations.of(context).record.page.addAnotherShort,
                  ),
                ),
              )
            else if (showLabel)
              Expanded(
                child: Tooltip(
                  message: label,
                  excludeFromSemantics: true,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: colors.actionPrimary,
                      disabledForegroundColor: colors.textSecondary,
                      disabledBackgroundColor: colors.fillSubtle,
                      side: onAnother == null ? BorderSide.none : null,
                      minimumSize: const Size(0, AppSpacing.s12),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s2,
                      ),
                    ),
                    onPressed: onAnother,
                    child: Text(label, textAlign: TextAlign.center),
                  ),
                ),
              )
            else
              IconButton.outlined(
                tooltip: label,
                style: IconButton.styleFrom(
                  foregroundColor: colors.actionPrimary,
                  disabledForegroundColor: colors.textSecondary,
                  disabledBackgroundColor: colors.fillSubtle,
                  side: onAnother == null ? BorderSide.none : null,
                  minimumSize: const Size.square(AppSpacing.s12),
                ),
                onPressed: onAnother,
                icon: const Icon(Icons.playlist_add),
              ),
          ],
        );
      },
    );
  }
}

// Never filter out signs or separators before validating a pasted value.
FormFieldValidator<String> nutritionFieldValidator(
  BuildContext context, {
  bool energy = false,
}) {
  final labels = Translations.of(context).record;
  return (value) {
    final text = value?.trim() ?? '';
    if (isUnfinishedDecimal(text)) return labels.amount.unfinished;
    final parsed = double.tryParse(text);
    if (text.isEmpty || (parsed != null && parsed < 0)) {
      return labels.customFood.nutritionRequired;
    }
    if (hasFoodAmountFormatError(text) || parsed == null) {
      return labels.amount.formatHint;
    }
    if (parsed > (energy ? 900 : 100)) {
      return energy
          ? labels.customFood.kcalRange
          : labels.customFood.macroRange;
    }
    return null;
  };
}

String portionHint(BuildContext context, String input, {bool compact = false}) {
  final labels = Translations.of(context).record.amount;
  if (isUnfinishedDecimal(input)) return labels.unfinished;
  if (hasFoodAmountFormatError(input)) return labels.formatHint;
  return compact ? labels.rangeHint : labels.invalid;
}

/// Bridge a transient zero inset on rotation. Android Back can dismiss the
/// keyboard without blurring the field, so focus alone must not hide meals.
mixin PortionKeyboard<T extends StatefulWidget> on State<T> {
  final amountFocus = FocusNode();
  Timer? _settling;
  bool _keyboardWasOpen = false;

  @override
  void initState() {
    super.initState();
    amountFocus.addListener(_focusChanged);
  }

  void _focusChanged() {
    if (mounted) setState(() {});
  }

  // Floating IMEs may report just a bottom navigation strip. Keep a dismiss action on the
  // leading edge, away from the usual floating position on the right.
  Widget? floatingDismiss(BuildContext context) =>
      amountFocus.hasFocus &&
          MediaQuery.viewInsetsOf(context).bottom <=
              kMinInteractiveDimension * 2
      ? IconButton(
          tooltip: Translations.of(context).record.weight.hideKeys,
          onPressed: amountFocus.unfocus,
          icon: const Icon(Icons.keyboard_hide_outlined),
        )
      : null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    if (inset > 0) {
      _settling?.cancel();
      _settling = null;
      _keyboardWasOpen = true;
    } else if (_keyboardWasOpen) {
      _keyboardWasOpen = false;
      _settling = Timer(const Duration(milliseconds: 400), () {
        setState(() => _settling = null);
      });
    }
  }

  bool compactPortionEditor(MediaQueryData media) {
    final available = media.size.height - media.viewInsets.bottom;
    return (media.viewInsets.bottom > 0 &&
            (available < 200 ||
                (media.size.width >= 480 && available < 320))) ||
        (_settling != null &&
            amountFocus.hasFocus &&
            media.size.width >= 480 &&
            media.size.height < 480);
  }

  @override
  void dispose() {
    _settling?.cancel();
    amountFocus.dispose();
    super.dispose();
  }
}

/// Keep validation outside disabled actions so their labels remain visible.
class PortionRangeHint extends StatelessWidget {
  const PortionRangeHint(this.input, {super.key});
  final String input;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          portionHint(context, input, compact: true),
          maxLines: 1,
          style: TextStyle(
            color: Theme.of(context).colorScheme.error,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

/// Keep the food and meal separate from the action, even with a short keyboard viewport.
class PortionSummary extends StatelessWidget {
  const PortionSummary({required this.food, required this.meal, super.key});
  final String food;
  final String meal;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return Tooltip(
      message: '$food · $meal',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            food,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: colors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            meal,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: colors.textSecondary),
          ),
        ],
      ),
    );
  }
}
