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
  test('update check delay: jittered, exponential backoff capped', () {
    expect(updateCheckDelay(0, 0.5), const Duration(minutes: 10));
    expect(updateCheckDelay(0, 0).inMinutes, 8);
    expect(updateCheckDelay(0, 1).inMinutes, 12);
    expect(updateCheckDelay(1, 0.5), const Duration(minutes: 10));
    expect(updateCheckDelay(2, 0.5), const Duration(minutes: 20));
    expect(updateCheckDelay(3, 0.5), const Duration(minutes: 40));
    expect(updateCheckDelay(9, 0.5), const Duration(minutes: 60));
  });

  test('quiet restart window Tue-Sat 12:30-21:00 Eastern', () {
    // Thu 2026-12-24 17:30 UTC = 12:30 EST: quiet starts.
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 24, 17, 30)), isTrue);
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 24, 17, 29)), isFalse);
    // 21:00 EST = 02:00 UTC next day: quiet ends.
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 25, 1, 59)), isTrue);
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 25, 2, 0)), isFalse);
    // Sunday 2026-12-27 midday Eastern: not quiet.
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 27, 18, 0)), isFalse);
    // Monday 2026-12-28 midday Eastern: not quiet.
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 28, 18, 0)), isFalse);
    // Saturday 2026-12-26 midday Eastern: quiet.
    expect(inQuietRestartWindow(DateTime.utc(2026, 12, 26, 18, 0)), isTrue);
    // Summer DST: Tue 2026-07-07 16:30 UTC = 12:30 EDT.
    expect(inQuietRestartWindow(DateTime.utc(2026, 7, 7, 16, 30)), isTrue);
    expect(inQuietRestartWindow(DateTime.utc(2026, 7, 7, 15, 30)), isFalse);
  });

  test('staged rollout: server first, others ~1h', () {
    expect(stagedDelayMinutes('fp', 'SERVER-SHAWNR'), 0);
    final d = stagedDelayMinutes('fp', 'DESKTOP-SHAWNR');
    expect(d, greaterThanOrEqualTo(60));
    expect(d, lessThanOrEqualTo(75));
    // Stable per machine+asset.
    expect(stagedDelayMinutes('fp', 'DESKTOP-SHAWNR'), d);
    final at = stagedEligibleAt(
        '2026-12-24T00:00:00Z', 'fp', 'DESKTOP-SHAWNR');
    expect(at, DateTime.utc(2026, 12, 24).add(Duration(minutes: d)));
    expect(stagedEligibleAt('junk', 'fp', 'DESKTOP-SHAWNR'), isNull);
  });

  test('uniform fit-to-window scale from window size alone', () {
    // Design size (tallest section) = 100%.
    expect(uiScaleForSize(1040, 915), 1.0);
    // Maximized: height is the limiter, grows past 100%.
    expect(uiScaleForSize(2560, 1440), closeTo(1440 / 915, 0.001));
    // Small window: scales down so everything stays visible.
    expect(uiScaleForSize(800, 500), closeTo(500 / 915, 0.001));
    // Narrow but tall: width is the limiter.
    expect(uiScaleForSize(700, 1600), closeTo(700 / 1040, 0.001));
    // Floor and ceiling.
    expect(uiScaleForSize(300, 300), 0.38);
    expect(uiScaleForSize(4000, 3000), 2.2);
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
      // Two columns fill the content width (no dead right side),
      // including when maximized and scaled up.
      final maxRight = rects.map((r) => r.right).reduce((a, b) => a > b ? a : b);
      expect(maxRight, greaterThan(size.width - 40));
      expect(rects.first.left, lessThan(size.width * 0.35));
      // Everything visible, and the grid uses a real share of
      // the height instead of huddling in the top third.
      final maxBottom =
          rects.map((r) => r.bottom).reduce((a, b) => a > b ? a : b);
      expect(maxBottom, lessThanOrEqualTo(size.height + 1));
      expect(maxBottom, greaterThan(size.height * 0.38));
      // Cards keep natural height, not stretched tall.
      for (final r in rects) {
        expect(r.height, lessThan(size.height * 0.35));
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

  testWidgets('switch and details clickable when scaled down',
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
    // Switch toggle reaches its handler.
    await tester.tap(find.byType(Switch).first);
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

  testWidgets('annoyances two columns, audit well inside window',
      (tester) async {
    await pumpAt(tester, const Size(2560, 1440));
    await goToTab(tester, 'Windows Annoyances');
    final boxes = find.byType(Switch);
    expect(boxes, findsNWidgets(9));
    final first = tester.getRect(boxes.at(0));
    final tray = tester.getRect(boxes.at(3));
    final startSub = tester.getRect(boxes.at(4));
    final copilot = tester.getRect(boxes.at(6));
    // Second column starts to the right, near the top again.
    expect(copilot.left, greaterThan(first.left + 300));
    expect(copilot.top, lessThan(first.top + 120));
    // Sub-cards stay aligned with the column grid (no indent
    // offset); labels line up with the toggle above them.
    final trayLabel =
        tester.getRect(find.text('Always show all taskbar tray icons'));
    final startLabel =
        tester.getRect(find.text('Start with Windows (minimized to tray)'));
    expect((startLabel.left - trayLabel.left).abs(), lessThan(8));
    expect(startSub.top, greaterThan(tray.top));
    final audit = tester.getCenter(find.text('Audit — still in effect?'));
    expect(audit.dy, lessThan(1440 * 0.9));
  });

  testWidgets('log fills the window height', (tester) async {
    await pumpAt(tester, const Size(2560, 1440));
    await goToTab(tester, 'Log');
    final card = tester.getRect(find.byType(Card).first);
    expect(card.bottom, greaterThan(1440 * 0.9));
    expect(card.bottom, lessThanOrEqualTo(1440 + 1));
  });
}
