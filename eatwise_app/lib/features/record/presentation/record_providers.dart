import 'dart:async';

import 'package:eatwise/core/llm/ondevice/ondevice_model_manager.dart';
import 'package:eatwise/core/llm/ondevice/ondevice_providers.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/providers.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/features/fasting/data/fasting_plan_sync.dart';
import 'package:eatwise/features/fasting/data/remote_fasting_record_sync.dart';
import 'package:eatwise/features/health/application/exercise_log_providers.dart'
    show exerciseLogSyncProvider;
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/moderation/application/moderation_controller.dart'
    show adminPendingAlertSyncProvider;
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/record/application/pending_sync.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_providers.dart';
import 'package:eatwise/features/record/data/anonymous_data_migrator.dart';
import 'package:eatwise/features/record/data/daily_nutrition_cache_repair.dart';
import 'package:eatwise/features/record/data/food_search_remote.dart';
import 'package:eatwise/features/record/data/record_remote.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/data/record_sync_engine.dart';
import 'package:eatwise/features/record/data/remote_record_sync.dart';
import 'package:eatwise/features/record/data/remote_water_log_sync.dart';
import 'package:eatwise/features/record/data/water_log_repository.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/recognition/data/food_recognition_service.dart';
import 'package:eatwise/features/record/recognition/data/frequent_foods.dart';
import 'package:eatwise/features/record/recognition/data/ondevice_asr_service.dart';
import 'package:eatwise/features/record/recognition/data/ondevice_food_recognition_service.dart';
import 'package:eatwise/features/record/recognition/data/ondevice_free_text_meal_service.dart';
import 'package:eatwise/features/record/recognition/data/ondevice_label_ocr_service.dart';
import 'package:eatwise/features/record/recognition/data/photo_picker_gateway.dart';
import 'package:eatwise/features/record/recognition/domain/engine_availability.dart';
import 'package:eatwise/features/record/recognition/voice/audio_recorder_gateway.dart';
import 'package:eatwise/features/record/recognition/voice/speech_gateway.dart';
import 'package:eatwise/features/record/recognition/voice/voice_text_parser.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:eatwise/features/reports/data/remote_weight_log_sync.dart';
import 'package:eatwise/features/settings/application/settings_prefs_sync.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart'
    show currentUserIdProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

/// 记录同步远程端（M7 真实 REST 实现；测试 override 为 FakeRecordRemote）。
final Provider<RecordRemote> recordRemoteProvider = Provider<RecordRemote>((
  ref,
) {
  return RemoteRecordSync(
    dio: ref.watch(apiDioProvider),
    location: tz.local,
    locationResolver: () => tz.local,
  );
});

/// M3 记录仓库。
///
/// 〔集成说明〕时区用 `tz.local`，需启动时初始化 timezone 数据库
/// （见 M2 计时模块既有做法）。
/// userId 与读取侧（nutrition_data_controller / reports_controller）
/// 同口径取 [currentUserIdProvider]：登录取真实 userId，未登录
/// anonymous；否则登录用户写入落 anonymous、读取按真实 userId 查空
/// （v1.1.1 走查 R2：数据页当日信号灯/7 日趋势恒空）。
final Provider<RecordRepository> recordRepositoryProvider =
    Provider<RecordRepository>((ref) {
      final repo = RecordRepository(
        canUpload: () => ref.read(healthAllowedProvider),
        db: ref.watch(appDatabaseProvider),
        remote: ref.watch(recordRemoteProvider),
        location: tz.local,
        locationResolver: () => tz.local,
        userId: ref.watch(currentUserIdProvider),
      );
      ref.onDispose(() => unawaited(repo.dispose()));
      return repo;
    });

typedef RecordEntryWriter = Future<FoodEntry> Function(RecordDraft draft);

final photoMealEntryWriterProvider = Provider<RecordEntryWriter>((ref) {
  return ref.watch(recordRepositoryProvider).addEntry;
});

/// Editor state follows the repository lifetime, even if the tab isn't mounted.
/// Rebuilding a repository invalidates all inputs, including same-UID relogin.
StateProvider<T> _editorField<T>(T initial) => StateProvider<T>((ref) {
  ref.watch(recordRepositoryProvider);
  return initial;
});

/// 搜索关键词（食物搜索输入框）。
final recordComposingProvider = _editorField<bool>(false);

final recordSearchQueryProvider = _editorField<String>('');

/// 搜索框预填/对焦请求（拍照识别降级对话框的「手动搜索」出口）：
/// 非 null 即请求——非空串预填进搜索框并同步 [recordSearchQueryProvider]，
/// 空串仅对焦；消费方（RecordPage）处理完须复位 null。
final recordSearchPrefillProvider = _editorField<String?>(null);

/// 食物搜索（D-16）：本地优先 + 远端 K1 补充（远端结果合入本地缓存）；
/// dio 不可用/远端失败时静默降级为纯本地 drift 双语搜索。
final Provider<RemoteFoodSearch> remoteFoodSearchProvider =
    Provider<RemoteFoodSearch>((ref) {
      return RemoteFoodSearch(
        dio: ref.watch(apiDioProvider),
        db: ref.watch(recordRepositoryProvider).db,
        userId: ref.watch(currentUserIdProvider),
      );
    });

/// 双语食物搜索结果（D-15/D-16）——stale-while-revalidate：
/// 本地命中立即推（9.2k 行四列 LIKE 全表实测 <7ms，无需索引），远端补充
/// 200ms 防抖后追加。常驻流：查询变化只推新数据事件、不重建流（riverpod
/// 依赖变更会让 state 回退 AsyncLoading——`ref.listen` 规避，旧结果全程
/// 留在屏上，杜绝「每敲一键闪一次转圈/空态」）；generation 计数丢弃过期
/// 远端响应。空查询零网络请求（今日列表走 [todayEntriesProvider]）。
final StreamProvider<List<Food>> recordFoodSearchProvider =
    StreamProvider<List<Food>>((ref) {
      final controller = StreamController<List<Food>>();
      var generation = 0;
      void runQuery(String rawQuery) {
        final query = rawQuery.trim();
        final gen = ++generation;
        unawaited(() async {
          final repo = ref.read(recordRepositoryProvider);
          try {
            final local = await repo.searchFoods(query);
            if (gen != generation) return; // 已被更新的输入作废
            controller.add(local);
            if (query.isEmpty || ref.read(recordComposingProvider)) return;
            await Future<void>.delayed(const Duration(milliseconds: 200));
            if (gen != generation) return;
            try {
              final merged = await ref
                  .read(remoteFoodSearchProvider)
                  .search(query);
              if (gen == generation) controller.add(merged);
            } on Object {
              // 远端不可用（网络层未装配/离线/超时）：保留已出的本地结果。
            }
          } on Object {
            // 本地查询异常：保留旧结果（不推事件）。
          }
        }());
      }

      // listen 而非 watch：查询变化不重建本流（AsyncValue 不回退 loading，
      // 旧结果在屏）；repo/userId 切换时同样按最新值重查。
      ref.listen(
        recordSearchQueryProvider,
        (previous, next) => runQuery(next),
        fireImmediately: true,
      );
      ref.listen(recordComposingProvider, (previous, next) {
        runQuery(ref.read(recordSearchQueryProvider));
      });
      ref.listen(recordRepositoryProvider, (previous, next) {
        // Stale-while-revalidate is only safe inside one account.
        controller.add(const []);
        runQuery(ref.read(recordSearchQueryProvider));
      });
      ref.onDispose(() {
        generation++;
        unawaited(controller.close());
      });
      return controller.stream;
    });

/// 记录同步引擎（启动/登录成功后 syncNow：先上行 pending 再增量下行，
/// 下行后拉「我的贡献」应用审核状态迁移）。
final Provider<RecordSyncEngine> recordSyncEngineProvider =
    Provider<RecordSyncEngine>((ref) {
      final engine = RecordSyncEngine(
        repository: ref.watch(recordRepositoryProvider),
        prefs: ref.watch(sharedPreferencesProvider),
        waterSync: ref.watch(waterLogSyncProvider),
        customFoodSync: ref.watch(customFoodRepositoryProvider),
        weightSync: ref.watch(weightLogSyncProvider),
        weightStore: ref.watch(weightLogStoreProvider),
        contributionReviewSync: ref.watch(contributionReviewSyncProvider),
        adminPendingAlertSync: ref.watch(adminPendingAlertSyncProvider),
        exerciseSync: ref.watch(exerciseLogSyncProvider),
        fastingRecordSync: ref.watch(fastingRecordSyncProvider),
        planSync: ref.watch(fastingPlanSyncProvider),
        profileSync: ref.watch(profileSyncServiceProvider),
        settingsPrefsSync: ref.watch(settingsPrefsSyncProvider),
        cacheRepair: ref.watch(dailyNutritionCacheRepairProvider),
        anonymousMigrator: ref.watch(anonymousDataMigratorProvider),
        // 占位食物行补名成功 → 失效名称缓存（今日记录 entryFoodProvider
        // 家族 / 搜索结果常驻流），UI 立即显示真名。
        onFoodsBackfilled: () {
          ref.invalidate(entryFoodProvider);
          ref.invalidate(recordFoodSearchProvider);
        },
      );
      ref.onDispose(engine.dispose);
      return engine;
    });

/// 匿名 → 登录数据换挂迁移器（审计#1；挂 recordSyncEngineProvider，
/// 登录态首轮 syncNow 执行一次，prefs 标记幂等）。
final Provider<AnonymousDataMigrator> anonymousDataMigratorProvider =
    Provider<AnonymousDataMigrator>((ref) {
      return AnonymousDataMigrator(
        db: ref.watch(appDatabaseProvider),
        prefs: ref.watch(sharedPreferencesProvider),
      );
    });

/// 每日聚合缓存回填修复（v1.12.5 走查盲区；挂 recordSyncEngineProvider
/// 每轮 syncNow 后执行，纯本地后台扫描）。
final Provider<DailyNutritionCacheRepair> dailyNutritionCacheRepairProvider =
    Provider<DailyNutritionCacheRepair>((ref) {
      return DailyNutritionCacheRepair(db: ref.watch(appDatabaseProvider));
    });

/// 当前选中的食物（确认前可修改份量）。
final recordSelectedFoodProvider = _editorField<Food?>(null);

/// 份量输入（克，字符串原样持有以便编辑中校验）。
final recordAmountTextProvider = _editorField<String>('100');

/// The visible detail sheet takes precedence over the background editor.
typedef FoodPreview = ({Food food, String amount});
final detailPreviewProvider = _editorField<FoodPreview?>(null);
final activeFoodPreviewProvider = Provider<FoodPreview?>((ref) {
  final detail = ref.watch(detailPreviewProvider);
  if (detail != null) return detail;
  final food = ref.watch(recordSelectedFoodProvider);
  return food == null
      ? null
      : (food: food, amount: ref.watch(recordAmountTextProvider));
});

/// 份量修改实时重算的营养预览（US-3.1）。
final Provider<NutritionSnapshot?> recordDraftNutritionProvider =
    Provider<NutritionSnapshot?>((ref) {
      final food = ref.watch(recordSelectedFoodProvider);
      if (food == null) return null;
      final amount = parseFoodAmount(ref.watch(recordAmountTextProvider));
      if (amount == null || amount <= 0) return null;
      return NutritionSnapshot.forAmount(food, amount);
    });

final recordUploadFeedbackProvider =
    StreamProvider.autoDispose<({int retry, int sending})>((ref) {
      return ref.watch(recordRepositoryProvider).watchUploadFeedback();
    });

/// 「待同步 N 条」计数流（§4.1 记录页顶部信息条）。
final StreamProvider<int> recordPendingCountProvider = StreamProvider<int>((
  ref,
) {
  return ref.watch(recordRepositoryProvider).watchPendingCount();
});

/// 本次入账选择的餐次（薄荷走查优化点 2；null = 未手动选择，
/// 确认时按当前时间智能预判，入账/关闭结果卡后复位）。
final recordMealTypeProvider = _editorField<MealType?>(null);

/// 今日有效记录流（优化点 2：记录页「今日记录」餐次分组列表数据源）。
final StreamProvider<List<FoodEntry>> todayEntriesProvider =
    StreamProvider<List<FoodEntry>>((ref) {
      ref.watch(localDayProvider);
      final now = ref.read(localDayClockProvider)();
      final repo = ref.watch(recordRepositoryProvider);
      // 「今日」与写入侧同口径（repo.location），跨午夜由 localDayProvider 重建。
      return repo.db.foodEntryDao.watchEntriesForDate(
        repo.userId,
        repo.localDateKeyOf(now),
      );
    });

/// 记录条目食物查询（今日记录列表行展示食物名用；按 foodId 缓存）。
final FutureProviderFamily<Food?, String> entryFoodProvider =
    FutureProvider.family<Food?, String>((ref, foodId) {
      final repo = ref.watch(recordRepositoryProvider);
      return repo.db.foodDao.getById(foodId, ownerUserId: repo.userId);
    });

/// 今日聚合缓存流（本地预估，§2.6；角标注明「待云端校准」）。
final StreamProvider<DailyNutritionCache?> recordTodayNutritionProvider =
    StreamProvider<DailyNutritionCache?>((ref) {
      ref.watch(localDayProvider);
      final now = ref.read(localDayClockProvider)();
      return ref.watch(recordRepositoryProvider).watchDailyNutrition(now);
    });

// ---- M3 三入口（拍照识别 / 语音录入 / 常吃复用，PRD M3 / D-16） ----

/// 本次入账的录入方式（四入口各自写入；手动搜索为默认；扫码记见
/// features/record/barcode/）。
final recordEntrySourceProvider = _editorField<EntrySource>(EntrySource.manual);

/// All single-food entry points reset the same fields. Only manual drafts
/// explicitly restored by the editor can inherit a previous portion or meal.
void setRecordDraft(
  WidgetRef ref,
  Food food,
  EntrySource source, {
  String amount = '',
  MealType? meal,
}) {
  ref.read(recordSelectedFoodProvider.notifier).state = food;
  ref.read(recordAmountTextProvider.notifier).state = amount;
  ref.read(recordMealTypeProvider.notifier).state = meal;
  ref.read(recordLowConfidenceProvider.notifier).state = false;
  ref.read(recordEntrySourceProvider.notifier).state = source;
}

void clearRecordDraft(WidgetRef ref) {
  ref.read(recordSelectedFoodProvider.notifier).state = null;
  ref.read(recordAmountTextProvider.notifier).state = '';
  ref.read(recordMealTypeProvider.notifier).state = null;
  ref.read(recordLowConfidenceProvider.notifier).state = false;
  ref.read(recordEntrySourceProvider.notifier).state = EntrySource.manual;
}

/// 结果卡是否标「请确认」（拍照低置信度，PRD M3 异常与边界）。
final recordLowConfidenceProvider = _editorField<bool>(false);

/// 拍照/相册取图（生产 ImagePicker；测试 override 为 fake）。
final Provider<PhotoPickerGateway> photoPickerGatewayProvider =
    Provider<PhotoPickerGateway>((ref) => ImagePickerPhotoGateway());

/// 读取可选 SharedPreferences（未装配时返回 null，仅内存生效）。
SharedPreferences? _tryPrefs(Ref ref) {
  try {
    return ref.read(sharedPreferencesProvider);
  } on Object {
    return null;
  }
}

/// 系统 ASR 设备级「已坏」记忆（prefs 持久化，按设备不按用户）：
/// 无 GMS ROM 上系统 ASR 每次必败，首次致命错误/静默超时后记为 broken，
/// 之后点「语音记」直达端侧录音面板/引擎引导卡，不再走系统听写白等 6s。
/// 清除途径：端侧转写也失败时自动重置（端侧同样不可靠 → 回系统路径再试，
/// 避免永久钉死在端侧路径）。
final systemAsrBrokenProvider =
    StateNotifierProvider<SystemAsrBrokenController, bool>(
      (ref) => SystemAsrBrokenController(_tryPrefs(ref)),
    );

/// [systemAsrBrokenProvider] 的控制器（读 prefs 初始值，写时持久化）。
final class SystemAsrBrokenController extends StateNotifier<bool> {
  SystemAsrBrokenController(this._prefs)
    : super(_prefs?.getBool(_key) ?? false);

  static const String _key = 'settings.systemAsrBroken';

  final SharedPreferences? _prefs;

  /// 标记/清除系统 ASR 不可用（写 prefs，设备级）。
  void setBroken(bool broken) {
    state = broken;
    _prefs?.setBool(_key, broken);
  }
}

/// AI 引擎引导卡「先手动搜索」会话内抑制位（内存态，不持久化：
/// 用户明确选择手动路径后，本次会话各识别入口不再弹引导卡）。
final StateProvider<bool> aiEngineGuideDismissedProvider = StateProvider<bool>(
  (ref) => false,
);

/// 引擎可用性探测函数（默认实现绑 ref：端侧开关开且磁盘就绪，或用户
/// 自配 API 配置完整；装配缺省/插件异常按不可用计，不误判为可用）。
/// 测试 override 注入固定三态。
final Provider<Future<AiEngineAvailability> Function()>
aiEngineAvailabilityFnProvider = Provider((ref) {
  return () async {
    bool onDeviceReady;
    try {
      onDeviceReady =
          ref.read(onDeviceAiEnabledProvider) &&
          await ref.read(onDeviceModelManagerProvider).isReady();
    } on Object {
      onDeviceReady = false;
    }
    bool apiConfigured;
    try {
      final config = (await ref.read(llmConfigStoreProvider).read())
          ?.effective();
      apiConfigured = config != null && config.isComplete;
    } on Object {
      apiConfigured = false;
    }
    return aiEngineAvailabilityOf(
      onDeviceReady: onDeviceReady,
      userApiConfigured: apiConfigured,
    );
  };
});

/// 引导卡路由出口（默认深链 /settings/ai-model——端侧模型卡与自定义
/// API 配置同页；测试 override 断言导航目标，不依赖 go_router 装配）。
final Provider<void Function(BuildContext, AiEngineGuideTarget)>
aiEngineGuideNavigatorProvider = Provider((ref) {
  return (BuildContext context, AiEngineGuideTarget target) =>
      context.push('/settings/ai-model');
});

/// 端侧识别能力是否可用（三服务共用判定：拍照识别/营养表 OCR/自由记/运动
/// 截图识别）：开关开且（快照明确 ready 或快照未出首帧——冷启动窗口期乐观，
/// 真实就绪由服务内部 load 把关：模型真未下载 → load 抛缺失 → 各服务按自身
/// 降级路径处理，与 stub/回落同一兜底）。快照已出且未就绪 → false。
bool onDeviceRecognitionActive(Ref ref) {
  return onDeviceRecognitionActiveFor(
    ref.watch(onDeviceAiEnabledProvider),
    ref.watch(onDeviceModelSnapshotProvider),
  );
}

/// [onDeviceRecognitionActive] 的核心判定（纯函数）：WidgetRef 与 Ref
/// 在 riverpod 2.6 无公共父类，调用侧各自读值后走这里。
bool onDeviceRecognitionActiveFor(
  bool enabled,
  AsyncValue<OnDeviceModelSnapshot> snapshotAsync,
) {
  if (!enabled) return false;
  return switch (snapshotAsync) {
    AsyncData(:final value) => value.status == OnDeviceModelStatus.ready,
    // 快照未出（冷启动 refresh 进行中）：乐观按就绪。
    _ => true,
  };
}

/// 拍照识别服务（D-16）。端侧小模型开关启用且模型已下载 → Gemma4-E2B
/// 视觉识别（[OnDeviceFoodRecognitionService]）；否则保留**远端 stub**
/// （服务端识别端点未实现，任何输入都返回 RecognitionUnavailable → UI
/// 走手动搜索兜底）。〔待外部确认：第三方食物识别 API 选型 M0 定〕
final Provider<FoodRecognitionService> foodRecognitionServiceProvider =
    Provider<FoodRecognitionService>((ref) {
      if (onDeviceRecognitionActive(ref)) {
        final manager = ref.watch(onDeviceModelManagerProvider);
        return OnDeviceFoodRecognitionService(
          gateway: ref.watch(onDeviceLlmGatewayProvider),
          modelPath: manager.modelPath,
          searchFoods: (query) =>
              ref.read(recordRepositoryProvider).searchFoods(query),
        );
      }
      return RemoteFoodRecognitionStub(dio: ref.watch(apiDioProvider));
    });

/// 营养表 OCR 服务（端侧视觉读表）。开关关或快照明确未就绪 → null
/// （表单降级：自定义食物隐藏「拍营养表」入口，条码补录退回纯佐证照）。
final Provider<OnDeviceNutritionLabelOcrService?>
nutritionLabelOcrServiceProvider = Provider((ref) {
  if (!onDeviceRecognitionActive(ref)) return null;
  return OnDeviceNutritionLabelOcrService(
    gateway: ref.watch(onDeviceLlmGatewayProvider),
    modelPath: ref.watch(onDeviceModelManagerProvider).modelPath,
  );
});

/// 自由记文本明细服务（端侧文本推理）。开关关或快照明确未就绪 → null
/// （语音录入回落既有词典解析路径）。
final Provider<OnDeviceFreeTextMealService?> freeTextMealServiceProvider =
    Provider((ref) {
      if (!onDeviceRecognitionActive(ref)) return null;
      final manager = ref.watch(onDeviceModelManagerProvider);
      return OnDeviceFreeTextMealService(
        gateway: ref.watch(onDeviceLlmGatewayProvider),
        modelPath: manager.modelPath,
        searchFoods: (query) =>
            ref.read(recordRepositoryProvider).searchFoods(query),
      );
    });

/// 系统 ASR（生产 speech_to_text；测试 override 为 fake）。
final Provider<SpeechGateway> speechGatewayProvider = Provider<SpeechGateway>(
  (ref) => SpeechToTextGateway(),
);

/// 麦克风录音网关（端侧 ASR 路径；生产 record 插件，测试 override 为 fake）。
final Provider<AudioRecorderGateway> audioRecorderGatewayProvider =
    Provider<AudioRecorderGateway>((ref) {
      final gateway = RecordAudioRecorderGateway();
      ref.onDispose(() => unawaited(gateway.dispose()));
      return gateway;
    });

/// 端侧 ASR 转写服务（系统 ASR 不可用时的回落）。开关关或快照明确未就绪
/// → null（语音入口走引擎引导卡/降级卡）。
final Provider<OnDeviceAsrService?> onDeviceAsrServiceProvider = Provider((
  ref,
) {
  if (!onDeviceRecognitionActive(ref)) return null;
  return OnDeviceAsrService(
    gateway: ref.watch(onDeviceLlmGatewayProvider),
    modelPath: ref.watch(onDeviceModelManagerProvider).modelPath,
  );
});

/// 语音轻量解析器（纯 Dart：词典匹配 + 份量正则，D-16）。
final Provider<VoiceTextParser> voiceTextParserProvider =
    Provider<VoiceTextParser>((ref) => const VoiceTextParser());

/// 常吃聚合查询（food_entries ⋈ foods，本地 drift）。
final Provider<FrequentFoodsQuery> frequentFoodsQueryProvider =
    Provider<FrequentFoodsQuery>((ref) {
      return FrequentFoodsQuery(ref.watch(recordRepositoryProvider).db);
    });

/// 常吃 Top N（PRD M3 常吃复用）。
final recordFrequentFoodsProvider = FutureProvider.autoDispose<List<Food>>((
  ref,
) {
  final repo = ref.watch(recordRepositoryProvider);
  return ref.watch(frequentFoodsQueryProvider).topFrequent(repo.userId);
});

// ---- M3 轻量记录（饮水 / 体重，PRD M3 功能点 4） ----

/// 饮水上行同步端（两态 pending/synced，挂 recordSyncEngineProvider 触发链）。
final Provider<RemoteWaterLogSync> waterLogSyncProvider =
    Provider<RemoteWaterLogSync>((ref) {
      return RemoteWaterLogSync(dio: ref.watch(apiDioProvider));
    });

/// 体重推拉同步端（阶段 C：两态 pending/synced，挂 recordSyncEngineProvider 触发链）。
final Provider<RemoteWeightLogSync> weightLogSyncProvider =
    Provider<RemoteWeightLogSync>((ref) {
      var disposed = false;
      ref.onDispose(() => disposed = true);
      return RemoteWeightLogSync(
        dio: ref.watch(apiDioProvider),
        allowed: () => !disposed && ref.read(healthAllowedProvider),
      );
    });

/// 饮水轻量记录仓库（本地落库 pending，经同步引擎上行云端）。
/// userId 与 [recordRepositoryProvider] 同口径（[currentUserIdProvider]），
/// 否则登录用户的饮水记录落 anonymous、趋势按真实 userId 查空。
final Provider<WaterLogRepository> waterLogRepositoryProvider =
    Provider<WaterLogRepository>((ref) {
      return WaterLogRepository(
        db: ref.watch(appDatabaseProvider),
        userId: ref.watch(currentUserIdProvider),
      );
    });

/// 当日累计饮水量流（毫升，记录页轻量区展示）。
///
/// 数据库未装配（测试/预览仅注入饮食仓储）时降级 0，与
/// `analytics_providers` 的兜底口径一致。
final StreamProvider<int> todayWaterTotalProvider = StreamProvider<int>((ref) {
  final date = localDayKey(ref.watch(localDayProvider));
  try {
    return ref.watch(waterLogRepositoryProvider).watchTotalForDate(date);
  } on Object {
    return Stream<int>.value(0);
  }
});

/// 当日体重（kg，来自 M6 WeightLogStore 端口；未记录为 null）。
final FutureProvider<double?> todayWeightProvider = FutureProvider<double?>((
  ref,
) {
  ref.watch(weightLogRevisionProvider);
  final store = ref.watch(weightLogStoreProvider);
  final key = localDayKey(ref.watch(localDayProvider));
  return store.loadRange(key, key)[key];
});

/// 当日体重完整条目（含体脂率，录入弹窗预填用；未记录为 null）。
final FutureProvider<WeightLogEntry?> todayWeightEntryProvider =
    FutureProvider<WeightLogEntry?>((ref) {
      ref.watch(weightLogRevisionProvider);
      final store = ref.watch(weightLogStoreProvider);
      final key = localDayKey(ref.watch(localDayProvider));
      return store.loadEntries(key, key)[key];
    });

/// 当日「断食期用餐」记录条数（阶段 C：记录页今日聚合行标记；0 不展示）。
final StreamProvider<int> todayDuringFastCountProvider = StreamProvider<int>((
  ref,
) {
  ref.watch(localDayProvider);
  final now = ref.read(localDayClockProvider)();
  try {
    final repo = ref.watch(recordRepositoryProvider);
    return repo.db.foodEntryDao.watchDuringFastCount(
      repo.userId,
      // 「今日」与写入侧同口径（repo.location，与 todayEntriesProvider 同修）。
      repo.localDateKeyOf(now),
    );
  } on Object {
    return Stream<int>.value(0);
  }
});

/// User initiated retry, injectable for UI tests.
final recordManualSyncProvider = Provider<Future<PendingSyncResult> Function()>(
  (ref) {
    final repository = ref.watch(recordRepositoryProvider);
    final tokenStore = ref.watch(tokenStoreProvider);
    var active = true;
    ref.onDispose(() => active = false);
    return () async {
      if (repository.userId == 'anonymous') return PendingSyncResult.login;
      final epoch = tokenStore.sessionEpoch;
      bool current() =>
          active && !repository.isDisposed && tokenStore.sessionEpoch == epoch;
      var rejected = false;
      final subscription = repository.failures.listen((_) => rejected = true);
      try {
        final result = await retryPendingRecords(
          sync: () =>
              ref.read(recordSyncEngineProvider).syncNow(propagateErrors: true),
          readErrors: () async {
            if (!current()) return const [];
            final rows = await repository.db.foodEntryDao.pendingUploads(
              repository.userId,
            );
            return rows.map((row) => row.lastError).toList();
          },
          wasRejected: () => rejected,
        );
        return current() ? result : PendingSyncResult.cancelled;
      } on Object {
        return current()
            ? PendingSyncResult.failed
            : PendingSyncResult.cancelled;
      } finally {
        await subscription.cancel();
      }
    };
  },
);
