import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/social/application/feed_controller.dart';
import 'package:eatwise/features/social/data/draft_store.dart';
import 'package:eatwise/features/social/data/social_api.dart';
import 'package:eatwise/features/social/presentation/community_feed_page.dart';
import 'package:eatwise/features/social/presentation/compose_page.dart';
import 'package:eatwise/features/social/presentation/pinned_post_image.dart';
import 'package:eatwise/features/social/presentation/post_card.dart';
import 'package:eatwise/features/streak/application/streak_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'social_test_fakes.dart';

/// 社区打卡流 widget 测试：四态 / 点赞 UI / 举报流程 / 双语 / 截断展开。
void main() {
  final fixedNow = DateTime.utc(2026, 7, 28, 13);

  late FakeSocialApi api;

  setUp(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
    // 组件级曝光埋点（ExposureTracker）：即时分发可视回调，避免插件默认
    // 500ms 聚合 Timer 在卸载时未决。
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    api = FakeSocialApi();
  });

  List<Override> overrides() => <Override>[
    authUserIdProvider.overrideWithValue('A'),
    socialApiProvider.overrideWithValue(api),
    socialNowProvider.overrideWithValue(() => fixedNow),
    streakApiProvider.overrideWithValue(FakeStreakApi()),
  ];

  GoRouter router() => GoRouter(
    initialLocation: '/community',
    routes: <RouteBase>[
      GoRoute(
        path: '/community',
        builder: (context, state) => const CommunityFeedPage(),
      ),
      GoRoute(
        path: '/community/compose',
        builder: (context, state) => const ComposePage(),
      ),
    ],
  );

  Future<void> pumpFeed(WidgetTester tester, {double textScale = 1}) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: ProviderScope(
          overrides: overrides(),
          child: MaterialApp.router(
            theme: AppTheme.light(),
            routerConfig: router(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('草稿预览显示时间，取消删除保留，确认仅清理本账号', (tester) async {
    await pumpFeed(tester);
    final store = ProviderScope.containerOf(
      tester.element(find.byType(CommunityFeedPage)),
    ).read(draftStoreProvider);
    const draft = (
      text: '原稿',
      photo: null,
      url: null,
      anonymous: false,
      avatar: 0,
      uncertain: false,
      composing: false,
    );
    store.save('A', draft);
    store.save('B', draft);
    await tester.pumpAndSettle();
    for (final cancel in [true, false]) {
      await tester.tap(find.byTooltip('查看草稿'));
      await tester.pumpAndSettle();
      expect(find.text('原稿'), findsOneWidget);
      expect(find.textContaining('上次编辑'), findsOneWidget);
      await tester.tap(find.text('放弃原稿'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(cancel ? '取消' : '放弃原稿'));
      await tester.pumpAndSettle();
      expect(store.has('A'), cancel);
      expect(store.has('B'), isTrue);
    }
    await unmount(tester);
  });
  testWidgets('加载中骨架 → 空态引导发布（文案 + CTA + FAB）', (tester) async {
    await pumpFeed(tester);
    expect(find.text('这里在等今天第一口美食登场。'), findsOneWidget);
    expect(find.text('发布打卡'), findsOneWidget);
    final fab = tester.widget<FloatingActionButton>(
      find.byType(FloatingActionButton),
    );
    expect(fab.backgroundColor, AppColors.light.actionPrimary);
    expect(fab.foregroundColor, AppColors.light.onActionPrimary);
    expect(
      tester.widget<Icon>(find.byIcon(Icons.add)).color,
      AppColors.light.onActionPrimary,
    );
    await unmount(tester);
  });

  testWidgets('宽屏按帖子身份切换详情', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 760);
    addTearDown(tester.view.reset);
    api.posts = [
      stubPost(id: 'a', text: '第一篇'),
      stubPost(id: 'b', text: '第二篇'),
    ];
    await pumpFeed(tester);
    expect(find.byKey(const ValueKey('a')), findsOneWidget);
    await tester.tap(find.text('第二篇'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('b')), findsOneWidget);
    expect(find.byKey(const ValueKey('a')), findsNothing);
    tester.view.physicalSize = const Size(390, 460);
    await tester.pumpAndSettle();
    expect(find.text('第二篇').hitTestable(), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('成功流：昵称/相对时间/连续天数徽章/点赞计数/举报入口', (tester) async {
    api.posts = <ServerPost>[
      stubPost(id: 'p1', text: '第 7 天，完成！', streakDaysAtPost: 7, likeCount: 4),
      // 本人 pending 帖：审核中标记（D-17 先审后发）
      stubPost(
        id: 'p2',
        text: '我的待审帖',
        isAuthor: true,
        auditStatus: 'pending',
        streakDaysAtPost: null,
      ),
    ];
    await pumpFeed(tester);

    expect(find.text('小林'), findsNWidgets(2));
    expect(find.text('连续 7 天'), findsOneWidget); // streak 徽章（D-12）
    expect(find.text('1 小时前'), findsWidgets); // 相对时间
    expect(find.text('4'), findsOneWidget); // 点赞计数
    expect(find.text('内容审核中，仅自己可见'), findsOneWidget);
    // 举报入口仅他人帖有（p2 是本人帖）
    expect(find.byIcon(Icons.flag_rounded), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('streak 为 0 或空不显示「0 天连胜」徽章（四态规范 4.2）', (tester) async {
    api.posts = <ServerPost>[
      stubPost(id: 'p1', streakDaysAtPost: 0),
      stubPost(id: 'p2', streakDaysAtPost: null),
    ];
    await pumpFeed(tester);
    expect(find.textContaining('0 天'), findsNothing);
    await unmount(tester);
  });

  testWidgets('点赞按钮：空心/实心状态、语义、44px 触控与乐观计数', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1', likeCount: 4)];
    await pumpFeed(tester);

    final unlikedIcon = find.byIcon(Icons.favorite_border_rounded);
    expect(unlikedIcon, findsOneWidget);
    expect(find.byIcon(Icons.favorite_rounded), findsNothing);
    final unlikedSemantics = tester
        .widgetList<Semantics>(find.byType(Semantics))
        .singleWhere((semantics) => semantics.properties.label == '点赞');
    expect(unlikedSemantics.properties.selected, isFalse);
    final likeTarget = find
        .ancestor(of: unlikedIcon, matching: find.byType(InkWell))
        .first;
    expect(tester.getSize(likeTarget).width, greaterThanOrEqualTo(44));
    expect(tester.getSize(likeTarget).height, greaterThanOrEqualTo(44));

    await tester.tap(unlikedIcon);
    await tester.pump();
    expect(find.text('5'), findsOneWidget);
    expect(find.byIcon(Icons.favorite), findsOneWidget);
    final likedSemantics = tester
        .widgetList<Semantics>(find.byType(Semantics))
        .singleWhere((semantics) => semantics.properties.label == '点赞');
    expect(likedSemantics.properties.selected, isTrue);
    await tester.pump(const Duration(milliseconds: 50));

    await tester.tap(find.byIcon(Icons.favorite));
    await tester.pump();
    expect(find.text('4'), findsOneWidget);
    expect(find.byIcon(Icons.favorite_border_rounded), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('举报流程：确认对话框 → 卡片移除 + 提示', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1', text: '被举报的内容')];
    await pumpFeed(tester);

    await tester.tap(find.byIcon(Icons.flag_rounded));
    await tester.pumpAndSettle();
    expect(find.textContaining('确定举报这条打卡吗'), findsOneWidget);

    await tester.tap(find.text('举报').last);
    await tester.pumpAndSettle();
    expect(api.reported, <String>['p1']);
    expect(find.text('被举报的内容'), findsNothing);
    expect(find.text('已举报，感谢反馈'), findsOneWidget);
    // 流空 → 空态引导
    expect(find.text('这里在等今天第一口美食登场。'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('错误态：错误文案 + 重试按钮恢复', (tester) async {
    api.feedError = networkException;
    await pumpFeed(tester);
    expect(find.text('打卡流加载失败，请稍后重试'), findsOneWidget);

    api.feedError = null;
    api.posts = <ServerPost>[stubPost(id: 'p1')];
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('打卡内容'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('超长文本 3 行截断 + 「展开」可点开（四态规范 4.1）', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1', text: '这是一段很长很长的打卡文字，' * 20)];
    await pumpFeed(tester);

    expect(find.text('展开'), findsOneWidget);
    final toggleTarget = find
        .ancestor(of: find.text('展开'), matching: find.byType(InkWell))
        .first;
    expect(tester.getSize(toggleTarget).width, greaterThanOrEqualTo(44));
    expect(tester.getSize(toggleTarget).height, greaterThanOrEqualTo(44));
    await tester.tap(find.text('展开'));
    await tester.pump();
    expect(find.text('收起'), findsOneWidget);
    expect(tester.takeException(), isNull); // 展开后无溢出错
    await unmount(tester);
  });

  for (final locale in <AppLocale>[AppLocale.zhCn, AppLocale.en]) {
    testWidgets('360dp 双倍字号：正文截断时始终可展开 $locale', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await LocaleSettings.setLocale(locale);
      final isEn = locale == AppLocale.en;
      final text = isEn
          ? 'A warm meal and a quiet walk today.'
          : '今天认真吃了一顿温暖的饭，也出去散步了一会儿，感觉慢慢找回自己的生活节奏。';
      final expand = isEn ? 'Expand' : '展开';
      final collapse = isEn ? 'Collapse' : '收起';
      api.posts = <ServerPost>[stubPost(id: 'p1', text: text)];

      // 普通字号无需展开；仅放大字号后正文才超过三行。
      await pumpFeed(tester);
      expect(find.text(expand), findsNothing);
      await unmount(tester);
      await pumpFeed(tester, textScale: 2);
      expect(tester.widget<Text>(find.text(text)).maxLines, 3);
      expect(find.text(expand), findsOneWidget);

      await tester.ensureVisible(find.text(expand));
      await tester.tap(find.text(expand));
      await tester.pump();
      expect(find.text(collapse), findsOneWidget);
      expect(tester.widget<Text>(find.text(text)).maxLines, isNull);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    });
  }

  testWidgets('短列表下拉断网保留内容和游标，恢复后手动重试', (tester) async {
    api.posts = [stubPost(id: 'p1', text: '原内容')];
    await pumpFeed(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CommunityFeedPage)),
      listen: false,
    );
    final cursor = container.read(feedControllerProvider).nextCursor;
    final calls = api.fetchFeedCalls;
    api.feedError = networkException;
    await tester.timedDrag(
      find.byType(ListView),
      const Offset(0, 445),
      const Duration(milliseconds: 750),
    );
    await tester.pumpAndSettle();
    expect(api.fetchFeedCalls, calls + 1);
    expect(find.text('原内容'), findsOneWidget);
    expect(container.read(feedControllerProvider).nextCursor, cursor);
    expect(find.textContaining('刷新失败'), findsOneWidget);
    api.feedError = null;
    api.posts = [stubPost(id: 'p2', text: '恢复后')];
    await tester.tap(find.textContaining('刷新失败'));
    await tester.pumpAndSettle();
    expect(find.text('恢复后'), findsOneWidget);
    expect(find.textContaining('刷新失败'), findsNothing);
    await unmount(tester);
  });

  testWidgets('下拉刷新触发重新拉取', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1')];
    await pumpFeed(tester);
    final calls = api.fetchFeedCalls;

    await tester.fling(find.byType(ListView), const Offset(0, 400), 1000);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(api.fetchFeedCalls, greaterThan(calls));
    await unmount(tester);
  });

  testWidgets('英文渲染：空态与 CTA 双语（D-15）', (tester) async {
    await LocaleSettings.setLocale(AppLocale.en);
    await pumpFeed(tester);
    expect(
      find.text("Waiting for today's first check-in to show up."),
      findsOneWidget,
    );
    expect(find.text('Check in'), findsOneWidget);
    await unmount(tester);
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  testWidgets('FAB 进入发布页，发布成功后新卡置顶', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1')];
    await pumpFeed(tester);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('发布打卡'), findsOneWidget); // AppBar 标题

    await tester.enterText(find.byType(TextField), '今天也完成了 16:8！');
    await tester.tap(find.text('发布'));
    await tester.pump();
    // 乐观：pending 卡先入流（发布页已 pop 回流页）
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(find.text('今天也完成了 16:8！'), findsOneWidget);
    expect(find.text('连续 3 天'), findsOneWidget); // 服务端权威 streak 徽章
    await unmount(tester);
  });

  group('帖图渲染（证书锁定加载器）', () {
    testWidgets('加载成功 → Image.memory 渲染字节', (tester) async {
      api.posts = <ServerPost>[
        stubPost(
          id: 'p1',
          text: '带图帖',
          imageUrls: <String>['https://wcg.polin.tech:8443/v1/uploads/a.png'],
        ),
      ];
      await tester.pumpWidget(
        TranslationProvider(
          child: ProviderScope(
            overrides: <Override>[
              ...overrides(),
              pinnedPostImageLoaderProvider.overrideWithValue(
                PinnedPostImageLoader((_) async => pngBytes),
              ),
            ],
            child: MaterialApp.router(
              theme: AppTheme.light(),
              routerConfig: router(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final image = tester.widget<Image>(
        find.descendant(
          of: find.byType(PostCard),
          matching: find.byType(Image),
        ),
      );
      expect(image.image, isA<MemoryImage>()); // 不再走 Image.network
      await unmount(tester);
    });

    testWidgets('加载失败 → 断图占位（§3.2.4）', (tester) async {
      api.posts = <ServerPost>[
        stubPost(
          id: 'p1',
          text: '断图帖',
          imageUrls: <String>[
            'https://wcg.polin.tech:8443/v1/uploads/gone.png',
          ],
        ),
      ];
      await tester.pumpWidget(
        TranslationProvider(
          child: ProviderScope(
            overrides: <Override>[
              ...overrides(),
              pinnedPostImageLoaderProvider.overrideWithValue(
                PinnedPostImageLoader((_) async => null),
              ),
            ],
            child: MaterialApp.router(
              theme: AppTheme.light(),
              routerConfig: router(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.descendant(
          of: find.byType(PostCard),
          matching: find.byIcon(Icons.broken_image_rounded),
        ),
        findsOneWidget,
      );
      await unmount(tester);
    });
  });

  testWidgets('匿名帖：他人视角显示「匿名伙伴」+ 预设头像；本人视角保留昵称', (tester) async {
    api.posts = <ServerPost>[
      // 他人视角匿名帖（服务端已抹除昵称）
      stubPost(
        id: 'a1',
        text: '匿名内容',
        nickname: null,
        anonymous: true,
        avatarId: 1,
      ),
      // 本人匿名帖：保留真实昵称（便于认出自己的帖）
      stubPost(
        id: 'a2',
        text: '我的匿名帖',
        isAuthor: true,
        nickname: '小林',
        anonymous: true,
        avatarId: 4,
      ),
    ];
    await pumpFeed(tester);

    expect(find.text('匿名伙伴'), findsOneWidget);
    expect(find.text('小林'), findsOneWidget);
    // 预设头像按 avatarId 渲染（火焰=1、爱心=4）。
    expect(
      find.descendant(
        of: find.byType(PostCard),
        matching: find.byIcon(Icons.local_fire_department_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(PostCard),
        matching: find.byIcon(Icons.volunteer_activism),
      ),
      findsOneWidget, // a2 的爱心预设头像（与点赞图标不重合）
    );
    for (final icon in <IconData>[
      Icons.local_fire_department_rounded,
      Icons.volunteer_activism,
    ]) {
      final avatar = tester.widget<CircleAvatar>(
        find
            .ancestor(
              of: find.byIcon(icon),
              matching: find.byType(CircleAvatar),
            )
            .first,
      );
      expect(
        tester.widget<Icon>(find.byIcon(icon)).color,
        readableForeground(avatar.backgroundColor!),
      );
    }
    await unmount(tester);
  });

  testWidgets('本人帖删除流程：确认对话框 → 卡片移除 + 提示；他人帖无删除入口', (tester) async {
    api.posts = <ServerPost>[
      stubPost(id: 'p1', text: '我的要删的帖', isAuthor: true),
      stubPost(id: 'p2', text: '他人的帖'),
    ];
    await pumpFeed(tester);

    // 删除入口仅本人帖有；他人帖只有举报。
    expect(find.byIcon(Icons.delete_rounded), findsOneWidget);
    expect(find.byIcon(Icons.flag_rounded), findsOneWidget);

    await tester.tap(find.byIcon(Icons.delete_rounded));
    await tester.pumpAndSettle();
    expect(find.textContaining('确定删除这条打卡吗'), findsOneWidget);

    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(api.deleted, <String>['p1']);
    expect(find.text('我的要删的帖'), findsNothing);
    expect(find.text('已删除'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('删除失败：卡片原位恢复 + 失败提示', (tester) async {
    api.posts = <ServerPost>[stubPost(id: 'p1', text: '删不掉的帖', isAuthor: true)];
    api.deleteError = networkException;
    await pumpFeed(tester);

    await tester.tap(find.byIcon(Icons.delete_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(find.text('删不掉的帖'), findsOneWidget);
    expect(find.text('删除失败，请稍后重试'), findsOneWidget);
    await unmount(tester);
  });
}
