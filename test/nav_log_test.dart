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

  group('auditDriftTransitionLine', () {
    test('first audit and unchanged set are quiet', () {
      expect(auditDriftTransitionLine(null, {'a'}), isNull);
      expect(auditDriftTransitionLine({'a', 'b'}, {'b', 'a'}), isNull);
      expect(auditDriftTransitionLine({}, {}), isNull);
    });
    test('new and cleared drift log once, sorted', () {
      final line =
          auditDriftTransitionLine({'b', 'a'}, {'c', 'a', 'd'})!;
      expect(line, contains('newly drifted=c, d'));
      expect(line, contains('cleared=b'));
      expect(line, contains('drifted 2 -> 3'));
    });
    test('all cleared reads as recovery', () {
      final line = auditDriftTransitionLine({'a'}, {})!;
      expect(line, contains('newly drifted=none'));
      expect(line, contains('cleared=a'));
      expect(line, contains('drifted 1 -> 0'));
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
