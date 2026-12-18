import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:utility_closet_flutter/main.dart';

void main() {
  test('fit-to-window scale fits both width and height', () {
    // Design size = 100%.
    expect(uiScaleForSize(1040, 860, 860), 1.0);
    // Maximized: height is the limiter, grows past 100%.
    expect(uiScaleForSize(2560, 1290, 860), 1.5);
    // Small window: scales down so everything stays visible.
    expect(uiScaleForSize(800, 500, 860), closeTo(500 / 860, 0.001));
    // Narrow but tall: width is the limiter.
    expect(uiScaleForSize(700, 1600, 860), closeTo(700 / 1040, 0.001));
    // Floor and ceiling.
    expect(uiScaleForSize(300, 300, 860), 0.45);
    expect(uiScaleForSize(4000, 3000, 860), 1.6);
  });

  for (final size in [
    const Size(2560, 1440),
    const Size(1700, 1000),
    const Size(1040, 780),
    const Size(800, 500),
  ]) {
    testWidgets('overview compact stacked cards at $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const UtilityClosetApp());
      await tester.pump();
      expect(tester.takeException(), isNull);
      final cards = find.byType(Card);
      expect(cards, findsWidgets);
      final rects = [
        for (var i = 0; i < cards.evaluate().length; i++)
          tester.getRect(cards.at(i))
      ];
      // Cards stretch to fill the content width (no dead right side).
      expect(rects.first.right, greaterThan(size.width - 40));
      expect(rects.first.left, lessThan(size.width * 0.35));
      // Everything visible: last card ends inside the window.
      expect(rects.last.bottom, lessThanOrEqualTo(size.height + 1));
      // Compact stacking: fixed 12px spacing scaled (max 1.6x),
      // never a spacer spreading cards over the full height.
      for (var i = 1; i < rects.length; i++) {
        final gap = rects[i].top - rects[i - 1].bottom;
        expect(gap, lessThan(40),
            reason: 'gap between card ${i - 1} and $i at $size');
        expect(gap, greaterThanOrEqualTo(0));
      }
      // Cards keep natural height, not stretched tall.
      for (final r in rects) {
        expect(r.height, lessThan(size.height * 0.35));
      }
    });
  }
}
