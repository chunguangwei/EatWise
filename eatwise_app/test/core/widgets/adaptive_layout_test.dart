import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:eatwise/core/theme/app_colors.dart';
import 'package:eatwise/core/theme/app_theme.dart';
import 'package:eatwise/core/widgets/adaptive_layout.dart';
import 'package:eatwise/core/widgets/glass.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'hinge, tabletop keyboard and flat fold keep routes on usable pixels',
    (tester) async {
      const key = ValueKey('page');
      for (final (hinge, state, expected) in [
        (
          const Rect.fromLTWH(390, 0, 20, 600),
          DisplayFeatureState.postureFlat,
          const Size(390, 600),
        ),
        (
          const Rect.fromLTWH(0, 300, 800, 0),
          DisplayFeatureState.postureHalfOpened,
          const Size(800, 300),
        ),
        (
          const Rect.fromLTWH(0, 280, 800, 0),
          DisplayFeatureState.postureHalfOpened,
          const Size(800, 280),
        ),
        (
          const Rect.fromLTWH(400, 0, 0, 600),
          DisplayFeatureState.postureFlat,
          const Size(800, 600),
        ),
      ]) {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: const Size(800, 600),
              viewInsets: const EdgeInsets.only(bottom: 260),
              displayFeatures: [
                DisplayFeature(
                  bounds: hinge,
                  type: hinge.shortestSide > 0
                      ? DisplayFeatureType.hinge
                      : DisplayFeatureType.fold,
                  state: state,
                ),
              ],
            ),
            child: const AppViewport(child: SizedBox.expand(key: key)),
          ),
        );
        final finder = find.byKey(key);
        expect(tester.getSize(finder), expected);
        expect(MediaQuery.sizeOf(tester.element(finder)), expected);
        if (expected.height == 300) {
          expect(MediaQuery.viewInsetsOf(tester.element(finder)).bottom, 0);
        }
      }
    },
  );
  testWidgets('book companion is constrained to the second pane above IME', (
    tester,
  ) async {
    const key = ValueKey('summary');
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: Size(800, 600),
            viewInsets: EdgeInsets.only(bottom: 220),
            displayFeatures: [
              DisplayFeature(
                bounds: Rect.fromLTWH(390, 0, 20, 600),
                type: DisplayFeatureType.hinge,
                state: DisplayFeatureState.postureFlat,
              ),
            ],
          ),
          child: AppViewport(
            companion: SizedBox.expand(key: key),
            child: SizedBox.expand(),
          ),
        ),
      ),
    );
    expect(
      tester.getRect(find.byKey(key)),
      const Rect.fromLTWH(410, 0, 390, 380),
    );
  });
  testWidgets('无障碍导航保持不透明，只有高对比度使用深描边', (tester) async {
    for (final highContrast in [false, true]) {
      await tester.pumpWidget(
        Theme(
          data: AppTheme.light(),
          child: MediaQuery(
            data: MediaQueryData(
              accessibleNavigation: true,
              highContrast: highContrast,
            ),
            child: const GlassPanel(child: SizedBox.expand()),
          ),
        ),
      );
      final panel = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .singleWhere((d) => d.border != null);
      expect(
        (panel.border! as Border).top.color,
        highContrast
            ? AppColors.light.textSecondary
            : AppGlass.highlight(AppColors.light),
      );
      expect(find.byType(BackdropFilter), findsNothing);
    }
  });
  testWidgets('high contrast replaces frosted glass with opaque material', (
    tester,
  ) async {
    for (final dark in [true, false]) {
      await tester.pumpWidget(
        Theme(
          data: dark ? AppTheme.dark() : AppTheme.light(),
          child: const MediaQuery(
            data: MediaQueryData(highContrast: true),
            child: GlassPanel(child: SizedBox.expand()),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
    }
  });
}
