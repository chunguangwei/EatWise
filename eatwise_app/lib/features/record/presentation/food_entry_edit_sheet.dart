import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/app_bottom_sheet.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/domain/meal_type.dart';
import 'package:eatwise/features/record/domain/placeholder_food.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/meal_type_chips.dart';
import 'package:eatwise/features/record/presentation/portion_input.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 今日记录「编辑」弹层（记录纠错）：份量 + 餐次原地纠正，保存走
/// [RecordRepository.updateEntry]（synced→换新幂等键转 submitting 上行，
/// pending 原位改；mealType 纯本地不上行）。
///
/// 复用 AppBottomSheet 骨架（按钮常驻/键盘避让）+ portionInputDecoration
/// （可见描边+克单位）+ MealTypeChips（全局 [recordMealTypeProvider]，
/// 打开时以记录现值播种、关闭复位 null——与记录页结果卡同一复位纪律）。
Future<void> showFoodEntryEditSheet(
  BuildContext context,
  FoodEntry entry, {
  ValueChanged<FoodEntry>? onSaved,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    useRootNavigator: true,
    builder: (_) => FoodEntryEditSheet(entry: entry, onSaved: onSaved),
  );
}

class FoodEntryEditSheet extends ConsumerStatefulWidget {
  const FoodEntryEditSheet({required this.entry, this.onSaved, super.key});

  final FoodEntry entry;
  final ValueChanged<FoodEntry>? onSaved;

  @override
  ConsumerState<FoodEntryEditSheet> createState() => _FoodEntryEditSheetState();
}

class _FoodEntryEditSheetState extends ConsumerState<FoodEntryEditSheet>
    with PortionKeyboard<FoodEntryEditSheet> {
  final TextEditingController _amountController = TextEditingController();
  bool _saving = false;
  bool _failed = false;
  // initState 捕获控制器：播种经 postFrameCallback 写值（dispose 期禁改 provider）。
  late final StateController<MealType?> _mealType;

  late final _originalMeal =
      widget.entry.mealType ??
      suggestMealType(DateTime.parse(widget.entry.datetimeUtc).toLocal().hour);

  @override
  void initState() {
    super.initState();
    final amount = widget.entry.amountG;
    _amountController.text = editableGrams(amount);
    _mealType = ref.read(recordMealTypeProvider.notifier);
    // 餐次 chips 走全局 provider：以记录现值播种；无显式餐次按**入账时刻**
    // 推导（与展示层 displayMealType 同口径）——chips 高亮即实际分组，
    // 用户不动直接保存=餐次不变（用当前小时会把早晨记录静默改成晚餐）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _mealType.state = _originalMeal;
      }
    });
  }

  @override
  void dispose() {
    // 餐次 provider 复位由调用方在弹层关闭后执行（today_meal_list 的
    // whenComplete）——riverpod 禁止在 dispose 生命周期改 provider。
    _amountController.dispose();
    super.dispose();
  }

  double? get _amountG => parseFoodAmount(_amountController.text.trim());

  bool get _amountValid => (_amountG ?? 0) > 0;

  Future<void> _save() async {
    final amountG = _amountG;
    if (!_amountValid || _saving) return;
    final meal = ref.read(recordMealTypeProvider) ?? _originalMeal;
    if (amountG == widget.entry.amountG && meal == _originalMeal) {
      return;
    }
    setState(() {
      _saving = true;
      _failed = false;
    });
    final t = Translations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final localId = widget.entry.localId;
    try {
      final saved = await ref
          .read(recordRepositoryProvider)
          .updateEntry(localId, amountG: amountG!, mealType: meal);
      // 用户可在写库期间下滑/返回关闭弹层；退场动画中 mounted 仍为 true，
      // 必须同时检查路由，避免再次 pop 掉底下的页面。
      if (!mounted || route?.isCurrent == false) return;
      navigator.pop();
      if (widget.onSaved != null) {
        widget.onSaved!(saved);
      } else {
        messenger.showSnackBar(SnackBar(content: Text(t.record.today.edited)));
      }
    } on Object {
      // 食物行缺失（StateError）等异常 → 弹层不关，用户可改回后重试。
      if (!mounted || route?.isCurrent == false) return;
      FocusScope.of(context).unfocus();
      setState(() {
        _saving = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final isEn = LocaleSettings.currentLocale == AppLocale.en;
    final food = ref.watch(entryFoodProvider(widget.entry.foodId)).value;
    final name = food == null
        ? widget.entry.foodId
        : displayFoodName(t, food, isEn: isEn);
    // 份量改动实时预览新热量（与入账同口径纯函数；食物行缺失不显示）。
    final previewKcal = _amountValid && food != null
        ? formatEntryKcal(NutritionSnapshot.forAmount(food, _amountG!).kcal)
        : null;

    final media = MediaQuery.of(context);
    final available = media.size.height - media.viewInsets.bottom;
    final compact = compactPortionEditor(media);
    final invalid = !_amountValid && _amountController.text.isNotEmpty;
    final pinError = (compact || media.viewInsets.bottom > 0) && invalid;
    final showSummary =
        compact || (media.viewInsets.bottom > 0 && available < 420);
    final meal = ref.watch(recordMealTypeProvider) ?? _originalMeal;
    final changed = _amountG != widget.entry.amountG || meal != _originalMeal;
    return AppBottomSheet(
      maxHeightFactor: compact ? 1 : .9,
      contentPadding: compact
          ? const EdgeInsets.fromLTRB(12, 8, 12, 4)
          : const EdgeInsets.all(16),
      bottomBarPadding: compact
          ? const EdgeInsets.fromLTRB(12, 0, 12, 4)
          : const EdgeInsets.fromLTRB(16, 8, 16, 16),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!compact) ...[
            Text(
              t.record.today.editTitle,
              style: textStyles.textXl.copyWith(color: colors.textPrimary),
            ),
            const SizedBox(height: AppSpacing.s3),
            Text(
              name,
              style: textStyles.textBase.copyWith(color: colors.textPrimary),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: AppSpacing.s3),
          ],
          TextField(
            key: const ValueKey('edit-portion'),
            readOnly: _saving,
            controller: _amountController,
            focusNode: amountFocus,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            autofocus: false,
            onChanged: (_) => setState(() {}),
            decoration:
                portionInputDecoration(
                  t: t,
                  colors: colors,
                  radii: radii,
                  fillColor: colors.bgPrimary,
                  dense: compact,
                  invalidColor: invalid
                      ? Theme.of(context).colorScheme.error
                      : null,
                  helperText: _amountValid || pinError
                      ? null
                      : portionHint(context, _amountController.text),
                ).copyWith(
                  prefixIcon: compact ? null : floatingDismiss(context),
                  suffixIcon: compact && media.size.width >= 480
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: media.size.width * .22,
                              ),
                              child: MealMenu(
                                value: meal,
                                onChanged: _saving
                                    ? null
                                    : (value) => _mealType.state = value,
                              ),
                            ),
                            IconButton(
                              tooltip: t.record.weight.hideKeys,
                              onPressed: amountFocus.unfocus,
                              icon: const Icon(Icons.keyboard_hide_outlined),
                            ),
                          ],
                        )
                      : compact
                      ? IconButton(
                          tooltip: t.record.weight.hideKeys,
                          onPressed: () => FocusScope.of(context).unfocus(),
                          icon: const Icon(Icons.keyboard_hide_outlined),
                        )
                      : null,
                ),
          ),
          if (_failed)
            Semantics(
              liveRegion: true,
              child: Text(
                t.record.today.editSaveFailed,
                style: textStyles.textSm.copyWith(color: colors.textPrimary),
              ),
            ),
          if (previewKcal != null && !showSummary) ...[
            const SizedBox(height: AppSpacing.s2),
            Text(
              '$previewKcal ${t.record.nutrition.kcalUnit}',
              style: textStyles.textSm.copyWith(color: colors.textSecondary),
            ),
          ],
          if (!compact) ...[
            const SizedBox(height: AppSpacing.s3),
            IgnorePointer(ignoring: _saving, child: const MealTypeChips()),
          ],
        ],
      ),
      bottomBar: Row(
        children: [
          if (pinError || compact && media.size.width >= 480) ...[
            Expanded(
              flex: pinError ? 2 : 1,
              child: pinError
                  ? PortionRangeHint(_amountController.text)
                  : Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            flex: 2,
            child: FilledButton(
              onPressed: changed && _amountValid && !_saving ? _save : null,
              child: showSummary && !pinError
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (!compact || media.size.width < 480) ...[
                          Flexible(
                            child: Text(
                              MealTypeChips.labelOf(t, meal),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 12),
                        ],
                        if (previewKcal != null) ...[
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '$previewKcal ${t.record.nutrition.kcalUnit}',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                        ],
                        Text(t.common.action.save),
                      ],
                    )
                  : Text(t.common.action.save),
            ),
          ),
        ],
      ),
    );
  }
}
