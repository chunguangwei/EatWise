import 'dart:async';

import 'package:drift/native.dart';
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/food_entry_dao.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/record/data/record_remote.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/food_entry_edit_sheet.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

import 'record_test_helper.dart';

/// 今日记录编辑弹层回归：打开预填现值 → 改份量（实时热量预览）+ 改餐次 →
/// 保存落库（快照重算 / 餐次写入）、弹层关闭并提示；非法份量禁用保存。
void main() {
  late AppDatabase db;
  late FakeRecordRemote remote;
  late tz.Location location;

  setUpAll(() => initRecordTestTimeZones());

  setUp(() async {
    db = _DelayedDatabase();
    await seedFoods(db);
    remote = FakeRecordRemote();
    location = tz.getLocation('Asia/Shanghai');
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  tearDown(() => db.close());

  Future<FoodEntry> addEntry(
    RecordRepository repository, {
    double amountG = 100,
  }) {
    return repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: amountG,
        mealUtc: DateTime.utc(2026, 7, 28, 4), // 上海 12:00 → lunch 预判
        source: EntrySource.manual,
      ),
    );
  }

  Future<RecordRepository> pumpSheet(
    WidgetTester tester,
    FoodEntry entry, {
    ValueChanged<FoodEntry>? onSaved,
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    final repository = RecordRepository(
      db: db,
      remote: remote,
      location: location,
      undoWindow: const Duration(milliseconds: 20),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          recordRepositoryProvider.overrideWithValue(repository),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            theme: AppTheme.light().copyWith(platform: platform),
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: ElevatedButton(
                    onPressed: () => showFoodEntryEditSheet(
                      context,
                      entry,
                      onSaved: onSaved,
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final c = ProviderScope.containerOf(tester.element(find.text('open')));
    c.read(recordMealTypeProvider.notifier).state = MealType.breakfast;
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return repository;
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('横转保留编辑器和小数份量，输入与保存均在键盘上方 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final writer = RecordRepository(
        db: db,
        remote: remote,
        location: location,
      );
      final entry = await addEntry(writer, amountG: .1);
      await writer.dispose();
      final repo = await pumpSheet(tester, entry, platform: platform);
      expect(find.text('0.1 千卡'), findsOneWidget);
      final field = find.byType(TextField);
      await tester.tap(field);
      await tester.pump();
      final original = tester.state<EditableTextState>(
        find.byType(EditableText),
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(844, 390);
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      expect(find.byTooltip('收起键盘'), findsOneWidget);
      expect(original.widget.focusNode.hasFocus, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 250);
      await tester.pumpAndSettle();
      expect(
        tester.state<EditableTextState>(find.byType(EditableText)),
        same(original),
      );
      expect(original.widget.focusNode.hasFocus, isTrue);
      expect(tester.getRect(field).top, greaterThanOrEqualTo(0));
      final save = find.widgetWithText(FilledButton, '保存');
      expect(
        tester.getRect(field).bottom,
        lessThanOrEqualTo(tester.getRect(save).top),
      );
      expect(tester.getRect(save).bottom, lessThanOrEqualTo(140));
      expect(save.hitTestable(), findsOneWidget);
      expect(find.text('午餐').hitTestable(), findsOneWidget);
      await tester.tap(find.text('午餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('早餐').hitTestable());
      await tester.pumpAndSettle();
      expect(original.widget.focusNode.hasFocus, isTrue);
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      tester.testTextInput.enterText('1.');
      await tester.pumpAndSettle();
      expect(find.text('请补全小数').hitTestable(), findsOneWidget);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      expect(original.widget.focusNode.hasFocus, isTrue);
      tester.testTextInput.enterText('1e3');
      await tester.pumpAndSettle();
      expect(find.text('请输入数字，如 12.5').hitTestable(), findsOneWidget);
      expect(original.widget.focusNode.hasFocus, isTrue);
      tester.testTextInput.enterText('5001');
      await tester.pumpAndSettle();
      final hint = find.text('请输入 0.1–5000 克');
      expect(hint.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(hint).dy, lessThanOrEqualTo(140));
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton).first).onPressed,
        isNull,
      );
      expect(original.widget.focusNode.hasFocus, isTrue);
      tester.testTextInput.enterText('12.5');
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: save, matching: find.text('14.5 千卡')),
        findsOneWidget,
      );
      // Android system Back keeps the field focused.
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();
      expect(original.widget.focusNode.hasFocus, isTrue);
      expect(find.widgetWithText(ChoiceChip, '早餐'), findsOneWidget);
      tester.view.viewInsets = const FakeViewPadding(bottom: 250);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收起键盘'));
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(find.text('14.5 千卡'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, '早餐'), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(
        (await db.foodEntryDao.getByLocalId(entry.localId))!.amountG,
        12.5,
      );
      await repo.dispose();
    });
  }

  testWidgets('打开预填份量与餐次；保存后快照重算、餐次落库、弹层关闭并提示', (tester) async {
    final createRepo = RecordRepository(
      db: db,
      remote: remote,
      location: location,
      undoWindow: const Duration(milliseconds: 20),
    );
    final entry = await addEntry(createRepo);
    await createRepo.dispose();
    expect(entry.mealType, MealType.lunch);

    final repository = await pumpSheet(tester, entry);

    expect(find.text('编辑记录'), findsOneWidget);
    expect(find.text('白米饭'), findsOneWidget);
    expect(find.text('100'), findsOneWidget);

    final save = find.widgetWithText(FilledButton, '保存');
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '100.0');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    await tester.tap(find.widgetWithText(ChoiceChip, '午餐'));
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    // 改份量 → 实时预览按新量重算（116×2=232）。
    await tester.enterText(find.byType(TextField), '200');
    await tester.pump();
    expect(find.text('232 千卡'), findsOneWidget);

    // 改餐次：加餐。
    await tester.tap(find.widgetWithText(ChoiceChip, '加餐'));
    await tester.pump();

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('编辑记录'), findsNothing);
    expect(find.text('已更新记录'), findsOneWidget);

    final updated = await db.foodEntryDao.getByLocalId(entry.localId);
    expect(updated!.amountG, 200);
    expect(updated.kcal, closeTo(232, 0.01));
    expect(updated.mealType, MealType.snack);
    // 聚合随编辑重算（当日 kcal = 232）。
    final daily = await db.foodEntryDao.getDailyNutrition(
      'anonymous',
      '2026-07-28',
    );
    expect(daily!.kcal, closeTo(232, 0.01));

    final c = ProviderScope.containerOf(tester.element(find.text('open')));
    expect(c.read(recordMealTypeProvider), MealType.breakfast);
    await repository.dispose();
  });

  testWidgets('非法份量 → helper 提示且保存禁用', (tester) async {
    final createRepo = RecordRepository(
      db: db,
      remote: remote,
      location: location,
      undoWindow: const Duration(milliseconds: 20),
    );
    final entry = await addEntry(createRepo);
    await createRepo.dispose();

    final repository = await pumpSheet(tester, entry);

    await tester.enterText(find.byType(TextField), '0');
    await tester.pump();
    expect(find.text('请输入 0.1–5000 克之间的份量'), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '保存'),
    );
    expect(button.onPressed, isNull);

    await repository.dispose();
  });

  testWidgets('未修改内容禁用保存，返回关闭，不改变时间戳或发出更新提示', (tester) async {
    final writer = RecordRepository(db: db, remote: remote, location: location);
    final entry = await addEntry(writer, amountG: 100.4);
    await writer.dispose();
    final repo = await pumpSheet(tester, entry);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
          .onPressed,
      isNull,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(FoodEntryEditSheet), findsNothing);
    expect(find.text('已更新记录'), findsNothing);
    expect(await db.foodEntryDao.getByLocalId(entry.localId), entry);
    await repo.dispose();
  });

  testWidgets('只改餐次保留原始小数份量和营养快照', (tester) async {
    final createRepo = RecordRepository(
      db: db,
      remote: remote,
      location: location,
    );
    final entry = await addEntry(createRepo, amountG: 100.456789);
    await createRepo.dispose();
    final repository = await pumpSheet(tester, entry);
    await tester.tap(find.widgetWithText(ChoiceChip, '加餐'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    final updated = (await db.foodEntryDao.getByLocalId(entry.localId))!;
    expect(updated.amountG, 100.456789);
    expect(updated.kcal, entry.kcal);
    expect(updated.localVersion, entry.localVersion);
    expect(updated.mealType, MealType.snack);
    await repository.dispose();
  });

  testWidgets('保存未完成时关闭弹层，完成后不再退出底下的页面', (tester) async {
    final createRepo = RecordRepository(
      db: db,
      remote: remote,
      location: location,
    );
    final entry = await addEntry(createRepo);
    await createRepo.dispose();
    final updates = <FoodEntry>[];
    final repository = await pumpSheet(tester, entry, onSaved: updates.add);
    final gate = Completer<void>();
    (db.foodEntryDao as _DelayedEntryDao).nextRead = gate;
    await tester.enterText(find.byType(TextField), '200');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pump();
    Navigator.of(tester.element(find.byType(FoodEntryEditSheet))).pop();
    await tester.pumpAndSettle();
    gate.complete();
    await tester.pumpAndSettle();
    expect(updates.single.amountG, 200);
    expect(tester.takeException(), isNull);
    expect(find.text('open'), findsOneWidget);
    expect((await db.foodEntryDao.getByLocalId(entry.localId))!.amountG, 200);
    await repository.dispose();
  });
}

// 只延迟一次数据库读取，写库与营养聚合仍使用真实内存 SQLite。
class _DelayedDatabase extends AppDatabase {
  _DelayedDatabase() : super(NativeDatabase.memory());

  late final _DelayedEntryDao _entries = _DelayedEntryDao(this);

  @override
  FoodEntryDao get foodEntryDao => _entries;
}

class _DelayedEntryDao extends FoodEntryDao {
  _DelayedEntryDao(super.db);

  Completer<void>? nextRead;

  @override
  Future<FoodEntry?> getByLocalId(String localId) async {
    final gate = nextRead;
    nextRead = null;
    if (gate != null) await gate.future;
    return super.getByLocalId(localId);
  }
}
