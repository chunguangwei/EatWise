/// 体重输入单位（真机走查防呆：国内用户常按「斤」填体重）。
///
/// 内部存储/计算一律 kg（§1.1 取值域 25–300 kg）；「斤」仅是输入与
/// 表单展示的换算层（1 斤 = 0.5 kg），保存前除以 2 转回 kg。
library;

import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';

/// 体重输入单位（默认公斤）。
enum WeightUnit { kg, jin }

/// 斤 → kg。
double jinToKg(double jin) => jin / 2;

/// kg → 斤。
double kgToJin(double kg) => kg * 2;

/// 表单使用可还原原值的十进制文本，单位切换不经过显示舍入。
String formatWeightForUnit(double kg, WeightUnit unit) {
  final value = unit == WeightUnit.jin ? kgToJin(kg) : kg;
  return value == value.roundToDouble()
      ? value.toInt().toString()
      : value.toString();
}

/// 以克为最小显示单位，兼容 0.01 斤 = 5 克。计算差距也使用同一整数刻度。
int weightGrams(double kg) => (kg * 1000).round();

/// Round in kilograms before converting for display. Editors retain raw values.
double displayJin(double kg) => weightGrams(kg) / 500;

String weightText(double kg) {
  final grams = weightGrams(kg);
  final digits = grams % 100 == 0
      ? 1
      : grams % 10 == 0
      ? 2
      : 3;
  return (grams / 1000).toStringAsFixed(digits);
}

/// 持久化值解析（'kg'/'jin'，非法/缺失回落 null 由调用方给默认）。
WeightUnit? weightUnitFromName(String? name) {
  return switch (name) {
    'kg' => WeightUnit.kg,
    'jin' => WeightUnit.jin,
    _ => null,
  };
}

/// 整段解析，避免删掉符号或分隔符后改变数量级。只接受单一小数分隔符。
double? parseWeightNumber(String input) {
  final raw = input
      .trim()
      .replaceAll('，', '.')
      .replaceAll(',', '.')
      .replaceAll('．', '.');
  if (!RegExp(r'^[0-9]+(?:\.[0-9]+)?$').hasMatch(raw)) return null;
  final value = double.tryParse(raw);
  return value != null && value.isFinite && value <= 600 ? value : null;
}

/// Preserve an existing value or an exact unit conversion, even if older
/// clients stored more decimals. Never truncate pasted input.
bool excessWeightPrecision(String raw, WeightUnit unit, String? preserved) {
  final text = raw.trim();
  if (text == preserved) return false;
  final match = RegExp(r'^[0-9]+[.,，．]([0-9]+)$').firstMatch(text);
  if (match == null) return false;
  final fraction = match[1]!;
  // Half a kilogram per jin. An odd fifth digit needs six kg decimals.
  return fraction.length > 5 ||
      (unit == WeightUnit.jin &&
          fraction.length == 5 &&
          int.parse(fraction[4]).isOdd);
}

/// Round decimal digits directly. Ties go up, without binary float rounding.
String? suggestedWeight(String raw, WeightUnit unit, {bool target = false}) {
  if (!excessWeightPrecision(raw, unit, null) ||
      !canSwitchWeight(raw, unit, target: target)) {
    return null;
  }
  final parts = raw.trim().split(RegExp(r'[.,，．]'));
  final digits = parts.last.padRight(6, '0');
  var scaled =
      int.parse(parts.first) * 100000 + int.parse(digits.substring(0, 5));
  if (unit == WeightUnit.jin) {
    if (scaled.isOdd) scaled++;
  } else if (int.parse(digits[5]) >= 5) {
    scaled++;
  }
  final value = scaled / 100000;
  final result = formatWeightForUnit(
    unit == WeightUnit.kg ? value : jinToKg(value),
    unit,
  );
  return canSwitchWeight(result, unit, target: target) ? result : null;
}

bool incompleteWeight(String raw) =>
    RegExp(r'^[0-9]+[.,，．]$').hasMatch(raw.trim());

bool canConvertWeight(String raw) =>
    raw.trim().isEmpty || parseWeightNumber(raw) != null;

bool samePlanTarget(double? a, double? b) =>
    a == null || b == null ? a == b : weightGrams(a) == weightGrams(b);

/// Reject out-of-range values before conversion so both directions remain valid.
bool canSwitchWeight(String raw, WeightUnit unit, {bool target = false}) {
  if (raw.trim().isEmpty) return true;
  final value = parseWeightNumber(raw);
  if (value == null) return false;
  final kg = unit == WeightUnit.jin ? jinToKg(value) : value;
  return target ? isValidTargetWeightKg(kg) : isValidWeightKg(kg);
}
