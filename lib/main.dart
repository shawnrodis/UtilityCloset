// The Utility Closet — Rust core + Flutter UI, RustDesk-style.
// 1:1 with the egui version as technically possible, 100% same
// functionality: same sidebar sections, labels, buttons, dialogs,
// and behaviours. The logic lives in rust/src/lib.rs and is called
// through lib/rust_bridge.dart (manual C-ABI FFI, NOT
// flutter_rust_bridge codegen). If utility_closet_core.dll is
// missing, RustBridge throws — there is NO Dart fallback, so a
// missing Rust build can never silently become a pure-Dart app.
//
// Sections (egui order): Overview, Network Drives & Locations,
// Printers, Backup & Restore, Repairs, Windows Annoyances, Log.
// Sidebar (210px in egui): heading "Utility Closet", version,
// nav list, "Check for updates" + status, "About".
// Diagnostics: the Log page is mirrored (redacted, rotating,
// always on) to %APPDATA%\UtilityCloset\utilitycloset.log
// (the same file the Rust core panics log to, so one file
// tells the whole story even when the app will not open), so
// tray-resident and crash
// failures can be diagnosed after the fact; Copy Log is on the
// Log page. Uncaught Dart/Flutter errors and Rust panics write
// a timestamped UtilityCloset-crash-<timestamp>.log (version,
// error, stack/backtrace, recent log tail, never overwritten,
// throttled) into the real Downloads folder (Known Folder).
// Window: egui was 1040x780, min 800x500 — Flutter's window size
// is runner-controlled (see workflow notes); the layout below is
// built for that size, scrollable, sidebar fixed at 210px.
// Blacker blue theme: near-black surfaces, charcoal-navy cards,
// cyan accent, grouped cards,
// pill switches (mockup 2026-12-21), whole app.
// Windows-only: no Mac port, by Shawn's standing decision.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'diagnostics.dart';
import 'fleet_update.dart';
import 'rust_bridge.dart';
import 'nav_log.dart';
import 'update_lock.dart';

const String appVersion = '1.2.6';
// Blacker blue theme (mockup 2026-12-21): OLED near-black
// background/sidebar, charcoal-navy cards a step lighter, cyan accent,
// grouped cards, pill switches — applied across the whole app.
const Color teal = Color(0xFF22B8E6); // accent cyan
const Color navyBg = Color(0xFF020407);
const Color navySidebar = Color(0xFF04080E);
const Color navyCard = Color(0xFF0B1726);
const Color navyCardBorder = Color(0xFF1B304A);
const Color navyText = Color(0xFFE8EEF7);
const Color navyMuted = Color(0xFF9FB0C3);

// Fit-to-window scaling: everything stays visible at any window
// size, no scrolling. One uniform scale for every tab, from the
// window size alone: the smaller of the width fit (1040px design
// width) and the height fit (915px — the sidebar; sections are
// laid out in two columns where wide so none is taller). The
// logical canvas is therefore always at least 1040x915, which is
// what the two-column layouts are designed against. Shrinking
// the window scales everything down proportionally, maximizing
// scales it up (ceiling 220%). Switching tabs never rescales.
const double designWidth = 1040;
const double designHeight = 915;

double uiScaleForSize(double width, double height) {
  final wScale = width / designWidth;
  final hScale = height / designHeight;
  return (wScale < hScale ? wScale : hScale).clamp(0.38, 2.2);
}

// --- Automatic updates (fleet standard) ---
// Checked on opening and periodically while open (including
// tray-resident); a found update downloads, verifies, installs
// silently and relaunches with no press. The sidebar button is
// the manual path and bypasses the fullscreen gate (never
// the busy gate). No rollout delay. Failed-install guard: an
// installer that exits 0 without proving the new build landed
// rolls back; a build that fails to land twice stops auto-
// retrying (manual Check/Reinstall still installs it); a landed
// build that crashes before first-launch proof rolls back on
// its next start.

/// Next periodic check: ~10 min after success, exponential
/// backoff 10/20/40/60 min after failures, ±20% jitter either way
/// so a fleet of installs never checks in lockstep.
Duration updateCheckDelay(int failures, double jitter01) {
  final baseMin = failures <= 0
      ? 10
      : (10 << (failures - 1)).clamp(10, 60);
  final factor = 0.8 + 0.4 * jitter01.clamp(0.0, 1.0);
  return Duration(seconds: (baseMin * 60 * factor).round());
}

/// Automatic downloads are paced to this rate so background
/// download/verify stays low-I/O and never disturbs a
/// fullscreen game; manual Check/Reinstall downloads are not
/// paced.
const int autoDownloadBytesPerSecond = 4 * 1024 * 1024;

/// How long to pause after receiving [bytesSoFar] in [elapsed]
/// to hold the automatic download at
/// [autoDownloadBytesPerSecond]. Zero when already at or below
/// the rate (a slow network paces itself).
Duration backgroundPacingDelay({
  required int bytesSoFar,
  required Duration elapsed,
}) {
  if (bytesSoFar <= 0) return Duration.zero;
  final targetMs = bytesSoFar * 1000 ~/ autoDownloadBytesPerSecond;
  final waitMs = targetMs - elapsed.inMilliseconds;
  return waitMs > 0 ? Duration(milliseconds: waitMs) : Duration.zero;
}

// Persistent diagnostics log (lib/diagnostics.dart): mirrors
// the Log page, redacted, rotating, always on.
final DiagnosticsLog diag = DiagnosticsLog();
final DateTime _sessionStartedAt = DateTime.now();

/// Session-end marker: a session start with no matching end
/// means crash/kill/power loss.
void _sessionEnd(String reason) {
  diag.log('session end: reason=$reason '
      'uptime=${DateTime.now().difference(_sessionStartedAt).inSeconds}s');
  diag.flush();
}

/// GPU name + driver via WMI, fire-and-forget after startup:
/// Flutter does not expose its rendering adapter, and display
/// reports need the GPU. The PowerShell spawn lives in the Rust
/// core (CREATE_NO_WINDOW) — a Dart-side powershell.exe spawn
/// cannot request that flag and can flash a console. Failure
/// logs the exit/error code; the spawn pid/mode are logged.
Future<void> _logGpu() async {
  try {
    final r = await RustBridge.gpuInfo();
    final lines = (r['lines'] is List)
        ? (r['lines'] as List).map((l) => l.toString()).toList()
        : const <String>[];
    // The Rust core already logged this spawn in full
    // (pid/exe/args/flags/parent context).
    if (r['ok'] == true && lines.isNotEmpty) {
      diag.log('gpu: ${lines.join('; ')}');
    } else {
      diag.log('gpu: probe failed exit_code=${r['exit_code']}');
    }
  } catch (e) {
    diag.log('gpu: probe failed error=$e');
  }
  diag.flush();
}

/// CMD-origin instrumentation for Dart-side spawns (the Rust
/// core logs its own spawns the same way): timestamp comes
/// from the diagnostics log line itself; this records app,
/// child pid, exe basename, redacted/sanitized args, creation
/// flags, and parent context. Dart cannot request
/// CREATE_NO_WINDOW, so Dart only spawns user-visible GUI
/// targets (browser via rundll32, Explorer) — every console
/// tool spawn lives in the Rust core, hidden. URL args are
/// logged without their query (Send log's URL carries the log
/// itself).
void _spawnLog(String exe, List<String> args, int childPid, String context) {
  String scrub(String a) {
    var out = a;
    final q = out.indexOf('?');
    if (q > 0 && out.contains('://')) out = '${out.substring(0, q)}?<redacted>';
    out = sanitizeLogLine(out);
    return out.length > 200 ? '${out.substring(0, 200)}…' : out;
  }

  diag.log('spawn: app=UtilityCloset pid=$childPid exe=${p.basename(exe)} '
      'args=${args.map(scrub).toList()} '
      'flags=none(0x00000000) user-visible GUI '
      'parent=UtilityCloset parent_pid=$pid context=$context');
}

final CrashThrottle _crashThrottle = CrashThrottle();

File _diagnosticsFile() {
  final appdata = Platform.environment['APPDATA'];
  if (appdata != null && appdata.isNotEmpty) {
    return File(
        p.join(appdata, 'UtilityCloset', 'utilitycloset.log'));
  }
  return File(p.join(Directory.systemTemp.path, 'utilitycloset.log'));
}

/// One-time move of the old Dart-only log name onto the
/// unified utilitycloset.log, so history is not orphaned.
void _migrateDiagnosticsFile() {
  try {
    final current = _diagnosticsFile();
    if (current.existsSync()) return;
    final legacy = File(p.join(
        current.parent.path, 'utilitycloset-diagnostics.log'));
    if (legacy.existsSync()) {
      current.parent.createSync(recursive: true);
      legacy.renameSync(current.path);
    }
  } catch (_) {}
}

/// Real Downloads folder: the Rust core's
/// SHGetKnownFolderPath(FOLDERID_Downloads), so a redirected
/// Downloads is honoured with no reg.exe spawn (a Dart spawn
/// cannot request CREATE_NO_WINDOW and can flash a console).
/// Falls back to the environment-based resolution if the core
/// is unavailable.
Directory _realDownloadsDir() {
  try {
    final path = RustBridge.downloadsDirSync();
    if (path.isNotEmpty) return Directory(path);
  } catch (_) {}
  return resolveDownloadsDir();
}

void _initDiagnostics() {
  try {
    _migrateDiagnosticsFile();
    diag.init(_diagnosticsFile(), loggingEnabled: true);
    RustBridge.setCrashContext(_realDownloadsDir().path, diag.path);
  } catch (_) {}
}

void _reportCrash(String kind, Object error, StackTrace? stack) {
  try {
    final signature = '$kind:${error.runtimeType}:$error';
    if (!_crashThrottle.allow(
        signature.length > 200 ? signature.substring(0, 200) : signature,
        DateTime.now())) {
      return;
    }
    diag.flush();
    final tail = diag.tail();
    final file = writeCrashReport(
      dir: _realDownloadsDir(),
      appName: 'UtilityCloset',
      version: appVersion,
      kind: kind,
      error: error,
      stack: stack,
      logTail: tail,
      healthSummary: healthSummaryLine(
        version: appVersion,
        os: '${Platform.operatingSystem} '
            '${Platform.operatingSystemVersion}',
        uptime: DateTime.now().difference(_sessionStartedAt),
        updateState: 'unknown (crash handler)',
        recentErrors: countRecentErrors(tail),
      ),
    );
    diag.log(file != null
        ? 'crash report written to Downloads: '
            '${p.basename(file.path)} ($kind: $error)'
        : 'crash ($kind: $error); crash report could not be written');
    diag.flush();
  } catch (_) {}
}

void _installCrashHandlers() {
  FlutterError.onError = (details) {
    _reportCrash('flutter error', details.exception, details.stack);
    FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    _reportCrash('uncaught error', error, stack);
    return true;
  };
}

bool startMinimizedToTray = false;
// True when this start is the first launch of a landed update
// and first-launch proof is owed once startup completes.
bool firstLaunchProofPending = false;
void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  _installCrashHandlers();
  _initDiagnostics();
  runZonedGuarded(() => _mainInner(args), (error, stack) {
    _reportCrash('uncaught zone error', error, stack);
  });
}

void _mainInner(List<String> args) {
  // Native update/rollback helper: this process is a temp copy
  // of the app spawned hidden (CREATE_NO_WINDOW, no batch file)
  // to outlive the app while the installer replaces it. It must
  // not claim the single instance, reconcile, or show UI — it
  // runs the helper in the Rust core and exits. The relaunched
  // app is a fresh process in the install folder.
  final helperIdx = args.indexOf('--update-helper');
  if (helperIdx >= 0 && helperIdx + 1 < args.length) {
    final configPath = args[helperIdx + 1];
    final helperSw = Stopwatch()..start();
    diag.log('helper start: app=UtilityCloset pid=$pid '
        'exe=${p.basename(Platform.resolvedExecutable)} '
        'args=[--update-helper, ${p.basename(configPath)}] '
        'flags=CREATE_NO_WINDOW(0x08000000) '
        'parent=UtilityCloset context=update helper (native temp copy, no batch)');
    diag.flush();
    try {
      final r = RustBridge.runUpdateHelperSync(configPath);
      if (r['log'] is List) {
        for (final line in r['log'] as List) {
          diag.log('update helper: $line');
        }
      }
      diag.log('helper exit: app=UtilityCloset pid=$pid code=0 '
          'ok=${r['ok']} installer_pid=${r['installer_pid']} '
          'relaunch_pid=${r['relaunch_pid']} '
          'duration_ms=${helperSw.elapsedMilliseconds} '
          'context=update helper');
      _sessionEnd('update-helper');
      exit(0);
    } catch (e, st) {
      diag.log('helper exit: app=UtilityCloset pid=$pid code=1 '
          'error=$e duration_ms=${helperSw.elapsedMilliseconds} '
          'context=update helper');
      _reportCrash('update helper failure', e, st);
      _sessionEnd('update-helper-failed');
      exit(1);
    }
  }
  startMinimizedToTray = args.contains('--tray');
  diag.log('session start: Utility Closet v$appVersion pid=$pid '
      'on ${Platform.operatingSystem} '
      '${Platform.operatingSystemVersion}, '
      'exe ${p.basename(Platform.resolvedExecutable)}, '
      'locale ${Platform.localeName}, '
      'arch=${Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'unknown'} '
      'hidden=$startMinimizedToTray '
      'elevated=admin-manifest '
      '${Platform.numberOfProcessors} cpu(s), '
      '${startMinimizedToTray ? '--tray' : 'window'} launch');
  diag.flush();
  // One instance only: a second launch focuses the running
  // window (a --tray launch exits quietly) instead of opening
  // another copy with its own tray icon.
  if (!RustBridge.claimSingleInstance(tray: startMinimizedToTray)) {
    diag.log('second launch: existing instance focused');
    _sessionEnd('second-launch');
    exit(0);
  }
  // Reconcile any pending update before the UI starts, so a
  // crash anywhere in startup counts as the unproven first
  // launch. A second start with no proof means the landed build
  // crashed: the Rust core has spawned the rollback helper
  // (restore backup, relaunch old build), so exit and let it.
  // If the helper could not spawn, keep running this build —
  // the pending record is cleared and the build is blocked from
  // automatic reinstall, so nothing loops.
  try {
    final r = RustBridge.reconcileUpdateSync(appVersion,
        relaunchTray: startMinimizedToTray);
    if (r['action'] == 'rollback' && r['spawned'] == true) {
      diag.log('update: landed build crashed before first-launch '
          'proof; rollback helper spawned pid=${r['pid']} '
          'mode=${r['mode']}');
      _sessionEnd('update-rollback');
      exit(0);
    }
    if (r['action'] != null && r['action'] != 'none') {
      diag.log('update reconcile: ${r['action']}');
    }
    firstLaunchProofPending = r['action'] == 'awaiting_proof';
  } catch (e) {
    diag.log('update reconcile failed (continuing): $e');
    // Reconcile must never stop the app opening; the update
    // check reconciles again (once-per-process guard in Rust).
  }
  runApp(const UtilityClosetApp());
}

class UtilityClosetApp extends StatelessWidget {
  const UtilityClosetApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: teal,
      brightness: Brightness.dark,
    ).copyWith(
      primary: teal,
      surface: navyCard,
      onSurface: navyText,
      surfaceContainerLowest: navyBg,
      surfaceContainerLow: navySidebar,
      surfaceContainer: navyCard,
      surfaceContainerHigh: const Color(0xFF132A42),
      outline: navyCardBorder,
      outlineVariant: navyCardBorder,
    );
    return MaterialApp(
      title: 'Utility Closet',
      theme: ThemeData(
        colorScheme: scheme,
        useMaterial3: true,
        scaffoldBackgroundColor: navyBg,
        canvasColor: navyBg,
        cardTheme: CardThemeData(
          color: navyCard,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: navyCardBorder),
          ),
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith(
              (states) => Colors.white),
          trackColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected)
                  ? teal
                  : const Color(0xFF1C2E44)),
          trackOutlineColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected)
                  ? teal
                  : navyCardBorder),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF10273D),
            foregroundColor: const Color(0xFF7FD4F2),
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(999),
              side: const BorderSide(color: navyCardBorder),
            ),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF0E7FB8),
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999)),
          ),
        ),
        listTileTheme: const ListTileThemeData(
          dense: true,
          visualDensity: VisualDensity(horizontal: 0, vertical: -2),
          contentPadding: EdgeInsets.symmetric(horizontal: 12),
          titleTextStyle: TextStyle(fontSize: 13.5, color: navyText),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(foregroundColor: teal),
        ),
        dividerTheme: const DividerThemeData(color: navyCardBorder),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: navySidebar,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: navyCardBorder),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: navyCardBorder),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: teal),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: navyCard,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14)),
        ),
        progressIndicatorTheme:
            const ProgressIndicatorThemeData(color: teal),
        textTheme: const TextTheme(
          bodyMedium: TextStyle(color: navyText, fontSize: 14, height: 1.4),
          bodySmall: TextStyle(color: navyMuted, fontSize: 12.5, height: 1.4),
        ),
      ),
      themeMode: ThemeMode.dark,
      home: const ClosetHome(),
    );
  }
}

class DriveRowData {
  String kind; // 'drive' or 'location'
  String label;
  String path;
  // Controllers persist across rebuilds (creating a controller in
  // build() would reset the cursor on every log/state update).
  late final TextEditingController labelCtrl;
  late final TextEditingController pathCtrl;
  DriveRowData({required this.kind, required this.label, required this.path}) {
    labelCtrl = TextEditingController(text: label);
    pathCtrl = TextEditingController(text: path);
  }
  Map<String, dynamic> toJson() => {'kind': kind, 'label': label, 'path': path};
  static DriveRowData fromJson(Map<String, dynamic> j) => DriveRowData(
        kind: (j['kind'] ?? 'drive').toString(),
        label: (j['label'] ?? j['letter'] ?? '').toString(),
        path: (j['path'] ?? '').toString(),
      );
}

enum Nav { overview, drives, printers, backup, repairs, annoyances, log }

const navIcons = [
  Icons.dashboard_outlined,
  Icons.storage_outlined,
  Icons.print_outlined,
  Icons.backup_outlined,
  Icons.build_outlined,
  Icons.tune_outlined,
  Icons.receipt_long_outlined,
];

const navLabels = [
  'Overview',
  'Network Drives & Locations',
  'Printers',
  'Backup & Restore',
  'Repairs',
  'Windows Annoyances',
  'Log',
];

class ClosetHome extends StatefulWidget {
  const ClosetHome({super.key});
  @override
  State<ClosetHome> createState() => _ClosetHomeState();
}

class _ClosetHomeState extends State<ClosetHome>
    with WidgetsBindingObserver {
  Nav _nav = Nav.overview;
  String _lastNavLogKey = '';
  int _lastNavLogMs = 0;
  // Drift set from the last Audit this session, so a change
  // (new drift / cleared) logs one transition line.
  Set<String>? _lastAuditDrift;
  List<DriveRowData> _drives = [];
  List<String> _printerRows = [''];
  int _printerVersion = 0;
  List<String> _printers = [];
  int? _selectedPrinter;
  String _monitorsText = '';
  bool _forcedShutdown = false;
  bool _instantClose = false;
  bool _welcome = true;
  bool _trayAll = false;
  bool _copilot = true;
  bool _classicMenu = false;
  bool _startWithWindows = false;
  bool _closeToTray = false;
  bool _hideShortcutArrows = false;
  Timer? _trayPoll;
  Timer? _watchTimer;
  Timer? _heartbeatTimer;
  Timer? _stallTimer;
  final StallWatchdog _stallWatchdog = StallWatchdog();
  String _backupPath = '';
  String _log = '';
  // Diagnostics status line: always present in the sidebar.
  String _updateStatus = 'Auto-update: on';
  Map<String, dynamic>? _updateInfo;
  bool _updateDownloading = false;
  double _updateProgress = 0;
  Timer? _updateTimer;
  Timer? _deferTimer;
  int _updateFailures = 0;
  bool _updateChecking = false;
  // Updater buttons lock from the first press (or the start of
  // an automatic check/download) until a terminal state; the
  // lock records progress and the terminal unlock reason.
  final UpdaterButtonLock _updateLock = UpdaterButtonLock();
  bool get _updaterLocked =>
      _updateLock.locked || _updateChecking || _updateDownloading;
  bool _manualInstallPending = false;
  bool _windowVisible = true;
  bool _foregroundFullscreen = false;
  Map<String, dynamic>? _changelog;
  String _stagedInstaller = '';
  String _stagedFingerprint = '';
  String _lastDeferReason = '';
  // Persisted failed-install pause (Rust state), surfaced in
  // the heartbeat; the gate logs each pause once and keeps
  // repeat periodic checks quiet. _updateFailures stays the
  // in-session check-failure counter driving backoff only.
  UpdatePauseState _pauseState = const UpdatePauseState();
  final PauseLogGate _pauseLogGate = PauseLogGate();
  final DeferralLogGate _lrLogGate = DeferralLogGate();
  DateTime? _lastCheckAt;
  final _rng = Random();
  // Manual fallback after a failed download/verify/launch: the
  // downloaded installer (if any) and the releases page stay one
  // click away instead of stranding the user.
  String _updateFallbackInstaller = '';
  String _updateFallbackPage = '';
  bool _busy = false;
  bool _suppressDone = false;
  String? _progressLabel;
  double? _progressValue;
  bool _started = false;
  final _shotKey = GlobalKey();
  final _contentScroll = ScrollController();
  final _logScroll = ScrollController();
  bool _capturing = false;
  String _shotStatus = '';

  String _lastDisplayLog = '';
  DateTime _lastDisplayLogAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _logDisplay(String why) {
    try {
      final view = ui.PlatformDispatcher.instance.views.first;
      final logical = view.physicalSize / view.devicePixelRatio;
      final line = 'display ($why): '
          '${logical.width.round()}x${logical.height.round()} logical, '
          '${view.physicalSize.width.round()}x'
          '${view.physicalSize.height.round()} physical, '
          'dpr ${view.devicePixelRatio.toStringAsFixed(2)}, '
          'ui scale ${uiScaleForSize(logical.width, logical.height).toStringAsFixed(2)}';
      final now = DateTime.now();
      if (line == _lastDisplayLog ||
          now.difference(_lastDisplayLogAt) <
              const Duration(seconds: 5)) {
        return;
      }
      _lastDisplayLog = line;
      _lastDisplayLogAt = now;
      diag.log(line);
    } catch (_) {}
  }

  @override
  void didChangeMetrics() => _logDisplay('metrics changed');

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    diag.log('lifecycle: ${state.name}');
    diag.flush();
    if (state == AppLifecycleState.resumed) _logDisplay('resumed');
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Hourly heartbeat: a long tray-resident session with no
    // transitions still proves the app is alive and names its
    // state, so a silent stretch is not mistaken for a wedge.
    _heartbeatTimer =
        Timer.periodic(const Duration(hours: 1), (_) {
      diag.log('heartbeat uptime_s='
          '${DateTime.now().difference(_sessionStartedAt).inSeconds} '
          'window_visible=$_windowVisible tray_all=$_trayAll '
          'update_failures=$_updateFailures '
          '${_pauseState.heartbeatFields(DateTime.now())} '
          'update_checking=$_updateChecking');
      diag.flush();
    });
    // UI stall watchdog: a 500 ms timer on the UI isolate
    // ticks late only when the isolate was blocked >2 s (or
    // the machine slept); deduped to one line a minute with
    // a suppressed count. Frame callbacks cannot do this —
    // an idle/tray-hidden window produces no frames.
    _stallTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final stall =
          _stallWatchdog.tick(DateTime.now().millisecondsSinceEpoch);
      if (stall != null) {
        diag.log('ui stall watchdog: ui isolate unresponsive '
            '~${(stall.$1 / 1000).toStringAsFixed(1)}s between '
            '500ms ticks (sleep/hibernate can look like this)'
            '${stall.$2 > 0 ? '; ${stall.$2} more stall(s) suppressed in the last minute' : ''}');
        diag.flush();
      }
    });
    _startup();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sessionEnd('window-closing');
    _trayPoll?.cancel();
    _watchTimer?.cancel();
    _heartbeatTimer?.cancel();
    _stallTimer?.cancel();
    _updateTimer?.cancel();
    _deferTimer?.cancel();
    super.dispose();
  }

  String _ts() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(n.hour)}:${p(n.minute)}:${p(n.second)}';
  }

  // Navigation/action outcome logging: screen enter, button
  // hit, and tab/content mismatch warnings, throttled so a
  // double-tap or capture sweep cannot flood the log. Lines go
  // through diag.log, which redacts paths/hosts and throttles
  // identical repeats again.
  void _navActionLog(String key, String line) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!shouldLogNavAction(
        lastKey: _lastNavLogKey,
        lastMs: _lastNavLogMs,
        key: key,
        nowMs: nowMs)) {
      return;
    }
    _lastNavLogKey = key;
    _lastNavLogMs = nowMs;
    diag.log(line);
  }

  void _selectNav(int index, String source) {
    final warning = navMismatchWarning(
        selectedIndex: index,
        navCount: Nav.values.length,
        labelCount: navLabels.length,
        iconCount: navIcons.length);
    if (warning != null) {
      diag.log('WARNING: $warning (source=$source)');
      return;
    }
    final from = navLabels[Nav.values.indexOf(_nav)];
    final to = navLabels[index];
    _navActionLog('nav:$to', 'nav enter: $from -> $to (source=$source)');
    setState(() => _nav = Nav.values[index]);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final shown = Nav.values.indexOf(_nav);
      if (shown != index) {
        diag.log('WARNING: nav mismatch: selected $to but '
            '${navLabels[shown]} is showing (source=$source)');
      }
    });
  }

  void _buttonHit(String name) {
    _navActionLog('button:$name',
        'button hit: $name (screen=${navLabels[Nav.values.indexOf(_nav)]})');
  }

  void _logLine(String msg) => _logLines([msg]);

  // Batched: one setState for a whole batch of lines instead of
  // one full rebuild per line.
  void _logLines(dynamic logs) {
    if (logs is! List) return;
    final lines = [
      for (final l in logs)
        if (l.toString().isNotEmpty) l.toString()
    ];
    if (lines.isEmpty) return;
    for (final l in lines) {
      diag.log(l);
    }
    final wasNearBottom = !_logScroll.hasClients ||
        _logScroll.position.maxScrollExtent - _logScroll.offset < 120;
    final ts = _ts();
    setState(() {
      _log += lines.map((l) => '[$ts] $l\n').join();
      if (_log.length > 49152) {
        final cut = _log.length - 32768;
        final pos = _log.indexOf('\n', cut);
        if (pos >= 0) _log = _log.substring(pos + 1);
      }
    });
    // Log page refreshes live: follow new lines when already
    // near the bottom (don't yank the view while reading up).
    if (wasNearBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_logScroll.hasClients) {
          _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
        }
      });
    }
  }

  Future<void> _startup() async {
    final startupSw = Stopwatch()..start();
    try {
      // Independent startup reads run concurrently instead of
      // queueing behind each other: toggle states, printer list,
      // and drive detection (config, then existing mappings).
      // Results are still applied and logged in the same order.
      // Per-read timings land in the started line below, so a
      // slow startup names which read was slow instead of
      // only the total.
      var statesMs = -1, printersMs = -1, drivesMs = -1;
      final statesF = RustBridge.getStates().then((v) {
        statesMs = startupSw.elapsedMilliseconds;
        return v;
      });
      final printersF = RustBridge.refreshPrinters().then((v) {
        printersMs = startupSw.elapsedMilliseconds;
        return v;
      });
      final drivesF = () async {
        final drivesRaw = await RustBridge.loadConfig();
        final drives = drivesRaw
            .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
            .toList();
        final existing = await RustBridge.loadExisting(drives);
        drivesMs = startupSw.elapsedMilliseconds;
        return (drives, existing);
      }();
      // ignore(): if one read fails first, the others must not
      // surface as unhandled async errors; awaiting them below
      // still throws into the catch.
      statesF.ignore();
      printersF.ignore();
      drivesF.ignore();
      final states = await statesF;
      final (drives, existing) = await drivesF;
      setState(() {
        _forcedShutdown = states['forced_shutdown'] == true;
        _instantClose = states['instant_close_frozen'] == true;
        _welcome = states['welcome_experience_on'] != false;
        _trayAll = states['show_all_tray_icons'] == true;
        _copilot = states['copilot_enabled'] != false;
        _classicMenu = states['classic_context_menu'] == true;
        _startWithWindows = states['start_with_windows'] == true;
        _closeToTray = states['close_to_tray'] == true;
        _hideShortcutArrows = states['hide_shortcut_arrows'] == true;
        _backupPath = (states['backup_file_path'] ?? '').toString();
        _windowVisible = !startMinimizedToTray;
        _drives = drives;
      });
      // Auto-detect on launch, like egui: drives/locations this PC
      // already has, whether or not the app configured them.
      _logLines(existing['log']);
      if (existing['drives'] is List) {
        setState(() {
          _drives = (existing['drives'] as List)
              .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
              .toList();
        });
      }
      final pr = await printersF;
      _logLines(pr['log']);
      if (pr['printers'] is List) {
        setState(() {
          _printers =
              (pr['printers'] as List).map((e) => e.toString()).toList();
          _selectedPrinter = null;
        });
      }
      if (_drives.isEmpty) {
        setState(() {
          _drives = [DriveRowData(kind: 'drive', label: 'X', path: '')];
        });
      }
      _logLine('Utility Closet started '
          '(${states['elevated'] == true ? 'elevated/Administrator' : 'NOT elevated'}; '
          '${_drives.length} drive/location row(s), '
          '${_printers.length} printer(s) detected; '
          'startup reads ${startupSw.elapsedMilliseconds} ms '
          'states_ms=$statesMs printers_ms=$printersMs '
          'drives_ms=$drivesMs).');
      _logDisplay('startup');
      diag.flush();
      unawaited(_logGpu());
      await Future.wait([_initTray(), _loadChangelog()]);
      // Startup completed on this build: if it just landed from
      // an update, that is its first-launch proof — record it,
      // arm the changelog, drop the rollback backup. A crash
      // before this point would have rolled back on next start.
      if (firstLaunchProofPending) {
        firstLaunchProofPending = false;
        try {
          final r = await RustBridge.proveFirstLaunch(appVersion);
          if (r['changelog'] is Map) {
            setState(() => _changelog =
                Map<String, dynamic>.from(r['changelog'] as Map));
          }
          _syncPauseState(r);
          final last = (r['last_result'] ?? '').toString();
          if (r['ok'] == true && last.isNotEmpty) {
            _logLine('Update: $last (first launch proven).');
          }
        } catch (_) {}
      }
      // Check on opening, then periodically while open (tray
      // resident included) with jitter/backoff — see
      // _scheduleNextCheck. A found update installs itself.
      _checkUpdates(silent: true, trigger: 'opening');
    } catch (e, st) {
      _logLine('Startup failed after ${startupSw.elapsedMilliseconds} ms: $e');
      // Only when diagnostics was initialised (real launch,
      // not a widget test pumping the app without main()).
      if (diag.path.isNotEmpty) _reportCrash('startup failure', e, st);
    }
    setState(() => _started = true);
  }

  Future<void> _initTray() async {
    try {
      final r = await RustBridge.trayStart(
          closeToTray: _closeToTray, hide: startMinimizedToTray);
      _logLines(r['log']);
      if (startMinimizedToTray) {
        _logLine('Started minimized to tray (--tray).');
      }
    } catch (e) {
      _logLine('ERROR: tray icon failed to start: $e');
    }
    _trayPoll?.cancel();
    // Synchronous poll: an isolate spawn every 700 ms cost more
    // CPU than the poll itself (see RustBridge.trayPollSync).
    _trayPoll = Timer.periodic(const Duration(milliseconds: 700), (_) {
      try {
        final r = RustBridge.trayPollSync();
        _logLines(r['log']);
        if (r['window_visible'] is bool &&
            r['window_visible'] != _windowVisible) {
          _windowVisible = r['window_visible'] as bool;
          diag.log('window ${_windowVisible ? 'shown' : 'hidden (tray)'}');
        }
        final fullscreen = r['foreground_fullscreen'] == true;
        if (fullscreen != _foregroundFullscreen) {
          _foregroundFullscreen = fullscreen;
          diag.log('foreground fullscreen: $fullscreen');
        }
        if (r['event'] == 'quit') {
          _sessionEnd('tray-quit');
          exit(0);
        }
        // Reopening from the tray counts as an opening: re-check
        // for updates so a patch published while hidden is
        // noticed (throttled so repeated opens don't hammer
        // GitHub).
        if (r['event'] == 'open') {
          diag.log('opened from tray');
          _windowVisible = true;
          final last = _lastCheckAt;
          if (last == null ||
              DateTime.now().difference(last) >
                  const Duration(seconds: 60)) {
            _checkUpdates(silent: true, trigger: 'tray open');
          }
        }
      } catch (e) {
        diag.log('tray poll failed: $e');
      }
    });
    _watchTimer?.cancel();
    _watchTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (!_trayAll) return;
      try {
        final r = await RustBridge.watchTray();
        _logLines(r['log']);
      } catch (e) {
        diag.log('tray watcher failed: $e');
      }
    });
  }

  Future<void> _toggleStartWithWindows(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Start with Windows: applying…', 0.5);
        final r = await RustBridge.applyStartWithWindows(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _startWithWindows = on);
        } else {
          await _surfaceFailure('Start with Windows failed',
              'The HKCU Run entry could not be ${on ? 'created' : 'removed'}, so the toggle was left unchanged. Check the Log for detail.');
        }
      }, label: 'Start with Windows');

  Future<void> _toggleCloseToTray(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Close minimizes to tray: applying…', 0.5);
        final r = await RustBridge.applyCloseToTray(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _closeToTray = on);
        } else {
          await _surfaceFailure('Close to tray failed',
              'The setting could not be applied, so the toggle was left unchanged.');
        }
      }, label: 'Close minimizes to tray');

  Future<void> _toggleHideShortcutArrows(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Shortcut arrows: applying…', 0.5);
        final r = await RustBridge.applyHideShortcutArrows(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _hideShortcutArrows = on);
          await _promptRestartExplorer(on
              ? 'Shortcut arrows are hidden.'
              : 'Shortcut arrows are back.');
        } else {
          await _surfaceFailure('Shortcut arrows failed',
              'The registry change did not succeed, so the toggle was left unchanged. Check the Log for detail.');
        }
      }, label: 'Shortcut arrows');

  // Checked on every opening and periodically while open
  // (silent, automatic) and from the sidebar button (manual,
  // bypasses the fullscreen gate). The Rust core compares
  // the latest release version and the asset fingerprint
  // (name|size|updated_at|digest) against the installed asset,
  // so a same-version patched build is installed too. No press
  // is required and no dismissal blocks an automatic update;
  // only the post-update changelog note is dismissible.
  // Failures go to the status line and Log, never a dialog.
  String _clock(DateTime t) {
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(t.hour)}:${p(t.minute)}';
  }

  void _diag(String msg) {
    if (mounted) setState(() => _updateStatus = msg);
  }

  // Take the updater-button lock before any async work starts,
  // so the buttons disable in the same frame as the press and a
  // double-click lands on a disabled button (and, belt and
  // braces, on this guard). False means already in flight.
  bool _lockUpdater(String action, String progress,
      {bool quiet = false}) {
    if (!_updateLock.tryLock(action, progress)) {
      diag.log('updater press deduped: $action while '
          '${_updateLock.action} in progress');
      return false;
    }
    // Quiet for a repeat periodic check during a known
    // failed-install pause: the pause was logged once when it
    // was first seen, and the lock/unlock pair must not repeat
    // every check for the whole pause.
    if (!quiet) diag.log('updater buttons locked: $action');
    if (mounted) setState(() {});
    return true;
  }

  void _advanceUpdater(String progress) {
    _updateLock.advance(progress);
    if (mounted) setState(() {});
  }

  // Terminal state: buttons come back and the reason is shown
  // in the status line and logged (quiet only for repeat
  // checks during an already-logged pause).
  void _unlockUpdater(String reason, {bool quiet = false}) {
    if (_updateLock.unlock(reason)) {
      if (!quiet) diag.log('updater buttons unlocked: $reason');
      if (mounted) setState(() {});
      // A periodic timer that fired while locked was deduped
      // without rescheduling; restart the cadence here.
      _scheduleNextCheck();
    }
  }

  void _scheduleNextCheck() {
    _updateTimer?.cancel();
    if (_updateDownloading || _updateLock.locked) return;
    _updateTimer = Timer(
        updateCheckDelay(_updateFailures, _rng.nextDouble()),
        () => _checkUpdates(silent: true));
  }

  // Sync the persisted pause from a Rust response that carries
  // it. A failed check response does not, and must not clear
  // the last known pause.
  void _syncPauseState(Map<String, dynamic> r) {
    if (r.containsKey('failed_count')) {
      _pauseState = UpdatePauseState.fromMap(r);
    }
  }

  // Launching Reality catalog deferral for background checks:
  // fresh fleet state saying this app is current or already
  // owed an update skips GitHub this cycle (throttled log,
  // next check jittered). Anything else — no Launching
  // Reality, stale state, an inconsistent entry — returns
  // false and the standalone check runs unchanged. Explicit
  // Check / Reinstall never come through here.
  Future<bool> _deferToLaunchingReality(String trigger) async {
    try {
      final override = Platform.environment['LAUNCHING_REALITY_DIR'];
      String? documents;
      String? applicationSupport;
      if (override == null || override.trim().isEmpty) {
        try {
          documents = RustBridge.documentsDirSync();
        } catch (_) {}
        if (documents == null || documents.isEmpty) {
          final home = Platform.environment[
              Platform.isWindows ? 'USERPROFILE' : 'HOME'];
          if (home != null && home.isNotEmpty) {
            documents = p.join(home, 'Documents');
          }
        }
        // Launching Reality moved its macOS state to
        // Application Support (Documents is TCC-protected);
        // that candidate goes first there, Documents only as
        // fallback. Windows stays Documents-only.
        if (Platform.isMacOS) {
          final home = Platform.environment['HOME'];
          if (home != null && home.isNotEmpty) {
            applicationSupport =
                p.join(home, 'Library', 'Application Support');
          }
        }
      }
      final candidates = launchingRealityStateCandidates(
        overrideDir: override,
        applicationSupportDir: applicationSupport,
        documentsDir: documents,
        separator: Platform.pathSeparator,
      );
      Object? decoded;
      for (final path in candidates) {
        final file = File(path);
        if (await file.exists()) {
          decoded = jsonDecode(await file.readAsString());
          break;
        }
      }
      if (decoded == null) return false;
      final now = DateTime.now();
      final decision = evaluateLaunchingRealityState(decoded,
          now: now, appVersion: appVersion);
      if (!decision.defer) return false;
      // A manual check may have started while the file was
      // being read; it owns the cadence then.
      if (_updaterLocked) return true;
      _lastCheckAt = now;
      if (_lrLogGate.shouldLog(decision.logKey, now)) {
        diag.log('update check deferred ($trigger): Launching '
            'Reality catalog fresh, Utility Closet '
            '${decision.updateState} '
            '(installed v${decision.installedVersion}, '
            'latest v${decision.latestVersion}); '
            'skipping GitHub this cycle');
      }
      _diag(decision.updateState == 'owed'
          ? 'Auto-update: v${decision.latestVersion} owed via Launching Reality'
          : 'Auto-update: on · Launching Reality catalog fresh · up to date');
      _updateTimer?.cancel();
      _updateTimer = Timer(
          deferredCheckDelay(
              updateCheckDelay(0, _rng.nextDouble()), _rng.nextDouble()),
          () => _checkUpdates(silent: true));
      return true;
    } catch (_) {
      // Unreadable/malformed state: standalone check, unchanged.
      return false;
    }
  }

  Future<void> _loadChangelog() async {
    try {
      final r = await RustBridge.updateState(appVersion);
      if (r['changelog'] is Map) {
        setState(() =>
            _changelog = Map<String, dynamic>.from(r['changelog'] as Map));
      }
      // Belt and braces: if main()'s reconcile somehow did not
      // report it, a landed build owing proof is picked up here
      // so startup completion still proves it this launch.
      if (r['awaiting_proof'] == true) firstLaunchProofPending = true;
      _syncPauseState(r);
      diag.log('fleet: Utility Closet v$appVersion '
          'marker=${(r['installed_marker'] ?? '').toString()} '
          'fingerprint=${fingerprintShort((r['installed_fingerprint'] ?? '').toString())} '
          'autostart_shortcut=${r['autostart_shortcut']} '
          'awaiting_proof=${r['awaiting_proof']}');
      final last = (r['last_result'] ?? '').toString();
      if (last.isNotEmpty) _logLine('Update: $last.');
      final helper = (r['helper_result'] ?? '').toString();
      if (helper.isNotEmpty) _logLine('Update helper: $helper');
    } catch (_) {}
  }

  Future<void> _dismissChangelog() async {
    diag.log('changelog dismissed');
    final fp = (_changelog?['fingerprint'] ?? '').toString();
    setState(() => _changelog = null);
    if (fp.isNotEmpty) {
      try {
        await RustBridge.dismissUpdate(fp);
      } catch (_) {}
    }
  }

  /// One-line health summary, first in copied/shared logs.
  String _healthSummary(String sourceLog) {
    final now = DateTime.now();
    final update = _updateDownloading
        ? 'downloading'
        : _updateChecking
            ? 'checking'
            : _pauseState.isPausedAt(now)
                ? 'paused failed_count=${_pauseState.failedCount}'
                : _updateInfo != null
                    ? 'update v${_updateInfo!['version']} available'
                    : _updateStatus.replaceFirst('Auto-update: ', '');
    return healthSummaryLine(
      version: appVersion,
      os: '${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}',
      uptime: now.difference(_sessionStartedAt),
      updateState: update,
      recentErrors: countRecentErrors(sourceLog),
    );
  }

  /// Warn-only pre-update check (free disk + clock skew vs
  /// GitHub), logged before a download/install. Never blocks
  /// or throws: a failed probe logs unknown and proceeds.
  Future<void> _logUpdatePreflight(Map<String, dynamic> info) async {
    try {
      final epoch = (info['github_date_epoch'] as num?)?.toInt();
      final r = await RustBridge.updatePreflight(epoch);
      final line = updatePreflightLine(
        tempFreeBytes: (r['temp_free_bytes'] as num?)?.toInt(),
        installFreeBytes: (r['install_free_bytes'] as num?)?.toInt(),
        assetSize: (info['asset_size'] as num?)?.toInt() ?? 0,
        clockSkewSeconds: (r['clock_skew_s'] as num?)?.toInt(),
      );
      if (line.startsWith('WARNING')) {
        _logLine(line);
      } else {
        diag.log(line);
      }
    } catch (e) {
      diag.log('update preflight (warn-only): probe failed ($e); '
          'install proceeds');
    }
  }

  Future<void> _checkUpdates(
      {bool silent = false, String trigger = 'periodic'}) async {
    if (_updaterLocked) {
      diag.log('update check deduped ($trigger): '
          '${_updateDownloading ? 'download in progress' : _updateChecking ? 'check already running' : '${_updateLock.action} in progress'}');
      return;
    }
    final checkSw = Stopwatch()..start();
    final checkTrigger = silent ? trigger : 'manual';
    final manual = !silent;
    // Background checks defer to a fresh Launching Reality
    // catalog; explicit Check (manual) always asks GitHub.
    if (silent && await _deferToLaunchingReality(checkTrigger)) {
      return;
    }
    if (_updaterLocked) return;
    if (!_lockUpdater(
        manual ? 'check' : 'auto-check', 'Checking for updates…',
        quiet: silent && _pauseState.isPausedAt(DateTime.now()))) {
      return;
    }
    _updateChecking = true;
    _lastCheckAt = DateTime.now();
    if (manual) {
      _diag('Auto-update: checking…');
      _setProgress('Checking for updates…', 0.5);
    }
    try {
      final r = await RustBridge.checkUpdate(appVersion, manual: manual);
      _syncPauseState(r);
      if (r['changelog'] is Map && _changelog == null) {
        setState(() =>
            _changelog = Map<String, dynamic>.from(r['changelog'] as Map));
      }
      if (r['available'] == true) {
        _updateFailures = 0;
        setState(() => _updateInfo = r);
        _logLine(r['patch'] == true
            ? 'Patched build found: v${r['version']} (same version, newer build) — installing automatically, no press needed.'
            : 'Update found: v${r['version']} (you have v$appVersion) — installing automatically, no press needed.');
        diag.log('update check ($checkTrigger, '
            '${checkSw.elapsedMilliseconds} ms): v${r['version']} '
            '${r['patch'] == true ? 'patched build' : 'newer version'}, '
            'asset ${r['asset_name']} ${r['asset_size']} bytes, '
            'fingerprint=${fingerprintShort((r['fingerprint'] ?? '').toString())} '
            'catalog_age_s=${r['catalog_age_s'] ?? 'unknown'} '
            'last_success_epoch=${r['last_success_epoch'] ?? 0} '
            'not_modified=${r['not_modified'] ?? false}');
        _diag('Auto-update: v${r['version']} found · ${_clock(DateTime.now())}');
        _advanceUpdater('Update v${r['version']} found — preparing install…');
        if (manual) _manualInstallPending = true;
        // A periodic check must not lose a manual install that
        // was deferred by busy work.
        await _maybeInstall(manual: manual || _manualInstallPending);
      } else if (r['status'] == 'blocked_failed') {
        // This exact build already failed to land twice: pause
        // auto-retrying it, but only until the block expires
        // (at most 24 hours after it was set — never permanent).
        // Manual Check and Reinstall / patch still install it
        // now (they bypass this block in the Rust decision / by
        // not checking at all), and a re-uploaded build has a
        // new fingerprint, so it is never blocked by this.
        _updateFailures = 0;
        setState(() => _updateInfo = null);
        if (_pauseState.fingerprint.isEmpty) {
          _pauseState = UpdatePauseState(
            fingerprint: (r['fingerprint'] ?? '').toString(),
            failedCount: _pauseState.failedCount,
            blockedUntilEpoch: _pauseState.blockedUntilEpoch,
          );
        }
        // The pause line below is the terminal record (once per
        // fingerprint+expiry); the unlock stays quiet so repeat
        // periodic checks do not log lock/unlock for hours.
        _unlockUpdater('update paused after failed installs',
            quiet: true);
        final untilEpoch = _pauseState.blockedUntilEpoch;
        final until = untilEpoch > 0
            ? DateTime.fromMillisecondsSinceEpoch(untilEpoch * 1000)
            : null;
        _diag(until != null
            ? 'Auto-update: v${r['version']} paused after failed installs until ${_clock(until)} — Reinstall / patch tries now'
            : 'Auto-update: v${r['version']} paused after failed installs (expires within 24 h) — Reinstall / patch tries now');
        if (_pauseLogGate.shouldLog(_pauseState)) {
          _logLine(
              'Update v${r['version']} failed to install ${_pauseState.failedCount} times, so automatic retry is paused${until != null ? ' until $until' : ' for at most 24 hours'}. Use Reinstall / patch to try again now; a re-uploaded build is not blocked.');
          diag.log('update paused: version=v${r['version']} '
              'fingerprint=${fingerprintShort(_pauseState.fingerprint)} '
              'failed_count=${_pauseState.failedCount} '
              'until_epoch=$untilEpoch '
              'until=${until?.toIso8601String() ?? 'within 24 h'}');
        }
      } else if (r['status'] == 'up_to_date' || r['status'] == 'older') {
        _updateFailures = 0;
        setState(() => _updateInfo = null);
        _unlockUpdater(r['status'] == 'older'
            ? 'latest release is older, no downgrade'
            : 'up to date');
        if (r['status'] == 'older') {
          _diag(
              'Auto-update: on · latest v${r['latest_version']} is older, no downgrade');
          _logLine(
              'Latest release is v${r['latest_version']}, older than v$appVersion — no downgrade offered.');
        } else {
          _diag(
              'Auto-update: on · checked ${_clock(DateTime.now())} · up to date');
          diag.log('update check ($checkTrigger, '
              '${checkSw.elapsedMilliseconds} ms): up to date '
              'v$appVersion '
              'fingerprint=${fingerprintShort((r['fingerprint'] ?? '').toString())} '
              'catalog_age_s=${r['catalog_age_s'] ?? 'unknown'} '
              'last_success_epoch=${r['last_success_epoch'] ?? 0} '
              'not_modified=${r['not_modified'] ?? false}');
        }
      } else {
        _updateFailures++;
        final retry = updateCheckDelay(_updateFailures, 0.5).inMinutes;
        _unlockUpdater('check failed, retry in ~$retry min');
        _diag('Auto-update: check failed · retry in ~$retry min');
        diag.log('update check ($checkTrigger, '
            '${checkSw.elapsedMilliseconds} ms): failed '
            'error=${r['error'] ?? r['status']} '
            'catalog_age_s=${r['catalog_age_s'] ?? 'unknown'} '
            'last_success_epoch=${r['last_success_epoch'] ?? 0}');
        _logLine(
            "Update check failed ($checkTrigger, ${checkSw.elapsedMilliseconds} ms; couldn't reach GitHub); retrying in ~$retry min with backoff.");
      }
    } catch (e) {
      _updateFailures++;
      final retry = updateCheckDelay(_updateFailures, 0.5).inMinutes;
      _unlockUpdater('check failed, retry in ~$retry min');
      _diag('Auto-update: check failed · retry in ~$retry min');
      _logLine('ERROR: update check failed ($checkTrigger, ${checkSw.elapsedMilliseconds} ms): $e');
    } finally {
      _updateChecking = false;
      if (manual && !_updateDownloading) _setProgress('', 0);
      _scheduleNextCheck();
    }
  }

  void _deferInstall(String reason, Duration wait, {bool manual = false}) {
    final version = (_updateInfo?['version'] ?? '').toString();
    if (_lastDeferReason != reason) {
      _lastDeferReason = reason;
      _logLine('Update v$version restart deferred: $reason.');
    }
    _advanceUpdater('Update v$version deferred — $reason');
    _diag('Auto-update: v$version deferred — $reason');
    _deferTimer?.cancel();
    _deferTimer = Timer(
        wait, () => _maybeInstall(manual: manual || _manualInstallPending));
  }

  // Busy always defers (even manual). Fullscreen and
  // fullscreen/busy gates are checked again just before restart
  // in _downloadAndInstallUpdate, so the installer can download,
  // verify and stage while they apply.
  Future<void> _maybeInstall({bool manual = false}) async {
    if (_updateDownloading) return;
    if (_updateInfo == null) {
      _unlockUpdater('no update to install');
      return;
    }
    if (_busy || _capturing) {
      _deferInstall('another operation is running',
          const Duration(minutes: 1),
          manual: manual);
      return;
    }
    _manualInstallPending = false;
    await _downloadAndInstallUpdate(auto: !manual);
  }

  Future<void> _openReleasesPage() async {
    final url = _updateFallbackPage.isNotEmpty
        ? _updateFallbackPage
        : 'https://github.com/shawnrodis/UtilityCloset/releases/latest';
    try {
      final proc = await Process.start(
          'rundll32', ['url.dll,FileProtocolHandler', url]);
      _spawnLog('rundll32', ['url.dll,FileProtocolHandler', url],
          proc.pid, 'user action: open releases page in browser');
    } catch (_) {
      _diag('Open $url in your browser to update manually.');
    }
  }

  // Explicit user choice only: the interactive installer. State
  // is flushed and the pending update recorded first, and the
  // fingerprint is recorded by the next launch only if the new
  // build is proven to be running (a cancelled installer cannot
  // fake it).
  Future<void> _runFallbackInstaller() async {
    if (_updateFallbackInstaller.isEmpty) return;
    if (_updaterLocked) {
      diag.log('manual installer deduped: ${_updateLock.action} in progress');
      return;
    }
    if (!_lockUpdater('manual-install', 'Launching installer…')) return;
    try {
      await _logUpdatePreflight(_updateInfo ?? const {});
      await _flushStateBeforeRestart();
      final info = _updateInfo ?? const {};
      await RustBridge.recordPendingUpdate(
          (info['fingerprint'] ?? '').toString(),
          (info['version'] ?? '').toString(),
          (info['notes'] ?? '').toString());
      final launched = await RustBridge.launchInstaller(
          _updateFallbackInstaller,
          fingerprint: (info['fingerprint'] ?? '').toString(),
          silent: false,
          version: (info['version'] ?? '').toString(),
          relaunchTray: !_windowVisible);
      if (launched['ok'] == true) {
        _logLine('Update helper spawned pid=${launched['pid']} '
            'mode=${launched['mode']}.');
        _sessionEnd('update-install');
        exit(0);
      }
      throw StateError('Installer launch failed');
    } catch (e) {
      _unlockUpdater('manual installer failed');
      _logLine('ERROR: manual installer failed: $e');
      _diag(
          'Could not launch the installer — run $_updateFallbackInstaller yourself, or use the releases page.');
    }
  }

  // Everything the restart must not lose, written and fsynced
  // (atomic rename in the Rust core) before the installer runs.
  Future<void> _flushStateBeforeRestart() async {
    for (final row in _drives) {
      row.label = row.labelCtrl.text;
      row.path = row.pathCtrl.text;
    }
    final r = await RustBridge.saveConfig(_drives);
    if (r['ok'] != true) {
      throw StateError(
          'Could not save settings before restart: ${r['error'] ?? 'unknown error'}');
    }
    _logLine('Settings saved before update restart.');
    diag.flush();
  }

/// One bounded delta attempt (patched 2026-12-31): fetch
  /// the release manifest, let the Rust core match the
  /// cached previous installer in Temp by hash, download
  /// only the delta, and reconstruct. Returns the staged
  /// installer, or null with the fallback reason logged —
  /// the caller then downloads in full. Never throws.
  Future<File?> _tryDeltaDownload(Map<String, dynamic> info,
      String url, String name, String version) async {
    try {
      const prefix =
          'https://github.com/shawnrodis/UtilityCloset/releases/download/';
      if (!url.startsWith(prefix)) {
        throw StateError('installer URL is not this repo\'s release');
      }
      final base = url.substring(0, url.lastIndexOf('/'));
      final digest = (info['asset_digest'] ?? '').toString();
      final fullSha =
          digest.startsWith('sha256:') ? digest.substring(7) : '';
      final fullSize = (info['asset_size'] as int?) ?? 0;
      final resp = await http
          .get(Uri.parse('$base/delta-manifest.json'),
              headers: {'User-Agent': 'UtilityCloset'})
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw StateError('manifest HTTP ${resp.statusCode}');
      }
      if (resp.bodyBytes.length > 1024 * 1024) {
        throw StateError('manifest over 1 MB');
      }
      final manifest = jsonDecode(resp.body);
      if (manifest is! Map<String, dynamic>) {
        throw StateError('manifest is not a JSON object');
      }
      final plan = await RustBridge.deltaPlan({
        'manifest': manifest,
        'app': 'utilitycloset',
        'version': version,
        'platform': 'windows',
        'asset_name': name,
        'full_sha256': fullSha,
        'full_size': fullSize,
        'cache_dir': Directory.systemTemp.path,
        'cache_prefix': 'UtilityCloset-Setup-',
      });
      if (plan['ok'] != true) {
        throw StateError((plan['error'] ?? 'no delta plan').toString());
      }
      final deltaAsset = (plan['delta_asset'] ?? '').toString();
      final deltaSize = (plan['delta_size'] as int?) ?? 0;
      final deltaFile =
          File('${Directory.systemTemp.path}\\$deltaAsset');
      final dresp = await http
          .get(Uri.parse('$base/$deltaAsset'),
              headers: {'User-Agent': 'UtilityCloset'})
          .timeout(const Duration(seconds: 60));
      if (dresp.statusCode != 200) {
        throw StateError('delta HTTP ${dresp.statusCode}');
      }
      if (dresp.bodyBytes.length != deltaSize) {
        throw StateError(
            'delta size ${dresp.bodyBytes.length} != $deltaSize');
      }
      await deltaFile.writeAsBytes(dresp.bodyBytes, flush: true);
      final dest = File('${Directory.systemTemp.path}\\$name');
      final applied = await RustBridge.applyDelta({
        'from_path': plan['from_path'],
        'delta_path': deltaFile.path,
        'out_path': dest.path,
        'from_sha256': plan['from_sha256'],
        'delta_asset': deltaAsset,
        'delta_sha256': plan['delta_sha256'],
        'delta_size': deltaSize,
        'full_sha256': fullSha,
        'full_size': fullSize,
      });
      try {
        await deltaFile.delete();
      } catch (_) {}
      if (applied['ok'] != true) {
        throw StateError(
            (applied['error'] ?? 'delta apply failed').toString());
      }
      diag.log('delta: path=delta asset=$name '
          'delta_bytes=$deltaSize full_bytes=$fullSize '
          'saved_bytes=${fullSize - deltaSize} '
          'from_sha256=${(plan['from_sha256'] ?? '').toString().substring(0, 12)}');
      return dest;
    } catch (e) {
      final reason = e is StateError ? e.message : '$e';
      diag.log('delta: path=full fallback_reason='
          '${reason.length > 160 ? reason.substring(0, 160) : reason}');
      return null;
    }
  }

  Future<void> _downloadAndInstallUpdate(
      {Map<String, dynamic>? explicitInfo, bool auto = true}) async {
    final info = explicitInfo ?? _updateInfo;
    if (_updateDownloading) {
      diag.log('update download deduped: download in progress');
      return;
    }
    if (info == null) {
      _unlockUpdater('no update to install');
      return;
    }
    final url = (info['asset_url'] ?? '').toString();
    final name = (info['asset_name'] ?? '').toString();
    final version = (info['version'] ?? '').toString();
    final fingerprint = (info['fingerprint'] ?? '').toString();
    if (url.isEmpty || name.isEmpty) {
      _unlockUpdater('update has no installer file');
      return;
    }
    if (_busy || _capturing) {
      setState(() => _updateInfo = info);
      if (!auto) _manualInstallPending = true;
      _deferInstall('another operation is running',
          const Duration(minutes: 1),
          manual: !auto);
      return;
    }
    // Exact asset name for this release, checked before downloading
    // (and again by the Rust verifier before anything runs).
    if (version.isNotEmpty && name != 'UtilityCloset-Setup-v$version.exe') {
      _logLine(
          'ERROR: unexpected update file name "$name" — refusing to download it.');
      _diag('Auto-update: unexpected file "$name" — refused, see Log');
      setState(() => _updateFallbackPage =
          'https://github.com/shawnrodis/UtilityCloset/releases/latest');
      _unlockUpdater('unexpected update file name refused');
      return;
    }
    if (!_updateLock.locked) {
      _lockUpdater('download', 'Downloading update…');
    } else {
      _advanceUpdater('Downloading update…');
    }
    _setProgress('Update: downloading…', 0);
    setState(() {
      _updateDownloading = true;
      _updateProgress = 0;
      _updateFallbackInstaller = '';
      _updateFallbackPage = '';
    });
    await _logUpdatePreflight(info);
    File? dest;
    var staged = false;
    final downloadSw = Stopwatch()..start();
    _logLine('Update download start: $name '
        '(${info['asset_size']} bytes, ${auto ? 'automatic, paced' : 'manual'}).');
    try {
      // Reuse an already-verified staged download (e.g. deferred
      // by a fullscreen app after downloading) instead of fetching
      // the installer again.
      if (_stagedFingerprint == fingerprint &&
          _stagedInstaller.isNotEmpty &&
          File(_stagedInstaller).existsSync()) {
        dest = File(_stagedInstaller);
        _logLine('Update: reusing staged verified installer $name.');
      } else if ((dest = await _tryDeltaDownload(
              info, url, name, version)) !=
          null) {
        // Delta reconstructed + hash-verified in the Rust
        // core; the verifyDownload gate below still runs.
      } else {
        final client = http.Client();
        try {
          final req =
              await client.send(http.Request('GET', Uri.parse(url)));
          if (req.statusCode != 200) {
            throw StateError('HTTP ${req.statusCode}');
          }
          final total =
              req.contentLength ?? (info['asset_size'] as int? ?? 0);
          dest = File('${Directory.systemTemp.path}\\$name');
          final sink = dest.openWrite();
          var got = 0;
          var lastPct = -1;
          // Automatic downloads are paced low-I/O so background
          // download/verify never disturbs a fullscreen game;
          // manual Check/Reinstall runs at full speed.
          final pacing = Stopwatch()..start();
          await for (final chunk in req.stream) {
            sink.add(chunk);
            got += chunk.length;
            if (auto) {
              final wait = backgroundPacingDelay(
                  bytesSoFar: got, elapsed: pacing.elapsed);
              if (wait > Duration.zero) await Future.delayed(wait);
            }
            // Throttle rebuilds to whole-percent changes instead
            // of two setStates per network chunk.
            if (total > 0) {
              final pct = (got / total * 100).floor();
              if (pct != lastPct) {
                lastPct = pct;
                setState(() => _updateProgress = got / total);
                _updateLock.advance('Downloading update… $pct%');
                _setProgress('Update: downloading… $pct%', got / total);
              }
            }
          }
          await sink.flush();
          await sink.close();
        } finally {
          client.close();
        }
      }
      // Every branch above assigns dest or throws; the
      // delta branch's assignment in the condition defeats
      // null promotion, so assert it once here.
      dest = dest!;
      // Verify before launching: exact name, size, MZ header, and
      // SHA-256 against GitHub's digest (streamed in the Rust
      // core). A redirect/error page or a truncated/tampered
      // file must never be run as an installer, and must never
      // exit the app.
      _advanceUpdater('Verifying download…');
      _setProgress('Update: verifying download…', 0.95);
      final verified = await RustBridge.verifyDownload(
        dest.path,
        name,
        (info['asset_size'] as int?) ?? 0,
        (info['asset_digest'] ?? '').toString(),
      );
      if (verified['ok'] != true) {
        throw StateError(
            (verified['error'] ?? 'Download verification failed')
                .toString());
      }
      staged = true;
      _stagedInstaller = dest.path;
      _stagedFingerprint = fingerprint;
      _logLine(
          'Update: verified $name (SHA-256 ${verified['sha256']}) '
          'in ${downloadSw.elapsedMilliseconds} ms.');
      // Restart gates, checked after download/verify so the
      // installer downloads/verifies silently during a
      // fullscreen game (no focus steal, no prompt) and only
      // the restart/install defers: fullscreen foreground and
      // busy work. No rollout delay.
      // Manual installs bypass all but busy.
      if (auto) {
        String? reason;
        var wait = const Duration(minutes: 2);
        if (_busy || _capturing) {
          reason = 'another operation is running';
          wait = const Duration(minutes: 1);
        } else if (_foregroundFullscreen) {
          reason = 'fullscreen app in foreground';
        }
        if (reason != null) {
          setState(() => _updateDownloading = false);
          _setProgress('', 0);
          _logLine(
              'Update v$version staged and verified; restart deferred.');
          _deferInstall(reason, wait);
          return;
        }
      }
      _lastDeferReason = '';
      await _flushStateBeforeRestart();
      final recorded = await RustBridge.recordPendingUpdate(
          fingerprint, version, (info['notes'] ?? '').toString());
      if (recorded['ok'] != true) {
        throw StateError('Could not record pending update');
      }
      _advanceUpdater('Installing v$version silently, will relaunch…');
      _diag('Auto-update: installing v$version silently, will relaunch…');
      _setProgress('Update: installing silently, will relaunch…', 1);
      _logLine(
          'Update: installing v$version silently; relaunching ${!_windowVisible ? 'hidden in tray' : 'visible'} as it was. Rollback backup kept by the helper.');
      final launched = await RustBridge.launchInstaller(dest.path,
          fingerprint: fingerprint,
          silent: true,
          version: version,
          relaunchTray: !_windowVisible);
      if (launched['ok'] != true) throw StateError('Installer launch failed');
      _logLine('Update helper spawned pid=${launched['pid']} '
          'mode=${launched['mode']}.');
      // The native helper (temp copy of this app, no batch
      // file) waits for exit, backs up the current install,
      // installs silently (no interactive fallback), proves the
      // new build via its version marker, rolls back on any
      // failure (including exit 0 with an unproven marker), and
      // relaunches preserving tray state. The backup is kept
      // until the new build proves its first launch.
      _sessionEnd('update-install');
      exit(0);
    } catch (e) {
      _setProgress('', 0);
      _logLine('ERROR: update to v$version failed after ${downloadSw.elapsedMilliseconds} ms: $e');
      if (!staged) {
        // Bad download: never reuse it.
        _stagedInstaller = '';
        _stagedFingerprint = '';
        try {
          if (dest != null && dest.existsSync()) dest.deleteSync();
        } catch (_) {}
        dest = null;
      }
      if (auto) _updateFailures++;
      final retry = updateCheckDelay(_updateFailures, 0.5).inMinutes;
      setState(() {
        _updateDownloading = false;
        _updateFallbackInstaller = dest?.path ?? '';
        _updateFallbackPage =
            (info['page_url'] ??
                    'https://github.com/shawnrodis/UtilityCloset/releases/latest')
                .toString();
      });
      _unlockUpdater('update v$version failed');
      _diag(auto
          ? 'Auto-update: v$version failed · retry in ~$retry min · see Log'
          : 'Update failed — see Log; manual installer below');
      _scheduleNextCheck();
    }
  }

  bool _versionNewer(String a, String b) {
    List<int> parse(String s) => s
        .replaceAll(RegExp(r'^v'), '')
        .split('.')
        .map((p) => int.tryParse(RegExp(r'^\d+').firstMatch(p)?.group(0) ?? '') ?? 0)
        .toList();
    final x = parse(a);
    final y = parse(b);
    final len = x.length > y.length ? x.length : y.length;
    for (var i = 0; i < len; i++) {
      final xi = i < x.length ? x[i] : 0;
      final yi = i < y.length ? y[i] : 0;
      if (xi != yi) return xi > yi;
    }
    return false;
  }

  Future<void> _reinstallPatch() async {
    if (_updaterLocked) {
      diag.log('reinstall deduped: ${_updateLock.action} in progress');
      return;
    }
    if (!_lockUpdater('reinstall', 'Preparing reinstall…')) return;
    _logLine('Reinstall / patch requested (manual).');
    _diag('Auto-update: preparing reinstall…');
    try {
      final resp = await http.get(
        Uri.parse(
            'https://api.github.com/repos/shawnrodis/UtilityCloset/releases/latest'),
        headers: {
          'User-Agent': 'UtilityCloset',
          'Accept': 'application/vnd.github+json'
        },
      ).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        _unlockUpdater('reinstall failed: HTTP ${resp.statusCode}');
        _diag('Could not prepare reinstall (HTTP ${resp.statusCode}).');
        return;
      }
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final tag =
          ((body['tag_name'] as String?) ?? '').replaceAll(RegExp(r'^v'), '');
      if (tag.isEmpty) {
        _unlockUpdater('reinstall failed: no releases found');
        _diag('Could not prepare reinstall (no releases found).');
        return;
      }
      if (_versionNewer(appVersion, tag)) {
        _unlockUpdater('latest release is older, no downgrade');
        _diag(
            'Latest release is v$tag, older than your v$appVersion — reinstall skipped so it cannot downgrade you.');
        return;
      }
      final expected = 'UtilityCloset-Setup-v$tag.exe';
      Map<String, dynamic>? asset;
      for (final a in (body['assets'] as List?) ?? []) {
        if (a is Map<String, dynamic> && a['name'] == expected) asset = a;
      }
      final assetUrl =
          asset == null ? '' : (asset['browser_download_url'] as String?) ?? '';
      if (asset == null || assetUrl.isEmpty) {
        _unlockUpdater('reinstall failed: installer file not found');
        _diag('Reinstall file not found on the releases page.');
        return;
      }
      _diag(_versionNewer(tag, appVersion)
          ? 'Installing v$tag (you have v$appVersion) — downloading…'
          : 'Reinstalling v$tag over this copy — downloading…');
      final size = (asset['size'] as int?) ?? 0;
      final updatedAt = (asset['updated_at'] as String?) ?? '';
      final digest = (asset['digest'] as String?) ?? '';
      final info = <String, dynamic>{
        'version': tag,
        'asset_url': assetUrl,
        'asset_name': expected,
        'asset_size': size,
        'asset_updated_at': updatedAt,
        'asset_digest': digest,
        'fingerprint': '$expected|$size|$updatedAt|$digest',
        'notes': (body['body'] as String?) ?? '',
        'published_at': (body['published_at'] as String?) ?? '',
        'page_url': (body['html_url'] as String?) ??
            'https://github.com/shawnrodis/UtilityCloset/releases/latest',
        'github_date_epoch': parseHttpDateEpoch(resp.headers['date']),
      };
      setState(() => _updateInfo = info);
      // Manual: bypasses the fullscreen gate.
      await _downloadAndInstallUpdate(explicitInfo: info, auto: false);
    } catch (e) {
      _unlockUpdater('reinstall failed');
      _logLine('ERROR: could not prepare reinstall: $e');
      _diag('Could not prepare reinstall — see Log.');
    }
  }

  // ---------------------------------------------------------- Screenshots
  // Sidebar > Capture all sections: every section top to bottom as
  // PNGs, mirroring File Namer AI.
  // Stable filenames, overwritten each run, in the Downloads folder.

  Directory _downloadsDir() => _realDownloadsDir();

  Future<void> _openScreenshotFolder() async {
    final dir = _downloadsDir();
    try {
      await dir.create(recursive: true);
      final proc = await Process.start('explorer.exe', [dir.path]);
      _spawnLog('explorer.exe', [dir.path], proc.pid,
          'user action: open screenshot folder');
    } catch (e) {
      if (mounted) {
        setState(() => _shotStatus = 'Could not open folder: $e');
      }
    }
  }

  Future<void> _captureAllSections() async {
    if (_capturing || _busy) return;
    setState(() {
      _capturing = true;
      _shotStatus = '';
    });
    final dir = _downloadsDir();
    var saved = 0;
    final originalNav = _nav;
    final savedOffset =
        _contentScroll.hasClients ? _contentScroll.offset : 0.0;
    const slugs = {
      Nav.overview: 'overview',
      Nav.drives: 'network-drives',
      Nav.printers: 'printers',
      Nav.backup: 'backup-restore',
      Nav.repairs: 'repairs',
      Nav.annoyances: 'windows-annoyances',
      Nav.log: 'log',
    };
    try {
      await dir.create(recursive: true);

      Future<void> settle() async {
        await WidgetsBinding.instance.endOfFrame;
        await Future.delayed(const Duration(milliseconds: 250));
        await WidgetsBinding.instance.endOfFrame;
      }

      Future<void> shot(String name) async {
        final boundary = _shotKey.currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
        if (boundary == null) return;
        final image = await boundary.toImage(pixelRatio: 2.0);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) return;
        await File(p.join(dir.path, name))
            .writeAsBytes(data.buffer.asUint8List());
        saved++;
      }

      for (final nav in Nav.values) {
        _selectNav(Nav.values.indexOf(nav), 'capture-all');
        await settle();
        var shots = 0;
        if (_contentScroll.hasClients) {
          var offset = 0.0;
          var i = 1;
          while (true) {
            final pos = _contentScroll.position;
            final max = pos.maxScrollExtent;
            _contentScroll.jumpTo(offset.clamp(0.0, max));
            await settle();
            await shot('${slugs[nav]}-$i.png');
            shots = i;
            i++;
            // Stop once the bottom is visible in the shot just
            // taken; a final clamped step would only duplicate it.
            if (offset + pos.viewportDimension >= max || i > 50) break;
            offset += pos.viewportDimension * 0.92;
            if (offset > max) offset = max;
          }
        } else {
          await shot('${slugs[nav]}-1.png');
          shots = 1;
        }
        // Remove higher-numbered leftovers from a previous, longer
        // capture of this section. Downloads is a shared folder,
        // so nothing else is touched.
        for (var n = shots + 1; n <= shots + 20; n++) {
          final stale = File(p.join(dir.path, '${slugs[nav]}-$n.png'));
          try {
            if (await stale.exists()) await stale.delete();
          } catch (_) {}
        }
      }

      if (mounted) {
        setState(
            () => _shotStatus = 'Saved $saved screenshot(s) to ${dir.path}');
      }
      _logLine('Screenshot capture: $saved file(s) saved to Downloads.');
    } catch (e) {
      _logLine('ERROR: screenshot capture failed: $e');
      if (mounted) setState(() => _shotStatus = 'Screenshot failed: $e');
    } finally {
      if (mounted) {
        _selectNav(Nav.values.indexOf(originalNav), 'capture-restore');
        await WidgetsBinding.instance.endOfFrame;
        if (mounted && _contentScroll.hasClients) {
          final max = _contentScroll.position.maxScrollExtent;
          _contentScroll.jumpTo(savedOffset.clamp(0.0, max));
        }
        if (mounted) setState(() => _capturing = false);
      }
    }
  }

  // Every long operation runs through here: labeled progress bar
  // while it works, then a completion popup (success or failure).
  // Operations with their own detailed dialog set _suppressDone.
  Future<void> _runBusy(Future<void> Function() fn,
      {String? label, String? done}) async {
    if (_busy) {
      diag.log('action skipped (busy): ${label ?? 'operation'} '
          '(screen=${navLabels[Nav.values.indexOf(_nav)]})');
      return;
    }
    final actionSw = Stopwatch()..start();
    diag.log('action start: ${label ?? 'operation'} '
        '(screen=${navLabels[Nav.values.indexOf(_nav)]})');
    _suppressDone = false;
    setState(() {
      _busy = true;
      _progressLabel = label;
      _progressValue = null; // indeterminate until a step sets it
    });
    Object? error;
    StackTrace? errorStack;
    try {
      await fn();
    } catch (e, st) {
      error = e;
      errorStack = st;
    }
    diag.log('action ${error == null ? 'ok' : 'failed'}: '
        '${label ?? 'operation'} in ${actionSw.elapsedMilliseconds} ms '
        '(screen=${navLabels[Nav.values.indexOf(_nav)]})'
        '${error == null ? '' : ' ($error)'}');
    diag.flush();
    // Handled action failures are logged above, not crash
    // reports — crash files are for uncaught errors/panics.
    if (errorStack != null) {
      diag.log('action failure stack: $errorStack');
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _progressLabel = null;
        _progressValue = null;
      });
    }
    if (error != null) {
      await _surfaceFailure('${label ?? 'Operation'} failed',
          '$error\n\nSee the Log page for detail (Copy Log there if you need to troubleshoot).');
    } else if (done != null && !_suppressDone) {
      _logLine(done);
      await _infoDialog(done, 'Done. Detail is in the Log.');
    }
  }

  void _ownDialog() => _suppressDone = true;

  // --- Drives ---
  void _setProgress(String label, double value) {
    if (mounted) {
      setState(() {
        _progressLabel = label;
        _progressValue = value;
      });
    }
  }

  Future<void> _mapDrives() => _runBusy(() async {
        _setProgress('Mapping drives/locations…', 0.3);
        final r = await RustBridge.mapDrives(_drives);
        _logLines(r['log']);
        if (r['drives'] is List) {
          setState(() {
            _drives = (r['drives'] as List)
                .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
                .toList();
          });
        }
        _setProgress('Saving network list…', 0.85);
        await RustBridge.saveConfig(_drives);
        if ((r['mapped'] ?? 0) is int && (r['mapped'] as int) > 0) {
          _logLine('Network list saved for next time.');
        }
      }, label: 'Mapping drives', done: 'Drive mapping — done');

  Future<void> _disconnect() => _runBusy(() async {
        _setProgress('Disconnecting drives/locations…', 0.5);
        final r = await RustBridge.disconnectDrives(_drives);
        _logLines(r['log']);
      }, label: 'Disconnecting drives', done: 'Disconnect — done');

  Future<void> _loadExisting() => _runBusy(() async {
        _setProgress('Detecting existing drives/locations…', 0.5);
        final r = await RustBridge.loadExisting(_drives);
        _logLines(r['log']);
        if (r['drives'] is List) {
          setState(() {
            _drives = (r['drives'] as List)
                .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
                .toList();
          });
        }
      }, label: 'Detecting existing drives', done: 'Existing drives loaded — done');

  // --- Printers ---
  Future<void> _refreshPrintersInner() async {
    final r = await RustBridge.refreshPrinters();
    _logLines(r['log']);
    if (r['printers'] is List) {
      setState(() {
        _printers =
            (r['printers'] as List).map((e) => e.toString()).toList();
        _selectedPrinter = null;
      });
    }
  }

  Future<void> _refreshPrinters() => _runBusy(() async {
        _setProgress('Refreshing printer list…', 0.5);
        await _refreshPrintersInner();
      }, label: 'Refreshing printers', done: 'Printer list refreshed — done');

  Future<void> _addPrinters() => _runBusy(() async {
        final paths =
            _printerRows.map((p) => p.trim()).where((p) => p.isNotEmpty).toList();
        if (paths.isEmpty) {
          _ownDialog();
          _logLine('Enter a printer path first (e.g. \\\\SERVER\\Printer).');
          await _infoDialog('No printer path',
              'Enter a printer path first (e.g. \\\\SERVER\\Printer), then Add Printers.');
          return;
        }
        for (var i = 0; i < paths.length; i++) {
          _setProgress('Adding printer ${i + 1} of ${paths.length}: ${paths[i]}…',
              (i + 0.5) / (paths.length + 1));
          final r = await RustBridge.addPrinters([paths[i]]);
          _logLines(r['log']);
        }
        _setProgress('Refreshing printer list…', 0.95);
        await _refreshPrintersInner();
      }, label: 'Adding printers', done: 'Printers added — done');

  Future<void> _removePrinter() => _runBusy(() async {
        final idx = _selectedPrinter;
        if (idx == null || idx >= _printers.length) {
          _ownDialog();
          _logLine('Select a printer from the list first.');
          await _infoDialog(
              'No printer selected', 'Select a printer from the list first.');
          return;
        }
        _setProgress('Removing ${_printers[idx]}…', 0.4);
        final r = await RustBridge.removePrinter(_printers[idx]);
        _logLines(r['log']);
        _setProgress('Refreshing printer list…', 0.9);
        await _refreshPrintersInner();
      }, label: 'Removing printer', done: 'Printer removed — done');

  Future<void> _setDefaultPrinter() => _runBusy(() async {
        final idx = _selectedPrinter;
        if (idx == null || idx >= _printers.length) {
          _ownDialog();
          _logLine('Select a printer from the list first.');
          await _infoDialog(
              'No printer selected', 'Select a printer from the list first.');
          return;
        }
        _setProgress('Setting ${_printers[idx]} as default…', 0.5);
        final r = await RustBridge.setDefaultPrinter(_printers[idx]);
        _logLines(r['log']);
      }, label: 'Setting default printer', done: 'Default printer set — done');

  // --- Backup ---
  Future<void> _exportBackup() => _runBusy(() async {
        _setProgress('Exporting backup (drives, printers, monitors)…', 0.5);
        final r = await RustBridge.exportBackup(_drives, _printerRows);
        _logLines(r['log']);
      }, label: 'Exporting backup', done: 'Backup exported — done');

  Future<void> _importBackup() => _runBusy(() async {
        _setProgress('Importing backup…', 0.5);
        final r = await RustBridge.importBackup();
        _logLines(r['log']);
        if (r['drives'] is List) {
          setState(() {
            _drives = (r['drives'] as List)
                .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
                .toList();
          });
        }
        if (r['printer_rows'] is List) {
          setState(() {
            _printerRows = (r['printer_rows'] as List)
                .map((e) => e.toString())
                .toList();
            _printerVersion++;
          });
        }
      }, label: 'Importing backup', done: 'Backup imported — done');

  Future<void> _detectMonitors() => _runBusy(() async {
        _setProgress('Detecting monitors…', 0.5);
        final r = await RustBridge.detectMonitors();
        _logLines(r['log']);
        final summary = (r['summary'] ?? r['text'] ?? '').toString();
        if (summary.isNotEmpty) {
          setState(() => _monitorsText = summary);
        }
      }, label: 'Detecting monitors', done: 'Monitors detected — done');

  Future<void> _applyMonitorLayout() => _runBusy(() async {
        _setProgress('Applying saved monitor layout…', 0.5);
        final r = await RustBridge.applyMonitorLayoutFile();
        _logLines(r['log']);
      }, label: 'Applying monitor layout', done: 'Monitor layout applied — done');

  Future<void> _deleteBackups() => _runBusy(() async {
        _setProgress('Deleting backup files…', 0.5);
        final r = await RustBridge.deleteBackups();
        _logLines(r['log']);
      }, label: 'Deleting backups', done: 'Backups deleted — done');

  // --- Repairs ---
  Future<void> _runSfc() => _runBusy(() async {
        _setProgress('Running sfc /scannow (can take a while)…', 0.5);
        final r = await RustBridge.runSfc();
        _logLines(r['log']);
      }, label: 'System File Checker', done: 'System File Checker — done');

  Future<void> _runDism(List<String> args, String label) => _runBusy(() async {
        _setProgress('DISM $label (can take a while)…', 0.5);
        final r = await RustBridge.runDism(args, label);
        _logLines(r['log']);
      }, label: 'DISM $label', done: 'DISM $label — done');

  Future<void> _clearDisplayCache() => _runBusy(() async {
        _setProgress('Clearing display cache…', 0.5);
        final r = await RustBridge.clearDisplayCache();
        _logLines(r['log']);
      }, label: 'Clearing display cache', done: 'Display cache cleared — done');

  Future<void> _rebuildIconCache() => _runBusy(() async {
        _ownDialog(); // reboot prompt below is the completion popup
        _setProgress('Rebuilding icon cache…', 0.5);
        final r = await RustBridge.rebuildIconCache();
        _logLines(r['log']);
        // egui then offered a Reboot confirm dialog.
        if (!mounted) return;
        final yes = await _confirmDialog(
          'Restart PC',
          'Icon cache cleared. Restart now to finish rebuilding?',
        );
        if (yes == true) await RustBridge.reboot();
      }, label: 'Rebuilding icon cache');

  Future<bool?> _confirmDialog(String title, String text) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('No')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Yes')),
        ],
      ),
    );
  }

  // Surface a failure in the app (dialog) and write a detailed
  // log entry for troubleshooting. Log page has Copy Log.
  Future<void> _surfaceFailure(String title, String detail) async {
    _ownDialog();
    _logLine('ERROR: $title');
    for (final line in detail.split('\n')) {
      if (line.trim().isNotEmpty) _logLine('  $line');
    }
    _logLine('  (Copy this from the Log page if you need to troubleshoot or report it.)');
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(detail)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('OK')),
        ],
      ),
    );
  }

  Future<void> _infoDialog(String title, String text) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(text)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('OK')),
        ],
      ),
    );
  }

  // --- Annoyances ---
  Future<void> _toggleForced(bool on) => _runBusy(() async {
        _setProgress('Force shutdown: applying…', 0.5);
        final r = await RustBridge.applyForcedShutdown(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          final st = r['states'] as Map<String, dynamic>?;
          setState(() {
            _forcedShutdown = on;
            _instantClose = st?['instant_close_frozen'] == true;
          });
        } else {
          await _surfaceFailure('Force shutdown failed',
              'The registry change did not succeed, so the toggle was left unchanged. See the Log.');
        }
      }, label: 'Force shutdown', done: 'Force shutdown ${on ? 'on' : 'off'} — done');

  Future<void> _toggleInstant(bool on) => _runBusy(() async {
        _setProgress('Instant close: applying…', 0.5);
        final r = await RustBridge.applyInstantClose(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          final st = r['states'] as Map<String, dynamic>?;
          setState(() {
            _instantClose = on;
            _forcedShutdown = st?['forced_shutdown'] == true;
          });
        } else {
          await _surfaceFailure('Instant close failed',
              'The registry change did not succeed, so the toggle was left unchanged. See the Log.');
        }
      }, label: 'Instant close', done: 'Instant close ${on ? 'on' : 'off'} — done');

  Future<void> _toggleWelcome(bool on) => _runBusy(() async {
        _setProgress('Welcome experience: applying…', 0.5);
        final r = await RustBridge.applyWelcome(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _welcome = on);
        } else {
          await _surfaceFailure('Welcome experience failed',
              'The registry change did not succeed, so the toggle was left unchanged. See the Log.');
        }
      }, label: 'Welcome experience', done: 'Welcome experience ${on ? 'on' : 'off'} — done');

  Future<void> _toggleTray(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Tray icons: applying (Explorer restarts)…', 0.5);
        // Rust writes IsPromoted and verifies by direct
        // per-entry readback; Explorer restarts once after
        // for immediate effect.
        // Success is partial-tolerant (some entries may stay
        // unpromoted and are named in the Log); the strict
        // all-promoted verdict lives in Audit.
        final r = await RustBridge.applyTray(on);
        _logLines(r['log']);
        if (r['ok'] == true) await RustBridge.restartExplorer();
        final checks = (r['checks'] as List? ?? const [])
            .map((c) => Map<String, dynamic>.from(c as Map))
            .toList();
        final lines = checks
            .map((c) =>
                '${c['ok'] == true ? '✓' : '✗'} ${c['name']}: ${c['detail']}')
            .toList();
        for (final line in lines) {
          _logLine('Tray check — $line');
        }
        if (r['ok'] == true) {
          setState(() => _trayAll = on);
          final allOk = checks.every((c) => c['ok'] == true);
          await _infoDialog(
              allOk
                  ? (on
                      ? 'All tray icons shown — done'
                      : 'Tray icons back to normal — done')
                  : 'Tray icons mostly applied',
              'Checked after applying:\n\n${lines.join('\n')}' +
                  (allOk
                      ? ''
                      : '\n\nSome entries stayed unpromoted; they are named in the Log. Audit keeps flagging this until every icon is promoted. The watcher retries silently.'));
        } else {
          await _surfaceFailure(
              'Tray icons change failed',
              'Checked after applying:\n\n${lines.join('\n')}\n\n'
              'The registry change did not succeed, so the toggle was left unchanged. See the Log.');
        }
      }, label: 'Tray icons');

  Future<void> _toggleCopilot(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Copilot: applying policy…', 0.1);
        final r = await RustBridge.applyCopilot(on);
        // Rust log here is only "policy cleared/set" — the egui UI
        // logged the longer reinstall/uninstall lines below instead.
        if (r['ok'] != true) _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _copilot = on);
          final notes = <String>[];
          if (on) {
            _logLine('Microsoft Copilot ON: policy cleared — reinstalling the Copilot app (winget, needs internet; this can take a few minutes and the app may pause).');
            _setProgress('Copilot: reinstalling the app (winget)…', 0.35);
            final m = await RustBridge.installCopilot();
            _logLines(m['log']);
            if ((m['message'] ?? '').toString().isNotEmpty) {
              _logLine((m['message'] ?? '').toString());
            }
            final installMsg = (m['message'] ?? '').toString();
            if (installMsg.contains('did not confirm')) {
              notes.add('App reinstall could not be verified.\n'
                  'The policy was cleared, but the Copilot app reinstall could not be verified.\n\n'
                  'Tried winget install for: Microsoft.Copilot_8wekyb3d8bbwe, Microsoft.Copilot, and by name "Copilot" (silent, agreements accepted), then checked whether the app is present. It was not confirmed present.\n\n'
                  'Check: internet connection, winget works (run "winget --version"), and no policy blocks the Microsoft Store. You can also install "Microsoft Copilot" from the Microsoft Store manually, then flip this toggle off and on again.');
            }
            _setProgress('Copilot: restoring taskbar pin…', 0.6);
            final pin = await RustBridge.repinCopilot();
            if (pin['result'] == 'already') {
              _logLine('Copilot taskbar pin was already there.');
            } else if (pin['result'] == 'created') {
              _logLine('Copilot taskbar pin recreated (best-effort — if the icon does not come back after Explorer restarts, pin it from Start).');
            } else {
              notes.add('Taskbar pin could not be recreated.\n'
                  'Copilot itself was restored (policy cleared, app reinstall attempted), but the taskbar pin could not be recreated.\n\n'
                  'Tried: copying a Copilot shortcut from the Start Menu into the pinned-taskbar folder, then creating an AppsFolder shortcut (shell:AppsFolder\\Microsoft.Copilot_8wekyb3d8bbwe!App) there. Windows has no supported pin API, so this step is best-effort.\n\n'
                  'Fix: open Start, find Copilot, right-click it and choose "Pin to taskbar".');
            }
          } else {
            _logLine("Microsoft Copilot OFF: policy set — uninstalling the Copilot app (the old policy/button alone does not remove the standalone app's taskbar icon).");
            _setProgress('Copilot: uninstalling the app…', 0.35);
            final m = await RustBridge.uninstallCopilot();
            _logLines(m['log']);
            if ((m['message'] ?? '').toString().isNotEmpty) {
              _logLine((m['message'] ?? '').toString());
            }
            final uninstallMsg = (m['message'] ?? '').toString();
            if (uninstallMsg.contains('did not confirm')) {
              notes.add('App removal could not be verified.\n'
                  'The policy was set, but the Copilot app is still present.\n\n'
                  'Tried: winget uninstall (Microsoft.Copilot_8wekyb3d8bbwe, Microsoft.Copilot, by name), the Programs and Features uninstaller for the exact "Copilot" entry, and AppxPackage removal, checking presence after each.\n\n'
                  'If an uninstall dialog appeared, answer Yes. Otherwise uninstall Copilot in Programs and Features (select Copilot > Uninstall), which shows the same dialog.');
            }
            _setProgress('Copilot: removing taskbar pin…', 0.6);
            final u = await RustBridge.unpinCopilot();
            if (u['removed'] == true) {
              _logLine('Copilot taskbar pin removed — the pinned Copilot app icon will be gone once Explorer restarts.');
            } else {
              _logLine('No Copilot taskbar pin link found — if the Copilot icon is still on the taskbar, right-click it and choose Unpin from taskbar.');
            }
          }
          _logLine('Restarting Explorer so the taskbar picks this up (the taskbar will briefly disappear and come back).');
          final e = await RustBridge.restartExplorer();
          _logLines(e['log']);
          if (on) {
            // Launch once: the taskbar icon often only appears
            // after Copilot has run a first time.
            _setProgress('Copilot: launching once so the icon appears…', 0.85);
            final l = await RustBridge.launchCopilot();
            if (l['launched'] == true) {
              _logLine('Copilot launched once so its taskbar icon appears.');
            } else {
              _logLine('Copilot launch did not confirm — if the taskbar icon is missing, open Copilot from Start once.');
              notes.add('Copilot was not confirmed running after launch. If the taskbar icon is missing, open Copilot from Start once and it should appear.');
            }
          }
          // Check the work before claiming done.
          _setProgress('Copilot: verifying…', 0.95);
          final v = await RustBridge.verifyCopilot(on);
          final checks = (v['checks'] as List? ?? const [])
              .map((c) => Map<String, dynamic>.from(c as Map))
              .toList();
          final lines = checks
              .map((c) =>
                  '${c['ok'] == true ? '✓' : '✗'} ${c['name']}: ${c['detail']}')
              .toList();
          for (final line in lines) {
            _logLine('Copilot check — $line');
          }
          final title =
              on ? 'Copilot is on' : 'Copilot is off';
          if (v['ok'] == true && notes.isEmpty) {
            _logLine('Microsoft Copilot ${on ? 'ON' : 'OFF'}: done, all checks passed.');
            await _infoDialog(
                '$title — done',
                'Checked after applying:\n\n${lines.join('\n')}');
          } else {
            final detail = StringBuffer()
              ..writeln('Checked after applying:')
              ..writeln()
              ..writeln(lines.join('\n'));
            if (notes.isNotEmpty) {
              detail
                ..writeln()
                ..writeln(notes.join('\n\n'));
            }
            await _surfaceFailure(
                'Copilot ${on ? 'restore' : 'removal'} incomplete',
                detail.toString().trim());
          }
        } else {
          await _surfaceFailure(
              'Copilot setting failed',
              'The Copilot policy change did not succeed, so the toggle was left unchanged and no install/uninstall was attempted.\n\n'
              'Tried to write: HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows\\WindowsCopilot\\TurnOffWindowsCopilot = ${on ? '0 (on)' : '1 (off)'} and HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\\ShowCopilotButton = ${on ? '1' : '0'}.\n\n'
              'Check: the app is running as Administrator (HKLM policy needs it). A managed/work PC policy may also override these values.');
        }
      }, label: 'Microsoft Copilot');

  Future<void> _promptRestartExplorer(String why) async {
    final yes = await _confirmDialog('Restart Explorer?',
        '$why\n\nRestart Explorer now so it takes effect? The taskbar will briefly disappear and come back. Open File Explorer windows will close.');
    if (yes == true) {
      _logLine('Restarting Explorer (the taskbar will briefly disappear and come back).');
      final e = await RustBridge.restartExplorer();
      _logLines(e['log']);
    } else {
      _logLine('Explorer not restarted — the change applies after the next Explorer restart or sign-in.');
    }
  }

  Future<void> _toggleClassicMenu(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Classic context menu: applying…', 0.5);
        final r = await RustBridge.applyClassicMenu(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _classicMenu = on);
          await _promptRestartExplorer(on
              ? 'Classic context menu is on: right-click will show the full menu directly, no Shift needed.'
              : 'Classic context menu is off: the Windows 11 menu is back.');
        } else {
          await _surfaceFailure(
              'Classic context menu failed',
              'The registry change did not succeed, so the toggle was left unchanged.\n\n'
              'Tried to ${on ? 'create' : 'delete'}: HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32 (empty default value = classic menu on).\n\n'
              'Check: the app is running as Administrator, and no policy is locking HKCU\\Software\\Classes. You can test manually in an elevated terminal:\n'
              'reg add "HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32" /ve /d "" /f\n'
              'then restart Explorer. To undo: reg delete "HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}" /f');
        }
      }, label: 'Classic context menu');

  Future<void> _resetDefaults() => _runBusy(() async {
        _setProgress('Resetting annoyances to Windows defaults (Copilot reinstall can take a few minutes)…', 0.3);
        final beforeTray = _trayAll;
        final beforeCopilot = _copilot;
        final beforeClassic = _classicMenu;
        _logLine("Resetting Windows Annoyances to Windows defaults (not your preferred settings): forced shutdown OFF, instant close OFF, welcome experience ON, show all tray icons OFF, Microsoft Copilot ON, classic context menu OFF, shortcut arrows shown.");
        final r = await RustBridge.resetDefaults();
        _logLines(r['log']);
        final s = await RustBridge.getStates();
        setState(() {
          _forcedShutdown = s['forced_shutdown'] == true;
          _instantClose = s['instant_close_frozen'] == true;
          _welcome = s['welcome_experience_on'] != false;
          _trayAll = s['show_all_tray_icons'] == true;
          _copilot = s['copilot_enabled'] != false;
          _classicMenu = s['classic_context_menu'] == true;
          _startWithWindows = s['start_with_windows'] == true;
          _closeToTray = s['close_to_tray'] == true;
          _hideShortcutArrows = s['hide_shortcut_arrows'] == true;
        });
        if (beforeTray != _trayAll || beforeCopilot != _copilot || beforeClassic != _classicMenu) {
          _logLine('Restarting Explorer so the taskbar picks up the reset (the taskbar will briefly disappear and come back).');
          _setProgress('Restarting Explorer…', 0.9);
          final e = await RustBridge.restartExplorer();
          _logLines(e['log']);
        }
      }, label: 'Reset to defaults', done: 'Reset to Windows defaults — done');


  // Audit: are the checked toggles still actually in effect?
  // Intended state is recorded on every flip (Rust side); audit
  // compares it against the full registry/system values, reports
  // pass/drift per toggle, and offers to reapply drifted ones.
  Future<void> _audit({bool afterReapply = false}) async {
    Map<String, dynamic>? result;
    await _runBusy(() async {
      _ownDialog();
      _setProgress('Audit: checking registry values…', 0.3);
      result = await RustBridge.auditAnnoyances({
        'forced_shutdown': _forcedShutdown,
        'instant_close_frozen': _instantClose,
        'welcome_experience_on': _welcome,
        'show_all_tray_icons': _trayAll,
        'copilot_enabled': _copilot,
        'classic_context_menu': _classicMenu,
        'start_with_windows': _startWithWindows,
        'close_to_tray': _closeToTray,
        'hide_shortcut_arrows': _hideShortcutArrows,
      });
      _setProgress('Audit: checking Copilot app/pin and tray icons…', 0.8);
    }, label: 'Audit');
    final r = result;
    if (r == null || !mounted) return;
    final items = (r['items'] as List? ?? const [])
        .map((i) => Map<String, dynamic>.from(i as Map))
        .toList();
    // Checked = intended, even where reality drifted.
    setState(() {
      for (final i in items) {
        final intended = i['intended'] == true;
        switch (i['id']) {
          case 'forced_shutdown': _forcedShutdown = intended; break;
          case 'instant_close_frozen': _instantClose = intended; break;
          case 'welcome_experience_on': _welcome = intended; break;
          case 'show_all_tray_icons': _trayAll = intended; break;
          case 'copilot_enabled': _copilot = intended; break;
          case 'classic_context_menu': _classicMenu = intended; break;
          case 'start_with_windows': _startWithWindows = intended; break;
          case 'close_to_tray': _closeToTray = intended; break;
          case 'hide_shortcut_arrows': _hideShortcutArrows = intended; break;
        }
      }
    });
    final lines = <String>[];
    for (final i in items) {
      final ok = i['ok'] == true;
      final status = (i['status'] ?? (ok ? 'pass' : 'drift')).toString();
      final tag = status == 'pass'
          ? '✓'
          : status == 'weaker'
              ? '⚠ WEAKER'
              : '✗ DRIFT';
      lines.add('$tag ${i['name']} — intended ${i['intended'] == true ? 'on' : 'off'}'
          '${status == 'weaker' ? ' (applied, but weaker than the current version applies it)' : ''}');
      _logLine('Audit $tag ${i['name']} (intended ${i['intended'] == true ? 'on' : 'off'})');
      for (final c in (i['checks'] as List? ?? const [])) {
        final cm = Map<String, dynamic>.from(c as Map);
        lines.add('    ${cm['ok'] == true ? '✓' : '✗'} ${cm['name']}: ${cm['detail']}');
        _logLine('  Audit check ${cm['ok'] == true ? '✓' : '✗'} ${cm['name']}: ${cm['detail']}');
      }
    }
    final drifted = (r['drifted'] as List? ?? const []).map((e) => e.toString()).toList();
    final driftTransition =
        auditDriftTransitionLine(_lastAuditDrift, drifted.toSet());
    _lastAuditDrift = drifted.toSet();
    if (driftTransition != null) diag.log(driftTransition);
    if (drifted.isEmpty) {
      _logLine('Audit: everything checked is still in effect.');
      await _infoDialog('Audit — all in effect ✓',
          'Everything checked is still in effect:\n\n${lines.join('\n')}');
      return;
    }
    _logLine('ERROR: Audit found drift/weaker settings in: ${drifted.join(', ')}');
    final reapply = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(afterReapply ? 'Audit — still not full strength' : 'Audit — drift / weaker settings found'),
        content: SingleChildScrollView(
            child: Text('Some settings are no longer fully in effect. '
                'DRIFT means reset (a Windows update can do that); '
                'WEAKER means applied by an older version at a lower '
                'strength than the current one (for example tray '
                'global switch only, or Copilot policy only without '
                'uninstalling the app). Reapplying upgrades them:\n\n${lines.join('\n')}')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Leave it')),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Reapply / upgrade')),
        ],
      ),
    );
    if (reapply != true) return;
    // Reapply through the normal toggle flows (progress + popups).
    // Forced/instant share timeouts: apply as a pair, instant wins.
    if (drifted.contains('instant_close_frozen') || drifted.contains('forced_shutdown')) {
      if (_instantClose) {
        await _toggleInstant(true);
      } else {
        await _toggleForced(_forcedShutdown);
      }
    }
    if (drifted.contains('welcome_experience_on')) await _toggleWelcome(_welcome);
    if (drifted.contains('show_all_tray_icons')) await _toggleTray(_trayAll);
    if (drifted.contains('copilot_enabled')) await _toggleCopilot(_copilot);
    if (drifted.contains('classic_context_menu')) await _toggleClassicMenu(_classicMenu);
    if (drifted.contains('start_with_windows')) await _toggleStartWithWindows(_startWithWindows);
    if (drifted.contains('close_to_tray')) await _toggleCloseToTray(_closeToTray);
    if (drifted.contains('hide_shortcut_arrows')) await _toggleHideShortcutArrows(_hideShortcutArrows);
    await _audit(afterReapply: true);
  }

  void _showAbout() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('About Utility Closet'),
        content: const SingleChildScrollView(
          child: Text(
            'Utility Closet v$appVersion\n\n'
            'All-in-one Windows maintenance:\n'
            '• Network drive and network location mapping\n'
            '• Printer add/remove\n'
            '• System File Checker (sfc /scannow)\n'
            '• DISM Windows image repair (Check / Scan / Restore Health)\n'
            '• Display cache reset\n'
            '• Icon cache rebuild\n'
            '• Forced shutdown toggle\n'
            '• Windows welcome experience toggle\n'
            '• Always show all tray icons toggle\n'
            '• Windows Annoyances Reset to defaults\n'
            '• Microsoft Copilot enable/disable toggle (off uninstalls the app, on reinstalls it)\n'
            '• Classic Windows 11 context menu toggle (full right-click menu, no Shift needed)\n'
            '• Audit button: checks every checked toggle is still in effect, offers to reapply drifted ones\n'
            '• Backup & restore (drives, printers, monitor layout) to Documents\\Utility Closet\n'
            '• Auto-update on opening (new versions and same-version patched builds), verified download, silent install + relaunch\n'
            '• Sidebar navigation + Overview dashboard',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Widget _card(String title, List<Widget> children) {
    return SizedBox(
      width: double.infinity,
      child: Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: navyCardBorder)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Container(
                  width: 3,
                  height: 16,
                  decoration: BoxDecoration(
                      color: teal, borderRadius: BorderRadius.circular(2))),
              const SizedBox(width: 8),
              Text(title,
                  style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                      color: navyText)),
            ]),
            const SizedBox(height: 10),
            ...children,
          ],
        ),
      ),
      ),
    );
  }

  // Two equal columns with a fixed gutter; columns keep natural
  // height, top-aligned, so wide windows use the width instead
  // of leaving a dead bottom half.
  Widget _twoCol(List<Widget> left, List<Widget> right) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: left)),
        const SizedBox(width: 16),
        Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: right)),
      ],
    );
  }

  Widget _pageOverview() {
    final configured =
        _drives.where((r) => r.path.trim().isNotEmpty).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Overview',
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
        const SizedBox(height: 2),
        const Text(
            'Everything at a glance — pick a section on the left for the full controls.'),
        const SizedBox(height: 14),
        _twoCol([
          _card('Network Drives & Locations', [
            Text('$configured drive(s)/location(s) in the app list, including ones this PC already had.'),
            const SizedBox(height: 10),
            FilledButton(
                onPressed: () => setState(() => _nav = Nav.drives),
                child: const Text('Open Network Drives & Locations')),
          ]),
          const SizedBox(height: 12),
          _card('Backup & Restore', [
            Text('Backups live in $_backupPath'),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              FilledButton(
                  onPressed: _exportBackup, child: const Text('Export Backup')),
              ElevatedButton(
                  onPressed: () => setState(() => _nav = Nav.backup),
                  child: const Text('Open Backup')),
            ]),
          ]),
        ], [
          _card('Printers', [
            Text('${_printers.length} printer(s) installed (loaded on launch; Refresh List re-scans).'),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              ElevatedButton(
                  onPressed: _refreshPrinters, child: const Text('Refresh List')),
              ElevatedButton(
                  onPressed: () => setState(() => _nav = Nav.printers),
                  child: const Text('Open Printers')),
            ]),
          ]),
          const SizedBox(height: 12),
          _card('Windows Annoyances', [
            Text(
                'Forced shutdown ${_forcedShutdown ? 'on' : 'off'} · Instant close ${_instantClose ? 'on' : 'off'} · Welcome experience ${_welcome ? 'on' : 'off'} · Tray icons ${_trayAll ? 'all shown' : 'normal'} · Copilot ${_copilot ? 'on' : 'off'} · Classic menu ${_classicMenu ? 'on' : 'off'} · Shortcut arrows ${_hideShortcutArrows ? 'hidden' : 'shown'}'),
            const SizedBox(height: 10),
            FilledButton(
                onPressed: () => setState(() => _nav = Nav.annoyances),
                child: const Text('Open Windows Annoyances')),
          ]),
        ]),
      ],
    );
  }

  Widget _pageDrives() {
    return _card('Network Drives & Locations', [
      ..._drives.asMap().entries.map((e) {
        final i = e.key;
        final row = e.value;
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              DropdownButton<String>(
                value: row.kind,
                underline: const SizedBox.shrink(),
                dropdownColor: navyCard,
                style: const TextStyle(color: navyText, fontSize: 14),
                items: const [
                  DropdownMenuItem(value: 'drive', child: Text('Drive')),
                  DropdownMenuItem(value: 'location', child: Text('Location')),
                ],
                onChanged: (v) => setState(() => row.kind = v ?? 'drive'),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: row.kind == 'drive' ? 60 : 140,
                child: TextField(
                  controller: row.labelCtrl,
                  decoration: InputDecoration(
                      hintText: row.kind == 'drive' ? 'X' : 'Name',
                      border: const OutlineInputBorder()),
                  onChanged: (v) => row.label = v,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: row.pathCtrl,
                  decoration: const InputDecoration(
                      hintText: r'\\SERVER\share',
                      border: OutlineInputBorder()),
                  onChanged: (v) => row.path = v,
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                  onPressed: () => setState(() => _drives.removeAt(i)),
                  style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFFF0A3A3)),
                  child: const Text('Remove')),
            ],
          ),
        );
      }),
      Row(children: [
        ElevatedButton(
            onPressed: () {
              if (_drives.length < 12) {
                setState(() => _drives.add(
                    DriveRowData(kind: 'drive', label: '', path: '')));
              }
            },
            child: const Text('Add Drive')),
        const SizedBox(width: 8),
        FilledButton(onPressed: _mapDrives, child: const Text('Map Drives')),
        const SizedBox(width: 8),
        ElevatedButton(onPressed: _disconnect, child: const Text('Disconnect')),
        const SizedBox(width: 8),
        ElevatedButton(
            onPressed: _loadExisting, child: const Text('Load Existing')),
      ]),
      const SizedBox(height: 8),
      const Text(
          'Drive = a letter-mapped drive (net use, e.g. X:). Location = a network location shortcut in This PC > Network locations, with no drive letter — just a name and a UNC path. This list always includes drives and locations this PC already has, whether or not the app configured them — it is scanned on launch, and Load Existing re-scans it. Removing a row only hides it until the next launch; Disconnect actually removes it. Map Drives adds both kinds; Disconnect removes both kinds.'),
    ]);
  }

  Widget _pagePrinters() {
    return _card('Printers', [
      ..._printerRows.asMap().entries.map((e) {
        final i = e.key;
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(children: [
            Expanded(
              child: TextFormField(
                key: ValueKey('printer-$i-$_printerVersion'),
                initialValue: _printerRows[i],
                decoration: const InputDecoration(
                    hintText: r'\\SERVER\Printer',
                    border: OutlineInputBorder()),
                onChanged: (v) => _printerRows[i] = v,
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
                onPressed: () => setState(() => _printerRows.removeAt(i)),
                style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFFF0A3A3)),
                child: const Text('Remove')),
          ]),
        );
      }),
      Row(children: [
        ElevatedButton(
            onPressed: () {
              if (_printerRows.length < 6) {
                setState(() => _printerRows.add(''));
              }
            },
            child: const Text('Add Printer')),
        const SizedBox(width: 8),
        FilledButton(
            onPressed: _addPrinters, child: const Text('Add Printers')),
        const SizedBox(width: 8),
        ElevatedButton(
            onPressed: _refreshPrinters, child: const Text('Refresh List')),
      ]),
      const SizedBox(height: 8),
      if (_printers.isNotEmpty) ...[
        // Fill the rest of the window height (minus the rows and
        // buttons above/below) so the list runs to the bottom of
        // the app; the action buttons sit below it in normal flow,
        // never overlapping list items.
        SizedBox(
          height: (MediaQuery.of(context).size.height /
                      _currentScale(context) -
                  285 -
                  _printerRows.length * 62)
              .clamp(180.0, 4000.0),
          child: ListView.builder(
            itemCount: _printers.length,
            itemBuilder: (ctx, i) => Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: _selectedPrinter == i
                    ? const Color(0xFF083E57)
                    : navySidebar,
                borderRadius: BorderRadius.circular(10),
                child: ListTile(
                  leading: Icon(Icons.print_outlined,
                      size: 18,
                      color: _selectedPrinter == i ? teal : navyMuted),
                  title: Text(_printers[i]),
                  selected: _selectedPrinter == i,
                  selectedColor: Colors.white,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                  onTap: () => setState(() => _selectedPrinter = i),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(children: [
          ElevatedButton(
              onPressed: _setDefaultPrinter,
              child: const Text('Set as Default')),
          const SizedBox(width: 8),
          ElevatedButton(
              onPressed: _removePrinter, child: const Text('Remove Printer')),
        ]),
      ] else
        const Text(
            'No printers installed on this PC (list loaded on launch; Refresh List re-scans).'),
      const SizedBox(height: 8),
      const Text(
          'Queue up printer paths, then Add Printers adds them all at once. Select a printer from the list below to set it as default or remove it.'),
    ]);
  }

  Widget _pageBackup() {
    return _twoCol([
      _card('Backup & Restore', [
        Wrap(spacing: 8, runSpacing: 8, children: [
          ElevatedButton(
              onPressed: _exportBackup, child: const Text('Export Backup')),
          ElevatedButton(
              onPressed: _importBackup, child: const Text('Import Backup')),
          ElevatedButton(
              onPressed: () async {
                await RustBridge.openBackupFolder();
              },
              child: const Text('Open Backup Folder')),
          ElevatedButton(
              onPressed: () async {
                final yes = await _confirmDialog(
                  'Delete Backups',
                  'This deletes the saved backups in Documents\\Utility Closet:\nUtilityCloset-Backup.json, Monitor-Layout.json, and the Display-*.reg files.\n\nIt does NOT change any live drive, printer, or monitor setting — it only removes the saved files, so Import will have nothing to restore until you Export again.\n\nContinue?',
                );
                if (yes == true) await _deleteBackups();
              },
              child: const Text('Delete Backups')),
        ]),
        const SizedBox(height: 8),
        Text('Saves to $_backupPath'),
        const Text(
            'Export snapshots what is actually on this PC right now: mapped network drives, installed printers, and the full monitor layout (position, size, primary display, orientation, refresh rate) — plus any drive/printer rows typed into the app that are not currently live. Import maps those drives back, re-adds the network printers, and applies the monitor layout to displays that are currently connected (missing displays are skipped, never forced). Display registry keys are also saved as Display-*.reg files in the same folder as a fallback.'),
      ]),
    ], [
      _card('Monitor Layout', [
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton(
              onPressed: _detectMonitors,
              child: const Text('Detect Monitors')),
          ElevatedButton(
              onPressed: _applyMonitorLayout,
              child: const Text('Apply Monitor Layout')),
        ]),
        const SizedBox(height: 8),
        if (_monitorsText.isEmpty)
          const Text(
              'Click Detect Monitors to list this PC\'s displays (device, resolution, position, primary, orientation, refresh rate) — that list is what gets backed up and restored.')
        else ...[
          const Text('Detected monitors:'),
          SelectableText(_monitorsText,
              style: const TextStyle(fontFamily: 'monospace')),
        ],
        const Text(
            'Detect also saves Monitor-Layout.json in the backup folder, so the layout can be applied on its own without a full backup. Apply only affects displays that are currently connected; missing displays are skipped, never forced.'),
      ]),
    ]);
  }

  Widget _pageRepairs() {
    return _twoCol([
      _card('System File Checker', [
        FilledButton(onPressed: _runSfc, child: const Text('Run SFC Scan')),
        const Text(
            'Scans and repairs protected Windows system files (sfc /scannow). Runs in its own window — takes 10-20 minutes.'),
      ]),
      const SizedBox(height: 12),
      _card('Display Cache', [
        FilledButton(
            onPressed: () async {
              final yes = await _confirmDialog(
                'Clear Display Cache',
                'This deletes the GPU display configuration keys from the registry.\n\nYou must RESTART your PC afterward for it to take effect.\n\nContinue?',
              );
              if (yes == true) await _clearDisplayCache();
            },
            child: const Text('Clear & Reset Display Cache')),
        const Text(
            'Deletes the GPU display configuration registry keys. You MUST restart your PC afterward.'),
      ]),
      const SizedBox(height: 12),
      _card('Icon Cache', [
        FilledButton(
            onPressed: () async {
              final yes = await _confirmDialog(
                'Rebuild Icon Cache',
                'Explorer will be restarted and the icon cache deleted.\n\nSAVE ALL OPEN WORK first.\n\nContinue?',
              );
              if (yes == true) await _rebuildIconCache();
            },
            child: const Text('Rebuild Icon Cache')),
        const Text(
            'Deletes the icon cache and restarts Explorer. Save all open work first.'),
      ]),
    ], [
      _card('DISM — Windows Image Repair', [
        Wrap(spacing: 8, runSpacing: 8, children: [
          ElevatedButton(
              onPressed: () => _runDism(
                  ['/Online', '/Cleanup-Image', '/CheckHealth'],
                  '/Online /Cleanup-Image /CheckHealth'),
              child: const Text('Check Health')),
          ElevatedButton(
              onPressed: () => _runDism(
                  ['/Online', '/Cleanup-Image', '/ScanHealth'],
                  '/Online /Cleanup-Image /ScanHealth'),
              child: const Text('Scan Health')),
          FilledButton(
              onPressed: () => _runDism(
                  ['/Online', '/Cleanup-Image', '/RestoreHealth'],
                  '/Online /Cleanup-Image /RestoreHealth'),
              child: const Text('Restore Health')),
        ]),
        const Text(
            'Check Health is a quick check for whether the image has been flagged as corrupted; Scan Health is a deeper scan for component store damage. Restore Health repairs the image, downloading replacement files via Windows Update — it takes a while (10-20+ minutes) and needs an internet connection for the download part. Each runs in its own window so you can watch progress.'),
        const Text(
            'This is the same repair as the PowerShell alternative (Repair-WindowsImage -Online -RestoreHealth) — no separate PowerShell button is needed.'),
      ]),
    ]);
  }

  Widget _toggleRow(String label, bool value, String brief,
      String details, String? warning, Future<void> Function(bool) onChanged,
      {bool sub = false}) {
    final row = Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 2),
      decoration: BoxDecoration(
        color: navySidebar,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: navyCardBorder),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4, right: 8),
                  child: Text(label,
                      style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: navyText)),
                ),
              ),
              Switch(
                value: value,
                onChanged: onChanged,
              ),
            ],
          ),
          Text(brief,
              style: const TextStyle(fontSize: 12.5, height: 1.35, color: navyMuted)),
          const Divider(height: 14),
          ExpansionTile(
            title: const Text('Details',
                style: TextStyle(fontSize: 13, color: navyText)),
            iconColor: navyMuted,
            collapsedIconColor: navyMuted,
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 8),
            dense: true,
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(details,
                  style: const TextStyle(color: navyMuted)),
              if (warning != null) ...[
                const SizedBox(height: 4),
                Text(warning,
                    style: const TextStyle(color: navyMuted)),
              ],
            ],
          ),
        ],
        ),
      ),
    );
    // Sub-checks stay aligned with the column grid (the old
    // 36px indent offset the whole right column); a cyan edge
    // marks them as belonging to the toggle above instead.
    if (!sub) return row;
    return Stack(children: [
      row,
      Positioned(
        left: 0,
        top: 10,
        bottom: 20,
        child: Container(
          width: 3,
          decoration: BoxDecoration(
              color: teal, borderRadius: BorderRadius.circular(2)),
        ),
      ),
    ]);
  }
  Widget _pageAnnoyances() {
    return _card('Windows Annoyances', [
      _twoCol([
      _toggleRow(
        'Force shutdown / restart (no warning)',
        _forcedShutdown,
        'Windows ends blocking apps itself at shutdown/restart instead of stopping at the warning.',
        "Changes what Windows' own Shut down / Restart buttons do: with this on, Windows ends blocking apps itself instead of stopping at the warning. Applies immediately — no reboot needed — and takes effect the next time Windows is told to shut down or restart.",
        'Warning: with this on, unsaved work in open apps can be lost, because Windows will no longer stop and ask.',
        _toggleForced,
      ),
      _toggleRow(
        'Instantly close frozen apps (no waiting)',
        _instantClose,
        'Frozen apps are ended after about 1 second instead of several.',
        'With this on, Windows treats an app as frozen and ends it after about 1 second, instead of waiting several seconds (and, at shutdown, up to 20 seconds) before acting. Applies immediately — no reboot needed.',
        "Warning: with this on, an app that is merely slow (not truly frozen) can be ended sooner, and unsaved work in it can be lost. This shares Windows' hung-app settings with Force shutdown above, so turning it on also turns Force shutdown on, and turning Force shutdown off turns this off.",
        _toggleInstant,
      ),
      _toggleRow(
        'Windows welcome experience after updates',
        _welcome,
        'The post-update "finish setting up" screen. Off suppresses it.',
        'This is the white post-update setup screen ("Let\'s finish setting up your device" / "Get even more out of Windows") with OneDrive backup, Microsoft 365, and similar prompts. Turning it off suppresses that screen.',
        'Note: Microsoft can reintroduce new prompts in major updates, so this suppresses the current screen rather than guaranteeing it never returns in any future form.',
        _toggleWelcome,
      ),
      _toggleRow(
        'Always show all taskbar tray icons',
        _trayAll,
        'Every tray icon stays visible, none hidden in the overflow menu. Restarts Explorer.',
        'Stops Windows hiding system-tray icons in the overflow menu behind the up-arrow, so every notification-area icon stays visible on the taskbar. Applying this restarts Explorer — the taskbar will briefly disappear and come back.',
        'Caveat: this also promotes every current per-app tray icon (IsPromoted) and reapplies after restarting Explorer. An app that appears later can register a fresh hidden icon; while Utility Closet is resident (tray icon present) the watcher re-promotes new icons every 30 seconds, restarting Explorer once if a stuck set will not move. Turning it off restores each icon previous setting.',
        _toggleTray,
      ),
      _toggleRow(
        'Start with Windows (minimized to tray)',
        _startWithWindows,
        'Boots with Windows, hidden in the tray. Click the tray icon to open.',
        'Adds a per-user Run entry that launches Utility Closet with --tray at sign-in, so it starts minimized to the system tray instead of opening a window. Right-click the tray icon for Open / Quit. Turning this off removes the Run entry. Note: the app runs as Administrator, so Windows may show a UAC prompt at sign-in.',
        null,
        _toggleStartWithWindows,
        sub: true,
      ),
      _toggleRow(
        'Close minimizes to tray',
        _closeToTray,
        'X hides the window instead of quitting. Quit from the tray icon.',
        'With this on, clicking X minimizes Utility Closet to the system tray and it keeps running in the background (including the tray-icon watcher). Right-click the tray icon and choose Open to bring it back, or Quit to exit fully. With this off, X quits normally.',
        null,
        _toggleCloseToTray,
        sub: true,
      ),
      ], [
      _toggleRow(
        'Microsoft Copilot in Windows',
        _copilot,
        'Off uninstalls the Copilot app and sets the policy; on reinstalls it. Restarts Explorer.',
        'Turning it off uninstalls the Microsoft Copilot app in whatever form it is installed — Store app, winget by name, or its Programs and Features uninstaller — and sets the TurnOffWindowsCopilot policy; turning it back on clears the policy and reinstalls the app via winget (needs internet, can take a few minutes). Applying this restarts Explorer — the taskbar will briefly disappear and come back.',
        'Caveat: this covers the Microsoft Copilot app only, not Microsoft 365 Copilot (a different app, left alone). A major Windows update can occasionally reset policy keys or re-provision the app, so the toggle may need a re-click after one of those. Turning it off also removes the pinned Copilot icon from the taskbar (best-effort, via the pinned-shortcut folder); turning it back on reinstalls the app, clears the policy, and makes a best-effort attempt to restore the taskbar pin (Windows has no supported pin API, so if the icon does not come back, pin it from Start).',
        _toggleCopilot,
      ),
      _toggleRow(
        'Classic context menu (full right-click menu)',
        _classicMenu,
        'Right-click shows the full menu directly, no Shift or "Show more options" needed.',
        'Windows 11 hides the real right-click menu behind "Show more options" unless you Shift+right-click. With this on, right-click shows the full classic menu directly. Turning it off brings the Windows 11 menu back. Either way you will be asked whether to restart Explorer so it takes effect.',
        'Note: this is per-user and fully reversible. A major Windows update could reset it, in which case just flip the toggle again.',
        _toggleClassicMenu,
      ),
      _toggleRow(
        'Hide shortcut arrows',
        _hideShortcutArrows,
        'Desktop shortcut icons lose the little arrow overlay. Restarts Explorer.',
        'Points the shortcut-overlay icon (Shell Icons value 29) at a blank icon, so shortcuts look like regular icons. Turning it off deletes the value and the arrows come back. Either way you will be asked whether to restart Explorer so it takes effect.',
        null,
        _toggleHideShortcutArrows,
      ),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton(
            onPressed: () => _audit(),
            child: const Text('Audit — still in effect?')),
        ElevatedButton(
            onPressed: _resetDefaults, child: const Text('Reset to defaults')),
      ]),
      const Padding(
        padding: EdgeInsets.only(top: 6, bottom: 6),
        child: Text(
            'Audit checks every toggle above against the actual registry/system values (Windows updates can quietly reset them) and offers to reapply anything that drifted.',
            style: TextStyle(fontSize: 12)),
      ),
      const ExpansionTile(
        title: Text('About Reset to defaults', style: TextStyle(fontSize: 13)),
        tilePadding: EdgeInsets.zero,
        childrenPadding: EdgeInsets.only(bottom: 8),
        dense: true,
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
          '"Defaults" here means Windows\' own defaults, not your preferred settings: forced shutdown OFF, instant close OFF, welcome experience ON (the post-update setup screen is allowed again — that is the Windows default, even though you will usually have it off), show all tray icons OFF, Microsoft Copilot ON (reinstalled if it was removed), and classic context menu OFF (Windows 11 menu back), and shortcut arrows shown. This covers every toggle on this page. If the tray-icons or Copilot state changed, Explorer restarts once so the taskbar picks it up.'),
        ],
      ),
      ]),
    ]);
  }

  Widget _pageLog() {
    return _card('Log', [
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton(
            onPressed: () async {
              // Newest ~24,000 characters of whole lines from
              // the persistent diagnostics log (the in-app log
              // is the fallback), sanitized, with a header —
              // never the whole ~1 MB file. Read the clipboard
              // back and log whether it matches.
              try {
                final source = diag.readAll();
                final copySource = source.isNotEmpty ? source : _log;
                final copy = buildCopyLog(copySource,
                    healthSummary: _healthSummary(copySource));
                await Clipboard.setData(ClipboardData(text: copy.text));
                String readback;
                try {
                  final back =
                      await Clipboard.getData(Clipboard.kTextPlain);
                  readback = back?.text == copy.text
                      ? 'readback ok'
                      : 'readback MISMATCH '
                          '(${back?.text?.length ?? 0} chars read back)';
                } catch (e) {
                  readback = 'readback unavailable ($e)';
                }
                _logLine('Log copied to clipboard: newest '
                    '${copy.copiedLines} of ${copy.totalLines} lines, '
                    '${copy.text.length} chars, $readback. '
                    'Persistent log: utilitycloset.log '
                    'in %APPDATA%\\UtilityCloset.');
              } catch (e) {
                _logLine('ERROR: Copy Log failed: $e');
              }
            },
            child: const Text('Copy Log')),
        FilledButton(
            onPressed: () async {
              // Draft only: the browser opens a prefilled
              // GitHub issue with the newest (redacted) log
              // lines; reviewing and submitting are the
              // user's call. Nothing uploads from here.
              final sendSource = diag.readAll();
              final url = sendLogIssueUrl(sendSource, appVersion,
                  healthSummary: _healthSummary(sendSource));
              try {
                final proc = await Process.start(
                    'rundll32', ['url.dll,FileProtocolHandler', url]);
                _spawnLog('rundll32', ['url.dll,FileProtocolHandler', url],
                    proc.pid, 'user action: Send log issue draft in browser');
                _logLine('GitHub issue draft opened with the log '
                    'tail — review it there, then submit.');
              } catch (_) {
                _logLine('Could not open a browser for the issue '
                    'draft. Copy Log and paste it into a new issue '
                    'at github.com/shawnrodis/UtilityCloset/issues.');
              }
            },
            child: const Text('Send log')),
        FilledButton(
            onPressed: () async {
              // Same shape as a crash report: a timestamped,
              // sanitized bundle in the real Downloads folder,
              // ready to upload. Nothing is sent automatically.
              try {
                final r = await RustBridge.exportLogsDownloads();
                _logLines(r['log']);
                if (r['ok'] == true) {
                  _logLine('Upload this file from Downloads: '
                      '${r['name']}');
                }
              } catch (e) {
                _logLine('ERROR: Export logs to Downloads failed: $e');
              }
            },
            child: const Text('Export logs to Downloads')),
      ]),
      const Padding(
        padding: EdgeInsets.only(top: 6),
        child: Text(
            'Send log opens a prefilled GitHub issue with the newest '
            'log lines for you to review and submit. Export logs '
            'writes a diagnostics file to Downloads to upload. '
            'Nothing is sent automatically.',
            style: TextStyle(fontSize: 12)),
      ),
      const SizedBox(height: 8),
      SizedBox(
        height: (MediaQuery.of(context).size.height /
                    _currentScale(context) -
                // Buttons row + Send log note above the log.
                190)
            .clamp(200.0, 4000.0),
        child: SingleChildScrollView(
          controller: _logScroll,
          child: SelectableText(_log,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5, height: 1.45)),
        ),
      ),
    ]);
  }

  // Uniform scale on every tab (see uiScaleForSize): based on
  // the tallest section, so the sidebar and every section stay
  // fully visible and switching tabs never rescales the UI.
  // Expanding a Details section can still scroll, by design.
  double _currentScale(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return uiScaleForSize(size.width, size.height);
  }

  Widget _body() {
    switch (_nav) {
      case Nav.overview:
        return _pageOverview();
      case Nav.drives:
        return _pageDrives();
      case Nav.printers:
        return _pagePrinters();
      case Nav.backup:
        return _pageBackup();
      case Nav.repairs:
        return _pageRepairs();
      case Nav.annoyances:
        return _pageAnnoyances();
      case Nav.log:
        return _pageLog();
    }
  }

  @override
  Widget build(BuildContext context) {
    final navIndex = Nav.values.indexOf(_nav);
    return RepaintBoundary(
      key: _shotKey,
      child: Scaffold(
      // Fit-to-window scale (see uiScaleForSize): both width and
      // height fit, so everything stays visible at any size. The
      // SizedBox below is exactly the window size divided by the
      // scale, and every card stretches to fill the width.
      body: LayoutBuilder(builder: (context, constraints) {
        final scale =
            uiScaleForSize(constraints.maxWidth, constraints.maxHeight);
        final logicalWidth = constraints.maxWidth / scale;
        final logicalHeight = constraints.maxHeight / scale;
        // FittedBox, not Transform.scale + OverflowBox: that pair
        // painted fine but broke hit-testing when scale < 1. The
        // OverflowBox's own size stayed clamped to the window, so
        // taps inverse-mapped to logical coordinates past the
        // window's width/height (the lower/right part of the UI,
        // e.g. the Audit button) were rejected before reaching
        // any control. FittedBox scales the logical canvas to the
        // window and inverse-transforms hit tests over the whole
        // window, so every button stays clickable at any scale.
        // The logical canvas has the window's aspect ratio, so
        // BoxFit.fill is a uniform scale, never a stretch.
        // The SizedBox forces the FittedBox to the full window
        // size: under loose constraints a FittedBox sizes itself
        // to its child and would never scale up when maximized.
        return SizedBox(
          width: constraints.maxWidth,
          height: constraints.maxHeight,
          child: FittedBox(
          fit: BoxFit.fill,
          alignment: Alignment.topLeft,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(
              width: logicalWidth,
              height: logicalHeight,
              child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: (logicalWidth * 0.2).clamp(200.0, 260.0),
            child: Material(
              color: navySidebar,
              child: CustomScrollView(
              slivers: [
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Utility Closet',
                            style: TextStyle(
                                fontSize: 20, fontWeight: FontWeight.w700)),
                        SizedBox(height: 2),
                        Text('v$appVersion',
                            style: TextStyle(
                                fontSize: 12, color: navyMuted)),
                      ],
                    ),
                  ),
                  ...List.generate(navLabels.length, (i) {
                    final selected = i == navIndex;
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(8, 1, 8, 1),
                      child: ListTile(
                        leading: Icon(navIcons[i],
                            size: 19,
                            color: selected ? teal : navyMuted),
                        horizontalTitleGap: 10,
                        minLeadingWidth: 20,
                        title: Text(navLabels[i],
                            style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color:
                                    selected ? Colors.white : navyText)),
                        selected: selected,
                        selectedTileColor: const Color(0xFF083E57),
                        selectedColor: Colors.white,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                        onTap: () => _selectNav(i, 'sidebar'),
                      ),
                    );
                  }),
                  const SizedBox(height: 2),
                  const Divider(height: 1),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: FilledButton(
                        onPressed: _updaterLocked
                            ? null
                            : () {
                                _buttonHit('Check for updates');
                                _checkUpdates(silent: false);
                              },
                        child: Text(_updaterLocked &&
                                _updateLock.action == 'check'
                            ? 'Working…'
                            : 'Check for updates')),
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: _updaterLocked
                            ? null
                            : () {
                                _buttonHit('Reinstall / patch');
                                _reinstallPatch();
                              },
                        child: Text(_updaterLocked &&
                                _updateLock.action == 'reinstall'
                            ? 'Working…'
                            : 'Reinstall / patch')),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Text(
                        'Reinstall downloads the latest release and installs it over this copy — use it to repair a broken install.',
                        style: TextStyle(fontSize: 11)),
                  ),
                  if (_updaterLocked)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                      child: Row(children: [
                        const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(
                                strokeWidth: 2)),
                        const SizedBox(width: 6),
                        Expanded(
                            child: Text(
                                _updateLock.progress.isNotEmpty
                                    ? _updateLock.progress
                                    : _updateDownloading
                                        ? 'Downloading… ${(_updateProgress * 100).toStringAsFixed(0)}%'
                                        : 'Checking for updates…',
                                style: const TextStyle(fontSize: 11))),
                      ]),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Text(_updateStatus,
                        style: const TextStyle(
                            fontSize: 11, color: navyMuted),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis),
                  ),
                  if (_updateFallbackInstaller.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: ElevatedButton(
                          onPressed: _updaterLocked
                              ? null
                              : () {
                                  _buttonHit('Run installer manually');
                                  _runFallbackInstaller();
                                },
                          child: const Text('Run installer manually')),
                    ),
                  if (_updateFallbackPage.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: ElevatedButton(
                          onPressed: () {
                            _buttonHit('Open releases page');
                            _openReleasesPage();
                          },
                          child: const Text('Open releases page')),
                    ),
                  const SizedBox(height: 6),
                  const Divider(),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: () {
                          _buttonHit('About');
                          _showAbout();
                        },
                        child: const Text('About')),
                  ),
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: (_capturing || _busy)
                            ? null
                            : () {
                                _buttonHit('Capture all sections');
                                _captureAllSections();
                              },
                        child: const Text('Capture all sections')),
                  ),
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: () {
                          _buttonHit('Open folder');
                          _openScreenshotFolder();
                        },
                        child: const Text('Open folder')),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Text(
                        'Capture saves every section, scrolled top to bottom, as PNGs in your Downloads folder.',
                        style: TextStyle(fontSize: 11)),
                  ),
                  if (_shotStatus.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(_shotStatus),
                    ),
                  const SizedBox(height: 6),
                  ],
                  ),
                ),
              ],
              ),
            ),
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: CustomScrollView(
              controller: _contentScroll,
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.all(12),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_changelog != null)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                          'Updated to v${_changelog!['version']}',
                                          style: const TextStyle(
                                              fontWeight: FontWeight.bold)),
                                      if ((_changelog!['notes'] ?? '')
                                          .toString()
                                          .trim()
                                          .isNotEmpty)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 4),
                                          child: Text(
                                              (_changelog!['notes'] ?? '')
                                                  .toString()
                                                  .trim(),
                                              maxLines: 6,
                                              overflow:
                                                  TextOverflow.ellipsis),
                                        ),
                                    ]),
                              ),
                              TextButton(
                                  onPressed: _dismissChangelog,
                                  child: const Text('Dismiss')),
                            ]),
                      ),
                    ),
                  if (_updateInfo != null)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(children: [
                          Expanded(
                            child: Text(
                                _updateInfo!['patch'] == true
                                    ? 'Patched build v${_updateInfo!['version']} found — installing automatically, no press needed'
                                    : 'Update v${_updateInfo!['version']} found (you have v$appVersion) — installing automatically, no press needed',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                          ),
                          if (_updateDownloading)
                            Text(
                                'Downloading… ${(_updateProgress * 100).toStringAsFixed(0)}%'),
                        ]),
                      ),
                    ),
                  if (_busy || _updaterLocked) ...[
                    LinearProgressIndicator(
                        value: _updateDownloading
                            ? _updateProgress
                            : _updaterLocked && !_busy
                                ? null
                                : _progressValue),
                    if (_progressLabel != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(_progressLabel!,
                            style: const TextStyle(fontSize: 12)),
                      ),
                  ],
                  _body(),
                  if (!_started) const Text('Loading…'),
                  ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
              ),
          ),
          ),
        );
      }),
      ),
    );
  }
}
