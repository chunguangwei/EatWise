import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart';
import 'package:eatwise/features/reports/domain/weight_progress.dart';
import 'package:eatwise/features/settings/data/user_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('首页体重趋势包含最近记录，保留已选长窗口', () {
    final now = DateTime(2026, 12, 29);
    for (final pair in {
      0: 7,
      6: 7,
      7: 30,
      29: 30,
      30: 90,
      89: 90,
      90: 365,
      366: 365,
    }.entries) {
      expect(
        weightTrendRange(
          ReportRange.d7,
          now,
          DateTime(2026, 12, 29 - pair.key),
        ).days,
        pair.value,
      );
    }
    expect(weightTrendRange(ReportRange.d90, now, now), ReportRange.d90);
    expect(weightTrendRange(ReportRange.d30, now, null), ReportRange.d30);
  });
  test('服务端省略、待清空、确认清空三种状态分离', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    writeSessionUserId(prefs, 'a');
    final store = SharedPreferencesOnboardingStore(prefs);
    UserMeView view(int v, Map<String, dynamic> fields) => UserMeView.fromJson({
      'id': 'a',
      'version': v,
      'targetWeightKg': 65,
      ...fields,
    });
    restoreWeightPlan(prefs, 'a', view(1, {'weightKg': 80}));
    restoreWeightPlan(prefs, 'a', view(2, {}));
    expect(store.loadProfile()!.weightKg, 80);
    await prefs.setString('profile_dirty_a', '{"weightKg":null}');
    expect(RemoteProfileSyncService.pendingWeightClear(prefs, 'a'), isTrue);
    expect(RemoteProfileSyncService.pendingWeightClear(prefs, 'b'), isFalse);
    await prefs.remove('profile_dirty_a');
    restoreWeightPlan(prefs, 'a', view(3, {'weightKg': null}));
    expect(store.loadProfile()!.weightKg, isNull);
    expect(store.loadProfile()!.targetWeightKg, 65);
  });
  test('同克修改保留起点，提交成功后晚到的旧档案不能回滚目标', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    writeSessionUserId(prefs, 'a');
    final store = SharedPreferencesOnboardingStore(prefs, nowUtc: () => 999);
    UserMeView view(int v, double kg) => UserMeView.fromJson({
      'id': 'a',
      'version': v,
      'targetWeightKg': kg,
      ...planMetadata(kg, 123),
    });
    restoreWeightPlan(prefs, 'a', view(4, 76.505));
    store.saveProfile(
      store.loadProfile()!.copyWith(targetWeightKg: () => 76.5051),
    );
    expect(store.loadTargetWeightSetAtUtc(), 123);
    final sync = RemoteProfileSyncService(
      (_) async => view(5, 76.5051),
      () => true,
      prefs,
      () => 'a',
    );
    await sync.submit({'targetWeightKg': 76.5051});
    expect(store.planVersion, 5);
    expect(restoreWeightPlan(prefs, 'a', view(4, 76.505)), isFalse);
    expect(store.loadProfile()!.targetWeightKg, 76.5051);
    store.saveProfile(
      store.loadProfile()!.copyWith(targetWeightKg: () => 76.506),
    );
    expect(store.loadTargetWeightSetAtUtc(), 999);
  });

  test('精度、方向、越过目标及斤换算边界', () {
    expect(remainingWeightKg(70, 76.5, 76.55), 0.05);
    expect(remainingWeightKg(80, 65.35, 65.35), 0);
    expect(remainingWeightKg(80, 65.355, 65.35), 0.005);
    expect(remainingWeightKg(80, 65.349, 65.35), 0);
    expect(remainingWeightKg(70, 76.56, 76.55), 0);
    expect(remainingWeightKg(76.55, 76.5, 76.55), 0.05);
  });

  test('计划周数在第八个自然日开始，不受启动时分、跨月和未来时间影响', () {
    expect(
      weightPlanWeek(DateTime(2026, 3, 6), DateTime(2026, 2, 27, 23, 59)),
      2,
    );
    expect(weightPlanWeek(DateTime(2026, 3, 5), DateTime(2026, 2, 27)), 1);
    expect(weightPlanWeek(DateTime(2026), DateTime(2027)), 1);
  });
  test('增重、维持、减重及未知方向', () {
    expect(remainingWeightKg(80, 76.5, 85), 8.5);
    expect(remainingWeightKg(80, 86, 85), 0);
    expect(remainingWeightKg(80, 76.5, 80), 3.5);
    expect(remainingWeightKg(80, 64, 65), 0);
    expect(remainingWeightKg(80, 76.5, 65), 11.5);
    expect(remainingWeightKg(null, 64, 65), 1);
  });
  test('旧账号原样保存不重置，跨端新目标保留起点，拒绝旧响应、跨用户及脏数据覆盖', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    writeSessionUserId(prefs, 'a');
    final store = SharedPreferencesOnboardingStore(prefs, nowUtc: () => 123456);
    UserMeView view(int version, double? target, {int? since}) =>
        UserMeView.fromJson({
          'id': 'a',
          'version': version,
          'targetWeightKg': target,
          'weightKg': 80,
          if (since != null) ...planMetadata(target, since),
        });
    bool apply(UserMeView me) => restoreWeightPlan(prefs, 'a', me);
    expect(apply(view(1, 65)), isTrue);
    store.saveProfile(store.loadProfile()!);
    expect(store.loadTargetWeightSetAtUtc(), isNull);
    expect(apply(view(2, 64, since: 111111)), isTrue);
    expect(store.loadTargetWeightSetAtUtc(), 111111);
    expect(apply(view(1, 65)), isFalse);
    expect(store.loadProfile()!.targetWeightKg, 64);
    await prefs.setString('profile_dirty_a', '{"targetWeightKg":63}');
    expect(apply(view(3, null)), isFalse);
    await prefs.remove('profile_dirty_a');
    expect(apply(view(3, null)), isTrue);
    expect(store.loadProfile()!.targetWeightKg, isNull);
    expect(store.loadTargetWeightSetAtUtc(), isNull);
    writeSessionUserId(prefs, 'b');
    expect(apply(view(4, 70)), isFalse);
  });
}
