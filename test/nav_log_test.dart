import 'package:utility_closet_flutter/nav_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('shouldLogNavAction', () {
    test('identical line inside the window is throttled', () {
      expect(
          shouldLogNavAction(
              lastKey: 'nav:log', lastMs: 1000, key: 'nav:log', nowMs: 1500),
          isFalse);
      expect(
          shouldLogNavAction(
              lastKey: 'nav:log', lastMs: 1000, key: 'nav:log', nowMs: 2000),
          isTrue);
    });
    test('a different line always logs', () {
      expect(
          shouldLogNavAction(
              lastKey: 'nav:log',
              lastMs: 1000,
              key: 'nav:repairs',
              nowMs: 1001),
          isTrue);
    });
  });

  group('navMismatchWarning', () {
    test('aligned tables and selection are quiet', () {
      expect(
          navMismatchWarning(
              selectedIndex: 6, navCount: 7, labelCount: 7, iconCount: 7),
          isNull);
    });
    test('label/icon count drift warns', () {
      expect(
          navMismatchWarning(
              selectedIndex: 0, navCount: 7, labelCount: 8, iconCount: 7),
          contains('nav mismatch'));
      expect(
          navMismatchWarning(
              selectedIndex: 0, navCount: 7, labelCount: 7, iconCount: 6),
          contains('nav mismatch'));
    });
    test('out-of-range selection warns', () {
      expect(
          navMismatchWarning(
              selectedIndex: 7, navCount: 7, labelCount: 7, iconCount: 7),
          contains('outside'));
    });
  });
}
