import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/storage/database.dart';
import 'package:eatwise/core/storage/providers.dart';
import 'package:eatwise/features/fasting/presentation/fasting_timer_controller.dart';
import 'package:eatwise/features/onboarding/application/onboarding_controller.dart';
import 'package:eatwise/features/onboarding/application/onboarding_gate.dart';
import 'package:eatwise/features/social/application/feed_controller.dart';
import 'package:eatwise/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../core/widgets/status_bar_test_helper.dart';
import '../fasting/presentation/fasting_presentation_test_helper.dart';
import '../fasting/tz_test_helper.dart';
import '../social/social_test_fakes.dart';

/// 5 Tab 骨架 widget 测试：底栏五个分支渲染与切换、占位页四态空态文案、
/// 分支状态保留（IndexedStack）。
void main() {
  late final tz.Location bjt;

  setUpAll(() async {
    await initTestTimeZones();
    bjt = tz.getLocation('Asia/Shanghai');
  });

  late AppDatabase db;
  late SharedPreferences prefs;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    prefs = await seedActivePlanPrefs(startedAtUtc: bjtUtc(27, 12));
    db = AppDatabase.memory();
    addTearDown(() async {
      await db.close();
    });
  });

  Future<void> pumpApp(
    WidgetTester tester, {
    bool statusBarViewport = false,
  }) async {
    if (statusBarViewport) {
      // 真机走查基线：360x640 小屏 + 系统大字体 1.3 + 顶部 24pt 状态栏
      // （helper 内注册 tearDown 还原）。
      simulateStatusBarViewport(tester);
    } else {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: <Override>[
            sharedPreferencesProvider.overrideWithValue(prefs),
            onboardingGateProvider.overrideWithValue(
              OnboardingGate(completed: true),
            ),
            appDatabaseProvider.overrideWithValue(db),
            localNotificationServiceProvider.overrideWithValue(
              FakeNotificationService(),
            ),
            // M5：社区 Tab 已接真实打卡流，注入内存桩避免真实网络。
            socialApiProvider.overrideWithValue(FakeSocialApi()),
            fastingClockProvider.overrideWithValue(() => bjtUtc(28, 0)),
            deviceLocationProvider.overrideWithValue(bjt),
          ],
          child: EatWiseApp(gate: OnboardingGate(completed: true)),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 收尾：失焦输入框 → 卸载并多次 pump（冲刷 drift 退订的 Timer.run，
  /// 见 record_page_test 同名约定）；db.close 留给 addTearDown 真实事件区。
  Future<void> unmount(WidgetTester tester) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('平板横屏五个分支可切换，短横屏可继续编辑', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(1194, 834) * 3;
    await tester.pumpAndSettle();
    for (final tab in ['首页', '数据', '社区', '我的', '记录']) {
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('side-navigation')),
          matching: find.text(tab),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await tester.tap(find.byType(EditableText).first);
    tester.view.physicalSize = const Size(740, 360) * 3;
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('side-navigation')), findsNothing);
    expect(find.byIcon(Icons.keyboard_hide_outlined), findsOneWidget);
    tester.testTextInput.enterText('水果');
    await tester.pump();
    expect(find.text('水果'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250));
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('窄窗切到平板再回到窄窗，搜索输入与焦点连续', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    final input = find.byType(EditableText).first;
    await tester.tap(input);
    await tester.pump();
    final state = tester.state<EditableTextState>(input);
    tester.testTextInput.enterText('青椒');
    for (final size in [
      const Size(1194, 834),
      const Size(740, 360),
      const Size(390, 844),
    ]) {
      tester.view.physicalSize = size * 3;
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('side-navigation')),
        size.width > 600 ? findsOneWidget : findsNothing,
      );
      expect(tester.state<EditableTextState>(input), same(state));
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(state.widget.controller.text, '青椒');
      expect(tester.takeException(), isNull);
    }
    await unmount(tester);
  });

  testWidgets('5 Tab 底栏渲染与切换：占位页四态空态文案齐备', (tester) async {
    await pumpApp(tester);

    // 底栏五个 Tab（首页默认选中，显示断食计时主页）
    for (final label in <String>['首页', '记录', '数据', '社区', '我的']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('断食剩余'), findsOneWidget);

    // 数据 Tab：空态（插画位 + 主/副文案 + CTA）
    await tester.tap(find.text('数据'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('数据曲线正在热身，多记几天它就跑起来啦。'), findsNothing);
    // 空态只保留一次记餐入口。
    expect(find.text('去记录'), findsWidgets);

    // 社区 Tab：真实打卡流（M5）——空流 → 空态 + CTA「发布打卡」进发布页
    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('这里在等今天第一口美食登场。'), findsOneWidget);
    final fab = find.byType(FloatingActionButton);
    expect(
      tester.getRect(fab).bottom,
      lessThanOrEqualTo(tester.getRect(find.byType(NavigationBar)).top),
    );
    await tester.tap(fab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('0/500'), findsOneWidget); // 发布页字数计数

    // 我的 Tab：M7 设置页（2026-09-29 UI 重构：四组卡——身体与目标/
    // 账号与安全/数据与AI/关于与法务）
    await tester.tap(find.text('我的'));
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expect(find.text('设置'), findsOneWidget);
    // 资料头卡（圆形头像占位，2026-09-30 头卡替代原账号行）。
    expect(find.byIcon(Icons.person_rounded), findsOneWidget);
    expect(find.text('身体与目标'), findsOneWidget);
    // 组标题「账号与安全」在第二组（HealthSyncSection 之后，首屏外先滚动）。
    await tester.scrollUntilVisible(
      find.text('账号与安全'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('账号与安全'), findsOneWidget);
    // 账号组扩充后偏好组在首屏外：滚动至可见再断言（ListView 懒构建）
    await tester.scrollUntilVisible(
      find.text('语言'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pump();
    expect(find.text('语言'), findsOneWidget);
    expect(find.text('主题'), findsOneWidget);

    // 记录 Tab：挂现有 RecordPage
    await tester.tap(find.text('记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('拍照记'), findsOneWidget);

    // 回首页：分支状态保留（IndexedStack），计时主页仍在
    await tester.tap(find.text('首页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('断食剩余'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('数据页 CTA「去记录」跳记录 Tab', (tester) async {
    await pumpApp(tester);

    await tester.tap(find.text('数据'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 两个「去记录」CTA（当日空态 + 趋势空态）同跳记录 Tab，点第一个。
    await tester.tap(find.text('去记录').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('拍照记'), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('Tab 骨架双语：英文标签渲染（D-15）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpApp(tester);

    for (final label in <String>['Home', 'Log', 'Stats', 'Community', 'Me']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('Fasted'), findsOneWidget);

    await unmount(tester);
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  testWidgets('状态栏重叠回归：五个 Tab 顶部内容均不侵入状态栏（360x640 + 大字体 1.3）', (tester) async {
    // 真机走查「内容与状态栏重叠」回归防线：模拟 24pt 状态栏，逐 Tab 断言
    // AppBar 标题与首屏内容顶边在状态栏之下。完整 EatWiseApp + HomeShell
    // 嵌套 Scaffold 拓扑，与真机渲染路径一致。
    await pumpApp(tester, statusBarViewport: true);

    // 首页：v1.16.0 起无 AppBar，问候语即页首（真机截图「被切掉一半」点位）。
    expectBelowStatusBar(tester, find.text('早上好'));

    // 记录 Tab。
    await tester.tap(find.text('记录'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expectBelowStatusBar(tester, appBarTitle('记录'));

    // 数据 Tab。
    await tester.tap(find.text('数据'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expectBelowStatusBar(tester, appBarTitle('数据'));

    // 社区 Tab。
    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expectBelowStatusBar(tester, appBarTitle('社区'));

    // 我的 Tab（设置页）。
    await tester.tap(find.text('我的'));
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expectBelowStatusBar(tester, appBarTitle('设置'));

    await unmount(tester);
  });
}
