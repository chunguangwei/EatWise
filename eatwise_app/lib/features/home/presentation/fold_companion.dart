import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/nutrition/application/nutrition_data_controller.dart';
import 'package:eatwise/features/nutrition/presentation/date_switcher.dart';
import 'package:eatwise/features/record/domain/placeholder_food.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// Outside the Navigator. Never expose account data on auth/legal routes or
/// create another editor, route stack or submit action across the hinge.
class FoldCompanion extends StatelessWidget {
  const FoldCompanion({required this.router, super.key});
  final GoRouter router;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: router.routerDelegate,
    builder: (context, _) {
      final path = router.routerDelegate.currentConfiguration.uri.path;
      if (!const {
        '/',
        '/record',
        '/data',
        '/community',
        '/profile',
      }.contains(path)) {
        return const SizedBox.shrink();
      }
      return _Summary(path: path);
    },
  );
}

class _Summary extends ConsumerWidget {
  const _Summary({required this.path});
  final String path;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final c = Theme.of(context).extension<AppColors>()!;
    final styles = Theme.of(context).textTheme;
    final data = path == '/data';
    final intake = data
        ? ref.watch(dayIntakeProvider)
        : ref.watch(todayIntakeProvider);
    final goal = ref.watch(nutritionGoalProvider);
    final preview = path == '/record'
        ? ref.watch(activeFoodPreviewProvider)
        : null;
    final food = preview?.food;
    final amount = parseFoodAmount(preview?.amount ?? '');
    final draft = food == null || amount == null
        ? null
        : NutritionSnapshot.forAmount(food, amount);
    final kcal = intake?.kcal;
    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.all(16),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 460),
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: c.bgSecondary,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (data)
                const DateSwitcher()
              else
                Text(
                  t.nutrition.data.dateSwitcher.today,
                  style: styles.titleMedium,
                ),
              const SizedBox(height: 12),
              Text(
                kcal == null
                    ? '—'
                    : '${formatEntryKcal(kcal)} ${t.record.nutrition.kcalUnit}',
                style: styles.headlineSmall,
              ),
              const SizedBox(height: 12),
              if (kcal != null && goal.targetKcal > 0)
                LinearProgressIndicator(
                  value: (kcal / goal.targetKcal).clamp(0.0, 1.0),
                  minHeight: 8,
                  backgroundColor: c.actionPrimary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(4),
                  color: c.actionPrimary,
                ),
              const SizedBox(height: 10),
              Text(
                '${t.nutrition.data.energy.target} · ${goal.targetKcal} ${t.record.nutrition.kcalUnit}',
              ),
              if (food != null) ...[
                const Divider(height: 32),
                Text(
                  displayFoodName(
                    t,
                    food,
                    isEn: LocaleSettings.currentLocale == AppLocale.en,
                  ),
                  style: styles.titleMedium,
                ),
                if (draft != null)
                  Text(
                    '${formatEntryGrams(amount!)} ${t.record.nutrition.gramUnit} · ${formatEntryKcal(draft.kcal)} ${t.record.nutrition.kcalUnit}',
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
