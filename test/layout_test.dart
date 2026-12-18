import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:utility_closet_flutter/main.dart';

Future<void> pumpAt(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const UtilityClosetApp());
  await tester.pump();
  expect(tester.takeException(), isNull);
}

// The Rust core DLL is absent under flutter test, so operations
// that reach it fail in an isolate and surface a failure dialog.
// That dialog appearing proves the tap reached the control.
Future<void> expectFailureDialog(WidgetTester tester, String title) async {
  for (var i = 0; i < 40; i++) {
    if (find.text(title).evaluate().isNotEmpty) break;
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)));
    await tester.pump();
  }
  expect(find.text(title), findsOneWidget,
      reason: 'tap should have started the operation');
  await tester.tap(find.text('OK'));
  await tester.pump();
}

Future<void> goToTab(WidgetTester tester, String label) async {
  await tester.tap(find.widgetWithText(ListTile, label));
  await tester.pump();
}

void main() {
  test('uniform fit-to-window scale from window size alone', () {
    // Design size (tallest section) = 100%.
    expect(uiScaleForSize(1040, 1000), 1.0);
    // Maximized: height is the limiter, grows past 100%.
    expect(uiScaleForSize(2560, 1440), closeTo(1.44, 0.001));
    // Small window: scales down so everything stays visible.
    expect(uiScaleForSize(800, 500), 0.5);
    // Narrow but tall: width is the limiter.
    expect(uiScaleForSize(700, 1600), closeTo(700 / 1040, 0.001));
    // Floor and ceiling.
    expect(uiScaleForSize(300, 300), 0.45);
    expect(uiScaleForSize(4000, 3000), 1.6);
  });

  for (final size in [
    const Size(2560, 1440),
    const Size(1700, 1000),
    const Size(1040, 780),
    const Size(800, 500),
  ]) {
    testWidgets('overview compact stacked cards at $size', (tester) async {
      await pumpAt(tester, size);
      final cards = find.byType(Card);
      expect(cards, findsWidgets);
      final rects = [
        for (var i = 0; i < cards.evaluate().length; i++)
          tester.getRect(cards.at(i))
      ];
      // getRect reports logical (pre-scale) width/height, so
      // compare against the logical canvas size.
      final scale = uiScaleForSize(size.width, size.height);
      final logicalWidth = size.width / scale;
      final logicalHeight = size.height / scale;
      final sidebarWidth = (logicalWidth * 0.2).clamp(200.0, 320.0);
      // Cards stretch to fill the content width (no dead right side).
      expect(rects.first.width,
          greaterThan(logicalWidth - sidebarWidth - 40));
      // Everything visible: last card centre inside the window.
      final lastCentre = tester.getCenter(cards.last);
      expect(lastCentre.dy, lessThanOrEqualTo(size.height));
      expect(lastCentre.dx, lessThanOrEqualTo(size.width));
      // Compact stacking: fixed 12px spacing, never a spacer
      // spreading cards over the full height. Centres are in
      // physical coordinates, heights in logical ones.
      final centres = [
        for (var i = 0; i < cards.evaluate().length; i++)
          tester.getCenter(cards.at(i))
      ];
      for (var i = 1; i < rects.length; i++) {
        final gap = (centres[i].dy - centres[i - 1].dy) / scale -
            (rects[i].height + rects[i - 1].height) / 2;
        expect(gap, lessThan(40),
            reason: 'gap between card ${i - 1} and $i at $size');
        expect(gap, greaterThanOrEqualTo(0));
      }
      // Cards keep natural height, not stretched tall.
      for (final r in rects) {
        expect(r.height, lessThan(logicalHeight * 0.35));
      }
    });

    // Regression: Transform.scale + OverflowBox painted the
    // scaled UI but rejected taps in the lower/right region when
    // scale < 1, so the Audit button (near the bottom) was dead.
    testWidgets('audit button clickable at $size', (tester) async {
      await pumpAt(tester, size);
      await goToTab(tester, 'Windows Annoyances');
      final audit = find.text('Audit — still in effect?');
      expect(audit, findsOneWidget);
      // The button centre is inside the window.
      final centre = tester.getCenter(audit);
      expect(centre.dy, lessThanOrEqualTo(size.height));
      expect(centre.dx, lessThanOrEqualTo(size.width));
      await tester.tap(audit);
      await tester.pump();
      expect(find.text('Audit: checking registry values…'), findsOneWidget);
      await expectFailureDialog(tester, 'Audit failed');
    });
  }

  testWidgets('same scale on every tab', (tester) async {
    await pumpAt(tester, const Size(1280, 800));
    Rect? first;
    for (final label in navLabels) {
      await goToTab(tester, label);
      final rect = tester.getRect(find.text('Check for updates'));
      first ??= rect;
      expect(rect, first,
          reason: 'sidebar must not rescale on the $label tab');
    }
  });

  for (final size in [const Size(800, 500), const Size(2560, 1440)]) {
    testWidgets('sidebar and overview buttons clickable at $size',
        (tester) async {
      await pumpAt(tester, size);
      // Lower overview card button navigates.
      await tester.tap(find.text('Open Windows Annoyances'));
      await tester.pump();
      expect(find.text('Audit — still in effect?'), findsOneWidget);
      // Sidebar About button (low in the sidebar) opens its dialog.
      await tester.tap(find.text('About'));
      await tester.pumpAndSettle();
      expect(find.text('About Utility Closet'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('About Utility Closet'), findsNothing);
    });
  }

  testWidgets('checkbox and details clickable when scaled down',
      (tester) async {
    await pumpAt(tester, const Size(800, 500));
    await goToTab(tester, 'Windows Annoyances');
    // Details expansion opens and closes.
    await tester.tap(find.text('Details').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Changes what Windows'), findsOneWidget);
    await tester.tap(find.text('Details').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Changes what Windows'), findsNothing);
    // Checkbox toggle reaches its handler.
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    expect(find.text('Force shutdown: applying…'), findsOneWidget);
    await expectFailureDialog(tester, 'Force shutdown failed');
  });

  testWidgets('drive controls clickable when scaled down', (tester) async {
    await pumpAt(tester, const Size(800, 500));
    await goToTab(tester, 'Network Drives & Locations');
    await tester.tap(find.text('Add Drive'));
    await tester.pump();
    expect(find.byType(TextField), findsWidgets);
    await tester.enterText(find.byType(TextField).last, r'\\SERVER\share');
    await tester.pump();
    expect(find.text(r'\\SERVER\share'), findsWidgets);
    // Dropdown opens and selects under the scale transform.
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Location').last);
    await tester.pumpAndSettle();
    expect(find.text('Location'), findsOneWidget);
  });
}
