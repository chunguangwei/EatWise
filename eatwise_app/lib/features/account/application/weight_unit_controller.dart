import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:flutter/widgets.dart'
    show FocusNode, Scrollable, TextEditingController;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 体重输入单位偏好（公斤/斤，默认公斤；onboarding 档案页、设置页身体
/// 档案与记录页体重弹窗三处共用同一持久化键）。

SharedPreferences? _tryPrefs(Ref ref) {
  try {
    return ref.watch(sharedPreferencesProvider);
  } on Object {
    return null; // 未注入场景（测试/预览）不持久化，仅内存生效。
  }
}

/// 当前体重输入单位（三处输入共用；切换即时生效，异步落盘）。
final weightUnitProvider =
    StateNotifierProvider<WeightUnitController, WeightUnit>(
      (ref) => WeightUnitController(_tryPrefs(ref)),
    );

final class WeightUnitController extends StateNotifier<WeightUnit> {
  WeightUnitController(this._prefs)
    : super(weightUnitFromName(_prefs?.getString(_key)) ?? WeightUnit.kg);

  static const String _key = 'profile.weightUnit';

  final SharedPreferences? _prefs;

  /// 切换即时生效（watch 方重建），异步落盘。
  void setUnit(WeightUnit unit) {
    state = unit;
    _prefs?.setString(_key, unit.name);
  }
}

/// 整页先校验所有输入，再统一换算，避免半截小数或输入法组词被改写。
class WeightFormUnits {
  WeightFormUnits(this.unit);
  WeightUnit unit;
  final fields = <TextEditingController, void Function(WeightUnit)>{};

  final precisionChecks = <TextEditingController, bool Function()>{};
  TextEditingController? target;
  final focus = <TextEditingController, FocusNode>{};
  bool get editing => focus.values.any((node) => node.hasFocus);
  bool change(WeightUnit next, {bool manual = false}) {
    if (unit == next) return true;
    if (!manual && editing) return false;
    for (final c in fields.keys) {
      if (precisionChecks[c]?.call() != false &&
          canSwitchWeight(c.text, unit, target: identical(c, target)) &&
          c.value.composing.isCollapsed) {
        continue;
      }
      if (manual) {
        final node = focus[c];
        node?.requestFocus();
        final context = node?.context;
        if (context != null) {
          Scrollable.ensureVisible(context, alignment: .45);
        }
      }
      return false;
    }
    unit = next;
    for (final apply in fields.values.toList()) {
      apply(next);
    }
    return true;
  }
}
