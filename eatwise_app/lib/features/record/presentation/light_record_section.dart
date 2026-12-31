import 'dart:async';

import 'package:eatwise/core/analytics/analytics_context.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/analytics/analytics_service.dart';
import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/network/network_providers.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_shadows.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/time/day_change.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/account/application/weight_unit_controller.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/account/presentation/profile_number_field.dart'
    show WeightSuggestion;
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/record/application/water_reminder_planner.dart'
    show rescheduleWaterReminders;
import 'package:eatwise/features/record/data/water_log_repository.dart';
import 'package:eatwise/features/record/domain/meal_type.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/record/presentation/record_strings.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String lightRecordMealPeriod(DateTime at) =>
    suggestMealType(at.toLocal().hour).name;

/// M3 轻量记录区（PRD M3 功能点 4）：饮水快捷档位一键入账 + 当日累计
/// （目标 2000ml〔假设〕标注）+ D-11 撤销；体重数字录入（kg，同日覆写），
/// 写入 M6 [WeightLogStore] 端口，趋势直接生效。
///
/// 与饮食记录同页的轻量区（三入口之下、搜索框之上），保持记录页布局一致性。
class LightRecordSection extends ConsumerWidget {
  const LightRecordSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return const Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.s4,
        0,
        AppSpacing.s4,
        AppSpacing.s2,
      ),
      // 走查：两卡片高度/样式不一致——stretch + IntrinsicHeight 拉平到
      // 同高（体重卡内容用 Spacer 贴底），值行字号与饮水卡统一 textSm。
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(flex: 3, child: _WaterCard()),
            SizedBox(width: AppSpacing.s2),
            Expanded(flex: 2, child: _WeightCard()),
          ],
        ),
      ),
    );
  }
}

/// 饮水卡：当日累计（目标标注）+ 快捷档位一键入账 + 撤销吐司（D-11）。
class _WaterCard extends ConsumerWidget {
  const _WaterCard();

  /// 一键入账（乐观更新：累计经流即时刷新）+「已记录·撤销」吐司。
  Future<void> _add(
    BuildContext context,
    WidgetRef ref,
    RecordStrings s,
    int amountMl,
  ) async {
    final repo = ref.read(waterLogRepositoryProvider);
    final analytics = ref.read(analyticsServiceProvider);
    final messenger = ScaffoldMessenger.of(context);
    final flowId = analytics.startRecordFlow();
    final log = await repo.add(amountMl);
    // 喝水入账 → 立即重排喝水提醒（达标即停发 + 建议量随剩余量收敛）。
    rescheduleWaterReminders(ref);
    // 记录后触发一轮同步（饮水 pending 队列上行，§2.1）。
    try {
      unawaited(ref.read(recordSyncEngineProvider).syncNow());
    } on Object {
      // 防御：同步引擎未装配（如测试环境仅注入仓储）时跳过。
    }
    final flow = analytics.endRecordFlow(flowId);
    final confirmedAtMs = DateTime.now().millisecondsSinceEpoch;
    // 饮水记录成功（§3.3 record_flow_success，record_kind=water；
    // 饮水量数值属健康明细不上报 §1.6-3；sync_state=pending：本地落库待上行）。
    analytics.track(
      'record_flow_success',
      properties: <String, Object?>{
        'flow_id': flowId,
        'duration_ms': flow?.durationMs ?? 0,
        'step_count': 1,
        'entry_type': 'manual',
        'item_count': 1,
        'record_kind': 'water',
        'is_edited': false,
        'meal_period': _mealPeriod(),
        'sync_state': 'pending',
      },
      flushNow: true,
    );
    // 连续入账：新吐司立即顶替旧的，保证「撤销」永远对应最近一次（D-11）。
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(s.toastRecorded),
        duration: repo.undoWindow,
        // D-11 撤销窗 10 秒：Flutter ≥3.44 带 action 的 SnackBar 默认
        // persist=true（不自动消失），必须显式置 false。
        persist: false,
        action: SnackBarAction(
          label: s.toastUndo,
          onPressed: () => unawaited(
            _undo(context, ref, analytics, repo, s, log.localId, confirmedAtMs),
          ),
        ),
      ),
    );
  }

  /// D-11 撤销：撤回该条（乐观更新回滚）。
  Future<void> _undo(
    BuildContext context,
    WidgetRef ref,
    AnalyticsService analytics,
    WaterLogRepository repo,
    RecordStrings s,
    String localId,
    int confirmedAtMs,
  ) async {
    final ok = await repo.undo(localId);
    if (ok) {
      // 撤销后当日总量回落：重排喝水提醒（达标撤销后恢复提醒）。
      rescheduleWaterReminders(ref);
      // 撤销 tombstone 上行（已上行记录）。
      try {
        unawaited(ref.read(recordSyncEngineProvider).syncNow());
      } on Object {
        // 防御：同步引擎未装配（如测试环境仅注入仓储）时跳过。
      }
      analytics.track(
        'record_undo_click',
        properties: <String, Object?>{
          'record_id_hash': anonymizedContentId(localId),
          'after_ms': DateTime.now().millisecondsSinceEpoch - confirmedAtMs,
        },
      );
    }
    if (ok && context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(s.toastUndone)));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = RecordStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    final total = ref.watch(todayWaterTotalProvider).value ?? 0;

    return Container(
      padding: const EdgeInsets.all(AppSpacing.s4),
      decoration: AppSurfaces.card(colors, shadows),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.water_drop_rounded,
                size: 20,
                color: colors.brandPrimary,
              ),
              const SizedBox(width: AppSpacing.s1),
              Expanded(
                child: Text(
                  s.waterTitle,
                  style: textStyles.textSm,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s1),
          // 当日累计 / 目标（〔假设〕2000ml 标注）。
          Text(
            s.waterProgress(total, WaterLogRepository.dailyGoalMl),
            style: textStyles.textSm.copyWith(color: colors.textPrimary),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: AppSpacing.s2),
          Row(
            children: <Widget>[
              for (final ml in WaterLogRepository.quickAmountsMl) ...<Widget>[
                if (ml != WaterLogRepository.quickAmountsMl.first)
                  const SizedBox(width: AppSpacing.s1),
                Expanded(
                  child: Semantics(
                    button: true,
                    label: s.waterQuickAddLabel(ml),
                    child: Material(
                      color: colors.bgPrimary,
                      borderRadius: radii.rMd,
                      child: InkWell(
                        borderRadius: radii.rMd,
                        onTap: () => unawaited(_add(context, ref, s, ml)),
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 44),
                          alignment: Alignment.center,
                          child: Text(
                            '+$ml',
                            style: textStyles.textSm.copyWith(
                              color: colors.actionPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// 按本地时间推断餐段（§3.3 meal_period；与记录页同口径〔假设〕）。
  static String _mealPeriod() => lightRecordMealPeriod(DateTime.now());
}

/// 体重卡：展示当日体重（未记录提示「记一下」），点按弹数字录入对话框。
class _WeightCard extends ConsumerStatefulWidget {
  const _WeightCard();
  @override
  ConsumerState<_WeightCard> createState() => _WeightCardState();
}

String _displayWeight(RecordStrings s, double kg, WeightUnit unit) =>
    unit == WeightUnit.jin
    ? '${weightText(displayJin(kg))} ${s.weightUnitJin}'
    : s.weightCurrent(weightText(kg));

class _WeightCardState extends ConsumerState<_WeightCard> {
  bool _retrying = false;
  Future<void> _review(MapEntry<String, WeightLogEntry> item) async {
    if (_retrying) return;
    // The record page removes its card in landscape. The root route owns
    // the review and may outlive that card, but never the account session.
    final host = Navigator.of(context, rootNavigator: true).context;
    final scope = ProviderScope.containerOf(host, listen: false);
    final store = scope.read(weightLogStoreProvider);
    final epoch = scope.read(tokenStoreProvider).sessionEpoch;
    bool active() =>
        scope.read(healthAllowedProvider) &&
        identical(store, scope.read(weightLogStoreProvider)) &&
        scope.read(tokenStoreProvider).sessionEpoch == epoch;
    final s = RecordStrings.of(context);
    setState(() => _retrying = true);
    try {
      final cloud = await scope
          .read(weightLogSyncProvider)
          .latest(store, item.key);
      if (!host.mounted ||
          !active() ||
          (mounted &&
              (!TickerMode.valuesOf(context).enabled ||
                  ModalRoute.of(context)?.isCurrent == false))) {
        return;
      }
      final unit = scope.read(weightUnitProvider);
      Widget comparison(String source, WeightLogEntry? row) {
        final fat = row?.bodyFatPct;
        return Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(source, style: Theme.of(host).textTheme.titleSmall),
              if (row == null || row.deleted)
                Text(s.noWeight)
              else ...[
                Text('${s.weightTitle}  ${_displayWeight(s, row.kg, unit)}'),
                Text(
                  '${s.fatTitle}  ${fat == null ? s.missingFat : "${fat.toStringAsFixed(1)}%"}',
                ),
              ],
            ],
          ),
        );
      }

      final local = await showDialog<bool>(
        context: host,
        builder: (ctx) => Consumer(
          builder: (ctx, r, _) {
            final route = ModalRoute.of(ctx);
            if (!identical(r.watch(weightLogStoreProvider), store) ||
                !r.watch(healthAllowedProvider) ||
                !active()) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (route?.isActive == true) {
                  route!.navigator?.removeRoute(route);
                }
              });
              return const SizedBox.shrink();
            }
            final actions = <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(s.cancelAction),
              ),
              if (!item.value.deleted || cloud != null)
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(item.value.deleted ? s.removeCloud : s.useDevice),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(s.useCloud),
              ),
            ];
            final scrollActions =
                MediaQuery.sizeOf(ctx).height < 440 ||
                MediaQuery.textScalerOf(ctx).scale(16) > 22;
            return AlertDialog(
              scrollable: true,
              title: Text('${s.reviewWeight} · ${item.key}'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.weightConflict),
                  comparison(s.deviceValue, item.value),
                  comparison(s.cloudValue, cloud),
                  if (!item.value.deleted &&
                      cloud != null &&
                      !cloud.deleted &&
                      (item.value.bodyFatPct == null) !=
                          (cloud.bodyFatPct == null))
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(s.replaceBoth),
                    ),
                  if (scrollActions)
                    Wrap(alignment: WrapAlignment.end, children: actions),
                ],
              ),
              actions: scrollActions ? null : actions,
            );
          },
        ),
      );
      if (local == null || !host.mounted || !active()) return;
      final ok = await store.resolve(
        item.key,
        item.value,
        cloud,
        useLocal: local,
      );
      if (!host.mounted || !active()) return;
      if (!ok) {
        ScaffoldMessenger.of(
          host,
        ).showSnackBar(SnackBar(content: Text(s.weightChanged)));
        return;
      }
      if (local) unawaited(scope.read(recordSyncEngineProvider).syncNow());
    } on Object {
      if (host.mounted && active()) {
        ScaffoldMessenger.of(
          host,
        ).showSnackBar(SnackBar(content: Text(s.checkFailed)));
      }
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  Future<void> _retry() async {
    if (_retrying) return;
    final store = ref.read(weightLogStoreProvider);
    final epoch = ref.read(tokenStoreProvider).sessionEpoch;
    final day = localDayKey(ref.read(localDayProvider));
    final key = store.entryForDay(day)?.clientRequestId;
    setState(() => _retrying = true);
    try {
      await ref.read(recordSyncEngineProvider).syncNow(propagateErrors: true);
    } on Object {
      // The persisted queue determines the outcome, including partial success.
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
    if (!mounted ||
        !identical(store, ref.read(weightLogStoreProvider)) ||
        epoch != ref.read(tokenStoreProvider).sessionEpoch ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    if (!ref.read(healthAllowedProvider) ||
        day != localDayKey(ref.read(localDayProvider))) {
      return;
    }
    final row = store.entryForDay(day);
    if (row != null && row.clientRequestId != key) return;
    final s = RecordStrings.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          row == null || row.synced
              ? s.syncedWeight
              : row.conflict
              ? s.weightConflict
              : switch (ref.read(weightLogSyncProvider).lastFailure) {
                  NetworkApiException() => s.weightOffline,
                  TimeoutApiException() => s.weightTimeout,
                  BusinessApiException(httpStatus: 401) => s.weightLogin,
                  BusinessApiException() => s.weightService,
                  _ => s.retryFailed,
                },
        ),
      ),
    );
  }

  /// 打开体重录入对话框；保存成功 → record_flow_success（record_kind=
  /// weight，体重数值不上报 §1.6-3），取消/关闭 → record_flow_abandon。
  Future<void> _openDialog(
    BuildContext context,
    WidgetRef ref,
    WeightLogEntry? current,
  ) async {
    final analytics = ref.read(analyticsServiceProvider);
    final flowId = analytics.startRecordFlow();
    final store = ref.read(weightLogStoreProvider);
    final epoch = ref.read(tokenStoreProvider).sessionEpoch;
    final day = localDayKey(ref.read(localDayProvider));
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) =>
          _WeightDialog(current: current, store: store, day: day, epoch: epoch),
    );
    if (!context.mounted ||
        !identical(store, ref.read(weightLogStoreProvider)) ||
        epoch != ref.read(tokenStoreProvider).sessionEpoch) {
      analytics.endRecordFlow(flowId);
      return;
    }
    if ((saved ?? false) && store.loadEntries(day, day).isEmpty) {
      analytics.endRecordFlow(flowId);
      return;
    }
    if (saved ?? false) {
      final flow = analytics.endRecordFlow(flowId);
      analytics.track(
        'record_flow_success',
        properties: <String, Object?>{
          'flow_id': flowId,
          'duration_ms': flow?.durationMs ?? 0,
          'step_count': 2,
          'entry_type': 'manual',
          'item_count': 1,
          'record_kind': 'weight',
          'is_edited': current != null,
          'meal_period': _WaterCard._mealPeriod(),
          // 阶段 C：本地落库 pending，后台推拉上行（登录态）。
          'sync_state': 'pending',
        },
        flushNow: true,
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(RecordStrings.of(context).toastRecorded)),
        );
      }
    } else {
      final elapsedMs = analytics.recordFlowElapsedMs(flowId) ?? 0;
      analytics.track(
        'record_flow_abandon',
        properties: <String, Object?>{
          'flow_id': flowId,
          'reason': 'exit',
          'elapsed_ms': elapsedMs,
        },
      );
      analytics.endRecordFlow(flowId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = RecordStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;
    final shadows = Theme.of(context).extension<AppShadows>()!;
    ref.watch(weightLogRevisionProvider);
    final store = ref.watch(weightLogStoreProvider);
    final day = localDayKey(ref.watch(localDayProvider));
    final row = store.entryForDay(day);
    final weight = row?.deleted == true ? null : row;
    final unit = ref.watch(weightUnitProvider);
    final allowed =
        store.userId != 'anonymous' && ref.watch(healthAllowedProvider);
    final conflict = allowed ? store.conflicts().firstOrNull : null;
    final pending = row != null && !row.synced && !row.conflict && allowed;
    final status = row == null
        ? s.weightTapToEdit
        : !allowed
        ? s.localWeight
        : row.conflict
        ? s.conflictStatus
        : row.synced
        ? s.syncedWeight
        : row.deleted
        ? s.pendingDelete
        : s.pendingWeight;

    return Semantics(
      button: true,
      label: s.weightDialogTitle,
      child: Material(
        color: colors.bgSecondary,
        borderRadius: radii.rLg,
        child: InkWell(
          borderRadius: radii.rLg,
          onTap: () => unawaited(_openDialog(context, ref, weight)),
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.all(AppSpacing.s4),
            decoration: AppSurfaces.card(colors, shadows, onMaterial: true),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.monitor_weight_rounded,
                      size: 20,
                      color: colors.brandPrimary,
                    ),
                    const SizedBox(width: AppSpacing.s1),
                    Expanded(
                      child: Text(s.weightTitle, style: textStyles.textSm),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s1),
                Text(
                  weight == null
                      ? s.weightNotLogged
                      : _displayWeight(s, weight.kg, unit),
                  style: textStyles.textSm.copyWith(
                    color: weight == null
                        ? colors.textSecondary
                        : colors.textPrimary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                // 操作提示（走查：体重卡与饮水卡信息密度/高度不一致）：
                // 体重卡原只有两行文字，与饮水卡（标题+进度+快捷档位）
                // 并排时矮一截且看不出可点——补同饮水卡风格的灰色小字。
                const Spacer(),
                Text(
                  status,
                  style: textStyles.textXs.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
                if (conflict != null)
                  TextButton(
                    onPressed: _retrying
                        ? null
                        : () => unawaited(_review(conflict)),
                    child: Text(
                      conflict.key == day
                          ? s.reviewWeight
                          : '${s.reviewWeight} · ${conflict.key}',
                    ),
                  ),
                if (pending)
                  TextButton(
                    onPressed: _retrying ? null : _retry,
                    child: _retrying
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(s.retryWeight),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 体重录入对话框：48px 数字输入（公斤/斤可切换，存储统一 kg 一位小数）+
/// 可空体脂率（%）+ 校验 + 同日覆写（阶段 C：落库 pending，登录态后台上行）。
class _WeightDialog extends ConsumerStatefulWidget {
  const _WeightDialog({
    required this.store,
    required this.day,
    required this.epoch,
    this.current,
  });
  final WeightLogStore store;
  final String day;
  final int epoch;

  /// 当日已记录条目（预填体重与体脂率，同日重复记取最新）。
  final WeightLogEntry? current;

  @override
  ConsumerState<_WeightDialog> createState() => _WeightDialogState();
}

class _WeightDialogState extends ConsumerState<_WeightDialog> {
  bool _busy = false;
  late WeightUnit _unit;
  final _kgKey = GlobalKey();
  final _fatKey = GlobalKey();
  final _kgFocus = FocusNode();
  final _fatFocus = FocusNode();
  Route<bool>? _confirmation;
  bool get _active =>
      mounted &&
      identical(widget.store, ref.read(weightLogStoreProvider)) &&
      widget.epoch == ref.read(tokenStoreProvider).sessionEpoch &&
      widget.day == localDayKey(ref.read(localDayProvider));

  void _dismissStale() {
    final route = ModalRoute.of(context);
    final confirm = _confirmation;
    if (confirm != null && confirm.isActive) {
      confirm.navigator?.removeRoute(confirm);
    }
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  bool _valid() {
    if (!_active) {
      if (mounted) _dismissStale();
      return false;
    }
    final row = widget.store.loadEntries(widget.day, widget.day)[widget.day];
    if (row?.clientRequestId != widget.current?.clientRequestId) {
      setState(() => _error = RecordStrings.of(context).weightChanged);
      _reveal(_kgKey);
      return false;
    }
    return true;
  }

  void _reveal(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = key.currentContext;
      if (target != null && mounted) {
        unawaited(Scrollable.ensureVisible(target, alignment: 0.45));
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    MediaQuery.viewInsetsOf(context);
    if (_kgFocus.hasFocus || _fatFocus.hasFocus) {
      _reveal(_fatFocus.hasFocus ? _fatKey : _kgKey);
    }
  }

  late final TextEditingController _controller;
  late String _preserved;
  bool get _tooPrecise =>
      excessWeightPrecision(_controller.text, _unit, _preserved);
  bool get _canConvert =>
      !_tooPrecise && canSwitchWeight(_controller.text.trim(), _unit);
  late final TextEditingController _bodyFatController = TextEditingController(
    text: widget.current?.bodyFatPct?.toStringAsFixed(1) ?? '',
  );

  /// 校验错误文案（null 为无错误）。
  String? _error;
  String? _fatError;

  /// 合理体脂率区间（%，〔假设〕1–70 防误输；与服务端校验一致）。
  static const double _minBodyFat = 1;
  static const double _maxBodyFat = 70;

  @override
  void initState() {
    super.initState();
    _unit = ref.read(weightUnitProvider);
    _kgFocus.addListener(_followUnit);
    // 编辑预填保留原始精度。
    final currentKg = widget.current?.kg;
    _controller = TextEditingController(
      text: currentKg == null
          ? ''
          : _unit == WeightUnit.jin
          ? formatWeightForUnit(currentKg, WeightUnit.jin)
          : currentKg == currentKg.roundToDouble()
          ? currentKg.toStringAsFixed(1)
          : currentKg.toString(),
    );
    _preserved = _controller.text;
  }

  @override
  void dispose() {
    _controller.dispose();
    _kgFocus.removeListener(_followUnit);
    _kgFocus.dispose();
    _fatFocus.dispose();
    _bodyFatController.dispose();
    super.dispose();
  }

  void _followUnit() {
    if (mounted && !_kgFocus.hasFocus && !_busy && _canConvert) {
      _applyUnit(ref.read(weightUnitProvider));
    }
  }

  /// 切换公斤/斤：写偏好（weightUnitProvider 为单一事实源，本控件经
  /// listen 同步换算，与档案表单/目标字段共用）。
  void _onUnitChanged(WeightUnit unit) {
    if (unit == _unit) return;
    if (!_canConvert) {
      final s = RecordStrings.of(context);
      setState(
        () => _error = _tooPrecise
            ? s.weightPrecision
            : incompleteWeight(_controller.text)
            ? s.weightIncomplete
            : parseWeightNumber(_controller.text) == null
            ? s.weightFormat
            : _unit == WeightUnit.jin
            ? s.weightInvalidJin
            : s.weightInvalid,
      );
      return;
    }
    ref.read(weightUnitProvider.notifier).setUnit(unit);
    _applyUnit(unit); // 偏好已由他处更改时，本字段可能仍保留原单位。
  }

  /// 应用新单位：已输入的数值按旧单位换算成 kg 后以新单位重填
  /// （非法输入保留原文，交由保存时校验提示）。
  void _applyUnit(WeightUnit unit) {
    if (!_canConvert) {
      final s = RecordStrings.of(context);
      setState(
        () => _error = _tooPrecise
            ? s.weightPrecision
            : incompleteWeight(_controller.text)
            ? s.weightIncomplete
            : parseWeightNumber(_controller.text) == null
            ? s.weightFormat
            : _unit == WeightUnit.jin
            ? s.weightInvalidJin
            : s.weightInvalid,
      );
      return;
    }
    if (unit == _unit) return;
    // 输入值按旧单位解释：旧单位是斤则先 ÷2 回到 kg，再以新单位重填。
    final parsed = parseWeightNumber(_controller.text.trim());
    final kg = parsed == null
        ? null
        : (_unit == WeightUnit.jin ? jinToKg(parsed) : parsed);
    setState(() {
      _unit = unit;
      _error = null;
    });
    if (kg != null) {
      final text = formatWeightForUnit(kg, unit);
      _preserved = text;
      _controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    }
  }

  /// 删除今日体重（2026-09-29 拍板删除下行 tombstone）：确认弹窗 →
  /// WeightLogStore.remove（已上行置 tombstone 待上行 DELETE）→ 触发一轮
  /// 同步 → 刷新记录页与 M6 趋势。
  Future<void> _delete(RecordStrings s) async {
    if (_busy || !_valid()) return;
    FocusScope.of(context).unfocus();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        _confirmation = ModalRoute.of<bool>(ctx);
        return AlertDialog(
          scrollable: true,
          title: Text(s.weightDeleteConfirmTitle),
          content: Text(s.weightDeleteConfirmBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.cancelAction),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(s.weightDeleteAction),
            ),
          ],
        );
      },
    );
    _confirmation = null;
    if (confirmed == true && mounted && _valid()) {
      await _commit(s, () async {
        if (!await widget.store.remove(widget.day)) {
          throw StateError('Weight changed');
        }
      });
    }
  }

  Future<void> _commit(RecordStrings s, Future<void> Function() action) async {
    if (_busy || !_valid()) return;
    final route = ModalRoute.of(context);
    setState(() => _busy = true);
    try {
      await action();
    } on Object {
      if (_active) {
        setState(() {
          _busy = false;
          _error = s.writeFailed;
        });
        _reveal(_kgKey);
      }
      return;
    }
    if (!mounted || !_active || route?.isCurrent == false) return;
    ref.invalidate(todayWeightProvider);
    ref.invalidate(todayWeightEntryProvider);
    ref.invalidate(reportWeightProvider);
    Navigator.of(context).pop(true);
  }

  /// 保存：校验（按存储单位 kg，斤输入先换算）→ 写 M6 WeightLogStore
  ///（同日覆写，pending）→ 触发一轮同步（登录态上行）→ 刷新记录页与 M6 趋势。
  Future<void> _save(RecordStrings s) async {
    final value = parseWeightNumber(_controller.text.trim());
    final kgValue = value == null
        ? null
        : (_unit == WeightUnit.jin ? jinToKg(value) : value);
    if (_tooPrecise ||
        kgValue == null ||
        !kgValue.isFinite ||
        !isValidWeightKg(kgValue)) {
      _kgFocus.requestFocus();
      _reveal(_kgKey);
      setState(
        () => _error = _tooPrecise
            ? s.weightPrecision
            : incompleteWeight(_controller.text)
            ? s.weightIncomplete
            : value == null && double.tryParse(_controller.text) == null
            ? s.weightFormat
            : _unit == WeightUnit.jin
            ? s.weightInvalidJin
            : s.weightInvalid,
      );
      return;
    }
    // 体脂率可空：留空即不采集（同日覆写时清除旧值）；非空须落在合理区间。
    final bodyFatText = _bodyFatController.text.trim();
    double? bodyFatPct;
    if (bodyFatText.isNotEmpty) {
      final parsed = double.tryParse(bodyFatText);
      if (parsed == null ||
          !parsed.isFinite ||
          parsed < _minBodyFat ||
          parsed > _maxBodyFat) {
        _fatFocus.requestFocus();
        _reveal(_fatKey);
        setState(() {
          _error = null;
          _fatError = s.bodyFatInvalid;
        });
        return;
      }
      bodyFatPct = (parsed * 10).round() / 10;
    }
    final kg = kgValue;
    // Compare the opened snapshot, never manufacture a new mutation for a
    // read-only visit. Null fat and an explicitly cleared value differ.
    final original = widget.current;
    if (original != null && original.matchesMeasurement(kg, bodyFatPct)) {
      if (!_active || _busy) return;
      Navigator.of(context).pop(false);
      if (original.synced &&
          widget.store.userId != 'anonymous' &&
          ref.read(healthAllowedProvider)) {
        unawaited(ref.read(recordSyncEngineProvider).syncNow());
      }
      return;
    }
    await _commit(
      s,
      () => widget.store.save(widget.day, kg, bodyFatPct: bodyFatPct),
    );
  }

  @override
  Widget build(BuildContext context) {
    void checkSession() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_active) _dismissStale();
      });
    }

    ref.listen(weightLogStoreProvider, (_, _) => checkSession());
    ref.listen(localDayProvider, (_, _) => checkSession());
    // 单位偏好为单一事实源：他处切换时此处同步换算。
    ref.listen<WeightUnit>(weightUnitProvider, (prev, next) {
      if (!_kgFocus.hasFocus && !_busy && _canConvert) {
        _applyUnit(next);
      }
    });
    final s = RecordStrings.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    final radii = Theme.of(context).extension<AppRadii>()!;

    final compact =
        MediaQuery.sizeOf(context).height -
            MediaQuery.viewInsetsOf(context).bottom <
        350;
    final inlineUnits =
        compact &&
        MediaQuery.viewInsetsOf(context).bottom > 0 &&
        MediaQuery.sizeOf(context).width >= 400 &&
        MediaQuery.textScalerOf(context).scale(16) <= 22;
    final suggested = _tooPrecise
        ? suggestedWeight(_controller.text, _unit)
        : null;
    final confirm = FilledButton(
      onPressed: () => unawaited(_save(s)),
      style: FilledButton.styleFrom(
        backgroundColor: colors.actionPrimary,
        minimumSize: const Size(88, 48),
      ),
      child: _busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(
              s.confirm,
              style: textStyles.textBase.copyWith(
                color: colors.onActionPrimary,
              ),
            ),
    );
    final sideActions =
        compact &&
        MediaQuery.viewInsetsOf(context).bottom > 0 &&
        MediaQuery.sizeOf(context).width >= 480;
    final hide = IconButton(
      tooltip: s.hideKeys,
      icon: const Icon(Icons.keyboard_hide_outlined),
      onPressed: () => FocusScope.of(context).unfocus(),
    );
    return PopScope(
      canPop: !_busy,
      child: Dialog(
        // 键盘本身逐帧变化，二次插值会让滚动定位使用旋转前的高度。
        insetAnimationDuration: Duration.zero,
        insetPadding: EdgeInsets.symmetric(
          horizontal: compact ? 12 : 24,
          vertical: compact ? 4 : 20,
        ),
        backgroundColor: colors.bgPrimary,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: sideActions ? 560 : 440),
          child: AbsorbPointer(
            absorbing: _busy,
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.all(compact ? 12 : 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (!inlineUnits)
                          Text(s.weightDialogTitle, style: textStyles.textLg),
                        // 公斤/斤切换（真机走查防呆：国内用户常按斤填写；存储统一 kg）。
                        if (!inlineUnits)
                          Align(
                            alignment: Alignment.centerRight,
                            child: SegmentedButton<WeightUnit>(
                              key: const ValueKey<String>('record.weight.unit'),
                              segments: <ButtonSegment<WeightUnit>>[
                                ButtonSegment<WeightUnit>(
                                  value: WeightUnit.kg,
                                  label: Text(s.weightUnitKg),
                                ),
                                ButtonSegment<WeightUnit>(
                                  value: WeightUnit.jin,
                                  label: Text(s.weightUnitJin),
                                ),
                              ],
                              selected: <WeightUnit>{_unit},
                              onSelectionChanged: (selection) =>
                                  _onUnitChanged(selection.first),
                            ),
                          ),
                        const SizedBox(height: AppSpacing.s2),
                        TextField(
                          key: _kgKey,
                          focusNode: _kgFocus,
                          controller: _controller,
                          autofocus: true,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) {
                            setState(
                              () => _error = _tooPrecise
                                  ? s.weightPrecision
                                  : null,
                            );
                          },
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          style: textStyles.textBase,
                          onEditingComplete: () {
                            _fatFocus.requestFocus();
                            _reveal(_fatKey);
                          },
                          decoration: InputDecoration(
                            labelText: _unit == WeightUnit.jin
                                ? s.weightInputLabelJin
                                : s.weightInputLabel,
                            suffixIcon: suggested != null && !_busy
                                ? WeightSuggestion(
                                    controller: _controller,
                                    value: suggested,
                                    onChanged: (_) =>
                                        setState(() => _error = null),
                                  )
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (inlineUnits)
                                        TextFieldTapRegion(
                                          key: const ValueKey(
                                            'weight.compactUnit',
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              for (final unit
                                                  in WeightUnit.values)
                                                Semantics(
                                                  selected: _unit == unit,
                                                  child: TextButton(
                                                    key: ValueKey(
                                                      'weight.unit.${unit.name}',
                                                    ),
                                                    style: TextButton.styleFrom(
                                                      minimumSize: const Size(
                                                        48,
                                                        48,
                                                      ),
                                                      padding: EdgeInsets.zero,
                                                      backgroundColor:
                                                          unit == _unit
                                                          ? Theme.of(context)
                                                                .colorScheme
                                                                .secondaryContainer
                                                          : null,
                                                      foregroundColor:
                                                          unit == _unit
                                                          ? Theme.of(context)
                                                                .colorScheme
                                                                .onSecondaryContainer
                                                          : colors.textPrimary,
                                                    ),
                                                    onPressed: _busy
                                                        ? null
                                                        : () => _onUnitChanged(
                                                            unit,
                                                          ),
                                                    child: Text(
                                                      unit == WeightUnit.kg
                                                          ? s.weightUnitKg
                                                          : s.weightUnitJin,
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      IconButton(
                                        tooltip: s.nextField,
                                        icon: const Icon(
                                          Icons.arrow_forward_rounded,
                                        ),
                                        onPressed: () {
                                          _fatFocus.requestFocus();
                                          _reveal(_fatKey);
                                        },
                                      ),
                                    ],
                                  ),
                            errorText: _error,
                            errorMaxLines: 4,
                            filled: true,
                            fillColor: colors.bgSecondary,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.s4,
                              vertical: AppSpacing.s3,
                            ),
                            constraints: const BoxConstraints(minHeight: 48),
                            border: OutlineInputBorder(
                              borderRadius: radii.rMd,
                              borderSide: BorderSide.none,
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: radii.rMd,
                              borderSide: BorderSide(
                                color: colors.brandPrimary,
                                width: 2,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s2),
                        // 体脂率（%，可空；阶段 C 体重管理闭环同步采集）。
                        TextField(
                          key: _fatKey,
                          focusNode: _fatFocus,
                          controller: _bodyFatController,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) {
                            if (_fatError != null) {
                              setState(() => _fatError = null);
                            }
                          },
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          style: textStyles.textBase,
                          onSubmitted: (_) => unawaited(_save(s)),
                          decoration: InputDecoration(
                            labelText: s.bodyFatLabel,
                            errorText: _fatError,
                            errorMaxLines: 4,
                            suffixIcon: sideActions ? null : hide,
                            filled: true,
                            fillColor: colors.bgSecondary,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.s4,
                              vertical: AppSpacing.s3,
                            ),
                            constraints: const BoxConstraints(minHeight: 48),
                            border: OutlineInputBorder(
                              borderRadius: radii.rMd,
                              borderSide: BorderSide.none,
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: radii.rMd,
                              borderSide: BorderSide(
                                color: colors.brandPrimary,
                                width: 2,
                              ),
                            ),
                          ),
                        ),
                        if (!sideActions) const SizedBox(height: 12),
                        if (!sideActions)
                          Wrap(
                            alignment: WrapAlignment.end,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              // 删除入口仅在已有当日记录时出现（编辑态）。
                              if (widget.current != null)
                                TextButton(
                                  key: const ValueKey<String>(
                                    'record.weight.delete',
                                  ),
                                  onPressed: () => unawaited(_delete(s)),
                                  child: Text(
                                    s.weightDeleteAction,
                                    style: textStyles.textBase.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.error,
                                    ),
                                  ),
                                ),
                              if (!sideActions)
                                TextButton(
                                  onPressed: () =>
                                      Navigator.of(context).pop(false),
                                  child: Text(
                                    s.cancelAction,
                                    style: textStyles.textBase,
                                  ),
                                ),
                              if (!sideActions) confirm,
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
                if (sideActions)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: s.cancelAction,
                                icon: const Icon(Icons.close_rounded),
                                onPressed: _busy
                                    ? null
                                    : () => Navigator.of(context).pop(false),
                              ),
                              hide,
                              if (widget.current != null)
                                IconButton(
                                  key: const ValueKey('record.weight.delete'),
                                  tooltip: s.weightDeleteAction,
                                  onPressed: _busy
                                      ? null
                                      : () => unawaited(_delete(s)),
                                  icon: Icon(
                                    Icons.delete_outline,
                                    color: Theme.of(context).colorScheme.error,
                                  ),
                                ),
                            ],
                          ),
                          if (inlineUnits)
                            confirm
                          else
                            IconButton.filled(
                              tooltip: s.confirm,
                              onPressed: () => unawaited(_save(s)),
                              icon: const Icon(Icons.check_rounded),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
