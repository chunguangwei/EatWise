import 'package:eatwise/core/time/calendar_day.dart';

int weightPlanWeek(DateTime today, DateTime? start) {
  if (start == null || start.isAfter(today)) return 1;
  return calendarDaysBetween(today, start) ~/ 7 + 1;
}

/// 使用与显示相同的一位小数精度。未知起点和维持目标都不能假设越轻越好。
double remainingWeightKg(double? start, double current, double target) {
  final delta = (current * 10).round() - (target * 10).round();
  if (start == null || start == target) return delta.abs() / 10;
  final remaining = start > target ? delta : -delta;
  return remaining > 0 ? remaining / 10 : 0;
}
