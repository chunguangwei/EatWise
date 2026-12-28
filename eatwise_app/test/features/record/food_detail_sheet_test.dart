import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/network/api_exception.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/sync_status.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/fasting/domain/nutrition_goal.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/moderation/application/moderation_controller.dart';
import 'package:eatwise/features/moderation/data/moderation_api.dart';
import 'package:eatwise/features/record/data/record_remote.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/presentation/food_detail_sheet.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:eatwise/features/settings/data/user_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

/// 阶段 E 食物详情弹层 widget 测试：信息分层（名称/热量大字/供能三圆环/
/// 数据来源/明细折叠区）+ 份量输入实时预览及目标占比 + 确认回调。
void main() {
  const food = Food(
    id: 'f-rice',
    nameZh: '白米饭',
    nameEn: 'White Rice',
    aliasesZh: '["米饭","白饭"]',
    aliasesEn: '["rice","steamed rice"]',
    kcalPer100g: 116,
    proteinPer100g: 2.6,
    carbPer100g: 25.9,
    fatPer100g: 0.3,
    isCustom: false,
    source: 'manual',
    customSyncPending: false,
    customLocalVersion: 0,
    customClientRequestId: 'req-1',
    customSyncFailCount: 0,
    customSyncFailed: false,
  );

  // 当前每日目标（D-04 §1.6），只作本份摄入占比参考。
  const goal = NutritionGoal(
    bmr: null,
    tdee: null,
    targetKcal: 2000,
    proteinG: 125,
    carbG: 225,
    fatG: 67,
    usedFallback: true,
    configVersion: '1.0.0',
  );

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  Future<void> pumpSheet(
    WidgetTester tester, {
    required ValueChanged<String> onConfirm,
    AppLocale locale = AppLocale.zhCn,
    Food food = food,
    ThemeData? theme,
    List<Override> extraOverrides = const <Override>[],
  }) async {
    await LocaleSettings.setLocale(locale);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          nutritionGoalProvider.overrideWithValue(goal),
          // userMeProvider 默认回落 null（非管理员视角；失败重试 timer
          // 会在假时钟区挂 pending，见 settings_providers 注释）。
          userMeProvider.overrideWith((ref) => Future<UserMeView?>.value()),
          ...extraOverrides,
        ],
        child: TranslationProvider(
          child: MaterialApp(
            theme: theme ?? AppTheme.light(),
            home: Scaffold(
              body: FoodDetailSheet(
                food: food,
                onConfirm: (text, _, _) => onConfirm(text),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('短横屏键盘上方保留食物、份量和确认操作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(844, 390);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          nutritionGoalProvider.overrideWithValue(goal),
          userMeProvider.overrideWith((ref) => Future<UserMeView?>.value()),
        ],
        child: TranslationProvider(
          child: MaterialApp(theme: AppTheme.light(), home: const Scaffold()),
        ),
      ),
    );
    unawaited(
      showFoodDetailSheet(
        context: tester.element(find.byType(Scaffold)),
        food: food,
        onConfirm: (_, _, _) {},
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.pump();
    final input = find.byType(EditableText);
    final original = tester.state<EditableTextState>(input);
    expect(find.byTooltip('收起键盘').hitTestable(), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 24);
    await tester.pumpAndSettle();
    expect(find.byTooltip('收起键盘').hitTestable(), findsOneWidget);
    expect(
      tester.getCenter(find.byTooltip('收起键盘')).dx,
      lessThan(tester.getCenter(input).dx),
    );
    for (final (w, h, k) in [
      (844, 390, 240),
      (390, 844, 340),
      (360, 540, 210),
      (720, 360, 230),
      (844, 390, 240),
    ]) {
      tester.view.physicalSize = Size(w.toDouble(), h.toDouble());
      tester.view.viewInsets = FakeViewPadding(bottom: k.toDouble());
      await tester.pumpAndSettle();
      expect(tester.state<EditableTextState>(input), same(original));
      expect(original.widget.focusNode.hasFocus, isTrue);
      expect(input.hitTestable(), findsOneWidget);
      if (w == 360 || w == 390) {
        expect(
          find.widgetWithText(ChoiceChip, '早餐').hitTestable(),
          findsOneWidget,
        );
      }
      final field = tester.getRect(input);
      final button = tester.getRect(find.byType(FilledButton).first);
      expect(field.top, greaterThanOrEqualTo(0));
      expect(field.bottom, lessThanOrEqualTo(button.top));
      expect(button.bottom, lessThanOrEqualTo(h - k));
      expect(find.text('确认记录').hitTestable(), findsOneWidget);
    }
    await tester.tap(find.byTooltip('餐次'));
    await tester.pumpAndSettle();
    final breakfast = find.widgetWithText(ChoiceChip, '早餐');
    expect(tester.getBottomLeft(breakfast).dy, lessThanOrEqualTo(150));
    await tester.tap(breakfast);
    await tester.pumpAndSettle();
    expect(original.widget.focusNode.hasFocus, isTrue);
    expect(find.text('早餐').hitTestable(), findsOneWidget);
    tester.testTextInput.enterText('1.');
    await tester.pumpAndSettle();
    expect(find.text('请补全小数').hitTestable(), findsOneWidget);
    final another = tester.widget<OutlinedButton>(
      find.byType(OutlinedButton).first,
    );
    expect(another.onPressed, isNull);
    expect(
      another.style?.side?.resolve({WidgetState.disabled}),
      BorderSide.none,
    );
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton).first).onPressed,
      isNull,
    );
    for (final malformed in ['1e3', '12,5', '1.2.3']) {
      tester.testTextInput.enterText(malformed);
      await tester.pumpAndSettle();
      expect(find.text('请输入数字，如 12.5').hitTestable(), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton).first).onPressed,
        isNull,
      );
      expect(tester.state<EditableTextState>(input), same(original));
    }
    for (final invalid in ['5001', '0.09', '0']) {
      tester.testTextInput.enterText(invalid);
      await tester.pumpAndSettle();
      final hint = find.text('请输入 0.1–5000 克');
      expect(hint.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(hint).dy, lessThanOrEqualTo(150));
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton).first).onPressed,
        isNull,
      );
      expect(original.widget.focusNode.hasFocus, isTrue);
    }
    tester.testTextInput.enterText('120');
    await tester.pumpAndSettle();
    expect(find.textContaining('白米饭'), findsOneWidget);
    expect(find.text('139.2 千卡').hitTestable(), findsOneWidget);
    expect(find.text('再记').hitTestable(), findsOneWidget);
    expect(find.byTooltip('记录并继续添加').hitTestable(), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(FilledButton),
        matching: find.text('白米饭'),
      ),
      findsNothing,
    );
    tester.view.physicalSize = const Size(360, 540);
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pumpAndSettle();
    expect(find.textContaining('139.2 千卡').hitTestable(), findsWidgets);
    expect(tester.state<EditableTextState>(input), same(original));
    tester.view.physicalSize = const Size(844, 390);
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_hide_outlined));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(original.widget.focusNode.hasFocus, isFalse);
    expect(original.widget.controller.text, '120');
    expect(find.text('白米饭'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('英文大字短横屏长食物名不得截断克数和确认动作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(720, 360);
    tester.view.viewInsets = const FakeViewPadding(bottom: 220);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await LocaleSettings.setLocale(AppLocale.en);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          nutritionGoalProvider.overrideWithValue(goal),
          userMeProvider.overrideWith((ref) => Future<UserMeView?>.value()),
        ],
        child: TranslationProvider(
          child: MaterialApp(theme: AppTheme.dark(), home: const Scaffold()),
        ),
      ),
    );
    String? saved;
    unawaited(
      showFoodDetailSheet(
        context: tester.element(find.byType(Scaffold)),
        food: food.copyWith(nameEn: 'Steamed rice with vegetables and chicken'),
        initialAmount: '125',
        onConfirm: (text, _, _) => saved = text,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('145 kcal').hitTestable(), findsOneWidget);
    final confirm = find.widgetWithText(FilledButton, 'Log it');
    expect(tester.getRect(confirm).bottom, lessThanOrEqualTo(140));
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(saved, '125');
  });

  testWidgets('超长份量输入不崩溃且不可确认', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {});
    await tester.enterText(find.byType(TextField).first, '9' * 400);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '确认记录'))
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(const SizedBox());
  });

  // 自定义食物（个人库行）：详情弹层带编辑/分享/删除动作行。
  const customFood = Food(
    id: 'cf-1',
    nameZh: '自制燕窝羹',
    nameEn: 'Custom Bird Nest',
    aliasesZh: '[]',
    aliasesEn: '[]',
    kcalPer100g: 60,
    proteinPer100g: 5,
    carbPer100g: 8,
    fatPer100g: 1,
    isCustom: true,
    source: 'manual',
    customSyncPending: false,
    customLocalVersion: 0,
    customClientRequestId: 'req-cf',
    customSyncFailCount: 0,
    customSyncFailed: false,
  );

  testWidgets('信息分层：名称/来源/热量大字/三圆环/人话注释/折叠区默认收起', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {});

    // 头部名称与来源，避免将单个食物判为放心吃或不应吃。
    expect(find.text('白米饭'), findsOneWidget);
    expect(find.text('数据来源：食物库'), findsOneWidget);
    expect(find.text('输入份量，查看本份占每日热量目标的比例'), findsOneWidget);

    // 基础热量卡仍明确按每100g展示。
    expect(find.text('116'), findsOneWidget);
    expect(find.text('千卡 / 485 千焦 · 每 100 克'), findsOneWidget);

    // 三圆环：供能占比（白米饭 蛋白质 9% / 碳水 89% / 脂肪 2%）+ 人话注释。
    expect(find.text('三大营养素供能比例'), findsOneWidget);
    expect(find.textContaining('2.25 倍'), findsOneWidget);
    expect(find.text('9%'), findsOneWidget);
    expect(find.text('89%'), findsOneWidget);
    expect(find.text('2%'), findsOneWidget);

    // 折叠区默认收起：明细行不可见。
    expect(find.text('每 100 克营养明细'), findsOneWidget);
    expect(find.textContaining('供能 10 千卡'), findsNothing);
  });

  testWidgets('营养环与餐次 chips 在 320 大字体亮暗主题下可辨且触控达标', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    for (final theme in <ThemeData>[AppTheme.light(), AppTheme.dark()]) {
      await pumpSheet(tester, onConfirm: (_) {}, theme: theme);
      final colors = theme.extension<AppColors>()!;

      Color ringColor(String percent) {
        final paint = find
            .ancestor(
              of: find.text(percent),
              matching: find.byType(CustomPaint),
            )
            .first;
        final painter = tester.widget<CustomPaint>(paint).painter!;
        return (painter as dynamic).color as Color;
      }

      expect(ringColor('9%'), colors.chartPurple);
      expect(ringColor('89%'), colors.ringMove);
      expect(ringColor('2%'), colors.ringStand);

      final selected = tester
          .widgetList<ChoiceChip>(find.byType(ChoiceChip))
          .singleWhere((chip) => chip.selected);
      expect(selected.labelStyle!.color, colors.textPrimary);
      expect(selected.labelStyle!.fontWeight, FontWeight.w600);
      expect(
        selected.selectedColor,
        colors.brandPrimary.withValues(alpha: 0.14),
      );
      expect(selected.showCheckmark, isTrue);
      expect(selected.checkmarkColor, colors.textPrimary);
      expect(
        tester.getSize(find.byWidget(selected)).height,
        greaterThanOrEqualTo(44),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }
  });

  testWidgets('折叠区展开：NRV% 表 + 三大营养素明细 + 别名', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {});
    await tester.ensureVisible(find.text('每 100 克营养明细'));
    await tester.pump();
    await tester.tap(find.text('每 100 克营养明细'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // NRV% 表：表头 + 能量行（kJ）+ 三大营养素行（无钠数据不出钠行）。
    expect(find.text('营养素'), findsOneWidget);
    expect(find.text('NRV%'), findsOneWidget);
    expect(find.text('485 千焦'), findsOneWidget); // 116 kcal × 4.184
    expect(find.text('6%'), findsOneWidget); // 能量 NRV
    expect(find.text('4%'), findsOneWidget); // 蛋白质 2.6/60
    expect(find.text('1%'), findsOneWidget); // 脂肪 0.3/60
    expect(find.text('钠'), findsNothing);

    expect(find.text('蛋白质 2.6 克 · 供能 10 千卡'), findsOneWidget);
    expect(find.text('碳水 25.9 克 · 供能 104 千卡'), findsOneWidget);
    expect(find.text('脂肪 0.3 克 · 供能 3 千卡'), findsOneWidget);
    expect(find.text('别名：米饭、白饭'), findsOneWidget);
  });

  testWidgets('份量输入实时预览 + 每日目标占比联动 + 确认回调带出份量', (tester) async {
    String? confirmed;
    await pumpSheet(tester, onConfirm: (text) => confirmed = text);

    // 初始无本份预览，不将缺失份量回退为100g。
    expect(find.text('热量 232 千卡'), findsNothing);
    await tester.ensureVisible(find.byType(TextField));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '200');
    await tester.pump();
    expect(find.text('热量 232 千卡'), findsOneWidget);
    expect(find.text('232'), findsOneWidget);
    expect(find.text('千卡 · 本次 200 克'), findsOneWidget);
    expect(find.text('蛋白质 5.2 克'), findsOneWidget);
    // 200g → 232 kcal，占2000 kcal当前目标的11.6%。
    expect(find.text('本份占每日热量目标 11.6%'), findsOneWidget);
    expect(find.text('本份 200 克 · 当前每日目标 2000 千卡'), findsOneWidget);

    // 明确输入框形态（真机走查「份量看不出可点改」）：「克」单位后缀 +
    // 可见描边（enabledBorder 非 BorderSide.none）。
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration!.suffixText, '克');
    final border = field.decoration!.enabledBorder! as OutlineInputBorder;
    expect(border.borderSide.style, BorderStyle.solid);

    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(confirmed, '200');
    expect(field.focusNode!.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('英文语言环境：名称/来源/注释切英文', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {}, locale: AppLocale.en);
    expect(find.text('White Rice'), findsOneWidget);
    expect(find.text('Data source: Food database'), findsOneWidget);
    expect(find.textContaining('2.25×'), findsOneWidget);
    expect(find.text('Nutrition per 100 g'), findsOneWidget);
  });

  testWidgets('自定义食物：动作行含编辑/分享/删除', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {}, food: customFood);
    expect(
      find.byKey(const ValueKey<String>('foodDetail.edit')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.share')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.delete')),
      findsOneWidget,
    );
    expect(find.text('分享给所有用户'), findsOneWidget);
  });

  testWidgets('共享/内置食物：不渲染动作行', (tester) async {
    await pumpSheet(tester, onConfirm: (_) {}); // 默认 isCustom=false
    expect(find.byKey(const ValueKey<String>('foodDetail.edit')), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('foodDetail.share')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.delete')),
      findsNothing,
    );
  });

  testWidgets('自定义食物审核中：隐藏分享入口（徽标已示审核中）', (tester) async {
    await pumpSheet(
      tester,
      onConfirm: (_) {},
      food: customFood.copyWith(contributionStatus: const Value('pending')),
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.edit')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.share')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.delete')),
      findsOneWidget,
    );
    expect(find.text('审核中'), findsOneWidget);
  });

  testWidgets('自定义食物已晋升共享（approved）：动作行全隐藏（改删权已失）', (tester) async {
    await pumpSheet(
      tester,
      onConfirm: (_) {},
      food: customFood.copyWith(contributionStatus: const Value('approved')),
    );
    expect(find.byKey(const ValueKey<String>('foodDetail.edit')), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('foodDetail.share')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('foodDetail.delete')),
      findsNothing,
    );
  });

  testWidgets('占位食物行（名称==id）：标题回退「未知食物」+ id 小字可查', (tester) async {
    // v1.13.18 走查：详情页同样不能把原始 id 当名字（回查补名前的兜底）。
    const placeholder = Food(
      id: 'cf_223767c7',
      nameZh: 'cf_223767c7',
      nameEn: 'cf_223767c7',
      aliasesZh: '[]',
      aliasesEn: '[]',
      kcalPer100g: 250,
      proteinPer100g: 10,
      carbPer100g: 5,
      fatPer100g: 20,
      isCustom: false,
      source: 'manual',
      customSyncPending: false,
      customLocalVersion: 0,
      customClientRequestId: '',
      customSyncFailCount: 0,
      customSyncFailed: false,
    );
    await pumpSheet(tester, onConfirm: (_) {}, food: placeholder);

    expect(find.text('未知食物'), findsOneWidget);
    expect(find.text('cf_223767c7'), findsOneWidget); // id 小字保留可查
  });

  group('管理员删除（role==admin，DELETE /v1/moderation/foods/:id）', () {
    const adminMe = UserMeView(
      id: 'u-admin',
      username: 'boss',
      maskedPhone: '',
      role: 'admin',
    );

    late AppDatabase db;
    late RecordRepository repo;
    late FakeModerationRemote remote;
    late List<Override> adminOverrides;

    setUp(() async {
      db = AppDatabase.memory();
      repo = RecordRepository(
        db: db,
        remote: FakeRecordRemote(),
        location: tz.UTC,
      );
      remote = FakeModerationRemote();
      adminOverrides = <Override>[
        recordRepositoryProvider.overrideWithValue(repo),
        moderationRemoteProvider.overrideWithValue(remote),
        userMeProvider.overrideWith((ref) => Future.value(adminMe)),
      ];
      addTearDown(() async {
        await repo.dispose();
        await db.close();
      });
    });

    /// 落共享食物行 + 一条本机引用记录（admin 直清断言用）。
    Future<void> seedFoodWithEntry() async {
      await db.foodDao.upsertAll(<FoodsCompanion>[food.toCompanion(true)]);
      await db.foodEntryDao.insertEntry(
        FoodEntriesCompanion(
          localId: const Value('l-1'),
          userId: const Value('anonymous'),
          clientRequestId: const Value('cr-1'),
          syncStatus: const Value(SyncStatus.synced),
          serverId: const Value('srv-1'),
          datetimeUtc: const Value('2026-09-23T01:00:00.000Z'),
          localDate: Value(
            DateTime.now().toLocal().toIso8601String().substring(0, 10),
          ),
          foodId: const Value('f-rice'),
          amountG: const Value(200),
          kcal: const Value(232),
          proteinG: const Value(5.2),
          carbG: const Value(51.8),
          fatG: const Value(0.6),
          source: const Value(EntrySource.manual),
          createdAtUtc: const Value('2026-09-23T01:00:00.000Z'),
          updatedAtUtc: const Value('2026-09-23T01:00:00.000Z'),
        ),
      );
    }

    testWidgets('owner 与管理员删除确认动作均使用 signalRed 危险语义', (tester) async {
      for (final owner in <bool>[true, false]) {
        await pumpSheet(
          tester,
          onConfirm: (_) {},
          food: owner ? customFood : food,
          extraOverrides: adminOverrides,
        );
        final entry = find.byKey(
          ValueKey<String>(
            owner ? 'foodDetail.delete' : 'foodDetail.adminDelete',
          ),
        );
        await tester.ensureVisible(entry);
        await tester.pump();
        await tester.tap(entry);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final confirm = tester.widget<TextButton>(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.widgetWithText(TextButton, '删除'),
          ),
        );
        expect(
          confirm.style!.foregroundColor!.resolve(<WidgetState>{}),
          AppColors.light.signalRed,
        );
        await tester.tap(find.text('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      }
      expect(remote.receivedFoodDeletes, isEmpty);
    });

    testWidgets('admin 共享食物见「删除（管理员）」；确认弹窗明示级联；删除成功直清+提示条数', (tester) async {
      await seedFoodWithEntry();
      remote.deleteFoodResult = 3;
      await pumpSheet(
        tester,
        onConfirm: (_) {},
        extraOverrides: adminOverrides,
      );

      final entry = find.byKey(
        const ValueKey<String>('foodDetail.adminDelete'),
      );
      expect(entry, findsOneWidget);
      expect(find.text('删除（管理员）'), findsOneWidget);

      // 确认弹窗：明示级联后果；取消不调用。
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('删除该食品？'), findsOneWidget);
      expect(find.text('将删除该食品及所有用户的相关饮食记录，不可撤销。'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(remote.receivedFoodDeletes, isEmpty);

      // 确认 → 远端删除 + 本机直清 + snackbar 带级联条数 + 弹层关闭。
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(remote.receivedFoodDeletes, <String>['f-rice']);
      expect(find.text('已删除，级联清理 3 条记录'), findsOneWidget);
      expect(find.text('删除该食品？'), findsNothing); // 详情弹层已关闭
      // 本机直清：食物行删除 + 引用记录删除 + 聚合重算归零。
      expect(await db.foodDao.getById('f-rice'), isNull);
      expect(
        await db.foodEntryDao.entriesForFood('anonymous', 'f-rice'),
        isEmpty,
      );

      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold).first),
      ).hideCurrentSnackBar();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('admin 查看自定义 owner 食物：仍是 owner 动作行，不显示管理员删除（互斥）', (
      tester,
    ) async {
      await pumpSheet(
        tester,
        onConfirm: (_) {},
        food: customFood,
        extraOverrides: adminOverrides,
      );
      expect(
        find.byKey(const ValueKey<String>('foodDetail.edit')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('foodDetail.delete')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('foodDetail.adminDelete')),
        findsNothing,
      );
    });

    testWidgets('404 NOT_FOUND（服务端已删的幽灵行）：本地直清 + 友好提示，不当错误', (tester) async {
      await seedFoodWithEntry();
      remote.deleteFoodError = const BusinessApiException(
        httpStatus: 404,
        code: 'NOT_FOUND',
        message: '资源不存在',
      );
      await pumpSheet(
        tester,
        onConfirm: (_) {},
        extraOverrides: adminOverrides,
      );

      final entry = find.byKey(
        const ValueKey<String>('foodDetail.adminDelete'),
      );
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 不弹原始错误；友好文案 + 弹层关闭 + 本机照样直清。
      expect(find.text('资源不存在'), findsNothing);
      expect(find.text('该食品已不存在，已从本地移除'), findsOneWidget);
      expect(find.text('删除该食品？'), findsNothing);
      expect(await db.foodDao.getById('f-rice'), isNull);
      expect(
        await db.foodEntryDao.entriesForFood('anonymous', 'f-rice'),
        isEmpty,
      );

      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold).first),
      ).hideCurrentSnackBar();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('非 ApiException 异常：给可见错误提示而非静默（「点了没反应」防线）', (tester) async {
      await seedFoodWithEntry();
      remote.deleteFoodError = StateError('unexpected parse boom');
      await pumpSheet(
        tester,
        onConfirm: (_) {},
        extraOverrides: adminOverrides,
      );

      final entry = find.byKey(
        const ValueKey<String>('foodDetail.adminDelete'),
      );
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 兜底错误提示可见（不再静默）；详情仍在（未清理）。
      final scaffold = tester.element(find.byType(Scaffold).first);
      final messenger = ScaffoldMessenger.of(scaffold);
      expect(messenger, isNotNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(await db.foodDao.getById('f-rice'), isNotNull);

      messenger.hideCurrentSnackBar();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('409 FOOD_UNDER_REVIEW：提示等待审核，弹层不关闭，本机不清理', (tester) async {
      await seedFoodWithEntry();
      remote.deleteFoodError = const BusinessApiException(
        httpStatus: 409,
        code: 'FOOD_UNDER_REVIEW',
        message: 'under review',
      );
      await pumpSheet(
        tester,
        onConfirm: (_) {},
        extraOverrides: adminOverrides,
      );

      final entry = find.byKey(
        const ValueKey<String>('foodDetail.adminDelete'),
      );
      await tester.ensureVisible(entry);
      await tester.pump();
      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('该食物正在审核中，暂时无法删除，请先等待审核完成'), findsOneWidget);
      expect(find.text('删除（管理员）'), findsOneWidget); // 详情仍在
      expect(await db.foodDao.getById('f-rice'), isNotNull);
      expect(
        await db.foodEntryDao.entriesForFood('anonymous', 'f-rice'),
        hasLength(1),
      );

      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold).first),
      ).hideCurrentSnackBar();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });
}
