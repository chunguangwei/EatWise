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
import 'package:eatwise/features/record/presentation/record_session_guard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 今日记录「编辑」弹层（记录纠错）：份量 + 餐次原地纠正，保存走
/// [RecordRepository.updateEntry]（synced→换新幂等键转 submitting 上行，
/// pending 原位改；mealType 纯本地不上行）。
///
/// 复用 AppBottomSheet 骨架（按钮常驻/键盘避让）+ portionInputDecoration
/// （可见描边+克单位）。餐次仅属于当前弹层，不能修改手动录入草稿。
Future<void> showFoodEntryEditSheet(
  BuildContext context,
  FoodEntry entry, {
  ValueChanged<FoodEntry>? onSaved,
}) {
  final owner = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(recordRepositoryProvider);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    useRootNavigator: true,
    builder: (_) => RecordSessionGuard(
      owner: owner,
      child: FoodEntryEditSheet(entry: entry, onSaved: onSaved),
    ),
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
  late MealType _mealType = _originalMeal;
  void _selectMeal(MealType value) => setState(() => _mealType = value);

  late final _originalMeal =
      widget.entry.mealType ??
      suggestMealType(DateTime.parse(widget.entry.datetimeUtc).toLocal().hour);

  @override
  void initState() {
    super.initState();
    final amount = widget.entry.amountG;
    _amountController.text = editableGrams(amount);
  }

  @override
  void dispose() {
    _amountController.dispose();
    super.dispose();
  }

  double? get _amountG => parseFoodAmount(_amountController.text.trim());

  bool get _amountValid => (_amountG ?? 0) > 0;

  Future<void> _save() async {
    final amountG = _amountG;
    if (!_amountValid || _saving) return;
    final meal = _mealType;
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
    final onSaved = widget.onSaved;
    final owner = ref.read(recordRepositoryProvider);
    late final FoodEntry saved;
    try {
      saved = await owner.updateEntry(
        localId,
        amountG: amountG!,
        mealType: meal,
      );
    } on Object {
      // 食物行缺失（StateError）等异常 → 弹层不关，用户可改回后重试。
      if (!mounted || route?.isCurrent == false) return;
      FocusScope.of(context).unfocus();
      setState(() {
        _saving = false;
        _failed = true;
      });
      return;
    }
    // A dismissed route must not pop the next editor. The owning page still
    // needs the committed values for its undo list, even after a swipe down.
    final visible = mounted && route?.isCurrent != false;
    if (visible) navigator.pop();
    if (onSaved != null) {
      onSaved(saved);
    } else if (visible) {
      messenger.showSnackBar(SnackBar(content: Text(t.record.today.edited)));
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
        ? t.record.unknownFood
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
    final meal = _mealType;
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
                                onChanged: _saving ? null : _selectMeal,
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
            IgnorePointer(
              ignoring: _saving,
              child: MealTypeChips(value: meal, onChanged: _selectMeal),
            ),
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
