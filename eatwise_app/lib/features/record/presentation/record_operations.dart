import 'dart:async';

import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:flutter/foundation.dart';

/// One queue per mounted record session. Snapshot input and hand over focus
/// immediately, only serialize the actual writes. No failure poisons the tail.
final class RecordSaveQueue {
  final _pending = <int>{};
  Future<void>? _tail;
  bool contains(int revision) => _pending.contains(revision);

  Future<void> submit(
    int revision,
    Future<void> Function(Future<void>? previous) save,
  ) async {
    if (!_pending.add(revision)) return;
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await save(previous);
    } finally {
      // Even a cancelled or invalid draft must not bypass an older write.
      if (previous != null) await previous;
      _pending.remove(revision);
      if (identical(_tail, done.future)) _tail = null;
      done.complete();
    }
  }
}

typedef RecentEntry = ({
  Food food,
  String amount,
  String id,
  int savedAt,
  MealType meal,
  int sequence,
});

/// Newest first. Only the repository owns deadlines. Editing an entry must
/// neither restart its window nor resurrect an expired action.
final class RecordUndoHistory extends ValueNotifier<List<RecentEntry>> {
  RecordUndoHistory(this.repository) : super(const []);
  final RecordRepository repository;
  final _timers = <String, Timer>{};
  final _inFlight = <String>{};
  int _sequence = 0;

  void add(FoodEntry entry, Food food, MealType meal) {
    final id = entry.localId;
    final remaining = repository.undoRemaining(id);
    if (remaining == Duration.zero || _timers.containsKey(id)) return;
    _timers[id] = Timer(remaining, () => remove(id));
    value = List.unmodifiable([
      (
        food: food,
        amount: formatEntryGrams(entry.amountG),
        id: id,
        savedAt: DateTime.now().millisecondsSinceEpoch,
        sequence: ++_sequence,
        meal: meal,
      ),
      ...value,
    ]);
  }

  void edit(FoodEntry entry) {
    final index = value.indexWhere((item) => item.id == entry.localId);
    if (index < 0) return;
    final item = value[index];
    final updated = [...value];
    updated[index] = (
      id: item.id,
      food: item.food,
      amount: formatEntryGrams(entry.amountG),
      meal: entry.mealType ?? item.meal,
      savedAt: item.savedAt,
      sequence: item.sequence,
    );
    value = List.unmodifiable(updated);
  }

  void remove(String id) {
    final timer = _timers.remove(id);
    if (timer == null) return;
    timer.cancel();
    value = List.unmodifiable(value.where((row) => row.id != id));
  }

  void prune() {
    for (final item in value) {
      if (repository.undoRemaining(item.id) == Duration.zero) remove(item.id);
    }
  }

  Future<UndoResult> undo(RecentEntry item) async {
    final id = item.id;
    if (!_inFlight.add(id)) return UndoResult.busy;
    try {
      if (!value.contains(item)) return UndoResult.stale;
      var ok = false;
      try {
        ok = await repository.undo(id);
      } on Object {
        // A transaction failure retains the action until its original deadline.
      }
      if (ok) {
        remove(id);
        return UndoResult.removed;
      }
      if (repository.undoRemaining(id) == Duration.zero) {
        remove(id);
        return UndoResult.stale;
      }
      return UndoResult.failed;
    } finally {
      _inFlight.remove(id);
    }
  }

  @override
  void dispose() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    super.dispose();
  }
}

enum UndoResult { busy, stale, removed, failed }
