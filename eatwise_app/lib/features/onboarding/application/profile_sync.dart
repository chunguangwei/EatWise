import 'dart:async';
import 'dart:convert';

import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/network/session_lease.dart';
import 'package:eatwise/features/auth/application/auth_controller.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/fasting/domain/fasting_types.dart';
import 'package:eatwise/features/fasting/domain/nutrition_types.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/data/onboarding_store.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_types.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/settings/data/user_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// onboarding 档案/引导状态云端同步（阶段 A，U2 PATCH /users/me）。
///
/// 脏标记制（v1.13.31，与 FastingPlanSync 同口径——此前 fire-and-forget
/// 无重试，离线瞬间上行失败则服务端永无档案，换机无值可回落）：
/// 任何档案/引导状态写入先落 prefs 脏键 `profile_dirty_<userId>`
/// （键级 LWW 合并），再尽力即时上行；网络/429/5xx 保留脏键，由
/// RecordSyncEngine.syncNow 每轮 [flushDirty] 重试；明确 400 保留 payload
/// 并退避，手动重试或新编辑后才再发。匿名期脏键在登录后首轮同步迁移到
/// 真实 uid（与方案/延长队列同口径）。

/// 同步动作抽象（测试可换记录型假实现）。
abstract interface class ProfileSyncService {
  /// onboarding 完成（一键启动）：档案字段 + 问卷目标 + onboardingStatus。
  void syncOnboardingCompleted({
    required OnboardingProfile? profile,
    required GoalAnswer? goal,
  });

  /// onboarding 跳过（问卷「跳过，先看看」）。
  void syncOnboardingSkipped();

  /// 置脏 + 尽力即时上行（设置页保存路径的兜底：UI 报错行为不变，同步
  /// 链负责最终收敛）。
  void markDirtyAndTryFlush(Map<String, Object?> patch);

  /// 同步轮重试入口（RecordSyncEngine.syncNow 挂接）：脏键存在时 PATCH，
  /// 成功按 compare-and-delete 清脏；400 退避期间不发请求。未登录 no-op。
  Future<void> flushDirty();
}

/// 问卷目标 → 服务端 goal 枚举（schema.prisma：fat_loss/health_metric/routine/trial）。
String? serverGoalOf(GoalAnswer? goal) {
  return switch (goal) {
    GoalAnswer.loseWeight => 'fat_loss',
    GoalAnswer.improveHealth => 'health_metric',
    GoalAnswer.adjustSchedule => 'routine',
    GoalAnswer.justTrying => 'trial',
    null => null,
  };
}

// U2 在同一用户锁内合并偏好和档案。只随目标发送，旧客户端改目标后忽略不匹配的锚点。
Map<String, Object?> planMetadata(double? target, int? anchor) => {
  'settingsPrefs': {
    'weightPlan': target == null ? null : {'target': target, 'since': anchor},
  },
};

bool restoreWeightPlan(
  SharedPreferences prefs,
  String uid,
  UserMeView me, {
  bool discardedPlan = false,
}) {
  final version = me.version;
  if (uid == 'anonymous' ||
      me.id != uid ||
      readSessionUserId(prefs) != uid ||
      version == null ||
      (!discardedPlan && prefs.containsKey('profile_dirty_$uid')) ||
      prefs.containsKey('profile_dirty_anonymous')) {
    return false;
  }
  final store = SharedPreferencesOnboardingStore(prefs);
  if (version < store.planVersion) return false;
  final local = store.loadProfile() ?? OnboardingProfile.empty;
  final remote = serverProfileOf(me);
  final profile =
      (discardedPlan ? local : mergeProfileWithServer(local, remote)).copyWith(
        weightKg: () => me.hasWeightField
            ? remote.weightKg
            : remote.weightKg ?? local.weightKg,
        targetWeightKg: () => remote.targetWeightKg,
        targetDate: () => remote.targetDate,
      );
  final meta = me.settingsPrefs?['weightPlan'];
  final since = meta is Map && meta['target'] == remote.targetWeightKg
      ? meta['since']
      : null;
  final anchor =
      remote.targetWeightKg != null &&
          since is int &&
          since > 0 &&
          since <= DateTime.now().millisecondsSinceEpoch ~/ 1000
      ? since
      : null;
  final changed =
      profile != local || store.loadTargetWeightSetAtUtc() != anchor;
  if (changed || version != store.planVersion) {
    store.restorePlan(profile, anchor, version);
  }
  return changed;
}

/// 档案 → PATCH 字段（空项不传，字段级 LWW 由服务端保留既有值；
/// 「不透露」性别不上报；进食障碍筛查属敏感信息仅存本地不上报）。
///
/// 阶段 B 减重目标（targetWeightKg/targetDate）：缺省同样空项不传；
/// [includeNullTargets]=true 时显式传 null（设置页「可清空」语义）。
Map<String, Object?> serverProfilePatch(
  OnboardingProfile profile, {
  bool includeNullTargets = false,
}) {
  return <String, Object?>{
    if (profile.sex == ProfileSex.male) 'gender': 'male',
    if (profile.sex == ProfileSex.female) 'gender': 'female',
    if (profile.birthYear != null) 'birthYear': profile.birthYear,
    if (profile.heightCm != null) 'heightCm': profile.heightCm,
    if (profile.weightKg != null) 'weightKg': profile.weightKg,
    if (profile.activityLevel != null)
      'activityLevel': profile.activityLevel!.name,
    if (profile.targetWeightKg != null || includeNullTargets)
      'targetWeightKg': profile.targetWeightKg,
    if (profile.targetDate != null || includeNullTargets)
      'targetDate': profile.targetDate?.toIsoString(),
  };
}

/// 服务端活动水平枚举名 → [ActivityLevel]；未知/缺失 null。
ActivityLevel? activityLevelOf(String? name) {
  for (final level in ActivityLevel.values) {
    if (level.name == name) return level;
  }
  return null;
}

/// 服务端档案（U1 userView）→ 本地档案（`serverProfilePatch` 的逆解析）：
/// 跨设备登录/重装后本地未落盘时的下行回落（走查修复 v1.13.3：营养目标
/// provider 用它在本地快照缺失时按服务端档案重算，避免误显示「默认目标」
/// 提示）。进食障碍筛查敏感仅本地，无对应字段。
OnboardingProfile serverProfileOf(UserMeView me) {
  return OnboardingProfile(
    sex: switch (me.gender) {
      'male' => ProfileSex.male,
      'female' => ProfileSex.female,
      _ => null,
    },
    birthYear: me.birthYear,
    heightCm: me.heightCm,
    weightKg: me.weightKg,
    activityLevel: activityLevelOf(me.activityLevel),
    targetWeightKg: me.targetWeightKg,
    targetDate: parseLocalDate(me.targetDate),
  );
}

/// 服务端日期串（YYYY-MM-DD）→ LocalDate；非法串按未设置处理。
LocalDate? parseLocalDate(String? iso) {
  if (iso == null) return null;
  final parts = iso.split('-');
  if (parts.length != 3) return null;
  final y = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final d = int.tryParse(parts[2]);
  if (y == null || m == null || d == null) return null;
  return LocalDate(y, m, d);
}

/// 档案字段级合并：本地非空字段优先，缺失项回落服务端（重装/跨设备
/// 登录下行回落；走查修复 v1.13.3）。进食障碍筛查仅存本地，直接沿用。
OnboardingProfile mergeProfileWithServer(
  OnboardingProfile local,
  OnboardingProfile? remote,
) {
  if (remote == null) return local;
  return OnboardingProfile(
    sex: local.sex ?? remote.sex,
    birthYear: local.birthYear ?? remote.birthYear,
    heightCm: local.heightCm ?? remote.heightCm,
    weightKg: local.weightKg ?? remote.weightKg,
    activityLevel: local.activityLevel ?? remote.activityLevel,
    eatingDisorderScreening: local.eatingDisorderScreening,
    targetWeightKg: local.targetWeightKg ?? remote.targetWeightKg,
    targetDate: local.targetDate ?? remote.targetDate,
  );
}

/// U2 真实实现。网络、429、5xx 保留下轮重试；明确 400 将当前
/// payload 标记为失败退避，保留 dirty，手动重试或新编辑后才再发。
const _baseKey = '_planBase';

Map<String, Object?> planFields(OnboardingProfile value) => {
  'weightKg': value.weightKg,
  'targetWeightKg': value.targetWeightKg,
  'targetDate': value.targetDate?.toIsoString(),
};

bool planCollision(Map<String, Object?> patch, OnboardingProfile remote) {
  final base = patch[_baseKey];
  return planFields(remote).entries.any(
    (e) =>
        patch.containsKey(e.key) &&
        patch[e.key] != e.value &&
        (base is! Map || !base.containsKey(e.key) || base[e.key] != e.value),
  );
}

enum ProfileQueue { empty, pending, blocked, conflict }

// Only an acknowledged write can announce success. Discarding a draft
// and switching accounts also empty the queue.
final profileAckProvider = StateProvider<DateTime?>((ref) {
  ref.watch(authUserIdProvider);
  return null;
});
final recentProfileAckProvider = Provider.autoDispose<bool>((ref) {
  final ack = ref.watch(profileAckProvider);
  // The queue listener reads this receipt. Keep it independent of the
  // queue so refreshing both in one frame cannot re-enter this provider.
  if (ack == null) {
    return false;
  }
  final left = ack.add(const Duration(seconds: 5)).difference(DateTime.now());
  if (left <= Duration.zero) return false;
  final timer = Timer(left, () {
    if (ref.read(profileAckProvider) == ack) {
      ref.read(profileAckProvider.notifier).state = null;
    }
  });
  ref.onDispose(timer.cancel);
  return true;
});

final profileQueueProvider = Provider<ProfileQueue>((ref) {
  ref.watch(profileRevisionProvider);
  final uid = ref.watch(authUserIdProvider);
  if (uid == 'anonymous') return ProfileQueue.empty;
  final prefs = ref.watch(sharedPreferencesProvider);
  final raw = prefs.getString('profile_dirty_$uid');
  if (raw == null) return ProfileQueue.empty;
  if (prefs.getString('profile_failed_$uid') != raw) {
    return ProfileQueue.pending;
  }
  return prefs.getInt('profile_rejection_$uid') != 400 &&
          RemoteProfileSyncService.pendingPlan(prefs, uid) != null
      ? ProfileQueue.conflict
      : ProfileQueue.blocked;
});

final class RemoteProfileSyncService implements ProfileSyncService {
  RemoteProfileSyncService(
    this._patchMe,
    this._isLoggedIn,
    this._prefs,
    this._userId, {
    this.captureSession,
    this.canUploadProfile,
    this.onUploaded,
    this.onProfileAck,
    this.fetchProfile,
    this.onQueueChanged,
  });

  final void Function()? onUploaded;
  final void Function(String)? onProfileAck;
  final Future<UserMeView> Function()? fetchProfile;
  final void Function()? onQueueChanged;
  final bool Function()? canUploadProfile;
  void _filter(Map<String, Object?> patch) {
    if (canUploadProfile?.call() == false) {
      patch.removeWhere((key, _) => key != 'onboardingStatus');
    }
  }

  final SessionLease? Function()? captureSession;

  Future<void> _inSession(Future<void> Function() work) async {
    final lease = SessionLease.current ?? captureSession?.call();
    try {
      if (lease == null) {
        await work();
      } else {
        await lease.run(work);
      }
    } on SessionChangedException {
      // Keep the original account's dirty snapshot for its next session.
    }
  }

  final Future<UserMeView> Function(Map<String, Object?> patch) _patchMe;
  final bool Function() _isLoggedIn;
  final SharedPreferences _prefs;
  final String Function() _userId;

  static const String _dirtyPrefix = 'profile_dirty_';
  static const String _failedPrefix = 'profile_failed_';

  ApiException? _lastFailure;
  Future<void> submit(Map<String, Object?> patch) async {
    final uid = _userId();
    _markDirty(patch);
    _lastFailure = null;
    await flushDirty();
    if (_userId() != uid || !_isLoggedIn()) {
      throw const SessionChangedException();
    }
    if (_prefs.containsKey(_dirtyKey(uid))) {
      throw _lastFailure ?? const NetworkApiException();
    }
  }

  bool _flushRequested = false;
  Future<void>? _activeFlush;

  static Map<String, Object?>? pendingPlan(
    SharedPreferences prefs,
    String uid,
  ) {
    final raw = prefs.getString('profile_dirty_$uid');
    if (raw == null) return null;
    try {
      final patch = Map<String, Object?>.from(jsonDecode(raw) as Map);
      if (patch['expectedVersion'] is int) return patch;
    } on Object {
      return null;
    }
    return null;
  }

  static void discardPlan(SharedPreferences prefs, String uid) {
    final patch = pendingPlan(prefs, uid);
    if (patch == null) return;
    for (final key in [
      _baseKey,
      'expectedVersion',
      'weightKg',
      'targetWeightKg',
      'targetDate',
    ]) {
      patch.remove(key);
    }
    final settings = patch['settingsPrefs'];
    if (settings is Map) {
      settings.remove('weightPlan');
      if (settings.isEmpty) patch.remove('settingsPrefs');
    }
    if (patch.isEmpty) {
      unawaited(prefs.remove('profile_dirty_$uid'));
    } else {
      unawaited(prefs.setString('profile_dirty_$uid', jsonEncode(patch)));
    }
    unawaited(prefs.remove('profile_failed_$uid'));
  }

  static bool pendingTargetClear(SharedPreferences prefs, String uid) =>
      _pendingClear(prefs, uid, 'targetWeightKg');
  static bool pendingWeightClear(SharedPreferences prefs, String uid) =>
      _pendingClear(prefs, uid, 'weightKg');
  static bool _pendingClear(SharedPreferences prefs, String uid, String field) {
    final raw = prefs.getString('$_dirtyPrefix$uid');
    if (raw == null) return false;
    try {
      final patch = jsonDecode(raw);
      return patch is Map && patch.containsKey(field) && patch[field] == null;
    } on FormatException {
      return true;
    }
  }

  String _dirtyKey(String uid) => '$_dirtyPrefix$uid';
  String _failedKey(String uid) => '$_failedPrefix$uid';

  bool get hasSyncFailure {
    final uid = _userId();
    final failed = _prefs.getString(_failedKey(uid));
    return failed != null && failed == _prefs.getString(_dirtyKey(uid));
  }

  void _markDirty(Map<String, Object?> patch) {
    final uid = _userId();
    final key = _dirtyKey(uid);
    final raw = _prefs.getString(key);
    var existing = <String, Object?>{};
    if (raw != null) {
      try {
        existing = Map<String, Object?>.from(jsonDecode(raw) as Map);
      } on Object {
        // 新写入覆盖无法解析的旧快照。
      }
    }
    final merged = <String, Object?>{...existing, ...patch};
    if (existing[_baseKey] is Map &&
        patch[_baseKey] is Map &&
        existing['expectedVersion'] == patch['expectedVersion']) {
      merged[_baseKey] = {
        ...patch[_baseKey] as Map,
        ...existing[_baseKey] as Map,
      };
    }
    _filter(merged);
    unawaited(_prefs.setString(key, jsonEncode(merged)));
    unawaited(_prefs.remove(_failedKey(uid)));
    unawaited(_prefs.remove('profile_rejection_$uid'));
    onQueueChanged?.call();
  }

  @override
  void syncOnboardingCompleted({
    required OnboardingProfile? profile,
    required GoalAnswer? goal,
  }) {
    markDirtyAndTryFlush(<String, Object?>{
      'onboardingStatus': 'completed',
      if (profile != null) ...serverProfilePatch(profile),
      if (profile?.targetWeightKg != null)
        ...planMetadata(
          profile!.targetWeightKg,
          SharedPreferencesOnboardingStore(_prefs).loadTargetWeightSetAtUtc(),
        ),
      if (serverGoalOf(goal) != null) 'goal': serverGoalOf(goal),
    });
  }

  @override
  void syncOnboardingSkipped() {
    markDirtyAndTryFlush(const <String, Object?>{
      'onboardingStatus': 'skipped',
    });
  }

  @override
  void markDirtyAndTryFlush(Map<String, Object?> patch) {
    _markDirty(patch);
    if (!_isLoggedIn()) return;
    unawaited(flushDirty());
  }

  /// 手动解除 400 退避；不删除 dirty payload，直接按原内容重试。
  Future<void> retryFailedNow() => _inSession(() async {
    await _prefs.remove(_failedKey(_userId()));
    checkActiveSession();
    await flushDirty();
  });

  @override
  Future<void> flushDirty() {
    if (!_isLoggedIn()) return Future<void>.value();
    _flushRequested = true;
    final active = _activeFlush;
    if (active != null) return active;

    final future = _inSession(_drainFlush);
    _activeFlush = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_activeFlush, future)) _activeFlush = null;
      }),
    );
    return future;
  }

  Future<void> _drainFlush() async {
    while (_flushRequested) {
      checkActiveSession();
      _flushRequested = false;
      if (!_isLoggedIn()) return;
      final uid = _userId();
      if (uid == 'anonymous') continue;
      final key = _dirtyKey(uid);
      final failedKey = _failedKey(uid);
      var raw = _prefs.getString(key);
      if (raw == null) {
        final anonKey = _dirtyKey('anonymous');
        raw = _prefs.getString(anonKey);
        if (raw == null) continue;
        await _prefs.setString(key, raw);
        checkActiveSession();
        await _prefs.remove(anonKey);
        checkActiveSession();
      }

      final failedRaw = _prefs.getString(failedKey);
      if (failedRaw == raw) continue;
      if (failedRaw != null) await _prefs.remove(failedKey);
      checkActiveSession();

      final Map<String, Object?> patch;
      try {
        patch = Map<String, Object?>.from(jsonDecode(raw) as Map);
      } on Object {
        await _prefs.remove(key);
        checkActiveSession();
        await _prefs.remove(failedKey);
        continue;
      }
      _filter(patch);
      if (patch.isEmpty) {
        await _prefs.remove(key);
        checkActiveSession();
        await _prefs.remove(failedKey);
        continue;
      }

      try {
        // Local baseline must never reach the HTTP payload.
        final wire = Map<String, Object?>.of(patch)..remove(_baseKey);
        UserMeView me;
        try {
          me = await _patchMe(wire);
        } on BusinessApiException catch (error) {
          final fetch = fetchProfile;
          if (error.httpStatus != 409 ||
              fetch == null ||
              wire.keys.any(
                (key) => !const {
                  'expectedVersion',
                  'weightKg',
                  'targetWeightKg',
                  'targetDate',
                  'settingsPrefs',
                }.contains(key),
              ) ||
              patch[_baseKey] is! Map) {
            rethrow;
          }
          checkActiveSession();
          final fresh = await fetch();
          checkActiveSession();
          if (_prefs.getString(key) != raw ||
              !_isLoggedIn() ||
              _userId() != uid ||
              fresh.id != uid ||
              canUploadProfile?.call() == false) {
            continue;
          }
          if (fresh.version == null ||
              planCollision(patch, serverProfileOf(fresh))) {
            rethrow;
          }
          // One guarded retry only. A concurrent change can still reject it.
          me = await _patchMe({...wire, 'expectedVersion': fresh.version});
        }
        checkActiveSession();
        if (!_isLoggedIn() || _userId() != uid) return;
        if (me.id.isNotEmpty && me.id != uid) continue;
        if (_prefs.getString(key) == raw) {
          if (me.id == uid &&
              readSessionUserId(_prefs) == uid &&
              canUploadProfile?.call() != false &&
              me.version != null &&
              (patch.containsKey('targetWeightKg') ||
                  patch.containsKey('weightKg') ||
                  patch.containsKey('targetDate'))) {
            SharedPreferencesOnboardingStore(
              _prefs,
            ).acknowledgePlan(me.version!);
          }
          await _prefs.remove(key);
          checkActiveSession();
          if (_userId() == uid &&
              me.id == uid &&
              canUploadProfile?.call() != false &&
              patch.keys.any(
                const {
                  'weightKg',
                  'targetWeightKg',
                  'targetDate',
                  'birthYear',
                  'heightCm',
                  'gender',
                  'activityLevel',
                }.contains,
              )) {
            onProfileAck?.call(uid);
          }
          onQueueChanged?.call();
          onUploaded?.call();
          if (_prefs.getString(failedKey) == raw) {
            await _prefs.remove(failedKey);
          }
        }
      } on Object catch (e) {
        final error = toApiException(e);
        _lastFailure = error;
        if (error is BusinessApiException &&
            (error.httpStatus == 400 || error.httpStatus == 409)) {
          if (_prefs.getString(key) == raw) {
            await _prefs.setInt('profile_rejection_$uid', error.httpStatus);
            checkActiveSession();
            if (_prefs.getString(key) != raw) continue;
            await _prefs.setString(failedKey, raw);
            checkActiveSession();
            onQueueChanged?.call();
            if (error.httpStatus == 409) onUploaded?.call();
          }
          debugPrint('ProfileSyncService: 档案上行被拒绝，payload 已保留并进入退避 $error');
        } else {
          debugPrint('ProfileSyncService: 档案上行失败（保留脏标记，下轮重试） $error');
        }
      }
    }
  }
}

/// 在保持既有 fake 实现兼容的前提下暴露失败查询与手动重试。
extension ProfileSyncFailureRecovery on ProfileSyncService {
  bool get hasSyncFailure {
    final self = this;
    return self is RemoteProfileSyncService && self.hasSyncFailure;
  }

  Future<void> retryFailedNow() async {
    final self = this;
    if (self is RemoteProfileSyncService) await self.retryFailedNow();
  }
}

/// 同步服务 Provider（未登录 no-op；测试 override 为假实现断言调用）。
final profileSyncServiceProvider = Provider<ProfileSyncService>((ref) {
  final api = UserApi(ref.watch(apiDioProvider));
  return RemoteProfileSyncService(
    api.patchMe,
    () {
      try {
        return ref.read(authControllerProvider).status == AuthStatus.loggedIn;
      } on Object {
        return false; // 认证未装配的测试/演示环境按未登录处理
      }
    },
    ref.watch(sharedPreferencesProvider),
    () {
      try {
        return ref.read(authControllerProvider).userId ?? 'anonymous';
      } on Object {
        return 'anonymous';
      }
    },
    fetchProfile: api.getMe,
    onQueueChanged: () {
      if (ref
          .read(sharedPreferencesProvider)
          .containsKey('profile_dirty_${ref.read(authUserIdProvider)}')) {
        ref.read(profileAckProvider.notifier).state = null;
      }
      ref.read(profileRevisionProvider.notifier).state++;
    },
    onProfileAck: (uid) {
      if (ref.read(authUserIdProvider) == uid) {
        ref.read(profileAckProvider.notifier).state = DateTime.now();
      }
    },
    onUploaded: () => ref.invalidate(userMeProvider),
    canUploadProfile: () => ref.read(healthAllowedProvider),
    captureSession: () => SessionLease.capture(ref.read(apiDioProvider)),
  );
});
