import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/network/api_error_text.dart';
import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/features/account/application/weight_unit_controller.dart';
import 'package:eatwise/features/account/domain/weight_unit.dart';
import 'package:eatwise/features/account/presentation/body_profile_form.dart';
import 'package:eatwise/features/account/presentation/weight_goal_fields.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/fasting/domain/fasting_clock.dart';
import 'package:eatwise/features/fasting/domain/fasting_types.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart'
    show nutritionGoalProvider;
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/legal/presentation/health_permission.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/profile_sync.dart';
import 'package:eatwise/features/onboarding/domain/onboarding_profile.dart';
import 'package:eatwise/features/reports/application/reports_controller.dart'
    show weightPlanProvider;
import 'package:eatwise/features/settings/application/body_profile_service.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/settings/domain/profile_completeness.dart';
import 'package:eatwise/features/settings/presentation/bmi_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 「我的-身体档案」页（阶段 A：查看/修改性别/出生年/身高/体重/活动水平；
/// 阶段 B：目标体重/目标日期编辑，可清空）。
/// 保存即重算当日营养目标（D-04 + 缺口法，历史不回溯）；
/// 登录态同步 PATCH /users/me（U2）。
class BodyProfilePage extends ConsumerStatefulWidget {
  const BodyProfilePage({super.key, this.reviewConflict = false});
  final bool reviewConflict;

  @override
  ConsumerState<BodyProfilePage> createState() => _BodyProfilePageState();
}

class _BodyProfilePageState extends ConsumerState<BodyProfilePage> {
  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(authUserIdProvider);
    final allowed = ref.watch(healthAllowedProvider);
    return _ProfileEditor(
      reviewConflict: widget.reviewConflict,
      key: ValueKey((uid, allowed)),
    );
  }
}

class _ProfileEditor extends ConsumerStatefulWidget {
  const _ProfileEditor({super.key, required this.reviewConflict});
  final bool reviewConflict;
  @override
  ConsumerState<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends ConsumerState<_ProfileEditor> {
  int _generation = 0;
  Timer? _planPoll;
  @override
  void initState() {
    super.initState();
    _planPoll = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!mounted ||
          _saving ||
          _reviewing ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent != true ||
          !TickerMode.valuesOf(context).enabled ||
          !ref.read(healthAllowedProvider) ||
          ref.read(authUserIdProvider) == 'anonymous') {
        return;
      }
      final me = ref.read(userMeProvider);
      if (!me.isLoading &&
          me.valueOrNull?.version != null &&
          me.valueOrNull?.id == ref.read(authUserIdProvider)) {
        ref.invalidate(userMeProvider);
      }
    });
  }

  late WeightFormUnits _units;
  OnboardingProfile get _draft => _profile.copyWith(
    targetWeightKg: () => _targetWeightKg,
    targetDate: () => _targetDate,
  );
  void _load(OnboardingProfile initial) {
    _clearSuccess();
    _units = WeightFormUnits(ref.read(weightUnitProvider));
    _needsVerification = false;
    _failedSaveIntent = null;
    _baseline = initial;
    _profile = initial;
    _targetWeightKg = initial.targetWeightKg;
    _targetDate = initial.targetDate;
    _edited = false;
    _valid = true;
    _goalValid = true;
    _generation++;
  }

  bool _changed(OnboardingProfile initial) {
    final base = _baseline;
    if (base == null) return false;
    return base.weightKg != initial.weightKg ||
        base.targetWeightKg != initial.targetWeightKg ||
        base.targetDate != initial.targetDate;
  }

  OnboardingProfile _profile = OnboardingProfile.empty;
  double? _targetWeightKg;
  LocalDate? _targetDate;
  bool _valid = true;
  bool _goalValid = true;
  bool _saving = false;
  final _scroll = ScrollController();
  final _editorFocus = FocusNode(canRequestFocus: false);
  String? _feedback;
  Timer? _successTimer;
  void _clearSuccess() {
    if (_successTimer != null) {
      _successTimer?.cancel();
      _successTimer = null;
      _feedback = null;
    }
  }

  bool _reviewing = false;
  bool _needsVerification = false;
  // null: no failure. Preserve the action across connectivity changes.
  bool? _failedSaveIntent;
  bool get _reviewFailed => _failedSaveIntent != null;

  void _retryReview() {
    if (_failedSaveIntent == true) {
      if (_valid && _goalValid) unawaited(_checkAndSave());
    } else {
      unawaited(_review(saving: false));
    }
  }

  bool _opened = false;
  bool _leaving = false;
  bool _discarding = false;
  Future<void> _confirmLeave() async {
    if (_saving || _reviewing || _discarding || _leaving) return;
    _discarding = true;
    final labels = Translations.of(context).settings.bodyProfile;
    FocusManager.instance.primaryFocus?.unfocus();
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(labels.leaveTitle),
        content: Text(labels.leaveBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(labels.keepEditing),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(labels.discardEdits),
          ),
        ],
      ),
    );
    _discarding = false;
    if (!mounted || leave != true) return;
    setState(() => _leaving = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).maybePop();
      }
    });
  }

  Map<String, Object?>? _pending() {
    final uid = ref.read(authUserIdProvider);
    if (uid == 'anonymous') return null;
    return RemoteProfileSyncService.pendingPlan(
      ref.read(sharedPreferencesProvider),
      uid,
    );
  }

  OnboardingProfile _latest() {
    final me = ref.read(userMeProvider).valueOrNull;
    final initial = ref.read(bodyProfileServiceProvider).initialProfile(me);
    if (me == null ||
        me.id != ref.read(authUserIdProvider) ||
        me.version == null) {
      return initial;
    }
    final remote = serverProfileOf(me);
    return initial.copyWith(
      weightKg: () => me.hasWeightField ? remote.weightKg : initial.weightKg,
      targetWeightKg: () => remote.targetWeightKg,
      targetDate: () => remote.targetDate,
    );
  }

  Future<bool> _refresh() async {
    if (ref.read(authUserIdProvider) != 'anonymous' &&
        (ref.read(userMeProvider).valueOrNull == null ||
            ref.read(userMeProvider).valueOrNull?.version != null)) {
      final uid = ref.read(authUserIdProvider);
      final fresh = await ref.refresh(userMeProvider.future);
      return mounted && fresh?.id == uid && fresh?.version != null;
    }
    return true;
  }

  void _showReviewFailure({required bool saving}) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final pinSave = saving && MediaQuery.viewInsetsOf(context).bottom == 0;
    setState(() {
      _failedSaveIntent = saving;
      _clearSuccess();
      _needsVerification = true;
      _feedback = null;
    });
    if (pinSave) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _reviewFailed &&
            _scroll.hasClients &&
            MediaQuery.viewInsetsOf(context).bottom == 0) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  Future<void> _review({required bool saving}) async {
    if (_reviewing || _saving) return;
    _reviewing = true;
    final focus = FocusManager.instance.primaryFocus;
    final restore =
        MediaQuery.viewInsetsOf(context).bottom > 0 &&
        _editorFocus.hasFocus &&
        focus != null &&
        focus.hasFocus;
    final scroll = _scroll.hasClients ? _scroll.offset : null;
    final generation = _generation;
    final field = _units.focus.entries
        .where((e) => identical(e.value, focus))
        .firstOrNull
        ?.key;
    final selection = field?.selection;
    final original = field?.text;
    void restoreEditor() {
      if (mounted &&
          restore &&
          generation == _generation &&
          focus.context != null &&
          focus.canRequestFocus &&
          ModalRoute.of(context)?.isCurrent == true) {
        if (scroll != null && _scroll.hasClients) {
          _scroll.jumpTo(scroll.clamp(0.0, _scroll.position.maxScrollExtent));
        }
        if (field != null &&
            field.text == original &&
            selection != null &&
            selection.isValid) {
          field.selection = selection;
        }
        focus.requestFocus();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              generation != _generation ||
              !focus.hasFocus ||
              focus.context == null) {
            return;
          }
          Scrollable.ensureVisible(
            focus.context!,
            alignment: .45,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          );
        });
      }
    }

    try {
      // Keep the active editor connected until a comparison is available.
      if (!saving && !await _refresh()) {
        if (mounted && generation == _generation) {
          _showReviewFailure(saving: false);
        }
        return;
      }
      if (!mounted ||
          generation != _generation ||
          ModalRoute.of(context)?.isCurrent != true ||
          (restore && !identical(focus, FocusManager.instance.primaryFocus))) {
        return;
      }
      FocusManager.instance.primaryFocus?.unfocus();
      _failedSaveIntent = null;
      if (mounted && _feedback != null) {
        final atEnd = _scroll.hasClients && _scroll.position.extentAfter < 1;
        setState(() => _feedback = null);
        // Removing the footer can grow the conflict section. Keep Save visible
        // when the user returns to the end of the form without a keyboard.
        if (atEnd && !restore) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && generation == _generation && _scroll.hasClients) {
              _scroll.jumpTo(_scroll.position.maxScrollExtent);
            }
          });
        }
      }
      var changedAgain = false;
      while (true) {
        if (!mounted ||
            ModalRoute.of(context)?.isCurrent != true ||
            generation != _generation) {
          return;
        }
        final remote = _latest();
        final local = _draft;
        final labels = Translations.of(context).settings.bodyProfile;
        final unit = _units.unit;
        final suffix = unit == WeightUnit.kg
            ? 'kg'
            : Translations.of(context).onboarding.profile.weightUnitJin;
        String kg(double? value, {required bool draft, required bool goal}) {
          if (draft) {
            for (final field in _units.fields.keys) {
              if (identical(field, _units.target) != goal) continue;
              final raw = field.text.trim();
              if (_units.precisionChecks[field]?.call() == false) {
                return '$raw $suffix · ${labels.excessPrecision}';
              }
              if (raw.isNotEmpty && !canSwitchWeight(raw, unit, target: goal)) {
                return '$raw $suffix · ${labels.unfinished}';
              }
            }
          }
          return value == null
              ? labels.unsetValue
              : '${formatWeightForUnit(value, unit)} $suffix';
        }

        String describe(OnboardingProfile value) => [
          if (local.weightKg != remote.weightKg || !_valid)
            '${labels.startLabel}  ${kg(value.weightKg, draft: identical(value, local), goal: false)}',
          if (local.targetWeightKg != remote.targetWeightKg || !_goalValid)
            '${labels.goalLabel}  ${kg(value.targetWeightKg, draft: identical(value, local), goal: true)}',
          if (local.targetDate != remote.targetDate)
            '${labels.dateLabel}  ${value.targetDate ?? labels.unsetValue}',
        ].join('\n');
        final accepted = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: Text(labels.planChanged),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final item in [
                  (labels.draftLabel, local),
                  (labels.remoteLabel, remote),
                ]) ...[
                  Text(item.$1, style: Theme.of(ctx).textTheme.titleSmall),
                  Text(describe(item.$2)),
                  const SizedBox(height: 12),
                ],
                if (changedAgain) Text(labels.changedAgain),
                Text(saving ? labels.overwriteWarning : labels.discardDraft),
              ],
            ),
            actions: [
              TextButton(
                key: const ValueKey('profile.keep'),
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(labels.keepEditing),
              ),
              FilledButton(
                key: const ValueKey('profile.accept'),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(saving ? labels.saveDraft : labels.useRemote),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (accepted != true) {
          restoreEditor();
          return;
        }
        if (!await _refresh()) {
          if (mounted && generation == _generation) {
            _showReviewFailure(saving: saving);
            restoreEditor();
          }
          return;
        }
        if (!mounted ||
            generation != _generation ||
            ModalRoute.of(context)?.isCurrent != true) {
          return;
        }
        if (remote != _latest()) {
          changedAgain = true;
          continue;
        }
        if (saving) {
          await _save(context);
        } else {
          final me = ref.read(userMeProvider).valueOrNull;
          final uid = ref.read(authUserIdProvider);
          if (_pending() != null && me != null && me.id == uid) {
            final prefs = ref.read(sharedPreferencesProvider);
            RemoteProfileSyncService.discardPlan(prefs, uid);
            restoreWeightPlan(prefs, uid, me, discardedPlan: true);
            ref.invalidate(weightPlanProvider);
            ref.invalidate(nutritionGoalProvider);
            ref.read(profileRevisionProvider.notifier).state++;
            ref.invalidate(userMeProvider);
          }
          setState(() {
            _feedback = null;
            _load(remote);
          });
        }
        return;
      }
    } finally {
      _reviewing = false;
    }
  }

  bool _pendingConflict() {
    final version = ref.read(userMeProvider).valueOrNull?.version;
    if (version == null) return false;
    final pending = _pending();
    if (pending == null || pending['expectedVersion'] == version) return false;
    final remote = _latest();
    if (!planCollision(pending, remote)) return false;
    return remote.weightKg != _draft.weightKg ||
        remote.targetWeightKg != _draft.targetWeightKg ||
        remote.targetDate != _draft.targetDate;
  }

  bool _overwrites(OnboardingProfile remote) {
    if (_pendingConflict()) return true;
    final base = _baseline;
    if (base == null) return false;
    bool collides(Object? a, Object? b, Object? c) =>
        a != b && a != c && b != c;
    return collides(base.weightKg, _draft.weightKg, remote.weightKg) ||
        collides(
          base.targetWeightKg,
          _draft.targetWeightKg,
          remote.targetWeightKg,
        ) ||
        collides(base.targetDate, _draft.targetDate, remote.targetDate);
  }

  @override
  void dispose() {
    _successTimer?.cancel();
    _planPoll?.cancel();
    _scroll.dispose();
    _editorFocus.dispose();
    super.dispose();
  }

  void _focusChanged(bool focused) {
    if (focused) {
      if (_successTimer != null) {
        setState(_clearSuccess);
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _saving ||
          _reviewing ||
          _editorFocus.hasFocus ||
          _baseline == null) {
        return;
      }
      _units.change(ref.read(weightUnitProvider));
      setState(() {});
    });
  }

  OnboardingProfile? _baseline;

  /// 用户是否已改动表单（完善度进度条口径：未改动按服务端/本地初值，
  /// 改动后按当前表单值实时联动）。
  bool _edited = false;

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;
    if (!ref.watch(healthAllowedProvider)) {
      return Scaffold(
        appBar: AppBar(title: Text(t.settings.bodyProfile.title)),
        body: const SafeArea(child: HealthPermission()),
      );
    }
    final nowUtc = ref.read(nowUtcProvider);
    final currentYear = DateTime.fromMillisecondsSinceEpoch(
      nowUtc * 1000,
      isUtc: true,
    ).year;
    final today = localDateOf(nowUtc, ref.read(deviceLocationProvider));
    // 等 U1 就绪再建表单：本地无档案时可用服务端档案预填（失败/未登录
    // userMeProvider 回落 null，同样视为就绪）。
    ref.watch(profileRevisionProvider);
    final me = ref.watch(userMeProvider);
    // 表单初值（本地档案优先，回落服务端档案）；完善度进度条与表单共用。
    final initial = me.hasValue
        ? ref.read(bodyProfileServiceProvider).initialProfile(me.value)
        : OnboardingProfile.empty;
    final dirty =
        _edited &&
        (!_valid ||
            !_goalValid ||
            _baseline?.copyWith(eatingDisorderScreening: () => null) !=
                _draft.copyWith(eatingDisorderScreening: () => null));
    if (me.hasValue &&
        !_saving &&
        (_baseline == null ||
            (!_reviewing &&
                !dirty &&
                !_editorFocus.hasFocus &&
                _changed(initial)))) {
      _load(initial);
    }
    final conflict =
        _reviewFailed ||
        (me.hasValue && (_changed(initial) || _pendingConflict()));

    final queue = ref.watch(profileQueueProvider);
    if (widget.reviewConflict &&
        !_opened &&
        conflict &&
        queue == ProfileQueue.conflict) {
      _opened = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            ModalRoute.of(context)?.isCurrent == true &&
            _pendingConflict()) {
          unawaited(_review(saving: false));
        }
      });
    }
    ref.listen(profileQueueProvider, (before, after) {
      if (mounted &&
          !_saving &&
          _successTimer == null &&
          before == ProfileQueue.pending &&
          after != ProfileQueue.pending) {
        setState(() {
          _clearSuccess();
          _feedback = null;
          if (after == ProfileQueue.empty &&
              !_editorFocus.hasFocus &&
              !_reviewing) {
            _units.change(ref.read(weightUnitProvider));
          }
          if (after == ProfileQueue.empty &&
              ref.read(recentProfileAckProvider) &&
              !dirty &&
              ref.read(healthAllowedProvider) &&
              ModalRoute.of(context)?.isCurrent == true &&
              !_editorFocus.hasFocus) {
            _feedback = t.settings.bodyProfile.syncedSave;
            _successTimer = Timer(const Duration(seconds: 5), () {
              if (mounted) setState(_clearSuccess);
            });
          }
        });
      }
    });
    final effective = _edited ? _draft : initial;
    final completeness = profileCompletenessPercent(effective);
    final compact =
        MediaQuery.orientationOf(context) == Orientation.landscape &&
        MediaQuery.viewInsetsOf(context).bottom > 0;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final fields = t.onboarding.profile;
    final retryAction =
        _saving || (_failedSaveIntent == true && (!_valid || !_goalValid))
        ? null
        : _retryReview;
    final retryLabel = _failedSaveIntent == true
        ? t.settings.bodyProfile.retryOverwrite
        : t.settings.bodyProfile.retryReview;

    return PopScope<Object?>(
      canPop: _leaving || (!dirty && !_saving),
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && dirty) unawaited(_confirmLeave());
      },
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: MediaQuery.sizeOf(context).height < 480 ? 48 : null,
          title: compact
              ? Row(
                  children: [
                    Expanded(
                      child: _reviewFailed
                          ? Semantics(
                              liveRegion: true,
                              child: TextButton(
                                key: const ValueKey('profile.retryReview'),
                                onPressed: retryAction,
                                child: Text(
                                  retryLabel,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                          : Text(
                              _units.target != null &&
                                      _units.focus[_units.target]?.hasFocus ==
                                          true
                                  ? (_units.unit == WeightUnit.kg
                                        ? t.onboarding.goal.targetWeightLabel
                                        : t
                                              .onboarding
                                              .goal
                                              .targetWeightLabelJin)
                                  : t.settings.bodyProfile.title,
                              style: textStyles.textSm,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                    ),
                    SegmentedButton<WeightUnit>(
                      key: const ValueKey('profile.compactUnit'),
                      showSelectedIcon: false,
                      segments: [
                        ButtonSegment(
                          value: WeightUnit.kg,
                          label: Text(fields.weightUnitKg),
                        ),
                        ButtonSegment(
                          value: WeightUnit.jin,
                          label: Text(fields.weightUnitJin),
                        ),
                      ],
                      selected: {_units.unit},
                      onSelectionChanged: (selection) {
                        if (_units.change(selection.first, manual: true)) {
                          ref
                              .read(weightUnitProvider.notifier)
                              .setUnit(selection.first);
                          setState(() {});
                        }
                      },
                    ),
                  ],
                )
              : Text(t.settings.bodyProfile.title),
          actions: [
            if (conflict && keyboard && !compact)
              TextButton(
                key: const ValueKey('profile.reload'),
                onPressed: retryAction,
                child: Text(
                  _reviewFailed
                      ? retryLabel
                      : t.settings.bodyProfile.reloadPlan,
                ),
              )
            else if (conflict || compact)
              Visibility(
                visible: conflict && !_reviewFailed,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: IconButton(
                  key: const ValueKey('profile.conflict'),
                  padding: compact
                      ? const EdgeInsets.symmetric(horizontal: 4)
                      : null,
                  style: compact
                      ? IconButton.styleFrom(
                          minimumSize: const Size(56, 48),
                          backgroundColor: Theme.of(
                            context,
                          ).colorScheme.secondaryContainer,
                          foregroundColor: Theme.of(
                            context,
                          ).colorScheme.onSecondaryContainer,
                        )
                      : null,
                  tooltip: t.settings.bodyProfile.reloadPlan,
                  icon: compact
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.sync_problem_rounded, size: 19),
                            Text(
                              t.settings.bodyProfile.reviewShort,
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onSecondaryContainer,
                                  ),
                              maxLines: 1,
                            ),
                          ],
                        )
                      : const Icon(Icons.sync_problem_rounded),
                  onPressed: retryAction,
                ),
              ),
            if (MediaQuery.viewInsetsOf(context).bottom > 0)
              IconButton(
                key: const ValueKey('profile.hideKeyboard'),
                tooltip: t.record.weight.hideKeys,
                icon: const Icon(Icons.keyboard_hide_outlined),
                onPressed: () => FocusManager.instance.primaryFocus?.unfocus(),
              ),
          ],
        ),
        bottomNavigationBar: keyboard || _feedback == null
            ? null
            : SafeArea(
                top: false,
                child: Semantics(
                  liveRegion: true,
                  child: Row(
                    children: [
                      const SizedBox(width: 16),
                      Expanded(
                        child: Text(
                          _feedback!,
                          style: textStyles.textSm.copyWith(
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: MaterialLocalizations.of(
                          context,
                        ).closeButtonTooltip,
                        onPressed: () => setState(() => _feedback = null),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
              ),
        body: SafeArea(
          child: !me.hasValue
              ? const Center(child: CircularProgressIndicator())
              : AbsorbPointer(
                  absorbing: _saving,
                  child: Focus(
                    focusNode: _editorFocus,
                    onFocusChange: _focusChanged,
                    child: ListView(
                      controller: _scroll,
                      padding: const EdgeInsets.all(AppSpacing.s4),
                      children: <Widget>[
                        // D-18：敏感信息明示用途与留空兜底口径。
                        Text(
                          t.onboarding.profile.subtitle,
                          style: textStyles.textSm.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                        // 完善度进度条（P3：游戏化补齐引导；100% 时 Offstage 隐藏
                        // 不占位——保持 ListView 子树结构稳定，表单 State 不重建）。
                        Offstage(
                          offstage: completeness >= 100,
                          child: Padding(
                            padding: const EdgeInsets.only(top: AppSpacing.s2),
                            child: Row(
                              children: <Widget>[
                                Text(
                                  t.settings.bodyProfile.completeness(
                                    percent: completeness,
                                  ),
                                  style: textStyles.textSm.copyWith(
                                    color: colors.textSecondary,
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.s3),
                                Expanded(
                                  child: LinearProgressIndicator(
                                    value: completeness / 100,
                                    minHeight: 6,
                                    borderRadius: BorderRadius.circular(3),
                                    color: colors.brandPrimary,
                                    backgroundColor: colors.border.withValues(
                                      alpha: 0.3,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s4),
                        // BMI 卡（P1）：随表单输入实时联动；缺身高/体重走补全引导。
                        BmiCard(
                          heightCm: _profile.heightCm,
                          weightKg: _profile.weightKg,
                        ),
                        const SizedBox(height: AppSpacing.s4),
                        Builder(
                          key: ValueKey(_generation),
                          builder: (context) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                BodyProfileForm(
                                  units: _units,
                                  currentYear: currentYear,
                                  initial: _baseline ?? initial,
                                  onChanged: (profile, valid) {
                                    // 总是 setState：BMI 卡随输入实时刷新。
                                    setState(() {
                                      if (_edited &&
                                          (_profile.sex != profile.sex ||
                                              _profile.activityLevel !=
                                                  profile.activityLevel ||
                                              _profile.birthYear !=
                                                  profile.birthYear ||
                                              _profile.heightCm !=
                                                  profile.heightCm ||
                                              _profile.weightKg !=
                                                  profile.weightKg)) {
                                        _feedback = null;
                                      }
                                      _profile = profile;
                                      _valid = valid;
                                      _edited = true;
                                    });
                                  },
                                ),
                                const SizedBox(height: AppSpacing.s4),
                                // 阶段 B：减重目标（仅减脂目标生效；可留空/清空）。
                                Text(
                                  t.settings.bodyProfile.goalSection,
                                  style: textStyles.textSm.copyWith(
                                    color: colors.textSecondary,
                                  ),
                                ),
                                const SizedBox(height: AppSpacing.s2),
                                WeightGoalFields(
                                  units: _units,
                                  today: today,
                                  initialWeightKg:
                                      (_baseline ?? initial).targetWeightKg,
                                  initialDate:
                                      (_baseline ?? initial).targetDate,
                                  onChanged: (weightKg, date, valid) {
                                    if (_edited &&
                                        (_targetWeightKg != weightKg ||
                                            _targetDate != date)) {
                                      _feedback = null;
                                    }
                                    _targetWeightKg = weightKg;
                                    _targetDate = date;
                                    // 目标字段变化同样驱动完善度进度条联动。
                                    setState(() => _edited = true);
                                    if (valid != _goalValid) {
                                      setState(() => _goalValid = valid);
                                    }
                                  },
                                ),
                              ],
                            );
                          },
                        ),
                        const SizedBox(height: AppSpacing.s6),
                        if (!_saving &&
                            !conflict &&
                            queue != ProfileQueue.empty &&
                            _feedback == null)
                          Text(
                            queue != ProfileQueue.pending
                                ? t.settings.bodyProfile.saveRejected
                                : t.settings.bodyProfile.pendingSave,
                          ),
                        if (conflict && !keyboard) ...[
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _reviewFailed
                                  ? t.settings.bodyProfile.reviewFailed
                                  : t.settings.bodyProfile.remoteChange,
                            ),
                          ),
                          TextButton(
                            key: const ValueKey('profile.reload'),
                            onPressed: retryAction,
                            child: Text(
                              _reviewFailed
                                  ? retryLabel
                                  : t.settings.bodyProfile.reloadPlan,
                            ),
                          ),
                        ],
                        FilledButton(
                          key: const ValueKey<String>(
                            'settings.bodyProfile.save',
                          ),
                          onPressed: !_valid || !_goalValid || _saving
                              ? null
                              : _checkAndSave,
                          style: FilledButton.styleFrom(
                            backgroundColor: colors.actionPrimary,
                            minimumSize: const Size.fromHeight(AppSpacing.s12),
                          ),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _saving
                                  ? t.settings.bodyProfile.savingProfile
                                  : t.settings.bodyProfile.save,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  // Narrow the window between periodic foreground refreshes. Offline saves
  // still use the existing persistent queue.
  Future<void> _checkAndSave() async {
    if (_saving || _reviewing) return;
    final uid = ref.read(authUserIdProvider);
    // A failed provider refresh can clear the cached version. Keep the
    // collision signal across the await, but never use stale values to review.
    if (MediaQuery.viewInsetsOf(context).bottom == 0 && _editorFocus.hasFocus) {
      FocusManager.instance.primaryFocus?.unfocus();
    }
    final knownConflict = _overwrites(_latest());
    final generation = _generation;
    setState(() => _saving = true);
    late final bool verified;
    try {
      verified = await _refresh();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted ||
        uid != ref.read(authUserIdProvider) ||
        generation != _generation ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final conflict = _overwrites(_latest());
    if (!verified && (_needsVerification || knownConflict || conflict)) {
      _showReviewFailure(saving: true);
      return;
    }
    _needsVerification = conflict;
    if (conflict) {
      await _review(saving: true);
    } else {
      final resolved = verified && _failedSaveIntent == true;
      _failedSaveIntent = null;
      await _save(context, resolved: resolved);
    }
  }

  Future<void> _save(BuildContext context, {bool resolved = false}) async {
    final t = Translations.of(context);
    if (_saving) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _clearSuccess();
    _feedback = null;
    setState(() => _saving = true);
    try {
      final submitted = _profile.copyWith(
        targetWeightKg: () => _targetWeightKg,
        targetDate: () => _targetDate,
      );
      final goal = await ref
          .read(bodyProfileServiceProvider)
          .save(
            submitted,
            baseline: _baseline,
            expectedVersion: ref.read(userMeProvider).valueOrNull?.version,
          );
      if (!context.mounted) return;
      _load(ref.read(onboardingStoreProvider).loadProfile() ?? submitted);
      final labels = t.settings.bodyProfile;
      final status = ref.read(authUserIdProvider) == 'anonymous'
          ? labels.localSave
          : resolved
          ? labels.resolvedSave
          : labels.syncedSave;
      final queue = ref.read(profileQueueProvider);
      if (queue != ProfileQueue.empty) {
        _feedback = queue == ProfileQueue.pending
            ? labels.pendingSave
            : labels.saveRejected;
        return;
      }
      _feedback = goal.usedFallback
          ? status
          : '$status · ${labels.goalUpdated(kcal: goal.targetKcal)}';
      _successTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(_clearSuccess);
      });
    } on ApiException catch (e) {
      if (!context.mounted || e is SessionChangedException) return;
      if (e is BusinessApiException && e.httpStatus == 409) {
        _feedback = t.settings.bodyProfile.changedAgain;
        await _refresh();
        return;
      }
      final error = apiErrorDisplayMessage(t, e);
      final pending = e is NetworkApiException || e is TimeoutApiException;
      _baseline = ref.read(onboardingStoreProvider).loadProfile() ?? _draft;
      _feedback = pending
          ? '${t.settings.bodyProfile.pendingSave} · $error'
          : error;
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        _units.change(ref.read(weightUnitProvider));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _feedback != null &&
              _scroll.hasClients &&
              !_editorFocus.hasFocus) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
    }
  }
}
