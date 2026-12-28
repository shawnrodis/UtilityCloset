// Pure helpers for navigation/action outcome logging.
//
// Screen enters, button hits, and mismatch warnings go to the
// diagnostics log (already redacted and repeat-throttled
// there); these helpers decide throttling and mismatch so the
// decisions are unit-testable without the widget tree.

/// Identical nav/button lines inside [windowMs] are suppressed
/// (a double-tap or a capture-all sweep should not flood the
/// log); a different line always logs.
bool shouldLogNavAction({
  required String lastKey,
  required int lastMs,
  required String key,
  required int nowMs,
  int windowMs = 1000,
}) {
  if (key != lastKey) return true;
  return nowMs - lastMs >= windowMs;
}

/// Warning text when the navigation tables disagree (a label
/// or icon added without a Nav entry, or an out-of-range
/// selection), or null when they line up. This is the
/// tab/content mismatch that otherwise shows the wrong page
/// under a label with nothing in the log to explain it.
String? navMismatchWarning({
  required int selectedIndex,
  required int navCount,
  required int labelCount,
  required int iconCount,
}) {
  if (labelCount != navCount || iconCount != navCount) {
    return 'nav mismatch: $navCount screens, $labelCount labels, '
        '$iconCount icons';
  }
  if (selectedIndex < 0 || selectedIndex >= navCount) {
    return 'nav mismatch: selected index $selectedIndex '
        'outside 0..${navCount - 1}';
  }
  return null;
}
