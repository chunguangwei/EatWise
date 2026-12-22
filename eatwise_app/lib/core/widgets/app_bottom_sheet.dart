import 'dart:math' as math;
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:eatwise/core/theme/app_radii.dart';
import 'package:eatwise/core/theme/app_spacing.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:flutter/material.dart';

/// 带动作按钮的底部弹层统一骨架（真机走查收口：华为小屏 + 系统大字体 +
/// 键盘弹起时「确认按钮被顶出屏幕/滚出可视区」系列问题的统一口径）。
///
/// 三条硬约束：
/// - **封顶**：整体最大高度 =（屏高 − 键盘高度）× [maxHeightFactor]
///   （默认 90%），内容再高也不会把弹层撑出屏幕；
/// - **内滚**：内容区 [content] 包在 `Flexible + SingleChildScrollView`
///   里，超高时内部滚动；
/// - **按钮常驻**：[bottomBar]（动作按钮区）在滚动区**之外**，固定在弹层
///   底部，不随内容滚走、不被键盘顶出（骨架已含 viewInsets 键盘避让与
///   SafeArea）。
///
/// 用法：`showModalBottomSheet(isScrollControlled: true)` 的 builder 直接
/// 返回本骨架；内容自身的四边 padding 由骨架统一给（[contentPadding] /
/// [bottomBarPadding]），内容内不再各自加 viewInsets/SafeArea。
class AppBottomSheet extends StatefulWidget {
  const AppBottomSheet({
    required this.content,
    super.key,
    this.bottomBar,
    this.scrollController,
    this.maxHeightFactor = 0.9,
    this.contentPadding = const EdgeInsets.all(AppSpacing.s4),
    this.bottomBarPadding = const EdgeInsets.fromLTRB(
      AppSpacing.s4,
      AppSpacing.s2,
      AppSpacing.s4,
      AppSpacing.s4,
    ),
  });

  /// 内容区（超高内部滚动）。
  final Widget content;

  /// Optional controller for revealing inline validation after submission.
  final ScrollController? scrollController;

  /// 底部动作区（确认/保存等主按钮；常驻弹层底部，null = 无动作区）。
  final Widget? bottomBar;

  /// 封顶比例（占「屏高 − 键盘高度」的比例）。
  final double maxHeightFactor;

  /// 内容区 padding。
  final EdgeInsets contentPadding;

  /// 动作区 padding。
  final EdgeInsets bottomBarPadding;

  @override
  State<AppBottomSheet> createState() => _AppBottomSheetState();
}

class _AppBottomSheetState extends State<AppBottomSheet>
    with WidgetsBindingObserver {
  bool _revealPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _revealEditor();
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.state == ViewFocusState.focused &&
        event.viewId == View.of(context).viewId) {
      _revealEditor();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Re-evaluate the live editor after font, orientation or IME changes.
    MediaQuery.of(context);
    _revealEditor();
  }

  void _revealEditor() {
    if (_revealPending) return;
    _revealPending = true;
    WidgetsBinding.instance.ensureVisualUpdate();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _revealPending = false;
      if (!mounted) return;
      final field = FocusManager.instance.primaryFocus?.context;
      if (field == null ||
          !field.mounted ||
          field.findAncestorStateOfType<_AppBottomSheetState>() != this) {
        return;
      }
      final scroll = Scrollable.maybeOf(field);
      final target = field.findRenderObject();
      if (scroll == null || target == null || !target.attached) return;
      await scroll.position.ensureVisible(
        target,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
      if (!mounted ||
          !target.attached ||
          !scroll.mounted ||
          FocusManager.instance.primaryFocus?.context != field) {
        return;
      }
      await scroll.position.ensureVisible(
        target,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final bottomBar = widget.bottomBar;
    final top =
        View.of(context).padding.top / View.of(context).devicePixelRatio;
    // Modal routes can remove top padding. Use the actual constrained height
    // and reserve only the portion of the status bar still inside this route.
    return LayoutBuilder(
      builder: (context, bounds) {
        final height = math.min(
          bounds.maxHeight,
          MediaQuery.sizeOf(context).height,
        );
        final available = math.max(0.0, height - keyboard);
        final overlap = math.max(
          0.0,
          top - (MediaQuery.sizeOf(context).height - height),
        );
        final maxHeight = math.min(
          available * widget.maxHeightFactor,
          math.max(0.0, available - overlap),
        );
        return GlassPanel(
          borderRadius: BorderRadius.vertical(
            top: AppRadii.standard.rLg.topLeft,
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              // 键盘顶起时整体上移（isScrollControlled 下 viewInsets 不被消化）。
              padding: EdgeInsets.only(bottom: keyboard),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: SingleChildScrollView(
                        controller: widget.scrollController,
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        padding: widget.contentPadding,
                        child: widget.content,
                      ),
                    ),
                    // 操作区独立于正文，极短横屏可滚动到最后一个操作。
                    if (bottomBar != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight:
                              math.max(
                                0.0,
                                maxHeight -
                                    MediaQuery.paddingOf(context).bottom,
                              ) *
                              0.70,
                        ),
                        child: SingleChildScrollView(
                          primary: false,
                          padding: widget.bottomBarPadding,
                          child: bottomBar,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
