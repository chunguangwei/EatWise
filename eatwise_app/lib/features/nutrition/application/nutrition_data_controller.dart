import 'package:drift/drift.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/food_entry_dao.dart';
import 'package:eatwise/core/storage/providers.dart';
import 'package:eatwise/core/time/calendar_day.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/features/fasting/domain/daily_nutrition.dart';
import 'package:eatwise/features/fasting/domain/fasting_result_mapping.dart'
    show isRealFastResult;
import 'package:eatwise/features/fasting/domain/nutrition_rule_config.dart';
import 'package:eatwise/features/fasting/domain/nutrition_types.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart'
    show currentUserIdProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 数据页（/data）application 层：日期切换 + 当日信号灯判定 + 近 7 日趋势。
///
/// 数据流：drift DailyNutritionCaches 聚合缓存（本地预估，§2.6）→
/// [DailyIntake] → `evaluateDailySignals`（signal_light/daily_nutrition 领域
/// 纯函数，D-05 闭区间）→ 落区 + 建议 key；当日 0 条记录 → hasData=false，
/// 前端不渲染信号灯（§3.2 / D-05）。目标值复用首页
/// [nutritionGoalProvider]（M1 快照，缺失走 D-04 兜底并提示补全）。

/// 数据页时钟（测试可拨动；日期上限「不可超今天」以它为基准）。
final Provider<DateTime> nutritionNowProvider = Provider<DateTime>((ref) {
  ref.watch(localDayProvider);
  return ref.read(localDayClockProvider)();
});

/// 取本地日期部分（午夜归零）。
DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 本地日期 → 聚合缓存键（yyyy-MM-dd，与 FoodEntry.localDate 同口径）。
String localDateOf(DateTime d) {
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '${d.year}-$m-$day';
}

/// 数据页选中日（本地时区，仅日期）。
final NotifierProvider<SelectedDateController, DateTime> selectedDateProvider =
    NotifierProvider<SelectedDateController, DateTime>(
      SelectedDateController.new,
    );

/// 日期切换控制器：前一天 / 后一天（不可超今天）/ 回到今天。
class SelectedDateController extends Notifier<DateTime> {
  @override
  DateTime build() {
    ref.listen<DateTime>(nutritionNowProvider, (previous, next) {
      final previousToday = previous == null ? null : dateOnly(previous);
      final nextToday = dateOnly(next);
      if (previousToday == nextToday) return;
      if (previousToday == null || state == previousToday) {
        state = nextToday;
      }
    });
    return dateOnly(ref.read(nutritionNowProvider));
  }

  /// 今天（时钟基准的日期部分）。
  DateTime get _today => dateOnly(ref.read(nutritionNowProvider));

  /// 是否还能往后翻（选中日早于今天）。
  bool get canGoNext => state.isBefore(_today);

  /// 前一天。
  void prevDay() {
    state = addCalendarDays(state, -1);
  }

  /// 后一天；已到今天则不动作（PRD M4：不可超今天）。
  void nextDay() {
    if (canGoNext) state = addCalendarDays(state, 1);
  }

  /// 回到今天。
  void backToToday() {
    state = _today;
  }
}

/// 「后一天」按钮可用态（派生，供按钮禁用渲染）。
final Provider<bool> canGoNextDayProvider = Provider<bool>((ref) {
  final selected = ref.watch(selectedDateProvider);
  final today = dateOnly(ref.watch(nutritionNowProvider));
  return selected.isBefore(today);
});

/// 是否为「今天」视图（隐藏「回到今天」按钮）。
final Provider<bool> isTodaySelectedProvider = Provider<bool>((ref) {
  final selected = ref.watch(selectedDateProvider);
  final today = dateOnly(ref.watch(nutritionNowProvider));
  return selected == today;
});

/// 数据页聚合缓存读取端口（测试可换内存实现）。
abstract interface class NutritionDataSource {
  /// 某日聚合缓存流（无记录日为 null）。
  Stream<DailyNutritionCache?> watchDay(String localDate);

  /// 日期区间聚合缓存流（含端点，按日期升序；趋势图用）。
  Stream<List<DailyNutritionCache>> watchRange(String fromDate, String toDate);
}

/// drift 实现：读 DailyNutritionCaches 聚合缓存（本地预估）。
final class DriftNutritionDataSource implements NutritionDataSource {
  const DriftNutritionDataSource(this._dao, {required this.userId});

  final FoodEntryDao _dao;

  /// 归属用户。〔集成说明〕与写入侧 recordRepository 同口径
  /// （currentUserIdProvider：登录取真实 userId，未登录 anonymous）。
  final String userId;

  @override
  Stream<DailyNutritionCache?> watchDay(String localDate) {
    return _dao.watchDailyNutrition(userId, localDate);
  }

  @override
  Stream<List<DailyNutritionCache>> watchRange(String fromDate, String toDate) {
    return _dao.watchDailyNutritionRange(userId, fromDate, toDate);
  }
}

/// 数据源装配（生产：drift；测试：override 为内存实现）。
final Provider<NutritionDataSource> nutritionDataSourceProvider =
    Provider<NutritionDataSource>((ref) {
      final db = ref.watch(appDatabaseProvider);
      // 与写入侧 currentUserIdProvider 同口径（登录取真实 userId，未登录
      // anonymous），否则登录用户的当日/近 7 日数据全部查询落空。
      return DriftNutritionDataSource(
        db.foodEntryDao,
        userId: ref.watch(currentUserIdProvider),
      );
    });

/// 选中日聚合缓存流。
final StreamProvider<DailyNutritionCache?> dayCacheProvider =
    StreamProvider<DailyNutritionCache?>((ref) {
      final date = ref.watch(selectedDateProvider);
      return ref.watch(nutritionDataSourceProvider).watchDay(localDateOf(date));
    });

/// 选中日累计摄入（0 条记录 → null 走空态）。
final Provider<DailyIntake?> dayIntakeProvider = Provider<DailyIntake?>((ref) {
  final cache = ref.watch(dayCacheProvider).valueOrNull;
  if (cache == null || cache.entryCount == 0) return null;
  return DailyIntake(
    entryCount: cache.entryCount,
    kcal: cache.kcal,
    proteinG: cache.proteinG,
    carbG: cache.carbG,
    fatG: cache.fatG,
  );
});

/// 选中日信号灯判定（D-05；规则热配置当前用内置默认值，
/// 与首页 mini 信号卡同口径）。
final Provider<DailySignal> daySignalsProvider = Provider<DailySignal>((ref) {
  final intake = ref.watch(dayIntakeProvider);
  final goal = ref.watch(nutritionGoalProvider);
  return evaluateDailySignals(
    intake ??
        const DailyIntake(
          entryCount: 0,
          kcal: 0,
          proteinG: 0,
          carbG: 0,
          fatG: 0,
        ),
    goal,
    NutritionRuleConfig.defaults,
  );
});

/// 当前餐段（建议模板 `{meal_action}` 插值用，§4.1〔假设〕）。
final Provider<MealSegment> mealSegmentProvider = Provider<MealSegment>((ref) {
  final now = ref.watch(nutritionNowProvider);
  return mealSegmentForMinutes(now.hour * 60 + now.minute);
});

/// 一句话总结语气（H2，温和品牌语气）。
enum DaySummaryTone { empty, inProgress, allGreen, hasYellow, hasRed }

/// Today is an open log. Only high-side flags take priority over progress.
final Provider<DaySummaryTone> daySummaryProvider = Provider<DaySummaryTone>((
  ref,
) {
  final signal = ref.watch(daySignalsProvider);
  if (!signal.hasData) return DaySummaryTone.empty;
  final today =
      dateOnly(ref.watch(selectedDateProvider)) ==
      dateOnly(ref.watch(nutritionNowProvider));
  var inProgress = false;
  var hasYellow = false;
  for (final verdict in signal.verdicts.values) {
    if (today && verdict.belowRange) {
      inProgress = true;
      continue;
    }
    if (verdict.zone == SignalZone.red) return DaySummaryTone.hasRed;
    if (verdict.zone == SignalZone.yellow) hasYellow = true;
  }
  if (!hasYellow && inProgress) return DaySummaryTone.inProgress;
  return hasYellow ? DaySummaryTone.hasYellow : DaySummaryTone.allGreen;
});

/// 近 7 日聚合缓存流（以选中日为终点，随日期切换联动）。
final StreamProvider<List<DailyNutritionCache>> weeklyTrendProvider =
    StreamProvider<List<DailyNutritionCache>>((ref) {
      final end = ref.watch(selectedDateProvider);
      final start = addCalendarDays(end, -6);
      return ref
          .watch(nutritionDataSourceProvider)
          .watchRange(localDateOf(start), localDateOf(end));
    });

/// 近 7 日热量序列（长度 7，无记录日为 null，按日期升序对齐）。
final Provider<List<double?>> weeklyKcalProvider = Provider<List<double?>>((
  ref,
) {
  final end = ref.watch(selectedDateProvider);
  final caches = ref.watch(weeklyTrendProvider).valueOrNull;
  final byDate = <String, double>{
    for (final c in caches ?? const <DailyNutritionCache>[])
      if (c.entryCount > 0) c.date: c.kcal,
  };
  return List<double?>.generate(7, (i) {
    final date = localDateOf(addCalendarDays(end, -(6 - i)));
    return byDate[date];
  });
});

/// 近 7 日断食记录流（以选中日为终点，随日期切换联动；userId 与写入侧
/// currentUserIdProvider 同口径，登录用户读自己的历史）。
final StreamProvider<List<FastingRecord>> weeklyFastingRecordsProvider =
    StreamProvider<List<FastingRecord>>((ref) {
      final db = ref.watch(appDatabaseProvider);
      final userId = ref.watch(currentUserIdProvider);
      final end = ref.watch(selectedDateProvider);
      final start = addCalendarDays(end, -6);
      return (db.select(db.fastingRecords)..where(
            (r) =>
                r.userId.equals(userId) &
                r.attributionDate.isBiggerOrEqualValue(localDateOf(start)) &
                r.attributionDate.isSmallerOrEqualValue(localDateOf(end)),
          ))
          .watch();
    });

/// 近 7 日断食时长序列（小时；长度 7，无记录日为 null，按日期升序对齐，
/// 与 [weeklyKcalProvider] 同口径）。
///
/// 2026-10-04 全量口径审计修订：排除 tombstone 与补签（makeup）——
/// 「补签日计入达标、不计入时长」与报告页趋势/累计成果同口径；此前
/// 不过滤，补签日（/sync 下行 actualSec 恒 0）在折线上画 0 点，
/// 与三态格「达标绿」自相矛盾（wcg 趋势页 0 值走查）。
final Provider<List<double?>> weeklyFastingHoursProvider =
    Provider<List<double?>>((ref) {
      final end = ref.watch(selectedDateProvider);
      final records = ref.watch(weeklyFastingRecordsProvider).valueOrNull;
      final byDate = <String, double>{
        for (final r in records ?? const <FastingRecord>[])
          if (!r.deleted && isRealFastResult(r.result))
            r.attributionDate: r.actualSec / 3600,
      };
      return List<double?>.generate(7, (i) {
        final date = localDateOf(addCalendarDays(end, -(6 - i)));
        return byDate[date];
      });
    });
