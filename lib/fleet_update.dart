// Fleet update presentation + Launching Reality deferral.
//
// Two pure decision pieces, kept out of the widget so they are
// unit-testable without the Rust core or a window:
//
// 1. Update-paused presentation. The persisted failed-install
//    block (per build fingerprint, at most 24 h) is correct, but
//    the log used to repeat the updater lock/unlock pair on
//    every periodic check for the whole pause while the hourly
//    heartbeat only showed the in-session check-failure counter
//    (reset by the blocked branch, so it read 0 throughout).
//    [UpdatePauseState] carries the persisted count/expiry into
//    the heartbeat, and [PauseLogGate] lets the pause be logged
//    once per fingerprint+expiry, with repeat checks quiet.
//
// 2. Launching Reality catalog deferral. Launching Reality
//    publishes state.json under <Documents>/Launching Reality
//    on Windows, and under ~/Library/Application
//    Support/Launching Reality on macOS (Documents there is
//    only a fallback when the new file is missing;
//    LAUNCHING_REALITY_DIR overrides that directory and is
//    exclusive) with a
//    catalog of the fleet's latest releases. When that state is
//    fresh and says this app is current or already owed an
//    update, a background check skips GitHub entirely — the
//    catalog is the authority and the fleet does not check in
//    lockstep. Anything stale, missing, or inconsistent falls
//    back to the standalone GitHub check unchanged. Explicit
//    Check / Reinstall never consult this.

import 'diagnostics.dart' show fingerprintShort;

/// Persisted failed-install pause, as reported by the Rust core
/// (failed_count / failed_blocked_until / failed_fingerprint).
class UpdatePauseState {
  const UpdatePauseState({
    this.fingerprint = '',
    this.failedCount = 0,
    this.blockedUntilEpoch = 0,
  });

  final String fingerprint;
  final int failedCount;

  /// Epoch seconds; 0 means no expiry recorded (a legacy block
  /// gets a bounded expiry stamped by the next check).
  final int blockedUntilEpoch;

  /// Build a state from a Rust response map. Callers only sync
  /// when the map actually carries the fields (a failed check
  /// response does not, and must not clear the last known state).
  factory UpdatePauseState.fromMap(Map<dynamic, dynamic> r) {
    return UpdatePauseState(
      fingerprint: (r['failed_fingerprint'] ?? '').toString(),
      failedCount: (r['failed_count'] as num?)?.toInt() ?? 0,
      blockedUntilEpoch:
          (r['failed_blocked_until'] as num?)?.toInt() ?? 0,
    );
  }

  /// A build pauses after two failed installs, until the block
  /// expires (at most 24 h after it was set).
  bool isPausedAt(DateTime now) {
    if (failedCount < 2) return false;
    if (blockedUntilEpoch == 0) return true;
    return now.millisecondsSinceEpoch ~/ 1000 < blockedUntilEpoch;
  }

  /// Identity of one pause: a re-uploaded build (new
  /// fingerprint) or a renewed expiry is a new pause.
  String get key => '$fingerprint@$blockedUntilEpoch';

  /// Heartbeat fields naming the persisted pause, so an hourly
  /// heartbeat during a pause does not read as "no failures".
  String heartbeatFields(DateTime now) =>
      'update_paused=${isPausedAt(now)} '
      'failed_count=$failedCount '
      'paused_until_epoch=$blockedUntilEpoch '
      'paused_fingerprint=${fingerprintShort(fingerprint)}';
}

/// Logs a pause once per fingerprint+expiry. [shouldLog]
/// returns true the first time a pause is seen and false for
/// every repeat, so the caller can also keep the repeat
/// lock/unlock lines quiet.
class PauseLogGate {
  String _lastKey = '';

  bool shouldLog(UpdatePauseState state) {
    if (state.key == _lastKey) return false;
    _lastKey = state.key;
    return true;
  }
}

/// Freshness bounds for Launching Reality state: the state file
/// itself must have been generated within ~20 minutes and its
/// catalog must have answered successfully within ~30 minutes.
const Duration launchingRealityStateMaxAge = Duration(minutes: 20);
const Duration launchingRealityCatalogMaxAge = Duration(minutes: 30);

/// Small clock-skew allowance for timestamps slightly ahead of
/// this machine's clock; anything further is untrusted.
const Duration _maxClockSkew = Duration(minutes: 5);

/// Outcome of reading Launching Reality state for this app.
class LaunchingRealityDecision {
  const LaunchingRealityDecision({
    required this.defer,
    required this.reason,
    this.updateState = '',
    this.installedVersion = '',
    this.latestVersion = '',
  });

  /// True: skip the background GitHub check this cycle.
  final bool defer;

  /// Short machine-readable reason, for the throttled log line.
  final String reason;
  final String updateState;
  final String installedVersion;
  final String latestVersion;

  /// Throttle identity: a state/latest change logs again, a
  /// republished identical state does not.
  String get logKey => '$updateState@$latestVersion';
}

/// Parse a timestamp that may be ISO-8601 text, epoch seconds,
/// or epoch milliseconds (number or numeric text).
DateTime? parseFleetTimestamp(Object? value) {
  if (value is num) return _fromEpoch(value.toDouble());
  if (value is String) {
    final text = value.trim();
    if (text.isEmpty) return null;
    final numeric = double.tryParse(text);
    if (numeric != null) return _fromEpoch(numeric);
    return DateTime.tryParse(text);
  }
  return null;
}

DateTime? _fromEpoch(double value) {
  if (value <= 0) return null;
  // Epoch milliseconds are ~1.7e12 today, seconds ~1.7e9.
  final millis = value > 1e11 ? value : value * 1000;
  return DateTime.fromMillisecondsSinceEpoch(millis.round());
}

bool _isFresh(DateTime? when, DateTime now, Duration maxAge) {
  if (when == null) return false;
  final age = now.difference(when);
  return age <= maxAge && age >= -_maxClockSkew;
}

String _normalizeName(Object? value) =>
    value.toString().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

List<int> _versionParts(String version) => version
    .trim()
    .replaceAll(RegExp(r'^[vV]'), '')
    .split('.')
    .map((p) =>
        int.tryParse(RegExp(r'^\d+').firstMatch(p)?.group(0) ?? '') ?? 0)
    .toList();

/// Negative/zero/positive like [Comparable.compareTo].
int compareFleetVersions(String a, String b) {
  final x = _versionParts(a);
  final y = _versionParts(b);
  final len = x.length > y.length ? x.length : y.length;
  for (var i = 0; i < len; i++) {
    final xi = i < x.length ? x[i] : 0;
    final yi = i < y.length ? y[i] : 0;
    if (xi != yi) return xi.compareTo(yi);
  }
  return 0;
}

/// Decide whether fresh Launching Reality state lets a
/// background check skip GitHub. [decoded] is the parsed
/// state.json (anything else defers nothing). Defers only when
/// the state is fresh, the catalog is fresh with no stale
/// reason, and this app's entry is consistent with the running
/// build and says current or owed. Every other shape is a
/// standalone check, unchanged.
LaunchingRealityDecision evaluateLaunchingRealityState(
  Object? decoded, {
  required DateTime now,
  required String appVersion,
}) {
  LaunchingRealityDecision no(String reason) =>
      LaunchingRealityDecision(defer: false, reason: reason);

  if (decoded is! Map) return no('no_state');
  if (!_isFresh(parseFleetTimestamp(decoded['generated_at']), now,
      launchingRealityStateMaxAge)) {
    return no('state_stale');
  }
  final catalog = decoded['catalog'];
  if (catalog is! Map) return no('no_catalog');
  final staleReason = catalog['stale_reason'];
  if (staleReason != null &&
      staleReason != false &&
      staleReason.toString().trim().isNotEmpty) {
    return no('catalog_stale');
  }
  if (!_isFresh(parseFleetTimestamp(catalog['last_success_at']), now,
      launchingRealityCatalogMaxAge)) {
    return no('catalog_stale');
  }
  final apps = decoded['apps'];
  if (apps is! List) return no('no_apps');
  Map<dynamic, dynamic>? entry;
  for (final app in apps) {
    if (app is Map &&
        (_normalizeName(app['id']) == 'utilitycloset' ||
            _normalizeName(app['label']) == 'utilitycloset')) {
      entry = app;
      break;
    }
  }
  if (entry == null) return no('app_not_listed');
  final updateState =
      (entry['update_state'] ?? '').toString().trim().toLowerCase();
  final installed = (entry['installed_version'] ?? '')
      .toString()
      .trim()
      .replaceAll(RegExp(r'^[vV]'), '');
  final latest = (entry['latest_version'] ?? '')
      .toString()
      .trim()
      .replaceAll(RegExp(r'^[vV]'), '');
  LaunchingRealityDecision result(bool defer, String reason) =>
      LaunchingRealityDecision(
        defer: defer,
        reason: reason,
        updateState: updateState,
        installedVersion: installed,
        latestVersion: latest,
      );
  if (updateState != 'current' && updateState != 'owed') {
    return result(false, 'state_$updateState');
  }
  // The entry must describe the build actually running; after
  // an update lands, Launching Reality may lag one publish
  // behind, and that window checks standalone.
  if (installed.isEmpty || compareFleetVersions(installed, appVersion) != 0) {
    return result(false, 'installed_mismatch');
  }
  if (latest.isEmpty) return result(false, 'no_latest');
  final latestVsInstalled = compareFleetVersions(latest, installed);
  if (updateState == 'current' && latestVsInstalled != 0) {
    return result(false, 'inconsistent_current');
  }
  if (updateState == 'owed' && latestVsInstalled < 0) {
    return result(false, 'inconsistent_owed');
  }
  return result(true, 'fresh_$updateState');
}

/// Candidate state.json paths, in order. An explicit
/// LAUNCHING_REALITY_DIR replaces the default directory: it may
/// name the state file itself, the directory holding it, or a
/// Documents-style parent holding "Launching Reality". When the
/// override is set there is no fallback to the default — a
/// missing override means no Launching Reality here.
/// Otherwise the macOS Application Support location (passed
/// only on macOS) comes first and Documents is the fallback;
/// on Windows applicationSupportDir is null, so the sole
/// candidate is the Documents path, as before. Callers take
/// the first candidate that exists, so when the Application
/// Support file is present the Documents fallback is never
/// stat'ed (Documents is TCC-protected on macOS).
List<String> launchingRealityStateCandidates({
  String? overrideDir,
  String? applicationSupportDir,
  String? documentsDir,
  String separator = '/',
}) {
  String join(String a, String b) =>
      a.endsWith(separator) ? '$a$b' : '$a$separator$b';
  final override = overrideDir?.trim() ?? '';
  if (override.isNotEmpty) {
    if (override.toLowerCase().endsWith('state.json')) return [override];
    return [
      join(override, 'state.json'),
      join(join(override, 'Launching Reality'), 'state.json'),
    ];
  }
  final candidates = <String>[];
  final applicationSupport = applicationSupportDir?.trim() ?? '';
  if (applicationSupport.isNotEmpty) {
    candidates.add(
        join(join(applicationSupport, 'Launching Reality'), 'state.json'));
  }
  final documents = documentsDir?.trim() ?? '';
  if (documents.isNotEmpty) {
    candidates.add(join(join(documents, 'Launching Reality'), 'state.json'));
  }
  return candidates;
}

/// Throttles the deferral log line: once per state/latest
/// change, then at most hourly while it keeps deferring.
class DeferralLogGate {
  String _lastKey = '';
  DateTime? _lastLoggedAt;

  bool shouldLog(String key, DateTime now) {
    final last = _lastLoggedAt;
    if (key == _lastKey &&
        last != null &&
        now.difference(last) < const Duration(hours: 1)) {
      return false;
    }
    _lastKey = key;
    _lastLoggedAt = now;
    return true;
  }
}

/// Next background check after a deferral: the normal cadence
/// plus up to ~5 minutes of extra jitter, so a fleet deferring
/// on the same catalog does not all re-check in lockstep when
/// the state ages out.
Duration deferredCheckDelay(Duration base, double jitter01) =>
    base + Duration(seconds: (300 * jitter01.clamp(0.0, 1.0)).round());
