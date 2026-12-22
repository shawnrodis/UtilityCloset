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
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'rust_bridge.dart';

const String appVersion = '1.2.5';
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

bool startMinimizedToTray = false;
void main(List<String> args) {
  startMinimizedToTray = args.contains('--tray');
  // One instance only: a second launch focuses the running
  // window (a --tray launch exits quietly) instead of opening
  // another copy with its own tray icon.
  if (!RustBridge.claimSingleInstance(tray: startMinimizedToTray)) {
    exit(0);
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

class _ClosetHomeState extends State<ClosetHome> {
  Nav _nav = Nav.overview;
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
  bool _printScreenSnipping = false;
  bool _hideShortcutArrows = false;
  Timer? _trayPoll;
  Timer? _watchTimer;
  String _backupPath = '';
  String _log = '';
  String _updateStatus = '';
  Map<String, dynamic>? _updateInfo;
  bool _updateDismissed = false;
  bool _updateDownloading = false;
  double _updateProgress = 0;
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

  @override
  void initState() {
    super.initState();
    _startup();
  }

  String _ts() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(n.hour)}:${p(n.minute)}:${p(n.second)}';
  }

  void _logLine(String msg) {
    final wasNearBottom = !_logScroll.hasClients ||
        _logScroll.position.maxScrollExtent - _logScroll.offset < 120;
    setState(() {
      _log += '[${_ts()}] $msg\n';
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

  void _logLines(dynamic logs) {
    if (logs is List) {
      for (final l in logs) {
        final s = l.toString();
        if (s.isNotEmpty) _logLine(s);
      }
    }
  }

  Future<void> _startup() async {
    try {
      final states = await RustBridge.getStates();
      final drivesRaw = await RustBridge.loadConfig();
      final drives = drivesRaw
          .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
          .toList();
      setState(() {
        _forcedShutdown = states['forced_shutdown'] == true;
        _instantClose = states['instant_close_frozen'] == true;
        _welcome = states['welcome_experience_on'] != false;
        _trayAll = states['show_all_tray_icons'] == true;
        _copilot = states['copilot_enabled'] != false;
        _classicMenu = states['classic_context_menu'] == true;
        _startWithWindows = states['start_with_windows'] == true;
        _closeToTray = states['close_to_tray'] == true;
        _printScreenSnipping = states['print_screen_snipping'] == true;
        _hideShortcutArrows = states['hide_shortcut_arrows'] == true;
        _backupPath = (states['backup_file_path'] ?? '').toString();
        _drives = drives;
      });
      // Auto-detect on launch, like egui: drives/locations this PC
      // already has, whether or not the app configured them.
      final existing = await RustBridge.loadExisting(_drives);
      _logLines(existing['log']);
      if (existing['drives'] is List) {
        setState(() {
          _drives = (existing['drives'] as List)
              .map((e) => DriveRowData.fromJson(e as Map<String, dynamic>))
              .toList();
        });
      }
      final pr = await RustBridge.refreshPrinters();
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
      _logLine('Utility Closet started (running as Administrator).');
      await _initTray();
      _checkUpdates(silent: true);
      // Tray app runs for days: re-check periodically so patched
      // builds are noticed without a restart.
      Timer.periodic(const Duration(minutes: 10),
          (_) => _checkUpdates(silent: true));
    } catch (e) {
      _logLine('Startup failed: $e');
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
    _trayPoll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
      try {
        final r = await RustBridge.trayPoll();
        _logLines(r['log']);
        if (r['event'] == 'quit') exit(0);
        // Reopening from the tray counts as an opening: re-check
        // for updates so a patch published while hidden is noticed.
        if (r['event'] == 'open') _checkUpdates(silent: true);
      } catch (_) {}
    });
    _watchTimer?.cancel();
    _watchTimer = Timer.periodic(const Duration(seconds: 60), (_) async {
      if (!_trayAll) return;
      try {
        final r = await RustBridge.watchTray();
        _logLines(r['log']);
      } catch (_) {}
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

  Future<void> _togglePrintScreenSnipping(bool on) => _runBusy(() async {
        _ownDialog();
        _setProgress('Print Screen snipping: applying…', 0.5);
        final r = await RustBridge.applyPrintScreenSnipping(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _printScreenSnipping = on);
        } else {
          await _surfaceFailure('Print Screen snipping failed',
              'The setting could not be applied, so the toggle was left unchanged. Check the Log for detail.');
        }
      }, label: 'Print Screen snipping');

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

  // Checked on every opening (silent) and from the sidebar button
  // (manual). The Rust core compares the latest release version and
  // the asset fingerprint (name|size|updated_at|digest) against the
  // installed asset, so a same-version patched build is offered too.
  // Dismissal is per asset: silent checks stay quiet for that exact
  // asset, manual checks always show it.
  Future<void> _checkUpdates({bool silent = false}) async {
    if (!silent) { setState(() => _updateStatus = 'Checking…'); _setProgress('Checking for updates…', 0.5); }
    try {
      final r = await RustBridge.checkUpdate(appVersion, manual: !silent);
      if (r['available'] == true) {
        setState(() {
          _updateInfo = r;
          _updateDismissed = false;
          _updateStatus = r['patch'] == true
              ? 'Patched build available — same version, newer build.'
              : '';
        });
      } else if (r['status'] == 'up_to_date' || r['status'] == 'older') {
        setState(() {
          _updateInfo = null;
          if (!silent) {
            _updateStatus = r['status'] == 'older'
                ? 'Latest release is v${r['latest_version']}, older than your v$appVersion — no downgrade offered.'
                : "You're up to date (v$appVersion).";
          }
        });
      } else if (!silent) {
        setState(() =>
            _updateStatus = "Couldn't reach GitHub — check your connection and try again.");
      }
    } catch (_) {
      if (!silent) {
        setState(() =>
            _updateStatus = "Couldn't reach GitHub — check your connection and try again.");
      }
    }
  }

  Future<void> _dismissUpdate() async {
    final fp = (_updateInfo?['fingerprint'] ?? '').toString();
    setState(() => _updateDismissed = true);
    if (fp.isNotEmpty) {
      try {
        await RustBridge.dismissUpdate(fp);
      } catch (_) {
        // Dismissal persistence is best-effort; the banner is
        // already hidden for this session either way.
      }
    }
  }

  Future<void> _openReleasesPage() async {
    final url = _updateFallbackPage.isNotEmpty
        ? _updateFallbackPage
        : 'https://github.com/shawnrodis/UtilityCloset/releases/latest';
    try {
      await Process.start('rundll32', ['url.dll,FileProtocolHandler', url]);
    } catch (_) {
      setState(() => _updateStatus = 'Open $url in your browser to update manually.');
    }
  }

  Future<void> _runFallbackInstaller() async {
    if (_updateFallbackInstaller.isEmpty) return;
    final fp = (_updateInfo?['fingerprint'] ?? '').toString();
    final launched = await RustBridge.launchInstaller(
        _updateFallbackInstaller,
        fingerprint: fp,
        silent: false);
    if (launched['ok'] == true) exit(0);
    setState(() => _updateStatus =
        'Could not launch the installer — run ${_updateFallbackInstaller} yourself, or use the releases page.');
  }

  Future<void> _downloadAndInstallUpdate(
      [Map<String, dynamic>? explicitInfo]) async {
    final info = explicitInfo ?? _updateInfo;
    if (info == null) return;
    final url = (info['asset_url'] ?? '').toString();
    final name = (info['asset_name'] ?? '').toString();
    final version = (info['version'] ?? '').toString();
    if (url.isEmpty || name.isEmpty) return;
    // Exact asset name for this release, checked before downloading
    // (and again by the Rust verifier before anything runs).
    if (version.isNotEmpty && name != 'UtilityCloset-Setup-v$version.exe') {
      setState(() {
        _updateStatus =
            'Unexpected update file name "$name" — refusing to download it. Use the releases page instead.';
        _updateFallbackPage =
            'https://github.com/shawnrodis/UtilityCloset/releases/latest';
      });
      return;
    }
    _setProgress('Update: downloading…', 0);
    setState(() {
      _updateDownloading = true;
      _updateProgress = 0;
      _updateFallbackInstaller = '';
      _updateFallbackPage = '';
    });
    File? dest;
    try {
      final req = await http.Client().send(http.Request('GET', Uri.parse(url)));
      if (req.statusCode != 200) throw StateError('HTTP ${req.statusCode}');
      final total = req.contentLength ?? (info['asset_size'] as int? ?? 0);
      dest = File('${Directory.systemTemp.path}\\$name');
      final sink = dest.openWrite();
      var got = 0;
      await for (final chunk in req.stream) {
        sink.add(chunk);
        got += chunk.length;
        if (total > 0) { setState(() => _updateProgress = got / total); _setProgress('Update: downloading… ${(got / total * 100).toStringAsFixed(0)}%', got / total); }
      }
      await sink.close();
      // Verify before launching: exact name, size, MZ header, and
      // SHA-256 against GitHub's digest. A redirect/error page or a
      // truncated/tampered file must never be run as an installer,
      // and must never exit the app.
      _setProgress('Update: verifying download…', 0.95);
      final verified = await RustBridge.verifyDownload(
        dest.path,
        name,
        (info['asset_size'] as int?) ?? total,
        (info['asset_digest'] ?? '').toString(),
      );
      if (verified['ok'] != true) {
        throw StateError(
            (verified['error'] ?? 'Download verification failed').toString());
      }
      setState(() =>
          _updateStatus = 'Verified $name — installing silently, Utility Closet will relaunch…');
      _setProgress('Update: installing silently, will relaunch…', 1);
      final launched = await RustBridge.launchInstaller(dest.path,
          fingerprint: (info['fingerprint'] ?? '').toString(), silent: true);
      if (launched['ok'] != true) throw StateError('Installer launch failed');
      // The helper waits 2s, installs silently (interactive fallback
      // if that fails), records the asset fingerprint, and relaunches.
      exit(0);
    } catch (e) {
      _setProgress('', 0);
      await _surfaceFailure('Update failed',
          '$e\n\nYou can run the downloaded installer yourself or grab it from the releases page. See the Log.');
      setState(() {
        _updateDownloading = false;
        _updateStatus =
            'Update failed ($e). You can run the downloaded installer yourself or grab it from the releases page.';
        _updateFallbackInstaller = dest?.path ?? '';
        _updateFallbackPage =
            (info['page_url'] ?? 'https://github.com/shawnrodis/UtilityCloset/releases/latest')
                .toString();
      });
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
    setState(() => _updateStatus = 'Preparing reinstall…');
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
        setState(() => _updateStatus =
            'Could not prepare reinstall (HTTP ${resp.statusCode}).');
        return;
      }
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final tag =
          ((body['tag_name'] as String?) ?? '').replaceAll(RegExp(r'^v'), '');
      if (tag.isEmpty) {
        setState(() => _updateStatus =
            'Could not prepare reinstall (no releases found).');
        return;
      }
      if (_versionNewer(appVersion, tag)) {
        setState(() => _updateStatus =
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
        setState(() => _updateStatus =
            'Reinstall file not found on the releases page.');
        return;
      }
      setState(() => _updateStatus = _versionNewer(tag, appVersion)
          ? 'Installing v$tag (you have v$appVersion) — downloading…'
          : 'Reinstalling v$tag over this copy — downloading…');
      final size = (asset['size'] as int?) ?? 0;
      final updatedAt = (asset['updated_at'] as String?) ?? '';
      final digest = (asset['digest'] as String?) ?? '';
      await _downloadAndInstallUpdate({
        'version': tag,
        'asset_url': assetUrl,
        'asset_name': expected,
        'asset_size': size,
        'asset_updated_at': updatedAt,
        'asset_digest': digest,
        'fingerprint': '$expected|$size|$updatedAt|$digest',
        'page_url': (body['html_url'] as String?) ??
            'https://github.com/shawnrodis/UtilityCloset/releases/latest',
      });
    } catch (e) {
      setState(() => _updateStatus = 'Could not prepare reinstall: $e');
    }
  }

  // ---------------------------------------------------------- Screenshots
  // Sidebar > Capture all sections: every section top to bottom as
  // PNGs, mirroring File Namer AI.
  // Stable filenames, overwritten each run, in the Downloads folder.

  Directory _downloadsDir() {
    // Resolve the real Downloads known folder: it is often
    // redirected (OneDrive, another drive), so assuming it lives
    // inside the user profile can be the wrong place entirely.
    try {
      final r = Process.runSync('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders',
        '/v',
        '{374DE290-123F-4565-9164-39C4925E467B}',
      ]);
      if (r.exitCode == 0) {
        final m = RegExp(r'REG_(?:EXPAND_)?SZ\s+(.+)$', multiLine: true)
            .firstMatch(r.stdout.toString());
        var path = m?.group(1)?.trim() ?? '';
        path = path.replaceAllMapped(RegExp(r'%([^%]+)%'), (mm) {
          return Platform.environment[mm.group(1)] ?? mm.group(0)!;
        });
        if (path.isNotEmpty) return Directory(path);
      }
    } catch (_) {
      // Fall through to the profile default below.
    }
    final home = Platform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty) {
      return Directory(p.join(home, 'Downloads'));
    }
    return Directory(
        p.join(Directory.systemTemp.path, 'UtilityCloset-screenshots'));
  }

  Future<void> _openScreenshotFolder() async {
    final dir = _downloadsDir();
    try {
      await dir.create(recursive: true);
      await Process.start('explorer.exe', [dir.path]);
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
        setState(() => _nav = nav);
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
    } catch (e) {
      if (mounted) setState(() => _shotStatus = 'Screenshot failed: $e');
    } finally {
      if (mounted) {
        setState(() => _nav = originalNav);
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
    if (_busy) return;
    _suppressDone = false;
    setState(() {
      _busy = true;
      _progressLabel = label;
      _progressValue = null; // indeterminate until a step sets it
    });
    Object? error;
    try {
      await fn();
    } catch (e) {
      error = e;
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
        _setProgress('Tray icons: applying…', 0.3);
        var r = await RustBridge.applyTray(on);
        _logLines(r['log']);
        if (r['ok'] == true) {
          setState(() => _trayAll = on);
          _setProgress('Tray icons: restarting Explorer…', 0.6);
          _logLine('Restarting Explorer so the taskbar picks this up (the taskbar will briefly disappear and come back).');
          final e = await RustBridge.restartExplorer();
          _logLines(e['log']);
          // Explorer can rewrite per-app promotion on restart,
          // so reapply and verify after it comes back.
          _setProgress('Tray icons: reapplying and verifying…', 0.9);
          r = await RustBridge.applyTray(on);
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
            await _infoDialog(
                on ? 'All tray icons shown — done' : 'Tray icons back to normal — done',
                'Checked after applying:\n\n${lines.join('\n')}');
          } else {
            await _surfaceFailure(
                'Tray icons change incomplete',
                'Checked after applying:\n\n${lines.join('\n')}\n\n'
                'Tried EnableAutoTray, NoAutoTrayNotify, and IsPromoted on every NotifyIconSettings entry, then reapplied after restarting Explorer.\n\n'
                'A newly appearing app can register a fresh demoted icon later; flip this toggle off and on to promote it too.');
          }
        } else {
          await _surfaceFailure(
              'Tray icons change failed',
              'The registry change did not succeed or verify, so the toggle was left unchanged.\n\n'
              'Tried EnableAutoTray, NoAutoTrayNotify, and IsPromoted on every NotifyIconSettings entry.');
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
        _logLine("Resetting Windows Annoyances to Windows defaults (not your preferred settings): forced shutdown OFF, instant close OFF, welcome experience ON, show all tray icons OFF, Microsoft Copilot ON, classic context menu OFF, Print Screen snipping OFF, shortcut arrows shown.");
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
          _printScreenSnipping = s['print_screen_snipping'] == true;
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
        'print_screen_snipping': _printScreenSnipping,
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
          case 'print_screen_snipping': _printScreenSnipping = intended; break;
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
    if (drifted.contains('print_screen_snipping')) await _togglePrintScreenSnipping(_printScreenSnipping);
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
                'Forced shutdown ${_forcedShutdown ? 'on' : 'off'} · Instant close ${_instantClose ? 'on' : 'off'} · Welcome experience ${_welcome ? 'on' : 'off'} · Tray icons ${_trayAll ? 'all shown' : 'normal'} · Copilot ${_copilot ? 'on' : 'off'} · Classic menu ${_classicMenu ? 'on' : 'off'} · Print Screen snipping ${_printScreenSnipping ? 'on' : 'off'} · Shortcut arrows ${_hideShortcutArrows ? 'hidden' : 'shown'}'),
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
        ElevatedButton(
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
        ElevatedButton(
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
          ElevatedButton(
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
        'Caveat: this also promotes every current per-app tray icon (IsPromoted) and reapplies after restarting Explorer. An app that appears later can register a fresh hidden icon; while Utility Closet is resident (tray icon present) the watcher re-promotes new icons every minute. Turning it off clears promotion for all apps.',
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
        'Print Screen opens Snipping Tool (always a new snip)',
        _printScreenSnipping,
        'Print Screen starts a new snip session every time, even if Snipping Tool is already open.',
        'Sets Windows\' own Print Screen snipping setting, and while Utility Closet is resident it also registers a Print Screen hotkey that launches a fresh snip session — so pressing Print Screen again while Snipping Tool is already open starts a new snip instead of just focusing the existing window. Alt+Print Screen (active window) and Win+Print Screen (save to Pictures) are untouched. Every press is written to the Log, including whether Snipping Tool actually opened; if it does not, Utility Closet retries other launch methods automatically. Off by default.',
        'Note: the always-a-new-snip part needs Utility Closet running (tray). Without it, Windows\' setting still opens Snipping Tool, just with Windows\' usual behaviour. Turning this off restores Print Screen copying the screen to the clipboard.',
        _togglePrintScreenSnipping,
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
          '"Defaults" here means Windows\' own defaults, not your preferred settings: forced shutdown OFF, instant close OFF, welcome experience ON (the post-update setup screen is allowed again — that is the Windows default, even though you will usually have it off), show all tray icons OFF, Microsoft Copilot ON (reinstalled if it was removed), and classic context menu OFF (Windows 11 menu back), Print Screen snipping OFF, and shortcut arrows shown. This covers every toggle on this page. If the tray-icons or Copilot state changed, Explorer restarts once so the taskbar picks it up.'),
        ],
      ),
      ]),
    ]);
  }

  Widget _pageLog() {
    return _card('Log', [
      FilledButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: _log));
            _logLine('Log copied to clipboard.');
          },
          child: const Text('Copy Log')),
      const SizedBox(height: 8),
      SizedBox(
        height: (MediaQuery.of(context).size.height /
                    _currentScale(context) -
                145)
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
                        onTap: () =>
                            setState(() => _nav = Nav.values[i]),
                      ),
                    );
                  }),
                  const SizedBox(height: 6),
                  const Divider(height: 1),
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: FilledButton(
                        onPressed: _updateDownloading
                            ? null
                            : () => _checkUpdates(silent: false),
                        child: const Text('Check for updates')),
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed:
                            _updateDownloading ? null : _reinstallPatch,
                        child: const Text('Reinstall / patch')),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(12, 4, 12, 0),
                    child: Text(
                        'Reinstall downloads the latest release and installs it over this copy — use it to repair a broken install.',
                        style: TextStyle(fontSize: 11)),
                  ),
                  if (_updateDownloading)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                      child: Text(
                          'Downloading… ${(_updateProgress * 100).toStringAsFixed(0)}%'),
                    ),
                  if (_updateStatus.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(_updateStatus),
                    ),
                  if (_updateFallbackInstaller.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: ElevatedButton(
                          onPressed: _runFallbackInstaller,
                          child: const Text('Run installer manually')),
                    ),
                  if (_updateFallbackPage.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      child: ElevatedButton(
                          onPressed: _openReleasesPage,
                          child: const Text('Open releases page')),
                    ),
                  const SizedBox(height: 12),
                  const Divider(),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: _showAbout, child: const Text('About')),
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: (_capturing || _busy)
                            ? null
                            : _captureAllSections,
                        child: const Text('Capture all sections')),
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ElevatedButton(
                        onPressed: _openScreenshotFolder,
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
                  const SizedBox(height: 12),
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
                  if (_updateInfo != null && !_updateDismissed)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(children: [
                          Expanded(
                            child: Text(
                                _updateInfo!['patch'] == true
                                    ? 'Patched build available: v${_updateInfo!['version']} (same version, newer build)'
                                    : 'Update available: v${_updateInfo!['version']} (you have v$appVersion)',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                          ),
                          if (_updateDownloading)
                            Text(
                                'Downloading… ${(_updateProgress * 100).toStringAsFixed(0)}%')
                          else
                            ElevatedButton(
                                onPressed: () => _downloadAndInstallUpdate(),
                                child: const Text('Update now')),
                          const SizedBox(width: 8),
                          TextButton(
                              onPressed: _dismissUpdate,
                              child: const Text('Dismiss')),
                        ]),
                      ),
                    ),
                  if (_busy || _updateDownloading) ...[
                    LinearProgressIndicator(
                        value: _updateDownloading ? _updateProgress : _progressValue),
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
