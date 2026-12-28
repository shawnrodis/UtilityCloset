// Pure state for the updater-button lock.
//
// Once an updater action starts (a press, or an automatic check /
// download), every updater button stays disabled with progress
// showing until that action reaches a terminal state. A second
// press while locked is a no-op here, so a double-click cannot
// retrigger a check, download, or install. Unlocking records the
// terminal reason so the UI and log can say why the buttons came
// back.

class UpdaterButtonLock {
  bool _locked = false;
  String _action = '';
  String _progress = '';
  String _terminalReason = '';

  bool get locked => _locked;
  String get action => _action;
  String get progress => _progress;
  String get terminalReason => _terminalReason;

  /// Take the lock for [action]. Returns false, changing nothing,
  /// when an updater action is already in flight.
  bool tryLock(String action, String progress) {
    if (_locked) return false;
    _locked = true;
    _action = action;
    _progress = progress;
    _terminalReason = '';
    return true;
  }

  /// Move a held lock to its next phase (checking -> downloading
  /// -> deferred). No-op when unlocked, so a late progress update
  /// cannot resurrect a finished action.
  void advance(String progress) {
    if (!_locked) return;
    _progress = progress;
  }

  /// Release the lock at a terminal state, recording [reason].
  /// Returns false when the lock was not held.
  bool unlock(String reason) {
    if (!_locked) return false;
    _locked = false;
    _action = '';
    _progress = '';
    _terminalReason = reason;
    return true;
  }
}
