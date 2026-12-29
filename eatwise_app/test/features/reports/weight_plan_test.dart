import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/settings/data/user_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('新设备使用同账号目标，拒绝跨账号、撤权及离线清空后的旧值', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    writeSessionUserId(prefs, 'a');
    final uid = StateProvider((ref) => 'a');
    final allowed = StateProvider((ref) => true);
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        authUserIdProvider.overrideWith((ref) => ref.watch(uid)),
        healthAllowedProvider.overrideWith((ref) => ref.watch(allowed)),
        userMeProvider.overrideWith(
          (ref) async => const UserMeView(
            id: 'a',
            username: 'a',
            maskedPhone: '',
            weightKg: 81,
            targetWeightKg: 65,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(userMeProvider.future);
    expect(container.read(weightPlanProvider), (start: 81.0, target: 65.0));
    expect(container.read(weightTargetProvider), 65);
    container.read(allowed.notifier).state = false;
    expect(container.read(weightPlanProvider), isNull);
    container.read(allowed.notifier).state = true;
    writeSessionUserId(prefs, 'b');
    container.read(uid.notifier).state = 'b';
    expect(container.read(weightTargetProvider), isNull);
    writeSessionUserId(prefs, 'a');
    container.read(uid.notifier).state = 'a';
    final store = container.read(onboardingStoreProvider);
    store.saveProfile(
      const OnboardingProfile(weightKg: 78, targetWeightKg: 68),
    );
    container.invalidate(weightPlanProvider);
    expect(container.read(weightPlanProvider), (start: 78.0, target: 68.0));
    store.saveProfile(const OnboardingProfile(weightKg: 78));
    container.invalidate(weightPlanProvider);
    expect(container.read(weightTargetProvider), isNull);
    store.saveProfile(OnboardingProfile.empty);
    await prefs.setString('profile_dirty_a', '{"targetWeightKg":null}');
    container.invalidate(weightPlanProvider);
    expect(container.read(weightTargetProvider), isNull);
  });
}
