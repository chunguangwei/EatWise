import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/analytics_context.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/analytics/analytics_service.dart';
import 'package:eatwise/core/analytics/scroll_depth_tracker.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/core/widgets/busy_filled_button.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/core/widgets/state_views.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart';
import 'package:eatwise/features/health/presentation/exercise_log_sheet.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/legal/presentation/health_permission.dart';
import 'package:eatwise/features/record/application/pending_sync.dart';
import 'package:eatwise/features/record/barcode/presentation/barcode_flow.dart';
import 'package:eatwise/features/record/barcode/presentation/barcode_strings.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_providers.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_sheet.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_strings.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/domain/meal_type.dart';
import 'package:eatwise/features/record/domain/placeholder_food.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/food_detail_sheet.dart';
import 'package:eatwise/features/record/presentation/light_record_section.dart';
import 'package:eatwise/features/record/presentation/meal_type_chips.dart';
import 'package:eatwise/features/record/presentation/portion_input.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/record/presentation/record_strings.dart';
import 'package:eatwise/features/record/presentation/today_meal_list.dart';
import 'package:eatwise/features/record/recognition/presentation/frequent_flow.dart';
import 'package:eatwise/features/record/recognition/presentation/photo_flow.dart';
import 'package:eatwise/features/record/recognition/presentation/voice_flow.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// M3 记录页（PRD M3：五入口 + 双语搜索 + 份量编辑 + 乐观更新 +
/// D-11 撤销吐司 + D-20「待同步 N 条」入口）。
///
/// 入口已接通：拍照识别（D-16 远端 stub + 手动搜索兜底）、
/// 语音录入（系统 ASR + 自研解析）、常吃复用（本地高频聚合）、
/// 扫码记（OFF 条码代理，未收录降级手动搜索/自定义食物）、
/// 记运动（无 GMS 设备手动兜底，设备级纯本地，见 features/health）。
/// 不注册路由，由主代理统一集成到 Tab 结构。
class RecordPage extends ConsumerStatefulWidget {
  const RecordPage({super.key});

  @override
  ConsumerState<RecordPage> createState() => _RecordPageState();
}

typedef _Recent = ({
  Food food,
  String amount,
  String id,
  Timer timer,
  int savedAt,
  MealType meal,
  int sequence,
});
typedef _Portion = ({String amount, MealType? meal});

class _RecordPageState extends ConsumerState<RecordPage> {
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _amountController = TextEditingController();

  // Search temporarily replaces the list. Never reuse a previous session's offset.
  var _mealStorage = PageStorageBucket();
  final _controlsScroll = ScrollController(keepScrollOffset: false);
  final FocusNode _searchFocusNode = FocusNode();

  /// 埋点服务（dispose 阶段不可再用 ref，提前持有）。
  late final AnalyticsService _analytics = ref.read(analyticsServiceProvider);

  /// 当前记录流程 ID（§2.5 耗时事件对关联键；进入记录页即开启，
  /// 每次确认成功后重启下一条流程）。
  String? _flowId;

  /// 有效交互步数（≤3 步口径 §2.5：入口点击/选中食物/确认，不含曝光）。
  int _stepCount = 0;

  final _recent = <_Recent>[];
  // The last committed row follows viewport changes until the user takes over.
  String? _highlightEntry;
  Timer? _highlightTimer;
  final _drafts = <String, _Portion>{};
  MealType? _continueMeal;
  int _mealSession = 0;
  int _sequence = 0;
  final _undoOptions = ValueNotifier<List<_Recent>>([]);
  bool _pickerOpen = false;
  final _undoing = <String>{};

  void _endContinuation() {
    _mealSession++;
    _continueMeal = null;
  }

  void _refreshOptions() {
    if (_pickerOpen) _undoOptions.value = _recent.reversed.toList();
  }

  String? _revealEntry;
  final _pending = <int>{};
  Future<void>? _tail;
  bool get _confirming => _pending.contains(_draftRevision);
  bool _detailOpen = false;
  void _rememberDraft() {
    final current = ref.read(recordSelectedFoodProvider);
    if (current == null ||
        _confirming ||
        ref.read(recordEntrySourceProvider) != EntrySource.manual) {
      return;
    }
    _drafts.remove(current.id);
    _drafts[current.id] = (
      amount: ref.read(recordAmountTextProvider),
      meal: ref.read(recordMealTypeProvider),
    );
    if (_drafts.length > 20) _drafts.remove(_drafts.keys.first);
  }

  int _searchRevision = 0;
  int _draftRevision = 0;
  int? _pendingPrefillSearchRevision;
  bool _prefillScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _endContinuation();
    _updateFeedbackTimer();
    _scheduleSearchPrefill();
  }

  void _scheduleSearchPrefill() {
    if (ref.read(recordSearchPrefillProvider) == null) {
      _pendingPrefillSearchRevision = null;
      return;
    }
    _pendingPrefillSearchRevision ??= _searchRevision;
    if (_prefillScheduled || !TickerMode.valuesOf(context).enabled) return;
    _prefillScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prefillScheduled = false;
      if (!mounted || !TickerMode.valuesOf(context).enabled) return;
      final next = ref.read(recordSearchPrefillProvider);
      if (next == null) {
        _pendingPrefillSearchRevision = null;
        return;
      }
      if (_searchRevision != _pendingPrefillSearchRevision) {
        _pendingPrefillSearchRevision = null;
        ref.read(recordSearchPrefillProvider.notifier).state = null;
        return;
      }
      _pendingPrefillSearchRevision = null;
      ref.read(recordSearchPrefillProvider.notifier).state = null;
      if (next.isNotEmpty) {
        _searchController.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
        ref.read(recordSearchQueryProvider.notifier).state = next;
      }
      _searchFocusNode.requestFocus();
    });
  }

  @override
  void initState() {
    super.initState();
    // 输入代际与 controller 同步推进，旧异步收尾不得清空更新的搜索。
    _searchFocusNode.addListener(() {
      if (mounted) setState(() {});
    });
    _searchController.addListener(() {
      final value = _searchController.value;
      final composing =
          value.isComposingRangeValid && !value.composing.isCollapsed;
      if (ref.read(recordComposingProvider) != composing) {
        ref.read(recordComposingProvider.notifier).state = composing;
      }
      if (value.text.isNotEmpty) {
        _stopFollowing();
      }
      _searchRevision++;
      setState(() {});
    });
    // T7 同步拒绝用户告警（v1.13.31）：服务端校验拒绝 → 本地记录被回滚
    // 删除，此前 _failures 流无监听=数据凭空消失无任何告知。批量节流：
    // 一次 syncNow 的成片回滚合并为一条 SnackBar（800ms 收集窗）。
    _bindSyncFeedback(ref.read(recordRepositoryProvider));
    // 记录流程起点（§3.3 record_flow_start：进入记录页即触发一次）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _flowId ??= _analytics.startRecordFlow();
      // 进入记录页：拉取「我的贡献」审核状态（不依赖推送），随后 drain
      // 待提示驳回通知（同步在途/历史积压两条路径都覆盖）。
      final reviewSync = ref.read(contributionReviewSyncProvider);
      unawaited(
        reviewSync
            .syncNow()
            .catchError((Object _) => const <String>[])
            .then((_) => _drainRejectedNotices()),
      );
    });
  }

  /// T7 同步拒绝事件订阅（批量节流告知用）。
  StreamSubscription<RecordSyncFailure>? _syncFailureSub;
  StreamSubscription<void>? _recoverySub;

  Timer? _syncFailureTimer;
  int _syncFailureCount = 0;

  void _bindSyncFeedback(RecordRepository repo) {
    unawaited(_syncFailureSub?.cancel());
    unawaited(_recoverySub?.cancel());
    _syncFailureTimer?.cancel();
    _syncFailureCount = 0;
    _recoverySub = repo.recoveredUploads.listen((_) {
      if (!mounted ||
          _manualSyncBusy ||
          _syncFailureCount > 0 ||
          !identical(repo, ref.read(recordRepositoryProvider)) ||
          !ref.read(healthAllowedProvider) ||
          ModalRoute.of(context)?.isCurrent == false ||
          !TickerMode.valuesOf(context).enabled) {
        return;
      }
      _showFeedback(
        Translations.of(context).record.manualSync.success,
        uploaded: true,
      );
    });
    _syncFailureSub = repo.failures.listen((_) {
      _syncFailureCount++;
      _syncFailureTimer?.cancel();
      _syncFailureTimer = Timer(
        const Duration(milliseconds: 800),
        _flushSyncFailureNotice,
      );
    });
  }

  void _flushSyncFailureNotice() {
    if (!mounted || _syncFailureCount == 0) return;
    final count = _syncFailureCount;
    _syncFailureCount = 0;
    _showFeedback(
      Translations.of(context).record.syncRejectedBatch(count: count),
    );
  }

  /// 驳回一次性提示：取走待提示队列逐条 snackbar（自定义食物驳回=「记录
  /// 已移除」，纠错驳回=「建议未采纳，数据不变」），取走即清空不重复打扰。
  Future<void> _drainRejectedNotices() async {
    final notices = await ref
        .read(contributionStatusStoreProvider)
        .drainNotices();
    if (!mounted || notices.isEmpty) return;
    final cs = CustomFoodStrings.of(context);
    final messenger = ScaffoldMessenger.of(context);
    for (final n in notices) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            n.removed
                ? (n.correction
                      ? cs.correctionRemovedNotice(n.name)
                      : cs.foodRemovedNotice(n.name))
                : n.correction
                ? cs.correctionRejectedNotice(n.name)
                : cs.reviewRejectedNotice(n.name),
          ),
        ),
      );
    }
  }

  @override
  void dispose() {
    // 流程开始但未确认即退出 → record_flow_abandon（§3.3，reason=exit）。
    final flowId = _flowId;
    if (flowId != null) {
      _analytics.track(
        'record_flow_abandon',
        properties: <String, Object?>{
          'flow_id': flowId,
          'reason': 'exit',
          'elapsed_ms': _analytics.recordFlowElapsedMs(flowId) ?? 0,
        },
      );
      _analytics.endRecordFlow(flowId);
    }
    _highlightTimer?.cancel();
    _feedbackTimer?.cancel();
    _syncFailureTimer?.cancel();
    unawaited(_syncFailureSub?.cancel());
    unawaited(_recoverySub?.cancel());
    for (final item in _recent) {
      item.timer.cancel();
    }
    _undoOptions.dispose();
    _searchController.dispose();
    _amountController.dispose();
    _controlsScroll.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  /// 阶段 E：搜索结果点击 → 食物详情弹层（热量/供能圆环/红绿灯/明细折叠）；
  /// 弹层内确认份量后回填既有选中态并走 `_confirm` 原链路入账
  /// （乐观更新 + D-11 撤销吐司 + 流程埋点不变）。
  Future<void> _openFoodDetail(Food food) async {
    if (_detailOpen) return;
    _detailOpen = true;
    // Do not let a popped route restore the previous search keyboard.
    // Only the explicit continue action transfers focus back to search.
    _searchFocusNode.unfocus();
    _stepCount++;
    final repo = ref.read(recordRepositoryProvider);
    final store = ref.read(tokenStoreProvider);
    final epoch = store.sessionEpoch;
    bool active() =>
        mounted &&
        epoch == store.sessionEpoch &&
        identical(repo, ref.read(recordRepositoryProvider));
    _rememberDraft();
    final cached = _drafts[food.id];
    final preview = ref.read(detailPreviewProvider.notifier);
    FoodPreview current = (food: food, amount: cached?.amount ?? '');
    preview.state = current;
    var submitted = false;
    try {
      await showFoodDetailSheet(
        context: context,
        food: food,
        initialAmount: current.amount,
        initialMeal: cached?.meal ?? _continueMeal,
        onAmountChanged: (amount) {
          if (active() && preview.state == current) {
            current = (food: food, amount: amount);
            preview.state = current;
          }
        },
        onConfirm: (amount, meal, again) {
          if (!active()) return;
          submitted = true;
          _drafts.remove(food.id);
          _setManualDraft(food, amount, meal);
          unawaited(_confirm(again: again));
        },
      );
    } finally {
      _detailOpen = false;
      if (!submitted && active()) _endContinuation();
      if (mounted && preview.state == current) preview.state = null;
    }
  }

  void _setManualDraft(Food food, String amount, MealType? meal) {
    // Opening a new editor is a new intent even for an identical food/portion.
    _draftRevision++;
    ref.read(recordSelectedFoodProvider.notifier).state = food;
    ref.read(recordAmountTextProvider.notifier).state = amount;
    if (_amountController.text != amount) _amountController.text = amount;
    ref.read(recordMealTypeProvider.notifier).state = meal;
    ref.read(recordLowConfidenceProvider.notifier).state = false;
    ref.read(recordEntrySourceProvider.notifier).state = EntrySource.manual;
  }

  void _selectFood(Food food) {
    if (_confirming || ref.read(recordSelectedFoodProvider)?.id == food.id) {
      return;
    }
    _stepCount++;
    _searchFocusNode.unfocus();
    _rememberDraft();
    final cached = _drafts.remove(food.id);
    _setManualDraft(food, cached?.amount ?? '', cached?.meal ?? _continueMeal);
  }

  /// 三入口点击（§3.3 record_entry_click；更新 flow 最终入口）。
  void _onEntryTap(String entryType, VoidCallback start) {
    _endContinuation();
    _stepCount++;
    final flowId = _flowId;
    if (flowId != null) {
      _analytics.updateRecordFlowEntry(flowId, entryType);
      _analytics.track(
        'record_entry_click',
        properties: <String, Object?>{
          'entry_type': entryType,
          'flow_id': flowId,
        },
      );
    }
    start();
  }

  /// 一键确认：乐观更新入账（UI 立即经流展示）+「已记录·撤销」吐司（D-11）。
  Future<void> _confirm({bool again = false}) async {
    final revision = _draftRevision;
    if (!_pending.add(revision)) return;
    setState(() => _failedDraftRevision = null);
    final task = _doConfirm(_tail, again);
    _tail = task;
    try {
      await task;
    } finally {
      if (identical(_tail, task)) _tail = null;
      _pending.remove(revision);
      if (mounted) setState(() {});
    }
  }

  void _dismissUndo(_Recent item) {
    item.timer.cancel();
    if (!mounted) return;
    setState(() => _recent.removeWhere((row) => row.id == item.id));
    _refreshOptions();
  }

  int? _failedDraftRevision;

  Future<void> _doConfirm(Future<void>? previous, bool again) async {
    final food = ref.read(recordSelectedFoodProvider);
    if (food == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final amountText = ref.read(recordAmountTextProvider);
    final amount = parseFoodAmount(amountText);
    if (amount == null || amount <= 0) {
      messenger.showSnackBar(
        SnackBar(content: Text(portionHint(context, amountText))),
      );
      return;
    }
    _stepCount++;
    final confirmFocus = FocusManager.instance.primaryFocus;
    final previousQuery = _searchController.text;
    final confirmedDraftRevision = _draftRevision;
    final repo = ref.read(recordRepositoryProvider);
    final entrySource = ref.read(recordEntrySourceProvider);
    final isEdited = amount != 100;
    final store = ref.read(tokenStoreProvider);
    final epoch = store.sessionEpoch;
    final now = DateTime.now();
    final meal = ref.read(recordMealTypeProvider) ?? suggestMealType(now.hour);
    final draft = RecordDraft(
      foodId: food.id,
      amountG: amount,
      mealUtc: now.toUtc(),
      source: entrySource,
      duringFast: ref.read(isFastingInProgressProvider),
      mealType: meal,
    );
    bool active() =>
        mounted &&
        epoch == store.sessionEpoch &&
        identical(repo, ref.read(recordRepositoryProvider));
    // Transfer focus on the submit gesture, before the first await. A slow
    // local write must not decide when the next search can start.
    final priorMeal = _continueMeal;
    final session = ++_mealSession;
    if (again) {
      _continueMeal = meal;
      ref.read(recordSearchQueryProvider.notifier).state = '';
      _searchController.clear();
      if (TickerMode.valuesOf(context).enabled) _searchFocusNode.requestFocus();
    }
    final confirmedSearchRevision = _searchRevision;
    final FoodEntry entry;
    try {
      // Freeze everything before waiting. An earlier rejected write does not
      // invalidate the following confirmed draft.
      if (previous != null) await previous;
      if (repo.isDisposed || store.sessionEpoch != epoch) return;
      entry = await repo.addEntry(draft);
    } on Object {
      if (mounted && active()) {
        if (again && _draftRevision == confirmedDraftRevision) {
          if (_mealSession == session) _continueMeal = priorMeal;
          if (_searchRevision == confirmedSearchRevision &&
              !_searchController.value.isComposingRangeValid) {
            _searchController.value = TextEditingValue(
              text: previousQuery,
              selection: TextSelection.collapsed(offset: previousQuery.length),
            );
            ref.read(recordSearchQueryProvider.notifier).state = previousQuery;
          }
        }
        setState(() => _failedDraftRevision = confirmedDraftRevision);
        // Inline feedback can be below the fold inside the result card,
        // especially after dismissing the details sheet or with the keyboard.
        // Always acknowledge a failed write without clearing/focusing a draft.
        final messages = Translations.of(context).record.page;
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              _draftRevision == confirmedDraftRevision
                  ? messages.saveFailed
                  : messages.previousSaveFailed,
            ),
          ),
        );
      }
      return;
    }
    if (!active()) return;
    // 确认记录成功（§3.3 record_flow_success，核心事件 §1.5 立即上报；
    // 健康明细不上报，仅枚举与计数 §1.6-3）。
    final flowId = _flowId;
    final flow = flowId == null ? null : _analytics.endRecordFlow(flowId);
    _flowId = null;

    if (flowId != null) {
      _analytics.track(
        'record_flow_success',
        properties: <String, Object?>{
          'flow_id': flowId,
          'duration_ms': flow?.durationMs ?? 0,
          'step_count': _stepCount,
          'entry_type': flow?.entryType ?? _entryEventType(entrySource),
          'item_count': 1,
          'record_kind': 'food',
          'is_edited': isEdited,
          'meal_period': meal.name,
          // 断食期用餐标记（阶段 C，布尔枚举非健康明细）。
          'during_fast': entry.duringFast,
          // D-20 四态：乐观更新入账即 pending。
          'sync_state': 'pending',
        },
        flushNow: true,
      );
    }
    // 连续入账：确认成功即开启下一条流程并重置步数（§3.3 一单一
    // flow_id；不重启会让第二单起 record_entry_click/success 全部丢失）。
    _flowId = _analytics.startRecordFlow();
    _stepCount = 0;
    if (!mounted) return;
    // 仅未继续编辑时收起原焦点；同一输入框也可能已承载下一份草稿，
    // 不能因首单异步收尾而结束新的键盘输入或 composing。
    if (!again &&
        _draftRevision == confirmedDraftRevision &&
        _searchRevision == confirmedSearchRevision &&
        identical(FocusManager.instance.primaryFocus, confirmFocus)) {
      confirmFocus?.unfocus();
    }
    final current = _draftRevision == confirmedDraftRevision;
    if (current) {
      if (!again && _mealSession == session) _endContinuation();
      _drafts.remove(food.id);
      ref.read(recordSelectedFoodProvider.notifier).state = null;
      ref.read(recordEntrySourceProvider.notifier).state = EntrySource.manual;
      ref.read(recordLowConfidenceProvider.notifier).state = false;
      ref.read(recordMealTypeProvider.notifier).state = null;
    }
    final unchangedSearch = _searchRevision == confirmedSearchRevision;
    if (!again && current && unchangedSearch) {
      ref.read(recordSearchQueryProvider.notifier).state = '';
      _searchController.clear();
    }
    if (previous == null) messenger.hideCurrentSnackBar();
    final _Recent item = (
      food: food,
      amount: formatEntryGrams(entry.amountG),
      id: entry.localId,
      savedAt: DateTime.now().millisecondsSinceEpoch,
      sequence: ++_sequence,
      meal: meal,
      timer: Timer(repo.undoRemaining(entry.localId), () {
        final i = _recent.indexWhere((row) => row.id == entry.localId);
        if (i >= 0) _dismissUndo(_recent[i]);
      }),
    );
    setState(() {
      if (current && unchangedSearch) _followSavedRow(entry.localId);
      _recent.add(item);
    });
    _refreshOptions();
  }

  void _stopFollowing() {
    _highlightTimer?.cancel();
    _highlightEntry = null;
    _revealEntry = null;
  }

  void _followSavedRow(String id) {
    _stopFollowing();
    _revealEntry = _highlightEntry = id;
    _highlightTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _highlightEntry = null);
    });
  }

  void _entryChanged(RecordRepository owner, String id, FoodEntry? saved) {
    final grams = saved?.amountG;
    if (!mounted || !identical(owner, ref.read(recordRepositoryProvider))) {
      return;
    }
    final index = _recent.indexWhere((item) => item.id == id);
    if (index >= 0) {
      final item = _recent[index];
      if (grams == null) {
        _dismissUndo(item);
      } else {
        _recent[index] = (
          id: id,
          amount: formatEntryGrams(grams),
          food: item.food,
          timer: item.timer,
          savedAt: item.savedAt,
          sequence: item.sequence,
          meal: saved!.mealType ?? item.meal,
        );
        _refreshOptions();
      }
    }
    if (grams != null) {
      _followSavedRow(id);
    } else if (_revealEntry == id) {
      _stopFollowing();
    }
    final labels = Translations.of(context).record.today;
    if (saved == null) {
      _showFeedback(labels.deleted);
    } else {
      final meal = displayMealType(
        saved.mealType,
        DateTime.parse(saved.datetimeUtc),
      );
      _showFeedback(
        '${labels.edited} · ${MealTypeChips.labelOf(Translations.of(context), meal)}',
      );
    }
  }

  String _label(_Recent item) {
    final t = Translations.of(context);
    final name = displayFoodName(
      t,
      item.food,
      isEn: LocaleSettings.currentLocale == AppLocale.en,
    );
    return '$name · ${item.amount} ${t.record.nutrition.gramUnit}';
  }

  Future<void> _pickUndo() async {
    if (_pickerOpen || _recent.isEmpty) return;
    final owner = ref.read(recordRepositoryProvider);
    for (final item in _recent.toList()) {
      if (owner.undoRemaining(item.id) == Duration.zero) _dismissUndo(item);
    }
    if (_recent.isEmpty) {
      _showFeedback(Translations.of(context).record.page.undoExpired);
      return;
    }
    _pickerOpen = true;
    _searchFocusNode.unfocus();
    _refreshOptions();
    try {
      final selected = await showModalBottomSheet<_Recent>(
        context: context,
        useSafeArea: true,
        useRootNavigator: true,
        builder: (ctx) => ValueListenableBuilder<List<_Recent>>(
          valueListenable: _undoOptions,
          builder: (ctx, options, _) {
            final route = ModalRoute.of(ctx);
            if (options.isEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted &&
                    ctx.mounted &&
                    route?.isCurrent == true &&
                    _undoOptions.value.isEmpty) {
                  Navigator.pop(ctx);
                }
              });
              return const SizedBox.shrink();
            }
            final t = Translations.of(ctx);
            return SafeArea(
              top: false,
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    title: Text(t.record.page.recent),
                    trailing: const CloseButton(),
                  ),
                  for (final item in options)
                    ListTile(
                      key: ValueKey(item.id),
                      title: Text(_label(item)),
                      subtitle: Text(
                        '${MealTypeChips.labelOf(t, item.meal)} · ${DateTime.fromMillisecondsSinceEpoch(item.savedAt).toIso8601String().substring(11, 19)} · #${item.sequence}',
                      ),
                      trailing: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            RecordStrings.of(ctx).toastUndo,
                            style: TextStyle(
                              color: Theme.of(
                                ctx,
                              ).extension<AppColors>()!.actionPrimary,
                            ),
                          ),
                          _UndoTime(repository: owner, id: item.id),
                        ],
                      ),
                      onTap: () {
                        if (route?.isCurrent == true) Navigator.pop(ctx, item);
                      },
                    ),
                ],
              ),
            );
          },
        ),
      );
      if (mounted &&
          selected != null &&
          identical(owner, ref.read(recordRepositoryProvider))) {
        await _undo(selected);
      }
    } finally {
      _pickerOpen = false;
      if (mounted) _undoOptions.value = [];
    }
  }

  Future<void> _undo(_Recent item) async {
    final repo = ref.read(recordRepositoryProvider);
    final s = RecordStrings.of(context);
    final localId = item.id;
    if (!_undoing.add(localId)) return;
    final labels = Translations.of(context).record.page;
    if (!_recent.contains(item) ||
        repo.undoRemaining(localId) == Duration.zero) {
      _undoing.remove(localId);
      if (_recent.contains(item)) _dismissUndo(item);
      _showFeedback(labels.undoExpired);
      return;
    }
    var ok = false;
    try {
      ok = await repo.undo(localId);
    } on Object {
      ok = false;
    } finally {
      _undoing.remove(localId);
    }
    if (!mounted || !identical(repo, ref.read(recordRepositoryProvider))) {
      return;
    }
    if (!ok) {
      final expired = repo.undoRemaining(localId) == Duration.zero;
      if (expired) _dismissUndo(item);
      _showFeedback(expired ? labels.undoExpired : labels.undoFailed);
      return;
    }
    if (_recent.lastOrNull?.id == localId) _endContinuation();
    _dismissUndo(item);
    if (_revealEntry == localId) _stopFollowing();
    // 撤销埋点（§3.3 record_undo_click；ID 哈希仅用于事件配对 §1.6-4）。
    _analytics.track(
      'record_undo_click',
      properties: <String, Object?>{
        'record_id_hash': anonymizedContentId(localId),
        'after_ms': DateTime.now().millisecondsSinceEpoch - item.savedAt,
      },
    );
    final meal = MealTypeChips.labelOf(Translations.of(context), item.meal);
    _showFeedback('${s.toastUndone} · $meal · ${_label(item)}');
  }

  bool _manualSyncBusy = false;
  Timer? _feedbackTimer;
  String? _feedback;

  bool _uploadSuccess = false;
  PendingSyncResult? _retryFeedback;

  void _showFeedback(
    String message, {
    bool uploaded = false,
    PendingSyncResult? retry,
  }) {
    _retryFeedback = retry;
    _uploadSuccess = uploaded;
    _feedbackTimer?.cancel();
    _feedbackTimer = null;
    setState(() => _feedback = message);
    _updateFeedbackTimer();
  }

  void _updateFeedbackTimer() {
    if (_feedback == null) return;
    if (!TickerMode.valuesOf(context).enabled) _feedback = null;
    if (_feedback == null || MediaQuery.viewInsetsOf(context).bottom > 0) {
      _feedbackTimer?.cancel();
      _feedbackTimer = null;
      return;
    }
    if (_feedbackTimer != null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _feedback != null &&
          _controlsScroll.hasClients &&
          _controlsScroll.offset > 0 &&
          MediaQuery.viewInsetsOf(context).bottom == 0) {
        _controlsScroll.jumpTo(0);
      }
    });
    _feedbackTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _feedback = null);
    });
  }

  Future<void> _retryPending() async {
    if (_manualSyncBusy) return;
    final repository = ref.read(recordRepositoryProvider);
    final route = ModalRoute.of(context);
    final action = ref.read(recordManualSyncProvider);
    setState(() {
      _feedback = null;
      _manualSyncBusy = true;
    });
    PendingSyncResult result;
    try {
      result = await action();
    } on Object {
      result = PendingSyncResult.failed;
    }
    if (!mounted ||
        !identical(repository, ref.read(recordRepositoryProvider))) {
      return;
    }
    setState(() => _manualSyncBusy = false);
    if (result == PendingSyncResult.cancelled ||
        route?.isCurrent == false ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    final s = Translations.of(context).record.manualSync;
    final message = switch (result) {
      PendingSyncResult.success => s.success,
      PendingSyncResult.network => s.network,
      PendingSyncResult.timeout => s.timeout,
      PendingSyncResult.login => s.login,
      PendingSyncResult.server => s.server,
      PendingSyncResult.pending => s.pending,
      PendingSyncResult.rejected => s.rejected,
      PendingSyncResult.failed || PendingSyncResult.cancelled => s.failed,
    };
    _showFeedback(
      message,
      uploaded: result == PendingSyncResult.success,
      retry:
          result != PendingSyncResult.success &&
              result != PendingSyncResult.rejected
          ? result
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(localDayProvider, (_, next) => _endContinuation());
    ref.listen(recordRepositoryProvider, (_, next) {
      _feedbackTimer?.cancel();
      _feedback = null;
      _manualSyncBusy = false;
      _bindSyncFeedback(next);
      for (final item in _recent) {
        item.timer.cancel();
      }
      _recent.clear();
      _sequence = 0;
      if (_pickerOpen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _refreshOptions();
        });
      }
      _mealStorage = PageStorageBucket();
      _stopFollowing();
      _drafts.clear();
      _endContinuation();
      _draftRevision++;
      ref.read(detailPreviewProvider.notifier).state = null;
    });
    ref.listen<Food?>(recordSelectedFoodProvider, (previous, next) {
      _draftRevision++;
    });
    // 三入口（拍照/语音/常吃）填充份量时同步进输入框。
    ref.listen<String>(recordAmountTextProvider, (previous, next) {
      setState(() => _draftRevision++);
      if (_amountController.text != next) _amountController.text = next;
    });
    ref.listen<EntrySource>(recordEntrySourceProvider, (previous, next) {
      _draftRevision++;
    });
    ref.listen<bool>(recordLowConfidenceProvider, (previous, next) {
      _draftRevision++;
    });
    ref.listen<MealType?>(recordMealTypeProvider, (previous, next) {
      setState(() => _draftRevision++);
    });
    // 识别降级对话框「手动搜索」出口：预填识别名（如有）+ 对焦搜索框。
    ref.listen<String?>(recordSearchPrefillProvider, (previous, next) {
      if (next == null) return;
      _pendingPrefillSearchRevision = _searchRevision;
      _scheduleSearchPrefill();
    });
    // 记录同步（启动/前台/登录）发现驳回并入队通知时，页在打开状态
    // 也要即时提示。
    ref.listen<int>(contributionNoticeTickProvider, (previous, next) {
      if (next != previous) unawaited(_drainRejectedNotices());
    });
    final s = RecordStrings.of(context);
    final t = Translations.of(context);
    final cs = CustomFoodStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    final allowed = ref.watch(healthAllowedProvider);
    final uploads = ref.watch(recordUploadFeedbackProvider).valueOrNull;
    final pendingCount = allowed
        ? (uploads?.retry ?? 0) + (uploads?.sending ?? 0)
        : ref.watch(recordPendingCountProvider).valueOrNull ?? 0;
    // A deferred success belongs to the queue that just cleared.
    if ((_uploadSuccess && (!allowed || pendingCount > 0)) ||
        (_retryFeedback != null &&
            _feedback != null &&
            (!allowed || (uploads != null && pendingCount == 0)))) {
      _feedbackTimer?.cancel();
      _feedback = null;
      _uploadSuccess = false;
      _retryFeedback = null;
    }
    final syncing =
        _manualSyncBusy || (allowed && pendingCount > 0 && uploads?.retry == 0);
    final bannerText = !allowed
        ? t.settings.privacy.localOnly
        : syncing
        ? t.record.pending.uploading
        : s.pendingBanner(uploads?.retry ?? 0);
    final today = ref.watch(recordTodayNutritionProvider).value;
    final selected = ref.watch(recordSelectedFoodProvider);
    // 搜索结果为流式本地先行（stale-while-revalidate）：valueOrNull 让
    // 远端补充/防抖窗口期间旧结果留在屏上，杜绝「每敲一键闪一次转圈」。
    final foods =
        ref.watch(recordFoodSearchProvider).valueOrNull ?? const <Food>[];
    final isEn = LocaleSettings.currentLocale == AppLocale.en;
    // 键盘可见性须在 Scaffold 之外读取（resizeToAvoidBottomInset 会把
    // bottom inset 从 body 的 MediaQuery 里消化掉）。
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;

    final size = MediaQuery.sizeOf(context);
    final shortLandscape = size.width > size.height && size.height < 380;
    return Scaffold(
      backgroundColor: colors.bgPrimary,
      appBar:
          shortLandscape ||
              keyboardVisible &&
                  MediaQuery.sizeOf(context).height -
                          MediaQuery.viewInsetsOf(context).bottom <
                      320
          ? null
          : AppBar(
              backgroundColor: colors.bgPrimary,
              title: Text(s.pageTitle, style: textStyles.textXl),
            ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            // 高度受限（小屏 / 键盘弹起 / 结果卡展开）时隐藏饮水·体重轻量区，
            // 保证记录主流程（搜索 → 结果卡 → 确认）不溢出（〔假设〕阈值 560）。
            final searching =
                keyboardVisible &&
                _searchFocusNode.hasFocus &&
                constraints.maxHeight < 260 &&
                constraints.maxWidth >= 480;
            final tight =
                keyboardVisible &&
                !searching &&
                selected != null &&
                constraints.maxHeight < 260 &&
                constraints.maxWidth >= 480;
            final splitLog =
                !keyboardVisible &&
                selected == null &&
                constraints.maxWidth >= 440 &&
                constraints.maxHeight < 450;
            final narrowPane = splitLog && constraints.maxWidth < 600;
            final narrowStatus = narrowPane && allowed && !syncing;
            final errorText =
                narrowStatus && _retryFeedback == PendingSyncResult.network
                ? t.record.pending.networkError
                : _feedback;
            final gutter = narrowPane ? 6.0 : AppSpacing.s4;
            final statusText = narrowStatus
                ? t.record.pending.shortRetry(count: uploads?.retry ?? 0)
                : bannerText;
            final compactActions = splitLog || constraints.maxHeight < 410;
            final mergeRetry =
                _retryFeedback != null &&
                allowed &&
                pendingCount > 0 &&
                _feedback != null;
            final latest = _recent.lastOrNull;
            final multiple = _recent.length > 1;
            // Expiry can change the action between pointer down and up. Replace
            // the recognizer when either the action or its target changes.
            Widget undoAction(_Recent item, {bool compact = false}) {
              final key = ValueKey((multiple, item.id));
              final label = multiple
                  ? t.record.page.recentCount(count: _recent.length)
                  : s.toastUndo;
              void press() => unawaited(multiple ? _pickUndo() : _undo(item));
              if (compact) {
                return IconButton(
                  key: key,
                  tooltip: label,
                  icon: multiple
                      ? Badge.count(
                          count: _recent.length,
                          child: const Icon(Icons.history),
                        )
                      : const Icon(Icons.undo_rounded),
                  onPressed: press,
                );
              }
              return TextButton(key: key, onPressed: press, child: Text(label));
            }

            final undoVisible =
                !splitLog &&
                latest != null &&
                (!keyboardVisible ||
                    constraints.maxHeight >= 250 &&
                        selected == null &&
                        _searchController.text.isEmpty);
            final savedStrip =
                (splitLog ||
                    keyboardVisible &&
                        constraints.maxWidth >= 480 &&
                        constraints.maxHeight >= 118) &&
                !undoVisible &&
                latest != null &&
                !tight &&
                selected == null &&
                _searchController.text.isEmpty &&
                _feedback == null;
            final compactUndo =
                !savedStrip && !undoVisible && _recent.isNotEmpty && !tight;
            final showFeedback = !keyboardVisible && _feedback != null;
            final shortLog = undoVisible && constraints.maxHeight < 530;
            final compactInput =
                keyboardVisible &&
                constraints.maxHeight < 180 &&
                constraints.maxWidth >= 480 &&
                (selected == null || searching);
            final sideBySide =
                constraints.maxWidth >= 700 &&
                constraints.maxHeight >= 280 &&
                MediaQuery.textScalerOf(context).scale(16) <= 21;
            final narrowEditor =
                selected != null &&
                !sideBySide &&
                constraints.maxWidth < 480 &&
                constraints.maxHeight < 600;
            final inlineDetails =
                sideBySide &&
                MediaQuery.sizeOf(context).height >= 640 &&
                !_confirming;
            final showLightSection =
                constraints.maxHeight >=
                    (pendingCount > 0 || showFeedback ? 620 : 560) &&
                MediaQuery.textScalerOf(context).scale(14) <= 18;
            // Keep the same scroll ancestor across rotation so the active
            // TextField retains its IME connection even in tabletop mode.
            final minimumHeight = tight || splitLog
                ? 0.0
                : keyboardVisible
                ? (compactInput
                      ? 72.0
                      : selected == null
                      ? 140.0
                      : 252.0)
                : shortLog
                ? 310.0
                : (pendingCount > 0 ? 480.0 : 380.0) +
                      (undoVisible ? 56 : 0) +
                      (showFeedback ? 72 : 0);
            return SingleChildScrollView(
              primary: false,
              child: SizedBox(
                height: constraints.maxHeight.clamp(
                  minimumHeight,
                  double.infinity,
                ),
                child: Flex(
                  direction: compactInput || splitLog
                      ? Axis.horizontal
                      : Axis.vertical,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    // Keep the input mounted while only the axis and pane width
                    // change. Editing a meal must never scroll the status pane.
                    SizedBox(
                      width: splitLog
                          ? (constraints.maxWidth *
                                    (pendingCount > 0 || showFeedback
                                        ? .43
                                        : .355))
                                .clamp(208.0, 320.0)
                          : compactInput
                          ? (constraints.maxWidth * .39).clamp(208.0, 340.0)
                          : null,
                      child: SingleChildScrollView(
                        controller: _controlsScroll,
                        primary: false,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Keep the entire search subtree stable when keyboard avoidance
                            // removes entry cards or sync updates insert another Padding.
                            // A key on TextField alone cannot preserve its editing connection
                            // if its unkeyed parent is matched to a different sibling.
                            Offstage(
                              offstage: tight,
                              child: SizedBox(
                                key: const ValueKey('record-search-slot'),

                                child: Align(
                                  alignment: Alignment.topCenter,
                                  heightFactor: 1,
                                  child: Padding(
                                    key: const ValueKey('record-search'),
                                    padding: EdgeInsets.symmetric(
                                      horizontal: gutter,
                                    ),
                                    child: TextField(
                                      controller: _searchController,
                                      focusNode: _searchFocusNode,
                                      style: textStyles.textBase,
                                      decoration: InputDecoration(
                                        hintText:
                                            narrowPane &&
                                                MediaQuery.textScalerOf(
                                                      context,
                                                    ).scale(16) >
                                                    20
                                            ? t.record.search.compactHint
                                            : compactInput ||
                                                  splitLog ||
                                                  constraints.maxWidth < 420 ||
                                                  MediaQuery.textScalerOf(
                                                        context,
                                                      ).scale(16) >
                                                      20
                                            ? t.record.search.shortHint
                                            : s.searchHint,
                                        prefixIcon:
                                            keyboardVisible ||
                                                _searchFocusNode.hasFocus
                                            ? IconButton(
                                                icon: const Icon(
                                                  Icons.keyboard_hide_outlined,
                                                ),
                                                tooltip:
                                                    t.record.weight.hideKeys,
                                                onPressed: () => FocusScope.of(
                                                  context,
                                                ).unfocus(),
                                              )
                                            : const Icon(Icons.search),
                                        // 一键清空（走查 B-4）：输入非空时出现。
                                        suffixIcon:
                                            !compactUndo &&
                                                _searchController.text.isEmpty
                                            ? null
                                            : Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (compactUndo)
                                                    undoAction(
                                                      latest!,
                                                      compact: true,
                                                    ),
                                                  if (_searchController
                                                      .text
                                                      .isNotEmpty)
                                                    IconButton(
                                                      icon: const Icon(
                                                        Icons.close,
                                                      ),
                                                      tooltip: s.searchClear,
                                                      onPressed: () {
                                                        _endContinuation();
                                                        _searchController
                                                            .clear();
                                                        ref
                                                                .read(
                                                                  recordSearchQueryProvider
                                                                      .notifier,
                                                                )
                                                                .state =
                                                            '';
                                                      },
                                                    ),
                                                ],
                                              ),
                                        filled: true,
                                        fillColor: colors.bgSecondary,
                                        border: OutlineInputBorder(
                                          borderRadius: radii.rMd,
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                      onChanged: (value) =>
                                          ref
                                                  .read(
                                                    recordSearchQueryProvider
                                                        .notifier,
                                                  )
                                                  .state =
                                              value,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(height: tight ? 0 : AppSpacing.s2),
                            if (savedStrip)
                              Padding(
                                padding: EdgeInsets.symmetric(
                                  horizontal: gutter,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.check_circle_outline,
                                      size: 18,
                                      color: colors.actionPrimary,
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Semantics(
                                        liveRegion: true,
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              s.toastRecorded,
                                              style: textStyles.textSm.copyWith(
                                                color: colors.textPrimary,
                                              ),
                                            ),
                                            Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    displayFoodName(
                                                      t,
                                                      latest.food,
                                                      isEn: isEn,
                                                    ),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: textStyles.textXs,
                                                  ),
                                                ),
                                                Text(
                                                  ' · ${latest.amount} ${t.record.nutrition.gramUnit}',
                                                  style: textStyles.textXs,
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    undoAction(latest),
                                  ],
                                ),
                              ),
                            if (showFeedback && !mergeRetry)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 4,
                                ),
                                child: Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    _feedback!,
                                    style: textStyles.textSm.copyWith(
                                      color: colors.textPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            if (undoVisible)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.check_circle_outline,
                                      color: colors.actionPrimary,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Semantics(
                                        liveRegion: true,
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              s.toastRecorded,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            Text(
                                              _label(latest),
                                              style: textStyles.textXs,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    undoAction(latest),
                                    CloseButton(
                                      key: ValueKey(latest.id),
                                      onPressed: () => _dismissUndo(latest),
                                    ),
                                  ],
                                ),
                              ),
                            // 「待同步 N 条」可见入口：点击等待真实同步结果。
                            if (pendingCount > 0 && !keyboardVisible)
                              Padding(
                                padding: EdgeInsets.fromLTRB(
                                  gutter,
                                  AppSpacing.s2,
                                  gutter,
                                  0,
                                ),
                                child: Semantics(
                                  button: !syncing,
                                  liveRegion: mergeRetry,
                                  excludeSemantics: allowed,
                                  onTap: allowed && !syncing
                                      ? _retryPending
                                      : null,
                                  label: mergeRetry && !syncing
                                      ? '$_feedback, $bannerText'
                                      : bannerText,
                                  child: Material(
                                    color: colors.bgSecondary,
                                    borderRadius: radii.rMd,
                                    child: InkWell(
                                      borderRadius: radii.rMd,
                                      onTap: !allowed
                                          ? () => showModalBottomSheet<void>(
                                              useRootNavigator: true,
                                              isScrollControlled: true,
                                              useSafeArea: true,
                                              context: context,
                                              builder: (context) => Consumer(
                                                builder: (context, ref, _) {
                                                  ref.listen(
                                                    healthAllowedProvider,
                                                    (_, ok) {
                                                      if (ok &&
                                                          ModalRoute.of(
                                                                context,
                                                              )?.isCurrent ==
                                                              true) {
                                                        Navigator.pop(context);
                                                      }
                                                    },
                                                  );
                                                  return const FractionallySizedBox(
                                                    heightFactor: .88,
                                                    child: SafeArea(
                                                      child: HealthPermission(),
                                                    ),
                                                  );
                                                },
                                              ),
                                            )
                                          : syncing
                                          ? null
                                          : _retryPending,
                                      child: Container(
                                        constraints: const BoxConstraints(
                                          minHeight: 48,
                                        ),
                                        padding: EdgeInsets.symmetric(
                                          horizontal: narrowStatus
                                              ? 6
                                              : AppSpacing.s4,
                                          vertical: narrowStatus
                                              ? 6
                                              : AppSpacing.s3,
                                        ),
                                        child: Row(
                                          crossAxisAlignment: mergeRetry
                                              ? CrossAxisAlignment.start
                                              : CrossAxisAlignment.center,
                                          children: <Widget>[
                                            if (syncing)
                                              SizedBox(
                                                width: 24,
                                                height: 24,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: colors.brandAccent,
                                                    ),
                                              )
                                            else
                                              Icon(
                                                allowed
                                                    ? Icons.cloud_upload_rounded
                                                    : Icons.lock_outline,
                                                color: colors.brandAccent,
                                              ),
                                            const SizedBox(
                                              width: AppSpacing.s2,
                                            ),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  if (mergeRetry && !syncing)
                                                    Text(
                                                      errorText!,
                                                      style: textStyles.textSm
                                                          .copyWith(
                                                            color: colors
                                                                .textPrimary,
                                                          ),
                                                    ),
                                                  Text(
                                                    statusText,
                                                    style: textStyles.textSm
                                                        .copyWith(
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: syncing
                                                              ? colors
                                                                    .textPrimary
                                                              : colors
                                                                    .actionPrimary,
                                                        ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            // 五入口（D-16 + 扫码扩充 + 记运动）：拍照识别 / 语音录入 /
                            // 常吃复用 / 扫码记 / 记运动（无 GMS 设备手动兜底，设备级纯本地）。
                            // 优先五项同排，宽度不够时按三项、两项换行，
                            // 故不放搜索框右侧图标（与三入口同排样式，层级一致）。
                            // 薄荷走查 P2：拍照记为最高频 AI 入口，主色描边 + 浅主色底
                            // 提升视觉权重，其余三格保持原样。
                            // 键盘弹起时整行让位结果卡主流程（小屏 + 键盘下非 flex 兄弟
                            // 会挤压结果卡把确认按钮顶出屏，真机走查）。
                            if (!keyboardVisible && !shortLog && !narrowEditor)
                              Padding(
                                padding: compactActions
                                    ? const EdgeInsets.fromLTRB(8, 4, 8, 4)
                                    : const EdgeInsets.fromLTRB(16, 8, 16, 12),
                                child: _EntryActions(
                                  compact: compactActions,
                                  children: <_EntryCard>[
                                    _EntryCard(
                                      icon: Icons.photo_camera_rounded,
                                      label: s.entryPhoto,
                                      highlighted: true,
                                      onTap: () => _onEntryTap(
                                        'camera',
                                        () => unawaited(
                                          startPhotoRecognition(context, ref),
                                        ),
                                      ),
                                    ),
                                    _EntryCard(
                                      icon: Icons.mic_none_rounded,
                                      label: s.entryVoice,
                                      onTap: () => _onEntryTap(
                                        'voice',
                                        () => unawaited(
                                          startVoiceInput(context, ref),
                                        ),
                                      ),
                                    ),
                                    _EntryCard(
                                      icon: Icons.favorite_border_rounded,
                                      label: s.entryFrequent,
                                      onTap: () => _onEntryTap(
                                        'frequent',
                                        () => unawaited(
                                          startFrequentPick(context),
                                        ),
                                      ),
                                    ),
                                    _EntryCard(
                                      icon: Icons.qr_code_scanner_rounded,
                                      label: BarcodeStrings.of(context).entry,
                                      onTap: () => _onEntryTap(
                                        'barcode',
                                        () => unawaited(
                                          startBarcodeScan(context, ref),
                                        ),
                                      ),
                                    ),
                                    // 记运动（无 GMS 设备手动兜底；设备级纯本地不上行）。
                                    _EntryCard(
                                      icon: Icons.directions_run_rounded,
                                      label: s.entryExercise,
                                      onTap: () => _onEntryTap(
                                        'exercise',
                                        () => unawaited(
                                          startExerciseLog(context, ref),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (showLightSection &&
                                !keyboardVisible &&
                                !undoVisible &&
                                selected == null)
                              const LightRecordSection(),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: Flex(
                        direction: sideBySide ? Axis.horizontal : Axis.vertical,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 搜索结果列表（与确认卡并存时 1:3 分享高度——确认为主操作
                          // 占大头；确认卡内部可滚，小屏键盘顶起时按钮不再被顶出屏幕，
                          // 真机走查）。
                          Expanded(
                            flex: tight ? 0 : 1,
                            child: Offstage(
                              offstage: tight,
                              child: SizedBox(
                                height: tight ? constraints.maxHeight : null,
                                child: Builder(
                                  builder: (context) {
                                    // 优化点 2：搜索框为空且今日有记录 → 「今日记录」
                                    // 餐次分组列表（对标薄荷记录页，替代空查询下的
                                    // 前 20 条库内浏览列表）；无今日记录时保持原行为。
                                    final queryEmpty = ref
                                        .watch(recordSearchQueryProvider)
                                        .trim()
                                        .isEmpty;
                                    final todayEntries =
                                        ref.watch(todayEntriesProvider).value ??
                                        const <FoodEntry>[];
                                    if (queryEmpty &&
                                        todayEntries.isNotEmpty &&
                                        !(sideBySide && selected != null)) {
                                      final owner = ref.read(
                                        recordRepositoryProvider,
                                      );
                                      return NotificationListener<
                                        ScrollUpdateNotification
                                      >(
                                        onNotification: (event) {
                                          if (event.dragDetails != null &&
                                              _revealEntry != null) {
                                            setState(_stopFollowing);
                                          }
                                          return false;
                                        },
                                        child: PageStorage(
                                          bucket: _mealStorage,
                                          child: TodayMealList(
                                            key: PageStorageKey(
                                              todayEntries.first.localDate,
                                            ),
                                            onChanged: (id, saved) =>
                                                _entryChanged(owner, id, saved),
                                            entries: todayEntries,
                                            highlightId: _highlightEntry,
                                            revealId: _revealEntry,
                                          ),
                                        ),
                                      );
                                    }
                                    if (foods.isEmpty) {
                                      // 空态收敛 AppStateView（v1.16.0）：ListView 本体可滚，
                                      // 键盘顶起高度不足时可滚而不溢出（走查 Y1 口径不变）。
                                      if (constraints.maxHeight < 380) {
                                        return ListView(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                          ),
                                          children: [
                                            Text(
                                              s.searchEmpty,
                                              textAlign: TextAlign.center,
                                              style: textStyles.textSm,
                                            ),
                                            FilledButton(
                                              onPressed: () => unawaited(
                                                startCustomFoodFlow(
                                                  context,
                                                  ref,
                                                  initialName: ref
                                                      .read(
                                                        recordSearchQueryProvider,
                                                      )
                                                      .trim(),
                                                ),
                                              ),
                                              child: Text(cs.cta),
                                            ),
                                          ],
                                        );
                                      }
                                      return AppStateView(
                                        icon: Icons.search_off_rounded,
                                        title: s.searchEmpty,
                                        // K2 自定义食物入口（搜索无结果 CTA）；搜索词预填
                                        // 菜名（语音/键盘「没找到」预填后同样受益）。
                                        ctaLabel: cs.cta,
                                        onCta: () => unawaited(
                                          startCustomFoodFlow(
                                            context,
                                            ref,
                                            initialName: ref
                                                .read(recordSearchQueryProvider)
                                                .trim(),
                                          ),
                                        ),
                                      );
                                    }
                                    final query = ref
                                        .watch(recordSearchQueryProvider)
                                        .trim();
                                    final resultsList = ListView.builder(
                                      // 尾部固定「添加」行：搜索词非空即出现，与命中数无关
                                      // （走查：模糊匹配总返回不相干命中 → 空态 CTA 永不
                                      // 露面，用户仍说「没有添加新食物的地方」）。
                                      itemCount:
                                          foods.length +
                                          (query.isEmpty ? 0 : 1),
                                      itemBuilder: (context, index) {
                                        if (index == foods.length) {
                                          return ListTile(
                                            leading: Icon(
                                              Icons.add_circle_outline_rounded,
                                              color: colors.brandPrimary,
                                            ),
                                            title: Text(
                                              s.searchAddRow(query),
                                              style: textStyles.textBase
                                                  .copyWith(
                                                    color: colors.actionPrimary,
                                                  ),
                                            ),
                                            onTap: () => unawaited(
                                              startCustomFoodFlow(
                                                context,
                                                ref,
                                                initialName: query,
                                              ),
                                            ),
                                          );
                                        }
                                        final food = foods[index];
                                        return ListTile(
                                          shape: Border(
                                            bottom: BorderSide(
                                              width: 0.5,
                                              color: colors.textSecondary
                                                  .withValues(alpha: .16),
                                            ),
                                          ),
                                          selected: selected?.id == food.id,
                                          selectedTileColor: colors
                                              .actionPrimary
                                              .withValues(alpha: .10),
                                          trailing: inlineDetails
                                              ? IconButton(
                                                  icon: const Icon(
                                                    Icons.info_outline,
                                                  ),
                                                  tooltip:
                                                      MaterialLocalizations.of(
                                                        context,
                                                      ).moreButtonTooltip,
                                                  onPressed: () =>
                                                      _openFoodDetail(food),
                                                )
                                              : null,
                                          title: Row(
                                            children: <Widget>[
                                              Flexible(
                                                child: Text(
                                                  // 占位行（名称==id）回退「未知食物」。
                                                  displayFoodName(
                                                    t,
                                                    food,
                                                    isEn: isEn,
                                                  ),
                                                  style: textStyles.textBase,
                                                ),
                                              ),
                                              // 自定义/社区食物状态标签（K2 众包：自定义 /
                                              // 审核中 / 已共享 / 未通过 / 社区，null 不显示）。
                                              if (cs.badgeFor(food)
                                                  case final badgeText?)
                                                Container(
                                                  margin: const EdgeInsets.only(
                                                    left: AppSpacing.s2,
                                                  ),
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal:
                                                            AppSpacing.s2,
                                                        vertical: AppSpacing.s1,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: colors.brandAccent
                                                        .withValues(
                                                          alpha: 0.14,
                                                        ),
                                                    borderRadius: radii.rSm,
                                                  ),
                                                  child: Text(
                                                    badgeText,
                                                    style: textStyles.textXs
                                                        .copyWith(
                                                          color: colors
                                                              .textPrimary,
                                                        ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                          subtitle: Text(
                                            '${food.kcalPer100g.round()} '
                                            '${s.kcalUnit}/100${s.gramUnit}',
                                            style: textStyles.textSm.copyWith(
                                              color: colors.textSecondary,
                                            ),
                                          ),
                                          onTap: inlineDetails
                                              ? () => _selectFood(food)
                                              : () => _openFoodDetail(food),
                                        );
                                      },
                                    );

                                    // 搜索结果区滚动深度（§4.2 scroll_depth 组件级：
                                    // component_id=search_results，容器内每档位只报一次）。
                                    return ScrollDepthTracker(
                                      page: 'record',
                                      componentId: 'search_results',
                                      child: resultsList,
                                    );
                                  },
                                ),
                              ),
                            ),
                          ),

                          // 可编辑识别结果卡（食物名 + 份量 + 实时营养预览 + 确认）。
                          if (selected != null && !searching)
                            // 结果卡占剩余空间的大头（Flexible flex 3 vs 结果列表 1）：
                            // 小屏/键盘顶起时卡内内容区内部滚动、确认按钮常驻卡底
                            // （见 _SelectedFoodCard）。旧实现：无上限 → 卡片溢出屏幕、
                            // 按钮被裁半（真机走查）；v1.13.9 ConstrainedBox(90%)+整卡
                            // 内滚 → 键盘下非 flex 兄弟（入口行/搜索框）+ 卡仍超 body
                            // 高，页面 Column 溢出、按钮随内容滚出卡可视区
                            // （360x640+键盘复现）。
                            Flexible(
                              flex: sideBySide
                                  ? 1
                                  : (keyboardVisible &&
                                            constraints.maxHeight > 410
                                        ? 7
                                        : 3),
                              child: _SelectedFoodCard(
                                compact: keyboardVisible || narrowEditor,
                                wide: sideBySide,
                                tight: tight,
                                onAgain: () => unawaited(_confirm(again: true)),
                                food: selected,
                                isEn: isEn,
                                amountController: _amountController,
                                onConfirm: () => unawaited(_confirm()),
                                busy: _confirming,
                                saveFailed:
                                    _failedDraftRevision == _draftRevision,
                                onClose: () {
                                  _drafts.remove(selected.id);
                                  _endContinuation();
                                  ref
                                          .read(
                                            recordSelectedFoodProvider.notifier,
                                          )
                                          .state =
                                      null;
                                  ref
                                      .read(recordEntrySourceProvider.notifier)
                                      .state = EntrySource
                                      .manual;
                                  ref
                                          .read(
                                            recordLowConfidenceProvider
                                                .notifier,
                                          )
                                          .state =
                                      false;
                                  ref
                                          .read(recordMealTypeProvider.notifier)
                                          .state =
                                      null;
                                },
                                shadows: shadows,
                              ),
                            ),
                        ],
                      ),
                    ),
                    // 今日聚合（本地预估，§2.6 注明待云端校准；键盘顶起时
                    // 收起此行给主流程让位，走查 Y1；结果卡展开时同样让位——
                    // 优化点 2 餐次 chips 行加高结果卡后，小屏二者并存会溢出）。
                    if (!splitLog &&
                        (MediaQuery.textScalerOf(context).scale(14) <= 18 ||
                            constraints.maxHeight >= 680) &&
                        constraints.maxHeight >= 360 &&
                        today != null &&
                        today.entryCount > 0 &&
                        !keyboardVisible &&
                        selected == null)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.s4,
                          vertical: AppSpacing.s1,
                        ),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: AppSpacing.s2,
                            children: <Widget>[
                              Text(
                                '${s.loggedToday(today.entryCount)} · '
                                '${s.todayKcal(formatEntryKcal(today.kcal))}',
                                style: textStyles.textSm.copyWith(
                                  color: colors.textSecondary,
                                ),
                              ),
                              // 断食期用餐标记（阶段 C：当日含断食窗口内入账记录时展示）。
                              if ((ref
                                          .watch(todayDuringFastCountProvider)
                                          .value ??
                                      0) >
                                  0)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: AppSpacing.s2,
                                    vertical: AppSpacing.s1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colors.brandAccent.withValues(
                                      alpha: 0.14,
                                    ),
                                    borderRadius: radii.rSm,
                                  ),
                                  child: Text(
                                    s.duringFastBadge,
                                    style: textStyles.textXs.copyWith(
                                      color: colors.textPrimary,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// EntrySource → 事件字典 entry_type 枚举（§3.3：photo → camera）。
  static String _entryEventType(EntrySource source) => switch (source) {
    EntrySource.photo => 'camera',
    EntrySource.voice => 'voice',
    EntrySource.frequent => 'frequent',
    EntrySource.manual => 'manual',
    EntrySource.barcode => 'barcode',
  };
}

class _UndoTime extends StatefulWidget {
  const _UndoTime({required this.repository, required this.id});
  final RecordRepository repository;
  final String id;

  @override
  State<_UndoTime> createState() => _UndoTimeState();
}

class _UndoTimeState extends State<_UndoTime> {
  Timer? _tick;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  // Read the original deadline. Reopening or rotating never extends the window.
  void _refresh() {
    final left = widget.repository.undoRemaining(widget.id);
    _seconds = (left.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    if (_seconds > 0) {
      _tick = Timer(
        left - Duration(seconds: _seconds - 1),
        () => setState(_refresh),
      );
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
    Translations.of(context).record.page.undoTime(seconds: _seconds),
    style: Theme.of(context).extension<AppTextStyles>()!.textXs,
  );
}

/// Keep actions readable instead of squeezing five translated labels into one row.
class _EntryActions extends StatelessWidget {
  const _EntryActions({required this.children, required this.compact});
  final bool compact;
  final List<_EntryCard> children;

  @override
  Widget build(BuildContext context) {
    final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
      1.0,
      1.5,
    );
    final minWidth =
        (LocaleSettings.currentLocale == AppLocale.en ? 74 : 56) * scale;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (compact) {
          final width = constraints.maxWidth / children.length;
          final withLabels =
              width >=
                  (LocaleSettings.currentLocale == AppLocale.en ? 58 : 48) *
                      scale &&
              MediaQuery.sizeOf(context).height >= 340;
          return Wrap(
            alignment: WrapAlignment.spaceEvenly,
            children: [
              for (final item in children)
                IconButton(
                  tooltip: item.label,
                  padding: withLabels
                      ? const EdgeInsets.symmetric(horizontal: 2, vertical: 6)
                      : null,
                  icon: withLabels
                      ? SizedBox(
                          width: width.floorToDouble() - 4,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(item.icon, size: 20),
                              Text(
                                item.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(
                                  context,
                                ).extension<AppTextStyles>()!.textXs,
                              ),
                            ],
                          ),
                        )
                      : Icon(item.icon),
                  onPressed: item.onTap,
                  color: Theme.of(
                    context,
                  ).extension<AppColors>()!.actionPrimary,
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                ),
            ],
          );
        }
        final capacity = ((constraints.maxWidth + 8) / (minWidth + 8))
            .floor()
            .clamp(2, children.length);
        final columns = capacity == 4 ? 3 : capacity;
        // Keep all secondary entry methods reachable at large text sizes while
        // reserving space for search, the draft and its primary confirmation.
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.35,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (
                  var start = 0;
                  start < children.length;
                  start += columns
                ) ...[
                  if (start > 0) const SizedBox(height: AppSpacing.s2),
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (
                          var offset = 0;
                          offset < columns && start + offset < children.length;
                          offset++
                        ) ...[
                          if (offset > 0) const SizedBox(width: AppSpacing.s2),
                          children[start + offset],
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 三入口占位卡片（≥44px 触控区，M8 基线）。
///
/// [highlighted]（薄荷走查 P2）：拍照记主入口专用——主色描边 + 浅主色
/// 底 + 主色文字，与其余三格区分但同构（尺寸/圆角/阴影不变）。
class _EntryCard extends StatelessWidget {
  const _EntryCard({
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    return Expanded(
      child: Semantics(
        button: true,
        label: label,
        child: Material(
          color: highlighted
              ? colors.brandPrimary.withValues(alpha: 0.08)
              : colors.bgSecondary,
          borderRadius: radii.rLg,
          child: InkWell(
            borderRadius: radii.rLg,
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 64),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
              decoration: AppSurfaces.card(colors, shadows, onMaterial: true)
                  .copyWith(
                    border: highlighted
                        ? Border.all(color: colors.brandPrimary, width: 1.5)
                        : null,
                  ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(icon, color: colors.brandPrimary),
                  const SizedBox(height: AppSpacing.s1),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: highlighted
                        ? textStyles.textSm.copyWith(
                            color: colors.actionPrimary,
                            fontWeight: FontWeight.w600,
                          )
                        : textStyles.textSm,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 可编辑结果卡：食物名 + 份量编辑 + 营养实时重算 + 确认按钮。
class _SelectedFoodCard extends ConsumerWidget {
  const _SelectedFoodCard({
    required this.compact,
    required this.tight,
    required this.wide,
    required this.onAgain,
    required this.food,
    required this.isEn,
    required this.amountController,
    required this.onConfirm,
    required this.busy,
    required this.saveFailed,
    required this.onClose,
    required this.shadows,
  });

  final bool compact;
  final bool tight;
  final bool wide;
  final VoidCallback onAgain;
  final Food food;
  final bool isEn;
  final TextEditingController amountController;
  final VoidCallback onConfirm;
  final bool busy;
  final bool saveFailed;
  final VoidCallback onClose;
  final AppShadows shadows;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final s = RecordStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final nutrition = ref.watch(recordDraftNutritionProvider);
    final lowConfidence = ref.watch(recordLowConfidenceProvider);
    // 份量必填引导（走查「选中后不知道下一步干嘛」）：空/非法份量 →
    // 确认禁用 + 行内提示，替代「按钮看似可点、点了才弹错误吐司」。
    final amountText = ref.watch(recordAmountTextProvider);
    final parsedAmount = parseFoodAmount(amountText);
    final amountValid = parsedAmount != null && parsedAmount > 0;

    // On tablets the floating number pad often sits above its anchor and
    // reports no bottom inset. Keep the food and meal below that anchor.
    final header = Row(
      children: <Widget>[
        Expanded(
          child: Text(
            displayFoodName(t, food, isEn: isEn),
            style: textStyles.textLg,
          ),
        ),
        IconButton(
          icon: const Icon(Icons.close),
          onPressed: onClose,
          tooltip: s.cancelAction,
        ),
      ],
    );
    return Container(
      margin: EdgeInsets.all(
        tight
            ? 0
            : compact
            ? 8
            : 16,
      ),
      padding: EdgeInsets.all(
        tight
            ? 4
            : compact
            ? 10
            : 16,
      ),
      decoration: BoxDecoration(
        color: colors.bgSecondary,
        borderRadius: radii.rLg,
        boxShadow: shadows.shadowMd,
      ),
      child: Flex(
        direction: tight ? Axis.horizontal : Axis.vertical,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: tight
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: <Widget>[
          // 内容区超高（小屏/大字体/键盘）内部滚动；确认按钮固定在滚动区外
          // 常驻卡底——v1.13.9 封顶内滚后按钮仍可能随内容滚出（真机走查）。
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 低置信度标「请确认」（PRD M3：不直接入账高风险结果）。
                  if (lowConfidence && !tight)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.s2),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.s2,
                          vertical: AppSpacing.s1,
                        ),
                        decoration: BoxDecoration(
                          color: colors.brandAccent.withValues(alpha: 0.14),
                          borderRadius: radii.rSm,
                        ),
                        child: Text(
                          s.cardPleaseConfirm,
                          style: textStyles.textXs.copyWith(
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                    ),
                  if (!tight && !wide) header,
                  const SizedBox(height: AppSpacing.s2),
                  TextField(
                    key: const ValueKey('portion-editor'),
                    controller: amountController,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    style: textStyles.textBase,
                    decoration: portionInputDecoration(
                      t: t,
                      colors: colors,
                      radii: radii,
                      dense: tight || compact,
                      invalidColor: !amountValid && amountText.isNotEmpty
                          ? Theme.of(context).colorScheme.error
                          : null,
                      helperText: amountValid || tight
                          ? null
                          : portionHint(context, amountText),
                      // 卡片底色 bgSecondary：输入框回填 bgPrimary 保持分层。
                      fillColor: colors.bgPrimary,
                    ),
                    onChanged: (value) =>
                        ref.read(recordAmountTextProvider.notifier).state =
                            value,
                  ),
                  const SizedBox(height: AppSpacing.s2),
                  if (wide) header,
                  if (!tight) const MealTypeChips(),
                  const SizedBox(height: AppSpacing.s2),
                  // 份量修改 → 营养换算实时更新（US-3.1）。
                  if (!tight && nutrition != null)
                    Wrap(
                      spacing: AppSpacing.s2,
                      runSpacing: AppSpacing.s1,
                      children: <Widget>[
                        _NutritionChip(
                          label: s.nutritionKcal,
                          value:
                              '${formatEntryKcal(nutrition.kcal)} ${s.kcalUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionProtein,
                          value:
                              '${nutrition.proteinG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionCarb,
                          value:
                              '${nutrition.carbG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                        _NutritionChip(
                          label: s.nutritionFat,
                          value:
                              '${nutrition.fatG.toStringAsFixed(1)} '
                              '${s.gramUnit}',
                        ),
                      ],
                    ),
                  const SizedBox(height: AppSpacing.s2),

                  if (saveFailed)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        Translations.of(context).record.page.saveFailed,
                      ),
                    ),
                ],
              ),
            ),
          ),
          SizedBox(height: AppSpacing.s3, width: tight ? 8 : null),
          Flexible(
            flex: tight ? 1 : 0,
            child: SingleChildScrollView(
              primary: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (tight)
                    Row(
                      children: [
                        Expanded(
                          child: !amountValid && amountText.isNotEmpty
                              ? PortionRangeHint(amountText)
                              : Text(
                                  displayFoodName(t, food, isEn: isEn),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                        ),
                        if (nutrition != null)
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '${formatEntryKcal(nutrition.kcal)} ${s.kcalUnit}',
                              ),
                            ),
                          ),
                        MealMenu(
                          value:
                              ref.watch(recordMealTypeProvider) ??
                              suggestMealType(DateTime.now().hour),
                          onChanged: busy
                              ? null
                              : (meal) =>
                                    ref
                                            .read(
                                              recordMealTypeProvider.notifier,
                                            )
                                            .state =
                                        meal,
                        ),
                        IconButton(
                          onPressed: () => FocusScope.of(context).unfocus(),
                          tooltip: MaterialLocalizations.of(
                            context,
                          ).closeButtonTooltip,
                          icon: const Icon(Icons.keyboard_hide_outlined),
                        ),
                      ],
                    ),
                  PortionActions(
                    compact: tight,
                    onAnother: amountValid && !busy ? onAgain : null,
                    confirm: amountValid
                        ? BusyFilledButton(
                            label: s.confirm,
                            busyLabel: Translations.of(
                              context,
                            ).record.page.saving,
                            busy: busy,
                            onPressed: onConfirm,
                          )
                        : FilledButton(
                            onPressed: null,
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(
                                AppSpacing.s12,
                              ),
                            ),
                            child: Text(s.confirm, style: textStyles.textBase),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NutritionChip extends StatelessWidget {
  const _NutritionChip({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s2,
        vertical: AppSpacing.s1,
      ),
      decoration: BoxDecoration(
        color: colors.bgPrimary,
        borderRadius: radii.rSm,
      ),
      child: Text(
        '$label $value',
        style: textStyles.textXs.copyWith(color: colors.textSecondary),
      ),
    );
  }
}
