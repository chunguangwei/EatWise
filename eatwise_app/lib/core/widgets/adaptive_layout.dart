import 'package:flutter/material.dart';

/// Keep routes, dialogs and keyboards in the same unobstructed pane.
class AppViewport extends StatelessWidget {
  const AppViewport({required this.child, super.key});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final window = Offset.zero & media.size;
    final panes = DisplayFeatureSubScreen.subScreensInBounds(
      window,
      DisplayFeatureSubScreen.avoidBounds(media),
    ).where((r) => !r.isEmpty);
    // Prefer the largest usable pane. A keyboard on the lower half of a
    // tabletop fold must not also shrink the upper pane.
    final visible = Rect.fromLTRB(
      media.viewInsets.left,
      media.viewInsets.top,
      window.right - media.viewInsets.right,
      window.bottom - media.viewInsets.bottom,
    );
    double area(Rect r) {
      final usable = r.intersect(visible);
      return usable.isEmpty ? 0 : usable.width * usable.height;
    }

    final pane = panes.isEmpty
        ? window
        : panes.reduce((a, b) => area(a) >= area(b) ? a : b);
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          pane.left,
          pane.top,
          window.right - pane.right,
          window.bottom - pane.bottom,
        ),
        child: MediaQuery(
          data: media.removeDisplayFeatures(pane).copyWith(size: pane.size),
          child: child,
        ),
      ),
    );
  }
}

/// Keep one scrolling surface and reading order as the window changes.
class AdaptiveSections extends StatelessWidget {
  const AdaptiveSections({
    required this.primary,
    required this.secondary,
    required this.padding,
    super.key,
  });
  final List<Widget> primary;
  final List<Widget> secondary;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide =
          bounds.maxWidth - padding.horizontal >= 760 &&
          MediaQuery.textScalerOf(context).scale(16) <= 21;
      Widget column(List<Widget> items) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: items,
      );
      return ListView(
        padding: padding,
        children: wide
            ? [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: column(primary)),
                    const SizedBox(width: 24),
                    Expanded(child: column(secondary)),
                  ],
                ),
              ]
            : [...primary, ...secondary],
      );
    },
  );
}
