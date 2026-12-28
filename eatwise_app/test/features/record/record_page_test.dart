import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/analytics_client.dart';
import 'package:eatwise/core/analytics/analytics_context.dart';
import 'package:eatwise/core/analytics/analytics_event.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/analytics/analytics_service.dart';
import 'package:eatwise/core/analytics/consent_store.dart';
import 'package:eatwise/core/analytics/device_identity_store.dart';
import 'package:eatwise/core/analytics/event_queue_store.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/food_dao.dart';
import 'package:eatwise/core/storage/sync_status.dart';
import 'package:eatwise/core/storage/tables.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/core/widgets/adaptive_layout.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/fasting/domain/nutrition_goal.dart';
import 'package:eatwise/features/fasting/presentation/mini_signal_cards.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/record/application/pending_sync.dart';
import 'package:eatwise/features/record/data/record_remote.dart';
import 'package:eatwise/features/record/data/record_repository.dart';
import 'package:eatwise/features/record/data/water_log_repository.dart';
import 'package:eatwise/features/record/domain/record_models.dart';
import 'package:eatwise/features/record/presentation/food_detail_sheet.dart';
import 'package:eatwise/features/record/presentation/record_page.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/record/presentation/today_meal_list.dart';
import 'package:eatwise/features/record/recognition/domain/engine_availability.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../support/review_capture.dart';
import 'record_test_helper.dart';

/// 录制型假通道：收集上报批次（埋点断言用）。
final class _RecordingClient implements AnalyticsClient {
  final List<AnalyticsEvent> sent = <AnalyticsEvent>[];

  @override
  Future<void> send(List<AnalyticsEvent> batch) async {
    sent.addAll(batch);
  }

  @override
  void logSuppressed(String name, Map<String, Object?> properties) {}
}

final class _DelayedRecordDatabase extends AppDatabase {
  _DelayedRecordDatabase() : super(NativeDatabase.memory());

  late final _DelayedRecordFoodDao _foods = _DelayedRecordFoodDao(this);

  @override
  FoodDao get foodDao => _foods;
  // Delay before the real SQLite transaction starts, so a pending UI save does
  // not artificially hold the database lock and block the next search draft.
  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final gate = _foods.nextRead;
    _foods.nextRead = null;
    if (gate != null) await gate.future;
    return super.transaction(action, requireNew: requireNew);
  }
}

final class _DelayedRecordFoodDao extends FoodDao {
  _DelayedRecordFoodDao(super.db);

  Completer<void>? nextRead;
}

/// M3 记录页 widget 测试：主流程（搜索 → 选食物 → 份量实时重算 →
/// 确认乐观更新 → 「已记录·撤销」吐司 → 撤销撤回）+ 三入口占位 + 待同步角标。
void main() {
  late AppDatabase db;
  late FakeRecordRemote remote;
  late RecordRepository repository;

  setUpAll(() async {
    await initRecordTestTimeZones();
    await loadReviewFont();
  });

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    db = _DelayedRecordDatabase();
    await seedFoods(db);
    remote = FakeRecordRemote();
    repository = RecordRepository(
      db: db,
      remote: remote,
      location: tz.getLocation('Asia/Shanghai'),
    );
    // 在 addTearDown（真实事件区）关闭资源；不要在测试体内 close——
    // drift 流退订时用 `Timer.run` 清理查询缓存，在 widget 测试的假时钟区
    // 里 await close 会等不到 Timer 触发而死锁（挂起 10 分钟超时）。
    addTearDown(() async {
      await repository.dispose();
      await db.close();
    });
  });

  /// 测试收尾：隐藏吐司（取消其时长 Timer）→ 失焦输入框（取消光标
  /// 闪烁 Timer）→ 卸载页面并多次 pump。
  ///
  /// 卸载会退订 drift watch 流：退订回调经微任务完成后，drift 用
  /// `Timer.run` 延迟清理查询缓存（见 stream_queries.dart 注释），该 Timer
  /// 落在假时钟区，必须在其入队后再 pump 一次冲刷，否则 flutter_test 收尾
  /// 判定「Timer 未决」。db.close 留给 addTearDown（真实事件区），在测试体
  /// 内 await close 会等不到假时钟 Timer 触发而死锁挂起。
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
    bool allowed = true,
    StateProvider<RecordRepository>? session,
    VoidCallback? onRemote,
    AnalyticsService? analytics,
    ThemeData? theme,
    double textScale = 1,
    bool fold = false,
    ValueNotifier<bool>? active,
    Future<PendingSyncResult> Function()? manualSync,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          if (onRemote != null)
            remoteFoodSearchProvider.overrideWith((ref) {
              onRemote();
              throw StateError('offline');
            }),
          healthAllowedProvider.overrideWithValue(allowed),
          if (session == null)
            recordRepositoryProvider.overrideWithValue(repository)
          else
            recordRepositoryProvider.overrideWith((ref) => ref.watch(session)),
          if (manualSync != null)
            recordManualSyncProvider.overrideWithValue(manualSync),
          aiEngineAvailabilityFnProvider.overrideWithValue(
            () async => AiEngineAvailability.ondeviceReady,
          ),
          waterLogRepositoryProvider.overrideWithValue(
            WaterLogRepository(db: db),
          ),
          // 阶段 E 食物详情弹层的红绿灯徽标依赖每日营养目标
          // （生产由 main 注入 SharedPreferences 快照；测试注入兜底口径）。
          nutritionGoalProvider.overrideWithValue(
            const NutritionGoal(
              bmr: null,
              tdee: null,
              targetKcal: 2000,
              proteinG: 125,
              carbG: 225,
              fatG: 67,
              usedFallback: true,
              configVersion: '1.0.0',
            ),
          ),
          if (analytics != null)
            analyticsServiceProvider.overrideWithValue(analytics),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            theme: reviewTheme(theme ?? AppTheme.light()),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(textScale)),
              child: fold ? AppViewport(child: child!) : child!,
            ),
            home: active == null
                ? const RecordPage()
                : ValueListenableBuilder<bool>(
                    valueListenable: active,
                    builder: (context, enabled, _) =>
                        TickerMode(enabled: enabled, child: const RecordPage()),
                  ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  for (final locale in [AppLocale.en, AppLocale.zhCn]) {
    testWidgets('记录入口在360小屏大字体下完整显示 $locale', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await LocaleSettings.setLocale(locale);
      await pumpPage(tester, textScale: 2);
      expect(tester.takeException(), isNull);
      final fields = find.byType(TextField);
      expect(tester.getRect(fields.first).bottom, lessThan(640));
      await captureReview(tester, 'record-${locale.languageCode}-large');
      await settleUi(tester);
    });
  }

  for (final dark in [false, true]) {
    testWidgets('记录页视觉基线：亮暗色常规字号 $dark', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpPage(tester, theme: dark ? AppTheme.dark() : AppTheme.light());
      expect(tester.takeException(), isNull);
      await captureReview(tester, 'record-${dark ? 'dark' : 'light'}');
      await settleUi(tester);
    });
  }

  testWidgets('记录页授权弹窗横转与放大字体后同意按钮无需滚动可点击', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: 100,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester, allowed: false, textScale: 1.6);
    await tester.tap(find.textContaining('已保存在本机'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(844, 390);
    tester.view.padding = const FakeViewPadding(bottom: 21);
    await tester.pumpAndSettle();
    final button = find.widgetWithText(FilledButton, '同意使用健康数据');
    expect(button.hitTestable(), findsOneWidget);
    expect(tester.getRect(button).bottom, lessThanOrEqualTo(369));
    await tester.tap(find.text('暂不授权'));
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    expect(find.textContaining('已保存在本机'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('刚添加即删除同步清理撤销入口和计时器', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '150');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认记录'));
    await tester.pumpAndSettle();
    expect(find.text('撤销'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.delete_outline_rounded).first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('撤销'), findsNothing);
    expect(find.text('已删除'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    expect(remote.pushCount, 0);
    await settleUi(tester);
  });

  testWidgets('小数克数列表与热量保留小数', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: .1,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester);
    expect(find.text('0.1 克'), findsOneWidget);
    expect(find.text('0.1 千卡'), findsWidgets);
    await settleUi(tester);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('长列表清空搜索恢复原位置，改餐次后目标和标题同时可见 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(411, 914);
      addTearDown(tester.view.reset);
      remote.mode = FakeRemoteMode.offline;
      for (var i = 0; i < 15; i++) {
        await repository.addEntry(
          RecordDraft(
            foodId: 'f-rice',
            amountG: i == 14 ? 12.3456789 : 100,
            mealType: MealType.lunch,
            mealUtc: DateTime.now().toUtc().subtract(Duration(seconds: 14 - i)),
            source: EntrySource.manual,
          ),
        );
      }
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      final row = find.text('12.35 克');
      await tester.drag(find.byType(TodayMealList), const Offset(0, -1100));
      await tester.pumpAndSettle();
      expect(row.hitTestable(), findsOneWidget);
      final search = find.byType(TextField).first;
      await tester.tap(search);
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('白米饭');
      await tester.pumpAndSettle();
      expect(find.byType(TodayMealList), findsNothing);
      tester.testTextInput.enterText('');
      await tester.pumpAndSettle();
      for (final inset in [210.0, 130.0, 60.0, 12.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pump(const Duration(milliseconds: 16));
      }
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(row.hitTestable(), findsOneWidget);
      await tester.tap(find.byIcon(Icons.edit_rounded).last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(row.hitTestable(), findsOneWidget);
      expect(find.text('早餐').hitTestable(), findsOneWidget);
      expect(find.text('已更新记录 · 早餐').hitTestable(), findsOneWidget);
      await settleUi(tester);
    });

    testWidgets('普通保存定位长列表新行，旋转保持，拖动取消跟随 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      addTearDown(tester.view.reset);
      remote.mode = FakeRemoteMode.offline;
      for (var i = 0; i < 14; i++) {
        await repository.addEntry(
          RecordDraft(
            foodId: 'f-rice',
            amountG: 100,
            mealType: MealType.breakfast,
            mealUtc: DateTime.now().toUtc(),
            source: EntrySource.manual,
          ),
        );
      }
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await tester.tap(find.byType(TextField).first);
      await tester.pump();
      tester.testTextInput.enterText('白米饭');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '白米饭'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField).last);
      await tester.pump();
      tester.testTextInput.enterText('12.59');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, '早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认记录'));
      await tester.pumpAndSettle();
      TodayMealList list() =>
          tester.widget<TodayMealList>(find.byType(TodayMealList));
      final grams = find.text('12.59 克');
      expect(grams.hitTestable(), findsOneWidget);
      expect(find.text('已记录').hitTestable(), findsOneWidget);
      expect(find.text(' · 12.59 克').hitTestable(), findsOneWidget);
      expect(find.text('撤销').hitTestable(), findsOneWidget);
      expect(list().highlightId, isNotNull);
      expect(list().highlightId, list().revealId);
      expect(
        tester
            .state<EditableTextState>(find.byType(EditableText).first)
            .widget
            .focusNode
            .hasFocus,
        isFalse,
      );
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(grams.hitTestable(), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(list().highlightId, isNull);
      await tester.drag(grams, const Offset(0, 260));
      await tester.pumpAndSettle();
      expect(list().revealId, isNull);
      tester.view.physicalSize = const Size(844, 390);
      await tester.pumpAndSettle();
      expect(grams.hitTestable(), findsNothing);
      await settleUi(tester);
    });

    testWidgets('第五笔连续添加在键盘和旋转后完整可见 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      remote.mode = FakeRemoteMode.offline;
      for (var i = 0; i < 4; i++) {
        await repository.addEntry(
          RecordDraft(
            foodId: 'f-rice',
            amountG: 100,
            mealType: MealType.breakfast,
            mealUtc: DateTime.now().toUtc(),
            source: EntrySource.manual,
          ),
        );
      }
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await tester.tap(find.byType(TextField).first);
      await tester.pump();
      tester.testTextInput.enterText('白米饭');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '白米饭'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField).last);
      await tester.pump();
      tester.testTextInput.enterText('12.5');
      await tester.pumpAndSettle();
      // Keep seed and new row in one meal across UTC CI and the Shanghai fixture.
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, '早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('记录并继续添加'));
      await tester.pumpAndSettle();
      final search = tester.state<EditableTextState>(
        find.byType(EditableText).first,
      );
      for (final (width, height, inset) in [
        (390, 844, 350),
        (844, 390, 240),
        (390, 844, 370),
      ]) {
        tester.view.physicalSize = Size(width.toDouble(), height.toDouble());
        tester.view.viewInsets = FakeViewPadding(bottom: inset.toDouble());
        await tester.pumpAndSettle();
        expect(search.widget.focusNode.hasFocus, isTrue);
        final grams = find.text('12.5 克');
        expect(grams.hitTestable(), findsOneWidget);
        expect(
          tester.getBottomLeft(grams).dy,
          lessThanOrEqualTo(height - inset),
        );
        expect(find.text('14.5 千卡').hitTestable(), findsOneWidget);
      }
      tester.testTextInput.enterText('鸡蛋');
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '鸡蛋'), findsOneWidget);
      await settleUi(tester);
    });
  }

  testWidgets('键盘内即时反馈补传成功，收起键盘不重复提示', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: 12.5,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester);
    await repository.retryPending();
    await tester.pumpAndSettle();
    final success = find.text('待同步记录已上传');
    expect(success, findsNothing);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 330);
    tester.testTextInput.enterText('鸡蛋');
    await tester.pumpAndSettle();
    remote.mode = FakeRemoteMode.success;
    await repository.retryPending();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('record-keyboard-synced')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.pump(const Duration(seconds: 7));
    expect(find.byKey(const ValueKey('record-keyboard-synced')), findsNothing);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(success, findsNothing);
    final search = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );
    expect(search.widget.focusNode.hasFocus, isTrue);
    await tester.tap(find.byKey(const ValueKey('record-last-sync')));
    await tester.pumpAndSettle();
    expect(find.textContaining('本次会话最近补传成功'), findsOneWidget);
    await tester.tap(find.byType(TextButton).last);
    await tester.pumpAndSettle();
    expect(search.widget.focusNode.hasFocus, isFalse);
    expect(search.widget.controller.text, '鸡蛋');
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.pump(const Duration(seconds: 6));
    await repository.retryPending();
    await tester.pumpAndSettle();
    expect(success, findsNothing);
    await settleUi(tester);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('横屏编辑底部记录回竖屏保持编辑项可见 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      remote.mode = FakeRemoteMode.offline;
      for (var i = 0; i < 10; i++) {
        await repository.addEntry(
          RecordDraft(
            foodId: 'f-rice',
            amountG: 100,
            mealType: MealType.breakfast,
            mealUtc: DateTime.now().toUtc(),
            source: EntrySource.manual,
          ),
        );
      }
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await tester.tap(find.byType(TextField).first);
      await tester.pumpAndSettle();
      final search = tester.state<EditableTextState>(
        find.byType(EditableText).first,
      );
      tester.testTextInput.hide();
      await tester.pumpAndSettle();
      expect(search.widget.focusNode.hasFocus, isTrue);
      final edit = find.byIcon(Icons.edit_rounded).last;
      await tester.ensureVisible(edit);
      await tester.pumpAndSettle();
      await tester.tap(edit);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('edit-portion')));
      await tester.pump();
      tester.view.physicalSize = const Size(844, 390);
      tester.view.viewInsets = const FakeViewPadding(bottom: 250);
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('12.59');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(search.widget.focusNode.hasFocus, isFalse);
      expect(find.text('已更新记录 · 早餐').hitTestable(), findsOneWidget);
      expect(find.textContaining('条待同步').hitTestable(), findsOneWidget);
      expect(find.byTooltip('拍照记').hitTestable(), findsOneWidget);
      expect(find.text('拍照记').hitTestable(), findsOneWidget);
      expect(find.text('12.59 克').hitTestable(), findsOneWidget);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.text('12.59 克').hitTestable(), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('14.6 千卡').hitTestable(), findsOneWidget);
      await settleUi(tester);
    });
  }

  for (final locale in [AppLocale.zhCn, AppLocale.en]) {
    testWidgets('侧栏扣除后短横屏两倍字仍能同时核对份量和重试 $locale', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(448, 328);
      addTearDown(tester.view.reset);
      await LocaleSettings.setLocale(locale);
      remote.mode = FakeRemoteMode.offline;
      await repository.addEntry(
        RecordDraft(
          foodId: 'f-rice',
          amountG: 12.5,
          mealUtc: DateTime.now().toUtc(),
          source: EntrySource.manual,
        ),
      );
      await pumpPage(
        tester,
        theme: AppTheme.dark(),
        textScale: 2,
        manualSync: () async => PendingSyncResult.network,
      );
      final amount = find.textContaining('12.5');
      final icon = find.byIcon(Icons.cloud_upload_rounded);
      expect(amount.hitTestable(), findsOneWidget);
      expect(
        tester.getCenter(amount).dx,
        greaterThan(tester.getRect(find.byType(TextField).first).right),
      );
      await tester.tap(icon);
      await tester.pumpAndSettle();
      expect(amount.hitTestable(), findsOneWidget);
      expect(icon.hitTestable(), findsOneWidget);
      await captureReview(tester, 'landscape-sync-${locale.languageCode}');
      expect(tester.takeException(), isNull);
      await settleUi(tester);
    });
  }

  testWidgets('短横屏放大字和暗色下离线重试可见、恢复时不改变输入身份', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(740, 340);
    addTearDown(tester.view.reset);
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: 12.5,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester, theme: AppTheme.dark(), textScale: 1.6);
    final search = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );
    final retry = find.textContaining('条待同步');
    expect(retry.hitTestable(), findsOneWidget);
    expect(find.text('12.5 克').hitTestable(), findsOneWidget);
    remote.mode = FakeRemoteMode.success;
    await repository.retryPending();
    await tester.pumpAndSettle();
    expect(find.text('待同步记录已上传').hitTestable(), findsOneWidget);
    expect(retry, findsNothing);
    expect(
      tester.state<EditableTextState>(find.byType(EditableText).first),
      same(search),
    );
    await settleUi(tester);
  });

  testWidgets('横屏英文搜索按分栏可用宽度选择短提示', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(760, 360);
    addTearDown(tester.view.reset);
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpPage(tester);
    expect(
      tester
          .widget<TextField>(find.byType(TextField).first)
          .decoration
          ?.hintText,
      'Search foods',
    );
    await settleUi(tester);
  });

  testWidgets('补传只有真实确认并清空队列后才短暂提示', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(
      RecordDraft(
        foodId: 'f-rice',
        amountG: 12.5,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester);
    await repository.retryPending();
    await tester.pumpAndSettle();
    final success = find.text('待同步记录已上传');
    expect(success, findsNothing);
    remote.mode = FakeRemoteMode.success;
    await repository.retryPending();
    await tester.pumpAndSettle();
    expect(success, findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await repository.retryPending();
    await tester.pumpAndSettle();
    expect(success, findsNothing);
    await settleUi(tester);
  });

  testWidgets('横屏继续添加保留可用撤销，不清空第二次搜索', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '150');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('记录并继续添加'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(844, 390);
    tester.view.viewInsets = const FakeViewPadding(bottom: 250);
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('鸡蛋');
    await tester.pumpAndSettle();
    final editor = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );
    await tester.tap(find.byTooltip('撤销').hitTestable());
    await tester.pumpAndSettle();
    expect(editor.widget.controller.text, '鸡蛋');
    expect(editor.widget.focusNode.hasFocus, isTrue);
    expect(find.byType(SnackBar), findsNothing);
    expect(await db.foodEntryDao.pendingUploads('anonymous'), isEmpty);
    await settleUi(tester);
  });

  testWidgets('重试旧记录不计入或提前上传撤销期内的新记录', (tester) async {
    final food = (await db.select(db.foods).get()).first;
    final draft = RecordDraft(
      foodId: food.id,
      amountG: 100,
      mealUtc: DateTime.now().toUtc(),
      source: EntrySource.manual,
    );
    remote.mode = FakeRemoteMode.offline;
    await repository.addEntry(draft);
    remote.mode = FakeRemoteMode.success;
    final fresh = await repository.addEntry(draft);
    await pumpPage(tester);
    final banner = find.text('有 1 条待同步，点此重试');
    expect(banner, findsOneWidget);
    await repository.retryPending();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(remote.pushCount, 1);
    expect(banner, findsNothing);
    expect(find.text('待同步记录已上传'), findsNothing);
    expect(await repository.undo(fresh.localId), isTrue);
    await settleUi(tester);
  });

  testWidgets('拼音组合期间不触发远端搜索，同文本结束组合后恢复', (tester) async {
    var attempts = 0;
    await pumpPage(tester, onRemote: () => attempts++);
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ji',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(attempts, 0);
    tester.testTextInput.enterText('ji');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(attempts, 1);
    await settleUi(tester);
  });

  testWidgets('待同步入口实际重试、在途防重复、网络原因可见', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    final food = (await db.select(db.foods).get()).first;
    await repository.addEntry(
      RecordDraft(
        foodId: food.id,
        amountG: 100,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    final done = Completer<PendingSyncResult>();
    var calls = 0;
    await pumpPage(
      tester,
      manualSync: () {
        calls++;
        return done.future;
      },
    );
    final banner = find.text('有 1 条待同步，点此重试');
    expect(banner, findsOneWidget);
    await tester.tap(banner);
    await tester.pump();
    await tester.tap(find.text('正在同步记录…'));
    await tester.pump();
    expect(calls, 1);
    done.complete(PendingSyncResult.network);
    await tester.pump();
    final error = find.text('网络连接失败，请检查网络后重试');
    expect(error, findsOneWidget);
    final card = find
        .ancestor(of: banner, matching: find.byType(InkWell))
        .first;
    expect(find.descendant(of: card, matching: error), findsOneWidget);
    await tester.tap(error);
    await tester.pump();
    expect(calls, 2);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.byType(TextField).first);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(844, 390);
    tester.view.viewInsets = const FakeViewPadding(bottom: 250);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    expect(find.text('网络连接失败，请检查网络后重试'), findsNothing);
    expect(find.byType(TextField).first.hitTestable(), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('匿名待同步记录提示登录，保留本地记录', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    final food = (await db.select(db.foods).get()).first;
    await repository.addEntry(
      RecordDraft(
        foodId: food.id,
        amountG: 100,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    await pumpPage(tester);
    await tester.tap(find.text('有 1 条待同步，点此重试'));
    await tester.pump();
    expect(find.text('请先登录后同步记录'), findsOneWidget);
    expect(await db.foodEntryDao.pendingEntries('anonymous'), hasLength(1));
    expect(remote.pushCount, 0);
    await settleUi(tester);
  });

  testWidgets('离开记录页后不展示旧同步结果', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    final food = (await db.select(db.foods).get()).first;
    await repository.addEntry(
      RecordDraft(
        foodId: food.id,
        amountG: 100,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );
    final active = ValueNotifier(true);
    addTearDown(active.dispose);
    final done = Completer<PendingSyncResult>();
    await pumpPage(tester, active: active, manualSync: () => done.future);
    await tester.tap(find.text('有 1 条待同步，点此重试'));
    await tester.pump();
    active.value = false;
    await tester.pump();
    done.complete(PendingSyncResult.network);
    await tester.pump();
    expect(find.text('网络连接失败，请检查网络后重试'), findsNothing);
    await settleUi(tester);
  });

  testWidgets('T7 同步拒绝：SnackBar 批量告知一次（计数合并，不再静默消失）', (tester) async {
    // 离线入账两条（本地乐观落库），随后上行被服务端校验拒绝（T7 回滚）。
    remote.mode = FakeRemoteMode.offline;
    final food = (await db.select(db.foods).get()).first;
    final draft = RecordDraft(
      foodId: food.id,
      amountG: 100,
      mealUtc: DateTime.utc(2026, 7, 28, 4),
      source: EntrySource.manual,
    );
    await repository.addEntry(draft);
    await repository.addEntry(draft);

    await pumpPage(tester);
    remote.mode = FakeRemoteMode.reject;
    await repository.retryPending();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900)); // 800ms 批量收集窗

    // 两条回滚合并为一条 SnackBar（计数 2，批量节流不连弹）。
    expect(find.text('2 条记录未能通过服务器校验，已从本地移除，请重新记录'), findsOneWidget);

    await settleUi(tester);
  });

  testWidgets('大屏点击列表在右侧编辑，缩窄保留输入', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(980, 820);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pumpAndSettle();
    await tester.tap(find.text('白米饭'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    final field = find.byType(EditableText).last;
    expect(tester.getRect(field).left, greaterThan(490));
    await tester.tap(field);
    await tester.pump();
    final state = tester.state<EditableTextState>(field);
    tester.testTextInput.enterText('125');
    tester.view.physicalSize = const Size(420, 820);
    await tester.pumpAndSettle();
    expect(tester.state<EditableTextState>(field), same(state));
    expect(state.widget.controller.text, '125');
    expect(state.widget.focusNode.hasFocus, isTrue);
    await settleUi(tester);
  });

  test('128 克米饭与服务端同步前后均为 148.5 千卡', () async {
    final food = (await db.select(db.foods).get()).firstWhere(
      (f) => f.nameZh == '白米饭',
    );
    final shot = NutritionSnapshot.forAmount(food, 128);
    expect(shot.kcal, 148.5);
    expect(formatEntryKcal(shot.kcal), '148.5');
    expect(formatEntryKcal(shot.kcal * 2), '297');
  });
  testWidgets('主流程：搜索 → 份量重算 → 确认入账 → 撤销撤回', (tester) async {
    await pumpPage(tester);

    final originalSearchY = tester
        .getTopLeft(find.byKey(const ValueKey('record-search')))
        .dy;
    // 初始：标题、三入口、无待同步角标。
    expect(find.text('记录'), findsOneWidget);
    expect(find.text('拍照记'), findsOneWidget);
    expect(find.text('语音记'), findsOneWidget);
    expect(find.text('常吃'), findsOneWidget);
    expect(find.text('有 1 条待同步，点此重试'), findsNothing);

    // 双语搜索（中文）。
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('白米饭'), findsOneWidget);

    // 选中食物 → 阶段 E 食物详情弹层打开；份量留空必填（不再默认 100g 预览）。
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // 弹层入场动画
    expect(find.text('确认记录'), findsOneWidget);
    expect(find.text('热量 116 千卡'), findsNothing);

    // 空份量：确认按钮禁用 + 行内「请输入 0.1–5000 克之间的份量」引导（替代旧的
    // 「点了才弹错误吐司」截停链；弹层留在原地不丢上下文）。
    FilledButton confirmBtn() =>
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认记录'));
    expect(confirmBtn().onPressed, isNull);
    expect(find.text('请输入 0.1–5000 克之间的份量'), findsOneWidget);
    await tester.tap(find.text('确认记录'), warnIfMissed: false);
    await tester.pump();
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);

    // 份量修改 → 营养实时重算 + 按钮转为可用（US-3.1）。
    await tester.enterText(find.byType(TextField).last, '200');
    await tester.pump();
    expect(find.text('热量 232 千卡'), findsOneWidget);
    expect(confirmBtn().onPressed, isNotNull);

    // 确认 → 乐观更新：「已记录·撤销」吐司 + 待同步角标。
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录'), findsOneWidget);
    expect(find.text('撤销'), findsOneWidget);
    expect(find.text('有 1 条待同步，点此重试'), findsNothing);
    // v1.13.14 走查④：「待校准」历史标注已移除（本地聚合即权威口径）。
    expect(find.text('今日已记 1 笔 · 今日约 232 千卡'), findsOneWidget);
    expect(find.text('待校准'), findsNothing);

    expect(
      tester.getTopLeft(find.byKey(const ValueKey('record-search'))).dy,
      originalSearchY,
    );
    // 撤销 → 记录撤回，角标消失（等吐司入场动画结束再点，否则命中失败）。
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('撤销'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('已撤销 · '), findsOneWidget);
    expect(find.text('有 1 条待同步，点此重试'), findsNothing);
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);

    // 收尾：隐藏吐司 + 失焦输入框（不卸载页面，见 settleUi 注释）。
    await settleUi(tester);
  });

  testWidgets('状态机闭环：确认后搜索清空 → 今日记录可见 → 可连记下一笔', (tester) async {
    await pumpPage(tester);

    // 第一笔：搜索 → 弹层 → 份量 → 确认。
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '200');
    await tester.pump();
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录'), findsOneWidget);

    expect(
      tester
          .widget<TextField>(find.byType(TextField).first)
          .focusNode!
          .hasFocus,
      isFalse,
    );
    expect(tester.testTextInput.isVisible, isFalse);
    // 确认后回到可连记状态：搜索框已清空（重搜即可）、结果卡关闭、
    // 空查询下展示「今日记录」分组列表（薄荷式反馈：刚记的就在列表里）。
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '',
    );
    expect(find.text('今日记录'), findsOneWidget);
    expect(find.text('白米饭'), findsOneWidget);

    // 连记第二笔：换食物重搜 → 弹层确认 → 入账叠加（薄荷「回列表继续加」）。
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '50');
    await tester.pump();
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('今日已记 2 笔 · 今日约 304 千卡'), findsOneWidget);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('连续录入：已有记录后键盘切换保留输入连接 $platform', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      remote.mode = FakeRemoteMode.offline;
      final food = (await db.select(db.foods).get()).first;
      await repository.addEntry(
        RecordDraft(
          foodId: food.id,
          amountG: 100,
          mealUtc: DateTime.now().toUtc(),
          source: EntrySource.manual,
        ),
      );
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      final input = find.byType(TextField).first;
      await tester.tap(input);
      await tester.pump();
      final original = tester.state<EditableTextState>(
        find.byType(EditableText).first,
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.state<EditableTextState>(find.byType(EditableText).first),
        same(original),
      );
      expect(original.widget.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'ji',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('record-keyboard-sync')).hitTestable(),
        findsOneWidget,
      );
      // The pending banner disappears after synchronization while IME composition
      // is still active. Neither it nor keyboard resizing may replace the editor.
      remote.mode = FakeRemoteMode.success;
      await repository.retryPending();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester.state<EditableTextState>(find.byType(EditableText).first),
        same(original),
      );
      expect(
        original.widget.controller.value.composing,
        const TextRange(start: 0, end: 2),
      );
      tester.testTextInput.enterText('鸡蛋');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.widgetWithText(ListTile, '鸡蛋'), findsOneWidget);
      FocusManager.instance.primaryFocus?.unfocus();
      tester.view.viewInsets = const FakeViewPadding();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(input);
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.state<EditableTextState>(find.byType(EditableText).first),
        same(original),
      );
      tester.testTextInput.enterText('米饭');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.widgetWithText(ListTile, '白米饭'), findsOneWidget);
      await settleUi(tester);
    });
  }

  testWidgets('连续录入：首单异步收尾不关闭第二次搜索键盘', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '100');
    await tester.pump();

    await tester.tap(find.text('确认记录'));
    final searchField = tester.widget<TextField>(find.byType(TextField).first);
    searchField.focusNode!.requestFocus();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('已记录'), findsOneWidget);
    expect(searchField.focusNode!.hasFocus, isTrue);
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.widgetWithText(ListTile, '鸡蛋'), findsOneWidget);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('单条记餐失败保留草稿并给出重试提示', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '125');
    await tester.pump();
    await db.foodDao.deleteById('f-rice');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('未能保存，输入已保留，请重试。'),
      ),
      findsOneWidget,
      reason: '保存失败必须有可见反馈，不能只藏在卡片滚动区底部',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      '125',
    );
    await seedFoods(db);
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未能保存，输入已保留，请重试。'), findsNothing);
    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(1));
    expect(entries.single.amountG, 125);
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('连续录入：首单失败仍提示，保留第二草稿与输入连接', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '100');
    await tester.pump();

    final dao = db.foodDao as _DelayedRecordFoodDao;
    final gate = Completer<void>();
    dao.nextRead = gate;
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '50');
    await tester.pump();
    // 第二笔确认冻结 50 克，编辑中的 75 克属于后续草稿。
    await tester.tap(find.text('确认记录').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byType(TextField).last);
    await tester.pump();
    final original = tester.state<EditableTextState>(
      find.byType(EditableText).last,
    );
    const editing = TextEditingValue(
      text: '75',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    tester.testTextInput.updateEditingValue(editing);
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    expect(container.read(recordSelectedFoodProvider)?.id, 'f-egg');
    expect(original.widget.focusNode.hasFocus, isTrue);

    gate.completeError(StateError('injected food read failure'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(tester.takeException(), isNull);
    expect(find.text('上一条记录未能保存，请重新记录。'), findsOneWidget);
    expect(find.text('未能保存，输入已保留，请重试。'), findsNothing);
    expect(container.read(recordSelectedFoodProvider)?.id, 'f-egg');
    expect(container.read(recordAmountTextProvider), '75');
    expect(container.read(recordSearchQueryProvider), '鸡蛋');
    expect(
      tester.state<EditableTextState>(find.byType(EditableText).last),
      same(original),
    );
    expect(original.widget.focusNode.hasFocus, isTrue);
    expect(original.widget.controller.value, editing);
    expect(tester.testTextInput.isVisible, isTrue);
    final saved = await repository.entriesForDate(DateTime.now().toUtc());
    expect(saved.single.foodId, 'f-egg');
    expect(saved.single.amountG, 50);
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('短横屏键盘下搜索和首条结果同时可见', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(740, 360);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    final field = find.byType(EditableText).first;
    await tester.tap(field);
    await tester.pump();
    final original = tester.state<EditableTextState>(field);
    tester.view.viewInsets = const FakeViewPadding(bottom: 215);
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('米饭');
    await tester.pumpAndSettle();
    expect(tester.state<EditableTextState>(field), same(original));
    final result = find.text('白米饭');
    expect(result.hitTestable(), findsOneWidget);
    expect(tester.getRect(result).top, lessThan(145));
    expect(tester.getRect(field).bottom, lessThan(145));
    await settleUi(tester);
  });

  testWidgets('平板份量框下方显示食物，折到外屏让出餐次和确认空间', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('portion-editor'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    final input = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    final original = tester.state<EditableTextState>(input);
    tester.testTextInput.enterText('12');
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('白米饭').last).top,
      greaterThanOrEqualTo(tester.getRect(field).bottom),
    );
    tester.view.physicalSize = const Size(360, 520);
    await tester.pumpAndSettle();
    expect(find.text('拍照记'), findsNothing);
    // ChoiceChip handles taps even when its selected label ignores pointers.
    // Exercise every actual control regardless of the runner's local hour.
    for (final label in ['早餐', '午餐', '晚餐', '加餐', '早餐']) {
      final chip = find.widgetWithText(ChoiceChip, label);
      expect(chip.hitTestable(), findsOneWidget);
      await tester.tapAt(tester.getCenter(find.text(label)));
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
    }
    tester.view.viewInsets = const FakeViewPadding(bottom: 210);
    await tester.pumpAndSettle();
    expect(tester.state<EditableTextState>(input), same(original));
    expect(original.widget.focusNode.hasFocus, isTrue);
    tester.testTextInput.enterText('125');
    await tester.pumpAndSettle();
    expect(original.widget.controller.text, '125');
    expect(input.hitTestable(), findsOneWidget);
    expect(find.text('确认记录').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.text('确认记录')).bottom, lessThanOrEqualTo(310));
    await settleUi(tester);
  });

  testWidgets('份量编辑从宽屏切换至横屏，输入和确认无需滚动且保留连接', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    container.read(recordSelectedFoodProvider.notifier).state = await db.foodDao
        .getById('f-rice');
    await tester.pumpAndSettle();
    final input = find.byType(EditableText).last;
    await tester.tap(input);
    await tester.pump();
    final original = tester.state<EditableTextState>(input);
    tester.testTextInput.enterText('120');
    tester.view.physicalSize = const Size(650, 360);
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.pumpAndSettle();
    expect(tester.state<EditableTextState>(input), same(original));
    expect(original.widget.focusNode.hasFocus, isTrue);
    expect(original.widget.controller.text, '120');
    tester.testTextInput.enterText('1.');
    await tester.pumpAndSettle();
    expect(find.text('请补全小数').hitTestable(), findsOneWidget);

    tester.testTextInput.enterText('5001');
    await tester.pumpAndSettle();
    expect(find.text('请输入 0.1–5000 克').hitTestable(), findsOneWidget);
    tester.testTextInput.enterText('120');
    await tester.pumpAndSettle();
    final button = find.widgetWithText(FilledButton, '确认记录');
    for (final (w, h, k) in [
      (650, 360, 200),
      (844, 390, 240),
      (720, 360, 220),
      (740, 360, 230),
    ]) {
      tester.view.physicalSize = Size(w.toDouble(), h.toDouble());
      tester.view.viewInsets = FakeViewPadding(bottom: k.toDouble());
      await tester.pumpAndSettle();
      expect(tester.state<EditableTextState>(input), same(original));
      expect(original.widget.focusNode.hasFocus, isTrue);
      for (final target in [button, input]) {
        expect(tester.getRect(target).bottom, lessThanOrEqualTo(h - k));
        expect(tester.getRect(target).top, greaterThanOrEqualTo(0));
        expect(target.hitTestable(), findsOneWidget);
      }
    }
    expect(tester.takeException(), isNull);
    await settleUi(tester);
  });

  testWidgets('连续录入：首单成功保留同一份量框的新输入与 composing', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await pumpPage(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    // 常吃/识别入口的主页面草稿：提交期间仍可在原份量框继续输入。
    container.read(recordSelectedFoodProvider.notifier).state = await db.foodDao
        .getById('f-rice');
    container.read(recordAmountTextProvider.notifier).state = '100';
    await tester.pump();
    await tester.tap(find.byType(TextField).last);
    await tester.pump();
    final original = tester.state<EditableTextState>(
      find.byType(EditableText).last,
    );
    final dao = db.foodDao as _DelayedRecordFoodDao;
    final gate = Completer<void>();
    dao.nextRead = gate;
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(original.widget.focusNode.hasFocus, isTrue);
    const editing = TextEditingValue(
      text: '150',
      selection: TextSelection.collapsed(offset: 3),
      composing: TextRange(start: 0, end: 3),
    );
    tester.testTextInput.updateEditingValue(editing);
    await tester.pump();
    expect(container.read(recordAmountTextProvider), '150');

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries, hasLength(1));
    expect(entries.single.amountG, 100);
    expect(find.text('已记录'), findsOneWidget);
    expect(container.read(recordSelectedFoodProvider)?.id, 'f-rice');
    expect(container.read(recordAmountTextProvider), '150');
    expect(
      tester.state<EditableTextState>(find.byType(EditableText).last),
      same(original),
    );
    expect(original.widget.focusNode.hasFocus, isTrue);
    expect(original.widget.controller.value, editing);
    expect(tester.testTextInput.isVisible, isTrue);
    await settleUi(tester);
  });

  testWidgets('连续录入：首单返回不得清空已输入的第二查询', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, '100');
    await tester.pump();

    final dao = db.foodDao as _DelayedRecordFoodDao;
    final gate = Completer<void>();
    dao.nextRead = gate;
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录'), findsNothing);
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    final searchField = tester.widget<TextField>(find.byType(TextField).first);
    expect(searchField.controller!.text, '鸡蛋');
    expect(container.read(recordSearchQueryProvider), '鸡蛋');
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('已记录'), findsOneWidget);
    expect(searchField.controller!.text, '鸡蛋');
    expect(searchField.focusNode!.hasFocus, isTrue);
    expect(container.read(recordSearchQueryProvider), '鸡蛋');
    expect(find.widgetWithText(ListTile, '鸡蛋'), findsOneWidget);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  for (final sameFood in [false, true]) {
    testWidgets('连续确认自动保存两笔并独立撤销 sameFood=$sameFood', (tester) async {
      await pumpPage(tester);
      await tester.enterText(find.byType(TextField).first, '米饭');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('白米饭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).last, '100');
      await tester.pump();

      final dao = db.foodDao as _DelayedRecordFoodDao;
      final gate = Completer<void>();
      dao.nextRead = gate;
      await tester.tap(find.text('确认记录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('已记录'), findsNothing);
      await tester.enterText(
        find.byType(TextField).first,
        sameFood ? '米饭' : '鸡蛋',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.widgetWithText(ListTile, sameFood ? '白米饭' : '鸡蛋'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(
        find.byType(TextField).last,
        sameFood ? '100' : '50',
      );
      await tester.pump();
      await tester.tap(find.text('确认记录').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '记录中…'))
            .onPressed,
        isNull,
      );
      await tester.pump();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(RecordPage)),
      );
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final entries = await repository.entriesForDate(DateTime.now().toUtc());
      expect(entries, hasLength(2));
      expect(
        entries.map((e) => e.amountG),
        unorderedEquals([100, sameFood ? 100 : 50]),
      );
      expect(container.read(recordSelectedFoodProvider), isNull);
      expect(find.text('撤销'), findsNothing);
      await tester.tap(find.text('最近记录(2)'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(sameFood ? '#2' : '#1'));
      await tester.pumpAndSettle();
      expect(
        (await repository.entriesForDate(DateTime.now().toUtc())).single.foodId,
        sameFood ? 'f-rice' : 'f-egg',
      );
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
      await settleUi(tester);
    });
  }
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('再记在数据库返回前交接焦点，首字和组合输入不被收尾覆盖 $platform', (tester) async {
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await tester.tap(find.widgetWithText(ListTile, '白米饭'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField).last);
      await tester.pump();
      tester.testTextInput.enterText('1.5');
      await tester.pumpAndSettle();
      final gate = Completer<void>();
      (db.foodDao as _DelayedRecordFoodDao).nextRead = gate;
      await tester.tap(find.byTooltip('记录并继续添加'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final search = tester.state<EditableTextState>(
        find.byType(EditableText).first,
      );
      expect(search.widget.focusNode.hasFocus, isTrue);
      expect(search.widget.controller.text, isEmpty);
      expect(find.text('已记录'), findsNothing);
      const first = TextEditingValue(
        text: 'm',
        selection: TextSelection.collapsed(offset: 1),
        composing: TextRange(start: 0, end: 1),
      );
      tester.testTextInput.updateEditingValue(first);
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(search.widget.controller.value, first);
      expect(search.widget.focusNode.hasFocus, isTrue);
      tester.testTextInput.enterText('milk');
      await tester.pumpAndSettle();
      expect(search.widget.controller.text, 'milk');
      await tester.pump(const Duration(seconds: 11));
      await tester.pumpAndSettle();
      expect(search.widget.controller.text, 'milk');
      await settleUi(tester);
    });
  }
  testWidgets('再记失败恢复原查询和份量，不显示成功', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '12.5');
    await tester.pumpAndSettle();
    await db.foodDao.deleteById('f-rice');
    await tester.tap(find.byTooltip('记录并继续添加'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '米饭',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      '12.5',
    );
    expect(find.text('已记录'), findsNothing);
    await settleUi(tester);
  });
  Future<void> saveRice(
    WidgetTester tester, {
    bool again = false,
    String meal = '早餐',
    bool waitForSave = true,
  }) async {
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '12.5');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ChoiceChip, meal));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, meal));
    await tester.pumpAndSettle();
    await tester.tap(again ? find.byTooltip('记录并继续添加') : find.text('确认记录'));
    if (!waitForSave) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return;
    }
    await tester.pumpAndSettle();
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('继续添加第二笔自动聚焦数字输入且不重置餐次 $platform', (tester) async {
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await saveRice(tester, again: true);
      tester.testTextInput.enterText('米饭');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '白米饭'));
      await tester.pumpAndSettle();
      final edit = tester.state<EditableTextState>(
        find.byType(EditableText).last,
      );
      expect(edit.widget.focusNode.hasPrimaryFocus, isTrue);
      tester.testTextInput.enterText('3.5');
      await tester.pumpAndSettle();
      expect(edit.widget.controller.text, '3.5');
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '早餐'))
            .selected,
        isTrue,
      );
      Navigator.of(edit.context).pop();
      await tester.pump(const Duration(seconds: 11));
      await tester.pumpAndSettle();
      await settleUi(tester);
    });
  }
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('切换账号清除草稿和搜索并隔离旧保存 $platform', (tester) async {
      final session = StateProvider((ref) => repository);
      final next = RecordRepository(
        db: db,
        remote: remote,
        location: repository.location,
        userId: 'second',
      );
      addTearDown(next.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await pumpPage(
        tester,
        session: session,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      final c = ProviderScope.containerOf(
        tester.element(find.byType(RecordPage)),
      );
      final gate = Completer<void>();
      (db.foodDao as _DelayedRecordFoodDao).nextRead = gate;
      await saveRice(tester, again: true, waitForSave: false);
      await tester.enterText(find.byType(TextField).first, '鸡蛋');
      await tester.pump();
      c.read(session.notifier).state = next;
      await tester.pumpAndSettle();
      expect(c.read(recordSelectedFoodProvider), isNull);
      expect(c.read(recordSearchQueryProvider), isEmpty);
      expect(c.read(recordMealTypeProvider), isNull);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        isEmpty,
      );
      await saveRice(tester, meal: '午餐');
      expect(
        (await next.entriesForDate(DateTime.now().toUtc())).single.mealType,
        MealType.lunch,
      );
      gate.completeError(StateError('first session failed'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未能保存'), findsNothing);
      expect(find.text('撤销'), findsOneWidget);
      await tester.pump(const Duration(seconds: 11));
      await settleUi(tester);
    });

    testWidgets('横屏按住最近记录跨过首笔到期，松手不能撤销剩余记录 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await saveRice(tester);
      await tester.pump(const Duration(seconds: 3));
      await saveRice(tester, meal: '晚餐');
      tester.view.physicalSize = const Size(844, 390);
      await tester.pumpAndSettle();
      final button = find.textContaining('最近记录').hitTestable();
      final press = await tester.startGesture(tester.getCenter(button));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('撤销'), findsOneWidget);
      await press.up();
      await tester.pumpAndSettle();
      expect(
        await repository.entriesForDate(DateTime.now().toUtc()),
        hasLength(2),
      );
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(
        (await repository.entriesForDate(
          DateTime.now().toUtc(),
        )).single.mealType,
        MealType.breakfast,
      );
      expect(find.textContaining('晚餐 · 白米饭 · 12.5 克'), findsOneWidget);
      await settleUi(tester);
    });

    testWidgets('键盘搜索时按住多笔入口过期，保留搜索与全部记录 $platform', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await saveRice(tester);
      await tester.pump(const Duration(seconds: 1));
      await saveRice(tester, meal: '晚餐', again: true);
      tester.view.physicalSize = const Size(844, 390);
      tester.view.viewInsets = const FakeViewPadding(bottom: 250);
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('鸡蛋');
      await tester.pumpAndSettle();
      final editor = tester.state<EditableTextState>(
        find.byType(EditableText).first,
      );
      final press = await tester.startGesture(
        tester.getCenter(find.byTooltip('最近记录(2)').hitTestable()),
      );
      // Platform transitions consume different amounts of the first window.
      for (
        var tick = 0;
        tick < 100 && find.byTooltip('最近记录(2)').evaluate().isNotEmpty;
        tick++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byTooltip('撤销'), findsOneWidget);
      await press.up();
      await tester.pumpAndSettle();
      expect(
        await repository.entriesForDate(DateTime.now().toUtc()),
        hasLength(2),
      );
      expect(editor.widget.controller.text, '鸡蛋');
      expect(editor.widget.focusNode.hasFocus, isTrue);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await settleUi(tester);
    });

    testWidgets('同份量撤销可区分餐次并逐笔过期，最后一笔自动关闭 $platform', (tester) async {
      await pumpPage(
        tester,
        theme: AppTheme.light().copyWith(platform: platform),
      );
      await saveRice(tester);
      await tester.pump(const Duration(seconds: 3));
      await saveRice(tester, meal: '晚餐');
      await tester.tap(find.text('最近记录(2)'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, '白米饭 · 12.5 克'), findsNWidgets(2));
      expect(find.textContaining(RegExp(r'剩 [0-9]+ 秒')), findsNWidgets(2));
      expect(find.textContaining(RegExp('早餐 · .*#1')), findsOneWidget);
      expect(find.textContaining(RegExp('晚餐 · .*#2')), findsOneWidget);
      final held = await tester.startGesture(
        tester.getCenter(find.textContaining('#1')),
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await held.up();

      await tester.pumpAndSettle();
      expect(find.textContaining('#1'), findsNothing);
      expect(find.textContaining('#2'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('最近记录'), findsNothing);
      expect(find.text('撤销'), findsNothing);
      expect(find.byType(RecordPage), findsOneWidget);
      expect(
        await repository.entriesForDate(DateTime.now().toUtc()),
        hasLength(2),
      );
      await settleUi(tester);
    });
  }

  for (final modal in ['detail', 'history', 'delete', 'edit']) {
    testWidgets('切换仓储后关闭旧弹层并允许重新录入 $modal', (tester) async {
      remote.mode = FakeRemoteMode.offline;
      final session = StateProvider((ref) => repository);
      final next = RecordRepository(
        db: db,
        remote: remote,
        location: repository.location,
        userId: 'second',
      );
      addTearDown(next.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await pumpPage(tester, session: session);
      final c = ProviderScope.containerOf(
        tester.element(find.byType(RecordPage)),
      );
      await saveRice(tester);
      switch (modal) {
        case 'detail':
          await tester.enterText(find.byType(TextField).first, '鸡蛋');
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
        case 'history':
          await saveRice(tester, meal: '晚餐');
          await tester.tap(find.text('最近记录(2)'));
        case 'delete':
          await tester.tap(find.byIcon(Icons.delete_outline_rounded).first);
        case 'edit':
          await tester.tap(find.byIcon(Icons.edit_rounded).first);
      }
      await tester.pumpAndSettle();
      final popup = modal == 'delete'
          ? find.byType(AlertDialog)
          : find.byType(BottomSheet);
      expect(popup, findsOneWidget);
      c.read(session.notifier).state = next;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(popup, findsNothing);
      expect(c.read(activeFoodPreviewProvider), isNull);
      expect(find.text('撤销'), findsNothing);
      await saveRice(tester, meal: '午餐');
      expect(
        (await next.entriesForDate(DateTime.now().toUtc())).single.mealType,
        MealType.lunch,
      );
      await settleUi(tester);
    });
  }

  testWidgets('撤销事务失败后重试不重复删除，显示实际餐次', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await pumpPage(tester);
    await saveRice(tester);
    final gate = Completer<void>();
    (db.foodDao as _DelayedRecordFoodDao).nextRead = gate;
    await tester.tap(find.text('撤销'));
    await tester.pump();
    await tester.tap(find.text('撤销'));
    await tester.pump();
    expect(
      await repository.entriesForDate(DateTime.now().toUtc()),
      hasLength(1),
    );
    gate.completeError(StateError('rollback'));
    await tester.pumpAndSettle();
    expect(find.textContaining('撤销失败'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已撤销 · 早餐 · 白米饭 · 12.5 克'), findsOneWidget);
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    await settleUi(tester);
  });

  testWidgets('离线再记恢复后遭拒绝立即清理撤销与沿用餐次', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await pumpPage(tester);
    await saveRice(tester, again: true);
    final row = (await repository.entriesForDate(
      DateTime.now().toUtc(),
    )).single;
    remote.mode = FakeRemoteMode.reject;
    await repository.retryPending();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(repository.undoRemaining(row.localId), Duration.zero);
    expect(find.text('撤销'), findsNothing);
    expect(find.textContaining('未能通过服务器校验'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FoodDetailSheet>(find.byType(FoodDetailSheet)).initialMeal,
      isNull,
    );
    await settleUi(tester);
  });

  testWidgets('删除事务失败保留原记录并明确提示，重试可删除', (tester) async {
    remote.mode = FakeRemoteMode.offline;
    await pumpPage(tester);
    await saveRice(tester);
    final gate = Completer<void>();
    await tester.tap(find.byIcon(Icons.delete_outline_rounded).first);
    await tester.pumpAndSettle();
    (db.foodDao as _DelayedRecordFoodDao).nextRead = gate;
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pump();
    gate.completeError(StateError('delete rollback'));
    await tester.pumpAndSettle();
    expect(find.text('删除失败，请重试'), findsOneWidget);
    expect(
      await repository.entriesForDate(DateTime.now().toUtc()),
      hasLength(1),
    );
    await tester.tap(find.byIcon(Icons.delete_outline_rounded).first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    await settleUi(tester);
  });

  testWidgets('同名同量选择较早一笔撤销，保留晚餐及其撤销窗口', (tester) async {
    await pumpPage(tester);
    await saveRice(tester);
    await saveRice(tester, meal: '晚餐');
    await tester.tap(find.text('最近记录(2)'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('#1'));
    await tester.pumpAndSettle();
    final entries = await repository.entriesForDate(DateTime.now().toUtc());
    expect(entries.single.mealType, MealType.dinner);
    expect(find.text('撤销'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(await repository.entriesForDate(DateTime.now().toUtc()), isEmpty);
    await settleUi(tester);
  });

  for (final reason in ['tab', 'cancel', 'clear']) {
    testWidgets('再记在结束连续录入后恢复智能餐次 $reason', (tester) async {
      final active = ValueNotifier(true);
      addTearDown(active.dispose);
      await pumpPage(tester, active: active);
      await saveRice(tester, again: true);
      if (reason == 'tab') {
        active.value = false;
        await tester.pump();
        active.value = true;
        await tester.pumpAndSettle();
      } else {
        await tester.enterText(find.byType(TextField).first, '鸡蛋');
        await tester.pumpAndSettle();
        if (reason == 'cancel') {
          await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<FoodDetailSheet>(find.byType(FoodDetailSheet))
                .initialMeal,
            MealType.breakfast,
          );
          await tester.binding.handlePopRoute();
        } else {
          await tester.tap(find.byIcon(Icons.close).first);
        }
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byType(TextField).first, '米饭');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '白米饭'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FoodDetailSheet>(find.byType(FoodDetailSheet))
            .initialMeal,
        isNull,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 11));
      await settleUi(tester);
    });
  }

  testWidgets('记录并继续添加自动对焦，沿用餐次且不沿用份量', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await pumpPage(tester);
    await tester.tap(find.widgetWithText(ListTile, '白米饭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '120');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(OutlinedButton, '记录并继续添加').hitTestable(),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('记录并继续添加'));
    await tester.pumpAndSettle();
    expect(
      tester
          .state<EditableTextState>(find.byType(EditableText).first)
          .widget
          .focusNode
          .hasFocus,
      isTrue,
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('鸡蛋');
    await tester.pumpAndSettle();
    final egg = find.widgetWithText(ListTile, '鸡蛋');
    final before = tester.getTopLeft(egg);
    final editor = tester.state<EditableTextState>(
      find.byType(EditableText).first,
    );
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(egg), before);
    expect(find.text('已记录'), findsNothing);
    expect(editor.widget.focusNode.hasFocus, isTrue);
    expect(
      tester.state<EditableTextState>(find.byType(EditableText).first),
      same(editor),
    );
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      isEmpty,
    );
    expect(
      tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '早餐')).selected,
      isTrue,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('宽屏缓存草稿，详情取消不改变原餐次，折叠副区跟随弹层', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 900);
    addTearDown(tester.view.reset);
    await pumpPage(tester, fold: true);
    final c = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    Future<void> choose(String label) async {
      await tester.tap(find.widgetWithText(ListTile, label));
      await tester.pumpAndSettle();
    }

    await choose('白米饭');
    await tester.enterText(find.byType(TextField).last, '125');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pumpAndSettle();
    await choose('鸡蛋');
    expect(c.read(recordMealTypeProvider), isNull);
    await choose('白米饭');
    expect(c.read(recordAmountTextProvider), '125');
    expect(c.read(recordMealTypeProvider), MealType.breakfast);
    await tester.tap(find.byType(TextField).last);
    await tester.pumpAndSettle();
    EditableTextState input() =>
        tester.state<EditableTextState>(find.byType(EditableText).last);
    final rice = input();
    tester.view.displayFeatures = const [
      DisplayFeature(
        bounds: Rect.fromLTWH(500, 0, 0, 900),
        type: DisplayFeatureType.fold,
        state: DisplayFeatureState.postureHalfOpened,
      ),
    ];
    await tester.pumpAndSettle();
    expect(input(), same(rice));
    expect(rice.widget.focusNode.hasFocus, isTrue);
    expect(rice.widget.controller.text, '125');
    await choose('鸡蛋');
    await tester.tap(find.byType(TextField).last);
    await tester.pumpAndSettle();
    final egg = input();
    tester.view.displayFeatures = [];
    await tester.pumpAndSettle();
    expect(input(), same(egg));
    expect(egg.widget.focusNode.hasFocus, isTrue);
    tester.testTextInput.enterText('50');
    await tester.pumpAndSettle();
    expect(c.read(activeFoodPreviewProvider)?.food.id, 'f-egg');
    expect(c.read(activeFoodPreviewProvider)?.amount, '50');
    final lunch = find.descendant(
      of: find.byType(FoodDetailSheet),
      matching: find.widgetWithText(ChoiceChip, '午餐'),
    );
    await tester.ensureVisible(lunch);
    await tester.pumpAndSettle();
    await tester.tap(lunch);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(lunch).selected, isTrue);
    expect(c.read(recordMealTypeProvider), MealType.breakfast);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(c.read(activeFoodPreviewProvider)?.food.id, 'f-rice');
    expect(c.read(activeFoodPreviewProvider)?.amount, '125');
    await tester.tap(find.text('确认记录'));
    await tester.pumpAndSettle();
    expect(
      (await repository.entriesForDate(DateTime.now().toUtc())).single.mealType,
      MealType.breakfast,
    );
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('搜索预填：隐藏记录页不抢焦点，重新激活后才消费', (tester) async {
    final active = ValueNotifier<bool>(false);
    addTearDown(active.dispose);
    await pumpPage(tester, active: active);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    final searchField = tester.widget<TextField>(find.byType(TextField).first);

    container.read(recordSearchPrefillProvider.notifier).state = '米饭';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(searchField.controller!.text, isEmpty);
    expect(searchField.focusNode!.hasFocus, isFalse);
    expect(container.read(recordSearchPrefillProvider), '米饭');

    active.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(searchField.controller!.text, '米饭');
    expect(container.read(recordSearchQueryProvider), '米饭');
    expect(container.read(recordSearchPrefillProvider), isNull);
    expect(searchField.focusNode!.hasFocus, isTrue);
    expect(find.widgetWithText(ListTile, '白米饭'), findsOneWidget);

    await settleUi(tester);
  });

  testWidgets('搜索预填：等待期间的新输入不被隐藏页旧请求覆盖', (tester) async {
    final active = ValueNotifier<bool>(false);
    addTearDown(active.dispose);
    await pumpPage(tester, active: active);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    final searchField = tester.widget<TextField>(find.byType(TextField).first);

    container.read(recordSearchPrefillProvider.notifier).state = '米饭';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(searchField.focusNode!.hasFocus, isFalse);
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();

    active.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(searchField.controller!.text, '鸡蛋');
    expect(container.read(recordSearchQueryProvider), '鸡蛋');
    expect(container.read(recordSearchPrefillProvider), isNull);
    expect(find.widgetWithText(ListTile, '鸡蛋'), findsOneWidget);

    await settleUi(tester);
  });

  testWidgets('拍照入口弹出取图来源选择（拍照/从相册选择）', (tester) async {
    await pumpPage(tester);
    await tester.tap(find.text('拍照记'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('拍照'), findsOneWidget);
    expect(find.text('从相册选择'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('搜索无结果 → 空态提示', (tester) async {
    await pumpPage(tester);
    await tester.enterText(find.byType(TextField).first, '不存在的食物');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 空态三件套（薄荷走查 P2）：图标 + 引导文案 + 自定义食物 CTA。
    expect(find.byIcon(Icons.search_off_rounded), findsOneWidget);
    expect(find.text('没找到？换个关键词试试'), findsOneWidget);
    expect(find.text('找不到？添加自定义食物'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('今日记录列表：搜索框为空且有记录时按餐次分组展示（无餐次按就餐时刻推导）', (tester) async {
    // 归属日种子必须与生产同口径（repo.location；勿用进程时区
    // localDateKey——CI TZ=UTC 与北京跨日分叉，v1.14.x CI 二连红根因）。
    final today = repository.localDateKeyOf(DateTime.now());
    final nowIso = DateTime.now().toUtc().toIso8601String();
    // 本地 12:00（午餐时段）的 UTC ISO——无餐次记录按就餐时刻推导落午餐
    //（跨端下行记录无本地 mealType，v1.15.x 走查修复）。
    final lunchIso = DateTime.now()
        .copyWith(hour: 12, minute: 0)
        .toUtc()
        .toIso8601String();
    Future<void> seedEntry(
      String id,
      String foodId,
      MealType? mealType, {
      String? datetimeUtc,
    }) {
      return db.foodEntryDao.insertEntry(
        FoodEntriesCompanion(
          localId: Value(id),
          userId: const Value('anonymous'),
          clientRequestId: Value('req-$id'),
          syncStatus: const Value(SyncStatus.synced),
          datetimeUtc: Value(datetimeUtc ?? nowIso),
          localDate: Value(today),
          foodId: Value(foodId),
          amountG: const Value(100),
          kcal: const Value(116),
          proteinG: const Value(2.6),
          carbG: const Value(25.9),
          fatG: const Value(0.3),
          source: const Value(EntrySource.manual),
          mealType: Value(mealType),
          createdAtUtc: Value(nowIso),
          updatedAtUtc: Value(nowIso),
        ),
      );
    }

    await seedEntry('e1', 'f-rice', MealType.breakfast);
    await seedEntry('e2', 'f-egg', MealType.snack);
    await seedEntry('e3', 'f-chicken', null, datetimeUtc: lunchIso);
    await pumpPage(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('今日记录'), findsOneWidget);
    expect(find.text('早餐'), findsOneWidget);
    expect(find.text('加餐'), findsOneWidget);
    expect(find.text('白米饭'), findsOneWidget);
    expect(find.text('鸡蛋'), findsOneWidget);
    expect(find.text('鸡胸肉'), findsOneWidget);
    // 无餐次的 e3 按就餐时刻（本地 12 点）推导落午餐组，不再归「其他」。
    expect(find.text('午餐'), findsOneWidget);
    expect(find.text('其他'), findsNothing);
    // 晚餐组无记录 → 不渲染组标题。
    expect(find.text('晚餐'), findsNothing);

    // 输入搜索词 → 分组列表让位给搜索空态。
    await tester.enterText(find.byType(TextField).first, '不存在的食物');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('没找到？换个关键词试试'), findsOneWidget);
    await settleUi(tester);
  });

  testWidgets('薄荷走查 P2：拍照记入口主色描边高亮，其余三格原样', (tester) async {
    await pumpPage(tester);

    final colors = AppTheme.light().extension<AppColors>()!;

    Container cardOf(String label) {
      final inkWell = find.ancestor(
        of: find.text(label),
        matching: find.byType(InkWell),
      );
      return tester.widget<Container>(
        find.descendant(of: inkWell.first, matching: find.byType(Container)),
      );
    }

    // 拍照记：浅主色底 + 主色描边。
    final photoCard = cardOf('拍照记');
    final photoDecoration = photoCard.decoration! as BoxDecoration;
    expect(photoDecoration.border, isNotNull);
    expect((photoDecoration.border! as Border).top.color, colors.brandPrimary);

    // 其余三格：玻璃受光描边（v1.17.0 液态玻璃升级——「原样无描边」口径
    // 作废，非高亮卡统一 1px 受光边）。
    for (final label in <String>['语音记', '常吃', '扫码记']) {
      final decoration = cardOf(label).decoration! as BoxDecoration;
      expect(decoration.border, isNotNull);
      expect(
        (decoration.border! as Border).top.color,
        AppGlass.highlight(colors),
      );
    }
    await settleUi(tester);
  });

  testWidgets('搜索框清空键：输入非空出现，点击清空并复位搜索词（走查 B-4）', (tester) async {
    await pumpPage(tester);

    // 初始无清空键。
    expect(find.byTooltip('清空搜索'), findsNothing);

    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip('清空搜索'), findsOneWidget);
    expect(find.text('白米饭'), findsOneWidget);

    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip('清空搜索'), findsNothing);
    final TextField searchField = tester.widget(find.byType(TextField).first);
    expect(searchField.controller!.text, isEmpty);

    await settleUi(tester);
  });

  testWidgets('键盘顶起：空态可滚不溢出，今日汇总行让位（走查 Y1）', (tester) async {
    tester.view.physicalSize = const Size(800, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpPage(tester);

    // 记一笔让「今日已记」汇总行出现。
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // 详情弹层入场动画
    await tester.enterText(find.byType(TextField).last, '100');
    await tester.pump();
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('今日已记 1 笔'), findsOneWidget);

    // 搜索无结果（先输入再抬键盘：先设 viewInsets 会让
    // enterText 的输入连接挂不上、静默丢输入）。
    await tester.enterText(find.byType(TextField).first, '不存在的食物');
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    // 键盘顶起 600px（修复前：空态 + 汇总行 + 键盘 → BOTTOM OVERFLOWED 38px）。
    tester.view.viewInsets = FakeViewPadding(bottom: 600);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    expect(find.text('没找到？换个关键词试试'), findsOneWidget);
    expect(find.textContaining('今日已记'), findsNothing); // 汇总行让位
    expect(tester.takeException(), isNull); // 无溢出异常

    tester.view.resetViewInsets();
    // 冲刷 10s 撤销窗上行 Timer（D-11），避免测试结束挂起 Timer。
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });
  testWidgets('连续入账：确认成功后重启记录流程，第二单埋点不丢', (tester) async {
    final client = _RecordingClient();
    final analytics = AnalyticsService(
      consentStore: InMemoryConsentStore(analyticsGranted: true),
      queueStore: InMemoryEventQueueStore(),
      context: AnalyticsContext(
        deviceIdentityStore: InMemoryDeviceIdentityStore(),
      ),
      clients: <AnalyticsClient>[client],
    );
    await pumpPage(tester, analytics: analytics);

    // 第一单：搜索 → 详情弹层 → 份量 → 确认。
    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // 详情弹层入场动画
    await tester.enterText(find.byType(TextField).last, '100');
    await tester.pump();
    await tester.ensureVisible(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '早餐'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录'), findsOneWidget);

    // 第二单：同样链路再记一笔（修复前第二单起无任何流程埋点）。
    await tester.enterText(find.byType(TextField).first, '鸡蛋');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.widgetWithText(ListTile, '鸡蛋'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300)); // 详情弹层入场动画
    await tester.enterText(find.byType(TextField).last, '50');
    await tester.pump();
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await analytics.flush();

    // 进入页面 1 次 + 两单确认各重启 1 次 = 3 次 flow_start。
    final starts = client.sent
        .where((e) => e.name == 'record_flow_start')
        .toList();
    expect(starts, hasLength(3));
    // 两单各有 record_flow_success，且 flow_id 不同（一单一流程）。
    final successes = client.sent
        .where((e) => e.name == 'record_flow_success')
        .toList();
    expect(successes, hasLength(2));
    expect(successes.first.properties['meal_period'], 'breakfast');
    final firstFlowId = successes[0].properties['flow_id'];
    final secondFlowId = successes[1].properties['flow_id'];
    expect(secondFlowId, isNot(firstFlowId));
    // 两单的 flow_id 分别对应该单进行时的流程（首单=进入页开启，
    // 第二单=首单确认后重启；starts[2] 是第二单确认后再重启、页面退出时
    // 才 abandon 的流程）。
    expect(firstFlowId, starts[0].properties['flow_id']);
    expect(secondFlowId, starts[1].properties['flow_id']);
    // 步数按单重置：选中食物 + 确认 = 2 步（不累积上一单）。
    expect(successes[1].properties['step_count'], 2);

    // 冲刷 10s 撤销窗上行 Timer（D-11），避免测试结束挂起 Timer。
    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('暗色模式冒烟：搜索/结果卡/弹层渲染无异常（Token 全覆盖）', (tester) async {
    // 上架终审：暗色 Token 下主流程页面不崩（无硬编码底色/文字冲突）。
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          healthAllowedProvider.overrideWithValue(true),
          recordRepositoryProvider.overrideWithValue(repository),
          aiEngineAvailabilityFnProvider.overrideWithValue(
            () async => AiEngineAvailability.ondeviceReady,
          ),
          waterLogRepositoryProvider.overrideWithValue(
            WaterLogRepository(db: db),
          ),
          nutritionGoalProvider.overrideWithValue(
            const NutritionGoal(
              bmr: null,
              tdee: null,
              targetKcal: 2000,
              proteinG: 125,
              carbG: 225,
              fatG: 67,
              usedFallback: true,
              configVersion: '1.0.0',
            ),
          ),
        ],
        child: TranslationProvider(
          child: MaterialApp(theme: AppTheme.dark(), home: const RecordPage()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.enterText(find.byType(TextField).first, '米饭');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('白米饭'), findsOneWidget);
    await tester.tap(find.text('白米饭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('确认记录'), findsOneWidget);

    await settleUi(tester);
  });

  testWidgets('今日记录：占位食物行（名称==id）显示「未知食物」而非原始 id', (tester) async {
    // 下行合成占位行（cf_ 前缀自定义食物本机缺行；v1.13.18 走查「记录页
    // 显示 cf_223767c7」）。
    await db.foodDao.upsertAll(<FoodsCompanion>[
      FoodsCompanion.insert(
        id: 'cf_223767c7',
        nameZh: 'cf_223767c7',
        nameEn: 'cf_223767c7',
        kcalPer100g: 250,
        proteinPer100g: 10,
        carbPer100g: 5,
        fatPer100g: 20,
      ),
    ]);
    await repository.addEntry(
      RecordDraft(
        foodId: 'cf_223767c7',
        amountG: 150,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
      ),
    );

    await pumpPage(tester);

    expect(find.text('今日记录'), findsOneWidget);
    expect(find.text('未知食物'), findsOneWidget);
    expect(find.text('cf_223767c7'), findsNothing);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('徽标在 360 暗色大字体下高对比，记录动作触控与关闭语义正确', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await db.foodDao.upsertAll(<FoodsCompanion>[
      FoodsCompanion.insert(
        id: 'cf-ui',
        nameZh: '审核食物',
        nameEn: 'Review food',
        kcalPer100g: 80,
        proteinPer100g: 4,
        carbPer100g: 10,
        fatPer100g: 2,
        isCustom: const Value(true),
        contributionStatus: const Value('pending'),
      ),
    ]);
    await repository.addEntry(
      RecordDraft(
        foodId: 'cf-ui',
        amountG: 100,
        mealUtc: DateTime.now().toUtc(),
        source: EntrySource.manual,
        duringFast: true,
      ),
    );
    await pumpPage(tester, theme: AppTheme.dark());

    void expectBadge(String label) {
      final text = tester.widget<Text>(find.text(label));
      expect(text.style!.color, AppColors.dark.textPrimary);
      final container = tester.widget<Container>(
        find
            .ancestor(of: find.text(label), matching: find.byType(Container))
            .first,
      );
      final decoration = container.decoration! as BoxDecoration;
      expect(
        decoration.color,
        AppColors.dark.brandAccent.withValues(alpha: 0.14),
      );
    }

    expectBadge('审核中');
    expectBadge('断食期用餐');
    for (final icon in <IconData>[
      Icons.edit_rounded,
      Icons.delete_outline_rounded,
    ]) {
      final target = find.widgetWithIcon(IconButton, icon);
      final button = tester.widget<IconButton>(target);
      expect(button.constraints!.minWidth, greaterThanOrEqualTo(44));
      expect(button.constraints!.minHeight, greaterThanOrEqualTo(44));
      expect(tester.getSize(target).width, greaterThanOrEqualTo(44));
      expect(tester.getSize(target).height, greaterThanOrEqualTo(44));
    }

    await tester.enterText(find.byType(TextField).first, '审核');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expectBadge('审核中');

    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    container.read(recordSelectedFoodProvider.notifier).state = await db.foodDao
        .getById('cf-ui');
    container.read(recordAmountTextProvider.notifier).state = '100';
    container.read(recordLowConfidenceProvider.notifier).state = true;
    await tester.pump();

    expectBadge('请确认');
    expect(find.byTooltip('取消'), findsOneWidget);
    expect(find.byTooltip('确认记录'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });

  testWidgets('结果卡：小屏（360x640）+ 键盘，确认按钮常驻卡底在屏内可点（不再随内容滚出）', (tester) async {
    await pumpPage(tester);

    // 直接置选中态（绕过详情弹层）：选中白米饭 + 份量 100 → 结果卡出现。
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RecordPage)),
    );
    final food = (await repository.searchFoods('米饭')).first;
    container.read(recordSelectedFoodProvider.notifier).state = food;
    container.read(recordAmountTextProvider.notifier).state = '100';
    await tester.pump();
    expect(find.text('确认记录'), findsOneWidget);

    // 三条件复现：小屏 + 键盘顶起（页面 body 压缩，卡片封顶 90% 内滚，
    // 确认按钮固定于滚动区外常驻卡底）。
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final confirm = find.widgetWithText(FilledButton, '确认记录');
    expect(confirm, findsOneWidget);
    // 明确输入框形态（与详情弹层同一装饰）：「克」单位后缀 + 可见描边。
    final cardField = tester.widget<TextField>(find.byType(TextField).last);
    expect(cardField.decoration!.suffixText, '克');
    expect(
      (cardField.decoration!.enabledBorder! as OutlineInputBorder)
          .borderSide
          .style,
      BorderStyle.solid,
    );
    final rect = tester.getRect(confirm);
    expect(rect.right, lessThanOrEqualTo(360));
    expect(rect.bottom, lessThanOrEqualTo(640));

    // 可点：确认入账成功。
    await tester.tap(confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已记录'), findsOneWidget);

    await tester.pump(const Duration(seconds: 11));
    await settleUi(tester);
  });
}
