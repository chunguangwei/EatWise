part of 'record_page.dart';

extension _RecordUndoSheet on _RecordPageState {
  String _label(RecentEntry item) {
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
    _history.prune();
    if (_recent.isEmpty) {
      _showFeedback(Translations.of(context).record.page.undoExpired);
      return;
    }
    _pickerOpen = true;
    _searchFocusNode.unfocus();
    try {
      final selected = await showModalBottomSheet<RecentEntry>(
        context: context,
        useSafeArea: true,
        useRootNavigator: true,
        builder: (ctx) => RecordSessionGuard(
          owner: owner,
          child: ValueListenableBuilder<List<RecentEntry>>(
            valueListenable: _history,
            builder: (ctx, options, _) {
              final route = ModalRoute.of(ctx);
              if (options.isEmpty) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted &&
                      ctx.mounted &&
                      route?.isCurrent == true &&
                      _history.value.isEmpty) {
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
                          if (route?.isCurrent == true) {
                            Navigator.pop(ctx, item);
                          }
                        },
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      if (mounted &&
          selected != null &&
          identical(owner, ref.read(recordRepositoryProvider))) {
        await _undo(selected);
      }
    } finally {
      _pickerOpen = false;
    }
  }

  Future<void> _undo(RecentEntry item) async {
    final repo = ref.read(recordRepositoryProvider);
    final s = RecordStrings.of(context);
    final localId = item.id;
    final latest = _recent.firstOrNull?.id == localId;
    final session = _mealSession;
    final result = await _history.undo(item);
    if (!mounted || !identical(repo, ref.read(recordRepositoryProvider))) {
      return;
    }
    final labels = Translations.of(context).record.page;
    switch (result) {
      case UndoResult.busy:
        return;
      case UndoResult.stale:
        _showFeedback(labels.undoExpired);
        return;
      case UndoResult.failed:
        _showFeedback(labels.undoFailed);
        return;
      case UndoResult.removed:
        if (latest && session == _mealSession) _endContinuation();
    }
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
