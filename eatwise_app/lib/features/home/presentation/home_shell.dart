import 'dart:async';

import 'package:eatwise/app/l10n/strings.g.dart';
import 'package:eatwise/core/analytics/analytics_providers.dart';
import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_text_styles.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:eatwise/features/auth/application/auth_providers.dart';
import 'package:eatwise/features/health/application/health_sync_controller.dart';
import 'package:eatwise/features/settings/application/settings_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// 5 Tab 骨架（设计稿 §3.1 信息架构 / §4.1 导航：窄窗底栏、宽窗侧栏 + 安全区，
/// 线性图标 24px、选中态轻盈绿填充、未选中雾灰）。
///
/// go_router StatefulShellRoute：首页（断食计时）/记录/数据/社区/我的
/// 五个分支，切换保留各分支状态（IndexedStack）。
class HomeShell extends ConsumerWidget {
  const HomeShell({required this.navigationShell, super.key});

  final StatefulNavigationShell navigationShell;

  /// Tab 序 → 字典 page_id（§4.2 一级页）。
  static const List<String> _tabPageIds = <String>[
    'home',
    'record',
    'analytics',
    'community',
    'profile',
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Translations.of(context);
    final colors = Theme.of(context).extension<AppColors>()!;
    final textStyles = Theme.of(context).extension<AppTextStyles>()!;

    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;

    final size = MediaQuery.sizeOf(context);
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final usable = size.height - inset - MediaQuery.paddingOf(context).vertical;
    final side =
        (!keyboardVisible || usable >= 292) &&
        (size.width >= 680 || (size.width >= 480 && size.height < 500));
    final english = Localizations.localeOf(context).languageCode == 'en';
    // Icon-only rails need no extra space for English labels.
    final iconsOnly =
        size.height - inset < 440 ||
        MediaQuery.textScalerOf(context).scale(12) > 14;
    final compactWidth = iconsOnly
        ? 80.0
        : english
        ? 116.0
        : 88.0;
    // Grow the rail out of surplus space without taking width back from the page.
    final railWidth = (size.width - 940).clamp(compactWidth, 216.0);
    final expanded =
        railWidth >= (english ? 188 : 164) &&
        MediaQuery.textScalerOf(context).scale(14) <= 18;
    final labels = [
      t.home.tab.home,
      t.home.tab.record,
      t.home.tab.data,
      t.home.tab.community,
      t.home.tab.profile,
    ];
    const icons = [
      Icons.timer_outlined,
      Icons.edit_note_rounded,
      Icons.insights_rounded,
      Icons.people_outline_rounded,
      Icons.person_outline_rounded,
    ];
    const active = [
      Icons.timer,
      Icons.edit_note,
      Icons.insights,
      Icons.people,
      Icons.person,
    ];
    final selected = navigationShell.currentIndex;
    void select(int index) {
      if ((index == 0 || index == 2 || index == 4) &&
          ref.read(authUserIdProvider) != 'anonymous') {
        ref.invalidate(userMeProvider);
      }
      if (index == 0 || index == 2) {
        unawaited(ref.read(healthSyncControllerProvider.notifier).refresh());
      }
      navigationShell.goBranch(
        index,
        // 再次点按当前 Tab：回分支根路由（go_router 惯例）。
        initialLocation: index == navigationShell.currentIndex,
      );
      // 页面停留分段（§4.2：end_reason=tab_switch；同页重按 no-op）。
      ref.read(pageStayTrackerProvider).onTabSwitch(_tabPageIds[index]);
    }

    final radius = BorderRadius.circular(32);
    final compactLabels =
        size.width < 370 &&
        Localizations.localeOf(context).languageCode == 'en';
    final showBottom = !side && !keyboardVisible;
    final maxWidth = switch (selected) {
      1 => 1040.0,
      _ => 1120.0,
    };
    return Scaffold(
      resizeToAvoidBottomInset: false,
      // Reserve the navigation area for nested Scaffolds, including FABs and snackbars.
      body: Row(
        children: [
          SizedBox(
            width: side ? railWidth + MediaQuery.paddingOf(context).left : 0,
            child: !side
                ? null
                : SafeArea(
                    right: false,
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(8, 8, 8, 8 + inset),
                      child: Center(
                        child: GlassPanel(
                          key: const ValueKey('side-navigation'),
                          borderRadius: radius,
                          child: SingleChildScrollView(
                            primary: false,
                            padding: const EdgeInsets.all(6),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (var i = 0; i < labels.length; i++)
                                  _SideDestination(
                                    label: labels[i],
                                    expanded: expanded,
                                    icon: i == selected ? active[i] : icons[i],
                                    selected: i == selected,
                                    onTap: () => select(i),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth),
                // The rail already consumes the leading system inset.
                child: MediaQuery.removePadding(
                  context: context,
                  removeLeft: side,
                  child: ScaffoldMessenger(child: navigationShell),
                ),
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: !showBottom
          ? null
          : SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(10, 0, 10, 8),
              child: GlassPanel(
                borderRadius: radius,
                child: NavigationBarTheme(
                  data: NavigationBarThemeData(
                    backgroundColor: Colors.transparent,
                    elevation: 0,
                    indicatorColor: colors.actionPrimary.withValues(
                      alpha: 0.14,
                    ),
                    iconTheme: WidgetStateProperty.resolveWith(
                      (states) => IconThemeData(
                        size: 24,
                        color: states.contains(WidgetState.selected)
                            ? colors.actionPrimary
                            : colors.textSecondary,
                      ),
                    ),
                    labelTextStyle: WidgetStateProperty.resolveWith(
                      (states) => textStyles.textXs.copyWith(
                        color: states.contains(WidgetState.selected)
                            ? colors.actionPrimary
                            : colors.textSecondary,
                        fontWeight: states.contains(WidgetState.selected)
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                  child: NavigationBar(
                    height: 68,
                    selectedIndex: selected,
                    onDestinationSelected: select,
                    animationDuration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 220),
                    labelBehavior: compactLabels
                        ? NavigationDestinationLabelBehavior.onlyShowSelected
                        : NavigationDestinationLabelBehavior.alwaysShow,
                    destinations: [
                      for (var i = 0; i < labels.length; i++)
                        NavigationDestination(
                          icon: Icon(icons[i]),
                          selectedIcon: Icon(active[i]),
                          label: labels[i],
                        ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

class _SideDestination extends StatelessWidget {
  const _SideDestination({
    required this.label,
    required this.expanded,
    required this.icon,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final bool expanded;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final styles = Theme.of(context).extension<AppTextStyles>()!;
    final radius = BorderRadius.circular(24);
    final content = Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (expanded) const SizedBox(width: 14),
        Icon(
          icon,
          color: selected ? colors.onActionPrimary : colors.textSecondary,
        ),
        if (expanded) ...[
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: styles.textSm.copyWith(
                color: selected ? colors.onActionPrimary : colors.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Semantics(
        selected: selected,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: Tooltip(
          message: label,
          child: Material(
            borderRadius: radius,
            color: selected ? colors.actionPrimary : Colors.transparent,
            child: InkWell(
              onTap: onTap,
              borderRadius: radius,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child:
                    expanded ||
                        MediaQuery.sizeOf(context).height -
                                MediaQuery.viewInsetsOf(context).bottom <
                            440 ||
                        MediaQuery.textScalerOf(context).scale(12) > 14
                    ? content
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          content,
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              label,
                              maxLines: 1,
                              textAlign: TextAlign.center,
                              style: styles.textXs.copyWith(
                                color: selected
                                    ? colors.onActionPrimary
                                    : colors.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
