import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/network/api_client.dart';
import 'package:eatwise/core/network/api_config.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/legal/application/legal_providers.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/record/data/water_log_repository.dart';
import 'package:eatwise/features/record/presentation/light_record_section.dart';
import 'package:eatwise/features/record/presentation/record_providers.dart';
import 'package:eatwise/features/reports/application/weight_log_store.dart';
import 'package:eatwise/features/reports/data/remote_weight_log_sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/network/fake_http_adapter.dart';

/// M3 轻量记录区 widget 测试（PRD M3 功能点 4）：饮水快捷档位 / 当日累计 /
/// D-11 撤销、体重输入校验 / 同日覆写、中英双语。
void main() {
  late AppDatabase db;
  late WaterLogRepository waterRepo;
  late SharedPreferences prefs;
  late WeightLogStore weightStore;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    prefs = await SharedPreferences.getInstance();
    weightStore = WeightLogStore(prefs);
    db = AppDatabase.memory();
    waterRepo = WaterLogRepository(db: db);
    addTearDown(() async => db.close());
  });

  String todayKey() => localDateKey(DateTime.now());

  test('轻记录餐段埋点复用统一餐次时段', () {
    String at(int hour) => lightRecordMealPeriod(DateTime(2026, 10, 24, hour));

    expect(at(5), 'breakfast');
    expect(at(10), 'lunch');
    expect(at(15), 'dinner');
    expect(at(16), 'dinner');
    expect(at(20), 'dinner');
    expect(at(21), 'snack');
    expect(at(23), 'snack');
  });

  /// 测试收尾：失焦输入框 → 隐藏吐司（取消时长 Timer）→ 卸载并多次 pump
  /// （drift 流退订经 `Timer.run` 清理，须冲刷假时钟区，同 record_page_test）。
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

  final uid = StateProvider((ref) => 'anonymous');
  final granted = StateProvider((ref) => true);
  final fake = FakeHttpAdapter();
  Future<void> pumpSection(
    WidgetTester tester, {
    bool hideInLandscape = false,
  }) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          authUserIdProvider.overrideWith((ref) => ref.watch(uid)),
          healthAllowedProvider.overrideWith((ref) => ref.watch(granted)),
          weightLogSyncProvider.overrideWith(
            (ref) => RemoteWeightLogSync(
              dio: createApiDio(config: ApiConfig())..httpClientAdapter = fake,
            ),
          ),
          waterLogRepositoryProvider.overrideWithValue(waterRepo),
          sharedPreferencesProvider.overrideWithValue(prefs),
        ],
        child: TranslationProvider(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) =>
                    hideInLandscape && MediaQuery.sizeOf(context).height < 560
                    ? const SizedBox.shrink()
                    : const LightRecordSection(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  for (final size in [
    const Size(844, 390),
    const Size(740, 360),
    const Size(568, 320),
  ]) {
    testWidgets('横屏键盘保留输入并能滚动保存 $size', (tester) async {
      await LocaleSettings.setLocale(AppLocale.zhCn);
      await pumpSection(tester);
      await tester.tap(find.text('体重'));
      await tester.pumpAndSettle();
      final field = find.byType(EditableText).first;
      final state = tester.state<EditableTextState>(field);
      tester.testTextInput.enterText('65');
      tester.view.viewInsets = const FakeViewPadding(bottom: 348);
      await tester.pumpAndSettle();
      tester.view.physicalSize = size;
      tester.view.viewInsets = const FakeViewPadding(bottom: 176);
      await tester.pumpAndSettle();
      expect(tester.state<EditableTextState>(field), same(state));
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(tester.getCenter(field).dy, lessThan(size.height - 176));
      expect(
        tester.getTopLeft(find.byType(TextField).first).dy,
        greaterThanOrEqualTo(12),
      );
      tester.testTextInput.enterText('65.5');
      await tester.pumpAndSettle();
      await tester.drag(
        find.byType(SingleChildScrollView).last,
        const Offset(0, -400),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认记录'));
      await tester.pumpAndSettle();
      expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 65.5);
      expect(tester.takeException(), isNull);
      await settleUi(tester);
    });
  }

  testWidgets('已有体重切换斤后直接确认，不更换请求键或提示新增', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    final day = todayKey();
    await weightStore.save(day, 65.5, bodyFatPct: 21);
    final key = weightStore.entryForDay(day)!.clientRequestId;
    await pumpSection(tester);
    await tester.tap(find.text('体重'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('斤'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认记录'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(weightStore.entryForDay(day)!.clientRequestId, key);
    expect(find.byType(SnackBar), findsNothing);
    await settleUi(tester);
  });

  testWidgets('横屏数字键盘可进入体脂率并收键盘', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);
    await tester.tap(find.text('体重'));
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('65');
    tester.view.physicalSize = const Size(844, 390);
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pumpAndSettle();
    expect(find.byTooltip('收起键盘').hitTestable(), findsOneWidget);
    expect(find.text('确认记录').hitTestable(), findsOneWidget);
    expect(
      tester.getBottomRight(find.byType(FilledButton).last).dy,
      lessThanOrEqualTo(150),
    );
    final focus = tester
        .widget<TextField>(find.byType(TextField).first)
        .focusNode!;
    for (final unit in ['jin', 'kg', 'jin']) {
      await tester.tap(find.byKey(ValueKey('weight.unit.$unit')));
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
      expect(find.byType(PopupMenuItem), findsNothing);
    }
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      startsWith('130'),
    );
    await tester.tap(find.byTooltip('下一项'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).focusNode!.hasFocus,
      isTrue,
    );
    tester.testTextInput.enterText('23');
    await tester.tap(find.byTooltip('收起键盘'));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).focusNode!.hasFocus,
      isFalse,
    );
    await tester.ensureVisible(find.text('确认记录'));
    await tester.tap(find.text('确认记录'));
    await tester.pumpAndSettle();
    expect(weightStore.entryForDay(todayKey())?.bodyFatPct, 23);
    await settleUi(tester);
  });

  for (final revoke in [true, false]) {
    testWidgets('核对体重时撤权关闭弹窗或采用云端 revoke=$revoke', (tester) async {
      await LocaleSettings.setLocale(AppLocale.zhCn);
      await pumpSection(tester, hideInLandscape: true);
      final c = ProviderScope.containerOf(
        tester.element(find.byType(LightRecordSection)),
      );
      c.read(uid.notifier).state = 'A';
      await tester.pumpAndSettle();
      final store = c.read(weightLogStoreProvider);
      final day = todayKey();
      await store.save(day, 65, bodyFatPct: 21);
      await store.flagConflict(day, store.entryForDay(day)!.clientRequestId);
      fake.stub(
        '/weight-logs',
        StubResponse.json(
          200,
          StubResponse.envelope({
            'logs': [
              {
                'date': day,
                'id': 'w',
                'clientRequestId': 'remote',
                'version': 2,
                'weightKg': 71,
                'updatedAt': '2026-10-22T00:00:00Z',
              },
            ],
          }),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('核对体重'));
      await tester.pumpAndSettle();
      expect(find.textContaining('71.0'), findsOneWidget);
      expect(find.textContaining('体脂率  21.0%'), findsOneWidget);
      expect(find.textContaining('体脂率  未记录'), findsOneWidget);
      expect(find.textContaining('会清除原体脂率'), findsOneWidget);
      tester.view.physicalSize = const Size(568, 320);
      await tester.pumpAndSettle();
      expect(find.byType(LightRecordSection), findsNothing);
      expect(find.byType(AlertDialog), findsOneWidget);
      if (revoke) {
        c.read(granted.notifier).state = false;
      } else {
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('采用云端记录'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('采用云端记录'));
      }
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(store.entryForDay(day)!.kg, revoke ? 65 : 71);
      expect(store.entryForDay(day)!.conflict, revoke);
      await settleUi(tester);
    });
  }
  testWidgets('跨设备更新后旧表单不能覆盖新体重', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);
    await tester.tap(find.text('体重'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '65');
    await weightStore.save(todayKey(), 72);
    await tester.tap(find.text('确认记录'));
    await tester.pumpAndSettle();
    expect(find.text('记录已更新，请重新打开'), findsOneWidget);
    expect(weightStore.entryForDay(todayKey())?.kg, 72);
    await settleUi(tester);
  });
  for (final deleting in [true, false]) {
    testWidgets('切换账号自动关闭旧体重表单与确认框 delete=$deleting', (tester) async {
      await LocaleSettings.setLocale(AppLocale.zhCn);
      await pumpSection(tester);
      final c = ProviderScope.containerOf(
        tester.element(find.byType(LightRecordSection)),
      );
      c.read(uid.notifier).state = 'A';
      await tester.pumpAndSettle();
      final a = c.read(weightLogStoreProvider);
      await a.save(todayKey(), 66);
      await tester.pumpAndSettle();
      expect(find.text('待同步'), findsOneWidget);
      await tester.tap(find.text('体重'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '65');
      if (deleting) {
        await tester.tap(find.byKey(const ValueKey('record.weight.delete')));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
      }
      c.read(uid.notifier).state = 'B';
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      final b = c.read(weightLogStoreProvider);
      expect(b.userId, 'B');
      expect(b.pendingEntries(), isEmpty);
      expect(a.entryForDay(todayKey())!.kg, 66);
      await settleUi(tester);
    });
  }

  testWidgets('饮水：快捷档位一键入账 → 累计刷新 → 撤销撤回（中文）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);

    // 初始：累计 0 / 目标 2000ml 标注 + 三个快捷档位。
    expect(find.text('今日饮水'), findsOneWidget);
    expect(find.text('0 / 2000 毫升'), findsOneWidget);
    expect(find.text('+200'), findsOneWidget);
    expect(find.text('+300'), findsOneWidget);
    expect(find.text('+500'), findsOneWidget);

    // 一键入账：累计即时刷新 +「已记录·撤销」吐司（D-11）。
    await tester.tap(find.text('+200'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('200 / 2000 毫升'), findsOneWidget);
    expect(find.text('已记录'), findsOneWidget);
    expect(find.text('撤销'), findsOneWidget);

    // 撤销 → 记录撤回，累计回落。
    await tester.tap(find.text('撤销'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已撤销'), findsOneWidget);
    expect(find.text('0 / 2000 毫升'), findsOneWidget);
    expect(await waterRepo.totalForDate(todayKey()), 0);

    // 连续入账：累计叠加（新吐司顶替旧吐司，动画过渡约 500ms）。
    await tester.tap(find.text('+200'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await tester.tap(find.text('+500'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(find.text('700 / 2000 毫升'), findsOneWidget);
    expect(await waterRepo.totalForDate(todayKey()), 700);

    await settleUi(tester);
  });

  testWidgets('体重：输入校验 → 保存 → 同日覆写取最新（中文）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);

    // 初始未记录。
    expect(find.text('体重'), findsOneWidget);
    expect(find.text('记一下'), findsOneWidget);

    // 打开录入对话框（48px 输入 + 绿 focus 由主题保障）。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('记录今日体重'), findsOneWidget);
    expect(find.text('体重（千克）'), findsOneWidget);

    // 非数字 → 校验错误，不落库。
    await tester.enterText(find.byType(TextField).first, 'abc');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(find.text('请输入完整数字，只能有一个小数点'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey()), isEmpty);

    // 超出合理区间 → 校验错误。
    await tester.enterText(find.byType(TextField).first, '500');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(find.text('请输入 20 到 300 之间的数'), findsOneWidget);

    // 体脂率超区间 → 校验错误，不落库（阶段 C 可空采集）。
    await tester.enterText(find.byType(TextField).first, '65.5');
    await tester.enterText(find.byType(TextField).last, '88');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(find.text('体脂率需在 1–70% 之间'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byType(TextField).first)
          .decoration!
          .errorText,
      isNull,
    );
    expect(
      tester
          .widget<TextField>(find.byType(TextField).last)
          .decoration!
          .errorText,
      isNotNull,
    );
    expect(weightStore.loadRange(todayKey(), todayKey()), isEmpty);

    // 合法值 + 体脂率 → 保存成功（一位小数），对话框关闭，卡片展示。
    await tester.enterText(find.byType(TextField).last, '18.2');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('记录今日体重'), findsNothing);
    expect(find.text('65.5 千克'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 65.5);
    final saved = weightStore.loadEntries(todayKey(), todayKey())[todayKey()];
    expect(saved?.bodyFatPct, 18.2);
    expect(saved?.synced, isFalse); // 落库 pending，待登录态上行

    // 同日覆写时体脂率预填；清空再保存即清除。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('体脂率（%，可不填）'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      weightStore.loadEntries(todayKey(), todayKey())[todayKey()]?.bodyFatPct,
      isNull,
    );

    // 同日重复记 → 覆写取最新。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).first, '70');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('70.0 千克'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 70.0);

    await settleUi(tester);
  });

  testWidgets('今日体重输入逗号后不能切换到斤', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);
    await tester.tap(find.text('体重'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '76,');
    await tester.tap(find.text('斤'));
    await tester.pumpAndSettle();
    expect(find.text('体重（千克）'), findsOneWidget);
    expect(find.text('请补全小数后再切换单位或保存'), findsOneWidget);
    await settleUi(tester);
  });
  testWidgets('体重：斤模式 —— 输入按斤、存储换算 kg、偏好持久化、预填回显斤数', (tester) async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    await pumpSection(tester);

    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 默认公斤；切到「斤」。
    expect(find.text('体重（千克）'), findsOneWidget);
    await tester.tap(find.text('斤'));
    await tester.pump();
    expect(find.text('体重（斤）'), findsOneWidget);

    // 斤模式超区间（700 斤 = 350 kg > 300）→ 按 kg 口径校验报错，不落库。
    await tester.enterText(find.byType(TextField).first, '700');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    expect(find.text('请输入 40 到 600 之间的数（斤）'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey()), isEmpty);

    // 131 斤 → 存 65.5 kg；卡片按斤展示。
    await tester.enterText(find.byType(TextField).first, '131');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('131.0 斤'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 65.5);

    // 偏好持久化：三处输入共用同一键。
    expect(prefs.getString('profile.weightUnit'), 'jin');

    // 重开弹窗：仍是斤模式，已有 kg 值回显为斤数。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('体重（斤）'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '131',
    );

    // 斤模式修改：170 斤 → 存 85 kg。
    await tester.enterText(find.byType(TextField).first, '170');
    await tester.tap(find.text('确认记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 85.0);
    expect(find.text('170.0 斤'), findsOneWidget);

    // 切回公斤：已输入的斤数换算回 kg 显示。
    await tester.tap(find.text('体重'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('千克'));
    await tester.pump();
    expect(find.text('体重（千克）'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '85',
    );
    expect(prefs.getString('profile.weightUnit'), 'kg');

    await settleUi(tester);
  });

  testWidgets('双语：英文环境饮水 / 体重文案与校验（英文）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpSection(tester);

    expect(find.text('Water today'), findsOneWidget);
    expect(find.text('0 / 2000 ml'), findsOneWidget);
    expect(find.text('Weight'), findsOneWidget);
    expect(find.text('Log it'), findsOneWidget);

    // 饮水快捷档位（英文累计）。
    await tester.tap(find.text('+300'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('300 / 2000 ml'), findsOneWidget);

    // 体重对话框英文校验 + 保存（单位仅 kg）。
    await tester.tap(find.text('Weight'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text("Log today's weight"), findsOneWidget);
    expect(find.text('Weight (kg)'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'abc');
    await tester.tap(find.widgetWithText(FilledButton, 'Log it'));
    await tester.pump();
    expect(
      find.text('Enter a number with at most one decimal separator'),
      findsOneWidget,
    );

    await tester.enterText(find.byType(TextField).first, '180');
    await tester.tap(find.widgetWithText(FilledButton, 'Log it'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('180.0 kg'), findsOneWidget);
    expect(weightStore.loadRange(todayKey(), todayKey())[todayKey()], 180.0);

    await LocaleSettings.setLocale(AppLocale.zhCn);
    await settleUi(tester);
  });
}
