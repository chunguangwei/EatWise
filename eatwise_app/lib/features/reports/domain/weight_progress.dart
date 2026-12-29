import 'package:eatwise/core/time/calendar_day.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';

int weightPlanWeek(DateTime today, DateTime? start) {
  if (start == null || start.isAfter(today)) return 1;
  return calendarDaysBetween(today, start) ~/ 7 + 1;
}

/// 使用与显示相同的克精度。未知起点和维持目标都不能假设越轻越好。
double remainingWeightKg(double? start, double current, double target) {
  final delta = weightGrams(current) - weightGrams(target);
  if (start == null || weightGrams(start) == weightGrams(target)) {
    return delta.abs() / 1000;
  }
  final remaining = start > target ? delta : -delta;
  return remaining > 0 ? remaining / 1000 : 0;
}
