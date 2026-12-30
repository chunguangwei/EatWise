part of 'record_page.dart';

/// Keep actions readable instead of squeezing five translated labels into one row.
class _EntryActions extends StatelessWidget {
  const _EntryActions({required this.children, required this.compact});
  final bool compact;
  final List<_EntryCard> children;

  @override
  Widget build(BuildContext context) {
    final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
      1.0,
      1.5,
    );
    final styles = Theme.of(context).extension<AppTextStyles>()!;
    final minWidth = children.fold<double>(48, (width, item) {
      final painter = TextPainter(
        text: TextSpan(
          text: item.label,
          style: styles.textSm.copyWith(
            fontWeight: item.highlighted ? FontWeight.w600 : null,
          ),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final required = painter.width.ceilToDouble() + 12;
      painter.dispose();
      return required > width ? required : width;
    });
    return LayoutBuilder(
      builder: (context, constraints) {
        if (compact) {
          final width = constraints.maxWidth / children.length;
          final withLabels =
              width >=
                  (LocaleSettings.currentLocale == AppLocale.en ? 58 : 48) *
                      scale &&
              MediaQuery.sizeOf(context).height >= 340;
          final columns = (constraints.maxWidth / 48).floor().clamp(
            1,
            children.length,
          );
          final count = columns == 4 ? 3 : columns;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (int start = 0; start < children.length; start += count)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final item in children.skip(start).take(count))
                      IconButton(
                        tooltip: item.label,
                        padding: withLabels
                            ? const EdgeInsets.symmetric(
                                horizontal: 2,
                                vertical: 6,
                              )
                            : null,
                        icon: withLabels
                            ? SizedBox(
                                width: width.floorToDouble() - 4,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(item.icon, size: 20),
                                    Text(
                                      item.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(
                                        context,
                                      ).extension<AppTextStyles>()!.textXs,
                                    ),
                                  ],
                                ),
                              )
                            : Icon(item.icon),
                        onPressed: item.onTap,
                        color: Theme.of(
                          context,
                        ).extension<AppColors>()!.actionPrimary,
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                      ),
                  ],
                ),
            ],
          );
        }
        final capacity = ((constraints.maxWidth + 8) / (minWidth + 8))
            .floor()
            .clamp(2, children.length);
        final columns = capacity == 4 ? 3 : capacity;
        // Keep all secondary entry methods reachable at large text sizes while
        // reserving space for search, the draft and its primary confirmation.
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.35,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (
                  var start = 0;
                  start < children.length;
                  start += columns
                ) ...[
                  if (start > 0) const SizedBox(height: AppSpacing.s2),
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (
                          var offset = 0;
                          offset < columns && start + offset < children.length;
                          offset++
                        ) ...[
                          if (offset > 0) const SizedBox(width: AppSpacing.s2),
                          children[start + offset],
                        ],
                      ],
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

/// 三入口占位卡片（≥44px 触控区，M8 基线）。
///
/// [highlighted]（薄荷走查 P2）：拍照记主入口专用——主色描边 + 浅主色
/// 底 + 主色文字，与其余三格区分但同构（尺寸/圆角/阴影不变）。
class _EntryCard extends StatelessWidget {
  const _EntryCard({
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    return Expanded(
      child: Semantics(
        button: true,
        label: label,
        child: Material(
          color: highlighted
              ? colors.brandPrimary.withValues(alpha: 0.08)
              : colors.bgSecondary,
          borderRadius: radii.rLg,
          child: InkWell(
            borderRadius: radii.rLg,
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 64),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
              decoration: AppSurfaces.card(colors, shadows, onMaterial: true)
                  .copyWith(
                    border: highlighted
                        ? Border.all(color: colors.brandPrimary, width: 1.5)
                        : null,
                  ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(icon, color: colors.brandPrimary),
                  const SizedBox(height: AppSpacing.s1),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: highlighted
                        ? textStyles.textSm.copyWith(
                            color: colors.actionPrimary,
                            fontWeight: FontWeight.w600,
                          )
                        : textStyles.textSm,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 可编辑结果卡：食物名 + 份量编辑 + 营养实时重算 + 确认按钮。
class _SelectedFoodCard extends ConsumerWidget {
  const _SelectedFoodCard({
    required this.compact,
    required this.tight,
    required this.wide,
    required this.onAgain,
    required this.food,
    required this.isEn,
    required this.amountController,
    required this.onConfirm,
    required this.busy,
    required this.saveFailed,
    required this.onClose,
    required this.shadows,
  });

  final bool compact;
  final bool tight;
  final bool wide;
  final VoidCallback onAgain;
  final Food food;
  final bool isEn;
  final TextEditingController amountController;
  final VoidCallback onConfirm;
  final bool busy;
  final bool saveFailed;
  final VoidCallback onClose;
  final AppShadows shadows;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final s = RecordStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final nutrition = ref.watch(recordDraftNutritionProvider);
    final lowConfidence = ref.watch(recordLowConfidenceProvider);
    // 份量必填引导（走查「选中后不知道下一步干嘛」）：空/非法份量 →
    // 确认禁用 + 行内提示，替代「按钮看似可点、点了才弹错误吐司」。
    final amountText = ref.watch(recordAmountTextProvider);
    final parsedAmount = parseFoodAmount(amountText);
    final amountValid = parsedAmount != null && parsedAmount > 0;

    // On tablets the floating number pad often sits above its anchor and
    // reports no bottom inset. Keep the food and meal below that anchor.
    final header = Row(
      children: <Widget>[
        Expanded(
          child: Text(
            displayFoodName(t, food, isEn: isEn),
            style: textStyles.textLg,
          ),
        ),
        IconButton(
          icon: const Icon(Icons.close),
          onPressed: onClose,
          tooltip: s.cancelAction,
        ),
      ],
    );
    return Container(
      margin: EdgeInsets.all(
        tight
            ? 0
            : compact
            ? 8
            : 16,
      ),
      padding: EdgeInsets.all(
        tight
            ? 4
            : compact
            ? 10
            : 16,
      ),
      decoration: BoxDecoration(
        color: colors.bgSecondary,
        borderRadius: radii.rLg,
        boxShadow: shadows.shadowMd,
      ),
      child: Flex(
        direction: tight ? Axis.horizontal : Axis.vertical,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: tight
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: <Widget>[
          // 内容区超高（小屏/大字体/键盘）内部滚动；确认按钮固定在滚动区外
          // 常驻卡底——v1.13.9 封顶内滚后按钮仍可能随内容滚出（真机走查）。
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 低置信度标「请确认」（PRD M3：不直接入账高风险结果）。
                  if (lowConfidence && !tight)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.s2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.s2,
                          vertical: AppSpacing.s1,
                        ),
                        decoration: BoxDecoration(
                          color: colors.brandAccent.withValues(alpha: 0.14),
                          borderRadius: radii.rSm,
                        ),
                        child: Text(
                          s.cardPleaseConfirm,
                          style: textStyles.textXs.copyWith(
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                    ),
                  if (!tight && !wide) header,
                  const SizedBox(height: AppSpacing.s2),
                  TextField(
                    key: const ValueKey('portion-editor'),
                    controller: amountController,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    style: textStyles.textBase,
                    decoration: portionInputDecoration(
                      t: t,
                      colors: colors,
                      radii: radii,
                      dense: tight || compact,
                      invalidColor: !amountValid && amountText.isNotEmpty
                          ? Theme.of(context).colorScheme.error
                          : null,
                      helperText: amountValid || tight
                          ? null
                          : portionHint(context, amountText),
                      // 卡片底色 bgSecondary：输入框回填 bgPrimary 保持分层。
                      fillColor: colors.bgPrimary,
                    ),
                    onChanged: (value) =>
                        ref.read(recordAmountTextProvider.notifier).state =
                            value,
                  ),
                  const SizedBox(height: AppSpacing.s2),
                  if (wide) header,
                  if (!tight) const MealTypeChips(),
                  const SizedBox(height: AppSpacing.s2),
                  // 份量修改 → 营养换算实时更新（US-3.1）。
                  if (!tight && nutrition != null)
                    Wrap(
                      spacing: AppSpacing.s2,
                      runSpacing: AppSpacing.s1,
                      children: <Widget>[
                        _NutritionChip(
                          label: s.nutritionKcal,
                          value:
                              '${formatEntryKcal(nutrition.kcal)} ${s.kcalUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionProtein,
                          value:
                              '${nutrition.proteinG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionCarb,
                          value:
                              '${nutrition.carbG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionFat,
                          value:
                              '${nutrition.fatG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                      ],
                    ),
                  const SizedBox(height: AppSpacing.s2),

                  if (saveFailed)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        Translations.of(context).record.page.saveFailed,
                      ),
                    ),
                ],
              ),
            ),
          ),
          SizedBox(height: AppSpacing.s3, width: tight ? 8 : null),
          Flexible(
            flex: tight ? 1 : 0,
            child: SingleChildScrollView(
              primary: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (tight)
                    Row(
                      children: [
                        Expanded(
                          child: !amountValid && amountText.isNotEmpty
                              ? PortionRangeHint(amountText)
                              : Text(
                                  displayFoodName(t, food, isEn: isEn),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                        if (nutrition != null)
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '${formatEntryKcal(nutrition.kcal)} ${s.kcalUnit}',
                              ),
                            ),
                          ),
                        MealMenu(
                          value:
                              ref.watch(recordMealTypeProvider) ??
                              suggestMealType(DateTime.now().hour),
                          onChanged: busy
                              ? null
                              : (meal) =>
                                    ref
                                            .read(
                                              recordMealTypeProvider.notifier,
                                            )
                                            .state =
                                        meal,
                        ),
                        IconButton(
                          onPressed: () => FocusScope.of(context).unfocus(),
                          tooltip: MaterialLocalizations.of(
                            context,
                          ).closeButtonTooltip,
                          icon: const Icon(Icons.keyboard_hide_outlined),
                        ),
                      ],
                    ),
                  PortionActions(
                    compact: tight,
                    onAnother: amountValid && !busy ? onAgain : null,
                    confirm: amountValid
                        ? BusyFilledButton(
                            label: s.confirm,
                            busyLabel: Translations.of(
                              context,
                            ).record.page.saving,
                            busy: busy,
                            onPressed: onConfirm,
                          )
                        : FilledButton(
                            onPressed: null,
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(
                                AppSpacing.s12,
                              ),
                            ),
                            child: Text(s.confirm, style: textStyles.textBase),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NutritionChip extends StatelessWidget {
  const _NutritionChip({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s2,
        vertical: AppSpacing.s1,
      ),
      decoration: BoxDecoration(
        color: colors.bgPrimary,
        borderRadius: radii.rSm,
      ),
      child: Text(
        '$label $value',
        style: textStyles.textXs.copyWith(color: colors.textSecondary),
      ),
    );
  }
}
