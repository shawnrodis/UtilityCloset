import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:utility_closet_flutter/main.dart';

void main() {
  test('fit-to-window scale fits both width and height', () {
    // Design size = 100%.
    expect(uiScaleForSize(1040, 960, 960), 1.0);
    // Maximized: height is the limiter, grows past 100%.
    expect(uiScaleForSize(2560, 1440, 960), 1.5);
    // Small window: scales down so everything stays visible.
    expect(uiScaleForSize(800, 500, 960), closeTo(500 / 960, 0.001));
    // Narrow but tall: width is the limiter.
    expect(uiScaleForSize(700, 1600, 960), closeTo(700 / 1040, 0.001));
    // Floor and ceiling.
    expect(uiScaleForSize(300, 300, 960), 0.45);
    expect(uiScaleForSize(4000, 3000, 960), 1.6);
  });

  for (final size in [
    const Size(2560, 1440),
    const Size(1700, 1000),
    const Size(1040, 780),
    const Size(800, 500),
  ]) {
    testWidgets('overview fills window at $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const UtilityClosetApp());
      await tester.pump();
      expect(tester.takeException(), isNull);
      final cards = find.byType(Card);
      expect(cards, findsWidgets);
      // Cards stretch to fill the content width (no dead right side).
      final first = tester.getRect(cards.first);
      expect(first.right, greaterThan(size.width - 40));
      expect(first.left, lessThan(size.width * 0.35));
      // Last card ends at the bottom of the window (all visible,
      // no dead bottom, nothing cut off).
      final last = tester.getRect(cards.last);
      expect(last.bottom, lessThanOrEqualTo(size.height + 1));
      expect(last.bottom, greaterThan(size.height - 130));
    });
  }
}
