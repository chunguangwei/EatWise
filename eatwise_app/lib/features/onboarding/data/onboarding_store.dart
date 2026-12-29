import 'dart:convert';

import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/fasting/domain/fasting_engine.dart';
import 'package:eatwise/features/fasting/domain/fasting_plan.dart';
import 'package:eatwise/features/fasting/domain/fasting_types.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 新手引导本地持久化（M1：进度本地保存可续答 / 方案与营养目标写入）。
///
/// 实现基于 shared_preferences（用户态键按 uid 命名空间隔离，旧全局键与
/// 匿名键迁移保留，见 D-20 同步策略）。所有读取为同步（SharedPreferences
/// 内存缓存），写入为 fire-and-forget（失败不阻断引导主流程〔假设〕）。

/// 问卷进度（可续答）。
final class QuizProgress {
  const QuizProgress({required this.answers, required this.currentStep});

  /// 已作答答案（question.name → option.name）。
  final Map<String, String> answers;

  /// 当前题号下标（0-based）。
  final int currentStep;

  static QuizProgress fromJson(Map<String, dynamic> json) {
    return QuizProgress(
      answers: (json['answers']! as Map<String, dynamic>).cast(),
      currentStep: json['currentStep']! as int,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'answers': answers,
    'currentStep': currentStep,
  };
}

/// 一键启动写入的方案快照（M1 功能点 4 + M2 引擎初始化结果）。
final class ActivePlanSnapshot {
  const ActivePlanSnapshot({
    required this.plan,
    required this.initialState,
    required this.startedAtUtc,
    this.targetUtc,
    this.attributionDate,
  });

  /// 用户选定方案（M2 [FastingPlan]，窗口为本地墙钟表达）。
  final FastingPlan plan;

  /// 启动时刻经 `resolveState` 重算的应用级状态名（如 `fasting`）。
  final String initialState;

  /// 倒计时目标锚点（UTC epoch 秒，见 [FastingSnapshot.targetUtc]）。
  final int? targetUtc;

  /// 归属日预览（ISO 日期，见 [FastingSnapshot.attributionPreview]）。
  final String? attributionDate;

  /// 启动时刻（UTC epoch 秒）。
  final int startedAtUtc;

  static ActivePlanSnapshot fromJson(Map<String, dynamic> json) {
    return ActivePlanSnapshot(
      plan: FastingPlan(
        id: json['planId']! as String,
        eatStartMinutes: json['eatStartMinutes']! as int,
        eatEndMinutes: json['eatEndMinutes']! as int,
      ),
      initialState: json['initialState']! as String,
      targetUtc: json['targetUtc'] as int?,
      attributionDate: json['attributionDate'] as String?,
      startedAtUtc: json['startedAtUtc']! as int,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'planId': plan.id,
    'eatStartMinutes': plan.eatStartMinutes,
    'eatEndMinutes': plan.eatEndMinutes,
    'initialState': initialState,
    'targetUtc': targetUtc,
    'attributionDate': attributionDate,
    'startedAtUtc': startedAtUtc,
  };
}

/// 每日营养目标快照（D-04 计算结果落地）。
final class NutritionGoalSnapshot {
  const NutritionGoalSnapshot({
    required this.targetKcal,
    required this.proteinG,
    required this.carbG,
    required this.fatG,
    required this.usedFallback,
    required this.configVersion,
    this.weeklyRateKg,
    this.weightLossClamped = false,
    this.reachDate,
  });

  final int targetKcal;
  final int proteinG;
  final int carbG;
  final int fatG;

  /// 是否走了 D-04 兜底（驱动「补全资料」引导）。
  final bool usedFallback;
  final String configVersion;

  /// 阶段 B：缺口法周减重速率（kg/周；非缺口法为 null）。
  final double? weeklyRateKg;

  /// 阶段 B：原始速率超安全上限被夹取（UI 提示「已按安全上限调整」）。
  final bool weightLossClamped;

  /// 阶段 B：预计达成日期（ISO yyyy-MM-dd；非缺口法为 null）。
  final String? reachDate;

  static NutritionGoalSnapshot fromJson(Map<String, dynamic> json) {
    return NutritionGoalSnapshot(
      targetKcal: json['targetKcal']! as int,
      proteinG: json['proteinG']! as int,
      carbG: json['carbG']! as int,
      fatG: json['fatG']! as int,
      usedFallback: json['usedFallback']! as bool,
      configVersion: json['configVersion']! as String,
      weeklyRateKg: (json['weeklyRateKg'] as num?)?.toDouble(),
      weightLossClamped: json['weightLossClamped'] as bool? ?? false,
      reachDate: json['reachDate'] as String?,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'targetKcal': targetKcal,
    'proteinG': proteinG,
    'carbG': carbG,
    'fatG': fatG,
    'usedFallback': usedFallback,
    'configVersion': configVersion,
    if (weeklyRateKg != null) 'weeklyRateKg': weeklyRateKg,
    'weightLossClamped': weightLossClamped,
    if (reachDate != null) 'reachDate': reachDate,
  };
}

/// 存储抽象（测试可换内存实现）。
abstract interface class OnboardingStore {
  bool get isOnboardingCompleted;
  void markOnboardingCompleted();

  QuizProgress? loadQuizProgress();
  void saveQuizProgress(QuizProgress progress);
  void clearQuizProgress();

  ActivePlanSnapshot? loadActivePlan();
  void saveActivePlan(ActivePlanSnapshot snapshot);

  /// 待生效方案（T12，D-06：换方案次日 0:00 本地生效）。
  PendingPlan? loadPendingPlan();
  void savePendingPlan(PendingPlan pending);
  void clearPendingPlan();

  NutritionGoalSnapshot? loadNutritionGoal();
  void saveNutritionGoal(NutritionGoalSnapshot snapshot);

  /// 档案采集（阶段 A：D-18 敏感信息，可跳过/留空；空档案按未采集处理）。
  OnboardingProfile? loadProfile();
  void saveProfile(OnboardingProfile profile);

  /// 减重目标设定锚点（UTC epoch 秒；v1.16.2——首页「第 N 周」的口径起点）。
  ///
  /// 由 [saveProfile] 维护：首次设定 targetWeightKg 时落锚；后续保存目标值
  /// 不变则保留；目标值变更重置为保存时刻；目标被清空/档案清空时移除。
  /// **不随断食方案变更重置**（此前周数按方案 startedAtUtc 算，换方案即
  /// 回第 1 周，与连胜口径错位——wcg 走查「连续 12 天却第 1 周」）。
  int? loadTargetWeightSetAtUtc();
}

/// 当前会话 uid 的同步缓存，供未直接注入认证状态的本地存储使用。
const String sessionUserIdPreferenceKey = 'auth.currentUserId';

String readSessionUserId(SharedPreferences prefs) {
  return prefs.getString(sessionUserIdPreferenceKey) ?? 'anonymous';
}

void writeSessionUserId(SharedPreferences prefs, String? userId) {
  if (userId == null || userId == 'anonymous') {
    prefs.remove(sessionUserIdPreferenceKey);
  } else {
    prefs.setString(sessionUserIdPreferenceKey, userId);
  }
}

/// SharedPreferences 实现。所有用户态键按 uid 隔离；旧全局键与匿名键
/// 在首次进入对应命名空间时迁移，已登录侧已有值时不覆盖。
final class SharedPreferencesOnboardingStore implements OnboardingStore {
  SharedPreferencesOnboardingStore(
    this._prefs, {
    int Function()? nowUtc,
    String Function()? userId,
  }) : _nowUtc =
           nowUtc ??
           (() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000),
       _userId = userId ?? (() => readSessionUserId(_prefs));

  static const String _keyCompleted = 'onboarding.completed';
  static const String _keyQuizProgress = 'onboarding.quizProgress';
  static const String _keyActivePlan = 'onboarding.activePlan';
  static const String _keyPendingPlan = 'onboarding.pendingPlan';
  static const String _keyNutritionGoal = 'onboarding.nutritionGoal';
  static const String _keyProfile = 'onboarding.profile';
  static const String _keyTargetWeightSetAt = 'onboarding.targetWeightSetAtUtc';
  static const List<String> _userKeys = <String>[
    _keyCompleted,
    _keyQuizProgress,
    _keyActivePlan,
    _keyPendingPlan,
    _keyNutritionGoal,
    _keyProfile,
    _keyTargetWeightSetAt,
  ];

  final SharedPreferences _prefs;
  final String Function() _userId;
  String? _scopedUserId;

  /// 减重锚点写入时钟（测试注入假时钟）。
  final int Function() _nowUtc;

  String _key(String base) {
    _ensureScope();
    return '$base.${_scopedUserId!}';
  }

  void _ensureScope() {
    final uid = _userId();
    if (uid == _scopedUserId) return;
    _scopedUserId = uid;
    for (final base in _userKeys) {
      _move(base, base, '$base.$uid');
      if (uid != 'anonymous') {
        _move(base, '$base.anonymous', '$base.$uid');
      }
    }
  }

  void _move(String base, String source, String target) {
    if (source == target || !_prefs.containsKey(source)) return;
    if (base == _keyCompleted && _prefs.getBool(source) == true) {
      _prefs.setBool(target, true);
    } else if (!_prefs.containsKey(target)) {
      final value = _prefs.get(source);
      if (value is String) {
        _prefs.setString(target, value);
      } else if (value is bool) {
        _prefs.setBool(target, value);
      } else if (value is int) {
        _prefs.setInt(target, value);
      }
    }
    _prefs.remove(source);
  }

  @override
  bool get isOnboardingCompleted =>
      _prefs.getBool(_key(_keyCompleted)) ?? false;

  @override
  void markOnboardingCompleted() {
    _prefs.setBool(_key(_keyCompleted), true);
  }

  @override
  QuizProgress? loadQuizProgress() =>
      _readJson(_keyQuizProgress, QuizProgress.fromJson);

  @override
  void saveQuizProgress(QuizProgress progress) {
    _prefs.setString(_key(_keyQuizProgress), jsonEncode(progress.toJson()));
  }

  @override
  void clearQuizProgress() {
    _prefs.remove(_key(_keyQuizProgress));
  }

  @override
  ActivePlanSnapshot? loadActivePlan() =>
      _readJson(_keyActivePlan, ActivePlanSnapshot.fromJson);

  @override
  void saveActivePlan(ActivePlanSnapshot snapshot) {
    _prefs.setString(_key(_keyActivePlan), jsonEncode(snapshot.toJson()));
  }

  @override
  PendingPlan? loadPendingPlan() =>
      _readJson(_keyPendingPlan, _pendingPlanFromJson);

  @override
  void savePendingPlan(PendingPlan pending) {
    _prefs.setString(
      _key(_keyPendingPlan),
      jsonEncode(<String, dynamic>{
        'planId': pending.plan.id,
        'eatStartMinutes': pending.plan.eatStartMinutes,
        'eatEndMinutes': pending.plan.eatEndMinutes,
        'effectiveDate': pending.effectiveDate.toIsoString(),
        'effectiveUtc': pending.effectiveUtc,
      }),
    );
  }

  @override
  void clearPendingPlan() {
    _prefs.remove(_key(_keyPendingPlan));
  }

  static PendingPlan _pendingPlanFromJson(Map<String, dynamic> json) {
    final parts = (json['effectiveDate']! as String).split('-');
    return PendingPlan(
      plan: FastingPlan(
        id: json['planId']! as String,
        eatStartMinutes: json['eatStartMinutes']! as int,
        eatEndMinutes: json['eatEndMinutes']! as int,
      ),
      effectiveDate: LocalDate(
        int.parse(parts[0]),
        int.parse(parts[1]),
        int.parse(parts[2]),
      ),
      effectiveUtc: json['effectiveUtc']! as int,
    );
  }

  @override
  NutritionGoalSnapshot? loadNutritionGoal() =>
      _readJson(_keyNutritionGoal, NutritionGoalSnapshot.fromJson);

  @override
  void saveNutritionGoal(NutritionGoalSnapshot snapshot) {
    _prefs.setString(_key(_keyNutritionGoal), jsonEncode(snapshot.toJson()));
  }

  @override
  OnboardingProfile? loadProfile() =>
      _readJson(_keyProfile, OnboardingProfile.fromJson);

  @override
  void saveProfile(OnboardingProfile profile) {
    if (!profile.hasAnyData) {
      _prefs.remove(_key(_keyProfile)); // 空档案按未采集处理（走兜底）
      _prefs.remove(_key(_keyTargetWeightSetAt));
      return;
    }
    if (profile.targetWeightKg != null) {
      final prev = loadProfile();
      if (!samePlanTarget(prev?.targetWeightKg, profile.targetWeightKg)) {
        _prefs.setInt(_key(_keyTargetWeightSetAt), _nowUtc());
      }
    } else {
      _prefs.remove(_key(_keyTargetWeightSetAt));
    }
    _prefs.setString(_key(_keyProfile), jsonEncode(profile.toJson()));
  }

  // 下行绝不能把首次在本机读取的时间当作计划开始时间。
  void restorePlan(OnboardingProfile profile, int? anchor, int version) {
    if (profile != loadProfile()) {
      saveProfile(profile);
      _prefs.remove(_key(_keyNutritionGoal));
    }
    final key = _key(_keyTargetWeightSetAt);
    if (anchor == null) {
      _prefs.remove(key);
    } else {
      _prefs.setInt(key, anchor);
    }
    _prefs.setInt(_key('onboarding.planVersion'), version);
  }

  // PATCH 已确认后立即设下版本下限，避免旧 GET 在下一轮读取前回滚档案。
  void acknowledgePlan(int version) {
    if (version > planVersion) {
      _prefs.setInt(_key('onboarding.planVersion'), version);
    }
  }

  int get planVersion => _prefs.getInt(_key('onboarding.planVersion')) ?? -1;

  @override
  int? loadTargetWeightSetAtUtc() => _prefs.getInt(_key(_keyTargetWeightSetAt));

  T? _readJson<T>(String base, T Function(Map<String, dynamic>) decode) {
    final raw = _prefs.getString(_key(base));
    if (raw == null) return null;
    try {
      return decode(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null; // 本地数据损坏按无进度处理（防御）
    }
  }
}

/// 内存实现（单元/组件测试用）。
final class InMemoryOnboardingStore implements OnboardingStore {
  InMemoryOnboardingStore({int Function()? nowUtc})
    : _nowUtc =
          nowUtc ??
          (() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000);

  bool _completed = false;
  QuizProgress? _progress;
  ActivePlanSnapshot? _plan;
  PendingPlan? _pending;
  NutritionGoalSnapshot? _goal;
  OnboardingProfile? _profile;
  int? _targetWeightSetAt;

  /// 减重锚点写入时钟（测试注入假时钟）。
  final int Function() _nowUtc;

  @override
  bool get isOnboardingCompleted => _completed;

  @override
  void markOnboardingCompleted() => _completed = true;

  @override
  QuizProgress? loadQuizProgress() => _progress;

  @override
  void saveQuizProgress(QuizProgress progress) => _progress = progress;

  @override
  void clearQuizProgress() => _progress = null;

  @override
  ActivePlanSnapshot? loadActivePlan() => _plan;

  @override
  void saveActivePlan(ActivePlanSnapshot snapshot) => _plan = snapshot;

  @override
  PendingPlan? loadPendingPlan() => _pending;

  @override
  void savePendingPlan(PendingPlan pending) => _pending = pending;

  @override
  void clearPendingPlan() => _pending = null;

  @override
  NutritionGoalSnapshot? loadNutritionGoal() => _goal;

  @override
  void saveNutritionGoal(NutritionGoalSnapshot snapshot) => _goal = snapshot;

  @override
  OnboardingProfile? loadProfile() => _profile;

  @override
  void saveProfile(OnboardingProfile profile) {
    if (!profile.hasAnyData) {
      _profile = null;
      _targetWeightSetAt = null;
      return;
    }
    if (profile.targetWeightKg != null) {
      if (_targetWeightSetAt == null ||
          !samePlanTarget(_profile?.targetWeightKg, profile.targetWeightKg)) {
        _targetWeightSetAt = _nowUtc();
      }
    } else {
      _targetWeightSetAt = null;
    }
    _profile = profile;
  }

  @override
  int? loadTargetWeightSetAtUtc() => _targetWeightSetAt;
}
