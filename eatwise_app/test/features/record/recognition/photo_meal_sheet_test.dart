import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/record/custom_food/data/custom_food_remote.dart';
import 'package:eatwise/features/record/custom_food/presentation/custom_food_providers.dart';
import 'package:eatwise/features/record/data/record_remote.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/record_page.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/record/recognition/domain/engine_availability.dart';
import 'package:eatwise/features/record/recognition/domain/recognition_models.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart'
    show currentUserIdProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../../support/review_capture.dart';
import '../record_test_helper.dart';
import 'recognition_test_fakes.dart';

/// 拍照识别明细确认弹层 widget 测试（多行明细协议 UI）。
///
/// 覆盖：组合餐多条明细（克数预填/营养实时换算/删除）、库未命中条目
/// 标记并在入账时自动建自定义食物、全部记录生成多条 entry（photo 来源）、
/// 重新拍摄入口、全部删除后禁用入账。
void main() {
  late AppDatabase db;
  late FakeRecordRemote recordRemote;
  late RecordRepository repository;
  late FakePhotoPickerGateway photoGateway;
  late FakeFoodRecognitionService recognitionService;
  late FakeCustomFoodRemote customRemote;

  setUpAll(() async {
    await initRecordTestTimeZones();
    await loadReviewFont();
  });

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    db = AppDatabase.memory();
    await seedFoods(db);
    recordRemote = FakeRecordRemote();
    repository = RecordRepository(
      db: db,
      remote: recordRemote,
      userId: 'u-1',
      location: tz.getLocation('Asia/Shanghai'),
    );
    photoGateway = FakePhotoPickerGateway();
    recognitionService = FakeFoodRecognitionService();
    customRemote = FakeCustomFoodRemote();
    addTearDown(() async {
      await repository.dispose();
      await db.close();
    });
  });

  Future<void> settleUi(WidgetTester tester) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final scaffolds = find.byType(Scaffold);
    if (scaffolds.evaluate().isNotEmpty) {
      ScaffoldMessenger.of(
        tester.element(scaffolds.first),
      ).hideCurrentSnackBar();
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    double width = 1080,
    double height = 2400,
    RecordEntryWriter? entryWriter,
    ThemeData? theme,
  }) async {
    // 放大测试屏幕：明细弹层字段多，默认尺寸按钮不可点。
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          currentUserIdProvider.overrideWithValue('u-1'),
          recordRepositoryProvider.overrideWithValue(repository),
          aiEngineAvailabilityFnProvider.overrideWithValue(
            () async => AiEngineAvailability.ondeviceReady,
          ),
          photoPickerGatewayProvider.overrideWithValue(photoGateway),
          foodRecognitionServiceProvider.overrideWithValue(recognitionService),
          speechGatewayProvider.overrideWithValue(FakeSpeechGateway()),
          customFoodRemoteProvider.overrideWithValue(customRemote),
          if (entryWriter != null)
            photoMealEntryWriterProvider.overrideWithValue(entryWriter),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            theme: reviewTheme(theme ?? AppTheme.light()),
            home: const RecordPage(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 弹层内查找（页底搜索列表也展示同名食物，须在 BottomSheet 内消歧，
  /// 与常吃复用测试同法）。
  Finder inSheet(Finder matching) =>
      find.descendant(of: find.byType(BottomSheet), matching: matching);

  /// 走一遍「拍照记 → 拍照」，等待识别结果落地。
  Future<void> pickPhotoAndRecognize(WidgetTester tester) async {
    await tester.tap(find.text('拍照记'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('拍照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    // 明细弹层滑入动画完成后再操作（加载框关闭链是异步的，
    // 少一拍弹层还在屏外，tap 会 miss）。
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 组合餐识别结果：米饭/鸡蛋命中库（种子数据），薯片库未命中。
  Future<RecognitionSuccess> comboOutcome() async {
    final rice = (await db.foodDao.getById('f-rice'))!;
    final egg = (await db.foodDao.getById('f-egg'))!;
    return RecognitionSuccess(<RecognizedMealItem>[
      RecognizedMealItem(
        name: rice.nameZh,
        nameEn: rice.nameEn,
        grams: 200,
        per100g: const NutritionSnapshot(
          kcal: 116,
          proteinG: 2.6,
          carbG: 25.9,
          fatG: 0.3,
        ),
        confidence: 0.85,
        food: rice,
      ),
      RecognizedMealItem(
        name: egg.nameZh,
        nameEn: egg.nameEn,
        grams: 50,
        per100g: const NutritionSnapshot(
          kcal: 144,
          proteinG: 13.3,
          carbG: 2.8,
          fatG: 8.8,
        ),
        confidence: 0.85,
        food: egg,
      ),
      const RecognizedMealItem(
        name: '薯片',
        nameEn: 'potato chips',
        grams: 60,
        per100g: NutritionSnapshot(kcal: 536, proteinG: 7, carbG: 53, fatG: 32),
        confidence: 0.4, // 库未命中必低置信
      ),
    ]);
  }

  testWidgets('批量餐次与未提交手动草稿隔离', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    final c = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    c.read(recordMealTypeProvider.notifier).state = MealType.breakfast;
    await tester.pumpAndSettle();
    await pickPhotoAndRecognize(tester);
    await tester.tap(inSheet(find.widgetWithText(ChoiceChip, '晚餐')));
    await tester.pumpAndSettle();
    expect(c.read(recordMealTypeProvider), MealType.breakfast);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(c.read(recordMealTypeProvider), MealType.breakfast);
    await settleUi(tester);
  });

  testWidgets('组合餐明细卡：三条明细，克数预填 + 营养实时换算 + 未命中标记', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);

    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);
    expect(inSheet(find.text('白米饭')), findsOneWidget);
    expect(inSheet(find.text('鸡蛋')), findsOneWidget);
    expect(inSheet(find.text('薯片')), findsOneWidget);
    // 库未命中条目标记 + 低置信「请确认」。
    expect(inSheet(find.text('库未收录，将自动新建')), findsOneWidget);
    expect(inSheet(find.text('请确认')), findsOneWidget);
    // 克数预填（模型估份量；弹层内三个克数输入框）。
    final gramsFields = tester
        .widgetList<TextField>(inSheet(find.byType(TextField)))
        .toList();
    expect(gramsFields.map((f) => f.controller!.text), <String>[
      '200',
      '50',
      '60',
    ]);
    // 营养按克数换算（白米饭 200g：116×2=232 千卡；薯片 60g：321.6 千卡）。
    expect(inSheet(find.textContaining('热量 232 千卡')), findsOneWidget);
    expect(inSheet(find.textContaining('热量 321.6 千卡')), findsOneWidget);

    await tester.enterText(inSheet(find.byType(TextField)).first, '12.5');
    await tester.pump();
    expect(inSheet(find.textContaining('热量 14.5 千卡')), findsOneWidget);
    await tester.enterText(inSheet(find.byType(TextField)).first, '');
    await tester.pump();
    expect(inSheet(find.textContaining('热量 232 千卡')), findsNothing);

    // 改克数 → 营养实时重算（白米饭 200 → 300：348 千卡）。
    await tester.enterText(inSheet(find.byType(TextField)).first, '300');
    await tester.pump();
    expect(inSheet(find.textContaining('热量 348 千卡')), findsOneWidget);

    await settleUi(tester);
  });

  testWidgets('删除前一项不迁移后一项的输入焦点与编辑连接', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    final fields = inSheet(find.byType(TextField));
    await tester.tap(fields.at(1));
    await tester.pump();
    final eggInput = tester.state<EditableTextState>(
      inSheet(find.byType(EditableText)).at(1),
    );
    tester.testTextInput.enterText('75');
    await tester.pump();
    await tester.tap(inSheet(find.byIcon(Icons.close)).first);
    await tester.pump();
    expect(
      tester.state<EditableTextState>(inSheet(find.byType(EditableText)).first),
      same(eggInput),
    );
    expect(eggInput.widget.focusNode.hasFocus, isTrue);
    tester.testTextInput.enterText('85');
    await tester.pump();
    expect(tester.widget<TextField>(fields.first).controller!.text, '85');
    expect(tester.widget<TextField>(fields.last).controller!.text, '60');
    await settleUi(tester);
  });

  testWidgets('删除条目 + 全部记录：入账仅保留条目，多条 entry 均 photo 来源', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    expect(inSheet(find.text('鸡蛋')), findsOneWidget);

    // 删掉鸡蛋行（弹层内三行各有关闭按钮，取第二行）。
    await tester.tap(inSheet(find.byIcon(Icons.close)).at(1));
    await tester.pump();
    expect(inSheet(find.text('鸡蛋')), findsNothing);

    // 全部记录：白米饭（库内）+ 薯片（自动建自定义食物）。
    recordRemote.mode = FakeRemoteMode.offline; // 只落 pending
    await tester.tap(find.text('全部记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    // 薯片未命中自动新建+送审后，toast 带待审核条数。
    expect(find.text('已记录 2 条（1 条待审核）'), findsOneWidget);
    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(2));
    expect(entries.every((e) => e.source == EntrySource.photo), isTrue);
    expect(entries.map((e) => e.amountG), containsAll(<double>[200, 60]));

    // 薯片已自动建成自定义食物（模型估值入库，isCustom）。
    final saved = await db.foodDao.searchFoods('薯片', ownerUserId: 'u-1');
    expect(saved, hasLength(1));
    expect(saved.single.isCustom, isTrue);
    expect(saved.single.kcalPer100g, 536);
    expect(entries.map((e) => e.foodId), contains(saved.single.id));
    await settleUi(tester);
  });

  testWidgets('全部记录中打开新页面：旧完成回调不得将其关闭', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(<RecognizedMealItem>[
      outcome.items.first,
    ]);
    final gate = Completer<void>();
    recordRemote.mode = FakeRemoteMode.offline;
    await pumpPage(
      tester,
      entryWriter: (draft) async {
        await gate.future;
        return repository.addEntry(draft);
      },
    );
    await pickPhotoAndRecognize(tester);
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    final sheetContext = tester.element(inSheet(find.text('确认这餐明细')));
    final navigator = Navigator.of(sheetContext);
    final sheetRoute = ModalRoute.of(sheetContext);
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('NEXT')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('NEXT'), findsOneWidget);
    expect(sheetContext.mounted, isTrue);
    expect(sheetRoute, isNotNull);
    expect(sheetRoute!.isCurrent, isFalse);

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('NEXT'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await settleUi(tester);
  });

  testWidgets('批量提交中锁定份量与删除，避免已确认内容被改写', (tester) async {
    recordRemote.mode = FakeRemoteMode.offline;
    recognitionService.outcome = await comboOutcome();
    final gate = Completer<void>();
    final drafts = <RecordDraft>[];
    await pumpPage(
      tester,
      entryWriter: (draft) async {
        drafts.add(draft);
        await gate.future;
        return repository.addEntry(draft);
      },
    );
    await pickPhotoAndRecognize(tester);
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    expect(drafts, hasLength(1));
    expect(
      tester
          .widgetList<TextField>(inSheet(find.byType(TextField)))
          .every((f) => f.readOnly),
      isTrue,
    );
    expect(
      tester
          .widgetList<IconButton>(
            inSheet(find.widgetWithIcon(IconButton, Icons.close)),
          )
          .every((b) => b.onPressed == null),
      isTrue,
    );
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(drafts.map((d) => d.amountG), [200, 50, 60]);
    expect(drafts.map((d) => d.mealUtc).toSet(), hasLength(1));
    await settleUi(tester);
  });

  testWidgets('全部记录重复点击：在途防连点，只入账一批', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    recordRemote.mode = FakeRemoteMode.offline;

    final logAll = inSheet(find.widgetWithText(FilledButton, '全部记录'));
    await tester.tap(logAll);
    await tester.tap(logAll);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(3));
    expect(entries.where((e) => e.foodId == 'f-rice'), hasLength(1));
    expect(entries.where((e) => e.foodId == 'f-egg'), hasLength(1));
    expect(customRemote.receivedRequestIds, hasLength(1));
    expect(customRemote.receivedContributeIds, hasLength(1));
    expect(find.text('已记录 3 条（1 条待审核）'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('全部记录中途失败：成功行即移除，重试只写剩余项且不重复入账', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(<RecognizedMealItem>[
      outcome.items[2],
      outcome.items[1],
      outcome.items[0],
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    recordRemote.mode = FakeRemoteMode.offline;

    // 第二行入账时其食物行缺失：首行自定义食物已保存并入账，随后抛错。
    await db.foodDao.deleteById('f-egg');
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    var entries = await repository.entriesForDate(DateTime.now().toUtc());
    final saved = await db.foodDao.searchFoods('薯片', ownerUserId: 'u-1');
    expect(saved, hasLength(1));
    expect(entries.single.foodId, saved.single.id);
    expect(customRemote.receivedRequestIds, hasLength(1));
    expect(customRemote.receivedContributeIds, hasLength(1));
    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);
    expect(inSheet(find.text('薯片')), findsNothing);
    expect(inSheet(find.text('鸡蛋')), findsOneWidget);
    expect(inSheet(find.text('未完成的记录已保留，请重试。已保存的记录不会重复添加。')), findsOneWidget);
    expect(inSheet(find.text('白米饭')), findsOneWidget);
    expect(inSheet(find.byIcon(Icons.close)), findsNWidgets(2));
    expect(
      tester
          .widget<FilledButton>(
            inSheet(find.widgetWithText(FilledButton, '全部记录')),
          )
          .onPressed,
      isNotNull,
    );

    // 故障恢复后重试：只写鸡蛋/白米饭，薯片不重复建食物或入账。
    await seedFoods(db);
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(inSheet(find.text('确认这餐明细')), findsNothing);
    expect(find.text('已记录 3 条（1 条待审核）'), findsOneWidget);
    entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(3));
    expect(entries.where((e) => e.foodId == saved.single.id), hasLength(1));
    expect(entries.where((e) => e.foodId == 'f-rice'), hasLength(1));
    expect(entries.where((e) => e.foodId == 'f-egg'), hasLength(1));
    expect(entries.every((e) => e.source == EntrySource.photo), isTrue);
    expect(customRemote.receivedRequestIds, hasLength(1));
    expect(customRemote.receivedContributeIds, hasLength(1));
    expect(
      await db.foodDao.searchFoods('薯片', ownerUserId: 'u-1'),
      hasLength(1),
    );

    // 批量入账仍走既有仓储撤销口径。
    final chips = entries.singleWhere((e) => e.foodId == saved.single.id);
    expect(await repository.undo(chips.localId), isTrue);
    entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(2));
    expect(entries.map((e) => e.foodId), isNot(contains(saved.single.id)));
    await settleUi(tester);
  });

  testWidgets('自定义食物已保存但入账失败：重试复用食物且不重复送审', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(<RecognizedMealItem>[
      outcome.items[2],
    ]);
    var failNextAdd = true;
    await pumpPage(
      tester,
      entryWriter: (draft) async {
        if (failNextAdd) {
          failNextAdd = false;
          throw StateError('injected add failure');
        }
        return repository.addEntry(draft);
      },
    );
    await pickPhotoAndRecognize(tester);
    recordRemote.mode = FakeRemoteMode.offline;

    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final saved = await db.foodDao.searchFoods('薯片', ownerUserId: 'u-1');
    expect(saved, hasLength(1));
    expect(customRemote.receivedRequestIds, hasLength(1));
    expect(customRemote.receivedContributeIds, hasLength(1));
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);

    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries.single.foodId, saved.single.id);
    expect(
      await db.foodDao.searchFoods('薯片', ownerUserId: 'u-1'),
      hasLength(1),
    );
    expect(customRemote.receivedRequestIds, hasLength(1));
    expect(customRemote.receivedContributeIds, hasLength(1));
    expect(find.text('已记录 1 条（1 条待审核）'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('明细卡「重新拍摄」：关闭弹层并重新拉起来源选择', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    expect(find.text('确认这餐明细'), findsOneWidget);

    await tester.tap(inSheet(find.text('重新拍摄')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('确认这餐明细'), findsNothing);
    expect(find.text('拍照'), findsOneWidget);
    expect(find.text('从相册选择'), findsOneWidget);

    // 走完第二遍（重拍已直接拉起来源选择：拍照 → 明细卡再现 → 取消关闭），
    // 不留悬挂路由。
    await tester.tap(find.text('拍照'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);
    await tester.tap(inSheet(find.text('取消')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('确认这餐明细'), findsNothing);
    expect((await repository.entriesForDate(DateTime.now().toUtc())), isEmpty);
    await settleUi(tester);
  });

  testWidgets('长列表入账失败滚回可见错误，关闭保留已保存数量', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(
      List.filled(7, outcome.items.first),
    );
    var count = 0;
    await pumpPage(
      tester,
      width: 360,
      height: 640,
      entryWriter: (draft) async {
        if (++count == 2) throw StateError('temporary write failure');
        return repository.addEntry(draft);
      },
    );
    await pickPhotoAndRecognize(tester);
    await Scrollable.ensureVisible(
      tester.element(inSheet(find.byType(TextField)).last),
    );
    await tester.pump();
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    final error = inSheet(find.text(t.record.photo.saveFailed));
    expect(error.hitTestable(), findsOneWidget);
    expect(inSheet(find.text('重新拍摄')), findsNothing);
    await tester.tap(inSheet(find.text('关闭')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录 1 条'), findsOneWidget);
    expect(
      await repository.entriesForDate(DateTime.now().toUtc()),
      hasLength(1),
    );
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('批量提交中屏蔽背景点击、下滑和系统返回', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(
      outcome.items.take(2).toList(),
    );
    final gate = Completer<void>();
    var calls = 0;
    await pumpPage(
      tester,
      entryWriter: (draft) async {
        calls++;
        if (calls == 1) await gate.future;
        return repository.addEntry(draft);
      },
    );
    await pickPhotoAndRecognize(tester);
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    expect(calls, 1);
    await tester.tapAt(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.drag(find.byType(BottomSheet), const Offset(0, 1000));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(BottomSheet), findsOneWidget);
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(calls, 2);
    expect(
      await repository.entriesForDate(DateTime.now().toUtc()),
      hasLength(2),
    );
    expect(find.text('已记录 2 条'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  for (final locale in [AppLocale.zhCn, AppLocale.en]) {
    for (final dark in [false, true]) {
      testWidgets('360x640 双倍字号键盘弹起底栏可用 $locale dark=$dark', (tester) async {
        recognitionService.outcome = await comboOutcome();
        await pumpPage(
          tester,
          width: 360,
          height: 640,
          theme: dark ? AppTheme.dark() : AppTheme.light(),
        );
        await pickPhotoAndRecognize(tester);
        await LocaleSettings.setLocale(locale);
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        final action = inSheet(
          find.widgetWithText(FilledButton, t.record.photo.logAll),
        );
        expect(tester.getRect(action).bottom, lessThanOrEqualTo(340));
        expect(action.hitTestable(), findsOneWidget);
        await captureReview(
          tester,
          '139-photo-${locale == AppLocale.en ? 'en' : 'zh'}-${dark ? 'dark' : 'light'}',
          boundaryFinder: find
              .ancestor(
                of: find.byType(BottomSheet),
                matching: find.byType(RepaintBoundary),
              )
              .first,
        );
        await tester.tap(action);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(
          await repository.entriesForDate(DateTime.now().toUtc()),
          hasLength(3),
        );
        tester.view.resetViewInsets();
        await tester.pump(const Duration(seconds: 11));
        await settleUi(tester);
      });
    }
  }

  testWidgets('窄屏 360dp：名称/删除按钮始终可见，布局不溢出', (tester) async {
    recognitionService.outcome = await comboOutcome();
    // 窄屏 360dp（小屏机）：覆盖名称行与克数行的宽度压力。
    await pumpPage(tester, width: 360, height: 800);
    await pickPhotoAndRecognize(tester);

    // 命中条目：库内规范名可见；未命中条目：模型名 + 双标记可见；
    // 每行删除按钮均在且可点（find 即渲染，tap 命中即可点）。
    expect(inSheet(find.text('白米饭')), findsOneWidget);
    expect(inSheet(find.text('鸡蛋')), findsOneWidget);
    expect(inSheet(find.text('薯片')), findsOneWidget);
    expect(inSheet(find.text('库未收录，将自动新建')), findsOneWidget);
    expect(inSheet(find.text('请确认')), findsOneWidget);
    expect(inSheet(find.byIcon(Icons.close)), findsNWidgets(3));
    // 溢出断言：明细行内容不得超出行容器右边界。
    final sheetRight = tester.getTopRight(find.byType(BottomSheet)).dx;
    for (final w in tester.widgetList<Text>(inSheet(find.byType(Text)))) {
      if (w.data == null || w.data!.isEmpty) continue;
      final right = tester.getTopRight(find.byWidget(w)).dx;
      expect(
        right,
        lessThanOrEqualTo(sheetRight + 0.5),
        reason: '文本「${w.data}」右缘 $right 超出弹层右缘 $sheetRight',
      );
    }
    await settleUi(tester);
  });

  testWidgets('窄屏 + 大字体（360dp × 1.3 文本缩放）：名称仍可见不溢出', (tester) async {
    recognitionService.outcome = await comboOutcome();
    // 真机高发场景：系统大字体 + 窄屏（截图反馈名称不可见的复现口径）。
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpPage(tester, width: 360, height: 800);
    await pickPhotoAndRecognize(tester);

    expect(inSheet(find.text('白米饭')), findsOneWidget);
    expect(inSheet(find.text('鸡蛋')), findsOneWidget);
    expect(inSheet(find.text('薯片')), findsOneWidget);
    expect(inSheet(find.byIcon(Icons.close)), findsNWidgets(3));
    // 溢出断言：行内所有文本右缘不得超出弹层右缘。
    final sheetRight = tester.getTopRight(find.byType(BottomSheet)).dx;
    for (final w in tester.widgetList<Text>(inSheet(find.byType(Text)))) {
      if (w.data == null || w.data!.isEmpty) continue;
      final right = tester.getTopRight(find.byWidget(w)).dx;
      expect(
        right,
        lessThanOrEqualTo(sheetRight + 0.5),
        reason: '文本「${w.data}」右缘 $right 超出弹层右缘 $sheetRight',
      );
    }
    await settleUi(tester);
  });

  testWidgets('标签照抄条目：行内显「标签值」标记', (tester) async {
    recognitionService.outcome = const RecognitionSuccess(<RecognizedMealItem>[
      RecognizedMealItem(
        name: '清叶堂洋芋片',
        nameEn: 'potato chips',
        grams: 50,
        per100g: NutritionSnapshot(
          kcal: 511.7,
          proteinG: 6.1,
          carbG: 53,
          fatG: 30.7,
        ),
        confidence: 0.6,
        fromLabel: true,
      ),
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);

    expect(inSheet(find.text('清叶堂洋芋片')), findsOneWidget);
    expect(inSheet(find.text('标签值')), findsOneWidget);
    // 净含量 50g 预填 + 标签值换算营养（511.7×0.5≈255.9 千卡）。
    expect(inSheet(find.textContaining('热量 255.9 千卡')), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('数据通路兜底：空白名称条目不渲染成行（宁缺不空）', (tester) async {
    final rice = (await db.foodDao.getById('f-rice'))!;
    recognitionService.outcome = RecognitionSuccess(<RecognizedMealItem>[
      RecognizedMealItem(
        name: rice.nameZh,
        grams: 200,
        per100g: const NutritionSnapshot(
          kcal: 116,
          proteinG: 2.6,
          carbG: 25.9,
          fatG: 0.3,
        ),
        confidence: 0.85,
        food: rice,
      ),
      // 上游回归防御：空白名称条目应被弹层滤掉，不渲染空白行。
      const RecognizedMealItem(
        name: '  ',
        grams: 60,
        per100g: NutritionSnapshot(kcal: 100, proteinG: 5, carbG: 10, fatG: 2),
        confidence: 0.4,
      ),
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);

    // 只剩一行：名称可见 + 仅一个删除按钮（空白行进不来）。
    expect(inSheet(find.text('白米饭')), findsOneWidget);
    expect(inSheet(find.byIcon(Icons.close)), findsNWidgets(1));
    await settleUi(tester);
  });

  testWidgets('模糊匹配：未命中行显示相似食物，点「用这个」换库内条目直接入账', (tester) async {
    // 「鸡胸沙拉」库未收录，但前缀递减能搜到「鸡胸肉」（种子库）。
    recognitionService.outcome = const RecognitionSuccess(<RecognizedMealItem>[
      RecognizedMealItem(
        name: '鸡胸沙拉',
        nameEn: 'chicken salad',
        grams: 150,
        per100g: NutritionSnapshot(kcal: 200, proteinG: 20, carbG: 5, fatG: 10),
        confidence: 0.4, // 未命中必低置信
      ),
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    // 等模糊搜索（打开即对未命中行自动查）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(inSheet(find.text('库中已有相似食物：')), findsOneWidget);
    expect(inSheet(find.textContaining('鸡胸肉')), findsWidgets);

    // 点「用这个」→ 行替换为库内条目：名称/库内营养/未收录标记消失。
    await tester.tap(inSheet(find.text('用这个')));
    await tester.pump();
    expect(inSheet(find.text('库未收录，将自动新建')), findsNothing);
    expect(inSheet(find.text('鸡胸肉')), findsWidgets);
    // 库内精准营养：133 kcal/100g × 150g = 199.5 千卡。
    expect(inSheet(find.textContaining('热量 199.5 千卡')), findsOneWidget);

    // 全部记录 → 直接用库内条目入账，不建自定义食物、不送审。
    recordRemote.mode = FakeRemoteMode.offline;
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(1));
    expect(entries.single.foodId, 'f-chicken');
    expect(entries.single.amountG, 150);
    expect(entries.single.source, EntrySource.photo);
    expect(await db.foodDao.searchFoods('鸡胸沙拉', ownerUserId: 'u-1'), isEmpty);
    expect(customRemote.receivedContributeIds, isEmpty);
    await settleUi(tester);
  });

  testWidgets('无相近结果：非法营养阻止自动新建/送审并提示', (tester) async {
    recognitionService.outcome = const RecognitionSuccess(<RecognizedMealItem>[
      RecognizedMealItem(
        name: '牛肉炒时蔬',
        nameEn: 'beef veggie stir-fry',
        grams: 300,
        per100g: NutritionSnapshot(
          kcal: 150,
          proteinG: 20,
          carbG: 10,
          fatG: 150,
        ),
        confidence: 0.5,
      ),
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 无效营养只在对应行提示，不预览异常数值或重复弹出提示。
    expect(inSheet(find.text('库中已有相似食物：')), findsNothing);
    expect(inSheet(find.textContaining('脂肪 450.0 克')), findsNothing);
    expect(inSheet(find.text('请确认')), findsOneWidget);
    recordRemote.mode = FakeRemoteMode.offline;
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(await db.foodDao.searchFoods('牛肉炒时蔬', ownerUserId: 'u-1'), isEmpty);
    expect(customRemote.receivedContributeIds, isEmpty);
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    expect(find.text('营养数值异常，请检查或删除该条后再记录'), findsOneWidget);
    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('克数为 0：不回退 AI 估值静默入账', (tester) async {
    final outcome = await comboOutcome();
    recognitionService.outcome = RecognitionSuccess(<RecognizedMealItem>[
      outcome.items.first,
    ]);
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);
    await tester.enterText(inSheet(find.byType(TextField)).first, '1e3');
    await tester.pump();
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pumpAndSettle();
    expect(find.text('请输入数字，如 12.5'), findsOneWidget);
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    await tester.enterText(inSheet(find.byType(TextField)).first, '0');
    await tester.pump();
    await tester.tap(inSheet(find.text('全部记录')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    expect(find.text('请输入 0.1–5000 克之间的份量'), findsOneWidget);
    expect(inSheet(find.text('确认这餐明细')), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('全部删除后「全部记录」禁用，不入账', (tester) async {
    recognitionService.outcome = await comboOutcome();
    await pumpPage(tester);
    await pickPhotoAndRecognize(tester);

    // 删光三条。
    for (var i = 0; i < 3; i++) {
      await tester.tap(inSheet(find.byIcon(Icons.close)).first);
      await tester.pump();
    }
    expect(inSheet(find.text('白米饭')), findsNothing);

    final logAll = tester.widget<FilledButton>(
      inSheet(find.widgetWithText(FilledButton, '全部记录')),
    );
    expect(logAll.onPressed, isNull); // 禁用
    await settleUi(tester);
  });
}
