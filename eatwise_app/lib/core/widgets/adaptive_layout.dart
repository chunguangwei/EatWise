import 'package:flutter/material.dart';

/// Keep routes, dialogs and keyboards in the same unobstructed pane.
class AppViewport extends StatelessWidget {
  const AppViewport({required this.child, this.companion, super.key});
  final Widget? companion;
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
    final other = panes
        .where((r) => r != pane)
        .map((r) => r.intersect(visible))
        .where((r) => r.width >= 300 && r.height >= 210)
        .firstOrNull;
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Stack(
        alignment: Alignment.topLeft,
        fit: StackFit.expand,
        children: [
          Padding(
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
          if (other != null && companion != null)
            Positioned.fromRect(
              rect: other,
              child: MediaQuery(
                data: media
                    .removeDisplayFeatures(other)
                    .copyWith(size: other.size, viewInsets: EdgeInsets.zero),
                child: SafeArea(
                  child: Material(color: Colors.transparent, child: companion),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Keep one scrolling surface and reading order as the window changes.
class AdaptiveSections extends StatelessWidget {
  const AdaptiveSections({
    this.splitWidth = 760,
    this.eager = false,
    this.header = const [],
    required this.primary,
    required this.secondary,
    required this.padding,
    super.key,
  });
  final double splitWidth;
  final bool eager;
  final List<Widget> header;
  final List<Widget> primary;
  final List<Widget> secondary;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide =
          bounds.maxWidth - padding.horizontal >= splitWidth &&
          MediaQuery.textScalerOf(context).scale(16) <= 21;
      Widget column(List<Widget> items) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: items,
      );
      final sections = <Widget>[
        ...header,
        if (wide)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: column(primary)),
              const SizedBox(width: 24),
              Expanded(child: column(secondary)),
            ],
          )
        else ...[
          ...primary,
          ...secondary,
        ],
      ];
      return ListView(
        padding: padding,
        children: eager ? [column(sections)] : sections,
      );
    },
  );
}
