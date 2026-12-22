import 'package:dio/dio.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/legal/data/privacy_consent_store.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest.dart' as tz;

import '../../core/network/fake_http_adapter.dart';

void main() {
  setUpAll(tz.initializeTimeZones);
  test('真实拦截器按令牌账号复查授权，拒绝访客、撤回与账号切换期间的上行', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(c.dispose);
    final adapter = FakeHttpAdapter(
      fallback: StubResponse.json(200, {'data': <String, dynamic>{}}),
    );
    final dio = c.read(apiDioProvider)..httpClientAdapter = adapter;
    final tokens = c.read(tokenStoreProvider);
    Future<void> send() async {
      await dio.post<void>('/sync/push', data: {'ops': <Object>[]});
    }

    Future<void> blocked() => expectLater(
      send(),
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    await c
        .read(privacyConsentControllerProvider.notifier)
        .agree(healthDataGranted: true);
    Future<void> noProfile() async {
      for (final path in [
        '/users/me',
        '/streak',
        '/posts/feed',
        '/weight-logs',
      ]) {
        await expectLater(dio.get<void>(path), throwsA(isA<DioException>()));
      }
    }

    await noProfile();
    await blocked();
    await tokens.saveTokens(accessToken: 'a', refreshToken: 'r', userId: 'A');
    await c.read(authControllerProvider.notifier).restore();
    await blocked();
    await dio.get<void>('/users/me');
    final consent = c.read(privacyConsentControllerProvider.notifier);
    await consent.setHealthDataGranted(true);
    await send();
    await consent.setHealthDataGranted(false);
    await expectLater(
      dio.delete<void>('/weight-logs/entry'),
      throwsA(isA<DioException>()),
    );
    await expectLater(
      dio.get<void>('/weight-logs'),
      throwsA(isA<DioException>()),
    );
    expect(adapter.requestsTo('/weight-logs/entry'), 0);
    await blocked();
    await consent.setHealthDataGranted(true);
    await tokens.saveTokens(accessToken: 'b', refreshToken: 'r', userId: 'B');
    await blocked();
    await noProfile();
    expect(adapter.requestsTo('/users/me'), 1);
    expect(adapter.requestsTo('/streak'), 0);
    expect(adapter.requestsTo('/sync/push'), 1);
  });

  test('设备旧授权不迁移，访客、A、B 和运动读取独立，切换时旧回调无效', () async {
    SharedPreferences.setMockInitialValues({
      'privacy.healthDataGranted': true,
      'health.exerciseSyncConsent.v1': true,
      'privacy.agreedVersion': PrivacyConsentStore.currentPolicyVersion,
      'privacy.healthDataGranted.old.A': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final uid = StateProvider((ref) => 'anonymous');
    final c = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        authUserIdProvider.overrideWith((ref) => ref.watch(uid)),
      ],
    );
    addTearDown(c.dispose);
    void check(bool health, bool activity) {
      expect(c.read(healthAllowedProvider), health);
      expect(c.read(exerciseSyncConsentStoreProvider).consented, activity);
    }

    check(false, false);
    await c
        .read(privacyConsentControllerProvider.notifier)
        .setHealthDataGranted(true);
    c.read(uid.notifier).state = 'A';
    check(false, false);
    await c.read(exerciseSyncConsentStoreProvider).setConsented(true);
    final pending = c
        .read(privacyConsentControllerProvider.notifier)
        .setHealthDataGranted(true);
    c.read(uid.notifier).state = 'B';
    check(false, false);
    await pending;
    check(false, false);
    c.read(uid.notifier).state = 'A';
    check(true, true);
    await c
        .read(privacyConsentControllerProvider.notifier)
        .setHealthDataGranted(false);
    check(false, true);
    c.read(uid.notifier).state = 'anonymous';
    check(true, false);
  });
}
