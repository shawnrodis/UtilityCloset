// Pure helpers for navigation/action/audit outcome logging.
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

/// One line when the audit drift set changes between audits in
/// the same session, or null for the first audit (its per-item
/// lines already say everything) and for an unchanged set.
/// Drift appearing/clearing is the event worth finding in a
/// log; re-running Audit unchanged should not add a summary
/// that looks like news.
String? auditDriftTransitionLine(
    Set<String>? previous, Set<String> current) {
  if (previous == null) return null;
  final newly = current.difference(previous).toList()..sort();
  final cleared = previous.difference(current).toList()..sort();
  if (newly.isEmpty && cleared.isEmpty) return null;
  String fmt(List<String> ids) => ids.isEmpty ? 'none' : ids.join(', ');
  return 'audit drift change: newly drifted=${fmt(newly)} '
      'cleared=${fmt(cleared)} '
      '(drifted ${previous.length} -> ${current.length})';
}
