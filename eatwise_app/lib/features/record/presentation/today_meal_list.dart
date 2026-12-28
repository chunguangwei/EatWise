import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_strings.dart';
import 'package:eatwise/features/record/domain/meal_type.dart';
import 'package:eatwise/features/record/domain/placeholder_food.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/food_entry_edit_sheet.dart';
import 'package:eatwise/features/record/presentation/meal_type_chips.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/record/presentation/record_session_guard.dart';
import 'package:eatwise/features/record/presentation/record_strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 「今日记录」餐次分组列表（薄荷走查优化点 2）：
/// 早/午/晚/加餐分组标题 + 组内条目；无餐次的记录按就餐时刻推导
///（跨端下行数据无本地 mealType，见 displayMealType）。
/// 在记录页搜索框为空且有今日记录时，替代搜索空态展示（对标薄荷记录页）。
class TodayMealList extends StatefulWidget {
  const TodayMealList({
    required this.entries,
    this.revealId,
    this.highlightId,
    required this.onChanged,
    this.onDeleteFailed,
    super.key,
  });

  /// 今日有效记录（已按就餐时间升序）。
  final List<FoodEntry> entries;
  final void Function(String id, FoodEntry? saved) onChanged;
  final VoidCallback? onDeleteFailed;

  final String? revealId;
  final String? highlightId;

  @override
  State<TodayMealList> createState() => _TodayMealListState();
}

class _TodayMealListState extends State<TodayMealList> {
  // IME animations can temporarily expand the viewport and clamp pixels.
  // Remember the intended offset, not an intermediate clamped position.
  final _scroll = ScrollController(keepScrollOffset: false);
  double _desiredOffset = 0;

  @override
  void initState() {
    super.initState();
    _desiredOffset =
        PageStorage.maybeOf(context)?.readState(context) as double? ?? 0;
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _remember(double offset) {
    _desiredOffset = offset;
    PageStorage.maybeOf(context)?.writeState(context, offset);
  }

  final _target = GlobalKey();
  final _heading = GlobalKey();
  final _title = GlobalKey();
  (String, String?)? _lastTarget;
  Size? _viewport;

  // During continuous input keep the search field stationary.
  void _reveal(Size size) {
    final id = widget.revealId;
    final entry = id == null
        ? null
        : widget.entries.where((e) => e.localId == id).firstOrNull;
    if (entry == null) {
      final restore = _lastTarget == null && _viewport != size;
      _lastTarget = null;
      _viewport = size;
      if (restore && _desiredOffset > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scroll.hasClients || widget.revealId != null) {
            return;
          }
          final pos = _scroll.position;
          if (pos.isScrollingNotifier.value) return;
          final offset = _desiredOffset.clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
          if ((offset - pos.pixels).abs() > .5) pos.jumpTo(offset);
        });
      }
      return;
    }
    final targetKey = (entry.localId, entry.mealType?.name);
    if (_lastTarget == targetKey && _viewport == size) return;
    _lastTarget = targetKey;
    _viewport = size;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _target.currentContext;
      if (!mounted || widget.revealId != id || target == null) return;
      final row = target.findRenderObject();
      if (row == null || !row.attached) return;
      final position = Scrollable.of(target).position;
      final viewport = RenderAbstractViewport.of(row);
      final start = viewport.getOffsetToReveal(row, 0).offset;
      final end = viewport.getOffsetToReveal(row, 1).offset;
      // Prefer a small gutter without clipping the row or pushing out its heading.
      final gap = ((start - end) / 2).clamp(0.0, 8.0);
      double offset = position.pixels;
      if (start >= end) offset = offset.clamp(end + gap, start - gap);
      // Keep the meal heading visible when both it and the row fit.
      final heading = _heading.currentContext?.findRenderObject();
      if (heading != null && heading.attached) {
        final top = viewport.getOffsetToReveal(heading, 0).offset;
        if (top >= end && offset > top) offset = top;
        // A disappearing feedback strip can leave only part of the title.
        // Keep the entire title if the target still fits, else start at the meal.
        final title = _title.currentContext?.findRenderObject();
        if (title is RenderBox &&
            title.attached &&
            offset > 0 &&
            offset < top) {
          final titleStart = viewport.getOffsetToReveal(title, 0).offset;
          if (offset < titleStart + title.size.height && top >= end) {
            offset = end <= 0 ? 0 : top;
          }
        }
      }
      offset = offset.clamp(position.minScrollExtent, position.maxScrollExtent);
      if ((position.pixels - offset).abs() > .5) position.jumpTo(offset);
      _remember(position.pixels);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    final groups = groupByMealType(
      widget.entries,
      (e) => displayMealType(e.mealType, DateTime.parse(e.datetimeUtc)),
    );

    return LayoutBuilder(
      builder: (context, bounds) {
        _reveal(bounds.biggest);
        final narrow = bounds.maxWidth < 300;

        return NotificationListener<ScrollNotification>(
          onNotification: (event) {
            if (event.depth == 0 &&
                (event is ScrollUpdateNotification &&
                        event.dragDetails != null ||
                    event is UserScrollNotification &&
                        event.direction == ScrollDirection.idle)) {
              _remember(event.metrics.pixels);
            }
            return false;
          },
          child: SingleChildScrollView(
            controller: _scroll,
            primary: false,
            padding: EdgeInsets.symmetric(
              horizontal: narrow ? 6 : AppSpacing.s4,
              vertical: bounds.maxHeight < 380 ? 4 : 0,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (!narrow)
                  Text(
                    t.record.today.title,
                    key: _title,
                    style: textStyles.textLg.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                for (final group in groups) ...<Widget>[
                  SizedBox(height: narrow ? 4 : AppSpacing.s3),
                  Wrap(
                    key:
                        widget.revealId != null &&
                            group.items.any((e) => e.localId == widget.revealId)
                        ? _heading
                        : null,
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 8,
                    children: <Widget>[
                      Text(
                        MealTypeChips.labelOf(t, group.mealType),
                        style: textStyles.textBase.copyWith(
                          color: colors.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${formatEntryKcal(group.items.fold<double>(0, (sum, entry) => sum + entry.kcal))} ${t.record.nutrition.kcalUnit}',
                        style: textStyles.textSm.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.s1),
                  Material(
                    color: colors.bgSecondary,
                    borderRadius: radii.rLg,
                    child: Container(
                      decoration: AppSurfaces.card(
                        colors,
                        shadows,
                        radius: radii.rLg,
                        onMaterial: true,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: <Widget>[
                          for (
                            var i = 0;
                            i < group.items.length;
                            i++
                          ) ...<Widget>[
                            if (i > 0)
                              Divider(
                                height: 1,
                                thickness: 1,
                                indent: AppSpacing.s4,
                                endIndent: AppSpacing.s4,
                                color: colors.divider,
                              ),
                            _EntryRow(
                              key: group.items[i].localId == widget.revealId
                                  ? _target
                                  : null,
                              highlighted:
                                  group.items[i].localId == widget.highlightId,
                              entry: group.items[i],
                              onChanged: widget.onChanged,
                              onDeleteFailed: widget.onDeleteFailed,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 单条记录行：食物名 + 份量/热量摘要 + 删除（走查修复：入账后无法删除）。
class _EntryRow extends ConsumerWidget {
  final bool highlighted;
  const _EntryRow({
    super.key,
    required this.highlighted,
    required this.entry,
    required this.onChanged,
    this.onDeleteFailed,
  });
  final void Function(String id, FoodEntry? saved) onChanged;
  final VoidCallback? onDeleteFailed;

  final FoodEntry entry;

  /// 删除确认弹窗（防误触）。
  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final t = Translations.of(context);
    final s = RecordStrings.of(context);
    final owner = ref.read(recordRepositoryProvider);
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => RecordSessionGuard(
        owner: owner,
        child: AlertDialog(
          title: Text(t.record.today.deleteEntry),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancelAction),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(t.record.today.deleteConfirmAction),
            ),
          ],
        ),
      ),
    );
    if (yes != true ||
        !context.mounted ||
        !identical(owner, ref.read(recordRepositoryProvider))) {
      return;
    }
    bool removed;
    try {
      removed = await owner.deleteEntry(entry.localId);
    } on Object {
      removed = false;
    }
    // The row may already be unmounted by the database stream. The parent
    // owns the session check and feedback.
    if (removed) {
      onChanged(entry.localId, null);
    } else {
      onDeleteFailed?.call();
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final cs = CustomFoodStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final isEn = LocaleSettings.currentLocale == AppLocale.en;
    final result = ref.watch(entryFoodProvider(entry.foodId));
    final food = result.valueOrNull;
    // Never flash internal IDs while resolving a new entry.
    final name = food != null
        ? displayFoodName(t, food, isEn: isEn)
        : result.isLoading
        ? '…'
        : t.record.unknownFood;
    // 乐观入账（未入库食品先记）：该食物贡献审核中 → 条目带「审核中」标记。
    final underReview =
        food?.isCustom == true && food?.contributionStatus == 'pending';

    Widget description({required bool stacked}) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          name,
          style: textStyles.textBase.copyWith(color: colors.textPrimary),
          maxLines: stacked ? null : 1,
          overflow: stacked ? null : TextOverflow.ellipsis,
        ),
        if (underReview)
          Container(
            margin: const EdgeInsets.only(top: AppSpacing.s1),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s2,
              vertical: AppSpacing.s1,
            ),
            decoration: BoxDecoration(
              color: colors.brandAccent.withValues(alpha: 0.14),
              borderRadius: radii.rSm,
            ),
            child: Text(
              cs.badgePending,
              style: textStyles.textXs.copyWith(color: colors.textPrimary),
            ),
          ),
        Text(
          '${formatEntryGrams(entry.amountG)} ${t.record.nutrition.gramUnit}',
          style: textStyles.textSm.copyWith(color: colors.textSecondary),
        ),
      ],
    );
    final energy = Text(
      '${formatEntryKcal(entry.kcal)} ${t.record.nutrition.kcalUnit}',
      style: textStyles.textSm.copyWith(
        color: colors.textPrimary,
        fontWeight: FontWeight.w600,
      ),
    );
    final actions = <Widget>[
      if (food != null)
        IconButton(
          icon: const Icon(Icons.edit_rounded),
          iconSize: 20,
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          color: colors.textSecondary,
          tooltip: t.record.today.editEntry,
          onPressed: () {
            FocusManager.instance.primaryFocus?.unfocus();
            unawaited(
              showFoodEntryEditSheet(
                context,
                entry,
                onSaved: (row) => onChanged(row.localId, row),
              ),
            );
          },
        ),
      IconButton(
        icon: const Icon(Icons.delete_outline_rounded),
        iconSize: 20,
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        color: colors.textSecondary,
        tooltip: t.record.today.deleteEntry,
        onPressed: () => unawaited(_confirmDelete(context, ref)),
      ),
    ];
    return AnimatedContainer(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      color: highlighted ? colors.actionPrimary.withValues(alpha: .11) : null,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s4,
        vertical: AppSpacing.s1,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stacked =
              constraints.maxWidth < 250 ||
              constraints.maxWidth < 480 &&
                  MediaQuery.textScalerOf(context).scale(14) > 18;
          if (stacked) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                description(stacked: true),
                const SizedBox(height: AppSpacing.s1),
                Wrap(
                  spacing: AppSpacing.s2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    energy,
                    Row(mainAxisSize: MainAxisSize.min, children: actions),
                  ],
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: description(stacked: false)),
              const SizedBox(width: AppSpacing.s2),
              energy,
              ...actions,
            ],
          );
        },
      ),
    );
  }
}
