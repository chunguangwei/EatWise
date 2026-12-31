import 'package:eatwise/features/account/application/weight_unit_controller.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 体重单位（公斤/斤）换算与偏好持久化（真机走查防呆：按斤填体重）。
void main() {
  test('建议值按十进制舍入，原值合法、无效格式、超范围不建议', () {
    expect(suggestedWeight('150，77357', WeightUnit.jin), '150.77358');
    expect(suggestedWeight('150.773569', WeightUnit.jin), '150.77356');
    expect(suggestedWeight('75.386775', WeightUnit.kg), '75.38678');
    expect(suggestedWeight('599.99999', WeightUnit.jin), '600');
    for (final raw in [
      '75.38678',
      '75.',
      '-75.123456',
      '601.123456',
      '1.123456',
    ]) {
      expect(suggestedWeight(raw, WeightUnit.kg), isNull);
    }
  });

  test('精度限制兼容中文小数、原值与换算产生的额外位数', () {
    expect(excessWeightPrecision('150.77356', WeightUnit.jin, null), isFalse);
    expect(excessWeightPrecision('150，77358', WeightUnit.jin, null), isFalse);
    expect(excessWeightPrecision('150.77357', WeightUnit.jin, null), isTrue);
    expect(excessWeightPrecision('150.773568', WeightUnit.jin, null), isTrue);
    expect(excessWeightPrecision('150，7734', WeightUnit.jin, null), isFalse);
    expect(excessWeightPrecision('150.77345', WeightUnit.jin, null), isTrue);
    expect(excessWeightPrecision('75.38675', WeightUnit.kg, null), isFalse);
    expect(excessWeightPrecision('75.386751', WeightUnit.kg, null), isTrue);
    expect(
      excessWeightPrecision('150.77382', WeightUnit.jin, '150.77382'),
      isFalse,
    );
  });
  test('斤展示先统一到克，编辑保持精度', () {
    expect(weightText(displayJin(75.3867)), '150.774');
    expect(weightText(displayJin(77.875) - displayJin(75.3867)), '4.976');
    expect(formatWeightForUnit(75.3867, WeightUnit.jin), '150.7734');
  });
  test('切换只接受各自范围内的完整值，空值可切换', () {
    expect(canSwitchWeight('20', WeightUnit.kg), isTrue);
    expect(canSwitchWeight('40', WeightUnit.jin, target: true), isFalse);
    expect(canSwitchWeight('50', WeightUnit.jin, target: true), isTrue);
    expect(canSwitchWeight('300', WeightUnit.kg), isTrue);
    expect(canSwitchWeight('301', WeightUnit.kg), isFalse);
    expect(canSwitchWeight('600', WeightUnit.jin), isTrue);
    expect(canSwitchWeight('602', WeightUnit.jin), isFalse);
    expect(canSwitchWeight('', WeightUnit.kg), isTrue);
  });
  test('体重整段解析，不能静默去符号或拼接数字', () {
    for (final v in ['25,5', '25，5', '25.5', '25．5']) {
      expect(parseWeightNumber(v), 25.5);
    }
    for (final v in [
      '-65',
      '+25',
      '25.',
      '25,',
      '6 5',
      '65kg',
      '1e2',
      '25,5.1',
      '1,234,567',
      'NaN',
      'Infinity',
      '',
    ]) {
      expect(parseWeightNumber(v), isNull);
    }
  });

  test('编辑原值与摘要精度分离，公斤斤往返不修改值', () {
    for (final kg in [65.35, 76.55, 75.25, 65.355, 65.3549]) {
      expect(double.parse(formatWeightForUnit(kg, WeightUnit.kg)), kg);
      expect(
        jinToKg(double.parse(formatWeightForUnit(kg, WeightUnit.jin))),
        kg,
      );
    }
    expect(weightText(65.35), '65.35');
    expect(weightText(76.55), '76.55');
    expect(weightText(0.05), '0.05');
    expect(weightText(65.355), '65.355');
  });

  group('换算与格式化（存储一律 kg）', () {
    test('斤 ↔ kg：1 斤 = 0.5 kg', () {
      expect(jinToKg(170), 85);
      expect(jinToKg(131), 65.5);
      expect(kgToJin(85), 170);
      expect(kgToJin(65.5), 131);
    });

    test('展示格式化：整数不带小数，否则 1 位小数', () {
      expect(formatWeightForUnit(85, WeightUnit.jin), '170');
      expect(formatWeightForUnit(65.5, WeightUnit.jin), '131');
      expect(formatWeightForUnit(65.55, WeightUnit.jin), '131.1');
      expect(formatWeightForUnit(70, WeightUnit.kg), '70');
      expect(formatWeightForUnit(65.5, WeightUnit.kg), '65.5');
    });
  });

  group('偏好持久化（profile.weightUnit，默认 kg）', () {
    test('缺省/非法值 → 公斤；切换斤 → 落盘且新实例恢复', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();

      final container = ProviderContainer(
        overrides: <Override>[
          sharedPreferencesProvider.overrideWithValue(prefs),
        ],
      );
      addTearDown(container.dispose);

      // 默认公斤。
      expect(container.read(weightUnitProvider), WeightUnit.kg);

      // 切斤 → 状态即时生效 + 落盘。
      container.read(weightUnitProvider.notifier).setUnit(WeightUnit.jin);
      expect(container.read(weightUnitProvider), WeightUnit.jin);
      expect(prefs.getString('profile.weightUnit'), 'jin');

      // 新控制器实例（模拟冷启动）从持久化恢复。
      expect(WeightUnitController(prefs).state, WeightUnit.jin);

      // 非法存量值回落公斤。
      await prefs.setString('profile.weightUnit', 'lb');
      expect(WeightUnitController(prefs).state, WeightUnit.kg);
    });
  });
}
