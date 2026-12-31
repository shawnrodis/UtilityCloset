// Rust core bridge (RustDesk-style: Rust logic, Flutter UI).
// Logic lives in rust/src/lib.rs, exposed as a plain C ABI with
// JSON in/out and uc_free_string. Manual C-ABI FFI, NOT
// flutter_rust_bridge codegen.
// Lessons from FileNamerAI, applied here and NOT repeated:
//  - Utf8 is in package:ffi/ffi.dart, unprefixed — NEVER ffi.Utf8.
//  - Isolate.run in current Dart takes only a computation, no
//    message argument — wrap as Isolate.run(() => _fn(args)).
//  - If the DLL is missing, these calls throw — NO Dart fallback,
//    so a missing Rust build can never silently become pure-Dart.
// All PowerShell/winget/registry calls run in isolates, so the UI
// thread is never blocked by a slow system call (Copilot winget
// uninstall/install can take minutes).

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:isolate';

import 'package:ffi/ffi.dart';

// ignore: unused_import — kept for the isolate pattern documentation
// (all calls below use Isolate.run closures).

typedef _JsonNative = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _JsonDart = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _NoArgNative = ffi.Pointer<Utf8> Function();
typedef _NoArgDart = ffi.Pointer<Utf8> Function();
typedef _FreeNative = ffi.Void Function(ffi.Pointer<Utf8>);
typedef _FreeDart = void Function(ffi.Pointer<Utf8>);
typedef _TwoStringVoidNative = ffi.Void Function(
    ffi.Pointer<Utf8>, ffi.Pointer<Utf8>);
typedef _TwoStringVoidDart = void Function(
    ffi.Pointer<Utf8>, ffi.Pointer<Utf8>);

class RustBridge {
  static ffi.DynamicLibrary? _lib;
  static ffi.DynamicLibrary _open() {
    // Windows-only app: only the Windows DLL name is supported.
    // Cached: the synchronous tray poll reuses one handle instead
    // of reopening the DLL every 700 ms.
    return _lib ??= ffi.DynamicLibrary.open('utility_closet_core.dll');
  }

  static String _readAndFree(
      ffi.DynamicLibrary lib, ffi.Pointer<Utf8> ptr) {
    if (ptr == ffi.nullptr) {
      throw StateError('Rust core returned a null string');
    }
    final result = ptr.toDartString();
    final free =
        lib.lookupFunction<_FreeNative, _FreeDart>('uc_free_string');
    free(ptr);
    return result;
  }

  static Map<String, dynamic> _decode(String s) {
    final v = jsonDecode(s);
    if (v is Map<String, dynamic>) return v;
    return {'value': v};
  }

  static String _call(String name, String inputJson) {
    final lib = _open();
    final fn = lib.lookupFunction<_JsonNative, _JsonDart>(name);
    final ptr = inputJson.toNativeUtf8();
    try {
      return _readAndFree(lib, fn(ptr));
    } finally {
      malloc.free(ptr);
    }
  }

  static String _callNoArg(String name) {
    final lib = _open();
    final fn = lib.lookupFunction<_NoArgNative, _NoArgDart>(name);
    return _readAndFree(lib, fn());
  }

  static Future<Map<String, dynamic>> _iso(
      String name, String inputJson) async {
    final json = await Isolate.run(() => _call(name, inputJson));
    return _decode(json);
  }

  static Future<Map<String, dynamic>> _isoNoArg(String name) async {
    // Every uc_* except uc_version/uc_free_string takes a
    // *const c_char input (ignored for no-arg calls) — calling
    // one with no argument would read garbage, so pass "".
    final json = await Isolate.run(() => _call(name, ''));
    return _decode(json);
  }

  static Future<Map<String, dynamic>> getStates() =>
      _isoNoArg('uc_get_states');

  static Future<List<dynamic>> loadConfig() async {
    final r = await _isoNoArg('uc_load_config');
    if (r['drives'] is List) return r['drives'] as List;
    return [];
  }

  static Future<Map<String, dynamic>> saveConfig(List<dynamic> drives) =>
      _iso('uc_save_config', jsonEncode({'drives': drives}));

  static Future<Map<String, dynamic>> loadExisting(List<dynamic> drives) =>
      _iso('uc_load_existing', jsonEncode({'drives': drives}));

  static Future<Map<String, dynamic>> mapDrives(List<dynamic> drives) =>
      _iso('uc_map_drives', jsonEncode({'drives': drives}));

  static Future<Map<String, dynamic>> disconnectDrives(
          List<dynamic> drives) =>
      _iso('uc_disconnect_drives', jsonEncode({'drives': drives}));

  static Future<Map<String, dynamic>> refreshPrinters() =>
      _isoNoArg('uc_refresh_printers');

  static Future<Map<String, dynamic>> addPrinters(List<String> paths) =>
      _iso('uc_add_printers', jsonEncode({'paths': paths}));

  static Future<Map<String, dynamic>> removePrinter(String name) =>
      _iso('uc_remove_printer', jsonEncode({'name': name}));

  static Future<Map<String, dynamic>> setDefaultPrinter(String name) =>
      _iso('uc_set_default_printer', jsonEncode({'name': name}));

  static Future<Map<String, dynamic>> detectMonitors() =>
      _isoNoArg('uc_detect_monitors');

  static Future<Map<String, dynamic>> exportBackup(
          List<dynamic> drives, List<String> printerRows) =>
      _iso('uc_export_backup',
          jsonEncode({'drives': drives, 'printer_rows': printerRows}));

  static Future<Map<String, dynamic>> importBackup() =>
      _isoNoArg('uc_import_backup');

  static Future<Map<String, dynamic>> applyMonitorLayoutFile() =>
      _isoNoArg('uc_apply_monitor_layout_file');

  static Future<Map<String, dynamic>> deleteBackups() =>
      _isoNoArg('uc_delete_backups');

  static Future<Map<String, dynamic>> runSfc() => _isoNoArg('uc_run_sfc');

  static Future<Map<String, dynamic>> runDism(
          List<String> args, String label) =>
      _iso('uc_run_dism', jsonEncode({'args': args, 'label': label}));

  static Future<Map<String, dynamic>> clearDisplayCache() =>
      _isoNoArg('uc_clear_display_cache');

  static Future<Map<String, dynamic>> rebuildIconCache() =>
      _isoNoArg('uc_rebuild_icon_cache');

  static Future<Map<String, dynamic>> reboot() => _isoNoArg('uc_reboot');

  static Future<Map<String, dynamic>> restartExplorer() =>
      _isoNoArg('uc_restart_explorer');

  static Future<Map<String, dynamic>> applyForcedShutdown(bool on) =>
      _iso('uc_apply_forced_shutdown', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyInstantClose(bool on) =>
      _iso('uc_apply_instant_close_frozen', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyWelcome(bool on) =>
      _iso('uc_apply_welcome_experience', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyTray(bool on) =>
      _iso('uc_apply_show_all_tray_icons', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyCopilot(bool on) =>
      _iso('uc_apply_copilot_enabled', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyClassicMenu(bool on) =>
      _iso('uc_apply_classic_context_menu', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> applyStartWithWindows(bool on) =>
      _iso('uc_apply_start_with_windows', jsonEncode({'on': on}));
  static Future<Map<String, dynamic>> applyCloseToTray(bool on) =>
      _iso('uc_apply_close_to_tray', jsonEncode({'on': on}));
  static Future<Map<String, dynamic>> applyHideShortcutArrows(bool on) =>
      _iso('uc_apply_hide_shortcut_arrows', jsonEncode({'on': on}));
  static Future<Map<String, dynamic>> trayStart(
          {required bool closeToTray, required bool hide}) =>
      _iso('uc_tray_start',
          jsonEncode({'close_to_tray': closeToTray, 'hide': hide}));
  /// Synchronous on purpose: the tray poll runs every 700 ms for
  /// the life of the app, and an Isolate.run spawn per poll cost
  /// ~1.9 ms of CPU each (~160 ms/min) for an atomic swap. The
  /// Rust side is a flag swap plus a window-visibility check.
  static Map<String, dynamic> trayPollSync() =>
      _decode(_call('uc_tray_poll', ''));

  /// Synchronous on purpose: called from main() before runApp.
  /// True when this process is the one instance. When another
  /// copy is already running, the Rust core focuses its window
  /// (or stays quiet for a --tray launch) and this returns
  /// false so the second launch exits without a window or a
  /// second tray icon.
  static bool claimSingleInstance({required bool tray}) {
    final r = _decode(_call('uc_single_instance', jsonEncode({'tray': tray})));
    return r['first'] == true;
  }
  static Future<Map<String, dynamic>> watchTray() => _isoNoArg('uc_watch_tray');
  /// Write a sanitized diagnostics bundle into Downloads
  /// (like a crash report) for upload. Returns {ok, name, log}.
  static Future<Map<String, dynamic>> exportLogsDownloads() =>
      _isoNoArg('uc_export_logs_downloads');
  static Future<Map<String, dynamic>> uninstallCopilot() =>
      _isoNoArg('uc_uninstall_copilot_app');

  static Future<Map<String, dynamic>> installCopilot() =>
      _isoNoArg('uc_install_copilot_app');

  static Future<Map<String, dynamic>> unpinCopilot() =>
      _isoNoArg('uc_unpin_copilot_from_taskbar');

  static Future<Map<String, dynamic>> repinCopilot() =>
      _isoNoArg('uc_repin_copilot_to_taskbar');

  static Future<Map<String, dynamic>> verifyCopilot(bool on) =>
      _iso('uc_verify_copilot', jsonEncode({'on': on}));

  static Future<Map<String, dynamic>> launchCopilot() =>
      _isoNoArg('uc_launch_copilot');

  static Future<Map<String, dynamic>> resetDefaults() =>
      _isoNoArg('uc_reset_defaults');

  static Future<Map<String, dynamic>> auditAnnoyances(
          Map<String, dynamic> current) =>
      _iso('uc_audit_annoyances', jsonEncode(current));

  static Future<Map<String, dynamic>> checkUpdate(String currentVersion,
          {bool manual = false}) =>
      _iso('uc_check_update',
          jsonEncode({'current_version': currentVersion, 'manual': manual}));

  /// Warn-only pre-update probe: free disk on the temp and
  /// install volumes plus local clock skew vs GitHub's Date
  /// header epoch (from the update check / reinstall fetch).
  /// Returns {temp_free_bytes, install_free_bytes,
  /// clock_skew_s}; nulls where unknown. Never blocks.
  static Future<Map<String, dynamic>> updatePreflight(
          int? githubDateEpoch) =>
      _iso('uc_update_preflight',
          jsonEncode({'github_date_epoch': githubDateEpoch}));

  /// Dismisses the post-update changelog note only; it never
  /// blocks an automatic update.
  static Future<Map<String, dynamic>> dismissUpdate(String fingerprint) =>
      _iso('uc_dismiss_update', jsonEncode({'fingerprint': fingerprint}));

  static Future<Map<String, dynamic>> recordPendingUpdate(
          String fingerprint, String version, String notes) =>
      _iso(
          'uc_record_pending_update',
          jsonEncode({
            'fingerprint': fingerprint,
            'version': version,
            'notes': notes,
          }));

  static Future<Map<String, dynamic>> updateState(String currentVersion) =>
      _iso('uc_update_state',
          jsonEncode({'current_version': currentVersion}));

  /// Synchronous on purpose: called from main() before runApp,
  /// after the single-instance claim, so a crash anywhere in
  /// startup counts as the unproven first launch of a landed
  /// update. The Rust core reconciles once per process: counts
  /// the first-launch attempt, counts a failed install, or — on
  /// a second start with no proof — spawns the native rollback
  /// helper (a temp copy of the app, no batch file) itself and reports action=rollback/spawned so main() exits.
  static Map<String, dynamic> reconcileUpdateSync(String currentVersion,
          {required bool relaunchTray}) =>
      _decode(_call(
          'uc_reconcile_update',
          jsonEncode({
            'current_version': currentVersion,
            'relaunch_tray': relaunchTray,
          })));

  /// First-launch proof, once startup has completed: records the
  /// landed build as installed, arms the changelog, clears any
  /// failed-install block, and deletes the rollback backup.
  static Future<Map<String, dynamic>> proveFirstLaunch(
          String currentVersion) =>
      _iso('uc_prove_first_launch',
          jsonEncode({'current_version': currentVersion}));

  static Future<Map<String, dynamic>> verifyDownload(String path,
          String assetName, int assetSize, String assetDigest) =>
      _iso(
          'uc_verify_download',
          jsonEncode({
            'path': path,
            'asset_name': assetName,
            'asset_size': assetSize,
            'asset_digest': assetDigest,
          }));

  /// Delta update planning/reconstruction in the Rust core
  /// (patched 2026-12-31). Both return {ok: false, error}
  /// on any failure; the caller falls back to full download.
  static Future<Map<String, dynamic>> deltaPlan(
          Map<String, dynamic> input) =>
      _iso('uc_delta_plan', jsonEncode(input));

  static Future<Map<String, dynamic>> applyDelta(
          Map<String, dynamic> input) =>
      _iso('uc_apply_delta', jsonEncode(input));

  static Future<void> openBackupFolder() async {
    await _isoNoArg('uc_open_backup_folder');
  }

  static Future<Map<String, dynamic>> launchInstaller(String path,
      {String fingerprint = '',
      bool silent = false,
      String version = '',
      bool relaunchTray = false}) async {
    return await _iso(
        'uc_launch_installer',
        jsonEncode({
          'path': path,
          'fingerprint': fingerprint,
          'silent': silent,
          'version': version,
          'relaunch_tray': relaunchTray,
        }));
  }

  /// Register Downloads + persistent log path with the Rust
  /// core so a panic writes its crash report there (with the
  /// log tail). Best effort: the core resolves the Downloads
  /// Known Folder itself if this never runs.
  static void setCrashContext(String downloadsDir, String logPath) {
    try {
      final lib = _open();
      final fn = lib.lookupFunction<_TwoStringVoidNative,
          _TwoStringVoidDart>('uc_set_crash_context');
      final d = downloadsDir.toNativeUtf8();
      final l = logPath.toNativeUtf8();
      try {
        fn(d, l);
      } finally {
        malloc.free(d);
        malloc.free(l);
      }
    } catch (_) {}
  }

  /// GPU name + driver via a hidden (CREATE_NO_WINDOW)
  /// PowerShell spawn in the Rust core. Dart cannot request
  /// CREATE_NO_WINDOW, so a Dart-side powershell.exe spawn can
  /// flash a console; the core spawn cannot. Returns
  /// {ok, lines, exit_code, pid, mode}.
  static Future<Map<String, dynamic>> gpuInfo() =>
      _isoNoArg('uc_gpu_info');

  /// Real Downloads folder via SHGetKnownFolderPath in the
  /// Rust core — no reg.exe spawn. Synchronous: called from
  /// main() before runApp. Throws if the core is missing;
  /// callers fall back to the environment-based resolution.
  static String downloadsDirSync() {
    final r = _decode(_call('uc_downloads_dir', ''));
    return (r['path'] ?? '').toString();
  }

  /// Real Documents folder via the Rust core (Shell Folders
  /// Personal, following OneDrive redirection) — where
  /// Launching Reality publishes its fleet state. Synchronous;
  /// throws if the core is missing, callers fall back to the
  /// environment.
  static String documentsDirSync() {
    final r = _decode(_call('uc_documents_dir', ''));
    return (r['path'] ?? '').toString();
  }

  /// Synchronous on purpose: this process was relaunched from a
  /// temp copy as the native update/rollback helper
  /// (--update-helper <config.json>). The Rust core waits for
  /// the app process to exit, backs up / installs / proves /
  /// rolls back / relaunches, and returns the outcome. No
  /// batch file is involved and no console is created.
  static Map<String, dynamic> runUpdateHelperSync(String configPath) =>
      _decode(_call(
          'uc_run_update_helper', jsonEncode({'config_path': configPath})));

  static String version() => _callNoArg('uc_version');
}
