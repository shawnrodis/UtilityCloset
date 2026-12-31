//! The Utility Closet — Rust core (RustDesk-style: Rust logic, Flutter UI).
//!
//! Extracted from the egui app (~/workspace/closet-rs/src/main.rs, v1.0.23,
//! repo github.com/shawnrodis/UtilityCloset, branch master), with ALL egui
//! UI code stripped. The Flutter UI calls this library through a plain C ABI
//! (see the `uc_*` exports at the bottom) via Dart's ffi package, exactly
//! like FileNamerAI's `fna_*` pattern. No flutter_rust_bridge codegen.
//!
//! Behaviour is the egui logic, unchanged wherever possible: registry
//! toggles, net-use drive mapping, Network Shortcuts locations, printer
//! add/remove, SFC/DISM, display/icon cache tools, backup export/import
//! (live Get-SmbMapping / Get-Printer / monitor snapshot), monitor layout
//! apply via ChangeDisplaySettingsEx, Copilot install/uninstall, and the
//! GitHub update check.
//!
//! Differences from the egui app, all deliberate and all in the UI layer's
//! old job, not in the logic:
//! - Log lines are returned WITHOUT timestamps; the Flutter UI adds
//!   [HH:MM:SS] and caps the log at ~32 KB newest, matching egui's
//!   `log_line`.
//! - `uc_check_update` implements the check only. Downloading the
//!   installer with progress lives in Dart, like the FileNamerAI split
//!   (egui's `download_update` is NOT ported here).
//! - Explorer restarts that egui performed inline inside the Copilot
//!   toggle and Reset are NOT done inside the core `uc_apply_*` /
//!   `uc_reset_defaults` calls: those return state (and
//!   `explorer_restart_needed` for reset) and the Flutter UI calls
//!   `uc_restart_explorer()` once, so the taskbar never restarts twice.
//!   The tray-icons toggle follows the same rule: Rust writes
//!   IsPromoted, Dart restarts Explorer once after for immediate
//!   effect. (Dec 26 Explorer-stop escalation removed Dec 27:
//!   probe proved writes landed; bulk readback was lying.)
//!   The one exception is `uc_rebuild_icon_cache`, which restarts
//!   Explorer itself exactly as egui did, because the restart is part
//!   of that tool, not a side effect of a toggle.
//! - `uc_apply_copilot_enabled` writes the registry policy/button values
//!   ONLY. In egui the checkbox handler then uninstalled (OFF) or
//!   reinstalled (ON) the standalone Copilot app and unpinned it; the
//!   Flutter UI must call `uc_uninstall_copilot_app` /
//!   `uc_install_copilot_app` / `uc_unpin_copilot_from_taskbar` after a
//!   successful apply, and `uc_restart_explorer()` after that.
//! - On non-Windows the crate still compiles: `CREATE_NO_WINDOW` is
//!   cfg-gated, and registry/PowerShell calls fail gracefully (the
//!   `reg`/`powershell`/`net` binaries are simply absent), returning the
//!   same safe defaults egui used on command error. Windows behaviour
//!   itself was NOT executed on this Linux VM — see the delivery report.

mod delta;

use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

#[cfg_attr(not(windows), allow(dead_code))]
const CREATE_NO_WINDOW: u32 = 0x08000000;
const MAX_DRIVES: usize = 12;
const MAX_PRINTERS: usize = 6;
const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
const UPDATE_REPO: &str = "shawnrodis/UtilityCloset";
const DESKTOP_KEY: &str = r"HKCU\Control Panel\Desktop";

#[cfg(windows)]
fn no_window(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    cmd.creation_flags(CREATE_NO_WINDOW);
}
#[cfg(not(windows))]
fn no_window(_cmd: &mut Command) {}

/// Every console-capable spawn in the core goes through
/// LoggedCommand (new_cmd = hidden, visible_cmd = the rare
/// user-watched window): CREATE_NO_WINDOW on Windows for
/// background / diagnostic / update spawns (reg, powershell,
/// winget, taskkill, the update helper, the silent installer),
/// so they never flash a console. The only visible consoles
/// are the ones the user explicitly launched a tool to watch —
/// SFC and DISM open their own `cmd /k` window via `start`
/// (the launcher itself is still spawned hidden through here)
/// — and the manual interactive installer. There are no
/// batch-file helpers: the update / rollback helper is a temp
/// copy of the app itself.
///
/// CMD-origin instrumentation: every spawn through here logs
/// one line — timestamp, app, child pid, exe basename,
/// redacted/sanitized args, creation flags, and parent
/// context (parent pid, thread, and the call site that built
/// the command) — into the diagnostics log, so a stray console
/// window can be traced to the exact spawn that made it.
struct LoggedCommand {
    cmd: Command,
    program: String,
    args: Vec<String>,
    flags: &'static str,
    context: String,
}

/// Spawn mode label for log lines naming a background spawn.
const SPAWN_HIDDEN: &str = "hidden CREATE_NO_WINDOW";
const FLAGS_HIDDEN: &str = "CREATE_NO_WINDOW(0x08000000)";
const FLAGS_VISIBLE: &str = "none(0x00000000) user-visible";

/// One spawn argument, safe to log: profile paths / UNC hosts
/// redacted, credential-looking assignments and URL userinfo
/// masked, length capped.
fn scrub_spawn_arg(arg: &str) -> String {
    let mut out = redact_sensitive(arg);
    let lower = out.to_ascii_lowercase();
    for key in ["password", "passwd", "token", "secret", "api_key", "api-key", "authorization"] {
        if let Some(pos) = lower.find(key) {
            let after = pos + key.len();
            if out[after..].starts_with(['=', ':', ' ']) {
                out = format!("{}=<redacted>", &out[..after]);
                break;
            }
        }
    }
    if let Some(scheme_end) = out.find("://") {
        if let Some(at) = out[scheme_end + 3..].find('@') {
            let host_start = scheme_end + 3 + at + 1;
            out = format!("{}://[redacted]@{}", &out[..scheme_end], &out[host_start..]);
        }
    }
    if out.chars().count() > 200 {
        out = format!("{}…", out.chars().take(200).collect::<String>());
    }
    out
}

/// Append one spawn line to the diagnostics log Dart
/// registered (so Copy Log / Send log carry it), falling back
/// to the on-disk log before registration. Never panics,
/// never blocks the spawn on failure.
fn spawn_log(msg: &str) {
    use std::io::Write;
    let line = format!(
        "{} {msg}\n",
        chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f")
    );
    let log_file = CRASH_CONTEXT
        .lock()
        .ok()
        .and_then(|slot| slot.as_ref().map(|(_, l)| l.clone()));
    match log_file {
        Some(path) => {
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            if let Ok(mut f) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
            {
                let _ = f.write_all(line.as_bytes());
            }
        }
        None => disk_log(msg),
    }
}

impl LoggedCommand {
    fn new(program: &str, hidden: bool, context: String) -> Self {
        let mut cmd = Command::new(program);
        if hidden {
            no_window(&mut cmd);
        }
        LoggedCommand {
            cmd,
            program: program.to_string(),
            args: Vec::new(),
            flags: if hidden { FLAGS_HIDDEN } else { FLAGS_VISIBLE },
            context,
        }
    }

    /// Name the parent context explicitly (overrides the
    /// call-site location): e.g. "user tool: SFC".
    fn context(&mut self, context: &str) -> &mut Self {
        self.context = context.to_string();
        self
    }

    fn arg<S: AsRef<std::ffi::OsStr>>(&mut self, arg: S) -> &mut Self {
        self.args.push(arg.as_ref().to_string_lossy().into_owned());
        self.cmd.arg(arg);
        self
    }

    fn args<I, S>(&mut self, args: I) -> &mut Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<std::ffi::OsStr>,
    {
        for arg in args {
            self.arg(arg);
        }
        self
    }

    fn stdout(&mut self, cfg: std::process::Stdio) -> &mut Self {
        self.cmd.stdout(cfg);
        self
    }

    fn stderr(&mut self, cfg: std::process::Stdio) -> &mut Self {
        self.cmd.stderr(cfg);
        self
    }

    fn log_spawn(&self, pid: Option<u32>, error: Option<&std::io::Error>) {
        let exe = std::path::Path::new(&self.program)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| self.program.clone());
        let args: Vec<String> = self.args.iter().map(|a| scrub_spawn_arg(a)).collect();
        spawn_log(&format!(
            "spawn: app=UtilityCloset pid={} exe={exe} args={args:?} \
             flags={} parent=UtilityCloset parent_pid={} thread={:?} context={}{}",
            pid.map(|p| p.to_string()).unwrap_or_else(|| "none".into()),
            self.flags,
            std::process::id(),
            std::thread::current().id(),
            self.context,
            error.map(|e| format!(" error={e}")).unwrap_or_default(),
        ));
    }

    fn spawn(&mut self) -> std::io::Result<std::process::Child> {
        match self.cmd.spawn() {
            Ok(child) => {
                self.log_spawn(Some(child.id()), None);
                Ok(child)
            }
            Err(e) => {
                self.log_spawn(None, Some(&e));
                Err(e)
            }
        }
    }

    fn output(&mut self) -> std::io::Result<std::process::Output> {
        self.cmd
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        let child = self.spawn()?;
        child.wait_with_output()
    }

    fn status(&mut self) -> std::io::Result<std::process::ExitStatus> {
        let mut child = self.spawn()?;
        child.wait()
    }
}

/// Hidden spawn (CREATE_NO_WINDOW): the default for every
/// background / diagnostic / update / tool-output spawn.
/// track_caller so the spawn log names the exact call site.
#[track_caller]
fn new_cmd(program: &str) -> LoggedCommand {
    let loc = std::panic::Location::caller();
    LoggedCommand::new(
        program,
        true,
        format!("{}:{}", loc.file(), loc.line()),
    )
}

/// Visible spawn: only for a window the user explicitly
/// launched to watch (manual interactive installer).
#[track_caller]
fn visible_cmd(program: &str) -> LoggedCommand {
    let loc = std::panic::Location::caller();
    LoggedCommand::new(
        program,
        false,
        format!("{}:{}", loc.file(), loc.line()),
    )
}

/// On-disk log readable without the app (%APPDATA%\UtilityCloset\
/// utilitycloset.log) — Dec 27 crash-on-open left Shawn with no
/// way to pull logs from inside a crashing app. Panics also
/// write a timestamped crash report to Downloads (see
/// write_crash_report); this file is its pre-registration tail.
/// Hard bound for utilitycloset.log: 1 MiB, one backup.
/// The Dart diagnostics log (same file) trims in place to
/// the same cap; this rotation covers the Rust writers
/// (panics, contained failures) that append directly.
const DISK_LOG_MAX_BYTES: u64 = 1024 * 1024;

fn rotate_disk_log_at(path: &std::path::Path, max_bytes: u64) {
    if std::fs::metadata(path)
        .map(|m| m.len() >= max_bytes).unwrap_or(false) {
        // Delete the old backup first: renaming over an
        // existing backup fails on Windows, which would
        // leave the log growing unbounded.
        let backup = path.with_extension("log.1");
        let _ = std::fs::remove_file(&backup);
        let _ = std::fs::rename(path, &backup);
    }
}

fn disk_log(msg: &str) {
    let Ok(appdata) = std::env::var("APPDATA") else { return };
    let dir = PathBuf::from(appdata).join("UtilityCloset");
    if std::fs::create_dir_all(&dir).is_err() { return; }
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs()).unwrap_or(0);
    use std::io::Write;
    let path = dir.join("utilitycloset.log");
    rotate_disk_log_at(&path, DISK_LOG_MAX_BYTES);
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true)
        .open(path) {
        let _ = writeln!(f, "[{secs}] {msg}");
    }
}

const CRASH_APP_NAME: &str = "UtilityCloset";

/// Log tailed by a crash report before Dart registers the
/// persistent diagnostics log: the on-disk log below.
fn fallback_log_path() -> PathBuf {
    if let Ok(appdata) = std::env::var("APPDATA") {
        return PathBuf::from(appdata)
            .join("UtilityCloset")
            .join("utilitycloset.log");
    }
    std::env::temp_dir().join("utilitycloset.log")
}

/// Panic containment for exports whose body already returns a
/// JSON string pointer.
fn ffi_guard_ptr(
    name: &str,
    f: impl FnOnce() -> *mut c_char,
) -> *mut c_char {
    install_panic_hook();
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(v) => v,
        Err(_) => json_ptr(serde_json::json!({
            "ok": false,
            "error": format!("{name} failed internally (contained); a crash report was written to Downloads"),
            "log": [format!("ERROR: {name} failed internally and was contained; the app stays open. A crash report was written to Downloads.")],
        })),
    }
}

// ---------------------------------------------------------------------------
// Crash reports + diagnostics containment
//
// A Rust panic writes <App>-crash-<timestamp>.log into the real
// Downloads folder (Windows Known Folder, so a redirected
// D:\Downloads is honoured; ~/Downloads elsewhere): version,
// panic message/location, backtrace when available, and the
// recent diagnostics log tail. Never overwrites, throttled so a
// repeating panic cannot fill Downloads, and redacted (profile
// paths, usernames, UNC hosts) because the file is meant to be
// sent for diagnosis. The Dart side registers the Downloads
// folder it resolved and the diagnostics log path via
// set_crash_context; before that (crash on opening) the Rust
// side resolves Downloads itself and tails the fallback log.
// ---------------------------------------------------------------------------

static CRASH_CONTEXT: std::sync::Mutex<Option<(PathBuf, PathBuf)>> =
    std::sync::Mutex::new(None);
static CRASH_WRITTEN: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);
static CRASH_LAST: std::sync::Mutex<Option<(String, std::time::Instant)>> =
    std::sync::Mutex::new(None);
static CRASH_IN_HOOK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn set_crash_context(downloads: PathBuf, log_file: PathBuf) {
    let _ = process_uptime_s();
    if let Ok(mut slot) = CRASH_CONTEXT.lock() {
        *slot = Some((downloads, log_file));
    }
    install_panic_hook();
}

#[cfg(windows)]
fn downloads_dir() -> PathBuf {
    // SHGetKnownFolderPath(FOLDERID_Downloads) — the real Known
    // Folder, which may be redirected off the profile drive.
    #[repr(C)]
    struct Guid {
        data1: u32,
        data2: u16,
        data3: u16,
        data4: [u8; 8],
    }
    const FOLDERID_DOWNLOADS: Guid = Guid {
        data1: 0x374de290,
        data2: 0x123f,
        data3: 0x4565,
        data4: [0x91, 0x64, 0x39, 0xc4, 0x92, 0x5e, 0x46, 0x7b],
    };
    #[link(name = "shell32")]
    extern "system" {
        fn SHGetKnownFolderPath(
            rfid: *const Guid,
            flags: u32,
            token: *mut std::ffi::c_void,
            path: *mut *mut u16,
        ) -> i32;
    }
    #[link(name = "ole32")]
    extern "system" {
        fn CoTaskMemFree(pv: *mut std::ffi::c_void);
    }
    unsafe {
        let mut raw: *mut u16 = std::ptr::null_mut();
        let hr = SHGetKnownFolderPath(
            &FOLDERID_DOWNLOADS,
            0,
            std::ptr::null_mut(),
            &mut raw,
        );
        if hr == 0 && !raw.is_null() {
            let mut len = 0usize;
            while *raw.add(len) != 0 {
                len += 1;
            }
            let path = String::from_utf16_lossy(
                std::slice::from_raw_parts(raw, len),
            );
            CoTaskMemFree(raw as *mut std::ffi::c_void);
            if !path.is_empty() {
                return PathBuf::from(path);
            }
        }
    }
    if let Ok(profile) = std::env::var("USERPROFILE") {
        if !profile.is_empty() {
            return PathBuf::from(profile).join("Downloads");
        }
    }
    std::env::temp_dir()
}

#[cfg(not(windows))]
fn downloads_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        if !home.is_empty() {
            return PathBuf::from(home).join("Downloads");
        }
    }
    std::env::temp_dir()
}

/// Strip profile paths / usernames / UNC hosts from crash text.
fn redact_sensitive(text: &str) -> String {
    let mut out = text.to_string();
    for (var, label) in [
        ("APPDATA", "%APPDATA%"),
        ("LOCALAPPDATA", "%LOCALAPPDATA%"),
        ("USERPROFILE", "~"),
        ("HOME", "~"),
        ("TEMP", "%TEMP%"),
        ("TMP", "%TEMP%"),
    ] {
        if let Ok(v) = std::env::var(var) {
            if v.len() > 3 {
                out = out.replace(&v, label);
                out = out.replace(&v.replace('\\', "/"), label);
            }
        }
    }
    // Generic shapes: C:\Users\<name>\, /Users/<name>/,
    // /home/<name>/, \\<host>\.
    for marker in ["\\Users\\", "/Users/", "/home/"] {
        let lower = out.to_ascii_lowercase();
        let needle = marker.to_ascii_lowercase();
        let mut rebuilt = String::new();
        let mut rest = out.as_str();
        let mut rest_lower = lower.as_str();
        while let Some(pos) = rest_lower.find(&needle) {
            let after = pos + marker.len();
            let tail = &rest[after..];
            let end = tail
                .find(|c| c == '\\' || c == '/' || c == ' ' || c == '"')
                .unwrap_or(tail.len());
            rebuilt.push_str(&rest[..after]);
            rebuilt.push_str("<user>");
            rest = &tail[end..];
            rest_lower = &rest_lower[after + end..];
        }
        rebuilt.push_str(rest);
        out = rebuilt;
    }
    // UNC host: \\HOST\share
    {
        let mut rebuilt = String::new();
        let mut rest = out.as_str();
        while let Some(pos) = rest.find("\\\\") {
            let after = pos + 2;
            let tail = &rest[after..];
            match tail.find('\\') {
                Some(end) if end > 0 && !tail[..end].contains(' ') => {
                    rebuilt.push_str(&rest[..pos]);
                    rebuilt.push_str("\\\\<host>");
                    rest = &tail[end..];
                }
                _ => break,
            }
        }
        rebuilt.push_str(rest);
        out = rebuilt;
    }
    out
}

/// Process start, stamped on first FFI contact (crash-context
/// registration / panic-hook install, both at startup) so
/// health lines can name a real uptime.
static PROCESS_START: std::sync::OnceLock<std::time::Instant> =
    std::sync::OnceLock::new();

fn process_uptime_s() -> u64 {
    PROCESS_START
        .get_or_init(std::time::Instant::now)
        .elapsed()
        .as_secs()
}

/// Error-ish lines in a log tail. Whole-word matched
/// (underscores kept in words) so heartbeat fields like
/// failed_count=0 do not count.
fn count_recent_errors(tail: &str) -> usize {
    tail.lines()
        .filter(|l| {
            l.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                .any(|w| matches!(
                    w.to_ascii_lowercase().as_str(),
                    "error" | "failed" | "failure" | "failures"
                        | "crash" | "crashed"))
        })
        .count()
}

/// One-line health summary, first line of shared logs
/// (diagnostics bundle, crash report): app, version, OS,
/// uptime, update state, recent error count.
fn health_line(update_state: &str, tail: &str) -> String {
    format!(
        "health: app={CRASH_APP_NAME} version={APP_VERSION} \
         os={} {} uptime_s={} update={} recent_errors={}",
        std::env::consts::OS,
        std::env::consts::ARCH,
        process_uptime_s(),
        update_state.replace(['\n', '\r'], " "),
        count_recent_errors(tail),
    )
}

fn crash_log_tail(log_file: &PathBuf) -> String {
    let Ok(text) = std::fs::read_to_string(log_file) else {
        return String::new();
    };
    let lines: Vec<&str> = text.lines().collect();
    let start = lines.len().saturating_sub(200);
    let tail = lines[start..].join("\n");
    if tail.len() > 32768 {
        let mut cut = tail.len() - 32768;
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        tail[cut..].to_string()
    } else {
        tail
    }
}

/// Write one crash report; returns its path. Throttled: at most
/// 5 per process, same signature at most once a minute. Never
/// overwrites an existing file. Never panics.
fn write_crash_report(kind: &str, message: &str, backtrace: &str) -> Option<PathBuf> {
    use std::io::Write;
    let signature = format!("{kind}:{message}");
    {
        let mut last = CRASH_LAST.lock().ok()?;
        if let Some((sig, when)) = last.as_ref() {
            if *sig == signature && when.elapsed() < Duration::from_secs(60) {
                return None;
            }
        }
        if CRASH_WRITTEN.load(std::sync::atomic::Ordering::SeqCst) >= 5 {
            return None;
        }
        *last = Some((signature, std::time::Instant::now()));
    }
    CRASH_WRITTEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let (dir, log_file) = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((d, l)) => (d.clone(), l.clone()),
            None => (downloads_dir(), fallback_log_path()),
        },
        Err(_) => (downloads_dir(), fallback_log_path()),
    };
    std::fs::create_dir_all(&dir).ok()?;
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let mut file = None;
    let mut path = PathBuf::new();
    for i in 1..=99 {
        let name = if i == 1 {
            format!("{CRASH_APP_NAME}-crash-{stamp}.log")
        } else {
            format!("{CRASH_APP_NAME}-crash-{stamp}-{i}.log")
        };
        path = dir.join(&name);
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(f) => {
                file = Some(f);
                break;
            }
            Err(_) => continue,
        }
    }
    let mut file = file?;
    let tail = crash_log_tail(&log_file);
    let health = health_line("unknown (crash report)", &tail);
    let body = format!(
        "{health}\n{CRASH_APP_NAME} crash report\ntime: {}\nversion: {}\nos: {} {}\nkind: {kind}\nerror: {message}\n\nbacktrace:\n{}\n\nrecent log tail:\n{}\n",
        chrono::Local::now().to_rfc3339(),
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
        std::env::consts::ARCH,
        if backtrace.trim().is_empty() {
            "(not available)"
        } else {
            backtrace.trim()
        },
        if tail.trim().is_empty() {
            "(empty)"
        } else {
            tail.trim()
        },
    );
    file.write_all(redact_sensitive(&body).as_bytes()).ok()?;
    // Log line (basename only) into the diagnostics log itself.
    if let Some(parent) = log_file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)
    {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        let _ = writeln!(
            log,
            "{} crash report written to Downloads: {name} ({kind})",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S")
        );
    }
    Some(path)
}


/// Diagnostic bundle to Downloads, like a crash report
/// (Shawn, Dec 28 2026: "treat it like a crash"): on
/// exe-missing / close-path anomaly / rollback failure, and
/// on manual Export, write a timestamped, sanitized, bounded
/// log copy into the real Downloads Known Folder (redirected
/// D:\\Downloads honoured) so it can be uploaded as-is.
/// Automatic bundles throttle: same reason once per 10 min,
/// at most 5 per process. Manual export always writes.
fn write_diagnostic_bundle(reason: &str, detail: &str, manual: bool)
    -> Option<PathBuf> {
    use std::io::Write;
    static WRITTEN: std::sync::atomic::AtomicUsize =
        std::sync::atomic::AtomicUsize::new(0);
    static LAST: std::sync::Mutex<Option<(String, std::time::Instant)>> =
        std::sync::Mutex::new(None);
    if !manual {
        let mut last = LAST.lock().ok()?;
        if let Some((r, when)) = last.as_ref() {
            if r == reason && when.elapsed() < Duration::from_secs(600) {
                return None;
            }
        }
        if WRITTEN.load(std::sync::atomic::Ordering::SeqCst) >= 5 {
            return None;
        }
        *last = Some((reason.to_string(), std::time::Instant::now()));
        WRITTEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
    let (dir, log_file) = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((d, l)) => (d.clone(), l.clone()),
            None => (downloads_dir(), fallback_log_path()),
        },
        Err(_) => (downloads_dir(), fallback_log_path()),
    };
    std::fs::create_dir_all(&dir).ok()?;
    let safe_reason: String = reason.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '-' })
        .collect();
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let mut file = None;
    let mut path = PathBuf::new();
    for i in 1..=99 {
        let name = if i == 1 {
            format!("{CRASH_APP_NAME}-diagnostics-{stamp}-{safe_reason}.log")
        } else {
            format!("{CRASH_APP_NAME}-diagnostics-{stamp}-{safe_reason}-{i}.log")
        };
        path = dir.join(&name);
        match std::fs::OpenOptions::new().write(true)
            .create_new(true).open(&path) {
            Ok(f) => { file = Some(f); break; }
            Err(_) => continue,
        }
    }
    let mut file = file?;
    let state = load_update_state_from(&update_state_path());
    let tail = crash_log_tail(&log_file);
    let health = health_line(
        &format!(
            "failed_count={} pending_version={} last_result={}",
            state.failed_count,
            if state.pending_version.is_empty() { "none" } else { &state.pending_version },
            if state.last_result.is_empty() { "none" } else { &state.last_result },
        ),
        &tail,
    );
    let body = format!(
        "{health}\n{CRASH_APP_NAME} diagnostics bundle\n\
         time: {}\nversion: {APP_VERSION}\nreason: {reason}\n\
         detail: {detail}\n\
         exe_exists: {}\nmarker: {}\n\
         close_to_tray: {} tray_active: {}\n\
         updater: installed_fp={} pending_fp={} pending_version={} \
         failed_fp={} failed_count={} last_result={}\n\n\
         recent log tail:\n{}\n",
        chrono::Local::now().to_rfc3339(),
        std::path::Path::new(&current_exe_path()).exists(),
        installed_marker(),
        CLOSE_TO_TRAY.load(std::sync::atomic::Ordering::SeqCst),
        TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst),
        state.installed_fingerprint, state.pending_fingerprint,
        state.pending_version, state.failed_fingerprint,
        state.failed_count, state.last_result,
        if tail.trim().is_empty() { "(empty)" } else { tail.trim() },
    );
    file.write_all(redact_sensitive(&body).as_bytes()).ok()?;
    disk_log(&format!(
        "diagnostics bundle written to Downloads: {} (reason={reason})",
        path.file_name().map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default()));
    Some(path)
}

fn install_panic_hook() {
    let _ = process_uptime_s();
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            // Re-entry guard: a failure inside the hook must not
            // recurse or abort the process from the hook itself.
            if !CRASH_IN_HOOK.swap(true, std::sync::atomic::Ordering::SeqCst) {
                let loc = info
                    .location()
                    .map(|l| format!("{}:{}", l.file(), l.line()))
                    .unwrap_or_default();
                let payload = if let Some(s) = info.payload().downcast_ref::<&str>() {
                    s.to_string()
                } else if let Some(s) = info.payload().downcast_ref::<String>() {
                    s.clone()
                } else {
                    "panic".to_string()
                };
                let bt = std::backtrace::Backtrace::force_capture().to_string();
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    write_crash_report(
                        "rust panic",
                        &format!("{loc}: {payload}"),
                        &bt,
                    );
                }));
                CRASH_IN_HOOK.store(false, std::sync::atomic::Ordering::SeqCst);
            }
            previous(info);
        }));
    });
}

/// FFI panic containment: a Rust panic must never unwind across
/// the C ABI into Dart (that aborts the whole app). Failure
/// returns honest JSON; the panic hook has already written the
/// crash report to Downloads.
fn ffi_guard(name: &str, f: impl FnOnce() -> serde_json::Value) -> *mut c_char {
    install_panic_hook();
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(v) => json_ptr(v),
        Err(_) => json_ptr(serde_json::json!({
            "ok": false,
            "kind": "error",
            "error": format!("{name} failed internally (contained); a crash report was written to Downloads"),
            "log": [format!("ERROR: {name} failed internally and was contained; the app stays open. A crash report was written to Downloads.")],
        })),
    }
}

// ---------------------------------------------------------------------------
// JSON helpers (verbatim semantics from egui)
// ---------------------------------------------------------------------------

/// A serde_json value that may be a single object or an array of
/// objects (ConvertTo-Json emits an object, not an array, for one
/// item) — always returned as an array.
fn json_array(v: serde_json::Value) -> Vec<serde_json::Value> {
    match v {
        serde_json::Value::Array(a) => a,
        serde_json::Value::Null => Vec::new(),
        other => vec![other],
    }
}

fn json_str(v: &serde_json::Value, key: &str) -> String {
    v.get(key)
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string()
}

fn json_bool(v: &serde_json::Value, key: &str) -> bool {
    v.get(key).and_then(|x| x.as_bool()).unwrap_or(false)
}

fn json_i64(v: &serde_json::Value, key: &str) -> i64 {
    v.get(key).and_then(|x| x.as_i64()).unwrap_or(0)
}

fn timestamp() -> String {
    chrono::Local::now().format("%H:%M:%S").to_string()
}

/// Actual elevation of this process (the runner manifest asks
/// for requireAdministrator, but the log should state the
/// fact, not the request).
#[cfg(windows)]
fn is_elevated() -> bool {
    #[link(name = "shell32")]
    extern "system" {
        fn IsUserAnAdmin() -> i32;
    }
    unsafe { IsUserAnAdmin() != 0 }
}
#[cfg(not(windows))]
fn is_elevated() -> bool {
    false
}

fn computer_name() -> String {
    std::env::var("COMPUTERNAME").unwrap_or_else(|_| "unknown".into())
}

/// Run a PowerShell snippet hidden and return its stdout (trimmed).
/// Used for live system snapshots (drives, printers, monitors).
#[track_caller]
fn run_ps(script: &str) -> Result<String, String> {
    let out = new_cmd("powershell")
        .args(["-NoProfile", "-Command", script])
        .output()
        .map_err(|e| format!("Failed to run PowerShell: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "PowerShell exited {}: {}",
            out.status
                .code()
                .map(|c| c.to_string())
                .unwrap_or_else(|| "?".into()),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// Run a console tool hidden, collecting its output lines.
/// True only when some line contains "successfully" AND the process
/// succeeded — exactly egui's `run_logged` (which is why a silent
/// tool such as rundll32 printui reports not-ok; see uc_add_printers).
#[track_caller]
fn run_logged(program: &str, args: &[&str]) -> (bool, Vec<String>) {
    match new_cmd(program).args(args).output() {
        Ok(o) => {
            let mut ok = false;
            let mut log = Vec::new();
            for chunk in [&o.stdout, &o.stderr] {
                for line in String::from_utf8_lossy(chunk).lines() {
                    let t = line.trim();
                    if !t.is_empty() {
                        if t.contains("successfully") {
                            ok = true;
                        }
                        log.push(t.to_string());
                    }
                }
            }
            log.push(format!(
                "{program} exited {}",
                o.status
                    .code()
                    .map(|c| c.to_string())
                    .unwrap_or_else(|| "?".into())
            ));
            (ok && o.status.success(), log)
        }
        Err(e) => (false, vec![format!("Failed to run {program}: {e}")]),
    }
}


// ---------------------------------------------------------------------------
// Registry via the Win32 API — never a reg.exe child process.
// Dec 28 2026: Defender quarantined Launching Reality as a
// Trojan; an unsigned elevated exe spawning reg.exe for every
// toggle/watcher tick is the same shape. All reads/writes go
// through advapi32 directly (64-bit view, KEY_WOW64_64KEY, so
// tray promotion addresses the keys Explorer reads). The
// query helpers still return reg.exe-shaped text so every
// existing parser and its tests are unchanged.
// ---------------------------------------------------------------------------
#[cfg(windows)]
mod reg_native {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    pub type Hkey = *mut core::ffi::c_void;
    const WOW64_64: u32 = 0x0100;
    const KEY_READ: u32 = 0x20019;
    const KEY_WRITE: u32 = 0x20006;
    #[link(name = "advapi32")]
    extern "system" {
        fn RegCreateKeyExW(h: Hkey, sub: *const u16, r: u32, class: *const u16,
            opts: u32, access: u32, sa: *mut core::ffi::c_void,
            out: *mut Hkey, disp: *mut u32) -> i32;
        fn RegOpenKeyExW(h: Hkey, sub: *const u16, opts: u32, access: u32, out: *mut Hkey) -> i32;
        fn RegCloseKey(h: Hkey) -> i32;
        fn RegSetValueExW(h: Hkey, name: *const u16, r: u32, typ: u32, data: *const u8, len: u32) -> i32;
        fn RegQueryValueExW(h: Hkey, name: *const u16, r: *mut u32, typ: *mut u32, data: *mut u8, len: *mut u32) -> i32;
        fn RegDeleteValueW(h: Hkey, name: *const u16) -> i32;
        fn RegDeleteTreeW(h: Hkey, sub: *const u16) -> i32;
        fn RegEnumKeyExW(h: Hkey, i: u32, name: *mut u16, len: *mut u32, r: *mut u32,
            class: *mut u16, clen: *mut u32, time: *mut u64) -> i32;
        fn RegEnumValueW(h: Hkey, i: u32, name: *mut u16, len: *mut u32, r: *mut u32,
            typ: *mut u32, data: *mut u8, dlen: *mut u32) -> i32;
    }
    fn wide(v: &str) -> Vec<u16> { OsStr::new(v).encode_wide().chain([0]).collect() }
    pub fn split_key(key: &str) -> Option<(Hkey, String, &'static str)> {
        let (hive, rest) = key.split_once('\\').unwrap_or((key, ""));
        let (h, full): (usize, &'static str) = match hive.to_ascii_uppercase().as_str() {
            "HKCU" | "HKEY_CURRENT_USER" => (0x8000_0001, "HKEY_CURRENT_USER"),
            "HKLM" | "HKEY_LOCAL_MACHINE" => (0x8000_0002, "HKEY_LOCAL_MACHINE"),
            "HKU" | "HKEY_USERS" => (0x8000_0003, "HKEY_USERS"),
            "HKCR" | "HKEY_CLASSES_ROOT" => (0x8000_0000, "HKEY_CLASSES_ROOT"),
            _ => return None,
        };
        Some((h as Hkey, rest.to_string(), full))
    }
    pub struct Key(pub Hkey);
    impl Drop for Key { fn drop(&mut self) { unsafe { RegCloseKey(self.0); } } }
    pub fn open(key: &str, write: bool, create: bool) -> Result<Key, i32> {
        let (hive, sub, _) = split_key(key).ok_or(87)?;
        let access = (if write { KEY_WRITE } else { KEY_READ }) | WOW64_64;
        let mut out: Hkey = std::ptr::null_mut();
        let rc = unsafe {
            if create {
                RegCreateKeyExW(hive, wide(&sub).as_ptr(), 0, std::ptr::null(),
                    0, access, std::ptr::null_mut(), &mut out, std::ptr::null_mut())
            } else {
                RegOpenKeyExW(hive, wide(&sub).as_ptr(), 0, access, &mut out)
            }
        };
        if rc == 0 { Ok(Key(out)) } else { Err(rc) }
    }
    pub fn set_value(key: &str, name: &str, typ: u32, data: &[u8]) -> Result<(), i32> {
        let k = open(key, true, true)?;
        let rc = unsafe { RegSetValueExW(k.0, wide(name).as_ptr(), 0, typ, data.as_ptr(), data.len() as u32) };
        if rc == 0 { Ok(()) } else { Err(rc) }
    }
    pub fn query_value(key: &str, name: &str) -> Result<(u32, Vec<u8>), i32> {
        let k = open(key, false, false)?;
        query_value_h(&k, name)
    }
    pub fn query_value_h(k: &Key, name: &str) -> Result<(u32, Vec<u8>), i32> {
        let mut typ = 0u32; let mut len = 0u32;
        let rc = unsafe { RegQueryValueExW(k.0, wide(name).as_ptr(), std::ptr::null_mut(), &mut typ, std::ptr::null_mut(), &mut len) };
        if rc != 0 { return Err(rc); }
        let mut buf = vec![0u8; len as usize];
        let rc = unsafe { RegQueryValueExW(k.0, wide(name).as_ptr(), std::ptr::null_mut(), &mut typ, buf.as_mut_ptr(), &mut len) };
        if rc != 0 { return Err(rc); }
        buf.truncate(len as usize);
        Ok((typ, buf))
    }
    pub fn delete_value(key: &str, name: &str) -> Result<(), i32> {
        let k = open(key, true, false)?;
        let rc = unsafe { RegDeleteValueW(k.0, wide(name).as_ptr()) };
        if rc == 0 || rc == 2 { Ok(()) } else { Err(rc) }
    }
    pub fn delete_tree(key: &str) -> Result<(), i32> {
        let (hive, sub, _) = split_key(key).ok_or(87)?;
        // RegDeleteTreeW honours the 64-bit view via WOW64 flag
        // encoded in access on open; delete through parent open.
        let parent = if let Some((p, _)) = key.rsplit_once('\\') { p.to_string() } else { key.to_string() };
        let leaf = key.rsplit('\\').next().unwrap_or("").to_string();
        let _ = (hive, sub);
        let k = open(&parent, true, false)?;
        let rc = unsafe { RegDeleteTreeW(k.0, wide(&leaf).as_ptr()) };
        if rc == 0 || rc == 2 { Ok(()) } else { Err(rc) }
    }
    pub fn subkeys(key: &str) -> Vec<String> {
        let Ok(k) = open(key, false, false) else { return Vec::new() };
        let mut out = Vec::new();
        for i in 0..10000u32 {
            let mut buf = vec![0u16; 512]; let mut len = 512u32;
            let rc = unsafe { RegEnumKeyExW(k.0, i, buf.as_mut_ptr(), &mut len,
                std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()) };
            if rc != 0 { break; }
            out.push(String::from_utf16_lossy(&buf[..len as usize]));
        }
        out
    }
    pub fn values(key: &str) -> Vec<(String, u32, Vec<u8>)> {
        let Ok(k) = open(key, false, false) else { return Vec::new() };
        let mut out = Vec::new();
        for i in 0..10000u32 {
            let mut buf = vec![0u16; 1024]; let mut len = 1024u32;
            let mut typ = 0u32; let mut dlen = 0u32;
            let rc = unsafe { RegEnumValueW(k.0, i, buf.as_mut_ptr(), &mut len,
                std::ptr::null_mut(), &mut typ, std::ptr::null_mut(), &mut dlen) };
            if rc != 0 { break; }
            let name = String::from_utf16_lossy(&buf[..len as usize]);
            if let Ok((t, data)) = query_value_h(&k, &name) { out.push((name, t, data)); }
        }
        out
    }
}

fn reg_type_name(typ: u32) -> &'static str {
    match typ { 1 => "REG_SZ", 2 => "REG_EXPAND_SZ", 3 => "REG_BINARY",
        4 => "REG_DWORD", 7 => "REG_MULTI_SZ", 11 => "REG_QWORD", _ => "REG_NONE" }
}
fn reg_data_text(typ: u32, data: &[u8]) -> String {
    match typ {
        1 | 2 => {
            let units: Vec<u16> = data.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
            String::from_utf16_lossy(&units).trim_end_matches('\0').to_string()
        }
        4 if data.len() >= 4 => format!("0x{:x}", u32::from_le_bytes([data[0], data[1], data[2], data[3]])),
        11 if data.len() >= 8 => format!("0x{:x}", u64::from_le_bytes(data[..8].try_into().unwrap())),
        _ => data.iter().map(|b| format!("{b:02X}")).collect(),
    }
}
fn reg_full_path(key: &str) -> String {
    let (hive, rest) = key.split_once('\\').unwrap_or((key, ""));
    let full = match hive.to_ascii_uppercase().as_str() {
        "HKCU" | "HKEY_CURRENT_USER" => "HKEY_CURRENT_USER",
        "HKLM" | "HKEY_LOCAL_MACHINE" => "HKEY_LOCAL_MACHINE",
        "HKU" | "HKEY_USERS" => "HKEY_USERS",
        "HKCR" | "HKEY_CLASSES_ROOT" => "HKEY_CLASSES_ROOT",
        _ => return key.to_string(),
    };
    if rest.is_empty() { full.to_string() } else { format!("{full}\\{rest}") }
}
/// reg.exe-shaped query text from the native API (parsers unchanged).
fn reg_query_text(key: &str, name: Option<&str>, recursive: bool) -> Result<String, String> {
    #[cfg(windows)]
    {
        let mut out = format!("\r\n{}\r\n", reg_full_path(key));
        match name {
            Some(n) => {
                let (typ, data) = reg_native::query_value(key, n)
                    .map_err(|rc| format!("registry query {key} value {n} failed (win32 {rc})"))?;
                let label = if n.is_empty() { "(Default)" } else { n };
                out.push_str(&format!("    {label}    {}    {}\r\n", reg_type_name(typ), reg_data_text(typ, &data)));
            }
            None => {
                for (n, typ, data) in reg_native::values(key) {
                    let label = if n.is_empty() { "(Default)" } else { &n };
                    out.push_str(&format!("    {label}    {}    {}\r\n", reg_type_name(typ), reg_data_text(typ, &data)));
                }
                for sub in reg_native::subkeys(key) {
                    let child = format!("{key}\\{sub}");
                    if recursive {
                        if let Ok(t) = reg_query_text(&child, None, true) { out.push_str(&t); }
                    } else {
                        out.push_str(&format!("\r\n{}\r\n", reg_full_path(&child)));
                    }
                }
            }
        }
        return Ok(out);
    }
    #[cfg(not(windows))]
    { let _ = (key, name, recursive); Err("registry unavailable on this OS".into()) }
}

fn reg_add(key: &str, name: &str, typ: &str, value: &str) -> bool {
    reg_add_err(key, name, typ, value).is_ok()
}

#[track_caller]
fn reg_add_err(key: &str, name: &str, typ: &str, value: &str) -> Result<(), String> {
    #[cfg(windows)]
    {
        let (code, data): (u32, Vec<u8>) = match typ {
            "REG_DWORD" => {
                let v = value.trim().strip_prefix("0x")
                    .and_then(|h| u32::from_str_radix(h, 16).ok())
                    .or_else(|| value.trim().parse::<u32>().ok())
                    .ok_or_else(|| format!("bad REG_DWORD value {value}"))?;
                (4, v.to_le_bytes().to_vec())
            }
            "REG_EXPAND_SZ" => (2, value.encode_utf16().chain([0]).flat_map(|u| u.to_le_bytes()).collect()),
            _ => (1, value.encode_utf16().chain([0]).flat_map(|u| u.to_le_bytes()).collect()),
        };
        return reg_native::set_value(key, name, code, &data).map_err(|rc| {
            disk_log(&format!("registry write failed: key={key} value={name} win32={rc}"));
            format!("registry write {key} value {name} failed (win32 {rc})")
        });
    }
    #[cfg(not(windows))]
    { let _ = (key, name, typ, value); Err("registry unavailable on this OS".into()) }
}

#[track_caller]
fn reg_add_default(key: &str, value: &str) -> bool {
    reg_add(key, "", "REG_SZ", value)
}

#[track_caller]
fn reg_delete_key(key: &str) -> bool {
    #[cfg(windows)]
    { return reg_native::delete_tree(key).is_ok(); }
    #[cfg(not(windows))]
    { let _ = key; false }
}

fn reg_delete_value(key: &str, name: &str) -> bool {
    #[cfg(windows)]
    { return reg_native::delete_value(key, name).is_ok(); }
    #[cfg(not(windows))]
    { let _ = (key, name); false }
}

#[track_caller]
fn reg_query(key: &str, name: &str) -> Result<String, String> {
    reg_query_text(key, Some(name), false)
}

/// Last whitespace token of the query line mentioning `name`.
fn reg_value_last(key: &str, name: &str) -> Option<String> {
    let text = reg_query(key, name).ok()?;
    text.lines()
        .find(|l| l.contains(name))
        .and_then(|l| l.split_whitespace().last().map(|s| s.to_string()))
}

/// Native .reg export (display-layout fallback files) — the
/// old path spawned `reg export` per key.
fn reg_export(key: &str, target: &std::path::Path) -> bool {
    fn section(key: &str, out: &mut String) {
        out.push_str(&format!("\r\n[{}]\r\n", reg_full_path(key)));
        #[cfg(windows)]
        {
            for (n, typ, data) in reg_native::values(key) {
                let label = if n.is_empty() { "@".to_string() }
                    else { format!("\"{}\"", n.replace('\\', "\\\\").replace('"', "\\\"")) };
                match typ {
                    1 => out.push_str(&format!("{label}=\"{}\"\r\n",
                        reg_data_text(typ, &data).replace('\\', "\\\\").replace('"', "\\\""))),
                    4 if data.len() >= 4 => out.push_str(&format!("{label}=dword:{:08x}\r\n",
                        u32::from_le_bytes([data[0], data[1], data[2], data[3]]))),
                    _ => {
                        let hex: Vec<String> = data.iter().map(|b| format!("{b:02x}")).collect();
                        out.push_str(&format!("{label}=hex({typ:x}):{}\r\n", hex.join(",")));
                    }
                }
            }
            for sub in reg_native::subkeys(key) {
                section(&format!("{key}\\{sub}"), out);
            }
        }
    }
    let mut out = String::from("Windows Registry Editor Version 5.00\r\n");
    section(key, &mut out);
    // .reg v5 files are UTF-16LE with BOM.
    let mut bytes = vec![0xFF, 0xFE];
    for u in out.encode_utf16() { bytes.extend_from_slice(&u.to_le_bytes()); }
    std::fs::write(target, bytes).is_ok()
}

// ---------------------------------------------------------------------------
// Drives
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DriveRow {
    pub kind: String, // "drive" | "location"
    pub label: String,
    pub path: String,
}

impl DriveRow {
    fn drive(label: String, path: String) -> Self {
        Self { kind: "drive".into(), label, path }
    }
    fn location(label: String, path: String) -> Self {
        Self { kind: "location".into(), label, path }
    }
    fn is_location(&self) -> bool {
        self.kind == "location"
    }
    fn to_json(&self) -> serde_json::Value {
        serde_json::json!({ "kind": self.kind, "label": self.label, "path": self.path })
    }
}

fn drives_to_json(drives: &[DriveRow]) -> serde_json::Value {
    serde_json::Value::Array(drives.iter().map(|d| d.to_json()).collect())
}

/// Parse a drives list from FFI input: a bare array of
/// {kind,label,path} objects, or an object with a "drives" array.
/// `label` falls back to `letter` (backup-file shape), `path` falls
/// back to `remote_path`.
fn parse_drives(input: &str) -> Vec<DriveRow> {
    let v: serde_json::Value = match serde_json::from_str(input) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };
    let items = match &v {
        serde_json::Value::Array(_) => json_array(v),
        serde_json::Value::Object(_) => {
            json_array(v.get("drives").cloned().unwrap_or(serde_json::Value::Null))
        }
        _ => Vec::new(),
    };
    items
        .iter()
        .map(|item| {
            let kind = match json_str(item, "kind").as_str() {
                "location" => "location".to_string(),
                _ => "drive".to_string(),
            };
            let label = {
                let l = json_str(item, "label");
                if l.is_empty() {
                    json_str(item, "letter")
                } else {
                    l
                }
            };
            let path = {
                let p = json_str(item, "path");
                if p.is_empty() {
                    json_str(item, "remote_path")
                } else {
                    p
                }
            };
            DriveRow { kind, label, path }
        })
        .collect()
}

/// Parse printer-row inputs: an array of strings, an array of
/// {path} objects, or an object with "paths" / "printer_rows".
fn parse_printer_paths(input: &str) -> Vec<String> {
    let v: serde_json::Value = match serde_json::from_str(input) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };
    let items = match &v {
        serde_json::Value::Array(_) => json_array(v),
        serde_json::Value::Object(_) => {
            let inner = v
                .get("paths")
                .or_else(|| v.get("printer_rows"))
                .cloned()
                .unwrap_or(serde_json::Value::Null);
            json_array(inner)
        }
        _ => Vec::new(),
    };
    items
        .iter()
        .map(|item| match item {
            serde_json::Value::String(s) => s.clone(),
            _ => {
                let p = json_str(item, "path");
                if p.is_empty() {
                    json_str(item, "port")
                } else {
                    p
                }
            }
        })
        .collect()
}

fn normalized_letter(raw: &str) -> Option<String> {
    let l = raw.trim().trim_end_matches(':').to_uppercase();
    if l.len() == 1 && l.chars().next().unwrap().is_ascii_alphabetic() {
        Some(l)
    } else {
        None
    }
}

/// Sanitize a network-location shortcut name for use as a file name.
pub fn sanitize_location_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if matches!(c, '\\' | '/' | ':' | '*' | '?' | '"' | '<' | '>' | '|') {
                '_'
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.trim().to_string();
    if cleaned.is_empty() {
        "Network Location".into()
    } else {
        cleaned
    }
}

/// Folder where Windows keeps network-location shortcuts.
fn network_shortcuts_dir() -> Option<PathBuf> {
    std::env::var("APPDATA")
        .ok()
        .map(|a| PathBuf::from(a).join(r"Microsoft\Windows\Network Shortcuts"))
}

/// Live network locations on this PC: (shortcut name, UNC target),
/// resolved from the .lnk files in Network Shortcuts through
/// IShellLinkW directly. This used to spawn PowerShell +
/// WScript.Shell at every startup (one of four PowerShell
/// spawns on the startup path); the native resolve is the
/// same data with no child process.
fn collect_network_locations() -> Vec<(String, String)> {
    let Some(dir) = network_shortcuts_dir() else {
        return Vec::new();
    };
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut lnks: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.extension()
                .map(|x| x.to_string_lossy().eq_ignore_ascii_case("lnk"))
                .unwrap_or(false)
        })
        .collect();
    lnks.sort();
    let mut out = Vec::new();
    for lnk in lnks {
        let name = lnk
            .file_stem()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        if name.is_empty() {
            continue;
        }
        if let Some(target) = resolve_shortcut_target(&lnk) {
            if target.starts_with(r"\\") {
                out.push((name, target));
            }
        }
    }
    out
}

/// Target path of a .lnk via IShellLinkW (UNC-priority, so a
/// network shortcut reports its \\server\\share target, like
/// WScript.Shell's TargetPath did). None off Windows / on any
/// COM failure — a shortcut that cannot resolve is skipped,
/// exactly as the PowerShell read skipped empty targets.
#[cfg(windows)]
fn resolve_shortcut_target(lnk: &std::path::Path) -> Option<String> {
    use windows::core::{Interface, PCWSTR};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize,
        CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, IPersistFile,
        STGM,
    };
    use windows::Win32::UI::Shell::{IShellLinkW, ShellLink};
    unsafe {
        let hr = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let result = (|| -> Option<String> {
            let link: IShellLinkW =
                CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)
                    .ok()?;
            let persist: IPersistFile = link.cast().ok()?;
            let wide: Vec<u16> = lnk
                .to_string_lossy()
                .encode_utf16()
                .chain([0])
                .collect();
            persist.Load(PCWSTR(wide.as_ptr()), STGM(0)).ok()?;
            let mut buf = vec![0u16; 1024];
            // SLGP_UNCPRIORITY: report the UNC path, not a
            // mapped-drive-letter form of the same target.
            link.GetPath(&mut buf, std::ptr::null_mut(), 0x2)
                .ok()?;
            let end = buf.iter().position(|&c| c == 0).unwrap_or(0);
            if end == 0 {
                return None;
            }
            Some(String::from_utf16_lossy(&buf[..end]))
        })();
        if hr.is_ok() {
            CoUninitialize();
        }
        result
    }
}
#[cfg(not(windows))]
fn resolve_shortcut_target(_lnk: &std::path::Path) -> Option<String> {
    None
}

/// Live session drive mappings: (letter, UNC path) from
/// WNetGetConnectionW per letter — the same live-session view
/// Get-SmbMapping gave, without a PowerShell spawn. A letter
/// with no live connection (or an unavailable one) is simply
/// absent; persistent mappings still arrive via the registry
/// read below.
#[cfg(windows)]
fn live_mapped_drives() -> Vec<(String, String)> {
    #[link(name = "mpr")]
    extern "system" {
        fn WNetGetConnectionW(
            local: *const u16,
            remote: *mut u16,
            len: *mut u32,
        ) -> u32;
    }
    let mut out = Vec::new();
    for letter in b'A'..=b'Z' {
        let local: Vec<u16> = vec![letter as u16, ':' as u16, 0];
        let mut buf = vec![0u16; 1024];
        let mut len = buf.len() as u32;
        let mut rc = unsafe {
            WNetGetConnectionW(local.as_ptr(), buf.as_mut_ptr(), &mut len)
        };
        if rc == 234 && len > buf.len() as u32 {
            // ERROR_MORE_DATA: len now holds the needed size.
            buf = vec![0u16; len as usize];
            rc = unsafe {
                WNetGetConnectionW(
                    local.as_ptr(),
                    buf.as_mut_ptr(),
                    &mut len,
                )
            };
        }
        if rc != 0 {
            continue;
        }
        let end = buf.iter().position(|&c| c == 0).unwrap_or(0);
        if end == 0 {
            continue;
        }
        let remote = String::from_utf16_lossy(&buf[..end]);
        if let Some(entry) =
            mapped_drive_entry(&(letter as char).to_string(), &remote)
        {
            out.push(entry);
        }
    }
    out
}
#[cfg(not(windows))]
fn live_mapped_drives() -> Vec<(String, String)> {
    Vec::new()
}

/// Persistent drive mappings from HKCU\\Network (letter ->
/// RemotePath), read through the native registry API. This is
/// the same key the old PowerShell read enumerated.
fn registry_mapped_drives() -> Vec<(String, String)> {
    #[cfg(windows)]
    {
        let mut out = Vec::new();
        for letter in reg_native::subkeys(r"HKCU\Network") {
            if let Some(path) =
                reg_sz(&format!(r"HKCU\Network\{letter}"), "RemotePath")
            {
                if let Some(entry) = mapped_drive_entry(&letter, &path) {
                    out.push(entry);
                }
            }
        }
        out
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

/// One mapped-drive row candidate: a single letter and a UNC
/// path, or nothing. Pure, so the filter is testable off
/// Windows.
fn mapped_drive_entry(letter: &str, remote: &str)
    -> Option<(String, String)> {
    let letter = normalized_letter(letter)?;
    let remote = remote.trim();
    if !remote.starts_with(r"\\") {
        return None;
    }
    Some((letter, remote.to_string()))
}

// ---------------------------------------------------------------------------
// Config file (UtilityCloset.ini next to current_exe)
// ---------------------------------------------------------------------------

fn config_path() -> PathBuf {
    let mut p = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    p.set_file_name("UtilityCloset.ini");
    p
}

/// Pure parse of ini text (also used by tests, so the file itself is
/// never touched by unit tests).
pub fn parse_config_text(text: &str) -> Vec<DriveRow> {
    let mut map = std::collections::HashMap::new();
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('=') {
            map.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    let count: usize = map.get("Count").and_then(|s| s.parse().ok()).unwrap_or(0);
    let mut drives = Vec::new();
    for i in 0..count.min(MAX_DRIVES) {
        // Label{i} is the current key; Letter{i} is the pre-1.0.12
        // key, kept so old configs still load (as Drives).
        let label = map
            .get(&format!("Label{i}"))
            .or_else(|| map.get(&format!("Letter{i}")))
            .cloned()
            .unwrap_or_default();
        let kind = match map.get(&format!("Kind{i}")).map(|s| s.as_str()) {
            Some("location") => "location".to_string(),
            _ => "drive".to_string(),
        };
        let path = map.get(&format!("Path{i}")).cloned().unwrap_or_default();
        drives.push(DriveRow { kind, label, path });
    }
    drives
}

pub fn serialize_config(drives: &[DriveRow]) -> String {
    let mut s = format!("Count={}\n", drives.len());
    for (i, d) in drives.iter().enumerate() {
        let kind = if d.is_location() { "location" } else { "drive" };
        s.push_str(&format!("Kind{i}={kind}\n"));
        s.push_str(&format!("Label{i}={}\n", d.label.trim()));
        s.push_str(&format!("Path{i}={}\n", d.path.trim()));
    }
    s
}

fn load_config_vec() -> Vec<DriveRow> {
    let text = std::fs::read_to_string(config_path()).unwrap_or_default();
    parse_config_text(&text)
}

/// Write-then-rename with fsync: a crash or the updater's restart
/// can never leave a half-written config/state file behind.
fn atomic_write(path: &std::path::Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(dir) = path.parent() {
        if !dir.as_os_str().is_empty() {
            std::fs::create_dir_all(dir)?;
        }
    }
    let tmp = path.with_extension("tmp");
    {
        let mut f = std::fs::File::create(&tmp)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)
}

fn save_config_vec(drives: &[DriveRow]) -> Result<(), String> {
    // Preserve Intended* audit keys across drive-config saves.
    let intended = intended_states();
    let mut text = serialize_config(drives);
    for (id, key) in INTENDED_KEYS {
        if let Some(on) = intended.get(id) {
            text.push_str(&format!("{key}={}\n", if *on { 1 } else { 0 }));
        }
    }
    atomic_write(&config_path(), &text).map_err(|e| e.to_string())
}

// ---------------------------------------------------------------------------
// Backup folder (cached with OnceLock — see egui comment in code)
// ---------------------------------------------------------------------------

/// The real Documents folder: read from the Shell Folders
/// registry value (which follows OneDrive redirection) with a
/// USERPROFILE\Documents fallback. Also where Launching Reality
/// publishes its fleet state (Documents\Launching Reality), so
/// both apps must resolve it the same way.
pub fn documents_dir() -> PathBuf {
    let docs: Option<PathBuf> = reg_sz(
        r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders",
        "Personal",
    ).filter(|v| !v.trim().is_empty()).map(PathBuf::from);
    docs.unwrap_or_else(|| {
        let home = std::env::var("USERPROFILE")
            .or_else(|_| std::env::var("HOME"))
            .unwrap_or_else(|_| ".".into());
        PathBuf::from(home).join("Documents")
    })
}

/// The app's backup folder: Documents\Utility Closet.
pub fn backup_dir() -> PathBuf {
    // Cached after the first call (OnceLock): the old version ran
    // `reg query` on EVERY call, and the Overview and Backup pages
    // call backup_file_path() on EVERY FRAME to show "Backups live
    // in…". That was a reg.exe spawn + wait per frame on the UI
    // thread — 60 processes a second — which is why dragging the
    // window stuttered on an otherwise fast PC (window moves only
    // redraw when the app frames, so a blocked UI thread makes
    // the window trail the cursor). The Documents path does not
    // change during a run (a OneDrive redirection change needs a
    // restart anyway), so caching it is safe.
    static CACHED: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    CACHED
        .get_or_init(|| documents_dir().join("Utility Closet"))
        .clone()
}

fn backup_file_path() -> PathBuf {
    backup_dir().join("UtilityCloset-Backup.json")
}

// ---------------------------------------------------------------------------
// Registry state reads (egui's is_* functions, verbatim)
// ---------------------------------------------------------------------------

fn is_dark_mode() -> bool {
    reg_dword(r"HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme") == Some(0)
}

/// Forced shutdown: HKCU\Control Panel\Desktop values that decide whether
/// Windows' own Shut down / Restart buttons stop at the "apps are
/// preventing shutdown" warning or end blocking apps themselves.
/// ON:  AutoEndTasks=1, WaitToKillAppTimeout=2000, HungAppTimeout=2000
/// OFF: AutoEndTasks=0, WaitToKillAppTimeout=20000, HungAppTimeout=5000
/// (the Windows defaults). Read switch is AutoEndTasks=1.
fn is_forced_shutdown() -> bool {
    match reg_value_last(DESKTOP_KEY, "AutoEndTasks") {
        Some(v) => v == "1",
        None => false,
    }
}

/// Instantly close frozen apps. Read switch is HungAppTimeout <= 1000.
/// Shares keys with forced shutdown (which uses 2000), so callers
/// re-read the other toggle after either one changes.
fn is_instant_close_frozen() -> bool {
    // HungAppTimeout is REG_SZ holding a decimal string.
    reg_sz(DESKTOP_KEY, "HungAppTimeout")
        .and_then(|v| v.trim().parse::<u32>().ok())
        .map(|ms| ms > 0 && ms <= 1000)
        .unwrap_or(false)
}

/// Windows welcome experience. Read switch is ScoobeSystemSettingEnabled:
/// 0 = off, 1 or missing = on (the Windows default).
fn is_welcome_experience_on() -> bool {
    match reg_query(
        r"HKCU\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement",
        "ScoobeSystemSettingEnabled",
    ) {
        Ok(text) => {
            let line = text.lines().find(|l| l.contains("ScoobeSystemSettingEnabled"));
            match line.and_then(|l| l.split_whitespace().last()) {
                Some("0") | Some("0x0") => false,
                _ => true,
            }
        }
        Err(_) => true,
    }
}

/// Always show all tray icons. Read switch is EnableAutoTray:
/// 0 = show-all on, 1 or missing = normal.
fn is_show_all_tray_icons() -> bool {
    match reg_query(
        r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer",
        "EnableAutoTray",
    ) {
        Ok(text) => {
            let line = text.lines().find(|l| l.contains("EnableAutoTray"));
            match line.and_then(|l| l.split_whitespace().last()) {
                Some("0") | Some("0x0") => true,
                _ => false,
            }
        }
        Err(_) => false,
    }
}

/// Microsoft Copilot in Windows. Read switch is the TurnOffWindowsCopilot
/// policy: 1 = off, anything else or missing = on (the Windows default).
/// Note: this is the Windows Copilot experience, not the standalone app.
fn is_copilot_enabled() -> bool {
    match reg_query(
        r"HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot",
        "TurnOffWindowsCopilot",
    ) {
        Ok(text) => {
            let line = text.lines().find(|l| l.contains("TurnOffWindowsCopilot"));
            match line.and_then(|l| l.split_whitespace().last()) {
                Some("1") | Some("0x1") => false,
                _ => true,
            }
        }
        Err(_) => true,
    }
}

const CLASSIC_MENU_KEY: &str =
    r"HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}";

/// Classic (full) right-click menu on Windows 11. On when the
/// InprocServer32 default value exists and is empty, which stops
/// Explorer loading the shortened Windows 11 menu handler.
fn is_classic_context_menu() -> bool {
    let key = format!("{CLASSIC_MENU_KEY}\\InprocServer32");
    reg_query_text(&key, Some(""), false)
        .map(|t| t.lines().any(|l| l.contains("REG_SZ")
            && l.split("REG_SZ").nth(1).map(|v| v.trim().is_empty()).unwrap_or(false)))
        .unwrap_or(false)
}

/// Fresh installs (no config yet) default Start with Windows and
/// Close minimizes to tray ON. A recorded choice always wins; an
/// existing config without the key seeds from the actual state, so
/// upgrading never flips a choice made before recording existed.
fn tray_default(recorded: Option<bool>, config_exists: bool, actual: bool) -> bool {
    recorded.unwrap_or(if config_exists { actual } else { true })
}

#[cfg(windows)]
fn seed_tray_defaults() {
    let recorded = intended_states();
    if recorded.contains_key("start_with_windows") && recorded.contains_key("close_to_tray") {
        return;
    }
    let config_exists = config_path().exists();
    let start = tray_default(recorded.get("start_with_windows").copied(), config_exists, is_start_with_windows());
    let close = tray_default(recorded.get("close_to_tray").copied(), config_exists, false);
    if start && !is_start_with_windows() {
        let _ = apply_start_with_windows(true);
    }
    apply_close_to_tray(close);
    record_intended(&[("start_with_windows", start), ("close_to_tray", close)]);
}
#[cfg(not(windows))]
fn seed_tray_defaults() {}

fn get_states_value() -> serde_json::Value {
    seed_tray_defaults();
    // Every is_* read spawns reg/powershell; they are independent,
    // so run them concurrently (startup latency = slowest read,
    // not the sum of ~11 process spawns). Intended states are
    // read from the ini once, not once per toggle.
    let intended = intended_states();
    let (forced, instant, welcome, tray_all, copilot, classic, start_win, dark, arrows) =
        std::thread::scope(|scope| {
            let a = scope.spawn(is_forced_shutdown);
            let b = scope.spawn(is_instant_close_frozen);
            let c = scope.spawn(is_welcome_experience_on);
            let d = scope.spawn(is_show_all_tray_icons);
            let e = scope.spawn(is_copilot_enabled);
            let g = scope.spawn(is_classic_context_menu);
            let h = scope.spawn(is_start_with_windows);
            let i = scope.spawn(is_dark_mode);
            let j = scope.spawn(is_hide_shortcut_arrows);
            (
                a.join().unwrap_or(false),
                b.join().unwrap_or(false),
                c.join().unwrap_or(true),
                d.join().unwrap_or(false),
                e.join().unwrap_or(true),
                g.join().unwrap_or(false),
                h.join().unwrap_or(false),
                i.join().unwrap_or(false),
                j.join().unwrap_or(false),
            )
        });
    serde_json::json!({
        "forced_shutdown": forced,
        "instant_close_frozen": instant,
        "welcome_experience_on": welcome,
        "show_all_tray_icons": tray_all,
        "copilot_enabled": copilot,
        "classic_context_menu": classic,
        "start_with_windows": start_win,
        "close_to_tray": intended.get("close_to_tray").copied().unwrap_or(true),
        "hide_shortcut_arrows": arrows,
        "tray_active": TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst),
        "dark_mode": dark,
        "backup_dir": backup_dir().to_string_lossy(),
        "backup_file_path": backup_file_path().to_string_lossy(),
        "computer": computer_name(),
        "elevated": is_elevated(),
    })
}

// ---------------------------------------------------------------------------
// Drives: map / disconnect / load-existing
// ---------------------------------------------------------------------------

/// Map every row with a non-empty path. Drive rows use `net use`,
/// Location rows create a Network Shortcuts .lnk. Returns
/// (normalized drives, log, mapped count). Normalization of Drive
/// labels and the config save happen exactly as in egui.
fn map_drives_vec(drives_in: &[DriveRow]) -> (Vec<DriveRow>, Vec<String>, usize) {
    let mut log: Vec<String> = Vec::new();
    let mut mapped = 0usize;
    for row in drives_in {
        let path = row.path.trim();
        if path.is_empty() {
            continue;
        }
        if row.is_location() {
            let name = sanitize_location_name(&row.label);
            log.push(format!("Adding network location '{name}' -> {path} ..."));
            let script = format!(
                "$dir = Join-Path $env:APPDATA 'Microsoft\\Windows\\Network Shortcuts'; \
                 New-Item -ItemType Directory -Force $dir | Out-Null; \
                 $s = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $dir '{name}.lnk')); \
                 $s.TargetPath = '{path_esc}'; $s.Save()",
                name = name.replace('\'', ""),
                path_esc = path.replace('\'', ""),
            );
            match run_ps(&script) {
                Ok(_) => {
                    mapped += 1;
                    log.push(format!("Network location '{name}' added (This PC > Network locations)."));
                }
                Err(e) => log.push(format!("Failed to add network location '{name}': {e}")),
            }
        } else {
            match normalized_letter(&row.label) {
                Some(letter) => {
                    log.push(format!("Mapping {letter}: to {path} ..."));
                    let target = format!("{letter}:");
                    let (ok, mut lines) = run_logged("net", &["use", &target, path, "/persistent:yes"]);
                    log.append(&mut lines);
                    if ok {
                        mapped += 1;
                    }
                }
                None => {
                    log.push("Skipped drive row: invalid drive letter.".to_string());
                }
            }
        }
    }
    let mut drives: Vec<DriveRow> = drives_in.to_vec();
    for row in &mut drives {
        if !row.is_location() {
            if let Some(l) = normalized_letter(&row.label) {
                row.label = l;
            }
        }
    }
    if mapped > 0 {
        let _ = save_config_vec(&drives);
        log.push("Network list saved for next time.".to_string());
    } else {
        log.push(r"Nothing mapped. Enter a network path first (e.g. \\SERVER\share).".to_string());
    }
    (drives, log, mapped)
}

fn disconnect_drives_vec(drives_in: &[DriveRow]) -> Vec<String> {
    let mut log: Vec<String> = Vec::new();
    for row in drives_in {
        if row.is_location() {
            let name = sanitize_location_name(&row.label);
            if let Some(dir) = network_shortcuts_dir() {
                let link = dir.join(format!("{name}.lnk"));
                match std::fs::remove_file(&link) {
                    Ok(_) => log.push(format!("Removed network location '{name}'.")),
                    Err(_) => log.push(format!(
                        "Network location '{name}' shortcut not found at {}.",
                        link.display()
                    )),
                }
            }
        } else if let Some(letter) = normalized_letter(&row.label) {
            log.push(format!("Disconnecting {letter}: ..."));
            let target = format!("{letter}:");
            let (_, mut lines) = run_logged("net", &["use", &target, "/delete", "/y"]);
            log.append(&mut lines);
        }
    }
    log
}

/// Fill the drive rows from the PC's currently mapped drives
/// (Get-SmbMapping), the HKCU\Network fallback (the elevated-session
/// fix), and existing Network Shortcuts locations. Merges by letter /
/// path, saves the config when anything was loaded, and returns
/// (drives, log). Load Existing remains a manual re-scan; removing a
/// live row only hides it until the next launch — Disconnect removes it.
fn load_existing_vec(drives_in: &[DriveRow]) -> (Vec<DriveRow>, Vec<String>) {
    let mut log: Vec<String> = Vec::new();
    let mut drives: Vec<DriveRow> = drives_in.to_vec();
    let mut loaded_drives = 0usize;
    let mut confirmed: std::collections::HashSet<String> = std::collections::HashSet::new();
    // Native reads (WNet + registry + IShellLink), no
    // PowerShell spawns: startup used to launch three
    // PowerShell processes here alone. Merge order (live
    // mappings, registry fallback, locations) is unchanged.
    let smb = live_mapped_drives();
    let network_reg = registry_mapped_drives();
    let locations = collect_network_locations();
    if smb.is_empty() {
        log.push("No live session mappings found (an elevated session sees only its own mappings).".to_string());
    }
    for (letter, path) in smb {
        confirmed.insert(letter.clone());
        if let Some(row) = drives.iter_mut().find(|r| {
            !r.is_location()
                && normalized_letter(&r.label).as_deref() == Some(letter.as_str())
        }) {
            row.path = path;
        } else if drives.len() < MAX_DRIVES {
            drives.push(DriveRow::drive(letter, path));
        }
        loaded_drives += 1;
    }
    // Registry fallback — the actual fix for "0 drives" on a PC that
    // clearly has mapped drives. This app runs as Administrator, and
    // a mapped drive belongs to the user session that created it:
    // Get-SmbMapping in an elevated session sees only that session's
    // mappings, which is usually none, even though Explorer (standard
    // session) shows X: and Y: plainly. The mapping definitions
    // themselves live in HKCU\Network\<letter> with a RemotePath
    // value, and the same user's hive is readable from the elevated
    // process — so read those. Only letters SmbMapping didn't already
    // cover are added (live session wins if the two ever disagree).
    for (letter, path) in network_reg {
        if confirmed.contains(&letter) {
            continue;
        }
        confirmed.insert(letter.clone());
        if let Some(row) = drives.iter_mut().find(|r| {
            !r.is_location()
                && normalized_letter(&r.label).as_deref() == Some(letter.as_str())
        }) {
            row.path = path;
            loaded_drives += 1;
        } else if drives.len() < MAX_DRIVES {
            drives.push(DriveRow::drive(letter, path));
            loaded_drives += 1;
        }
    }
    let mut loaded_locations = 0usize;
    for (name, target) in locations {
        if drives.iter().any(|r| r.is_location() && r.path.eq_ignore_ascii_case(&target)) {
            continue;
        }
        if drives.len() < MAX_DRIVES {
            drives.push(DriveRow::location(name, target));
            loaded_locations += 1;
        }
    }
    if loaded_drives > 0 || loaded_locations > 0 {
        let has_real = drives.iter().any(|x| !x.path.trim().is_empty());
        if has_real {
            drives.retain(|r| !r.path.trim().is_empty());
        }
        let _ = save_config_vec(&drives);
    }
    log.push(format!(
        "Loaded {loaded_drives} existing mapped drive(s) and {loaded_locations} network location(s) into the list."
    ));
    (drives, log)
}

// ---------------------------------------------------------------------------
// Printers
// ---------------------------------------------------------------------------

fn refresh_printers_vec() -> (Vec<String>, Vec<String>) {
    // EnumPrintersW (local + connections) is the native list
    // Get-Printer reported; the PowerShell spawn it replaces
    // ran at every startup. PowerShell remains only as a
    // fallback if the spooler call itself fails.
    match enum_printers() {
        Some(printers) => {
            let log = vec![format!(
                "Found {} installed printer(s).",
                printers.len()
            )];
            (printers, log)
        }
        None => refresh_printers_ps(),
    }
}

/// Installed printer names via EnumPrintersW level 4 (name
/// only). None when the spooler call fails, so the caller can
/// fall back; an empty list is a real answer, not a failure.
#[cfg(windows)]
fn enum_printers() -> Option<Vec<String>> {
    #[repr(C)]
    struct PrinterInfo4 {
        name: *mut u16,
        server: *mut u16,
        attributes: u32,
    }
    #[link(name = "winspool")]
    extern "system" {
        fn EnumPrintersW(
            flags: u32,
            name: *const u16,
            level: u32,
            buf: *mut u8,
            buf_len: u32,
            needed: *mut u32,
            returned: *mut u32,
        ) -> i32;
    }
    // PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS: local
    // printers plus this user's network connections, the set
    // Get-Printer listed.
    const FLAGS: u32 = 0x2 | 0x4;
    unsafe {
        let mut needed = 0u32;
        let mut returned = 0u32;
        EnumPrintersW(
            FLAGS,
            std::ptr::null(),
            4,
            std::ptr::null_mut(),
            0,
            &mut needed,
            &mut returned,
        );
        if needed == 0 {
            // No printers (or spooler down with nothing to
            // report): a real empty answer either way would
            // hide a spooler failure, so only trust it when
            // the sizing call also returned zero printers.
            return if returned == 0 { Some(Vec::new()) } else { None };
        }
        let mut buf = vec![0u8; needed as usize];
        let ok = EnumPrintersW(
            FLAGS,
            std::ptr::null(),
            4,
            buf.as_mut_ptr(),
            needed,
            &mut needed,
            &mut returned,
        );
        if ok == 0 {
            return None;
        }
        let mut names = Vec::new();
        for i in 0..returned as usize {
            let info = &*(buf.as_ptr() as *const PrinterInfo4).add(i);
            if info.name.is_null() {
                continue;
            }
            let mut len = 0usize;
            while *info.name.add(len) != 0 {
                len += 1;
            }
            let name =
                String::from_utf16_lossy(std::slice::from_raw_parts(
                    info.name, len,
                ));
            let name = name.trim().to_string();
            if !name.is_empty()
                && !names.iter().any(|n: &String| {
                    n.eq_ignore_ascii_case(&name)
                })
            {
                names.push(name);
            }
        }
        Some(names)
    }
}
#[cfg(not(windows))]
fn enum_printers() -> Option<Vec<String>> {
    None
}

fn refresh_printers_ps() -> (Vec<String>, Vec<String>) {
    let out = new_cmd("powershell")
        .args(["-NoProfile", "-Command", "Get-Printer | Select-Object -ExpandProperty Name"])
        .output();
    match out {
        Ok(o) => {
            let text = String::from_utf8_lossy(&o.stdout);
            let printers: Vec<String> = text
                .lines()
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty())
                .collect();
            let log = vec![format!("Found {} installed printer(s).", printers.len())];
            (printers, log)
        }
        Err(e) => (Vec::new(), vec![format!("Failed to list printers: {e}")]),
    }
}

/// Add every non-empty printer path (bulk, like Map Drives), capped at
/// MAX_PRINTERS rows. Returns (log, added, refreshed printers).
/// NOTE (egui quirk, preserved): `run_logged` only counts a run as ok
/// when its output contains "successfully", and rundll32 printui is
/// silent on success — so a successful add logs "Add may have
/// failed …" and does NOT trigger the refresh, exactly as egui did.
/// Callers that need a fresh list should call uc_refresh_printers()
/// after adding.
fn add_printers_vec(paths_in: &[String]) -> (Vec<String>, usize, Vec<String>) {
    let mut log: Vec<String> = Vec::new();
    let rows: Vec<String> = paths_in
        .iter()
        .map(|p| p.trim().to_string())
        .filter(|p| !p.is_empty())
        .collect();
    if rows.is_empty() {
        log.push("Enter a printer path first (e.g. \\\\SERVER\\Printer).".to_string());
        return (log, 0, Vec::new());
    }
    let rows: Vec<String> = rows.into_iter().take(MAX_PRINTERS).collect();
    if paths_in.iter().filter(|p| !p.trim().is_empty()).count() > MAX_PRINTERS {
        log.push(format!("Only the first {MAX_PRINTERS} printer paths are added."));
    }
    let mut added = 0usize;
    for path in &rows {
        log.push(format!("Adding printer {path} ..."));
        let (ok, mut lines) = run_logged("rundll32", &["printui.dll,PrintUIEntry", "/in", "/n", path]);
        log.append(&mut lines);
        if ok {
            log.push(format!("Printer {path} added."));
            added += 1;
        } else {
            log.push("Add may have failed — check the path and that the print server is reachable.".to_string());
        }
    }
    let mut printers = Vec::new();
    if added > 0 {
        let (p, mut plog) = refresh_printers_vec();
        printers = p;
        log.append(&mut plog);
    }
    (log, added, printers)
}

// ---------------------------------------------------------------------------
// Monitors: snapshot / detect / apply
// ---------------------------------------------------------------------------

/// Live monitor snapshot, one query for both Detect and Export.
/// Uses EnumDisplayDevices + EnumDisplaySettings (current mode),
/// NOT Screen::AllScreens — that only gives Bounds, which hides
/// rotation: a portrait monitor's Bounds are already swapped, so
/// a restore that only sets width/height comes back landscape
/// (or fails) because dmDisplayOrientation is never set. This
/// query also gives refresh rate, which AllScreens never had.
/// Fields per display: device, primary, x, y, width, height,
/// bits, orientation (0=0°, 1=90°, 2=180°, 3=270°), refresh (Hz).
fn snapshot_monitors() -> Result<Vec<serde_json::Value>, String> {
    let script = r#"
$code = @'
using System;
using System.Runtime.InteropServices;
public static class DispSnap {
    [StructLayout(LayoutKind.Sequential)]
    public struct POINTL { public int x; public int y; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra; public int dmFields;
        public short dmOrientation; public short dmPaperSize; public short dmPaperLength; public short dmPaperWidth; public short dmScale; public short dmCopies; public short dmDefaultSource; public short dmPrintQuality;
        public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
        public int dmDisplayFlags; public int dmDisplayFrequency; public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType; public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
        public POINTL dmPosition;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern bool EnumDisplaySettings(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
}
'@
Add-Type -TypeDefinition $code
$out = @()
for ($i = 0; $true; $i++) {
    $dd = New-Object DispSnap+DISPLAY_DEVICE; $dd.cb = [System.Runtime.InteropServices.Marshal]::SizeOf($dd)
    if (-not [DispSnap]::EnumDisplayDevices($null, $i, [ref]$dd, 0)) { break }
    if (($dd.StateFlags -band 1) -eq 0) { continue }
    $dm = New-Object DispSnap+DEVMODE; $dm.dmSize = [System.Runtime.InteropServices.Marshal]::SizeOf($dm)
    if (-not [DispSnap]::EnumDisplaySettings($dd.DeviceName, -1, [ref]$dm)) { continue }
    $out += [PSCustomObject]@{
        DeviceName = $dd.DeviceName; Primary = (($dd.StateFlags -band 4) -ne 0)
        X = $dm.dmPosition.x; Y = $dm.dmPosition.y
        Width = $dm.dmPelsWidth; Height = $dm.dmPelsHeight
        BitsPerPixel = $dm.dmBitsPerPel; Orientation = $dm.dmDisplayOrientation; Refresh = $dm.dmDisplayFrequency
    }
}
$out | ConvertTo-Json -Compress
"#;
    let text = run_ps(script)?;
    let v = serde_json::from_str::<serde_json::Value>(&text)
        .map_err(|_| "Could not read monitor layout.".to_string())?;
    Ok(json_array(v)
        .iter()
        .map(|item| {
            serde_json::json!({
                "device": json_str(item, "DeviceName"),
                "primary": json_bool(item, "Primary"),
                "x": json_i64(item, "X"),
                "y": json_i64(item, "Y"),
                "width": json_i64(item, "Width"),
                "height": json_i64(item, "Height"),
                "bits": json_i64(item, "BitsPerPixel"),
                "orientation": json_i64(item, "Orientation"),
                "refresh": json_i64(item, "Refresh"),
            })
        })
        .collect())
}

fn monitor_summary(monitors: &[serde_json::Value]) -> String {
    let mut summary = String::new();
    for m in monitors {
        let orient = match json_i64(m, "orientation") {
            1 => ", 90°",
            2 => ", 180°",
            3 => ", 270°",
            _ => "",
        };
        let refresh = json_i64(m, "refresh");
        summary.push_str(&format!(
            "{} — {}x{} at ({}, {}){}{}{}\n",
            json_str(m, "device"),
            json_i64(m, "width"),
            json_i64(m, "height"),
            json_i64(m, "x"),
            json_i64(m, "y"),
            if json_bool(m, "primary") { " (primary)" } else { "" },
            orient,
            if refresh > 0 { format!(", {refresh} Hz") } else { String::new() },
        ));
    }
    summary
}

fn monitor_layout_doc(monitors: &[serde_json::Value]) -> serde_json::Value {
    serde_json::json!({
        "format": "UtilityClosetMonitorLayout",
        "version": 1,
        "computer": computer_name(),
        "exported": timestamp(),
        "monitors": monitors,
    })
}

/// Detect the current monitors and write
/// Documents\Utility Closet\Monitor-Layout.json so the layout can be
/// applied on its own, without a full backup. Returns
/// (monitors, summary, log, layout_path).
fn detect_monitors_vec() -> (Vec<serde_json::Value>, String, Vec<String>, String) {
    let mut log: Vec<String> = Vec::new();
    match snapshot_monitors() {
        Ok(monitors) => {
            let summary = monitor_summary(&monitors);
            let dir = backup_dir();
            let mut layout_path = String::new();
            if std::fs::create_dir_all(&dir).is_ok() {
                let doc = monitor_layout_doc(&monitors);
                let path = dir.join("Monitor-Layout.json");
                if std::fs::write(&path, serde_json::to_string_pretty(&doc).unwrap_or_default()).is_ok() {
                    layout_path = path.to_string_lossy().to_string();
                    log.push(format!(
                        "Detected {} monitor(s); layout saved to {}.",
                        monitors.len(),
                        path.display()
                    ));
                }
            }
            (monitors, summary, log, layout_path)
        }
        Err(e) => (Vec::new(), String::new(), vec![format!("Monitor detection failed: {e}")], String::new()),
    }
}

/// Build the PowerShell monitor-restore script for a monitor list
/// (payload JSON is single-quote escaped, as in egui).
fn build_apply_monitor_script(monitors: &[serde_json::Value]) -> String {
    let payload = serde_json::to_string(monitors)
        .unwrap_or_default()
        .replace('\'', "''");
    let mut script = String::from(
        r#"
$ErrorActionPreference = 'Stop'
$code = @'
using System;
using System.Runtime.InteropServices;
public static class Disp {
    [StructLayout(LayoutKind.Sequential)]
    public struct POINTL { public int x; public int y; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra; public int dmFields;
        public short dmOrientation; public short dmPaperSize; public short dmPaperLength; public short dmPaperWidth; public short dmScale; public short dmCopies; public short dmDefaultSource; public short dmPrintQuality;
        public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
        public int dmDisplayFlags; public int dmDisplayFrequency; public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType; public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
        public POINTL dmPosition;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern bool EnumDisplaySettings(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
    [DllImport("user32.dll", CharSet = CharSet.Ansi)] public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwflags, IntPtr lParam);
    [DllImport("user32.dll")] public static extern int ChangeDisplaySettings(IntPtr devMode, uint flags);
}
'@
Add-Type -TypeDefinition $code
$monitors = '__PAYLOAD__' | ConvertFrom-Json
if ($monitors -isnot [array]) { $monitors = @($monitors) }
$results = @()
for ($i = 0; $true; $i++) {
    $dd = New-Object Disp+DISPLAY_DEVICE; $dd.cb = [System.Runtime.InteropServices.Marshal]::SizeOf($dd)
    if (-not [Disp]::EnumDisplayDevices($null, $i, [ref]$dd, 0)) { break }
    $want = $monitors | Where-Object { $_.device -eq $dd.DeviceName } | Select-Object -First 1
    if (-not $want) { $results += "$($dd.DeviceName): not in backup, skipped"; continue }
    $dm = New-Object Disp+DEVMODE; $dm.dmSize = [System.Runtime.InteropServices.Marshal]::SizeOf($dm)
    if (-not [Disp]::EnumDisplaySettings($dd.DeviceName, -1, [ref]$dm)) { $results += "$($dd.DeviceName): could not read current mode"; continue }
    $dm.dmFields = 0x20 -bor 0x80000 -bor 0x100000
    $dm.dmPelsWidth = [int]$want.width; $dm.dmPelsHeight = [int]$want.height
    $dm.dmPosition = New-Object Disp+POINTL; $dm.dmPosition.x = [int]$want.x; $dm.dmPosition.y = [int]$want.y
    if ([int]$want.bits -gt 0) { $dm.dmFields = $dm.dmFields -bor 0x40000; $dm.dmBitsPerPel = [int]$want.bits }
    if ($null -ne $want.orientation) { $dm.dmFields = $dm.dmFields -bor 0x80; $dm.dmDisplayOrientation = [short]$want.orientation }
    if ([int]$want.refresh -gt 0) { $dm.dmFields = $dm.dmFields -bor 0x400000; $dm.dmDisplayFrequency = [int]$want.refresh }
    $flags = 1 -bor 0x10000000
    if ($want.primary) { $flags = $flags -bor 0x10 }
    $rc = [Disp]::ChangeDisplaySettingsEx($dd.DeviceName, [ref]$dm, [IntPtr]::Zero, $flags, [IntPtr]::Zero)
    $results += "$($dd.DeviceName): ChangeDisplaySettingsEx = $rc (0 = success)"
}
[void][Disp]::ChangeDisplaySettings([IntPtr]::Zero, 0)
$results -join "`n"
"#,
    );
    script = script.replace("__PAYLOAD__", &payload);
    script
}

/// Apply a backed-up monitor layout live, per display, via
/// ChangeDisplaySettingsEx (position, size, primary, orientation,
/// refresh rate). Displays in the backup that are not currently
/// connected are skipped, never forced. The primary display gets
/// CDS_SET_PRIMARY (0x10). A total failure leaves the layout
/// unchanged (the .reg files in the backup folder are the fallback).
fn apply_monitor_layout_vec(monitors: &[serde_json::Value]) -> Vec<String> {
    let mut log: Vec<String> = Vec::new();
    if monitors.is_empty() {
        log.push("Backup has no monitors — monitor layout skipped.".to_string());
        return log;
    }
    let script = build_apply_monitor_script(monitors);
    let tmp = std::env::temp_dir().join("UtilityCloset-MonitorRestore.ps1");
    match std::fs::write(&tmp, &script) {
        Ok(_) => match new_cmd("powershell")
            .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", &tmp.to_string_lossy()])
            .output()
        {
            Ok(out) => {
                let text = String::from_utf8_lossy(&out.stdout);
                for line in text.lines() {
                    if !line.trim().is_empty() {
                        log.push(format!("Monitor: {line}"));
                    }
                }
                if !out.status.success() {
                    let err = String::from_utf8_lossy(&out.stderr);
                    for line in err.lines() {
                        if !line.trim().is_empty() {
                            log.push(format!("Monitor restore error: {line}"));
                        }
                    }
                    log.push(
                        "Monitor layout may not have applied — the Display-*.reg files in the backup folder are the fallback (import + restart).".to_string(),
                    );
                }
            }
            Err(e) => log.push(format!("Failed to run monitor restore: {e}")),
        },
        Err(e) => log.push(format!("Failed to write monitor restore script: {e}")),
    }
    log
}

fn parse_monitors(input: &str) -> Vec<serde_json::Value> {
    let v: serde_json::Value = match serde_json::from_str(input) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };
    match &v {
        serde_json::Value::Array(_) => json_array(v),
        serde_json::Value::Object(_) => {
            json_array(v.get("monitors").cloned().unwrap_or(serde_json::Value::Null))
        }
        _ => Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// Backup & Restore — Documents\Utility Closet\UtilityCloset-Backup.json
//
// Export snapshots the LIVE system, not just what is typed into
// the app: currently mapped network drives (Get-SmbMapping),
// currently installed printers (Get-Printer), and the full display
// topology (monitor snapshot + video controllers). App rows
// that are not currently live are added too, so nothing typed
// into the app is lost. Import restores drives and printers
// immediately; monitors are applied live per display (see
// apply_monitor_layout_vec), with missing displays skipped.
// ---------------------------------------------------------------------------

fn backup_doc(
    drives: Vec<serde_json::Value>,
    printers: Vec<serde_json::Value>,
    monitors: Vec<serde_json::Value>,
    controllers: Vec<serde_json::Value>,
) -> serde_json::Value {
    serde_json::json!({
        "format": "UtilityClosetBackup",
        "version": 1,
        "app_version": APP_VERSION,
        "computer": computer_name(),
        "exported": timestamp(),
        "drives": drives,
        "printers": printers,
        "monitors": monitors,
        "video_controllers": controllers,
    })
}

fn export_backup_vec(app_drives: &[DriveRow], app_printer_paths: &[String]) -> (Vec<String>, String, usize, usize, usize) {
    let mut log: Vec<String> = Vec::new();
    let dir = backup_dir();
    if let Err(e) = std::fs::create_dir_all(&dir) {
        log.push(format!("Could not create backup folder {}: {e}", dir.display()));
        return (log, String::new(), 0, 0, 0);
    }
    // Live mapped drives.
    let mut drives: Vec<serde_json::Value> = Vec::new();
    match run_ps("Get-SmbMapping | Select-Object LocalPath,RemotePath,Status | ConvertTo-Json -Compress") {
        Ok(text) => {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
                for item in json_array(v) {
                    let letter = json_str(&item, "LocalPath").trim_end_matches(':').to_string();
                    let path = json_str(&item, "RemotePath");
                    if !letter.is_empty() && !path.is_empty() {
                        drives.push(serde_json::json!({
                            "letter": letter,
                            "path": path,
                            "source": "live",
                            "status": json_str(&item, "Status"),
                        }));
                    }
                }
            }
        }
        Err(e) => log.push(format!("Live drive snapshot failed ({e}) — app rows only.")),
    }
    // App network rows not already live.
    for row in app_drives {
        let path = row.path.trim();
        if path.is_empty() {
            continue;
        }
        if row.is_location() {
            if drives.iter().any(|d| json_str(d, "path").eq_ignore_ascii_case(path)) {
                continue;
            }
            drives.push(serde_json::json!({
                "kind": "location", "letter": "", "label": row.label, "path": path, "source": "app", "status": "",
            }));
        } else {
            let Some(letter) = normalized_letter(&row.label) else {
                continue;
            };
            if drives.iter().any(|d| json_str(d, "letter") == letter) {
                continue;
            }
            drives.push(serde_json::json!({
                "kind": "drive", "letter": letter, "label": letter, "path": path, "source": "app", "status": "",
            }));
        }
    }
    // Live network locations (Network Shortcuts) not already listed.
    for (name, target) in collect_network_locations() {
        if drives.iter().any(|d| json_str(d, "path").eq_ignore_ascii_case(&target)) {
            continue;
        }
        drives.push(serde_json::json!({
            "kind": "location", "letter": "", "label": name, "path": target, "source": "live", "status": "",
        }));
    }
    // Live installed printers.
    let mut printers: Vec<serde_json::Value> = Vec::new();
    match run_ps("Get-Printer | Select-Object Name,PortName,DriverName,Shared | ConvertTo-Json -Compress") {
        Ok(text) => {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
                for item in json_array(v) {
                    let name = json_str(&item, "Name");
                    if name.is_empty() {
                        continue;
                    }
                    printers.push(serde_json::json!({
                        "name": name,
                        "port": json_str(&item, "PortName"),
                        "driver": json_str(&item, "DriverName"),
                        "shared": json_bool(&item, "Shared"),
                        "source": "live",
                    }));
                }
            }
        }
        Err(e) => log.push(format!("Live printer snapshot failed ({e}) — app rows only.")),
    }
    // Queued printer rows not already live (by port).
    for raw in app_printer_paths {
        let path = raw.trim();
        if path.is_empty() || printers.iter().any(|p| json_str(p, "port") == path) {
            continue;
        }
        printers.push(serde_json::json!({
            "name": path, "port": path, "driver": "", "shared": false, "source": "app",
        }));
    }
    // Full display topology: monitors + video controllers.
    let mut monitors: Vec<serde_json::Value> = Vec::new();
    match snapshot_monitors() {
        Ok(m) => monitors = m,
        Err(e) => log.push(format!("Monitor snapshot failed: {e}")),
    }
    let mut controllers: Vec<serde_json::Value> = Vec::new();
    if let Ok(text) = run_ps(
        "Get-CimInstance Win32_VideoController | Select-Object Name,CurrentHorizontalResolution,CurrentVerticalResolution,CurrentRefreshRate,CurrentBitsPerPixel | ConvertTo-Json -Compress",
    ) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
            for item in json_array(v) {
                controllers.push(serde_json::json!({
                    "name": json_str(&item, "Name"),
                    "width": json_i64(&item, "CurrentHorizontalResolution"),
                    "height": json_i64(&item, "CurrentVerticalResolution"),
                    "refresh": json_i64(&item, "CurrentRefreshRate"),
                    "bits": json_i64(&item, "CurrentBitsPerPixel"),
                }));
            }
        }
    }
    // Display registry keys as a fallback: if the live monitor
    // apply ever fails, these .reg files restore the layout the
    // old way (import + restart). Best-effort, failures only logged
    // (in egui: not logged at all — the status is ignored).
    for (key, file) in [
        (
            r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Configuration",
            "Display-Configuration.reg",
        ),
        (
            r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Connectivity",
            "Display-Connectivity.reg",
        ),
        (
            r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\ScaleFactors",
            "Display-ScaleFactors.reg",
        ),
    ] {
        let target = dir.join(file);
        let _ = reg_export(key, &target);
    }
    let doc = backup_doc(drives, printers, monitors, controllers);
    let path = backup_file_path();
    let (dc, pc, mc) = (
        doc["drives"].as_array().map(|a| a.len()).unwrap_or(0),
        doc["printers"].as_array().map(|a| a.len()).unwrap_or(0),
        doc["monitors"].as_array().map(|a| a.len()).unwrap_or(0),
    );
    match std::fs::write(&path, serde_json::to_string_pretty(&doc).unwrap_or_default()) {
        Ok(_) => {
            log.push(format!(
                "Backup exported to {}: {dc} drive(s), {pc} printer(s), {mc} monitor(s).",
                path.display()
            ));
        }
        Err(e) => log.push(format!("Failed to write backup {}: {e}", path.display())),
    }
    (log, path.to_string_lossy().to_string(), dc, pc, mc)
}

fn import_backup_vec() -> (Vec<DriveRow>, Vec<String>, Vec<String>) {
    let mut log: Vec<String> = Vec::new();
    let path = backup_file_path();
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(_) => {
            log.push(format!("No backup found at {} — export one first.", path.display()));
            return (Vec::new(), Vec::new(), log);
        }
    };
    let doc: serde_json::Value = match serde_json::from_str(&text) {
        Ok(v) => v,
        Err(e) => {
            log.push(format!("Backup file is not readable JSON: {e}"));
            return (Vec::new(), Vec::new(), log);
        }
    };
    if json_str(&doc, "format") != "UtilityClosetBackup" {
        log.push("This file is not a Utility Closet backup — import cancelled.".to_string());
        return (Vec::new(), Vec::new(), log);
    }
    let backup_pc = json_str(&doc, "computer");
    let this_pc = computer_name();
    if !backup_pc.is_empty() && backup_pc != "unknown" && backup_pc != this_pc {
        log.push(format!(
            "Warning: this backup is from PC '{backup_pc}', but this PC is '{this_pc}' — drives, printers, and monitors may differ. Restoring anyway."
        ));
    }
    // Drives: replace app rows, save, then map (live restore).
    let mut drives: Vec<DriveRow> = Vec::new();
    let backup_drives = json_array(doc.get("drives").cloned().unwrap_or(serde_json::Value::Null));
    if !backup_drives.is_empty() {
        drives = backup_drives
            .iter()
            .filter_map(|d| {
                let p = json_str(d, "path");
                if p.is_empty() {
                    return None;
                }
                // kind defaults to drive for pre-1.0.12 backups.
                match json_str(d, "kind").as_str() {
                    "location" => {
                        let label = json_str(d, "label");
                        if label.is_empty() {
                            None
                        } else {
                            Some(DriveRow::location(label, p))
                        }
                    }
                    _ => {
                        let letter = json_str(d, "letter");
                        if letter.is_empty() {
                            None
                        } else {
                            Some(DriveRow::drive(letter, p))
                        }
                    }
                }
            })
            .take(MAX_DRIVES)
            .collect();
        let _ = save_config_vec(&drives);
        log.push(format!("Restoring {} drive(s) from backup ...", drives.len()));
        let (mapped_drives, mut map_log, _) = map_drives_vec(&drives);
        drives = mapped_drives;
        log.append(&mut map_log);
    } else {
        log.push("Backup has no drives — drive restore skipped.".to_string());
    }
    // Printers: only network (UNC) ports can be added by this
    // app's printer tool; local/IP printers are logged, not forced.
    let printers = json_array(doc.get("printers").cloned().unwrap_or(serde_json::Value::Null));
    let mut to_add: Vec<String> = Vec::new();
    for p in &printers {
        let port = json_str(p, "port");
        let target = if port.starts_with(r"\\") {
            port
        } else {
            let name = json_str(p, "name");
            if name.starts_with(r"\\") {
                name
            } else {
                String::new()
            }
        };
        if !target.is_empty() && !to_add.contains(&target) {
            to_add.push(target);
        }
    }
    let mut printer_rows: Vec<String> = Vec::new();
    if !to_add.is_empty() {
        printer_rows = to_add.iter().take(MAX_PRINTERS).cloned().collect();
        log.push(format!("Restoring {} network printer(s) from backup ...", to_add.len()));
        let (mut add_log, _, _) = add_printers_vec(&printer_rows);
        log.append(&mut add_log);
    } else {
        log.push("Backup has no network printers to add — printer restore skipped (local printers are not added by UNC path).".to_string());
    }
    // Monitors: live apply, missing displays skipped.
    let monitors = json_array(doc.get("monitors").cloned().unwrap_or(serde_json::Value::Null));
    let mut mlog = apply_monitor_layout_vec(&monitors);
    log.append(&mut mlog);
    log.push(format!("Import complete from {}.", path.display()));
    (drives, printer_rows, log)
}

/// Delete the app's backup files (main backup, standalone
/// monitor layout, and Display-*.reg fallbacks). Only those
/// known files are removed — the backup folder itself and
/// anything else in it are left alone. This does not change
/// any live drive, printer, or monitor setting.
fn delete_backups_vec() -> (Vec<String>, usize) {
    let dir = backup_dir();
    let mut deleted = 0usize;
    for name in [
        "UtilityCloset-Backup.json",
        "Monitor-Layout.json",
        "Display-Configuration.reg",
        "Display-Connectivity.reg",
        "Display-ScaleFactors.reg",
    ] {
        if std::fs::remove_file(dir.join(name)).is_ok() {
            deleted += 1;
        }
    }
    let log = if deleted > 0 {
        vec![format!("Deleted {deleted} backup file(s) from {}.", dir.display())]
    } else {
        vec!["No backup files found to delete.".to_string()]
    };
    (log, deleted)
}

// ---------------------------------------------------------------------------
// Repairs
// ---------------------------------------------------------------------------

fn restart_explorer_vec() -> Vec<String> {
    let mut log = Vec::new();
    match new_cmd("taskkill").args(["/IM", "explorer.exe", "/F"]).spawn() {
        Ok(mut child) => {
            log.push(format!(
                "spawn: taskkill explorer.exe pid={} mode={SPAWN_HIDDEN}",
                child.id()
            ));
            let _ = child.wait();
        }
        Err(e) => log.push(format!("ERROR: taskkill explorer spawn failed: {e}")),
    }
    std::thread::sleep(Duration::from_secs(2));
    match new_cmd("explorer.exe").spawn() {
        Ok(child) => log.push(format!(
            "spawn: explorer.exe pid={} mode={SPAWN_HIDDEN} (shell restart)",
            child.id()
        )),
        Err(e) => log.push(format!("ERROR: explorer.exe spawn failed: {e}")),
    }
    log
}

// ---------------------------------------------------------------------------
// Annoyance toggles: exact registry values from egui
// ---------------------------------------------------------------------------

fn apply_forced_shutdown(on: bool) -> bool {
    let (auto_end, kill_app, hung) = if on { ("1", "2000", "2000") } else { ("0", "20000", "5000") };
    let mut ok = true;
    for (name, value) in [
        ("AutoEndTasks", auto_end),
        ("WaitToKillAppTimeout", kill_app),
        ("HungAppTimeout", hung),
    ] {
        if !reg_add(DESKTOP_KEY, name, "REG_SZ", value) {
            ok = false;
        }
    }
    ok
}

fn apply_instant_close_frozen(on: bool) -> bool {
    let (auto_end, kill_app, hung, kill_svc) = if on {
        ("1", "1000", "1000", "1000")
    } else {
        ("0", "20000", "5000", "5000")
    };
    let mut ok = true;
    for (name, value) in [
        ("AutoEndTasks", auto_end),
        ("WaitToKillAppTimeout", kill_app),
        ("HungAppTimeout", hung),
    ] {
        if !reg_add(DESKTOP_KEY, name, "REG_SZ", value) {
            ok = false;
        }
    }
    if !reg_add(
        r"HKLM\SYSTEM\CurrentControlSet\Control",
        "WaitToKillServiceTimeout",
        "REG_SZ",
        kill_svc,
    ) {
        ok = false;
    }
    ok
}

fn apply_welcome_experience(on: bool) -> bool {
    let value = if on { "1" } else { "0" };
    let values = [
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement",
            "ScoobeSystemSettingEnabled",
        ),
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager",
            "SubscribedContent-310093Enabled",
        ),
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager",
            "SoftLandingEnabled",
        ),
    ];
    let mut ok = true;
    for (key, name) in values {
        if !reg_add(key, name, "REG_DWORD", value) {
            ok = false;
        }
    }
    ok
}

/// Per-app tray promotion: Windows 11 keeps an IsPromoted flag
/// per icon under NotifyIconSettings, and a demoted app stays in
/// the overflow even with EnableAutoTray=0. Set every entry.
///
/// The app runs elevated; if that elevation is a different admin
/// account, HKCU is that account's hive, not the interactive
/// user's, and promotion lands where Explorer never looks (the
/// Dec 26 field log: audit "0 of 0" while the overflow chevron
/// sat full). Resolve the hive that actually holds entries:
/// HKCU first, else the HKU\<SID> with the most entries.

/// Registry view for every tray operation. The app is a
/// 32-bit build (Program Files (x86)), so a plain `reg`
/// spawn is the 32-bit reg.exe and WOW64 can redirect its
/// writes to a different view than the 64-bit Explorer
/// reads — Dec 26 field log: Explorer stopped, every
/// IsPromoted add succeeded, readback still 71 of 99 with
/// the stuck entries' values absent. Force the 64-bit
/// view (/reg:64, supported since Windows 7) for tray
/// query, add, and delete alike so counts and writes
/// always address the same keys Explorer uses.
fn tray_reg_add_err(key: &str, name: &str, value: &str) -> Result<(), String> {
    reg_add_err(key, name, "REG_DWORD", value)
        .map_err(|e| format!("{e} (64-bit registry view)"))
}

fn tray_notify_base() -> String {
    // Windows 11 stores per-icon entries under Control Panel,
    // NOT Explorer — the Explorer path does not exist, which is
    // why enumeration returned zero in every hive (field log
    // Dec 26: watcher "no entries found" every 30 s, audit
    // zero entries, toggle verify failed).
    const SUFFIX: &str = r"\Control Panel\NotifyIconSettings";
    let hkcu = format!("HKCU{SUFFIX}");
    if !tray_entry_names(&hkcu).is_empty() {
        return hkcu;
    }
    if let Ok(text) = reg_query_text("HKU", None, false) {
        let mut best: Option<(usize, String)> = None;
        for line in text.lines() {
            let t = line.trim();
            // Real user SIDs only (skip _Classes and system hives).
            if let Some(sid) = t.strip_prefix(r"HKEY_USERS\") {
                if sid.starts_with("S-1-5-21-") && !sid.ends_with("_Classes") {
                    let base = format!(r"HKU\{sid}{SUFFIX}");
                    let n = tray_entry_names(&base).len();
                    if n > 0 && best.as_ref().map(|(b, _)| n > *b).unwrap_or(true) {
                        best = Some((n, base));
                    }
                }
            }
        }
        if let Some((_, base)) = best {
            return base;
        }
    }
    hkcu
}

/// Subkey names directly under NotifyIconSettings. Counting only
/// entries that already carry an IsPromoted value made the old
/// audit vacuous ("0 of 0 promoted" passed, watcher no-oped):
/// a fresh icon has no value at all, which Windows treats as
/// hidden in the overflow.
fn tray_entry_names(base: &str) -> Vec<String> {
    parse_tray_entry_names(&reg_query_text(base, None, false).unwrap_or_default())
}

fn parse_tray_entry_names(text: &str) -> Vec<String> {
    let mut names = Vec::new();
    for line in text.lines() {
        let t = line.trim();
        if t.starts_with("HKEY_") {
            if let Some((_, leaf)) = t.rsplit_once('\\') {
                if leaf != "NotifyIconSettings" {
                    names.push(leaf.to_string());
                }
            }
        }
    }
    names
}

/// Prior IsPromoted values recorded before first promotion, so
/// turning the toggle off restores what was there instead of
/// demoting everything. Absent value recorded as null.
fn tray_promotion_backup_path() -> PathBuf {
    update_state_path().with_file_name("tray-promotion-backup.json")
}

fn load_tray_backup() -> std::collections::BTreeMap<String, Option<u32>> {
    std::fs::read_to_string(tray_promotion_backup_path())
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default()
}

/// Outcome of a promotion apply: success is partial-tolerant —
/// every writable entry promoted counts, unwritable or
/// Explorer-reverted entries are named in the log instead of
/// failing the whole toggle. Strict all-promoted verdicts
/// still ride along in Audit (tray_checks).
struct TrayApply {
    ok: bool,
    log: Vec<String>,
    total: usize,
    promoted_after: usize,
    unpromoted: Vec<String>,
}

/// Pure verify decision. On: fail only when nothing was found
/// or nothing at all promoted. Entries that stay unpromoted
/// despite successful writes (field log Dec 26: 70 of 99
/// before, 71 of 99 after, 0 failed writes — Explorer holds
/// demoted state in memory and rewrites IsPromoted) are a
/// partial success with an honest report, not a toggle
/// failure. Off: fail only when restores were attempted and
/// all failed.
fn tray_apply_ok(on: bool, total: usize, promoted_after: usize, failed: usize, attempted: usize) -> bool {
    if on {
        total > 0 && promoted_after > 0
    } else {
        attempted == 0 || failed < attempted
    }
}

/// One NotifyIconSettings entry as read back from the registry.
#[derive(Clone, Debug, PartialEq)]
struct TrayEntry {
    name: String,
    promoted: Option<u32>,
    exe: Option<String>,
}

impl TrayEntry {
    fn is_promoted(&self) -> bool {
        self.promoted == Some(1)
    }
    fn describe(&self) -> String {
        format!(
            "{} (IsPromoted={}, ExecutablePath={})",
            self.name,
            self.promoted.map(|v| v.to_string()).unwrap_or_else(|| "absent".into()),
            self.exe.as_deref().unwrap_or("absent"),
        )
    }
}

/// Parse `reg query <base> /s` output into per-entry state.
/// Value lines are indented `Name    REG_TYPE    data`; the
/// data may contain spaces (ExecutablePath), so split on the
/// type token, not whitespace generally.
fn parse_tray_entries(text: &str) -> Vec<TrayEntry> {
    let mut entries: Vec<TrayEntry> = Vec::new();
    for line in text.lines() {
        let t = line.trim_end();
        if t.starts_with("HKEY_") {
            if let Some((_, leaf)) = t.rsplit_once('\\') {
                if leaf != "NotifyIconSettings" {
                    entries.push(TrayEntry { name: leaf.to_string(), promoted: None, exe: None });
                }
            }
            continue;
        }
        let Some(entry) = entries.last_mut() else { continue };
        // Value line: name, type, data — separated by runs of
        // spaces or tabs. Data may contain spaces (paths).
        let mut parts = t.trim().split_whitespace();
        let (Some(name), Some(typ)) = (parts.next(), parts.next()) else { continue };
        // Data is everything after the type token (paths have spaces).
        let data = t.trim()
            .split_once(typ)
            .map(|(_, rest)| rest.trim())
            .unwrap_or("");
        match (name, typ) {
            ("IsPromoted", "REG_DWORD") => {
                entry.promoted = u32::from_str_radix(
                    data.trim_start_matches("0x").trim_start_matches("0X"), 16,
                ).ok().or_else(|| data.parse().ok());
            }
            ("ExecutablePath", "REG_SZ") | ("ExecutablePath", "REG_EXPAND_SZ") => {
                if !data.is_empty() {
                    entry.exe = Some(data.to_string());
                }
            }
            _ => {}
        }
    }
    entries
}

/// Parse one entry's direct `reg query <key> /v IsPromoted`.
fn parse_is_promoted_value(text: &str) -> Option<u32> {
    for line in text.lines() {
        let mut parts = line.trim().split_whitespace();
        if parts.next() == Some("IsPromoted") && parts.next() == Some("REG_DWORD") {
            let data = parts.next()?;
            return u32::from_str_radix(
                data.trim_start_matches("0x").trim_start_matches("0X"), 16,
            ).ok().or_else(|| data.parse().ok());
        }
    }
    None
}

fn tray_entries(base: &str) -> Vec<TrayEntry> {
    let mut entries = parse_tray_entries(
        &reg_query_text(base, None, true).unwrap_or_default(),
    );
    // Field verdict Dec 26/27: direct per-entry query showed
    // IsPromoted=0x1 immediately after write while the bulk
    // /s readback reported the same entry absent (71 of 99
    // forever). Writes land; bulk readback cannot be trusted
    // for absent verdicts. Verify every parser-absent entry
    // with a direct query and merge — absent only counts
    // when both agree.
    // Bounded + fail-soft (Dec 27 crash hardening): at most 64
    // direct queries. Native API now (no reg.exe child), so a
    // query cannot hang a process spawn; failure leaves the
    // entry absent, never blocks or crashes the caller.
    let mut direct = 0usize;
    for entry in entries.iter_mut().filter(|e| e.promoted.is_none()) {
        if direct >= 64 { break; }
        direct += 1;
        let key = format!(r"{base}\{}", entry.name);
        if let Ok(text) = reg_query_text(&key, Some("IsPromoted"), false) {
            entry.promoted = parse_is_promoted_value(&text);
        }
    }
    entries
}

fn log_unpromoted(log: &mut Vec<String>, when: &str, entries: &[TrayEntry]) {
    let unpromoted: Vec<&TrayEntry> = entries.iter().filter(|e| !e.is_promoted()).collect();
    for e in unpromoted.iter().take(5) {
        log.push(format!("Tray promotion: unpromoted {when} — {}", e.describe()));
    }
    if unpromoted.len() > 5 {
        log.push(format!(
            "Tray promotion: …and {} more unpromoted {when}.",
            unpromoted.len() - 5
        ));
    }
}

/// How an apply runs. Toggle writes every entry (Dart
/// restarts Explorer once after, for immediate effect);
/// watcher writes only unpromoted entries, plainly — no
/// Explorer stop/escalation: the Dec 26 "Explorer reverts"
/// theory was disproven by probe (writes landed, bulk
/// readback parser reported them absent).
#[derive(Clone, Copy, PartialEq)]
enum TrayApplyMode {
    Toggle,
    Watcher,
}

fn apply_tray_promotion(on: bool, mode: TrayApplyMode) -> TrayApply {
    let base = tray_notify_base();
    let before = tray_entries(&base);
    let total = before.len();
    let promoted_before = before.iter().filter(|e| e.is_promoted()).count();
    let mut log = vec![format!(
        "Tray promotion: hive {base} (64-bit registry view, native API), {promoted_before} of {total} promoted before apply (on={on})."
    )];
    if before.is_empty() {
        log.push(format!(
            "Tray promotion: no entries under {base} — nothing to {}",
            if on { "promote" } else { "restore" }
        ));
        return TrayApply { ok: !on, log, total: 0, promoted_after: 0, unpromoted: Vec::new() };
    }
    if on {
        log_unpromoted(&mut log, "before apply", &before);
    }
    // Record prior values once per entry (watcher-added
    // entries get recorded on the tick that promotes them).
    let backup = if on {
        let mut backup = load_tray_backup();
        let mut changed = false;
        for e in &before {
            if !backup.contains_key(&e.name) {
                backup.insert(e.name.clone(), e.promoted);
                changed = true;
            }
        }
        if changed {
            if let Some(dir) = tray_promotion_backup_path().parent() {
                let _ = std::fs::create_dir_all(dir);
            }
            if let Ok(text) = serde_json::to_string(&backup) {
                let _ = atomic_write(&tray_promotion_backup_path(), &text);
            }
        }
        backup
    } else {
        load_tray_backup()
    };

    let mut failed: Vec<String> = Vec::new();
    let mut attempted = 0usize;
    for e in &before {
        let name = &e.name;
        if on {
            // Toggle writes every entry; the watcher only
            // touches unpromoted ones (less churn, and it runs
            // every 30 s).
            if mode == TrayApplyMode::Watcher && e.is_promoted() {
                continue;
            }
            attempted += 1;
            if let Err(err) = tray_reg_add_err(&format!(r"{base}\{name}"), "IsPromoted", "1") {
                failed.push(format!("{name}: {err}"));
            }
        } else {
            match backup.get(name) {
                Some(Some(v)) => {
                    attempted += 1;
                    if let Err(err) = tray_reg_add_err(
                        &format!(r"{base}\{name}"),
                        "IsPromoted",
                        &v.to_string(),
                    ) {
                        failed.push(format!("{name}: {err}"));
                    }
                }
                Some(None) => {
                    attempted += 1;
                    if !reg_delete_value(&format!(r"{base}\{name}"), "IsPromoted") {
                        failed.push(format!("{name}: registry delete IsPromoted failed (64-bit view)"));
                    }
                }
                // Never recorded (appeared while off): leave it.
                None => {}
            }
        }
    }
    let after = tray_entries(&base);
    log.push(format!(
        "Tray promotion: {} of {} promoted on readback, {} failed write(s).",
        after.iter().filter(|e| e.is_promoted()).count(),
        after.len(),
        failed.len(),
    ));
    for f in &failed {
        log.push(format!("Tray promotion: entry failed — {f}"));
    }
    if on {
        log_unpromoted(&mut log, "after apply", &after);
    }
    let total_after = after.len().max(total);
    let promoted_after = after.iter().filter(|e| e.is_promoted()).count();
    let unpromoted: Vec<String> = after
        .iter()
        .filter(|e| !e.is_promoted())
        .map(|e| e.name.clone())
        .collect();
    let ok = tray_apply_ok(on, total_after, promoted_after, failed.len(), attempted);
    disk_log(&format!(
        "tray promotion audit: on={on} mode={} total={total_after} promoted={promoted_after} attempted={attempted} failed={} ok={ok}",
        match mode { TrayApplyMode::Toggle => "toggle", TrayApplyMode::Watcher => "watcher" },
        failed.len()));
    TrayApply { ok, log, total: total_after, promoted_after, unpromoted }
}

/// Signature of the stuck (unpromoted) set, so the watcher
/// logs a stuck set once and stays silent while it is
/// unchanged (plain writes still retry every tick).
fn tray_stuck_signature(total: usize, unpromoted: &[String]) -> String {
    let mut names: Vec<&str> = unpromoted.iter().map(|s| s.as_str()).collect();
    names.sort_unstable();
    format!("{total}:{}", names.join(","))
}

fn watcher_explorer_reapply_due(signature: &str, last_signature: Option<&str>) -> bool {
    !signature.ends_with(':') && last_signature != Some(signature)
}

fn tray_promotion_counts() -> (usize, usize) {
    let base = tray_notify_base();
    let entries = tray_entries(&base);
    (entries.len(), entries.iter().filter(|e| e.is_promoted()).count())
}

fn tray_checks(on: bool, auto_tray_off: bool, total: usize, promoted: usize) -> Vec<(String, bool, String)> {
    vec![
        (
            "EnableAutoTray".to_string(),
            auto_tray_off == on,
            if on { "EnableAutoTray = 0 (no auto-hide)".to_string() }
            else { "EnableAutoTray restored (auto-hide allowed)".to_string() },
        ),
        (
            "Per-app promotion".to_string(),
            // On: every entry promoted, and zero entries found is
            // a failure (wrong hive / enumeration), never a pass.
            // Off: prior values restored, which may legitimately
            // include promoted icons, so no count verdict.
            if on { total > 0 && promoted == total } else { true },
            if on && total == 0 {
                "no NotifyIconSettings entries found — wrong user hive or enumeration failed".to_string()
            } else if on {
                format!("{promoted} of {total} tray icons promoted (IsPromoted)")
            } else {
                format!("{promoted} of {total} tray icons promoted (prior values restored)")
            },
        ),
    ]
}

fn verify_tray_json(on: bool) -> serde_json::Value {
    let (total, promoted) = tray_promotion_counts();
    let checks = tray_checks(on, is_show_all_tray_icons(), total, promoted);
    let all_ok = checks.iter().all(|(_, ok, _)| *ok);
    serde_json::json!({
        "ok": all_ok,
        "checks": checks.iter().map(|(name, ok, detail)| {
            serde_json::json!({ "name": name, "ok": ok, "detail": detail })
        }).collect::<Vec<_>>(),
    })
}

fn apply_show_all_tray_icons(on: bool) -> (bool, Vec<String>) {
    let (auto_tray, no_notify) = if on { ("0", "1") } else { ("1", "0") };
    let values = [
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer",
            "EnableAutoTray",
            auto_tray,
        ),
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer",
            "NoAutoTrayNotify",
            no_notify,
        ),
    ];
    let mut ok = true;
    let mut log = Vec::new();
    for (key, name, value) in values {
        if let Err(e) = reg_add_err(key, name, "REG_DWORD", value) {
            ok = false;
            log.push(format!("Tray icons: legacy value {name} failed — {e}"));
        }
    }
    let promo = apply_tray_promotion(on, TrayApplyMode::Toggle);
    log.extend(promo.log);
    (ok && promo.ok, log)
}

fn apply_copilot_enabled(on: bool) -> bool {
    let (policy, button) = if on { ("0", "1") } else { ("1", "0") };
    let values = [
        (
            r"HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot",
            "TurnOffWindowsCopilot",
            policy,
        ),
        (
            r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced",
            "ShowCopilotButton",
            button,
        ),
    ];
    let mut ok = true;
    for (key, name, value) in values {
        if !reg_add(key, name, "REG_DWORD", value) {
            ok = false;
        }
    }
    ok
}

fn apply_classic_context_menu(on: bool) -> bool {
    if on {
        reg_add_default(&format!("{CLASSIC_MENU_KEY}\\InprocServer32"), "")
    } else {
        // Already absent counts as off.
        !is_classic_context_menu() || reg_delete_key(CLASSIC_MENU_KEY)
    }
}

/// Hide the shortcut arrow overlay: Shell Icons value 29 points
/// at a blank icon. Deleting the value restores the arrow.
const SHELL_ICONS_KEY: &str = r"HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons";
const BLANK_ICON: &str = r"%windir%\System32\shell32.dll,-50";
fn is_hide_shortcut_arrows() -> bool {
    reg_sz(SHELL_ICONS_KEY, "29").map(|v| v.trim().eq_ignore_ascii_case(BLANK_ICON)).unwrap_or(false)
}
fn apply_hide_shortcut_arrows(on: bool) -> bool {
    if on {
        reg_add(SHELL_ICONS_KEY, "29", "REG_SZ", BLANK_ICON) && is_hide_shortcut_arrows()
    } else {
        let _ = reg_delete_value(SHELL_ICONS_KEY, "29");
        !is_hide_shortcut_arrows()
    }
}

// ---------------------------------------------------------------------------
// Copilot app install / uninstall (exact egui sequence)
// ---------------------------------------------------------------------------

/// Is any Copilot install still present — Store Appx package OR
/// a Programs and Features entry with DisplayName exactly
/// "Copilot"? (Microsoft 365 Copilot is a different entry and is
/// deliberately not counted here.)
fn copilot_still_present() -> bool {
    // All three Programs and Features locations, not just the
    // 64-bit HKLM one: v1.0.12 only checked HKLM main, so a
    // per-user (HKCU) or 32-bit (WOW6432Node) install made the
    // check say "gone" while the entry was still sitting there.
    match run_ps(
        "$keys = @('HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall', 'HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall', 'HKCU:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall'); \
         $reg = $false; foreach ($k in $keys) { if (Get-ChildItem $k -ErrorAction SilentlyContinue | Get-ItemProperty -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq 'Copilot' }) { $reg = $true } }; \
         $appx = Get-AppxPackage -Name 'Microsoft.Copilot*' -ErrorAction SilentlyContinue; \
         if ($appx -or $reg) { 'yes' } else { 'no' }",
    ) {
        Ok(t) => t.trim() == "yes",
        Err(_) => false,
    }
}

/// Uninstall the Copilot app, trying every install form in turn:
/// Store winget IDs, winget by name (catches Win32 installs),
/// the Programs and Features UninstallString for the exact
/// "Copilot" entry (MSI runs quiet; other uninstallers run as-is
/// so the user can confirm), then AppxPackage. After each attempt
/// it checks whether Copilot is actually gone before claiming
/// success — v1.0.11 claimed success from winget's exit code
/// while a desktop install (e.g. v156.x, 2 GB, in Programs and
/// Features) was still sitting there.
fn uninstall_copilot_app() -> String {
    // Close a running Copilot first: an uninstaller can fail
    // (or refuse) while its app is open. Best-effort, ignored.
    let _ = new_cmd("taskkill").args(["/IM", "Copilot.exe", "/F"]).status();
    // No early "not installed" exit: v1.0.12 returned that when
    // its presence check missed the install form, skipping every
    // attempt. Try everything, then check presence at the end.
    for id in ["Microsoft.Copilot_8wekyb3d8bbwe", "Microsoft.Copilot"] {
        if let Ok(s) = new_cmd("winget")
            .args(["uninstall", "--id", id, "--silent", "--accept-source-agreements"])
            .status()
        {
            if s.success() && !copilot_still_present() {
                return format!("Copilot app uninstalled via winget ({id}).");
            }
        }
    }
    for exact in [false, true] {
        let mut args: Vec<&str> = vec!["uninstall", "--name", "Copilot", "--silent", "--accept-source-agreements"];
        if exact {
            args.push("--exact");
        }
        if let Ok(s) = new_cmd("winget").args(&args).status() {
            if s.success() && !copilot_still_present() {
                return "Copilot app uninstalled via winget (by name).".into();
            }
        }
    }
    // Programs and Features UninstallString, exact DisplayName
    // only. This is NOT silent: Copilot's own uninstaller shows
    // an "Are you sure you want to uninstall Copilot?" dialog,
    // exactly as Programs and Features does — the user clicks
    // Yes, and -Wait holds until that dialog finishes. The old
    // code wrapped the whole string in cmd /c quotes, which
    // broke paths-with-arguments; now the executable and its
    // arguments are split properly (quoted path first, then
    // the rest as arguments).
    let ps = r#"
$keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
foreach ($k in $keys) {
    $e = Get-ChildItem $k -ErrorAction SilentlyContinue | Get-ItemProperty -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq 'Copilot' } | Select-Object -First 1
    if ($e -and $e.UninstallString) {
        $u = $e.UninstallString.Trim()
        if ($u -match 'msiexec') {
            $guid = [regex]::Match($u, '\{[0-9A-Fa-f\-]+\}').Value
            if ($guid) { Start-Process 'msiexec.exe' -ArgumentList "/X$guid /quiet /norestart" -Wait }
        } elseif ($u -match '^\s*"([^"]+)"\s*(.*)$') {
            Start-Process $Matches[1] -ArgumentList $Matches[2] -Wait -ErrorAction Continue
        } else {
            $parts = $u -split '\s+', 2
            if ($parts.Count -gt 1) { Start-Process $parts[0] -ArgumentList $parts[1] -Wait -ErrorAction Continue } else { Start-Process $parts[0] -Wait -ErrorAction Continue }
        }
        break
    }
}
"#;
    if new_cmd("powershell")
        .args(["-NoProfile", "-Command", ps])
        .status()
        .is_ok()
        && !copilot_still_present()
    {
        return "Copilot app uninstalled via its Programs and Features uninstaller.".into();
    }
    match new_cmd("powershell")
        .args([
            "-NoProfile",
            "-Command",
            "Get-AppxPackage -Name 'Microsoft.Copilot*' | Remove-AppxPackage -ErrorAction Continue",
        ])
        .status()
    {
        Ok(_) if !copilot_still_present() => "Copilot app uninstalled (AppxPackage).".into(),
        _ => "Copilot app uninstall did not confirm — it is still present. If its uninstall dialog appeared, answer Yes; otherwise uninstall it in Programs and Features (select Copilot > Uninstall), which shows the same dialog.".into(),
    }
}

/// Reinstall the Copilot app via winget. Needs internet and can
/// take a few minutes; the caller warns about that in the UI.
/// Returns a human-readable outcome for the log.
fn install_copilot_app() -> String {
    for id in ["Microsoft.Copilot_8wekyb3d8bbwe", "Microsoft.Copilot"] {
        if let Ok(s) = new_cmd("winget")
            .args([
                "install",
                "--id",
                id,
                "--silent",
                "--accept-source-agreements",
                "--accept-package-agreements",
            ])
            .status()
        {
            if s.success() && copilot_still_present() {
                return format!("Copilot app reinstalled via winget ({id}) and verified present.");
            }
        }
    }
    if let Ok(s) = new_cmd("winget")
        .args([
            "install",
            "--name",
            "Copilot",
            "--silent",
            "--accept-source-agreements",
            "--accept-package-agreements",
        ])
        .status()
    {
        if s.success() && copilot_still_present() {
            return "Copilot app reinstalled via winget (by name) and verified present.".into();
        }
    }
    "Copilot app reinstall via winget did not confirm — install it from the Microsoft Store (search 'Microsoft Copilot') if it is still missing.".into()
}

/// Remove the pinned Copilot app icon from the taskbar, best-effort.
/// The policy + button values above do not touch the pinned app
/// icon — that pin lives as a shortcut in the per-user pinned-taskbar
/// folder, and Explorer rebuilds the taskbar pins from that folder
/// on restart. Deleting the Copilot link (matched by name, so no
/// other pin is touched) removes the pin. Returns true if a link
/// was removed. This deliberately does NOT touch the Taskband
/// registry blob: that binary format is undocumented, and a bad edit
/// there can wipe every pinned icon at once. If no link is found
/// (some builds keep pins only in Taskband), the caller tells the
/// user to unpin manually with right-click -> Unpin from taskbar.
fn unpin_copilot_from_taskbar() -> bool {
    let appdata = match std::env::var("APPDATA") {
        Ok(v) => v,
        Err(_) => return false,
    };
    let dir = std::path::Path::new(&appdata)
        .join(r"Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar");
    let entries = match std::fs::read_dir(&dir) {
        Ok(e) => e,
        Err(_) => return false,
    };
    let mut removed = false;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_lowercase();
        if name.contains("copilot") && name.ends_with(".lnk") {
            if std::fs::remove_file(entry.path()).is_ok() {
                removed = true;
            }
        }
    }
    removed
}


/// Launch Copilot once after a reinstall. Field observation:
/// the taskbar icon often does not appear until the app has run
/// once, so restore launches it, waits a few seconds, and
/// reports whether its process is actually running.
fn launch_copilot() -> bool {
    let spawned = match new_cmd("explorer")
        .arg(r"shell:AppsFolder\Microsoft.Copilot_8wekyb3d8bbwe!App")
        .spawn()
    {
        Ok(_child) => true,
        Err(_) => false,
    };
    if !spawned {
        return false;
    }
    std::thread::sleep(std::time::Duration::from_secs(3));
    match new_cmd("tasklist")
        .args(["/FI", "IMAGENAME eq Copilot.exe", "/NH"])
        .output()
    {
        Ok(o) => String::from_utf8_lossy(&o.stdout)
            .to_lowercase()
            .contains("copilot.exe"),
        Err(_) => false,
    }
}

/// Is a Copilot shortcut sitting in the pinned-taskbar folder?
fn copilot_pin_present() -> bool {
    let appdata = match std::env::var("APPDATA") {
        Ok(v) => v,
        Err(_) => return false,
    };
    let dir = std::path::Path::new(&appdata)
        .join(r"Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar");
    match std::fs::read_dir(&dir) {
        Ok(entries) => entries.flatten().any(|e| {
            let name = e.file_name().to_string_lossy().to_lowercase();
            name.contains("copilot") && name.ends_with(".lnk")
        }),
        Err(_) => false,
    }
}

/// Post-action verification for the Copilot toggle: check the
/// policy, the app, and the taskbar pin against the state the
/// user asked for. Pure so it can be unit-tested; the caller
/// feeds it freshly read values.
fn copilot_checks(on: bool, policy_enabled: bool, app_present: bool, pin_present: bool) -> Vec<(String, bool, String)> {
    vec![
        (
            "Policy".to_string(),
            policy_enabled == on,
            if on {
                "TurnOffWindowsCopilot cleared (Copilot allowed)".to_string()
            } else {
                "TurnOffWindowsCopilot set (Copilot off)".to_string()
            },
        ),
        (
            "App".to_string(),
            app_present == on,
            if on {
                "Copilot app present".to_string()
            } else {
                "Copilot app absent".to_string()
            },
        ),
        (
            "Taskbar pin".to_string(),
            pin_present == on,
            if on {
                "Copilot pin in the pinned-taskbar folder".to_string()
            } else {
                "No Copilot pin in the pinned-taskbar folder".to_string()
            },
        ),
    ]
}

fn verify_copilot_json(on: bool) -> serde_json::Value {
    let checks = copilot_checks(
        on,
        is_copilot_enabled(),
        copilot_still_present(),
        copilot_pin_present(),
    );
    let all_ok = checks.iter().all(|(_, ok, _)| *ok);
    serde_json::json!({
        "ok": all_ok,
        "checks": checks.iter().map(|(name, ok, detail)| {
            serde_json::json!({ "name": name, "ok": ok, "detail": detail })
        }).collect::<Vec<_>>(),
    })
}

/// Best-effort re-pin after turning Copilot back on. Windows has
/// no supported pin API, so this drops a Copilot shortcut into
/// the pinned-taskbar folder (copied from the Start Menu if one
/// exists, else an AppsFolder shortcut) and lets the Explorer
/// restart that follows pick it up. Returns "already", "created",
/// or "failed" — the UI wording says to pin from Start if the
/// icon does not come back, because this is not guaranteed.
fn repin_copilot_to_taskbar() -> &'static str {
    let appdata = match std::env::var("APPDATA") {
        Ok(v) => v,
        Err(_) => return "failed",
    };
    let dir = std::path::Path::new(&appdata)
        .join(r"Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar");
    if std::fs::create_dir_all(&dir).is_err() {
        return "failed";
    }
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_lowercase();
            if name.contains("copilot") && name.ends_with(".lnk") {
                return "already";
            }
        }
    }
    // Prefer a real Start Menu shortcut if the install made one.
    let mut roots = vec![std::path::Path::new(&appdata).join(r"Microsoft\Windows\Start Menu\Programs")];
    if let Ok(pd) = std::env::var("ProgramData") {
        roots.push(std::path::Path::new(&pd).join(r"Microsoft\Windows\Start Menu\Programs"));
    }
    for root in &roots {
        if let Ok(entries) = std::fs::read_dir(root) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name.to_lowercase().contains("copilot") && name.to_lowercase().ends_with(".lnk") {
                    if std::fs::copy(entry.path(), dir.join("Copilot.lnk")).is_ok() {
                        return "created";
                    }
                }
            }
        }
    }
    // Fallback: shortcut into the AppsFolder entry for the app.
    let dest = dir.join("Copilot.lnk");
    let script = format!(
        "$s = (New-Object -ComObject WScript.Shell).CreateShortcut('{}'); $s.TargetPath = 'explorer.exe'; $s.Arguments = 'shell:AppsFolder\\Microsoft.Copilot_8wekyb3d8bbwe!App'; $s.Save()",
        dest.to_string_lossy().replace('\'', "")
    );
    match run_ps(&script) {
        Ok(_) if dest.exists() => "created",
        _ => "failed",
    }
}


// ---------------------------------------------------------------------------
// Audit: is everything still in effect?
//
// Toggle state shown in the UI is read back from the registry, so if a
// Windows update quietly resets a value, the toggle simply shows the
// new state and nobody notices the drift. To catch that, every toggle
// flip also records the intended state in UtilityCloset.ini
// (Intended* keys, preserved across drive-config saves). Audit
// compares intended vs the full set of registry/system values each
// toggle is supposed to hold, not just its read switch.
// ---------------------------------------------------------------------------


// ---------------------------------------------------------------------------
// Resident tray mode: tray icon (right-click Open/Quit, click opens),
// close-minimizes-to-tray, start-with-Windows, tray promotion watcher.
// Native Win32 via raw FFI so no extra crates/plugins are needed.
// ---------------------------------------------------------------------------
static TRAY_ACTIVE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static CLOSE_TO_TRAY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static TRAY_EVENT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0); // 1=open 2=quit
static MAIN_HWND: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static ORIG_WNDPROC: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static SUBCLASS_OK: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static TRAY_HWND: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// X reaches the window as WM_SYSCOMMAND/SC_CLOSE first; only
/// DefWindowProc turns that into WM_CLOSE. Intercept both: if
/// anything downstream handles SC_CLOSE itself, WM_CLOSE may
/// never be sent and close-to-tray silently quits instead
/// (reported on v1.2.4: tray active, toggle on, X still quit).
fn should_hide_on_close(msg: u32, wparam: usize, close_to_tray: bool, tray_active: bool) -> bool {
    if !close_to_tray || !tray_active {
        return false;
    }
    msg == 0x0010 // WM_CLOSE
        || (msg == 0x0112 && (wparam & 0xFFF0) == 0xF060) // WM_SYSCOMMAND / SC_CLOSE
}

const RUN_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";

/// Single instance: only one Utility Closet may run. A second
/// launch focuses the running window instead of opening another
/// copy (each copy also made its own tray icon, so two launches
/// meant two taskbar/tray icons). A second `--tray` launch
/// (Start with Windows while already running) exits quietly
/// without popping the window up.
#[derive(Debug, PartialEq)]
enum SingleInstance {
    First,
    FocusExisting,
    ExitQuietly,
}
fn single_instance_decision(already_running: bool, tray_launch: bool) -> SingleInstance {
    if !already_running {
        SingleInstance::First
    } else if tray_launch {
        SingleInstance::ExitQuietly
    } else {
        SingleInstance::FocusExisting
    }
}

fn current_exe_path() -> String {
    std::env::current_exe().map(|p| p.to_string_lossy().to_string()).unwrap_or_default()
}
fn start_command() -> String { format!("\"{}\" --tray", current_exe_path()) }
/// Autostart is a Startup-folder shortcut, never the Run key
/// (Dec 28 Defender hardening, same as Launching Reality):
/// unsigned exe + Run persistence + registry child processes
/// is the shape quarantined as a Trojan. The legacy Run value
/// is deleted through the registry API on every apply.
fn startup_shortcut_path() -> Option<PathBuf> {
    std::env::var_os("APPDATA").map(|a| PathBuf::from(a).join(
        r"Microsoft\Windows\Start Menu\Programs\Startup\Utility Closet.lnk"))
}
fn is_start_with_windows() -> bool {
    startup_shortcut_path().map(|p| p.exists()).unwrap_or(false)
}
#[cfg(windows)]
fn write_startup_shortcut() -> bool {
    use windows::core::{HSTRING, Interface};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize,
        CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, IPersistFile,
    };
    use windows::Win32::UI::Shell::{IShellLinkW, ShellLink};
    let Some(lnk) = startup_shortcut_path() else { return false };
    if let Some(parent) = lnk.parent() { let _ = std::fs::create_dir_all(parent); }
    let exe = current_exe_path();
    unsafe {
        let hr = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let result = (|| -> windows::core::Result<()> {
            let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
            link.SetPath(&HSTRING::from(exe.as_str()))?;
            link.SetArguments(&HSTRING::from("--tray"))?;
            if let Some(dir) = PathBuf::from(&exe).parent() {
                let _ = link.SetWorkingDirectory(&HSTRING::from(dir.to_string_lossy().as_ref()));
            }
            let persist: IPersistFile = link.cast()?;
            persist.Save(&HSTRING::from(lnk.to_string_lossy().as_ref()), true)
        })();
        if hr.is_ok() { CoUninitialize(); }
        match result {
            Ok(()) => true,
            Err(e) => { disk_log(&format!("autostart: Startup shortcut write failed: {e}")); false }
        }
    }
}
#[cfg(not(windows))]
fn write_startup_shortcut() -> bool { false }
fn apply_start_with_windows(on: bool) -> bool {
    // Migrate the legacy Run value away either way (API only).
    let _ = reg_delete_value(RUN_KEY, "UtilityCloset");
    let ok = if on {
        write_startup_shortcut() && is_start_with_windows()
    } else {
        if let Some(lnk) = startup_shortcut_path() { let _ = std::fs::remove_file(lnk); }
        !is_start_with_windows()
    };
    disk_log(&format!(
        "autostart: apply on={on} ok={ok} shortcut={} legacy_run_removed=true",
        is_start_with_windows()));
    ok
}
fn apply_close_to_tray(on: bool) -> bool {
    CLOSE_TO_TRAY.store(on, std::sync::atomic::Ordering::SeqCst);
    // Turning it on must leave the close intercept actually
    // installed, not just flip a flag nobody checks.
    if on {
        tray_win::ensure_subclass();
    }
    true
}
fn watcher_log_due(now_ms: i64, last_ms: i64) -> bool {
    last_ms == 0 || now_ms - last_ms >= 10 * 60 * 1000
}

/// Watcher tick: re-promote any tray icon registered since last tick.
fn watch_tray_json() -> serde_json::Value {
    // Lazy: never do tray readback in the first 90 s after
    // launch, so startup/opening can never be taken down by it.
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    if START.get_or_init(std::time::Instant::now).elapsed() < Duration::from_secs(90) {
        return serde_json::json!({"ok": true, "promoted_now": 0, "log": []});
    }
    if !is_show_all_tray_icons() {
        return serde_json::json!({"ok": true, "promoted_now": 0, "log": []});
    }
    let (total, promoted) = tray_promotion_counts();
    if promoted >= total && total > 0 {
        return serde_json::json!({"ok": true, "promoted_now": 0, "total": total, "promoted": promoted, "log": []});
    }
    if total == 0 {
        // Throttle: this ticked every 30 s in the Dec 26 field
        // log. Once per 10 minutes is plenty for a stuck state.
        static LAST_NO_ENTRIES_LOG_MS: std::sync::atomic::AtomicI64 =
            std::sync::atomic::AtomicI64::new(0);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let last = LAST_NO_ENTRIES_LOG_MS.load(std::sync::atomic::Ordering::SeqCst);
        let log = if watcher_log_due(now, last) {
            LAST_NO_ENTRIES_LOG_MS.store(now, std::sync::atomic::Ordering::SeqCst);
            vec![format!(
                "Tray watcher: no NotifyIconSettings entries found under {} — cannot enforce show-all (repeats at most every 10 min).",
                tray_notify_base()
            )]
        } else {
            Vec::new()
        };
        return serde_json::json!({"ok": false, "promoted_now": 0, "total": 0, "promoted": 0,
            "log": log});
    }
    disk_log(&format!(
        "watcher tick: total={total} promoted={promoted} exe_exists={}",
        std::path::Path::new(&current_exe_path()).exists()));
    if !std::path::Path::new(&current_exe_path()).exists() {
        write_diagnostic_bundle("watcher-exe-missing",
            "exe missing at watcher tick", false);
    }
    let applied = apply_tray_promotion(true, TrayApplyMode::Watcher);
    let mut log = Vec::new();
    let total2 = applied.total;
    let promoted2 = applied.promoted_after;
    let ok = applied.ok;
    if applied.unpromoted.is_empty() {
        log.extend(applied.log);
        log.push(format!(
            "Tray watcher: promoted {} newly-registered tray icon(s) ({promoted2} of {total2} now shown).",
            promoted2.saturating_sub(promoted)
        ));
    } else {
        // Plain writes only — never restart Explorer from the
        // watcher. Log once per distinct stuck set.
        static LAST_STUCK: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);
        let signature = tray_stuck_signature(applied.total, &applied.unpromoted);
        let due = {
            let last = LAST_STUCK.lock().unwrap_or_else(|e| e.into_inner());
            watcher_explorer_reapply_due(&signature, last.as_deref())
        };
        if due {
            *LAST_STUCK.lock().unwrap_or_else(|e| e.into_inner()) = Some(signature);
            log.extend(applied.log);
            log.push(format!(
                "Tray watcher: {} of {} icon(s) stayed unpromoted after plain writes; will retry silently and log again only if the stuck set changes.",
                applied.unpromoted.len(), applied.total
            ));
        }
    }
    serde_json::json!({
        "ok": ok, "promoted_now": promoted2.saturating_sub(promoted),
        "total": total2, "promoted": promoted2,
        "log": log,
    })
}

#[cfg(windows)]
mod tray_win {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::sync::atomic::Ordering;
    type Hwnd = *mut core::ffi::c_void;
    #[repr(C)]
    struct WndClassW { style: u32, wnd_proc: Option<unsafe extern "system" fn(Hwnd,u32,usize,isize)->isize>, cls_extra: i32, wnd_extra: i32, instance: Hwnd, icon: Hwnd, cursor: Hwnd, background: Hwnd, menu_name: *const u16, class_name: *const u16 }
    #[repr(C)]
    struct Msg { hwnd: Hwnd, message: u32, wparam: usize, lparam: isize, time: u32, x: i32, y: i32 }
    #[repr(C)]
    struct NotifyIconDataW { cb_size: u32, hwnd: Hwnd, id: u32, flags: u32, callback: u32, icon: Hwnd, tip: [u16;128], state: u32, state_mask: u32, info: [u16;256], timeout_or_version: u32, info_title: [u16;64], info_flags: u32, guid: [u8;16], balloon_icon: Hwnd }
    #[repr(C)]
    struct Point { x: i32, y: i32 }
    #[link(name="user32")]
    extern "system" {
        fn RegisterClassW(c: *const WndClassW) -> u16;
        fn CreateWindowExW(ex:u32, cls:*const u16, name:*const u16, style:u32, x:i32,y:i32,w:i32,h:i32, parent:Hwnd, menu:Hwnd, inst:Hwnd, param:*mut core::ffi::c_void) -> Hwnd;
        fn DefWindowProcW(h:Hwnd,m:u32,w:usize,l:isize)->isize;
        fn GetMessageW(m:*mut Msg,h:Hwnd,min:u32,max:u32)->i32;
        fn TranslateMessage(m:*const Msg)->i32;
        fn DispatchMessageW(m:*const Msg)->isize;
        fn ShowWindow(h:Hwnd,cmd:i32)->i32;
        fn SetForegroundWindow(h:Hwnd)->i32;
        fn FindWindowW(cls:*const u16,name:*const u16)->Hwnd;
        fn EnumWindows(cb:unsafe extern "system" fn(Hwnd,isize)->i32,param:isize)->i32;
        fn GetWindowThreadProcessId(h:Hwnd,pid:*mut u32)->u32;
        fn GetClassNameW(h:Hwnd,buf:*mut u16,max:i32)->i32;
        fn GetWindowTextW(h:Hwnd,buf:*mut u16,max:i32)->i32;
        fn GetWindowLongPtrW(h:Hwnd,idx:i32)->isize;
        fn SetWindowLongPtrW(h:Hwnd,idx:i32,val:isize)->isize;
        fn CallWindowProcW(prev:isize,h:Hwnd,m:u32,w:usize,l:isize)->isize;
        fn CreatePopupMenu()->Hwnd;
        fn AppendMenuW(menu:Hwnd,flags:u32,id:usize,item:*const u16)->i32;
        fn TrackPopupMenu(menu:Hwnd,flags:u32,x:i32,y:i32,res:i32,h:Hwnd,rect:*const core::ffi::c_void)->i32;
        fn DestroyMenu(menu:Hwnd)->i32;
        fn GetCursorPos(p:*mut Point)->i32;
        fn PostMessageW(h:Hwnd,m:u32,w:usize,l:isize)->i32;
        fn IsWindowVisible(h:Hwnd)->i32;
        fn GetForegroundWindow()->Hwnd;
        fn GetWindowRect(h:Hwnd,r:*mut Rect)->i32;
        fn MonitorFromWindow(h:Hwnd,flags:u32)->Hwnd;
        fn GetMonitorInfoW(mon:Hwnd,info:*mut MonitorInfo)->i32;
    }
    #[repr(C)]
    struct Rect { left:i32, top:i32, right:i32, bottom:i32 }
    #[repr(C)]
    struct MonitorInfo { cb_size:u32, monitor:Rect, work:Rect, flags:u32 }
    #[link(name="shell32")]
    extern "system" {
        fn Shell_NotifyIconW(msg:u32,data:*mut NotifyIconDataW)->i32;
        fn ExtractIconExW(file:*const u16,index:i32,large:*mut Hwnd,small:*mut Hwnd,count:u32)->u32;
    }
    #[link(name="kernel32")]
    extern "system" {
        fn GetModuleHandleW(name:*const u16)->Hwnd;
        fn CreateMutexW(attrs:*const core::ffi::c_void,initial:i32,name:*const u16)->Hwnd;
        fn GetLastError()->u32;
        fn SetLastError(code:u32);
        fn GetCurrentProcessId()->u32;
    }
    fn wide(s:&str)->Vec<u16>{ OsStr::new(s).encode_wide().chain([0]).collect() }
    const WM_TRAY:u32=0x8000+1;
    unsafe extern "system" fn subclass_proc(h:Hwnd,m:u32,w:usize,l:isize)->isize{
        // Close-path instrumentation (Dec 28 2026: exe vanished
        // twice after pressing X): log every close decision
        // with exe presence so the next reproduction is captured
        // in the disk log, whatever removes it afterwards.
        if m==0x0010 || (m==0x0112 && (w & 0xFFF0)==0xF060) {
            let hide=should_hide_on_close(m,w,CLOSE_TO_TRAY.load(Ordering::SeqCst),TRAY_ACTIVE.load(Ordering::SeqCst));
            disk_log(&format!(
                "close: msg={m:#x} decision={} close_to_tray={} tray_active={} exe_exists={} pid={}",
                if hide {"hide-to-tray"} else {"pass-through-quit"},
                CLOSE_TO_TRAY.load(Ordering::SeqCst),
                TRAY_ACTIVE.load(Ordering::SeqCst),
                std::path::Path::new(&current_exe_path()).exists(),
                std::process::id()));
            if !std::path::Path::new(&current_exe_path()).exists() {
                write_diagnostic_bundle("close-exe-missing",
                    "exe already missing when X was pressed", false);
            }
            if hide { ShowWindow(h,0); return 0; }
        }
        let orig=ORIG_WNDPROC.load(Ordering::SeqCst) as isize;
        // Never call a null proc: the old code installed the
        // subclass before storing the original, so a message
        // dispatched in between called address 0 and crashed
        // the app on opening.
        if orig==0 || orig==subclass_proc as usize as isize{
            return DefWindowProcW(h,m,w,l);
        }
        CallWindowProcW(orig,h,m,w,l)
    }
    unsafe fn window_text(h:Hwnd,class:bool)->String{
        let mut buf=[0u16;256];
        let n=if class{GetClassNameW(h,buf.as_mut_ptr(),256)}else{GetWindowTextW(h,buf.as_mut_ptr(),256)};
        if n<=0{String::new()}else{String::from_utf16_lossy(&buf[..n as usize])}
    }
    unsafe extern "system" fn find_main_cb(h:Hwnd,param:isize)->i32{
        let mut pid:u32=0;
        GetWindowThreadProcessId(h,&mut pid);
        if pid!=GetCurrentProcessId(){return 1;}
        // The Flutter runner's top-level window class. Matching
        // by class + own process cannot land on another app's
        // window or a stray same-titled window, which a plain
        // FindWindowW(title) search could.
        if window_text(h,true)=="FLUTTER_RUNNER_WIN32_WINDOW"{
            *(param as *mut usize)=h as usize;
            return 0;
        }
        1
    }
    /// Install (or re-install) the close intercept on the real
    /// main window and verify it stuck. Called at tray start,
    /// when the toggle turns on, and on every tray poll, so a
    /// subclass that never landed — or was replaced — heals
    /// within a second instead of X quitting forever.
    pub fn ensure_subclass()->bool{
        unsafe{
            let mut found:usize=0;
            EnumWindows(find_main_cb,&mut found as *mut usize as isize);
            if found==0{
                // Fallback: title search (older/other runner).
                let h=FindWindowW(std::ptr::null(),wide("Utility Closet").as_ptr());
                if !h.is_null(){found=h as usize;}
            }
            if found==0{
                SUBCLASS_OK.store(false,Ordering::SeqCst);
                return false;
            }
            let h=found as Hwnd;
            MAIN_HWND.store(found,Ordering::SeqCst);
            let mine=subclass_proc as usize as isize;
            let current=GetWindowLongPtrW(h,-4);
            if current==mine{
                SUBCLASS_OK.store(true,Ordering::SeqCst);
                return true;
            }
            // Chain to whatever proc is current now, then install.
            ORIG_WNDPROC.store(current as usize,Ordering::SeqCst);
            SetLastError(0);
            let prev=SetWindowLongPtrW(h,-4,mine);
            let ok=GetWindowLongPtrW(h,-4)==mine;
            if ok && prev!=0 && prev!=mine{
                ORIG_WNDPROC.store(prev as usize,Ordering::SeqCst);
            }
            SUBCLASS_OK.store(ok,Ordering::SeqCst);
            ok
        }
    }
    unsafe fn show_main(){
        let h=MAIN_HWND.load(Ordering::SeqCst) as Hwnd;
        if !h.is_null(){ ShowWindow(h,9); SetForegroundWindow(h); }
        TRAY_EVENT.store(1,Ordering::SeqCst);
    }
    unsafe extern "system" fn tray_proc(h:Hwnd,m:u32,w:usize,l:isize)->isize{
        if m==WM_TRAY{
            let ev=(l as u32)&0xffff;
            if ev==0x0205 { // WM_RBUTTONUP
                let menu=CreatePopupMenu();
                AppendMenuW(menu,0,1,wide("Open Utility Closet").as_ptr());
                AppendMenuW(menu,0x800,0,std::ptr::null());
                AppendMenuW(menu,0,2,wide("Quit").as_ptr());
                let mut pt=Point{x:0,y:0}; GetCursorPos(&mut pt);
                SetForegroundWindow(h);
                let cmd=TrackPopupMenu(menu,0x0100|0x0002,pt.x,pt.y,0,h,std::ptr::null());
                DestroyMenu(menu);
                disk_log(&format!("tray menu: cmd={cmd} exe_exists={}", std::path::Path::new(&current_exe_path()).exists())); if cmd==1{ show_main(); } else if cmd==2{ TRAY_EVENT.store(2,Ordering::SeqCst); }
                PostMessageW(h,0,0,0);
            } else if ev==0x0202 || ev==0x0203 { // LBUTTONUP / DBLCLK
                show_main();
            }
            return 0;
        }
        DefWindowProcW(h,m,w,l)
    }
    pub fn start(close_to_tray:bool, hide:bool)->bool{
        CLOSE_TO_TRAY.store(close_to_tray,Ordering::SeqCst);
        // Install + verify the close intercept synchronously so
        // "tray active" in the log means X really is intercepted,
        // not merely that a thread was spawned.
        let mut subclassed=false;
        for _ in 0..25{
            if ensure_subclass(){subclassed=true;break;}
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        if hide{ hide_main(); }
        if TRAY_ACTIVE.swap(true,Ordering::SeqCst){
            return subclassed;
        }
        std::thread::spawn(move||unsafe{
            let cls=wide("UtilityClosetTray");
            let wc=WndClassW{style:0,wnd_proc:Some(tray_proc),cls_extra:0,wnd_extra:0,instance:GetModuleHandleW(std::ptr::null()),icon:std::ptr::null_mut(),cursor:std::ptr::null_mut(),background:std::ptr::null_mut(),menu_name:std::ptr::null(),class_name:cls.as_ptr()};
            RegisterClassW(&wc);
            let hwnd=CreateWindowExW(0,cls.as_ptr(),wide("Utility Closet Tray").as_ptr(),0,0,0,0,0,(-3isize) as Hwnd,std::ptr::null_mut(),GetModuleHandleW(std::ptr::null()),std::ptr::null_mut());
            if hwnd.is_null(){ TRAY_ACTIVE.store(false,Ordering::SeqCst); return; }
            TRAY_HWND.store(hwnd as usize,Ordering::SeqCst);
            let mut icon:Hwnd=std::ptr::null_mut();
            ExtractIconExW(wide(&current_exe_path()).as_ptr(),0,std::ptr::null_mut(),&mut icon,1);
            let mut data:NotifyIconDataW=std::mem::zeroed();
            data.cb_size=std::mem::size_of::<NotifyIconDataW>() as u32;
            data.hwnd=hwnd; data.id=1; data.flags=0x1|0x2|0x4; data.callback=WM_TRAY; data.icon=icon;
            for (i,c) in wide("Utility Closet").iter().take(127).enumerate(){ data.tip[i]=*c; }
            Shell_NotifyIconW(0,&mut data);
            let mut msg:Msg=std::mem::zeroed();
            while GetMessageW(&mut msg,std::ptr::null_mut(),0,0)>0{
                TranslateMessage(&msg); DispatchMessageW(&msg);
            }
            Shell_NotifyIconW(2,&mut data);
        });
        subclassed
    }
    pub fn hide_main(){ unsafe{ let h=MAIN_HWND.load(Ordering::SeqCst) as Hwnd; if !h.is_null(){ShowWindow(h,0);} } }
    /// Is the main window actually visible (not hidden to tray)?
    /// The updater relaunches with --tray only when it was hidden,
    /// so an update never pops a tray-resident copy into view.
    pub fn window_visible()->bool{
        let h=MAIN_HWND.load(Ordering::SeqCst) as Hwnd;
        if h.is_null(){ return true; }
        unsafe{ IsWindowVisible(h)!=0 }
    }
    /// Is another app fullscreen in the foreground (game/video)?
    /// Automatic restart defers while it is, so an update never
    /// steals focus mid-session. Desktop/taskbar/own window and
    /// ordinary maximized windows do not count: the foreground
    /// rect must cover its whole monitor.
    pub fn foreground_fullscreen()->bool{
        unsafe{
            let fg=GetForegroundWindow();
            if fg.is_null() || fg as usize==MAIN_HWND.load(Ordering::SeqCst){ return false; }
            let cls=window_text(fg,true);
            if cls=="Progman" || cls=="WorkerW" || cls=="Shell_TrayWnd" { return false; }
            let mut r=Rect{left:0,top:0,right:0,bottom:0};
            if GetWindowRect(fg,&mut r)==0{ return false; }
            let mon=MonitorFromWindow(fg,2); // MONITOR_DEFAULTTONEAREST
            if mon.is_null(){ return false; }
            let mut info=MonitorInfo{cb_size:std::mem::size_of::<MonitorInfo>() as u32,
                monitor:Rect{left:0,top:0,right:0,bottom:0},
                work:Rect{left:0,top:0,right:0,bottom:0},flags:0};
            if GetMonitorInfoW(mon,&mut info)==0{ return false; }
            let m=&info.monitor;
            r.left<=m.left && r.top<=m.top && r.right>=m.right && r.bottom>=m.bottom
        }
    }
    /// Claim the single-instance mutex. Returns true when this
    /// process is the one instance and should start normally.
    /// The mutex handle is deliberately never closed: it is held
    /// for the life of the process and released by Windows on
    /// exit (including the updater's exit-and-relaunch).
    pub fn claim_single_instance(tray_launch:bool)->bool{
        const ERROR_ALREADY_EXISTS:u32=183;
        unsafe{
            let handle=CreateMutexW(std::ptr::null(),0,wide(r"Local\UtilityClosetSingleInstance").as_ptr());
            // Fail open: if the mutex cannot be created for some
            // other reason, starting normally beats not starting.
            let already=!handle.is_null() && GetLastError()==ERROR_ALREADY_EXISTS;
            match single_instance_decision(already,tray_launch){
                SingleInstance::First=>true,
                SingleInstance::ExitQuietly=>false,
                SingleInstance::FocusExisting=>{
                    // The running copy may still be starting (its
                    // window not created yet) — wait briefly for it.
                    for _ in 0..15{
                        let h=FindWindowW(std::ptr::null(),wide("Utility Closet").as_ptr());
                        if !h.is_null(){
                            ShowWindow(h,9); // SW_RESTORE: unhide from tray / unminimize
                            SetForegroundWindow(h);
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(200));
                    }
                    false
                }
            }
        }
    }
}
#[cfg(not(windows))]
mod tray_win {
    pub fn start(_c:bool,_h:bool)->bool{false}
    pub fn ensure_subclass()->bool{false}
    pub fn hide_main(){}
    pub fn window_visible()->bool{true}
    pub fn foreground_fullscreen()->bool{false}
    pub fn claim_single_instance(_tray:bool)->bool{true}
}

// The Print Screen snipping toggle was removed in v1.2.6: its
// IntendedPrintScreenSnipping ini key is ignored here and drops
// out on the next config save, and the Windows
// PrintScreenKeyForSnippingEnabled registry value is left
// exactly as it was (change it in Windows Settings if wanted).
const INTENDED_KEYS: [(&str, &str); 9] = [
    ("forced_shutdown", "IntendedForcedShutdown"),
    ("instant_close_frozen", "IntendedInstantCloseFrozen"),
    ("welcome_experience_on", "IntendedWelcomeExperience"),
    ("show_all_tray_icons", "IntendedShowAllTrayIcons"),
    ("copilot_enabled", "IntendedCopilotEnabled"),
    ("classic_context_menu", "IntendedClassicContextMenu"),
    ("start_with_windows", "IntendedStartWithWindows"),
    ("close_to_tray", "IntendedCloseToTray"),
    ("hide_shortcut_arrows", "IntendedHideShortcutArrows"),
];

fn parse_intended_text(text: &str) -> std::collections::HashMap<String, bool> {
    let mut out = std::collections::HashMap::new();
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('=') {
            if let Some((id, _)) = INTENDED_KEYS.iter().find(|(_, key)| *key == k.trim()) {
                out.insert(id.to_string(), v.trim() == "1");
            }
        }
    }
    out
}

fn intended_states() -> std::collections::HashMap<String, bool> {
    parse_intended_text(&std::fs::read_to_string(config_path()).unwrap_or_default())
}

/// Record intended states, preserving the drive config in the ini.
fn record_intended(updates: &[(&str, bool)]) {
    let drives = load_config_vec();
    let mut intended = intended_states();
    for (id, on) in updates {
        intended.insert(id.to_string(), *on);
    }
    let mut text = serialize_config(&drives);
    for (id, key) in INTENDED_KEYS {
        if let Some(on) = intended.get(id) {
            text.push_str(&format!("{key}={}\n", if *on { 1 } else { 0 }));
        }
    }
    let _ = atomic_write(&config_path(), &text);
}

fn reg_dword(key: &str, name: &str) -> Option<u32> {
    let v = reg_value_last(key, name)?;
    u32::from_str_radix(v.trim_start_matches("0x"), 16).ok().or_else(|| v.parse().ok())
}

fn reg_sz(key: &str, name: &str) -> Option<String> {
    parse_reg_sz(&reg_query(key, name).ok()?, name)
}

/// Full string value from `reg query` output. Values can contain
/// spaces (e.g. the Start-with-Windows command
/// `"C:\Program Files\...\utility_closet_flutter.exe" --tray`), so
/// taking the last whitespace token returns just `--tray` and the
/// read-back check in apply_start_with_windows never matched —
/// the Run entry was written but the toggle reported failure.
fn parse_reg_sz(text: &str, name: &str) -> Option<String> {
    let line = text.lines().find(|l| l.contains(name))?;
    for ty in ["REG_EXPAND_SZ", "REG_SZ"] {
        if let Some(idx) = line.find(ty) {
            let v = line[idx + ty.len()..].trim();
            if !v.is_empty() {
                return Some(v.to_string());
            }
        }
    }
    None
}

type AuditCheck = (String, bool, String);

fn check(name: &str, ok: bool, detail: String) -> AuditCheck {
    (name.to_string(), ok, detail)
}

/// WaitToKillServiceTimeout audit: lower is stronger (services are
/// killed sooner), so a value below the expected one is not drift —
/// e.g. 1000 left over from Instantly-close being on previously must
/// not flag WEAKER when the toggle is now off (expected 5000).
/// Missing means the Windows default, 5000.
fn svc_timeout_ok(actual: Option<&str>, instant: bool) -> bool {
    let expected: u32 = if instant { 1000 } else { 5000 };
    let ms = match actual {
        None => 5000,
        Some(v) => match v.trim().parse::<u32>() {
            Ok(ms) => ms,
            Err(_) => return false,
        },
    };
    ms > 0 && ms <= expected
}

/// Pure audit verdict for one toggle from its detailed checks.
fn audit_item(id: &str, name: &str, intended: bool, actual: bool, checks: Vec<AuditCheck>) -> serde_json::Value {
    let ok = checks.iter().all(|(_, c, _)| *c);
    // Aggression level: the first check is each toggle's primary
    // switch. If that still matches but a secondary check fails,
    // the setting was applied by an older, weaker version (tray
    // global switch without per-app promotion, Copilot policy
    // without uninstalling the app, and so on) rather than reset.
    let primary_ok = checks.first().map(|(_, c, _)| *c).unwrap_or(false);
    let status = if ok {
        "pass"
    } else if primary_ok && intended == actual {
        "weaker"
    } else {
        "drift"
    };
    serde_json::json!({
        "id": id, "name": name, "intended": intended, "actual": actual, "ok": ok, "status": status,
        "checks": checks.iter().map(|(n, c, d)| serde_json::json!({"name": n, "ok": c, "detail": d})).collect::<Vec<_>>(),
    })
}

fn audit_annoyances_json(fallback: &serde_json::Value) -> serde_json::Value {
    // Intended = recorded flips; anything never recorded seeds from
    // the state the UI is showing (first audit baselines, later
    // audits catch drift from there).
    let recorded = intended_states();
    let want = |id: &str, default: bool| -> bool {
        recorded.get(id).copied()
            .or_else(|| fallback.get(id).and_then(|v| v.as_bool()))
            .unwrap_or(default)
    };
    let forced = want("forced_shutdown", false);
    let instant = want("instant_close_frozen", false);
    let welcome = want("welcome_experience_on", true);
    let tray = want("show_all_tray_icons", false);
    let copilot = want("copilot_enabled", true);
    let classic = want("classic_context_menu", false);
    let start_win = want("start_with_windows", true);
    let close_tray = want("close_to_tray", true);
    let hide_arrows = want("hide_shortcut_arrows", false);
    record_intended(&[
        ("forced_shutdown", forced), ("instant_close_frozen", instant),
        ("welcome_experience_on", welcome), ("show_all_tray_icons", tray),
        ("copilot_enabled", copilot), ("classic_context_menu", classic),
        ("start_with_windows", start_win), ("close_to_tray", close_tray),
        ("hide_shortcut_arrows", hide_arrows),
    ]);

    // Forced + instant share the Desktop timeouts; expected values
    // depend on the pair, exactly as the apply functions write them.
    let (exp_auto, exp_kill, exp_hung) = if instant {
        ("1", "1000", "1000")
    } else if forced {
        ("1", "2000", "2000")
    } else {
        ("0", "20000", "5000")
    };
    let desktop_check = |name: &str, expected: &str| -> AuditCheck {
        let actual = reg_sz(DESKTOP_KEY, name);
        check(name, actual.as_deref() == Some(expected),
            format!("{name} = {} (expected {expected})", actual.as_deref().unwrap_or("missing")))
    };
    let forced_item = audit_item("forced_shutdown", "Force shutdown / restart", forced, is_forced_shutdown(), vec![
        desktop_check("AutoEndTasks", exp_auto),
        desktop_check("WaitToKillAppTimeout", exp_kill),
        desktop_check("HungAppTimeout", exp_hung),
    ]);
    let svc = reg_sz(r"HKLM\SYSTEM\CurrentControlSet\Control", "WaitToKillServiceTimeout");
    let exp_svc = if instant { "1000" } else { "5000" };
    let instant_item = audit_item("instant_close_frozen", "Instantly close frozen apps", instant, is_instant_close_frozen(), vec![
        desktop_check("HungAppTimeout", exp_hung),
        check("WaitToKillServiceTimeout", svc_timeout_ok(svc.as_deref(), instant),
            format!("WaitToKillServiceTimeout = {} (expected {exp_svc} or lower — lower kills services sooner)", svc.as_deref().unwrap_or("missing (Windows default 5000)"))),
    ]);

    let welcome_values = [
        (r"HKCU\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement", "ScoobeSystemSettingEnabled"),
        (r"HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager", "SubscribedContent-310093Enabled"),
        (r"HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager", "SoftLandingEnabled"),
    ];
    let welcome_item = audit_item("welcome_experience_on", "Windows welcome experience", welcome, is_welcome_experience_on(),
        welcome_values.iter().map(|(key, name)| {
            let v = reg_dword(key, name);
            // Missing counts as the Windows default (on).
            let ok = if welcome { v != Some(0) } else { v == Some(0) };
            check(name, ok, format!("{name} = {} (expected {})",
                v.map(|x| x.to_string()).unwrap_or_else(|| "missing".into()),
                if welcome { "1 or missing" } else { "0" }))
        }).collect());

    let (total, promoted) = tray_promotion_counts();
    let mut tray_checks_list = tray_checks(tray, is_show_all_tray_icons(), total, promoted);
    let no_notify = reg_dword(r"HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer", "NoAutoTrayNotify");
    tray_checks_list.push(check("NoAutoTrayNotify",
        if tray { no_notify == Some(1) } else { no_notify != Some(1) },
        format!("NoAutoTrayNotify = {} (expected {})",
            no_notify.map(|x| x.to_string()).unwrap_or_else(|| "missing".into()),
            if tray { "1" } else { "0 or missing" })));
    let tray_item = audit_item("show_all_tray_icons", "Always show all tray icons", tray, is_show_all_tray_icons(), tray_checks_list);

    let mut copilot_checks_list = copilot_checks(copilot, is_copilot_enabled(), copilot_still_present(), copilot_pin_present());
    let button = reg_dword(r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced", "ShowCopilotButton");
    copilot_checks_list.push(check("ShowCopilotButton",
        if copilot { button != Some(0) } else { button == Some(0) },
        format!("ShowCopilotButton = {} (expected {})",
            button.map(|x| x.to_string()).unwrap_or_else(|| "missing".into()),
            if copilot { "1 or missing" } else { "0" })));
    let copilot_item = audit_item("copilot_enabled", "Microsoft Copilot", copilot, is_copilot_enabled(), copilot_checks_list);

    let classic_item = audit_item("classic_context_menu", "Classic context menu", classic, is_classic_context_menu(), vec![
        check("InprocServer32", is_classic_context_menu() == classic,
            if classic { "Classic-menu key present with empty default".into() }
            else { "Classic-menu key absent (Windows 11 menu)".into() }),
    ]);

    let legacy_run = reg_sz(RUN_KEY, "UtilityCloset");
    let start_item = audit_item("start_with_windows", "Start with Windows (minimized to tray)", start_win, is_start_with_windows(), vec![
        check("Startup shortcut", is_start_with_windows() == start_win,
            format!("Startup shortcut {} (expected {}); legacy Run value {}",
                if is_start_with_windows() { "present" } else { "missing" },
                if start_win { "present" } else { "missing" },
                legacy_run.as_deref().unwrap_or("absent"))),
        check("Tray icon", !start_win || TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst),
            if TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst) { "Tray icon active".into() } else { "Tray icon not active this session".into() }),
    ]);
    let close_item = audit_item("close_to_tray", "Close minimizes to tray", close_tray,
        CLOSE_TO_TRAY.load(std::sync::atomic::Ordering::SeqCst), vec![
        check("Close behaviour", CLOSE_TO_TRAY.load(std::sync::atomic::Ordering::SeqCst) == close_tray,
            if close_tray { "X hides to tray; Quit from tray icon".into() } else { "X quits normally".into() }),
        check("Tray icon", !close_tray || TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst),
            if TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst) { "Tray icon active".into() } else { "Tray icon not active this session".into() }),
        check("Close intercept", !close_tray || SUBCLASS_OK.load(std::sync::atomic::Ordering::SeqCst),
            if SUBCLASS_OK.load(std::sync::atomic::Ordering::SeqCst) { "Close intercept installed on the main window".into() } else { "Close intercept NOT installed — X will quit".into() }),
    ]);
    let arrows_item = audit_item("hide_shortcut_arrows", "Hide shortcut arrows", hide_arrows, is_hide_shortcut_arrows(), vec![
        check("Shell Icons 29", is_hide_shortcut_arrows() == hide_arrows,
            format!("Shell Icons\\29 = {} (expected {})", reg_sz(SHELL_ICONS_KEY, "29").unwrap_or_else(|| "missing".into()), if hide_arrows { BLANK_ICON } else { "missing" })),
    ]);
    let items = vec![forced_item, instant_item, welcome_item, tray_item, copilot_item, classic_item, start_item, close_item, arrows_item];
    let drifted: Vec<String> = items.iter()
        .filter(|i| i["ok"].as_bool() != Some(true))
        .filter_map(|i| i["id"].as_str().map(|s| s.to_string()))
        .collect();
    serde_json::json!({ "ok": drifted.is_empty(), "items": items, "drifted": drifted })
}

// ---------------------------------------------------------------------------
// Reset to Windows defaults (egui's Reset button, minus the inline
// Explorer restart — that is reported via explorer_restart_needed
// and left to the Flutter UI, which restarts at most once).
// ---------------------------------------------------------------------------

fn reset_defaults_vec() -> (Vec<String>, serde_json::Value, bool) {
    let mut log: Vec<String> = Vec::new();
    let before = get_states_value();
    let tray_before = before["show_all_tray_icons"].as_bool().unwrap_or(false);
    let copilot_before = before["copilot_enabled"].as_bool().unwrap_or(true);
    let classic_before = before["classic_context_menu"].as_bool().unwrap_or(false);
    log.push(
        "Resetting Windows Annoyances to Windows defaults (not your preferred settings): forced shutdown OFF, instant close OFF, welcome experience ON, show all tray icons OFF, Microsoft Copilot ON, classic context menu OFF, shortcut arrows shown.".to_string(),
    );
    if apply_forced_shutdown(false) {
        // Forced OFF resets HungAppTimeout to 5000, so instant close
        // is off after that (re-read, as the toggle handlers do).
        log.push("Forced shutdown reset to OFF (Windows default).".to_string());
    } else {
        log.push("Failed to reset forced shutdown — that toggle was left unchanged.".to_string());
    }
    if apply_welcome_experience(true) {
        log.push("Welcome experience reset to ON (Windows default: the post-update setup screen is allowed again).".to_string());
    } else {
        log.push("Failed to reset the welcome experience — that toggle was left unchanged.".to_string());
    }
    if apply_show_all_tray_icons(false).0 {
        log.push("Show all tray icons reset to OFF (Windows default: inactive icons hide again).".to_string());
    } else {
        log.push("Failed to reset the tray-icons setting — that toggle was left unchanged.".to_string());
    }
    // Copilot was the one toggle Reset skipped in older versions:
    // Windows' default is Copilot ON, so Reset now clears the
    // policy, shows the taskbar button again, and reinstalls the
    // app (winget, can take a few minutes) — same as flipping
    // the toggle on.
    if apply_copilot_enabled(true) {
        log.push("Microsoft Copilot reset to ON (Windows default: policy cleared, taskbar button back).".to_string());
        log.push(install_copilot_app());
        log.push(match repin_copilot_to_taskbar() {
            "already" => "Copilot taskbar pin was already there.".to_string(),
            "created" => "Copilot taskbar pin recreated (best-effort — if the icon does not come back after Explorer restarts, pin it from Start).".to_string(),
            _ => "Could not recreate the Copilot taskbar pin — pin it from Start if you want it back.".to_string(),
        });
    } else {
        log.push("Failed to reset Microsoft Copilot — that toggle was left unchanged.".to_string());
    }
    if apply_classic_context_menu(false) {
        log.push("Classic context menu reset to OFF (Windows 11 default menu back).".to_string());
    } else {
        log.push("Failed to reset the classic context menu — that toggle was left unchanged.".to_string());
    }
    let _ = apply_start_with_windows(false);
    apply_close_to_tray(false);
    if apply_hide_shortcut_arrows(false) {
        log.push("Shortcut arrows restored (Windows default).".to_string());
    }
    record_intended(&[
        ("forced_shutdown", false), ("instant_close_frozen", false),
        ("welcome_experience_on", true), ("show_all_tray_icons", false),
        ("copilot_enabled", true), ("classic_context_menu", false),
        ("start_with_windows", false), ("close_to_tray", false),
        ("hide_shortcut_arrows", false),
    ]);
    let states = get_states_value();
    let explorer_restart_needed = tray_before != states["show_all_tray_icons"].as_bool().unwrap_or(false)
        || copilot_before != states["copilot_enabled"].as_bool().unwrap_or(true)
        || classic_before != states["classic_context_menu"].as_bool().unwrap_or(false);
    (log, states, explorer_restart_needed)
}

// ---------------------------------------------------------------------------
// Auto-update (Homestead-style): on every opening the UI asks
// uc_check_update, which compares the latest GitHub release with the
// running version AND with the fingerprint (name|size|updated_at|digest)
// of the asset this install came from. Same version + a different
// fingerprint = a patched build was re-uploaded under the same version
// number, and it is offered too. No dismissal blocks an automatic update; only the
// post-update changelog note is dismissible.
// Failed-install guard (FileNamerAI pattern): proof never rests on
// version.txt changing — a same-version reinstall of the same asset
// carries a byte-identical stamp, and requiring it to change rolled
// good installs back and counted false failures (failure count 2,
// Dec 30). The helper renames the exe and stamp aside before the
// installer runs and proves the payload by hash/size/build stamp;
// it records landed/failed explicitly, and only a reported failure
// counts. An installer that exits 0 without proving the new build
// landed rolls back to the backup instead of relaunching the
// unproven build; a build that fails to land twice pauses automatic
// retry for at most 24 hours, per fingerprint (manual Check /
// Reinstall still installs it, a re-uploaded build is never blocked,
// expiry or a proven install clears it), so a deterministic failure
// cannot retry every ~10 minutes, but no build is quarantined
// forever; and a
// landed build must prove its first launch (startup completes) or the
// next start rolls back to the kept backup and blocks that build.
// Downloading lives in Dart (progress UI); verification (exact name,
// size, MZ header, SHA-256 against GitHub's digest) and the silent
// install + relaunch helper live here.
// ---------------------------------------------------------------------------

pub fn parse_ver(s: &str) -> (u64, u64, u64) {
    let mut it = s
        .trim()
        .trim_start_matches('v')
        .split('.')
        .map(|p| p.chars().take_while(|c| c.is_ascii_digit()).collect::<String>())
        .map(|p| p.parse::<u64>().unwrap_or(0));
    (
        it.next().unwrap_or(0),
        it.next().unwrap_or(0),
        it.next().unwrap_or(0),
    )
}

/// The installer asset name for a version — exact match, same strictness
/// as Homestead's select_update_asset.
fn expected_asset_name(version: &str) -> String {
    format!("UtilityCloset-Setup-v{version}.exe")
}

fn asset_fingerprint(name: &str, size: u64, updated_at: &str, digest: &str) -> String {
    format!("{name}|{size}|{updated_at}|{digest}")
}

/// Version embedded in a fingerprint's asset name, if it parses as one
/// of ours (UtilityCloset-Setup-vX.Y.Z.exe|...).
fn fingerprint_version(fingerprint: &str) -> Option<String> {
    let name = fingerprint.split('|').next()?;
    let v = name.strip_prefix("UtilityCloset-Setup-v")?.strip_suffix(".exe")?;
    if v.is_empty() { None } else { Some(v.to_string()) }
}

#[derive(Serialize, Deserialize, Clone, Default)]
struct UpdateState {
    #[serde(default)]
    installed_fingerprint: String,
    /// Legacy (pre-1.2.6 banner dismissal). Kept so old state files
    /// still parse; it no longer blocks automatic updates.
    #[serde(default)]
    dismissed_fingerprint: String,
    /// Update recorded just before the installer runs. Promoted to
    /// installed_fingerprint only once the new build is proven to
    /// be the one running (see reconcile_update_state).
    #[serde(default)]
    pending_fingerprint: String,
    #[serde(default)]
    pending_version: String,
    #[serde(default)]
    pending_notes: String,
    /// version.txt marker of the build being replaced, so a
    /// same-version patch install can be proven (marker changed)
    /// and a cancelled manual install cannot fake it.
    #[serde(default)]
    pending_old_marker: String,
    /// Starts of the landed build that never reached first-launch
    /// proof. Counted once per process at reconcile time; a second
    /// start with no proof means the first crashed, so the kept
    /// backup is restored instead of running the bad build again.
    #[serde(default)]
    pending_attempts: u32,
    /// True once the landed build proved its first launch. The
    /// pending record then only carries the changelog note.
    #[serde(default)]
    pending_proven: bool,
    /// Rollback backup folder the helper keeps until first-launch
    /// proof (%APPDATA%\UtilityCloset\rollback).
    #[serde(default)]
    pending_backup_path: String,
    /// Build that failed to land / crashed on first launch, and how
    /// many times. At two failures automatic retry pauses until
    /// failed_blocked_until (at most 24 h); a manual Check /
    /// Reinstall still installs it, and a proven install of it
    /// clears the block.
    #[serde(default)]
    failed_fingerprint: String,
    #[serde(default)]
    failed_count: u32,
    /// Epoch seconds when the failed-install block for
    /// failed_fingerprint expires. Set when the block is
    /// created, at most FAILED_BLOCK_SECS (24 h) out — the
    /// block is per-fingerprint and never permanent: after
    /// expiry the build is offered automatically again, a
    /// re-uploaded build (new fingerprint) is never blocked,
    /// and a proven install clears it. 0 = no expiry recorded
    /// (legacy state written before expiry existed; the first
    /// update check stamps a bounded expiry — see
    /// expire_failed_block).
    #[serde(default)]
    failed_blocked_until: i64,
    /// version.txt marker of the build running when the failure
    /// was recorded. If a later start runs a different marker at
    /// or past the failed version, another build landed in the
    /// meantime (Launching Reality, by hand) and the pause is
    /// stale. Empty in state written before this existed; the
    /// marker-time proof below covers that.
    #[serde(default)]
    failed_marker: String,
    #[serde(default)]
    changelog_dismissed_fingerprint: String,
    #[serde(default)]
    last_result: String,
}

fn update_state_path() -> PathBuf {
    if let Some(appdata) = std::env::var_os("APPDATA") {
        PathBuf::from(appdata).join("UtilityCloset").join("update-state.json")
    } else if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home).join(".config").join("UtilityCloset").join("update-state.json")
    } else {
        std::env::temp_dir().join("UtilityCloset-update-state.json")
    }
}

fn load_update_state_from(path: &std::path::Path) -> UpdateState {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_default()
}

fn save_update_state_to(path: &std::path::Path, state: &UpdateState) -> bool {
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    serde_json::to_string(state)
        .map(|t| atomic_write(path, &t).is_ok())
        .unwrap_or(false)
}

/// True when the recorded installed fingerprint cannot describe the
/// running build (never recorded, or recorded for another version —
/// e.g. the update was installed by hand), so the current release
/// asset becomes the new baseline instead of a phantom "patch".
fn needs_baseline(current: &str, latest: &str, installed_fingerprint: &str) -> bool {
    parse_ver(current) == parse_ver(latest)
        && fingerprint_version(installed_fingerprint)
            .map(|v| parse_ver(&v) != parse_ver(current))
            .unwrap_or(true)
}

/// How long a failed-install block lasts at most: 24 hours
/// from when the second failure (or first-launch crash) is
/// recorded. After that the same build is offered automatically
/// again — a transient cause (locked file, AV scan, reboot
/// pending) must not quarantine a build forever.
const FAILED_BLOCK_SECS: i64 = 24 * 60 * 60;

fn now_epoch() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Free bytes available to this user on the volume holding
/// [path] (GetDiskFreeSpaceExW; the app is Windows-only).
/// None when unknown — the preflight is warn-only and logs
/// unknown rather than guessing.
#[cfg(windows)]
fn free_disk_bytes(path: &std::path::Path) -> Option<u64> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn GetDiskFreeSpaceExW(
            directory: *const u16,
            free_available: *mut u64,
            total: *mut u64,
            total_free: *mut u64,
        ) -> i32;
    }
    let wide: Vec<u16> = path.as_os_str().encode_wide()
        .chain(std::iter::once(0)).collect();
    let mut available: u64 = 0;
    let ok = unsafe {
        GetDiskFreeSpaceExW(wide.as_ptr(), &mut available,
            std::ptr::null_mut(), std::ptr::null_mut())
    };
    if ok != 0 { Some(available) } else { None }
}

#[cfg(not(windows))]
fn free_disk_bytes(_path: &std::path::Path) -> Option<u64> { None }

/// Epoch seconds from an HTTP Date header (GitHub's answer:
/// "Wed, 30 Dec 2026 18:30:32 GMT"), for clock-skew checks.
fn parse_http_date_epoch(header: &str) -> Option<i64> {
    chrono::NaiveDateTime::parse_from_str(
        header.trim(), "%a, %d %b %Y %H:%M:%S GMT")
        .ok().map(|t| t.and_utc().timestamp())
}

/// Warn-only pre-update probe: free disk on the temp volume
/// (installer download) and install volume (install +
/// rollback backup), and local clock skew vs GitHub's Date
/// header. Raw values only; Dart formats the warning line
/// and the install proceeds regardless.
fn update_preflight_value(github_date_epoch: Option<i64>) -> serde_json::Value {
    let install_dir = std::env::current_exe().ok()
        .and_then(|exe| exe.parent().map(|d| d.to_path_buf()));
    serde_json::json!({
        "temp_free_bytes": free_disk_bytes(&std::env::temp_dir()),
        "install_free_bytes": install_dir.as_deref().and_then(free_disk_bytes),
        "github_date_epoch": github_date_epoch,
        "clock_skew_s": github_date_epoch.map(|epoch| now_epoch() - epoch),
    })
}

/// Clear the failed-install block entirely (proven install,
/// hand-installed baseline, or expiry).
fn clear_failed_block(state: &mut UpdateState) {
    state.failed_fingerprint.clear();
    state.failed_count = 0;
    state.failed_blocked_until = 0;
    state.failed_marker.clear();
}

/// What the install helper reported, from its outcome marker
/// (update-outcome.txt beside update-state.json). Only a
/// reported failure counts toward the auto-block: no outcome
/// (helper never ran, manual install never completed, proof
/// inconclusive) counts nothing and the update is offered
/// again instead of marching toward quarantine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum UpdateOutcome { Landed, Failed, Unknown }

fn parse_update_outcome(text: &str) -> UpdateOutcome {
    let t = text.trim();
    if t == "landed" || t.starts_with("landed ") {
        UpdateOutcome::Landed
    } else if t == "failed" || t.starts_with("failed ") {
        UpdateOutcome::Failed
    } else {
        UpdateOutcome::Unknown
    }
}

fn update_outcome_path() -> PathBuf {
    update_state_path().with_file_name("update-outcome.txt")
}

fn read_update_outcome() -> (UpdateOutcome, String) {
    let text = std::fs::read_to_string(update_outcome_path())
        .map(|t| t.trim().to_string()).unwrap_or_default();
    (parse_update_outcome(&text), text)
}

/// Record landed/failed atomically (tmp + rename via
/// atomic_write). No outcome file = helper never reported.
fn write_update_outcome_to(path: &std::path::Path, text: &str) -> bool {
    if path.as_os_str().is_empty() { return false; }
    atomic_write(path, &format!("{text}\n")).is_ok()
        || std::fs::write(path, format!("{text}\n")).is_ok()
}

/// Short fingerprint for one-line proof logs (name + digest
/// prefix; the full fingerprint is long and repetitive).
fn short_fingerprint(fp: &str) -> String {
    if fp.is_empty() { return "none".into(); }
    let mut parts = fp.split('|');
    let name = parts.next().unwrap_or("");
    let digest = fp.rsplit('|').next().unwrap_or("");
    let digest = digest.strip_prefix("sha256:").unwrap_or(digest);
    format!("{name}..{}", &digest[..8.min(digest.len())])
}

/// A failure record is cleared by a check that sees a
/// different (newer / re-uploaded) fingerprint, or sees the
/// failed fingerprint already installed (it landed after
/// all): a patched build is never blocked by its
/// predecessor's failures, and a landed build is never
/// still quarantined. Same fingerprint, not installed: the
/// record stands (its bounded expiry still applies).
fn failed_cleared_by_check(
    state: &UpdateState,
    observed_fingerprint: &str,
) -> bool {
    !state.failed_fingerprint.is_empty()
        && (state.failed_fingerprint != observed_fingerprint
            || state.installed_fingerprint == state.failed_fingerprint)
}

/// True while the block on exactly this fingerprint is live at
/// `now`. A different fingerprint is never blocked by it, and
/// an expired block blocks nothing. Legacy state with no
/// expiry recorded counts as live here; expire_failed_block
/// stamps it a bounded expiry at the first check so it cannot
/// stay permanent.
fn failed_block_live(state: &UpdateState, fingerprint: &str, now: i64) -> bool {
    !fingerprint.is_empty()
        && state.failed_fingerprint == fingerprint
        && state.failed_count >= 2
        && (state.failed_blocked_until == 0 || now < state.failed_blocked_until)
}

/// Settle the block against the clock. Expired: cleared, so
/// the build is offered automatically again (and a further
/// failure starts a fresh count). Legacy (blocked, no expiry
/// recorded): stamp an expiry at most 24 h out, so a block
/// written by an older build becomes bounded instead of
/// permanent. Returns true when state changed.
fn expire_failed_block(state: &mut UpdateState, now: i64) -> bool {
    if state.failed_count < 2 || state.failed_fingerprint.is_empty() {
        return false;
    }
    if state.failed_blocked_until == 0 {
        state.failed_blocked_until = now + FAILED_BLOCK_SECS;
        return true;
    }
    if now >= state.failed_blocked_until {
        clear_failed_block(state);
        return true;
    }
    false
}

/// Epoch seconds of a fingerprint's asset updated_at field
/// (name|size|updated_at|digest), when it parses.
fn fingerprint_updated_epoch(fingerprint: &str) -> Option<i64> {
    let updated = fingerprint.split('|').nth(2)?;
    chrono::DateTime::parse_from_rfc3339(updated.trim())
        .ok()
        .map(|t| t.timestamp())
}

/// Epoch seconds of a version.txt marker's compile date/time
/// ("<version> <date> <time> <build stamp>", NSIS __DATE__ /
/// __TIME__ in UTC on CI). The stamp token and version token
/// are skipped by trying every token window against the known
/// shapes; None when nothing parses, so an unknown marker
/// proves nothing.
fn marker_epoch(marker: &str) -> Option<i64> {
    const FORMATS: [&str; 6] = [
        "%b %d %Y %H:%M:%S",
        "%b %d %Y %I:%M:%S %p",
        "%m/%d/%Y %I:%M:%S %p",
        "%m/%d/%Y %H:%M:%S",
        "%Y-%m-%d %H:%M:%S",
        "%d %b %Y %H:%M:%S",
    ];
    let tokens: Vec<&str> = marker.split_whitespace().collect();
    for start in 0..tokens.len() {
        for end in start + 2..=tokens.len() {
            let window = tokens[start..end].join(" ");
            for fmt in FORMATS {
                if let Ok(t) =
                    chrono::NaiveDateTime::parse_from_str(&window, fmt)
                {
                    return Some(t.and_utc().timestamp());
                }
            }
        }
    }
    None
}

/// Why a recorded failed-install pause is stale at startup, if
/// it is: the running build already proves a build at or past
/// the paused fingerprint landed, so the pause names a build
/// that is no longer owed. This runs at startup, before any
/// check — the check-side clearing (failed_cleared_by_check)
/// never runs while Launching Reality's fresh catalog defers
/// the GitHub check, which left the pause (and its replayed
/// "did not take" result) in the heartbeat indefinitely after
/// a newer patch landed by another route. A genuinely current
/// failure proves none of these: the installed fingerprint is
/// the older baseline, the marker is the build the failed
/// install rolled back to, and its compile time predates the
/// paused asset's upload — that pause stands untouched.
fn stale_pause_reason(
    state: &UpdateState,
    current: &str,
    marker: &str,
) -> Option<&'static str> {
    if state.failed_fingerprint.is_empty() || state.failed_count == 0 {
        return None;
    }
    // A pending update owns its own verdict (first-launch proof
    // clears, a crash re-blocks); never pre-empt it here.
    if !state.pending_fingerprint.is_empty() && !state.pending_proven {
        return None;
    }
    let failed_ver = fingerprint_version(&state.failed_fingerprint);
    let failed_ver = failed_ver.as_deref().map(parse_ver);
    if state.installed_fingerprint == state.failed_fingerprint
        && failed_ver == Some(parse_ver(current))
    {
        return Some("installed fingerprint is the paused build");
    }
    if !state.installed_fingerprint.is_empty()
        && state.installed_fingerprint != state.failed_fingerprint
    {
        if let (Some(installed_ver), Some(failed_ver)) = (
            fingerprint_version(&state.installed_fingerprint)
                .as_deref()
                .map(parse_ver),
            failed_ver,
        ) {
            if installed_ver > failed_ver {
                return Some("a newer build is installed");
            }
            if installed_ver == failed_ver {
                if let (Some(installed_at), Some(failed_at)) = (
                    fingerprint_updated_epoch(&state.installed_fingerprint),
                    fingerprint_updated_epoch(&state.failed_fingerprint),
                ) {
                    if installed_at >= failed_at {
                        return Some(
                            "a newer same-version build is installed",
                        );
                    }
                }
            }
        }
    }
    let marker_ver = marker
        .split_whitespace()
        .next()
        .map(parse_ver)
        .unwrap_or((0, 0, 0));
    if let Some(failed_ver) = failed_ver {
        if parse_ver(current) >= failed_ver && marker_ver >= failed_ver {
            if !state.failed_marker.is_empty()
                && !marker.is_empty()
                && marker != state.failed_marker
            {
                return Some("installed marker changed since the pause");
            }
            // Legacy state with no recorded marker: a build
            // compiled after the paused asset was uploaded is
            // a different, newer build than the one that failed
            // (the failed asset itself was compiled before its
            // upload, so its own marker can never pass this).
            if let (Some(marker_at), Some(failed_at)) = (
                marker_epoch(marker),
                fingerprint_updated_epoch(&state.failed_fingerprint),
            ) {
                if marker_at > failed_at {
                    return Some(
                        "installed marker is newer than the paused build",
                    );
                }
            }
        }
    }
    None
}

/// Pure decision: "available" | "patch_available" | "up_to_date" |
/// "older" | "blocked_failed". Never offers a downgrade. A dismissed
/// banner never blocks an automatic update (pre-1.2.6 dismissals
/// included); only the post-update changelog note is dismissible.
/// A build that already failed to land twice is not auto-retried
/// while its block is live (at most 24 h, per-fingerprint) —
/// "blocked_failed" for automatic checks, still offered to a manual
/// Check (Reinstall bypasses the check entirely) so the user can
/// force one more try after fixing whatever broke it.
fn update_decision(
    current: &str,
    latest: &str,
    fingerprint: &str,
    state: &UpdateState,
    manual: bool,
    now: i64,
) -> &'static str {
    let would_offer = if parse_ver(latest) > parse_ver(current) {
        "available"
    } else if parse_ver(latest) < parse_ver(current) {
        "older"
    } else if !state.installed_fingerprint.is_empty()
        && state.installed_fingerprint != fingerprint
    {
        "patch_available"
    } else {
        "up_to_date"
    };
    if !manual
        && (would_offer == "available" || would_offer == "patch_available")
        && failed_block_live(state, fingerprint, now)
    {
        "blocked_failed"
    } else {
        would_offer
    }
}

/// The installer's version marker (version.txt beside the exe,
/// written by the NSIS script: "<version> <date> <time>").
fn installed_marker() -> String {
    let mut p = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    p.set_file_name("version.txt");
    std::fs::read_to_string(p).map(|t| t.trim().to_string()).unwrap_or_default()
}

/// Did the pending build actually land? Proof, not hope, and
/// never the version.txt stamp alone: a same-version
/// reinstall of the same asset rewrites a byte-identical
/// stamp, so an unchanged marker proves nothing either way
/// (the stale-marker false failures, Dec 30). Landed when
/// the running version is the pending version AND any of:
/// the helper reported landed (it proved the payload by
/// hash/size/rename-aside), the recorded installed
/// fingerprint already IS the pending one, or the marker
/// changed to that version. A newer version running also
/// proves itself even with no marker (the recorded installed
/// asset is for an older version).
fn pending_landed(
    state: &UpdateState,
    current: &str,
    marker: &str,
    outcome: UpdateOutcome,
) -> bool {
    if parse_ver(current) != parse_ver(&state.pending_version) {
        return false;
    }
    if outcome == UpdateOutcome::Landed
        || (!state.pending_fingerprint.is_empty()
            && state.installed_fingerprint == state.pending_fingerprint)
    {
        return true;
    }
    let marker_proves = !marker.is_empty()
        && marker != state.pending_old_marker
        && parse_ver(marker.split_whitespace().next().unwrap_or("")) == parse_ver(current);
    if marker_proves {
        return true;
    }
    // The build being replaced must actually have been older:
    // its marker (when it had one) predates the running version.
    // A same-version patch over a hand-installed copy whose
    // recorded fingerprint is merely stale has an old marker at
    // the running version, so only a changed marker proves it.
    let replaced_was_older = state.pending_old_marker.is_empty()
        || parse_ver(
            state.pending_old_marker.split_whitespace().next().unwrap_or(""),
        ) < parse_ver(current);
    replaced_was_older
        && fingerprint_version(&state.installed_fingerprint)
            .map(|v| parse_ver(&v) < parse_ver(current))
            .unwrap_or(false)
        && fingerprint_version(&state.pending_fingerprint)
            .map(|v| parse_ver(&v) == parse_ver(current))
            .unwrap_or(false)
}

fn count_failed(state: &mut UpdateState, fingerprint: &str, now: i64) {
    if state.failed_fingerprint == fingerprint && !fingerprint.is_empty() {
        state.failed_count += 1;
    } else {
        state.failed_fingerprint = fingerprint.to_string();
        state.failed_count = 1;
        state.failed_blocked_until = 0;
    }
    // The block starts when the second failure lands and
    // expires at most 24 h later; a further failure during a
    // manual retry re-stamps a fresh bounded window.
    if state.failed_count >= 2 {
        state.failed_blocked_until = now + FAILED_BLOCK_SECS;
    }
}

fn clear_pending(state: &mut UpdateState) {
    state.pending_fingerprint.clear();
    state.pending_version.clear();
    state.pending_notes.clear();
    state.pending_old_marker.clear();
    state.pending_attempts = 0;
    state.pending_proven = false;
    state.pending_backup_path.clear();
}

/// Record what is about to be installed, just before the helper
/// launches. A fresh pending record always starts unproven with no
/// first-launch attempts; the failed-install block is left alone
/// (a manual retry that lands and proves itself clears it, one
/// that fails again counts another failure).
fn record_pending(
    state: &mut UpdateState,
    fingerprint: &str,
    version: &str,
    notes: &str,
    old_marker: &str,
    backup_path: &str,
) {
    state.pending_fingerprint = fingerprint.to_string();
    state.pending_version = version.to_string();
    state.pending_notes = notes.to_string();
    state.pending_old_marker = old_marker.to_string();
    state.pending_attempts = 0;
    state.pending_proven = false;
    state.pending_backup_path = backup_path.to_string();
}

/// What reconcile decided the caller must do next.
#[derive(Debug, PartialEq, Eq)]
enum ReconcileAction {
    /// Nothing pending, already proven, or a failure was counted
    /// and the pending record dropped.
    None,
    /// The new build landed and this is its first start: the
    /// attempt is counted, proof is owed once startup completes.
    AwaitingProof,
    /// The new build landed but a previous start never proved
    /// itself — it crashed on first launch. Restore the backup
    /// (path carried here; the pending record is already cleared
    /// and the build blocked) and relaunch the old build.
    RollbackCrash { backup_path: String, version: String },
}

/// Settle a pending update against the build actually running.
/// Landed + first start: count the attempt, fingerprint NOT yet
/// recorded — first-launch proof (prove_first_launch, after
/// startup completes) records it and arms the changelog. Landed +
/// an attempt already counted: the previous start crashed before
/// proof, so block the build and ask the caller to roll back to
/// the kept backup. Not landed: count the failure only when the helper
/// reported one — auto-blocked after two reported failures.
/// No outcome counts nothing. Either way drop the pending
/// record, fingerprint NOT recorded. Returns
/// (state changed, action). Pure: the FFI layer runs it once per
/// process, so periodic checks in the same launch can never count
/// a second attempt or trigger a spurious rollback.
fn reconcile_update_state(
    state: &mut UpdateState,
    current: &str,
    marker: &str,
    now: i64,
    outcome: UpdateOutcome,
) -> (bool, ReconcileAction) {
    if state.pending_fingerprint.is_empty() || state.pending_proven {
        return (false, ReconcileAction::None);
    }
    // Legacy state from before first-launch proof existed: the old
    // reconcile already recorded this fingerprint as installed, so
    // it is proven — never count it as a failure or a crash.
    if state.installed_fingerprint == state.pending_fingerprint
        && parse_ver(current) == parse_ver(&state.pending_version)
    {
        // Installed == pending is landed: proven, and any
        // failure record (whatever fingerprint it named) is
        // cleared — a landed build is never still blocked.
        state.pending_proven = true;
        clear_failed_block(state);
        return (true, ReconcileAction::None);
    }
    if pending_landed(state, current, marker, outcome) {
        if state.pending_attempts >= 1 {
            let backup_path = state.pending_backup_path.clone();
            let version = state.pending_version.clone();
            state.failed_fingerprint = state.pending_fingerprint.clone();
            state.failed_count = 2;
            state.failed_blocked_until = now + FAILED_BLOCK_SECS;
            state.failed_marker = marker.to_string();
            state.last_result = format!(
                "v{version} crashed on first launch; rolling back and pausing automatic retry for up to 24 hours"
            );
            clear_pending(state);
            return (true, ReconcileAction::RollbackCrash { backup_path, version });
        }
        state.pending_attempts = 1;
        state.last_result = format!(
            "first launch of v{} after update; proof pending",
            state.pending_version
        );
        return (true, ReconcileAction::AwaitingProof);
    }
    // Not landed. Count only a real failure: the helper ran
    // and reported failed. No outcome (helper never ran,
    // manual installer never completed) or a landed report
    // the running version contradicts counts nothing — the
    // update is offered again without marching toward the
    // auto-block. This is what stops a stale proof marker
    // from quarantining a build that actually installed.
    if outcome == UpdateOutcome::Failed {
        count_failed(state, &state.pending_fingerprint.clone(), now);
        state.failed_marker = marker.to_string();
        state.last_result = format!(
            "update to v{} did not take (still on v{current}); rolled back or cancelled (failure {} of 2 before automatic retry pauses for up to 24 hours)",
            state.pending_version, state.failed_count
        );
    } else {
        state.last_result = format!(
            "update to v{} pending with no helper failure report (still on v{current}); not counted as a failure, offering again",
            state.pending_version
        );
    }
    clear_pending(state);
    (true, ReconcileAction::None)
}

/// First-launch proof: startup completed on the landed build, so
/// it works. Record the fingerprint as installed, arm the
/// changelog, clear any failed-install block for this build, and
/// let the caller delete the rollback backup. Returns true if
/// this call proved the pending update.
fn prove_first_launch(
    state: &mut UpdateState,
    current: &str,
    marker: &str,
    outcome: UpdateOutcome,
) -> bool {
    if state.pending_fingerprint.is_empty() || state.pending_proven {
        return false;
    }
    if state.pending_attempts < 1
        || !pending_landed(state, current, marker, outcome)
    {
        return false;
    }
    state.installed_fingerprint = state.pending_fingerprint.clone();
    state.pending_proven = true;
    state.pending_old_marker = marker.to_string();
    // Proven success clears the failure record whatever
    // fingerprint it named — a landed build is never still
    // auto-blocked by an earlier build's failures.
    clear_failed_block(state);
    state.last_result = format!("installed v{}", state.pending_version);
    true
}

/// Changelog note to show, if a proven update has not been dismissed.
fn changelog_value(state: &UpdateState, current: &str) -> serde_json::Value {
    if state.pending_proven
        && !state.pending_fingerprint.is_empty()
        && state.installed_fingerprint == state.pending_fingerprint
        && state.changelog_dismissed_fingerprint != state.pending_fingerprint
        && parse_ver(current) == parse_ver(&state.pending_version)
    {
        serde_json::json!({
            "version": state.pending_version,
            "notes": state.pending_notes,
            "fingerprint": state.pending_fingerprint,
        })
    } else {
        serde_json::Value::Null
    }
}

/// Reconcile at most once per process. The first caller is Dart's
/// main() (before runApp), so a crash anywhere in startup still
/// counts as the unproven first launch; later calls in the same
/// launch (update-state read, periodic checks) must not count a
/// second attempt or roll back a build that is still proving
/// itself. Returns the action for that first call, None after.
fn reconcile_once(current: &str) -> ReconcileAction {
    static DONE: std::sync::atomic::AtomicBool =
        std::sync::atomic::AtomicBool::new(false);
    if DONE.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return ReconcileAction::None;
    }
    let path = update_state_path();
    let mut state = load_update_state_from(&path);
    let (outcome, outcome_text) = read_update_outcome();
    let marker = installed_marker();
    // Proof inputs, captured before reconcile mutates them,
    // for the one deduped log line below (once per process
    // by construction — periodic checks never repeat it).
    let had_pending = !state.pending_fingerprint.is_empty();
    let proof_inputs = format!(
        "current=v{current} pending=v{} marker={marker:?} \
         old_marker={:?} installed_fp={} pending_fp={} \
         outcome={} attempts={} failed_count={}",
        state.pending_version,
        state.pending_old_marker,
        short_fingerprint(&state.installed_fingerprint),
        short_fingerprint(&state.pending_fingerprint),
        if outcome_text.is_empty() { "none" } else { &outcome_text },
        state.pending_attempts,
        state.failed_count,
    );
    let pause_before = (
        state.failed_fingerprint.clone(),
        state.failed_count,
    );
    let (mut changed, action) = reconcile_update_state(
        &mut state, current, &marker, now_epoch(), outcome);
    // Settle a pre-existing pause at startup, not only in the
    // GitHub check: Launching Reality's fresh catalog defers
    // that check, so a pause made stale by a patch that landed
    // another way (or simply expired) otherwise persisted in
    // the heartbeat and replayed its "did not take" result at
    // every start. Only a pause reconcile left untouched is
    // judged — a failure counted or a crash block set by this
    // very launch is genuinely current and stands.
    if pause_before.1 > 0
        && state.failed_fingerprint == pause_before.0
        && state.failed_count == pause_before.1
    {
        if let Some(reason) = stale_pause_reason(&state, current, &marker) {
            disk_log(&format!(
                "update: clearing stale failed-install pause for {} \
                 (count {}) — {reason}; installed marker={marker:?} \
                 installed_fp={}",
                short_fingerprint(&state.failed_fingerprint),
                state.failed_count,
                short_fingerprint(&state.installed_fingerprint),
            ));
            clear_failed_block(&mut state);
            state.last_result = format!(
                "stale update pause cleared ({reason}); running v{current}"
            );
            // The helper result that fed the pause is history
            // now; drop it so it stops replaying at startup.
            if let Some(dir) = path.parent() {
                let _ = std::fs::remove_file(dir.join("update-result.txt"));
            }
            changed = true;
        } else if expire_failed_block(&mut state, now_epoch()) {
            disk_log(&format!(
                "update: failed-install block settled at startup \
                 (fingerprint now {:?}, blocked_until {})",
                state.failed_fingerprint, state.failed_blocked_until
            ));
            changed = true;
        }
    }
    if changed {
        save_update_state_to(&path, &state);
    }
    if had_pending {
        let action_label = match &action {
            ReconcileAction::None => "none",
            ReconcileAction::AwaitingProof => "awaiting_proof",
            ReconcileAction::RollbackCrash { .. } => "rollback_crash",
        };
        disk_log(&format!(
            "update proof: {proof_inputs} -> action={action_label} \
             failed_count_now={} last_result={:?}",
            state.failed_count, state.last_result,
        ));
    }
    // The outcome has been consumed once nothing is pending
    // or it is proven; awaiting proof keeps it for
    // prove_first_launch. A stale outcome must never judge
    // the next update (record_pending also clears it).
    if state.pending_fingerprint.is_empty() || state.pending_proven {
        let _ = std::fs::remove_file(update_outcome_path());
    }
    action
}

fn rollback_backup_path() -> PathBuf {
    update_state_path()
        .parent()
        .map(|d| d.join("rollback"))
        .unwrap_or_else(|| std::env::temp_dir().join("UtilityCloset-rollback"))
}

/// Cached release catalog (ETag + release JSON + when it was
/// fetched / last answered), beside update-state.json.
/// Conditional requests (304) cost no GitHub rate limit, and
/// a failed check leaves the cache untouched so catalog age
/// and last success stay honest in the log.
fn catalog_cache_path() -> PathBuf {
    update_state_path().with_file_name("catalog-cache.json")
}

fn read_catalog_cache() -> Option<serde_json::Value> {
    serde_json::from_str(
        &std::fs::read_to_string(catalog_cache_path()).ok()?).ok()
}

fn catalog_age_secs(cache: &Option<serde_json::Value>) -> Option<i64> {
    let fetched = cache.as_ref()?["fetched_epoch"].as_i64()?;
    if fetched <= 0 { return None; }
    Some((now_epoch() - fetched).max(0))
}

fn catalog_last_success(cache: &Option<serde_json::Value>) -> i64 {
    cache.as_ref()
        .and_then(|c| c["last_success_epoch"].as_i64())
        .unwrap_or(0)
}

fn check_update_value(current_version: &str, manual: bool) -> serde_json::Value {
    // Check failure, with the error code/reason for the log:
    // "couldn't reach GitHub" alone cannot tell a 403 rate
    // limit from a DNS failure from a TLS error.
    let cache = read_catalog_cache();
    // GitHub's Date header epoch rides every answer, for the
    // warn-only clock-skew preflight before any install.
    let failed_with = |error: String, github_date_epoch: Option<i64>| serde_json::json!({
        "available": false, "status": "check_failed", "error": error,
        "catalog_age_s": catalog_age_secs(&cache),
        "last_success_epoch": catalog_last_success(&cache),
        "github_date_epoch": github_date_epoch,
    });
    // One client for the life of the process: periodic checks
    // reuse the TLS session instead of rebuilding it every time.
    static CLIENT: std::sync::OnceLock<Option<reqwest::blocking::Client>> =
        std::sync::OnceLock::new();
    let client = match CLIENT.get_or_init(|| {
        reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(10))
            .user_agent("UtilityCloset-update-check")
            .build()
            .ok()
    }) {
        Some(c) => c,
        None => return failed_with("http client build failed".into(), None),
    };
    let mut req = client
        .get(format!("https://api.github.com/repos/{UPDATE_REPO}/releases/latest"))
        .header("Accept", "application/vnd.github+json");
    if let Some(etag) = cache.as_ref()
        .and_then(|c| c["etag"].as_str())
        .filter(|e| !e.is_empty()) {
        req = req.header(reqwest::header::IF_NONE_MATCH, etag);
    }
    let mut not_modified = false;
    let mut github_date_epoch: Option<i64> = None;
    let v: serde_json::Value = match req.send() {
        Ok(r) if r.status().as_u16() == 304 => {
            github_date_epoch = r.headers().get(reqwest::header::DATE)
                .and_then(|h| h.to_str().ok())
                .and_then(parse_http_date_epoch);
            // Catalog confirmed current just now: refresh its
            // age, keep the ETag, reuse the cached release.
            not_modified = true;
            match cache.as_ref()
                .and_then(|c| c.get("release").cloned()) {
                Some(release) => {
                    let mut updated = cache.clone().unwrap();
                    updated["fetched_epoch"] =
                        serde_json::json!(now_epoch());
                    updated["last_success_epoch"] =
                        serde_json::json!(now_epoch());
                    let _ = std::fs::write(catalog_cache_path(),
                                           updated.to_string());
                    release
                }
                None => return failed_with(
                    "GitHub HTTP 304 without cache \
                     catalog_state=unknown".into(), github_date_epoch),
            }
        }
        Ok(r) if r.status().is_success() => {
            github_date_epoch = r.headers().get(reqwest::header::DATE)
                .and_then(|h| h.to_str().ok())
                .and_then(parse_http_date_epoch);
            let etag = r.headers().get(reqwest::header::ETAG)
                .and_then(|h| h.to_str().ok())
                .unwrap_or_default().to_string();
            match r.json::<serde_json::Value>() {
                Ok(v) => {
                    let now = now_epoch();
                    let _ = std::fs::create_dir_all(
                        catalog_cache_path().parent()
                            .unwrap_or(std::path::Path::new(".")));
                    let _ = std::fs::write(catalog_cache_path(),
                        serde_json::json!({
                            "etag": etag,
                            "fetched_epoch": now,
                            "last_success_epoch": now,
                            "release": v,
                        }).to_string());
                    v
                }
                Err(e) => return failed_with(
                    format!("bad release JSON: {e}"), github_date_epoch),
            }
        }
        Ok(r) => {
            let github_date_epoch = r.headers().get(reqwest::header::DATE)
                .and_then(|h| h.to_str().ok())
                .and_then(parse_http_date_epoch);
            // No Retry-After / X-RateLimit-Reset means the
            // reset is unknown (a bare 403 may not even be a
            // rate limit): say so instead of implying a wait.
            let reset = r.headers()
                .get(reqwest::header::RETRY_AFTER)
                .and_then(|h| h.to_str().ok())
                .and_then(|s| s.trim().parse::<i64>().ok())
                .map(|s| format!("{s}s"))
                .or_else(|| r.headers().get("x-ratelimit-reset")
                    .and_then(|h| h.to_str().ok())
                    .and_then(|s| s.trim().parse::<i64>().ok())
                    .map(|epoch| format!(
                        "{}s", (epoch - now_epoch()).max(0))))
                .unwrap_or_else(|| "unknown".into());
            return failed_with(format!(
                "GitHub HTTP {} catalog_state=unknown \
                 rate_limit_reset={reset}",
                r.status().as_u16()), github_date_epoch);
        }
        Err(e) => return failed_with(format!(
            "network error{}: {e} catalog_state=unknown",
            e.status().map(|s| format!(" HTTP {}", s.as_u16()))
                .unwrap_or_default()), None),
    };
    if v["draft"].as_bool().unwrap_or(false)
        || v["prerelease"].as_bool().unwrap_or(false) {
        return failed_with(format!(
            "release {} is draft/prerelease, refused",
            v["tag_name"].as_str().unwrap_or("?")), github_date_epoch);
    }
    let tag = v["tag_name"].as_str().unwrap_or("").to_string();
    if tag.is_empty() {
        return failed_with("release has no tag".into(), github_date_epoch);
    }
    let version = tag.trim_start_matches('v').to_string();
    let want = expected_asset_name(&version);
    let assets = v["assets"].as_array().cloned().unwrap_or_default();
    let asset = assets.iter().find(|a| {
        a.get("name").and_then(|n| n.as_str()).map(|n| n == want).unwrap_or(false)
    });
    let Some(a) = asset else {
        return failed_with(format!("release {tag} has no {want} asset"), github_date_epoch);
    };
    let url = a.get("browser_download_url").and_then(|u| u.as_str()).unwrap_or("").to_string();
    if url.is_empty() {
        return failed_with("asset has no download URL".into(), github_date_epoch);
    }
    let size = a.get("size").and_then(|s| s.as_u64()).unwrap_or(0);
    let updated_at = a.get("updated_at").and_then(|s| s.as_str()).unwrap_or("").to_string();
    let digest = a.get("digest").and_then(|s| s.as_str()).unwrap_or("").to_string();
    let fingerprint = asset_fingerprint(&want, size, &updated_at, &digest);

    let state_path = update_state_path();
    // Normally already reconciled by Dart's main(); once-per-process
    // guard makes this a no-op then, and covers any path that
    // reaches a check first.
    let _ = reconcile_once(current_version);
    let mut state = load_update_state_from(&state_path);
    if needs_baseline(current_version, &version, &state.installed_fingerprint) {
        // First check with patch detection (or installed by hand):
        // this build is the baseline; only a later re-upload counts.
        // A hand-installed build that was blocked is running fine,
        // so its block is cleared with the baseline.
        state.installed_fingerprint = fingerprint.clone();
        // Running fine by hand: no failure record survives,
        // whatever fingerprint it named.
        clear_failed_block(&mut state);
        save_update_state_to(&state_path, &state);
    }
    // A new fingerprint (or the failed one now installed)
    // clears the old failure record, logged once on the
    // change: a patched build is never auto-blocked by its
    // predecessor's failures — including the stale-marker
    // false failures recorded before this fix.
    if failed_cleared_by_check(&state, &fingerprint) {
        disk_log(&format!(
            "update: clearing failed-install record for {} \
             (count {}) — saw {}",
            short_fingerprint(&state.failed_fingerprint),
            state.failed_count,
            short_fingerprint(&fingerprint),
        ));
        clear_failed_block(&mut state);
        save_update_state_to(&state_path, &state);
    }
    // The failed-install block expires (at most 24 h, and a
    // legacy block with no expiry gets a bounded one stamped
    // here) — it must never quarantine a build permanently.
    if expire_failed_block(&mut state, now_epoch()) {
        disk_log(&format!(
            "update: failed-install block settled (fingerprint now {:?}, blocked_until {})",
            state.failed_fingerprint, state.failed_blocked_until
        ));
        save_update_state_to(&state_path, &state);
    }
    let status = update_decision(
        current_version, &version, &fingerprint, &state, manual, now_epoch());
    serde_json::json!({
        "available": status == "available" || status == "patch_available",
        "patch": status == "patch_available",
        "status": status,
        "version": version,
        "latest_version": version,
        "asset_name": want,
        "asset_url": url,
        "asset_size": size,
        "asset_updated_at": updated_at,
        "asset_digest": digest,
        "fingerprint": fingerprint,
        "page_url": v["html_url"].as_str().unwrap_or("https://github.com/shawnrodis/UtilityCloset/releases/latest"),
        "notes": v["body"].as_str().unwrap_or(""),
        "published_at": v["published_at"].as_str().unwrap_or(""),
        "changelog": changelog_value(&state, current_version),
        "last_result": state.last_result,
        // Persisted failed-install pause, surfaced on every
        // answer so the UI heartbeat/log can name it instead of
        // only the in-session check-failure counter.
        "failed_count": state.failed_count,
        "failed_blocked_until": state.failed_blocked_until,
        "failed_fingerprint": state.failed_fingerprint,
        "catalog_age_s": if not_modified { Some(0) }
            else { catalog_age_secs(&read_catalog_cache()) },
        "last_success_epoch":
            catalog_last_success(&read_catalog_cache()),
        "not_modified": not_modified,
        "github_date_epoch": github_date_epoch,
    })
}

/// Verify a downloaded installer before anything runs it: exact asset
/// name, exact size, MZ header, and SHA-256 against GitHub's
/// published digest. Fail-closed: a missing size or a missing /
/// malformed digest rejects the download — an unverifiable file is
/// never auto-installed. A redirect/error page or a
/// truncated/tampered file must never be launched.
fn verify_download(path: &std::path::Path, asset_name: &str, asset_size: u64, digest: &str) -> serde_json::Value {
    use sha2::Digest;
    use std::io::Read;
    let fail = |e: &str| serde_json::json!({ "ok": false, "error": e });
    let actual_name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    if actual_name != asset_name {
        return fail("Downloaded file name does not match the expected update file.");
    }
    // Size from metadata first: a wrong-size file is rejected
    // without reading it, and the hash streams in 64 KiB chunks
    // instead of loading the whole installer into memory.
    let meta_len = match std::fs::metadata(path) {
        Ok(m) => m.len(),
        Err(e) => return fail(&format!("Could not read the downloaded installer: {e}")),
    };
    if asset_size == 0 {
        return fail("Release reported no installer size; refusing to install unverified.");
    }
    if meta_len != asset_size {
        return fail("Downloaded installer size does not match the release asset.");
    }
    let mut file = match std::fs::File::open(path) {
        Ok(f) => f,
        Err(e) => return fail(&format!("Could not read the downloaded installer: {e}")),
    };
    let mut hasher = sha2::Sha256::new();
    let mut buf = [0u8; 65536];
    let mut total: u64 = 0;
    let mut head = [0u8; 2];
    loop {
        match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if total == 0 {
                    head = [buf[0], if n > 1 { buf[1] } else { 0 }];
                }
                hasher.update(&buf[..n]);
                total += n as u64;
            }
            Err(e) => return fail(&format!("Could not read the downloaded installer: {e}")),
        }
    }
    if total < 2 || head != [0x4D, 0x5A] {
        return fail("Downloaded file is not a Windows installer (no MZ header).");
    }
    if total != meta_len {
        return fail("Downloaded installer changed size while verifying.");
    }
    let sha = format!("{:x}", hasher.finalize());
    let want_sha = digest.trim().strip_prefix("sha256:").unwrap_or("");
    if want_sha.len() != 64 || !want_sha.chars().all(|c| c.is_ascii_hexdigit()) {
        return fail("Release reported no SHA-256 digest; refusing to install unverified.");
    }
    if !sha.eq_ignore_ascii_case(want_sha) {
        return fail("Downloaded installer SHA-256 does not match GitHub's digest.");
    }
    serde_json::json!({ "ok": true, "sha256": sha, "size": total })
}

/// Native update/rollback helper — no batch file. The helper
/// that outlives the app is a temp copy of the app itself
/// (exe + DLLs + data), spawned hidden with
/// `--update-helper <config.json>`; Dart's main() routes that
/// straight back into uc_run_update_helper. A temp copy is
/// required because the installer replaces the install folder,
/// including the running exe — the helper cannot live there.
/// It waits for the app process to exit, backs up the current
/// install, installs (silently with NSIS /S for automatic
/// updates — never an interactive fallback nobody asked for;
/// interactively only when the user explicitly chose the
/// manual installer), proves the new build landed (installer
/// exit code + exe present/non-empty + marker at the expected
/// version + payload rewritten, proven by rename-aside or
/// hash/size change — never by the version.txt stamp alone,
/// which a same-asset reinstall rewrites byte-identically),
/// records landed/failed explicitly, rolls back to the backup
/// if it did not — including an installer that exits 0 but
/// leaves no rewritten payload — and relaunches preserving
/// tray-hidden state. The backup is kept after a proven
/// install until the new build proves its first launch. The
/// fingerprint is NOT recorded here: the relaunched app
/// records it only after first-launch proof. Every spawn logs
/// its pid and mode.
#[derive(Serialize, Deserialize, Clone, Default)]
struct HelperConfig {
    /// "update" | "rollback"
    mode: String,
    installer: String,
    silent: bool,
    version: String,
    /// The app exe in the install folder (relaunch fallback).
    current_exe: String,
    /// Install folder, derived from the running exe — never
    /// hardcoded: the NSIS installer is 32-bit and lands in
    /// Program Files (x86), and hardcoding %ProgramFiles% made
    /// the old helper read a stale/absent marker and roll back
    /// good installs (field log Dec 26).
    instdir: String,
    backup_path: String,
    result_path: String,
    /// Explicit landed/failed record for the relaunched app
    /// (update-outcome.txt); only a reported failure counts.
    #[serde(default)]
    outcome_path: String,
    relaunch_tray: bool,
    /// App process to wait out before touching the install
    /// folder. By pid, not image name: the helper itself runs
    /// under the same exe name from its temp copy.
    wait_pid: u32,
    /// Test override for the relaunched exe; empty in production.
    #[serde(default)]
    relaunch_exe: String,
}

fn helper_config(
    mode: &str,
    installer: &str,
    silent: bool,
    version: &str,
    current_exe: &str,
    backup_path: &str,
    relaunch_tray: bool,
) -> HelperConfig {
    // String-based parent: Path::parent only understands the
    // host separator, and the config must derive the Windows
    // install folder correctly wherever it is built/tested.
    let instdir = current_exe
        .rsplit_once(['\\', '/'])
        .map(|(dir, _)| dir.to_string())
        .unwrap_or_default();
    let result_path = update_state_path()
        .parent()
        .map(|d| d.join("update-result.txt").to_string_lossy().into_owned())
        .unwrap_or_default();
    let outcome_path = update_outcome_path().to_string_lossy().into_owned();
    HelperConfig {
        mode: mode.to_string(),
        installer: installer.to_string(),
        silent,
        version: version.to_string(),
        current_exe: current_exe.to_string(),
        instdir,
        backup_path: backup_path.to_string(),
        result_path,
        outcome_path,
        relaunch_tray,
        wait_pid: std::process::id(),
        relaunch_exe: String::new(),
    }
}

/// Copy a directory tree (install folder -> backup, install
/// folder -> temp helper copy). Files are copied over; the
/// destination is created as needed.
/// Files renamed aside so a locked exe/DLL can be replaced:
/// Windows lets a running/locked file be renamed even when it
/// cannot be overwritten or deleted. The suffix marks them
/// for cleanup and keeps them out of backups/manifests.
fn is_aside(path: &std::path::Path) -> bool {
    path.file_name()
        .map(|n| n.to_string_lossy().contains(".update-old"))
        .unwrap_or(false)
}

fn aside_path(path: &std::path::Path) -> PathBuf {
    let name = path.file_name()
        .map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let mut candidate = path.with_file_name(format!(
        "{name}.update-old-{}", std::process::id()));
    let mut n = 0;
    while candidate.exists() {
        n += 1;
        candidate = path.with_file_name(format!(
            "{name}.update-old-{}-{n}", std::process::id()));
    }
    candidate
}

/// Rename a (possibly locked) file aside. Returns the aside
/// path, or None when absent / cannot be moved.
fn rename_aside(path: &std::path::Path) -> Option<PathBuf> {
    if !path.exists() { return None; }
    let aside = aside_path(path);
    std::fs::rename(path, &aside).ok().map(|()| aside)
}

/// Best-effort removal of renamed-aside leftovers under dir
/// (a still-locked one stays for the next helper run).
fn cleanup_asides(dir: &std::path::Path) -> usize {
    let mut removed = 0;
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if is_aside(&path) {
                let ok = if path.is_dir() {
                    std::fs::remove_dir_all(&path).is_ok()
                } else {
                    std::fs::remove_file(&path).is_ok()
                };
                if ok { removed += 1; }
            } else if path.is_dir() {
                removed += cleanup_asides(&path);
            }
        }
    }
    removed
}

/// Copy src over dst, renaming a locked dst aside first when
/// a plain overwrite fails. On failure after the rename, the
/// aside copy is moved back when dst is still missing, so a
/// failed restore never leaves the install without its exe.
fn copy_file_replace(
    src: &std::path::Path,
    dst: &std::path::Path,
) -> std::io::Result<()> {
    if let Some(parent) = dst.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match std::fs::copy(src, dst) {
        Ok(_) => Ok(()),
        Err(first) => {
            let Some(aside) = rename_aside(dst) else {
                return Err(first);
            };
            match std::fs::copy(src, dst) {
                Ok(_) => Ok(()),
                Err(e) => {
                    if !dst.exists() {
                        let _ = std::fs::rename(&aside, dst);
                    }
                    Err(e)
                }
            }
        }
    }
}

fn copy_dir_recursive(src: &std::path::Path, dst: &std::path::Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let from = entry.path();
        if is_aside(&from) {
            continue; // renamed-aside leftovers are not payload
        }
        let to = dst.join(entry.file_name());
        if from.is_dir() {
            copy_dir_recursive(&from, &to)?;
        } else {
            copy_file_replace(&from, &to)?;
        }
    }
    Ok(())
}

/// Mirror src over dst (rollback restore): dst ends up exactly
/// src, stale files from the failed build included in the
/// removal. Refuses empty/root destinations and src == dst —
/// this deletes a folder tree, so it fails closed.
fn mirror_dir(src: &std::path::Path, dst: &std::path::Path) -> std::io::Result<()> {
    if src.as_os_str().is_empty()
        || dst.as_os_str().is_empty()
        || src == dst
        || dst.parent().is_none()
        || !src.join("utility_closet_flutter.exe").exists()
    {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "mirror_dir refused an unsafe path or a source with no exe",
        ));
    }
    // Stage the full copy beside dst and verify the exe landed
    // BEFORE touching dst. The old delete-then-copy left no app
    // at all when the copy failed or the helper was killed
    // mid-restore (exe gone, registry + shortcut left behind,
    // Dec 28 2026 — twice after pressing X, no Defender entry).
    let parent = dst.parent().unwrap();
    let name = dst.file_name().map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "UtilityCloset".into());
    let staging = parent.join(format!(".{name}.staging-{}", std::process::id()));
    let previous = parent.join(format!(".{name}.previous-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&staging);
    let _ = std::fs::remove_dir_all(&previous);
    let staged = copy_dir_recursive(src, &staging)
        .and_then(|()| {
            if staging.join("utility_closet_flutter.exe").exists() {
                Ok(())
            } else {
                Err(std::io::Error::new(std::io::ErrorKind::NotFound,
                    "staged restore has no exe"))
            }
        });
    if let Err(e) = staged {
        let _ = std::fs::remove_dir_all(&staging);
        return Err(e);
    }
    // Swap: dst -> previous, staging -> dst, verify, only then
    // drop previous. Any failure restores previous.
    let had_dst = dst.exists();
    if had_dst {
        if let Err(e) = std::fs::rename(dst, &previous) {
            let _ = std::fs::remove_dir_all(&staging);
            return Err(e);
        }
    }
    match std::fs::rename(&staging, dst) {
        Ok(()) if dst.join("utility_closet_flutter.exe").exists() => {
            let _ = std::fs::remove_dir_all(&previous);
            Ok(())
        }
        Ok(()) => {
            let _ = std::fs::remove_dir_all(dst);
            if had_dst { let _ = std::fs::rename(&previous, dst); }
            Err(std::io::Error::new(std::io::ErrorKind::NotFound,
                "restored install has no exe; previous restored"))
        }
        Err(e) => {
            if had_dst && !dst.exists() {
                let _ = std::fs::rename(&previous, dst);
            }
            let _ = std::fs::remove_dir_all(&staging);
            Err(e)
        }
    }
}

/// Back up the install folder for rollback: stage + verify +
/// swap, never delete the old backup before the new one is
/// proven. Err means DO NOT install — proceeding with no (or a
/// partial) backup is how a failed install leaves no app.
fn backup_install(instdir: &std::path::Path, backup: &std::path::Path)
    -> std::io::Result<()> {
    mirror_dir(instdir, backup)
}

/// Wait (bounded) for the app process to exit so its exe/DLLs
/// unlock before the installer runs. Proceeds after the bound
/// either way, like the old helper: a wedged app must not
/// strand the update forever, and the proof step still guards
/// the result. Returns true when the process is gone.
#[cfg(windows)]
fn wait_for_pid_exit(pid: u32, timeout: Duration) -> bool {
    if pid == 0 || pid == std::process::id() {
        return true;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut std::ffi::c_void;
        fn WaitForSingleObject(handle: *mut std::ffi::c_void, ms: u32) -> u32;
        fn CloseHandle(handle: *mut std::ffi::c_void) -> i32;
    }
    const SYNCHRONIZE: u32 = 0x0010_0000;
    unsafe {
        let handle = OpenProcess(SYNCHRONIZE, 0, pid);
        if handle.is_null() {
            return true; // already gone (or not ours to wait on)
        }
        let rc = WaitForSingleObject(handle, timeout.as_millis() as u32);
        CloseHandle(handle);
        rc == 0 // WAIT_OBJECT_0: process exited
    }
}
#[cfg(not(windows))]
fn wait_for_pid_exit(pid: u32, timeout: Duration) -> bool {
    if pid == 0 || pid == std::process::id() {
        return true;
    }
    let start = std::time::Instant::now();
    loop {
        if !std::path::Path::new(&format!("/proc/{pid}")).exists() {
            return true;
        }
        if start.elapsed() >= timeout {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn marker_at(instdir: &std::path::Path) -> String {
    std::fs::read_to_string(instdir.join("version.txt"))
        .map(|t| t.trim().to_string())
        .unwrap_or_default()
}

/// Payload proof evidence for an install folder: SHA-256
/// over every payload file's relative path, size, and
/// content hash, plus totals. version.txt, the uninstaller,
/// and renamed-aside files are excluded — version.txt is
/// the build stamp, checked separately, and proof must
/// never rest on its timestamp alone.
#[derive(Debug, PartialEq)]
struct PayloadManifest {
    hash: String,
    total_size: u64,
    files: usize,
    exe_size: u64,
    exe_hash: String,
}

fn file_sha256(path: &std::path::Path) -> Option<String> {
    use sha2::Digest;
    use std::io::Read;
    let mut f = std::fs::File::open(path).ok()?;
    let mut hasher = sha2::Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf).ok()?;
        if n == 0 { break; }
        hasher.update(&buf[..n]);
    }
    Some(format!("{:x}", hasher.finalize()))
}

fn payload_manifest(dir: &std::path::Path) -> PayloadManifest {
    use sha2::Digest;
    fn collect(
        base: &std::path::Path,
        dir: &std::path::Path,
        out: &mut Vec<PathBuf>,
    ) {
        if let Ok(entries) = std::fs::read_dir(dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if is_aside(&path) { continue; }
                if path.is_dir() {
                    collect(base, &path, out);
                } else {
                    let rel = path.strip_prefix(base)
                        .unwrap_or(&path).to_string_lossy()
                        .replace('\\', "/");
                    if rel == "version.txt" || rel == "Uninstall.exe" {
                        continue;
                    }
                    out.push(path);
                }
            }
        }
    }
    let mut files = Vec::new();
    collect(dir, dir, &mut files);
    files.sort();
    let mut hasher = sha2::Sha256::new();
    let mut total_size = 0u64;
    let mut exe_size = 0u64;
    let mut exe_hash = String::new();
    for path in &files {
        let rel = path.strip_prefix(dir)
            .unwrap_or(path).to_string_lossy().replace('\\', "/");
        let size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
        let hash = file_sha256(path)
            .unwrap_or_else(|| "unreadable".to_string());
        hasher.update(rel.as_bytes());
        hasher.update(size.to_le_bytes());
        hasher.update(hash.as_bytes());
        total_size += size;
        if path.file_name()
            .map(|n| n == "utility_closet_flutter.exe").unwrap_or(false)
            && path.parent() == Some(dir)
        {
            exe_size = size;
            exe_hash = hash;
        }
    }
    PayloadManifest {
        hash: format!("{:x}", hasher.finalize()),
        total_size,
        files: files.len(),
        exe_size,
        exe_hash,
    }
}

/// Did the install prove itself? Installer exit 0 AND exe
/// present/non-empty AND marker at the expected version AND
/// the payload was actually rewritten — proven by the exe
/// having been renamed aside before the installer ran (a
/// present exe afterwards was written by it, even when its
/// hash and the version.txt stamp are byte-identical to the
/// old build's: the same-asset reinstall that used to read
/// as failure, roll back, and count toward quarantine) or
/// by the payload hash/size changing. A changed stamp alone
/// proves nothing. Anything else rolls back — an exit-0
/// installer that left the old build in place must never
/// relaunch it as if it were the new one.
fn install_proven(
    rc: Option<i32>,
    new_marker: &str,
    version: &str,
    renamed_aside_exe: bool,
    old: &PayloadManifest,
    new: &PayloadManifest,
) -> bool {
    rc == Some(0)
        && new.exe_size > 0
        && new_marker.split_whitespace().next() == Some(version)
        && (renamed_aside_exe
            || old.hash != new.hash
            || old.total_size != new.total_size)
}

fn write_helper_outcome(cfg: &HelperConfig, text: &str, log: &mut Vec<String>) {
    if !write_update_outcome_to(
        std::path::Path::new(&cfg.outcome_path), text)
    {
        log.push("outcome marker write failed".into());
    }
}

fn write_helper_result(cfg: &HelperConfig, text: &str) {
    if cfg.result_path.is_empty() {
        return;
    }
    let path = std::path::Path::new(&cfg.result_path);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::write(path, format!("{text}\n"));
}

/// Relaunch the app from the install folder (or the recorded
/// exe), preserving tray-hidden state. Hidden spawn: the app
/// is a GUI exe and must not gain a console. Returns the pid.
fn relaunch_app(cfg: &HelperConfig, log: &mut Vec<String>) -> Option<u32> {
    let instdir = std::path::Path::new(&cfg.instdir);
    let installed_exe = instdir.join("utility_closet_flutter.exe");
    let exe = if !cfg.relaunch_exe.is_empty() {
        cfg.relaunch_exe.clone()
    } else if installed_exe.exists() {
        installed_exe.to_string_lossy().into_owned()
    } else {
        cfg.current_exe.clone()
    };
    let mut cmd = new_cmd(&exe);
    cmd.context("update helper: relaunch app");
    if cfg.relaunch_tray {
        cmd.arg("--tray");
    }
    match cmd.spawn() {
        Ok(child) => {
            let pid = child.id();
            log.push(format!(
                "relaunch spawn: {exe} pid={pid} mode={SPAWN_HIDDEN}{}",
                if cfg.relaunch_tray { " --tray" } else { "" }
            ));
            Some(pid)
        }
        Err(e) => {
            log.push(format!("ERROR: relaunch of {exe} failed: {e}"));
            None
        }
    }
}

/// Run the helper to completion (called in the temp-copy
/// process). Never panics on a failed step: each failure is
/// logged and the rollback/relaunch still runs, so the user
/// is never left with no app.
fn run_update_helper(cfg: &HelperConfig) -> serde_json::Value {
    let helper_started = std::time::Instant::now();
    spawn_log(&format!(
        "helper start: app=UtilityCloset pid={} exe={} mode={} silent={}          version={} wait_pid={} parent_pid={} context=update helper (native temp copy, no batch)",
        std::process::id(),
        std::env::current_exe()
            .ok()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .unwrap_or_else(|| "utility_closet_flutter.exe".into()),
        cfg.mode,
        cfg.silent,
        cfg.version,
        cfg.wait_pid,
        cfg.wait_pid,
    ));
    let mut log: Vec<String> = Vec::new();
    let instdir = std::path::PathBuf::from(&cfg.instdir);
    let backup = std::path::PathBuf::from(&cfg.backup_path);
    log.push(format!(
        "helper start: mode={} pid={} wait_pid={} instdir={}",
        cfg.mode,
        std::process::id(),
        cfg.wait_pid,
        cfg.instdir
    ));
    // The app exits right after spawning us; give it a bounded
    // window to actually go away and unlock its files.
    std::thread::sleep(Duration::from_millis(500));
    if !wait_for_pid_exit(cfg.wait_pid, Duration::from_secs(30)) {
        log.push(format!(
            "app pid {} still running after 30 s; proceeding anyway",
            cfg.wait_pid
        ));
    }
    let mut installer_pid: Option<u32> = None;
    let ok;
    if cfg.mode == "rollback" {
        write_helper_result(
            cfg,
            "crashed on first launch; rolled back to the previous build",
        );
        if backup.join("utility_closet_flutter.exe").exists() {
            let mut restored = false;
            for attempt in 1..=3 {
                match mirror_dir(&backup, &instdir) {
                    Ok(()) => {
                        log.push(format!(
                            "rollback: backup restored (attempt {attempt}), exe verified present"));
                        restored = true;
                        break;
                    }
                    Err(e) => {
                        log.push(format!(
                            "ERROR: rollback restore attempt {attempt} failed: {e}"));
                        std::thread::sleep(Duration::from_secs(2));
                    }
                }
            }
            if !restored {
                let line = format!(
                    "exe-missing after rollback: backup_exe=true instdir={}",
                    cfg.instdir);
                log.push(line.clone());
                write_diagnostic_bundle("exe-missing", &line, false);
            }
        } else {
            log.push("rollback: no backup exe found; install folder left as is".into());
        }
        let cleaned = cleanup_asides(&instdir);
        if cleaned > 0 {
            log.push(format!("cleaned {cleaned} renamed-aside file(s)"));
        }
        ok = true;
    } else {
        let cleaned = cleanup_asides(&instdir);
        if cleaned > 0 {
            log.push(format!("cleaned {cleaned} renamed-aside file(s)"));
        }
        let old_marker = marker_at(&instdir);
        let old_manifest = payload_manifest(&instdir);
        // One proof-inputs line per install attempt.
        log.push(format!(
            "proof before: old_marker={old_marker:?} \
             payload_sha256={} payload_size={} payload_files={} \
             exe_size={} exe_sha256={}",
            &old_manifest.hash[..16.min(old_manifest.hash.len())],
            old_manifest.total_size,
            old_manifest.files,
            old_manifest.exe_size,
            &old_manifest.exe_hash[..16.min(old_manifest.exe_hash.len())],
        ));
        if instdir.join("utility_closet_flutter.exe").exists() {
            match backup_install(&instdir, &backup) {
                Ok(()) => log.push("backup: install folder staged, verified, swapped into rollback backup".into()),
                Err(e) => {
                    // No verified backup = no install. Relaunch
                    // the untouched build instead of risking a
                    // vanished exe with nothing to restore.
                    log.push(format!(
                        "ERROR: backup failed ({e}); install aborted, current build left untouched"));
                    write_helper_outcome(cfg, "failed reason=backup", &mut log);
                    write_helper_result(cfg,
                        "update aborted: rollback backup could not be verified; current build untouched");
                    write_diagnostic_bundle("backup-abort",
                        &format!("backup failed: {e}"), false);
                    let relaunch_pid = relaunch_app(cfg, &mut log);
                    for line in &log {
                        disk_log(&format!("update helper: {line}"));
                    }
                    return serde_json::json!({
                        "ok": false, "mode": cfg.mode,
                        "installer_pid": installer_pid,
                        "relaunch_pid": relaunch_pid, "log": log,
                    });
                }
            }
        }
        // Rename the exe and build stamp aside before the
        // installer runs: a locked exe (another instance, AV
        // scan) can be renamed when it cannot be overwritten,
        // so the installer can write the new one — and a
        // present exe/stamp afterwards was written by the
        // installer, which is proof even when hash and stamp
        // are identical to the old build's (same-version
        // reinstall of the same asset).
        let renamed_exe = rename_aside(
            &instdir.join("utility_closet_flutter.exe"));
        let renamed_marker = rename_aside(&instdir.join("version.txt"));
        log.push(format!(
            "renamed aside exe={} version_txt={}",
            renamed_exe.is_some(), renamed_marker.is_some()));
        // Silent installs spawn hidden; the manual interactive
        // installer is the one the user explicitly chose to
        // watch, so it keeps its window.
        let (mut cmd, mode_label) = if cfg.silent {
            let mut c = new_cmd(&cfg.installer);
            c.context("update helper: silent installer");
            c.arg("/S");
            (c, SPAWN_HIDDEN)
        } else {
            let mut c = visible_cmd(&cfg.installer);
            c.context("update helper: manual interactive installer (user-visible)");
            (c, "user-visible interactive installer")
        };
        let rc = match cmd.spawn() {
            Ok(mut child) => {
                installer_pid = Some(child.id());
                log.push(format!(
                    "installer spawn: {} pid={} mode={mode_label}",
                    cfg.installer,
                    child.id()
                ));
                match child.wait() {
                    Ok(status) => status.code(),
                    Err(e) => {
                        log.push(format!("ERROR: waiting on installer failed: {e}"));
                        None
                    }
                }
            }
            Err(e) => {
                log.push(format!("ERROR: installer spawn failed: {e}"));
                if e.to_string().to_ascii_lowercase().contains("virus")
                    || e.raw_os_error() == Some(225) {
                    log.push("installer spawn blocked: quarantine-suspected (check Windows Security Protection history)".into());
                }
                None
            }
        };
        let new_marker = marker_at(&instdir);
        let exe_exists = instdir.join("utility_closet_flutter.exe").exists();
        let new_manifest = payload_manifest(&instdir);
        // One proof-outcome line per install attempt, with
        // every input the verdict rested on.
        log.push(format!(
            "proof after: rc={rc:?} old_marker={old_marker:?} \
             new_marker={new_marker:?} payload_sha256={}->{} \
             payload_size={}->{} payload_files={}->{} \
             exe_size={}->{} exe_sha256={} renamed_aside_exe={}",
            &old_manifest.hash[..16.min(old_manifest.hash.len())],
            &new_manifest.hash[..16.min(new_manifest.hash.len())],
            old_manifest.total_size, new_manifest.total_size,
            old_manifest.files, new_manifest.files,
            old_manifest.exe_size, new_manifest.exe_size,
            &new_manifest.exe_hash[..16.min(new_manifest.exe_hash.len())],
            renamed_exe.is_some(),
        ));
        ok = install_proven(
            rc, &new_marker, &cfg.version,
            renamed_exe.is_some(), &old_manifest, &new_manifest);
        if ok {
            // Verified success: record landed, never restore
            // the backup over the new build.
            write_helper_outcome(cfg, "landed", &mut log);
            let cleaned = cleanup_asides(&instdir);
            if cleaned > 0 {
                log.push(format!(
                    "cleaned {cleaned} renamed-aside file(s)"));
            }
            write_helper_result(
                cfg,
                &format!(
                    "installed v{} (marker {new_marker} instdir={}); awaiting first-launch proof",
                    cfg.version, cfg.instdir
                ),
            );
            log.push(format!(
                "install proven: rc={rc:?} marker {old_marker:?} -> {new_marker:?}"
            ));
        } else {
            let fail_reason = if rc.is_none() {
                "installer-spawn"
            } else if rc != Some(0) {
                "installer-exit"
            } else {
                "proof"
            };
            write_helper_outcome(
                cfg, &format!("failed reason={fail_reason}"), &mut log);
            write_helper_result(
                cfg,
                &format!(
                    "install not proven (rc={} marker={new_marker} instdir={}); rolling back, fingerprint not recorded",
                    rc.map(|c| c.to_string()).unwrap_or_else(|| "?".into()),
                    cfg.instdir
                ),
            );
            log.push(format!(
                "install not proven: rc={rc:?} exe_exists={exe_exists} marker {old_marker:?} -> {new_marker:?}; rolling back"
            ));
            if !exe_exists {
                // Exe gone after the installer. Do not blame
                // Defender without evidence (Dec 28 2026:
                // Protection history had no Utility Closet
                // entry; disappearance followed pressing X).
                // Log the full updater state, then restore.
                let line = format!(
                    "exe-missing after installer: mode={} rc={rc:?} marker {old_marker:?} -> {new_marker:?} backup_exe={} instdir={}",
                    cfg.mode,
                    backup.join("utility_closet_flutter.exe").exists(),
                    cfg.instdir);
                log.push(line.clone());
                disk_log(&line);
                write_diagnostic_bundle("exe-missing", &line, false);
            }
            // Watchdog restore: retry the atomic mirror until
            // the exe is verifiably back (locked files clear).
            for attempt in 1..=3 {
                if instdir.join("utility_closet_flutter.exe").exists()
                    && attempt > 1 { break; }
                if !backup.join("utility_closet_flutter.exe").exists() {
                    log.push("ERROR: rollback backup has no exe; cannot restore".into());
                    break;
                }
                match mirror_dir(&backup, &instdir) {
                    Ok(()) => {
                        log.push(format!(
                            "rollback: backup restored (attempt {attempt}), exe verified present"));
                        break;
                    }
                    Err(e) => {
                        log.push(format!(
                            "ERROR: rollback restore attempt {attempt} failed: {e}"));
                        std::thread::sleep(Duration::from_secs(2));
                    }
                }
            }
            let cleaned = cleanup_asides(&instdir);
            if cleaned > 0 {
                log.push(format!(
                    "cleaned {cleaned} renamed-aside file(s)"));
            }
        }
    }
    let relaunch_pid = relaunch_app(cfg, &mut log);
    for line in &log {
        disk_log(&format!("update helper: {line}"));
    }
    spawn_log(&format!(
        "helper exit: app=UtilityCloset pid={} mode={} ok={ok}          installer_pid={} relaunch_pid={} duration_ms={} context=update helper",
        std::process::id(),
        cfg.mode,
        installer_pid.map(|p| p.to_string()).unwrap_or_else(|| "none".into()),
        relaunch_pid.map(|p| p.to_string()).unwrap_or_else(|| "none".into()),
        helper_started.elapsed().as_millis(),
    ));
    serde_json::json!({
        "ok": ok,
        "mode": cfg.mode,
        "installer_pid": installer_pid,
        "relaunch_pid": relaunch_pid,
        "log": log,
    })
}

/// Spawn the native helper: copy the install folder to a temp
/// folder (the installer replaces the original, running exe
/// included), write the config there, and launch the copy
/// hidden with --update-helper. Stale helper copies from
/// earlier updates are removed best-effort first (a still-
/// running one simply refuses and is left). Returns
/// (pid, mode label).
fn spawn_update_helper(cfg: &HelperConfig) -> Result<(u32, &'static str), String> {
    let instdir = std::path::Path::new(&cfg.instdir);
    let exe_name = std::path::Path::new(&cfg.current_exe)
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| "helper: no current exe name".to_string())?;
    let temp = std::env::temp_dir();
    if let Ok(entries) = std::fs::read_dir(&temp) {
        for entry in entries.flatten() {
            if entry
                .file_name()
                .to_string_lossy()
                .starts_with("UtilityCloset-helper-")
            {
                let _ = std::fs::remove_dir_all(entry.path());
            }
        }
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let helper_dir = temp.join(format!(
        "UtilityCloset-helper-{}-{stamp}",
        std::process::id()
    ));
    copy_dir_recursive(instdir, &helper_dir)
        .map_err(|e| format!("helper copy failed: {e}"))?;
    let config_path = helper_dir.join("helper.json");
    let config_text = serde_json::to_string(cfg)
        .map_err(|e| format!("helper config failed: {e}"))?;
    atomic_write(&config_path, &config_text)
        .map_err(|e| format!("helper config write failed: {e}"))?;
    let helper_exe = helper_dir.join(&exe_name);
    let child = new_cmd(&helper_exe.to_string_lossy())
        .context("update helper spawn (native temp copy, no batch)")
        .arg("--update-helper")
        .arg(config_path.to_string_lossy().as_ref())
        .spawn()
        .map_err(|e| format!("helper spawn failed: {e}"))?;
    Ok((child.id(), SPAWN_HIDDEN))
}

// ---------------------------------------------------------------------------
// FFI input parsing helpers
// ---------------------------------------------------------------------------

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
}

fn string_to_ptr(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new("{\"error\":\"invalid output\"}")
            .unwrap()
            .into_raw(),
    }
}

fn json_ptr(v: serde_json::Value) -> *mut c_char {
    string_to_ptr(serde_json::to_string(&v).unwrap_or_else(|_| "{\"error\":\"encode\"}".into()))
}

/// Toggle input: JSON true/false, {"on": bool} / {"enabled": bool},
/// or a plain "true"/"false"/"1"/"0"/"on"/"off" string.
fn parse_bool_input(input: &str) -> bool {
    let t = input.trim();
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(t) {
        match v {
            serde_json::Value::Bool(b) => return b,
            serde_json::Value::Object(_) => {
                for k in ["on", "enabled", "value"] {
                    if let Some(b) = v.get(k).and_then(|x| x.as_bool()) {
                        return b;
                    }
                }
                return false;
            }
            serde_json::Value::String(s) => return matches!(s.to_lowercase().as_str(), "true" | "1" | "on" | "yes"),
            _ => return false,
        }
    }
    matches!(t.to_lowercase().as_str(), "true" | "1" | "on" | "yes")
}

/// Single-name input: a JSON string, {"name": ...} / {"path": ...},
/// or a plain string.
fn parse_name_input(input: &str) -> String {
    let t = input.trim();
    if t.is_empty() {
        return String::new();
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(t) {
        match v {
            serde_json::Value::String(s) => return s,
            serde_json::Value::Object(_) => {
                for k in ["name", "path", "value"] {
                    if let Some(s) = v.get(k).and_then(|x| x.as_str()) {
                        return s.to_string();
                    }
                }
                return String::new();
            }
            _ => return String::new(),
        }
    }
    t.to_string()
}

fn log_json(log: Vec<String>) -> serde_json::Value {
    serde_json::json!({ "log": log })
}

// ---------------------------------------------------------------------------
// C ABI exports
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn uc_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn uc_version() -> *mut c_char {
    ffi_guard_ptr("uc_version", move || {
    string_to_ptr(format!("{APP_VERSION}-rust"))
    })
}

/// Dart registers the resolved Downloads folder and the
/// persistent diagnostics log path so a Rust panic writes its
/// crash report there with the log tail. Also installs the
/// panic hook. (Two-string signature, unlike the JSON exports.)
#[no_mangle]
pub extern "C" fn uc_set_crash_context(
    downloads: *const c_char,
    log_file: *const c_char,
) {
    let d = cstr_to_string(downloads);
    let l = cstr_to_string(log_file);
    if !d.is_empty() && !l.is_empty() {
        set_crash_context(PathBuf::from(d), PathBuf::from(l));
    } else {
        install_panic_hook();
    }
}

#[no_mangle]
pub extern "C" fn uc_get_states(_input: *const c_char) -> *mut c_char {
    ffi_guard("uc_get_states", get_states_value)
}

#[no_mangle]
pub extern "C" fn uc_load_config(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_load_config", move || {
    json_ptr(serde_json::json!({ "drives": drives_to_json(&load_config_vec()) }))
    })
}

#[no_mangle]
pub extern "C" fn uc_save_config(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_save_config", move || {
    let drives = parse_drives(&cstr_to_string(input));
    let path = config_path().to_string_lossy().to_string();
    match save_config_vec(&drives) {
        Ok(()) => json_ptr(serde_json::json!({ "ok": true, "path": path, "count": drives.len() })),
        Err(e) => json_ptr(serde_json::json!({ "ok": false, "path": path, "count": drives.len(), "error": e })),
    }
    })
}

#[no_mangle]
pub extern "C" fn uc_load_existing(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_load_existing", move || {
    let (drives, log) = load_existing_vec(&parse_drives(&cstr_to_string(input)));
    json_ptr(serde_json::json!({ "drives": drives_to_json(&drives), "log": log }))
    })
}

#[no_mangle]
pub extern "C" fn uc_map_drives(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_map_drives", move || {
    let (drives, log, mapped) = map_drives_vec(&parse_drives(&cstr_to_string(input)));
    json_ptr(serde_json::json!({ "drives": drives_to_json(&drives), "log": log, "mapped": mapped }))
    })
}

#[no_mangle]
pub extern "C" fn uc_disconnect_drives(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_disconnect_drives", move || {
    let log = disconnect_drives_vec(&parse_drives(&cstr_to_string(input)));
    json_ptr(log_json(log))
    })
}

#[no_mangle]
pub extern "C" fn uc_refresh_printers(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_refresh_printers", move || {
    let (printers, log) = refresh_printers_vec();
    json_ptr(serde_json::json!({ "printers": printers, "log": log }))
    })
}

#[no_mangle]
pub extern "C" fn uc_add_printers(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_add_printers", move || {
    let (log, added, printers) = add_printers_vec(&parse_printer_paths(&cstr_to_string(input)));
    json_ptr(serde_json::json!({ "log": log, "added": added, "printers": printers }))
    })
}

#[no_mangle]
pub extern "C" fn uc_remove_printer(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_remove_printer", move || {
    let name = parse_name_input(&cstr_to_string(input));
    let mut log = vec![format!("Removing printer {name} ...")];
    let (ok, mut lines) = run_logged("rundll32", &["printui.dll,PrintUIEntry", "/dl", "/n", &name]);
    let _ = ok;
    log.append(&mut lines);
    let (printers, mut plog) = refresh_printers_vec();
    log.append(&mut plog);
    json_ptr(serde_json::json!({ "log": log, "printers": printers }))
    })
}

#[no_mangle]
pub extern "C" fn uc_set_default_printer(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_set_default_printer", move || {
    let name = parse_name_input(&cstr_to_string(input));
    let mut log = vec![format!("Setting {name} as default printer ...")];
    let (_, mut lines) = run_logged("rundll32", &["printui.dll,PrintUIEntry", "/y", "/n", &name]);
    log.append(&mut lines);
    json_ptr(log_json(log))
    })
}

#[no_mangle]
pub extern "C" fn uc_detect_monitors(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_detect_monitors", move || {
    let (monitors, summary, log, layout_path) = detect_monitors_vec();
    json_ptr(serde_json::json!({
        "monitors": monitors, "summary": summary, "log": log, "layout_path": layout_path
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_export_backup(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_export_backup", move || {
    let raw = cstr_to_string(input);
    let drives = parse_drives(&raw);
    // Printer rows live beside the drives in the same JSON object
    // ({"drives": [...], "printer_rows": [...]}) when present.
    let printer_paths = if raw.trim_start().starts_with('{') {
        parse_printer_paths(&raw)
    } else {
        Vec::new()
    };
    let (log, path, dc, pc, mc) = export_backup_vec(&drives, &printer_paths);
    json_ptr(serde_json::json!({
        "log": log, "path": path,
        "drive_count": dc, "printer_count": pc, "monitor_count": mc
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_import_backup(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_import_backup", move || {
    let (drives, printer_rows, log) = import_backup_vec();
    json_ptr(serde_json::json!({
        "drives": drives_to_json(&drives), "printer_rows": printer_rows, "log": log
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_monitor_layout(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_monitor_layout", move || {
    let log = apply_monitor_layout_vec(&parse_monitors(&cstr_to_string(input)));
    json_ptr(log_json(log))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_monitor_layout_file(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_monitor_layout_file", move || {
    let dir = backup_dir();
    let standalone = dir.join("Monitor-Layout.json");
    let text = std::fs::read_to_string(&standalone)
        .or_else(|_| std::fs::read_to_string(backup_file_path()));
    match text {
        Ok(t) => match serde_json::from_str::<serde_json::Value>(&t) {
            Ok(doc) => {
                let monitors = json_array(doc.get("monitors").cloned().unwrap_or(serde_json::Value::Null));
                let log = apply_monitor_layout_vec(&monitors);
                json_ptr(serde_json::json!({ "log": log, "monitors": monitors }))
            }
            Err(e) => json_ptr(serde_json::json!({
                "log": [format!("Monitor layout file is not readable JSON: {e}")],
                "monitors": []
            })),
        },
        Err(_) => json_ptr(serde_json::json!({
            "log": ["No monitor layout saved yet — click Detect Monitors first."],
            "monitors": []
        })),
    }
    })
}

#[no_mangle]
pub extern "C" fn uc_delete_backups(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_delete_backups", move || {
    let (log, deleted) = delete_backups_vec();
    json_ptr(serde_json::json!({ "log": log, "deleted": deleted }))
    })
}

#[no_mangle]
pub extern "C" fn uc_run_sfc(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_run_sfc", move || {
    // SFC runs in its own console window (its output is the
    // point), so there is no exit code to capture here — log
    // the spawn outcome and say so, instead of ignoring it.
    let log = match new_cmd("cmd")
        .context("user tool: SFC (visible cmd /k window)")
        .args(["/c", "start", "cmd", "/k", "sfc", "/scannow"])
        .spawn()
    {
        Ok(child) => vec![
            "Launching sfc /scannow in a new window...".to_string(),
            format!(
                "spawn: sfc launcher pid={} mode=user-visible console (explicitly launched to watch); launcher itself hidden",
                child.id()
            ),
            "SFC runs in that window; its exit code is not captured here.".to_string(),
        ],
        Err(e) => vec![format!("ERROR: could not launch sfc /scannow: {e}")],
    };
    json_ptr(serde_json::json!({ "log": log }))
    })
}

#[no_mangle]
pub extern "C" fn uc_run_dism(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_run_dism", move || {
    let raw = cstr_to_string(input);
    let (args, label) = match serde_json::from_str::<serde_json::Value>(&raw) {
        Ok(v) => {
            let args: Vec<String> = v
                .get("args")
                .and_then(|a| a.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect())
                .unwrap_or_default();
            let label = v
                .get("label")
                .and_then(|x| x.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| args.join(" "));
            (args, label)
        }
        Err(_) => (Vec::new(), raw.clone()),
    };
    let mut cmd_args: Vec<String> = vec!["/c".into(), "start".into(), "cmd".into(), "/k".into(), "DISM.exe".into()];
    cmd_args.extend(args);
    let refs: Vec<&str> = cmd_args.iter().map(|s| s.as_str()).collect();
    let log = match new_cmd("cmd").context("user tool: DISM (visible cmd /k window)").args(&refs).spawn() {
        Ok(child) => vec![
            format!("Launching DISM {label} in a new window..."),
            format!(
                "spawn: DISM launcher pid={} mode=user-visible console (explicitly launched to watch); launcher itself hidden",
                child.id()
            ),
            "DISM runs in that window; its exit code is not captured here.".to_string(),
        ],
        Err(e) => vec![format!("ERROR: could not launch DISM {label}: {e}")],
    };
    json_ptr(serde_json::json!({ "log": log }))
    })
}

#[no_mangle]
pub extern "C" fn uc_clear_display_cache(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_clear_display_cache", move || {
    let mut log: Vec<String> = Vec::new();
    for k in [
        r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Configuration",
        r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Connectivity",
        r"HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\ScaleFactors",
    ] {
        log.push(format!("Deleting {k} ..."));
        let (_, mut lines) = run_logged("reg", &["delete", k, "/f"]);
        log.append(&mut lines);
    }
    log.push("Done. RESTART your PC to finish the display cache reset.".to_string());
    json_ptr(log_json(log))
    })
}

#[no_mangle]
pub extern "C" fn uc_rebuild_icon_cache(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_rebuild_icon_cache", move || {
    let mut log = vec!["Clearing icon cache...".to_string()];
    match new_cmd("ie4uinit.exe").arg("-ClearIconCache").status() {
        Ok(st) => log.push(format!(
            "ie4uinit -ClearIconCache exited {}",
            st.code().map(|c| c.to_string()).unwrap_or_else(|| "?".into())
        )),
        Err(e) => log.push(format!("ie4uinit failed to run: {e}")),
    }
    match new_cmd("taskkill").args(["/IM", "explorer.exe", "/F"]).status() {
        Ok(st) => log.push(format!(
            "taskkill explorer exited {}",
            st.code().map(|c| c.to_string()).unwrap_or_else(|| "?".into())
        )),
        Err(e) => log.push(format!("taskkill failed to run: {e}")),
    }
    std::thread::sleep(Duration::from_secs(2));
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let _ = std::fs::remove_file(format!("{local}\\IconCache.db"));
        if let Ok(entries) = std::fs::read_dir(format!("{local}\\Microsoft\\Windows\\Explorer")) {
            for e in entries.flatten() {
                if e.file_name().to_string_lossy().to_lowercase().starts_with("iconcache") {
                    let _ = std::fs::remove_file(e.path());
                }
            }
        }
    }
    match new_cmd("explorer.exe").spawn() {
        Ok(child) => log.push(format!(
            "Explorer restarted (spawn: explorer.exe pid={} mode={SPAWN_HIDDEN}). Icon cache will rebuild.",
            child.id()
        )),
        Err(e) => log.push(format!(
            "ERROR: Explorer did not restart ({e}) — start explorer.exe manually."
        )),
    }
    json_ptr(log_json(log))
    })
}

#[no_mangle]
pub extern "C" fn uc_reboot(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_reboot", move || {
    let (ok, log) = match new_cmd("shutdown").args(["/r", "/f", "/t", "5"]).spawn() {
        Ok(child) => (true, vec![format!(
            "spawn: shutdown pid={} mode={SPAWN_HIDDEN}",
            child.id()
        )]),
        Err(e) => (false, vec![format!("ERROR: shutdown spawn failed: {e}")]),
    };
    json_ptr(serde_json::json!({ "ok": ok, "log": log }))
    })
}

#[no_mangle]
pub extern "C" fn uc_restart_explorer(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_restart_explorer", move || {
    let log = restart_explorer_vec();
    json_ptr(serde_json::json!({ "ok": true, "log": log }))
    })
}

fn state_value(id: &str) -> Option<bool> {
    match id {
        "forced_shutdown" => Some(is_forced_shutdown()),
        "instant_close_frozen" => Some(is_instant_close_frozen()),
        "welcome_experience_on" => Some(is_welcome_experience_on()),
        "copilot_enabled" => Some(is_copilot_enabled()),
        "classic_context_menu" => Some(is_classic_context_menu()),
        "start_with_windows" => Some(is_start_with_windows()),
        "hide_shortcut_arrows" => Some(is_hide_shortcut_arrows()),
        _ => None,
    }
}

fn apply_toggle_json(
    id: &str,
    on: bool,
    apply: fn(bool) -> bool,
    on_msg: &str,
    off_msg: &str,
    fail_msg: &str,
) -> serde_json::Value {
    let before = state_value(id);
    let ok = apply(on);
    if ok {
        record_intended(&[(id, on)]);
        // Instant close and forced shutdown move together.
        if id == "instant_close_frozen" && on {
            record_intended(&[("forced_shutdown", true)]);
        }
        if id == "forced_shutdown" && !on {
            record_intended(&[("instant_close_frozen", false)]);
        }
    }
    let mut log = Vec::new();
    if ok {
        log.push(if on { on_msg } else { off_msg }.to_string());
    } else {
        log.push(fail_msg.to_string());
    }
    let states = get_states_value();
    // Before/after readback (non-sensitive booleans only), so a
    // toggle that reports success but does not stick is visible
    // in the log without an Audit run.
    log.push(format!(
        "state {id}: before {}, requested {}, readback {}",
        match before {
            Some(true) => "on",
            Some(false) => "off",
            None => "unknown",
        },
        if on { "on" } else { "off" },
        match states.get(id).and_then(|v| v.as_bool()) {
            Some(true) => "on",
            Some(false) => "off",
            None => "unknown",
        }
    ));
    serde_json::json!({ "ok": ok, "log": log, "states": states })
}

#[no_mangle]
pub extern "C" fn uc_apply_forced_shutdown(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_forced_shutdown", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json(
        "forced_shutdown", on,
        apply_forced_shutdown,
        "Forced shutdown ON: Windows will end open apps itself after about 2 seconds instead of showing the \"apps are preventing shutdown\" warning.",
        "Forced shutdown OFF: Windows will show the \"apps are preventing shutdown\" warning again.",
        "Failed to change the forced-shutdown setting — the toggle was left unchanged.",
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_instant_close_frozen(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_instant_close_frozen", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json(
        "instant_close_frozen", on,
        apply_instant_close_frozen,
        "Instant close ON: a not-responding app is ended after about 1 second (HungAppTimeout, WaitToKillAppTimeout and service timeout all 1000 ms) instead of Windows waiting ~5–20 seconds.",
        "Instant close OFF: frozen-app and shutdown timeouts restored to Windows defaults.",
        "Failed to change the instant-close setting — the toggle was left unchanged.",
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_welcome_experience(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_welcome_experience", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json(
        "welcome_experience_on", on,
        apply_welcome_experience,
        "Windows welcome experience ON: the post-update setup screen may appear again.",
        "Windows welcome experience OFF: the post-update setup screen is suppressed.",
        "Failed to change the welcome-experience setting — the toggle was left unchanged.",
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_show_all_tray_icons(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_show_all_tray_icons", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    let (applied, mut log) = apply_show_all_tray_icons(on);
    if applied {
        record_intended(&[("show_all_tray_icons", on)]);
    }
    let verify = verify_tray_json(on);
    // Partial promotion (some entries unwritable) is success
    // with an honest report, not all-or-nothing failure; the
    // strict per-check verdicts still ride along for Audit.
    let ok = applied;
    log.push(if ok {
        if on {
            "Show all tray icons ON: EnableAutoTray=0 and per-app icons promoted (see counts above).".to_string()
        } else {
            "Show all tray icons OFF: auto-hide restored and per-app promotion cleared.".to_string()
        }
    } else {
        "Tray-icons change did not fully verify — see the checks.".to_string()
    });
    json_ptr(serde_json::json!({
        "ok": ok,
        "checks": verify["checks"],
        "log": log,
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_copilot_enabled(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_copilot_enabled", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json(
        "copilot_enabled", on,
        apply_copilot_enabled,
        "Microsoft Copilot ON: policy cleared.",
        "Microsoft Copilot OFF: policy set.",
        "Failed to change the Copilot setting — the toggle was left unchanged.",
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_classic_context_menu(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_classic_context_menu", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json(
        "classic_context_menu", on,
        apply_classic_context_menu,
        "Classic context menu ON: right-click shows the full menu, no Shift needed (after Explorer restarts).",
        "Classic context menu OFF: the Windows 11 menu is back, full menu under Show more options (after Explorer restarts).",
        "Failed to change the context-menu setting — the toggle was left unchanged.",
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_start_with_windows(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_start_with_windows", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json("start_with_windows", on, apply_start_with_windows,
        "Start with Windows ON: Utility Closet will boot minimized to the tray.",
        "Start with Windows OFF: no longer starts at sign-in.",
        "Failed to change the start-with-Windows setting — the toggle was left unchanged."))
    })
}
#[no_mangle]
pub extern "C" fn uc_apply_close_to_tray(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_close_to_tray", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json("close_to_tray", on, apply_close_to_tray,
        "Close minimizes to tray ON: X hides the window; right-click the tray icon to Open or Quit.",
        "Close minimizes to tray OFF: X quits normally.",
        "Failed to change the close-to-tray setting."))
    })
}
#[no_mangle]
pub extern "C" fn uc_apply_hide_shortcut_arrows(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_hide_shortcut_arrows", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(apply_toggle_json("hide_shortcut_arrows", on, apply_hide_shortcut_arrows,
        "Shortcut arrows hidden (after Explorer restarts).",
        "Shortcut arrows restored (after Explorer restarts).",
        "Failed to change the shortcut-arrow setting — the toggle was left unchanged."))
    })
}
#[no_mangle]
pub extern "C" fn uc_tray_start(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_tray_start", move || {
    let v: serde_json::Value = serde_json::from_str(&cstr_to_string(input)).unwrap_or_default();
    let close = v.get("close_to_tray").and_then(|x| x.as_bool()).unwrap_or(false);
    let hide = v.get("hide").and_then(|x| x.as_bool()).unwrap_or(false);
    ffi_guard("uc_tray_start", || {
    let ok = tray_win::start(close, hide);
    serde_json::json!({"ok": ok, "log": [if ok {"Tray icon active (right-click: Open / Quit). Close intercept installed on the main window."} else {"Tray icon started but the close intercept could not be installed on the main window — X may quit instead of hiding."}]})
    })
    })
}
#[no_mangle]
pub extern "C" fn uc_single_instance(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_single_instance", move || {
    let v: serde_json::Value = serde_json::from_str(&cstr_to_string(input)).unwrap_or_default();
    let tray = v.get("tray").and_then(|x| x.as_bool()).unwrap_or(false);
    json_ptr(serde_json::json!({"first": tray_win::claim_single_instance(tray)}))
    })
}
#[no_mangle]
pub extern "C" fn uc_tray_poll(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_tray_poll", move || {
    // Re-assert the close intercept: if it never landed or was
    // replaced, this heals it within one poll (700 ms).
    if TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst) {
        tray_win::ensure_subclass();
    }
    let ev = TRAY_EVENT.swap(0, std::sync::atomic::Ordering::SeqCst);
    json_ptr(serde_json::json!({
        "event": match ev {1=>"open",2=>"quit",_=>""},
        "log": [],
        "window_visible": tray_win::window_visible(),
        "foreground_fullscreen": tray_win::foreground_fullscreen(),
    }))
    })
}
#[no_mangle]
pub extern "C" fn uc_export_logs_downloads(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_export_logs_downloads", move || {
    match write_diagnostic_bundle("manual-export",
        "Export logs to Downloads pressed on the Log page", true) {
        Some(path) => json_ptr(serde_json::json!({
            "ok": true,
            "path": path.to_string_lossy(),
            "name": path.file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default(),
            "log": [format!(
                "Diagnostics exported to Downloads: {}",
                path.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default())],
        })),
        None => json_ptr(serde_json::json!({
            "ok": false,
            "log": ["ERROR: could not write diagnostics to Downloads"],
        })),
    }
    })
}
#[no_mangle]
pub extern "C" fn uc_watch_tray(_input: *const c_char) -> *mut c_char {
    ffi_guard("uc_watch_tray", watch_tray_json)
}
#[no_mangle]
pub extern "C" fn uc_uninstall_copilot_app(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_uninstall_copilot_app", move || {
    let message = uninstall_copilot_app();
    json_ptr(serde_json::json!({ "message": message, "still_present": copilot_still_present() }))
    })
}

#[no_mangle]
pub extern "C" fn uc_install_copilot_app(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_install_copilot_app", move || {
    let message = install_copilot_app();
    json_ptr(serde_json::json!({ "message": message }))
    })
}

#[no_mangle]
pub extern "C" fn uc_unpin_copilot_from_taskbar(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_unpin_copilot_from_taskbar", move || {
    json_ptr(serde_json::json!({ "removed": unpin_copilot_from_taskbar() }))
    })
}

#[no_mangle]
pub extern "C" fn uc_repin_copilot_to_taskbar(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_repin_copilot_to_taskbar", move || {
    json_ptr(serde_json::json!({ "result": repin_copilot_to_taskbar() }))
    })
}

#[no_mangle]
pub extern "C" fn uc_verify_copilot(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_verify_copilot", move || {
    let on = parse_bool_input(&cstr_to_string(input));
    json_ptr(verify_copilot_json(on))
    })
}

#[no_mangle]
pub extern "C" fn uc_launch_copilot(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_launch_copilot", move || {
    json_ptr(serde_json::json!({ "launched": launch_copilot() }))
    })
}

#[no_mangle]
pub extern "C" fn uc_reset_defaults(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_reset_defaults", move || {
    let (log, states, explorer_restart_needed) = reset_defaults_vec();
    json_ptr(serde_json::json!({
        "log": log, "states": states, "explorer_restart_needed": explorer_restart_needed
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_audit_annoyances(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_audit_annoyances", move || {
    let fallback = serde_json::from_str::<serde_json::Value>(&cstr_to_string(input))
        .unwrap_or_else(|_| serde_json::json!({}));
    ffi_guard("uc_audit_annoyances", || audit_annoyances_json(&fallback))
    })
}

#[no_mangle]
pub extern "C" fn uc_check_update(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_check_update", move || {
    // Single source of truth is the UI's displayed version, passed in
    // by Dart. Fall back to the Rust const only if Dart sends nothing,
    // so a missed Rust bump can never again report a same-version
    // update (v1.1.1 bug: Rust was still 1.1.0 while Dart was 1.1.1).
    let text = cstr_to_string(input);
    let parsed = serde_json::from_str::<serde_json::Value>(&text).ok();
    let current = parsed
        .as_ref()
        .and_then(|v| v.get("current_version").and_then(|x| x.as_str()).map(|s| s.to_string()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| APP_VERSION.to_string());
    let manual = parsed
        .as_ref()
        .and_then(|v| v.get("manual").and_then(|x| x.as_bool()))
        .unwrap_or(false);
    json_ptr(check_update_value(&current, manual))
    })
}

#[no_mangle]
/// Warn-only pre-update probe (free disk + clock skew vs
/// GitHub's Date header). Dart logs the result and installs
/// regardless; this never blocks an update.
#[no_mangle]
pub extern "C" fn uc_update_preflight(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_update_preflight", move || {
        let parsed = serde_json::from_str::<serde_json::Value>(
            &cstr_to_string(input)).ok();
        let epoch = parsed.as_ref()
            .and_then(|v| v.get("github_date_epoch"))
            .and_then(|x| x.as_i64());
        json_ptr(update_preflight_value(epoch))
    })
}

#[no_mangle]
pub extern "C" fn uc_open_backup_folder(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_open_backup_folder", move || {
    let dir = backup_dir();
    let created = std::fs::create_dir_all(&dir).is_ok();
    let (ok, pid) = if created {
        match new_cmd("explorer.exe").arg(dir.clone()).spawn() {
            Ok(child) => (true, Some(child.id())),
            Err(_) => (false, None),
        }
    } else {
        (false, None)
    };
    json_ptr(serde_json::json!({ "ok": ok, "path": dir.to_string_lossy(), "pid": pid }))
    })
}

#[no_mangle]
pub extern "C" fn uc_dismiss_update(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_dismiss_update", move || {
    // Dismisses the post-update changelog note only. It never
    // blocks an automatic update.
    let text = cstr_to_string(input);
    let fingerprint = serde_json::from_str::<serde_json::Value>(&text)
        .ok()
        .and_then(|v| v.get("fingerprint").and_then(|x| x.as_str()).map(|s| s.to_string()))
        .unwrap_or_default();
    let path = update_state_path();
    let mut state = load_update_state_from(&path);
    state.changelog_dismissed_fingerprint = fingerprint;
    let ok = save_update_state_to(&path, &state);
    json_ptr(serde_json::json!({ "ok": ok }))
    })
}

#[no_mangle]
pub extern "C" fn uc_record_pending_update(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_record_pending_update", move || {
    // Called after state is flushed, immediately before the
    // installer helper launches. Records what is about to be
    // installed plus the current build's marker, so the next
    // launch can prove (or refute) that it landed.
    let text = cstr_to_string(input);
    let v = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
    let get = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string();
    // A stale outcome from an earlier update must never
    // judge this one; the helper writes a fresh one.
    let _ = std::fs::remove_file(update_outcome_path());
    let path = update_state_path();
    let mut state = load_update_state_from(&path);
    record_pending(
        &mut state,
        &get("fingerprint"),
        &get("version"),
        &get("notes"),
        &installed_marker(),
        &rollback_backup_path().to_string_lossy(),
    );
    let ok = save_update_state_to(&path, &state);
    json_ptr(serde_json::json!({ "ok": ok }))
    })
}

#[no_mangle]
pub extern "C" fn uc_reconcile_update(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_reconcile_update", move || {
    // Called synchronously from Dart's main() after the
    // single-instance claim, before runApp, so a crash anywhere in
    // startup still counts as the unproven first launch. Once per
    // process (see reconcile_once). On a crash-on-first-launch
    // verdict this spawns the native rollback helper (a temp
    // copy of the app, hidden, no batch file) itself and reports
    // "rollback" + spawned=true + pid/mode; Dart then exits and
    // the helper restores the backup and relaunches the old
    // build. If the backup is missing or the helper cannot
    // spawn, spawned=false and Dart keeps running this build
    // (pending already cleared, build blocked for up to 24 h)
    // rather than stranding the user with nothing.
    let text = cstr_to_string(input);
    let v = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
    let current = v
        .get("current_version")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(APP_VERSION)
        .to_string();
    let relaunch_tray = v
        .get("relaunch_tray")
        .and_then(|x| x.as_bool())
        .unwrap_or(false);
    match reconcile_once(&current) {
        ReconcileAction::AwaitingProof => {
            json_ptr(serde_json::json!({ "action": "awaiting_proof" }))
        }
        ReconcileAction::RollbackCrash { backup_path, version } => {
            let backup = if backup_path.is_empty() {
                rollback_backup_path()
            } else {
                PathBuf::from(&backup_path)
            };
            let current_exe = std::env::current_exe()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            let cfg = helper_config(
                "rollback",
                "",
                true,
                &version,
                &current_exe,
                &backup.to_string_lossy(),
                relaunch_tray,
            );
            let (spawned, pid, mode) =
                if backup.join("utility_closet_flutter.exe").exists() {
                    match spawn_update_helper(&cfg) {
                        Ok((pid, mode)) => (true, Some(pid), mode),
                        Err(e) => {
                            disk_log(&format!("rollback helper spawn failed: {e}"));
                            (false, None, SPAWN_HIDDEN)
                        }
                    }
                } else {
                    (false, None, SPAWN_HIDDEN)
                };
            json_ptr(serde_json::json!({
                "action": "rollback",
                "spawned": spawned,
                "version": version,
                "pid": pid,
                "mode": mode,
            }))
        }
        ReconcileAction::None => {
            json_ptr(serde_json::json!({ "action": "none" }))
        }
    }
    })
}

#[no_mangle]
pub extern "C" fn uc_prove_first_launch(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_prove_first_launch", move || {
    // Called once startup has completed on a landed build: record
    // the fingerprint, arm the changelog, clear any failed block,
    // and delete the rollback backup — it has done its job.
    let text = cstr_to_string(input);
    let current = serde_json::from_str::<serde_json::Value>(&text)
        .ok()
        .and_then(|v| v.get("current_version").and_then(|x| x.as_str()).map(|s| s.to_string()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| APP_VERSION.to_string());
    let path = update_state_path();
    let mut state = load_update_state_from(&path);
    let backup = if state.pending_backup_path.is_empty() {
        rollback_backup_path()
    } else {
        PathBuf::from(&state.pending_backup_path)
    };
    let (outcome, outcome_text) = read_update_outcome();
    let marker = installed_marker();
    let pending_fp = short_fingerprint(&state.pending_fingerprint);
    let proven = prove_first_launch(&mut state, &current, &marker, outcome);
    if proven {
        // One line, on the proven transition only.
        disk_log(&format!(
            "update proof: first launch proven v{current} \
             marker={marker:?} pending_fp={pending_fp} \
             outcome={} failed_count_now={}",
            if outcome_text.is_empty() { "none" } else { &outcome_text },
            state.failed_count,
        ));
        save_update_state_to(&path, &state);
        let _ = std::fs::remove_dir_all(&backup);
        let _ = std::fs::remove_file(update_outcome_path());
    }
    json_ptr(serde_json::json!({
        "ok": proven,
        "changelog": changelog_value(&state, &current),
        "last_result": state.last_result,
        "failed_count": state.failed_count,
        "failed_blocked_until": state.failed_blocked_until,
        "failed_fingerprint": state.failed_fingerprint,
    }))
    })
}

#[no_mangle]
pub extern "C" fn uc_update_state(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_update_state", move || {
    // Startup diagnostics + changelog. Reconcile already ran in
    // main() (once per process); this only reports, so a build
    // still owing first-launch proof is never mistaken for a
    // crashed second start.
    let text = cstr_to_string(input);
    let current = serde_json::from_str::<serde_json::Value>(&text)
        .ok()
        .and_then(|v| v.get("current_version").and_then(|x| x.as_str()).map(|s| s.to_string()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| APP_VERSION.to_string());
    let _ = reconcile_once(&current);
    let path = update_state_path();
    let mut state = load_update_state_from(&path);
    // last_result is consumed on read for the same reason: one
    // startup log line per result, never a replayed failure.
    let last_result = std::mem::take(&mut state.last_result);
    if !last_result.is_empty() {
        save_update_state_to(&path, &state);
    }
    // Consumed on read: the helper result is logged once, on
    // the first start that sees it, never replayed as a current
    // failure at every later start.
    let result_path = update_state_path()
        .parent()
        .map(|d| d.join("update-result.txt"));
    let result_file = result_path
        .as_ref()
        .and_then(|f| std::fs::read_to_string(f).ok())
        .map(|t| t.trim().to_string())
        .unwrap_or_default();
    if !result_file.is_empty() {
        if let Some(f) = &result_path {
            let _ = std::fs::remove_file(f);
        }
    }
    disk_log(&format!(
        "startup: UtilityCloset v{current} marker={:?} fingerprint={} awaiting_proof={} autostart_shortcut={} legacy_run={} tray_active={} log=%APPDATA%\\UtilityCloset\\utilitycloset.log",
        installed_marker(),
        if state.installed_fingerprint.is_empty() { "unknown".into() }
            else { state.installed_fingerprint.chars().take(80).collect::<String>() },
        !state.pending_fingerprint.is_empty() && !state.pending_proven && state.pending_attempts >= 1,
        is_start_with_windows(),
        reg_sz(RUN_KEY, "UtilityCloset").is_some(),
        TRAY_ACTIVE.load(std::sync::atomic::Ordering::SeqCst)));
    json_ptr(serde_json::json!({
        "changelog": changelog_value(&state, &current),
        "last_result": last_result,
        "helper_result": result_file,
        "installed_marker": installed_marker(),
        "autostart_shortcut": is_start_with_windows(),
        "installed_fingerprint": state.installed_fingerprint,
        "awaiting_proof": !state.pending_fingerprint.is_empty()
            && !state.pending_proven
            && state.pending_attempts >= 1,
        // Persisted failed-install pause, so the heartbeat can
        // name it before (or without) a GitHub check.
        "failed_count": state.failed_count,
        "failed_blocked_until": state.failed_blocked_until,
        "failed_fingerprint": state.failed_fingerprint,
    }))
    })
}


// ---- Delta updates (patched 2026-12-31) ----
// Dart downloads the manifest/delta; planning (hashing the
// cached previous installer) and reconstruction live here.
// Any failure returns ok:false and Dart falls back to the
// full download; nothing partial is ever staged.

fn delta_plan_value(v: &serde_json::Value) -> serde_json::Value {
    let get = |k: &str| {
        v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    let manifest = v.get("manifest").cloned().unwrap_or_default();
    match delta::plan(
        &manifest,
        &get("app"),
        &get("version"),
        &get("platform"),
        &get("asset_name"),
        &get("full_sha256"),
        v.get("full_size").and_then(|x| x.as_u64()).unwrap_or(0),
        std::path::Path::new(&get("cache_dir")),
        &get("cache_prefix"),
    ) {
        Ok(plan) => serde_json::json!({
            "ok": true,
            "from_path": plan.from_path.to_string_lossy(),
            "from_sha256": plan.from_sha256,
            "delta_asset": plan.delta_asset,
            "delta_sha256": plan.delta_sha256,
            "delta_size": plan.delta_size,
        }),
        Err(e) => serde_json::json!({ "ok": false, "error": e }),
    }
}

fn delta_apply_value(v: &serde_json::Value) -> serde_json::Value {
    let get = |k: &str| {
        v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    let fail = |e: String| serde_json::json!({ "ok": false, "error": e });
    let plan = delta::DeltaPlan {
        from_path: PathBuf::from(get("from_path")),
        from_sha256: get("from_sha256"),
        delta_asset: get("delta_asset"),
        delta_sha256: get("delta_sha256"),
        delta_size: v.get("delta_size")
            .and_then(|x| x.as_u64()).unwrap_or(0),
    };
    let from_bytes = match std::fs::read(&plan.from_path) {
        Ok(b) => b,
        Err(e) => return fail(format!("cached installer unreadable: {e}")),
    };
    let delta_bytes = match std::fs::read(get("delta_path")) {
        Ok(b) => b,
        Err(e) => return fail(format!("delta unreadable: {e}")),
    };
    let bytes = match delta::reconstruct(
        &from_bytes,
        &delta_bytes,
        &plan,
        &get("full_sha256"),
        v.get("full_size").and_then(|x| x.as_u64()).unwrap_or(0),
    ) {
        Ok(b) => b,
        Err(e) => return fail(e),
    };
    // Stage via .part + rename; out_path may be the cached
    // installer itself (same-version patch), whose bytes are
    // already in memory, and a failed write leaves it intact.
    let out = PathBuf::from(get("out_path"));
    let part = out.with_extension("part");
    if let Err(e) = std::fs::write(&part, &bytes) {
        return fail(format!("reconstructed write failed: {e}"));
    }
    // Windows rename cannot replace an existing file.
    let _ = std::fs::remove_file(&out);
    if let Err(e) = std::fs::rename(&part, &out) {
        return fail(format!("reconstructed rename failed: {e}"));
    }
    serde_json::json!({ "ok": true, "bytes": bytes.len() })
}

#[no_mangle]
pub extern "C" fn uc_delta_plan(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_delta_plan", move || {
        let v = serde_json::from_str::<serde_json::Value>(
            &cstr_to_string(input)).unwrap_or_default();
        json_ptr(delta_plan_value(&v))
    })
}

#[no_mangle]
pub extern "C" fn uc_apply_delta(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_apply_delta", move || {
        let v = serde_json::from_str::<serde_json::Value>(
            &cstr_to_string(input)).unwrap_or_default();
        json_ptr(delta_apply_value(&v))
    })
}

#[no_mangle]
pub extern "C" fn uc_verify_download(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_verify_download", move || {
    let text = cstr_to_string(input);
    let v = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
    let get = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string();
    let size = v.get("asset_size").and_then(|x| x.as_u64()).unwrap_or(0);
    json_ptr(verify_download(
        std::path::Path::new(&get("path")),
        &get("asset_name"),
        size,
        &get("asset_digest"),
    ))
    })
}

#[no_mangle]
pub extern "C" fn uc_launch_installer(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_launch_installer", move || {
    // Input: {"path": installer, "fingerprint": ..., "silent": bool,
    // "version": "1.2.6", "relaunch_tray": bool}
    // Do NOT run the installer directly: it would try to replace the
    // running app exe while it is still locked, and the app exits
    // immediately after this call. The native helper (a temp copy
    // of the app, spawned hidden — no batch file) waits for exit,
    // backs up the install, installs (silently for automatic
    // updates, with NO interactive fallback; interactively only
    // for an explicit manual install), proves the new build via
    // its version marker, rolls back on failure, and relaunches
    // preserving tray-hidden state.
    let text = cstr_to_string(input);
    let v = serde_json::from_str::<serde_json::Value>(&text).unwrap_or_default();
    let path = v
        .get("path")
        .and_then(|x| x.as_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| parse_name_input(&text));
    let silent = v.get("silent").and_then(|x| x.as_bool()).unwrap_or(false);
    let version = v.get("version").and_then(|x| x.as_str()).unwrap_or("").to_string();
    let relaunch_tray = v.get("relaunch_tray").and_then(|x| x.as_bool()).unwrap_or(false);
    let current_exe = std::env::current_exe()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let cfg = helper_config(
        "update",
        &path,
        silent,
        &version,
        &current_exe,
        &rollback_backup_path().to_string_lossy(),
        relaunch_tray,
    );
    match spawn_update_helper(&cfg) {
        Ok((pid, mode)) => json_ptr(serde_json::json!({
            "ok": true, "path": path, "silent": silent,
            "pid": pid, "mode": format!("{mode} native helper (no batch)"),
        })),
        Err(e) => {
            disk_log(&format!("update helper spawn failed: {e}"));
            json_ptr(serde_json::json!({
                "ok": false, "path": path, "silent": silent,
                "pid": null, "mode": SPAWN_HIDDEN, "error": e,
            }))
        }
    }
    })
}

/// Entry point for the temp-copy helper process
/// (--update-helper <config.json>, routed here by Dart's
/// main()). Input: {"config_path": ...}.
#[no_mangle]
pub extern "C" fn uc_run_update_helper(input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_run_update_helper", move || {
    let text = cstr_to_string(input);
    let config_path = serde_json::from_str::<serde_json::Value>(&text)
        .ok()
        .and_then(|v| {
            v.get("config_path")
                .and_then(|x| x.as_str())
                .map(|s| s.to_string())
        })
        .unwrap_or_else(|| parse_name_input(&text));
    let cfg: Option<HelperConfig> = std::fs::read_to_string(&config_path)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok());
    match cfg {
        Some(cfg) => json_ptr(run_update_helper(&cfg)),
        None => json_ptr(serde_json::json!({
            "ok": false,
            "log": [format!("ERROR: helper config unreadable: {config_path}")],
        })),
    }
    })
}

/// GPU name + driver for the diagnostics log. The PowerShell
/// spawn is hidden (CREATE_NO_WINDOW via new_cmd) — Dart
/// cannot request that flag, so this probe lives here instead
/// of flashing a console from Dart. Returns the spawn pid/mode
/// for the log line.
#[no_mangle]
pub extern "C" fn uc_gpu_info(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_gpu_info", move || {
    let script = "Get-CimInstance Win32_VideoController | ForEach-Object { \"$($_.Name) driver=$($_.DriverVersion)\" }";
    let spawned = new_cmd("powershell")
        .context("diagnostic: GPU probe")
        .args(["-NoProfile", "-NonInteractive", "-Command", script])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn();
    match spawned {
        Ok(child) => {
            let pid = child.id();
            match child.wait_with_output() {
                Ok(out) => {
                    let lines: Vec<String> = String::from_utf8_lossy(&out.stdout)
                        .lines()
                        .map(|l| l.trim().to_string())
                        .filter(|l| !l.is_empty())
                        .collect();
                    json_ptr(serde_json::json!({
                        "ok": out.status.success() && !lines.is_empty(),
                        "lines": lines,
                        "exit_code": out.status.code(),
                        "pid": pid,
                        "mode": SPAWN_HIDDEN,
                    }))
                }
                Err(e) => json_ptr(serde_json::json!({
                    "ok": false, "lines": [], "exit_code": null,
                    "pid": pid, "mode": SPAWN_HIDDEN, "error": e.to_string(),
                })),
            }
        }
        Err(e) => json_ptr(serde_json::json!({
            "ok": false, "lines": [], "exit_code": null,
            "pid": null, "mode": SPAWN_HIDDEN, "error": e.to_string(),
        })),
    }
    })
}

/// Real Downloads folder (SHGetKnownFolderPath on Windows) —
/// no reg.exe spawn from Dart, which cannot request
/// CREATE_NO_WINDOW.
#[no_mangle]
pub extern "C" fn uc_downloads_dir(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_downloads_dir", move || {
    json_ptr(serde_json::json!({
        "path": downloads_dir().to_string_lossy(),
    }))
    })
}

/// Real Documents folder (Shell Folders Personal, following
/// OneDrive redirection) — where Launching Reality publishes
/// its fleet state for the background-check deferral.
#[no_mangle]
pub extern "C" fn uc_documents_dir(_input: *const c_char) -> *mut c_char {
    ffi_guard_ptr("uc_documents_dir", move || {
    json_ptr(serde_json::json!({
        "path": documents_dir().to_string_lossy(),
    }))
    })
}

// ---------------------------------------------------------------------------
// Tests — pure functions only; no Windows binaries are invoked except
// get_states(), which degrades to safe defaults on Linux.
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]

    #[test]
    fn native_registry_query_text_shape() {
        // Parsers consume reg.exe-shaped text; the native layer
        // must keep producing it (header, typed value lines).
        assert_eq!(reg_type_name(4), "REG_DWORD");
        assert_eq!(reg_data_text(4, &1u32.to_le_bytes()), "0x1");
        assert_eq!(reg_full_path(r"HKCU\Control Panel\NotifyIconSettings"),
            r"HKEY_CURRENT_USER\Control Panel\NotifyIconSettings");
        #[cfg(not(windows))]
        assert!(reg_query_text(r"HKCU\X", Some("Y"), false).is_err());
    }

    #[test]
    fn tray_checks_match_requested_state() {
        assert!(tray_checks(true, true, 12, 12).iter().all(|(_, ok, _)| *ok));
        assert!(tray_checks(false, false, 12, 0).iter().all(|(_, ok, _)| *ok));
        let c = tray_checks(true, true, 12, 9);
        assert!(c[0].1 && !c[1].1);
        // Zero entries found must fail, never vacuously pass.
        let z = tray_checks(true, true, 0, 0);
        assert!(!z[1].1, "{}", z[1].2);
        // Off restores prior values; promoted leftovers are fine.
        assert!(tray_checks(false, false, 12, 3).iter().all(|(_, ok, _)| *ok));
    }

    #[test]
    fn tray_entry_names_counts_every_registered_icon() {
        // Realistic `reg query "HKCU\Control Panel\NotifyIconSettings"`
        // output: parent key, blank line, one line per entry.
        let text = "HKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\123456789\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\987654321\r\n";
        assert_eq!(parse_tray_entry_names(text), vec!["123456789", "987654321"]);
    }

    #[test]
    fn audit_intended_parse_and_item_verdict() {
        let m = parse_intended_text("Count=0\nIntendedClassicContextMenu=1\nIntendedCopilotEnabled=0\nJunk=1\n");
        assert_eq!(m.get("classic_context_menu"), Some(&true));
        assert_eq!(m.get("copilot_enabled"), Some(&false));
        assert_eq!(m.len(), 2);
        let pass = audit_item("x", "X", true, true, vec![check("a", true, "ok".into())]);
        assert_eq!(pass["ok"], true);
        let drift = audit_item("x", "X", true, false, vec![check("a", false, "reset".into())]);
        assert_eq!(drift["ok"], false);
        assert_eq!(drift["status"], "drift");
        // Primary switch holds, secondary missing: older/weaker apply.
        let weaker = audit_item("x", "X", true, true,
            vec![check("primary", true, "on".into()), check("secondary", false, "missing".into())]);
        assert_eq!(weaker["status"], "weaker");
        assert_eq!(pass["status"], "pass");
        assert_eq!(drift["intended"], true);
    }

    #[test]
    fn svc_timeout_lower_is_stronger_not_weaker() {
        // Regression: 1000 left over from instant-close previously
        // being on flagged WEAKER when intended off (expected 5000).
        assert!(svc_timeout_ok(Some("1000"), false));
        assert!(svc_timeout_ok(Some("5000"), false));
        assert!(!svc_timeout_ok(Some("20000"), false));
        assert!(svc_timeout_ok(Some("1000"), true));
        assert!(svc_timeout_ok(Some("500"), true));
        assert!(!svc_timeout_ok(Some("5000"), true));
        // Missing = Windows default 5000.
        assert!(svc_timeout_ok(None, false));
        assert!(!svc_timeout_ok(None, true));
        assert!(!svc_timeout_ok(Some("junk"), false));
        assert!(!svc_timeout_ok(Some("0"), false));
    }

    #[test]
    fn intended_keys_include_new_toggles() {
        let m = parse_intended_text("IntendedPrintScreenSnipping=1\nIntendedHideShortcutArrows=1\n");
        assert_eq!(m.get("print_screen_snipping"), None); // removed toggle: orphan key ignored
        assert_eq!(m.get("hide_shortcut_arrows"), Some(&true));
    }

    #[test]
    fn copilot_checks_match_requested_state() {
        assert!(copilot_checks(true, true, true, true).iter().all(|(_, ok, _)| *ok));
        assert!(copilot_checks(false, false, false, false).iter().all(|(_, ok, _)| *ok));
        // App still present after turning off: only the App check fails.
        let c = copilot_checks(false, false, true, false);
        assert!(c[0].1 && !c[1].1 && c[2].1);
        // Pin missing after turning on: only the pin check fails.
        let c = copilot_checks(true, true, true, false);
        assert!(c[0].1 && c[1].1 && !c[2].1);
    }

    #[test]
    fn sanitize_location_name_replaces_forbidden_chars() {
        assert_eq!(sanitize_location_name(r"\\SRV\share"), "__SRV_share");
        assert_eq!(sanitize_location_name("a/b:c*d?e\"f<g>h|i"), "a_b_c_d_e_f_g_h_i");
        assert_eq!(sanitize_location_name("  My Share  "), "My Share");
        assert_eq!(sanitize_location_name("///"), "___"); // non-empty after replace, so no fallback
        assert_eq!(sanitize_location_name("   "), "Network Location"); // empty after trim
        assert_eq!(sanitize_location_name(""), "Network Location");
    }

    #[test]
    fn parse_ver_handles_tags_and_junk() {
        assert_eq!(parse_ver("v1.0.23"), (1, 0, 23));
        assert_eq!(parse_ver("1.1.0"), (1, 1, 0));
        assert_eq!(parse_ver("v2"), (2, 0, 0));
        assert_eq!(parse_ver(""), (0, 0, 0));
        assert_eq!(parse_ver("v1.x.3"), (1, 0, 3));
        assert!(parse_ver("1.1.0") > parse_ver("1.0.23"));
    }

    #[test]
    fn config_round_trip_and_legacy_letter_fallback() {
        let drives = vec![
            DriveRow::drive("X".into(), r"\\SERVER\share".into()),
            DriveRow::location("Media".into(), r"\\SERVER\media".into()),
        ];
        let text = serialize_config(&drives);
        assert!(text.starts_with("Count=2\n"));
        assert!(text.contains("Kind1=location\n"));
        assert_eq!(parse_config_text(&text), drives);
        // Pre-1.0.12 config: Letter{i}, no Kind, no Label.
        let legacy = "Count=1\nLetter0=Y\nPath0=\\\\OLD\\data\n";
        let parsed = parse_config_text(legacy);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].kind, "drive");
        assert_eq!(parsed[0].label, "Y");
        assert_eq!(parsed[0].path, r"\\OLD\data");
        // Count is capped at MAX_DRIVES.
        let mut big = String::from("Count=20\n");
        for i in 0..20 {
            big.push_str(&format!("Label{i}=Z\nPath{i}=\\\\S\\{i}\n"));
        }
        assert_eq!(parse_config_text(&big).len(), MAX_DRIVES);
    }

    #[test]
    fn normalized_letter_rules() {
        assert_eq!(normalized_letter("x:"), Some("X".to_string()));
        assert_eq!(normalized_letter(" X "), Some("X".to_string()));
        assert_eq!(normalized_letter("XY"), None);
        assert_eq!(normalized_letter(""), None);
        assert_eq!(normalized_letter("1"), None);
    }

    #[test]
    fn backup_and_monitor_layout_json_shapes() {
        let monitors = vec![serde_json::json!({
            "device": r"\\.\DISPLAY1", "primary": true, "x": 0, "y": 0,
            "width": 2560, "height": 1440, "bits": 32, "orientation": 0, "refresh": 165
        })];
        let layout = monitor_layout_doc(&monitors);
        assert_eq!(layout["format"], "UtilityClosetMonitorLayout");
        assert_eq!(layout["version"], 1);
        assert_eq!(layout["monitors"][0]["refresh"], 165);
        let doc = backup_doc(vec![], vec![], monitors.clone(), vec![]);
        assert_eq!(doc["format"], "UtilityClosetBackup");
        assert_eq!(doc["version"], 1);
        assert_eq!(doc["app_version"], APP_VERSION);
        assert_eq!(doc["monitors"][0]["device"], r"\\.\DISPLAY1");
        // Summary lines match the egui format.
        let summary = monitor_summary(&monitors);
        assert!(summary.contains(r"\\.\DISPLAY1 — 2560x1440 at (0, 0) (primary), 165 Hz"));
    }

    #[test]
    fn apply_monitor_script_carries_cds_set_primary_and_fields() {
        let monitors = vec![serde_json::json!({
            "device": r"\\.\DISPLAY1", "primary": true, "x": 0, "y": 0,
            "width": 1920, "height": 1080, "bits": 32, "orientation": 1, "refresh": 60
        })];
        let script = build_apply_monitor_script(&monitors);
        assert!(script.contains("ChangeDisplaySettingsEx"));
        assert!(script.contains("0x10")); // CDS_SET_PRIMARY
        assert!(script.contains("0x40000")); // bits
        assert!(script.contains("0x80")); // orientation
        assert!(script.contains("0x400000")); // refresh
        assert!(script.contains("ChangeDisplaySettings([IntPtr]::Zero, 0)"));
    }

    #[test]
    fn parse_drives_and_bool_inputs_are_flexible() {
        let drives = parse_drives(r#"{"drives":[{"kind":"location","label":"Media","path":"\\\\S\\m"}]}"#);
        assert_eq!(drives.len(), 1);
        assert!(drives[0].is_location());
        assert!(parse_bool_input("true"));
        assert!(parse_bool_input(r#"{"on":false}"#) == false);
        assert!(!parse_bool_input(""));
        assert_eq!(parse_name_input(r#""Foo Printer""#), "Foo Printer");
        assert_eq!(parse_name_input(r"\\SERVER\Printer"), r"\\SERVER\Printer"); // plain passthrough
        assert_eq!(parse_name_input(r#"{"name":"Foo"}"#), "Foo");
    }

#[test]
    fn update_fingerprint_and_decision_matrix() {
        let fp = asset_fingerprint("UtilityCloset-Setup-v1.2.0.exe", 123, "2026-12-17T00:00:00Z", "sha256:abc");
        assert_eq!(fp, "UtilityCloset-Setup-v1.2.0.exe|123|2026-12-17T00:00:00Z|sha256:abc");
        assert_eq!(fingerprint_version(&fp).as_deref(), Some("1.2.0"));
        assert_eq!(fingerprint_version("junk"), None);
        let mut st = UpdateState { installed_fingerprint: fp.clone(), ..Default::default() };
        // Same version, same asset: up to date. Re-uploaded asset: patch.
        assert_eq!(update_decision("1.2.0", "1.2.0", &fp, &st, false, 1_000_000), "up_to_date");
        let patched = asset_fingerprint("UtilityCloset-Setup-v1.2.0.exe", 124, "2026-12-18T00:00:00Z", "sha256:def");
        assert_eq!(update_decision("1.2.0", "1.2.0", &patched, &st, false, 1_000_000), "patch_available");
        // A pre-1.2.6 dismissal never blocks an automatic update.
        st.dismissed_fingerprint = patched.clone();
        assert_eq!(update_decision("1.2.0", "1.2.0", &patched, &st, false, 1_000_000), "patch_available");
        let newer = asset_fingerprint("UtilityCloset-Setup-v1.2.1.exe", 125, "2026-12-19T00:00:00Z", "sha256:ghi");
        assert_eq!(update_decision("1.2.0", "1.2.1", &newer, &st, false, 1_000_000), "available");
        st.dismissed_fingerprint = newer.clone();
        assert_eq!(update_decision("1.2.0", "1.2.1", &newer, &st, false, 1_000_000), "available");
        // Never downgrade; numeric version compare.
        assert_eq!(update_decision("1.2.0", "1.1.7", &fp, &st, false, 1_000_000), "older");
        assert_eq!(update_decision("1.9.0", "1.10.0", "UtilityCloset-Setup-v1.10.0.exe|9|t|sha256:z", &st, false, 1_000_000), "available");
    }

    #[test]
    fn update_baseline_rules() {
        // No record yet, or record from another version (hand-installed
        // update): baseline, no phantom patch offer.
        assert!(needs_baseline("1.2.0", "1.2.0", ""));
        assert!(needs_baseline("1.2.1", "1.2.1", "UtilityCloset-Setup-v1.2.0.exe|1|t|sha256:a"));
        assert!(!needs_baseline("1.2.0", "1.2.0", "UtilityCloset-Setup-v1.2.0.exe|1|t|sha256:a"));
        assert!(!needs_baseline("1.2.0", "1.2.1", ""));
    }

    #[test]
    fn verify_download_checks_name_size_mz_and_sha256() {
        let dir = std::env::temp_dir().join(format!("uc-verify-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("UtilityCloset-Setup-v1.2.0.exe");
        // "MZ" + "abc": sha256 known-answer via the crate is circular,
        // so pin the digest of the exact bytes from a fixed vector:
        // sha256("MZabc") computed independently.
        std::fs::write(&path, b"MZabc").unwrap();
        // sha256("MZabc"), computed independently of the crate.
        let sha = "b3c33302a88a0806b0ab0ba3be9dc102e6026a7bb82e11d1811c873d8aa64219";
        let good = verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 5, &format!("sha256:{sha}"));
        assert_eq!(good["ok"], true, "{good}");
        assert_eq!(good["sha256"], sha);
        assert_eq!(verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 5, &format!("sha256:{}", "0".repeat(64)))["ok"], false);
        // Fail-closed: missing/malformed digest or missing size
        // never verifies, even for a genuine installer.
        assert_eq!(verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 5, "")["ok"], false);
        assert_eq!(verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 5, "sha256:0000")["ok"], false);
        assert_eq!(verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 0, &format!("sha256:{sha}"))["ok"], false);
        assert_eq!(verify_download(&path, "UtilityCloset-Setup-v1.2.0.exe", 6, &format!("sha256:{sha}"))["ok"], false);
        assert_eq!(verify_download(&path, "Other.exe", 5, &format!("sha256:{sha}"))["ok"], false);
        let html = dir.join("UtilityCloset-Setup-v1.2.1.exe");
        std::fs::write(&html, b"<html>not an installer</html>").unwrap();
        assert_eq!(verify_download(&html, "UtilityCloset-Setup-v1.2.1.exe", 29, &format!("sha256:{sha}"))["ok"], false);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn native_helper_proof_config_and_copy() {
        // Proof matrix: rc=0 alone never proves a landing, and
        // neither does a changed version.txt stamp. The payload
        // must be rewritten (rename-aside or hash/size change),
        // exe present/non-empty, marker at the version. A
        // same-asset reinstall — identical stamp, identical
        // payload, exe renamed aside and rewritten — lands:
        // requiring the stamp to change was the stale-marker
        // false-failure loop (failure count 2, Dec 30).
        let manifest = |hash: &str, total: u64, exe: u64| PayloadManifest {
            hash: hash.into(), total_size: total, files: 3,
            exe_size: exe, exe_hash: "exe".into(),
        };
        let old = manifest("aaa", 1000, 100);
        assert!(install_proven(Some(0), "1.2.6 a", "1.2.6", true,
            &old, &manifest("aaa", 1000, 100)));
        assert!(install_proven(Some(0), "1.2.6 b", "1.2.6", false,
            &old, &manifest("bbb", 1000, 100)));
        assert!(install_proven(Some(0), "1.2.6 b", "1.2.6", false,
            &old, &manifest("aaa", 1001, 100)));
        // Stamp changed, payload identical, nothing renamed: no.
        assert!(!install_proven(Some(0), "1.2.6 b", "1.2.6", false,
            &old, &manifest("aaa", 1000, 100)));
        assert!(!install_proven(Some(0), "", "1.2.6", true,
            &old, &manifest("bbb", 1000, 100)));
        assert!(!install_proven(Some(0), "1.2.5 b", "1.2.6", true,
            &old, &manifest("bbb", 1000, 100)));
        assert!(!install_proven(Some(1), "1.2.6 b", "1.2.6", true,
            &old, &manifest("bbb", 1000, 100)));
        assert!(!install_proven(None, "1.2.6 b", "1.2.6", true,
            &old, &manifest("bbb", 1000, 100)));
        assert!(!install_proven(Some(0), "1.2.6 b", "1.2.6", true,
            &old, &manifest("bbb", 900, 0)));
        // Config: instdir derived from the running exe, never
        // hardcoded Program Files; round-trips through JSON.
        let cfg = helper_config(
            "update",
            r"C:\Temp\UtilityCloset-Setup-v1.2.6.exe",
            true,
            "1.2.6",
            r"C:\Program Files (x86)\UtilityCloset\utility_closet_flutter.exe",
            r"C:\backup\rollback",
            true,
        );
        assert_eq!(cfg.instdir, r"C:\Program Files (x86)\UtilityCloset");
        assert!(cfg.silent && cfg.relaunch_tray);
        assert_eq!(cfg.wait_pid, std::process::id());
        let back: HelperConfig =
            serde_json::from_str(&serde_json::to_string(&cfg).unwrap()).unwrap();
        assert_eq!(back.mode, "update");
        assert_eq!(back.instdir, cfg.instdir);
        // Copy + mirror: mirror removes stale files, refuses
        // unsafe destinations.
        let base = std::env::temp_dir()
            .join(format!("uc-helper-test-{}", std::process::id()));
        let src = base.join("src");
        let dst = base.join("dst");
        std::fs::create_dir_all(src.join("data")).unwrap();
        std::fs::write(src.join("utility_closet_flutter.exe"), b"exe").unwrap();
        std::fs::write(src.join("data").join("x.txt"), b"x").unwrap();
        std::fs::create_dir_all(&dst).unwrap();
        std::fs::write(dst.join("stale.txt"), b"stale").unwrap();
        mirror_dir(&src, &dst).unwrap();
        assert!(dst.join("utility_closet_flutter.exe").exists());
        assert!(dst.join("data").join("x.txt").exists());
        assert!(!dst.join("stale.txt").exists());
        assert!(mirror_dir(&src, &src).is_err());
        assert!(mirror_dir(&src, std::path::Path::new("")).is_err());
        // A source with no exe must never touch dst: the old
        // delete-then-copy is how the exe vanished (Dec 28).
        let empty = base.join("empty");
        std::fs::create_dir_all(&empty).unwrap();
        assert!(mirror_dir(&empty, &dst).is_err());
        assert!(dst.join("utility_closet_flutter.exe").exists(),
            "failed restore must leave the installed exe in place");
        // Backup of a real install verifies; backup of a
        // missing install fails so the helper aborts.
        let bak = base.join("bak");
        backup_install(&dst, &bak).unwrap();
        assert!(bak.join("utility_closet_flutter.exe").exists());
        assert!(backup_install(&empty, &base.join("bak2")).is_err());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn native_helper_installs_proves_and_rolls_back() {
        use std::os::unix::fs::PermissionsExt;
        let base = std::env::temp_dir()
            .join(format!("uc-helper-run-{}", std::process::id()));
        let instdir = base.join("install");
        std::fs::create_dir_all(&instdir).unwrap();
        std::fs::write(instdir.join("utility_closet_flutter.exe"), b"old").unwrap();
        std::fs::write(instdir.join("version.txt"), "1.2.6 old").unwrap();
        // Fake silent installer: lands the new exe + marker
        // (the helper renamed both aside first, so a present
        // exe afterwards was written by the installer).
        let installer = base.join("setup.sh");
        std::fs::write(
            &installer,
            format!(
                "#!/bin/sh\nprintf 'new-exe' > '{0}/utility_closet_flutter.exe'\nprintf '1.2.6 new' > '{0}/version.txt'\n",
                instdir.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&installer, std::fs::Permissions::from_mode(0o755))
            .unwrap();
        let mut cfg = helper_config(
            "update",
            &installer.to_string_lossy(),
            true,
            "1.2.6",
            &instdir.join("utility_closet_flutter.exe").to_string_lossy(),
            &base.join("rollback").to_string_lossy(),
            false,
        );
        cfg.result_path = base.join("update-result.txt").to_string_lossy().into_owned();
        cfg.outcome_path = base.join("update-outcome.txt").to_string_lossy().into_owned();
        cfg.wait_pid = 0;
        cfg.relaunch_exe = "/bin/true".into();
        let r = run_update_helper(&cfg);
        assert_eq!(r["ok"], true, "{r}");
        assert!(r["installer_pid"].as_u64().unwrap_or(0) > 0);
        assert!(std::fs::read_to_string(base.join("update-result.txt"))
            .unwrap()
            .contains("awaiting first-launch proof"));
        assert_eq!(
            std::fs::read_to_string(base.join("update-outcome.txt"))
                .unwrap().trim(),
            "landed");
        // No renamed-aside leftovers after a proven install.
        assert!(!std::fs::read_dir(&instdir).unwrap().flatten()
            .any(|e| is_aside(&e.path())));
        // Backup kept until first-launch proof, holding the old build.
        assert_eq!(
            std::fs::read_to_string(base.join("rollback").join("version.txt")).unwrap(),
            "1.2.6 old"
        );
        // Installer exits 0 but lands nothing (exe/stamp were
        // renamed aside and never rewritten): roll back and
        // report the failure explicitly.
        std::fs::write(&installer, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::write(instdir.join("version.txt"), "1.2.6 new").unwrap();
        let r = run_update_helper(&cfg);
        assert_eq!(r["ok"], false, "{r}");
        assert_eq!(
            std::fs::read_to_string(instdir.join("version.txt")).unwrap(),
            "1.2.6 new",
            "backup at this point holds the proven build"
        );
        assert_eq!(
            std::fs::read_to_string(base.join("update-outcome.txt"))
                .unwrap().trim(),
            "failed reason=proof");
        // Same-asset reinstall: identical exe bytes, identical
        // stamp. Rename-aside + rewrite proves it landed —
        // this used to roll back and count a false failure.
        std::fs::write(
            &installer,
            format!(
                "#!/bin/sh\nprintf 'new-exe' > '{0}/utility_closet_flutter.exe'\nprintf '1.2.6 new' > '{0}/version.txt'\n",
                instdir.display()
            ),
        ).unwrap();
        let r = run_update_helper(&cfg);
        assert_eq!(r["ok"], true, "{r}");
        assert_eq!(
            std::fs::read_to_string(base.join("update-outcome.txt"))
                .unwrap().trim(),
            "landed");
        // Rollback mode restores the backup over the install.
        std::fs::write(instdir.join("version.txt"), "1.2.6 crashed").unwrap();
        cfg.mode = "rollback".into();
        let r = run_update_helper(&cfg);
        assert_eq!(r["ok"], true, "{r}");
        assert_eq!(
            std::fs::read_to_string(instdir.join("version.txt")).unwrap(),
            "1.2.6 new",
            "backup holds the last proven build"
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn failed_block_expires_within_24h_per_fingerprint() {
        let now = 1_000_000;
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let reuploaded = "UtilityCloset-Setup-v1.2.6.exe|3|t3|sha256:c";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            ..Default::default()
        };
        // Two failures stamp an expiry at most 24 h out.
        count_failed(&mut st, patched, now);
        assert_eq!(st.failed_blocked_until, 0);
        count_failed(&mut st, patched, now);
        assert_eq!(st.failed_count, 2);
        assert_eq!(st.failed_blocked_until, now + FAILED_BLOCK_SECS);
        assert!(FAILED_BLOCK_SECS <= 24 * 60 * 60);
        // Live block: automatic paused, manual offered, and a
        // re-uploaded build (new fingerprint) never blocked.
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, false, now), "blocked_failed");
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, true, now), "patch_available");
        assert_eq!(update_decision("1.2.6", "1.2.6", reuploaded, &st, false, now), "patch_available");
        // At expiry the same build is offered automatically
        // again, and expire_failed_block clears the record so a
        // further failure starts a fresh count.
        let expiry = now + FAILED_BLOCK_SECS;
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, false, expiry), "patch_available");
        assert!(expire_failed_block(&mut st, expiry));
        assert!(st.failed_fingerprint.is_empty());
        assert_eq!(st.failed_count, 0);
        assert_eq!(st.failed_blocked_until, 0);
        // Legacy block (no expiry recorded, written by an older
        // build): first check stamps a bounded expiry instead
        // of leaving it permanent.
        st.failed_fingerprint = patched.into();
        st.failed_count = 2;
        st.failed_blocked_until = 0;
        assert!(expire_failed_block(&mut st, now));
        assert_eq!(st.failed_blocked_until, now + FAILED_BLOCK_SECS);
        assert!(!expire_failed_block(&mut st, now));
        // A proven install clears the block, expiry included.
        record_pending(&mut st, patched, "1.2.6", "notes", "1.2.6 old", "backup");
        let (_, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 new", now, UpdateOutcome::Unknown);
        assert_eq!(action, ReconcileAction::AwaitingProof);
        assert!(prove_first_launch(&mut st, "1.2.6", "1.2.6 new", UpdateOutcome::Unknown));
        assert!(st.failed_fingerprint.is_empty());
        assert_eq!(st.failed_blocked_until, 0);
    }

    #[test]
    fn spawn_args_are_scrubbed_for_the_log() {
        assert_eq!(scrub_spawn_arg("query"), "query");
        assert_eq!(scrub_spawn_arg("token=abc123"), "token=<redacted>");
        assert_eq!(scrub_spawn_arg("password: hunter2"), "password=<redacted>");
        let unc = scrub_spawn_arg(r"\\NASBOX\share\printer");
        assert!(!unc.contains("NASBOX"), "{unc}");
        let url = scrub_spawn_arg("https://user:pass@example.com/x");
        assert!(!url.contains("pass"), "{url}");
        assert!(scrub_spawn_arg(&"x".repeat(500)).chars().count() <= 201);
    }

    #[test]
    fn failed_build_blocked_from_auto_retry_manual_bypasses() {
        let fp = asset_fingerprint("UtilityCloset-Setup-v1.2.0.exe", 123, "t", "sha256:abc");
        let patched = asset_fingerprint("UtilityCloset-Setup-v1.2.0.exe", 124, "t2", "sha256:def");
        let newer = asset_fingerprint("UtilityCloset-Setup-v1.2.1.exe", 125, "t3", "sha256:ghi");
        let mut st = UpdateState { installed_fingerprint: fp.clone(), ..Default::default() };
        // One failure: still auto-retried once.
        st.failed_fingerprint = patched.clone();
        st.failed_count = 1;
        assert_eq!(update_decision("1.2.0", "1.2.0", &patched, &st, false, 1_000_000), "patch_available");
        // Two failures: automatic retry stops, manual Check still
        // offers it (Reinstall bypasses the check entirely).
        st.failed_count = 2;
        assert_eq!(update_decision("1.2.0", "1.2.0", &patched, &st, false, 1_000_000), "blocked_failed");
        assert_eq!(update_decision("1.2.0", "1.2.0", &patched, &st, true, 1_000_000), "patch_available");
        // A different (re-uploaded / newer) build is not blocked by
        // the old build's failures.
        assert_eq!(update_decision("1.2.0", "1.2.1", &newer, &st, false, 1_000_000), "available");
        st.failed_fingerprint = newer.clone();
        assert_eq!(update_decision("1.2.0", "1.2.1", &newer, &st, false, 1_000_000), "blocked_failed");
        assert_eq!(update_decision("1.2.0", "1.2.1", &newer, &st, true, 1_000_000), "available");
        // Blocked never masks up-to-date / older.
        st.failed_fingerprint = fp.clone();
        assert_eq!(update_decision("1.2.0", "1.2.0", &fp, &st, false, 1_000_000), "up_to_date");
        assert_eq!(update_decision("1.2.0", "1.1.7", &fp, &st, false, 1_000_000), "older");
    }

    #[test]
    fn reconcile_counts_failures_and_blocks_after_two() {
        // Same-version patch, marker unchanged (installer exited 0
        // but nothing landed, helper rolled back): failure counted,
        // pending dropped, fingerprint untouched. Previously this
        // returned "no change" forever and the same build retried
        // every check.
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            ..Default::default()
        };
        for want_count in [1, 2] {
            record_pending(&mut st, patched, "1.2.6", "notes",
                "1.2.6 2026-12-24 01:00", r"C:\Users\x\AppData\Roaming\UtilityCloset\rollback");
            assert_eq!(st.pending_attempts, 0);
            assert!(!st.pending_proven);
            let (changed, action) = reconcile_update_state(
                &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
                1_000_000, UpdateOutcome::Failed);
            assert!(changed);
            assert_eq!(action, ReconcileAction::None);
            assert_eq!(st.failed_fingerprint, patched);
            assert_eq!(st.failed_count, want_count);
            assert!(st.pending_fingerprint.is_empty());
            assert_eq!(st.installed_fingerprint,
                "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a");
        }
        // Deterministic failure no longer retries automatically;
        // manual still can.
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, false, 1_000_000), "blocked_failed");
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, true, 1_000_000), "patch_available");
        // Newer version that never landed counts the same way.
        let mut st2 = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.5.exe|1|t|sha256:a".into(),
            ..Default::default()
        };
        record_pending(&mut st2, "UtilityCloset-Setup-v1.2.6.exe|2|t|sha256:b",
            "1.2.6", "", "1.2.5 x", "backup");
        let (_, action) = reconcile_update_state(
            &mut st2, "1.2.5", "1.2.5 x", 1_000_000,
            UpdateOutcome::Failed);
        assert_eq!(action, ReconcileAction::None);
        assert_eq!(st2.failed_count, 1);
        assert!(st2.last_result.contains("did not take"));
    }

    #[test]
    fn first_launch_proof_records_and_clears_block() {
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            failed_fingerprint: patched.into(),
            failed_count: 2,
            ..Default::default()
        };
        // Manual retry of the blocked build lands (marker changed).
        record_pending(&mut st, patched, "1.2.6", "notes",
            "1.2.6 2026-12-24 01:00", "backup");
        let (changed, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", 1_000_000, UpdateOutcome::Unknown);
        assert!(changed);
        assert_eq!(action, ReconcileAction::AwaitingProof);
        // Not recorded yet, changelog not armed: proof is still owed.
        assert_eq!(st.installed_fingerprint,
            "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a");
        assert!(changelog_value(&st, "1.2.6").is_null());
        // Startup completes: proof records it and clears the block.
        assert!(prove_first_launch(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", UpdateOutcome::Unknown));
        assert_eq!(st.installed_fingerprint, patched);
        assert!(st.failed_fingerprint.is_empty());
        assert_eq!(st.failed_count, 0);
        assert_eq!(changelog_value(&st, "1.2.6")["version"], "1.2.6");
        // Later starts: proven pending is inert, never a crash.
        let (changed, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", 1_000_000, UpdateOutcome::Unknown);
        assert!(!changed);
        assert_eq!(action, ReconcileAction::None);
        assert!(!prove_first_launch(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", UpdateOutcome::Unknown));
    }

    #[test]
    fn crash_on_first_launch_rolls_back_and_blocks() {
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            ..Default::default()
        };
        record_pending(&mut st, patched, "1.2.6", "notes",
            "1.2.6 2026-12-24 01:00", r"C:\backup\rollback");
        // First start of the landed build: attempt counted.
        let (_, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", 1_000_000, UpdateOutcome::Unknown);
        assert_eq!(action, ReconcileAction::AwaitingProof);
        // It crashed before proof; the next start rolls back to the
        // kept backup instead of running the bad build again, and
        // the build is paused from automatic reinstall for up to 24 hours.
        let (changed, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", 1_000_000, UpdateOutcome::Unknown);
        assert!(changed);
        assert_eq!(action, ReconcileAction::RollbackCrash {
            backup_path: r"C:\backup\rollback".into(),
            version: "1.2.6".into(),
        });
        assert_eq!(st.failed_fingerprint, patched);
        assert_eq!(st.failed_count, 2);
        assert!(st.pending_fingerprint.is_empty());
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, false, 1_000_000), "blocked_failed");
        assert_eq!(update_decision("1.2.6", "1.2.6", patched, &st, true, 1_000_000), "patch_available");
        // Crash block also expires within 24 h, never permanent.
        assert_eq!(st.failed_blocked_until, 1_000_000 + FAILED_BLOCK_SECS);
        // Rollback helper config restores the backup and
        // relaunches the old build, tray state preserved.
        let cfg = helper_config(
            "rollback", "", true, "1.2.6",
            r"C:\Program Files (x86)\UtilityCloset\utility_closet_flutter.exe",
            r"C:\backup\rollback", true);
        assert_eq!(cfg.backup_path, r"C:\backup\rollback");
        assert_eq!(cfg.instdir, r"C:\Program Files (x86)\UtilityCloset");
        assert!(cfg.relaunch_tray);
    }

    #[test]
    fn stale_baseline_same_version_patch_still_needs_marker() {
        // Hand-installed v1.2.6, recorded fingerprint still the
        // v1.2.5 asset, same-version patch never landed (marker
        // unchanged): version equality + stale baseline must not
        // fake a landing.
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.5.exe|1|t|sha256:a".into(),
            ..Default::default()
        };
        record_pending(&mut st, "UtilityCloset-Setup-v1.2.6.exe|2|t|sha256:b",
            "1.2.6", "", "1.2.6 2026-12-24 01:00", "backup");
        assert!(!pending_landed(
            &st, "1.2.6", "1.2.6 2026-12-24 01:00",
            UpdateOutcome::Unknown));
        // Helper reported the failure, so it counts.
        let (_, action) = reconcile_update_state(
            &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
            1_000_000, UpdateOutcome::Failed);
        assert_eq!(action, ReconcileAction::None);
        assert_eq!(st.failed_count, 1);
        // A genuinely newer version running proves itself even if
        // its marker is missing (replaced build was older).
        let mut st2 = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.5.exe|1|t|sha256:a".into(),
            ..Default::default()
        };
        record_pending(&mut st2, "UtilityCloset-Setup-v1.2.6.exe|2|t|sha256:b",
            "1.2.6", "", "1.2.5 2026-12-20 01:00", "backup");
        assert!(pending_landed(&st2, "1.2.6", "", UpdateOutcome::Unknown));
    }

    #[test]
    fn stale_marker_outcome_landed_proves_and_clears() {
        // The Dec 30 loop: same-version reinstall, stamp
        // byte-identical (stale marker), failure count already
        // 2. The helper proved the payload and reported
        // landed, so reconcile awaits proof instead of
        // counting another failure, and first-launch proof
        // records it and clears the block.
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            failed_fingerprint: patched.into(),
            failed_count: 2,
            failed_blocked_until: 1_000_000 + FAILED_BLOCK_SECS,
            ..Default::default()
        };
        record_pending(&mut st, patched, "1.2.6", "notes",
            "1.2.6 2026-12-24 01:00", "backup");
        let (_, action) = reconcile_update_state(
            &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
            1_000_000, UpdateOutcome::Landed);
        assert_eq!(action, ReconcileAction::AwaitingProof);
        assert_eq!(st.failed_count, 2, "no new failure counted");
        assert!(prove_first_launch(
            &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
            UpdateOutcome::Landed));
        assert_eq!(st.installed_fingerprint, patched);
        assert!(st.failed_fingerprint.is_empty());
        assert_eq!(st.failed_count, 0);
        assert_eq!(st.failed_blocked_until, 0);
        // Proven success clears a record naming another build.
        let mut st2 = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            failed_fingerprint: "UtilityCloset-Setup-v1.2.5.exe|9|t|sha256:z".into(),
            failed_count: 2,
            ..Default::default()
        };
        record_pending(&mut st2, patched, "1.2.6", "",
            "1.2.6 old", "backup");
        let (_, action) = reconcile_update_state(
            &mut st2, "1.2.6", "1.2.6 new", 1_000_000,
            UpdateOutcome::Unknown);
        assert_eq!(action, ReconcileAction::AwaitingProof);
        assert!(prove_first_launch(
            &mut st2, "1.2.6", "1.2.6 new", UpdateOutcome::Unknown));
        assert!(st2.failed_fingerprint.is_empty());
        assert_eq!(st2.failed_count, 0);
    }

    #[test]
    fn no_outcome_never_counts_a_failure() {
        // Pending with no helper report (never ran, manual
        // install never completed): dropped, nothing counted,
        // offered again — never marched toward quarantine.
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a".into(),
            ..Default::default()
        };
        for _ in 0..3 {
            record_pending(&mut st, patched, "1.2.6", "",
                "1.2.6 2026-12-24 01:00", "backup");
            let (_, action) = reconcile_update_state(
                &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
                1_000_000, UpdateOutcome::Unknown);
            assert_eq!(action, ReconcileAction::None);
            assert!(st.pending_fingerprint.is_empty());
        }
        assert_eq!(st.failed_count, 0);
        assert!(st.last_result.contains("not counted"));
        assert_eq!(update_decision(
            "1.2.6", "1.2.6", patched, &st, false, 1_000_000),
            "patch_available");
        // Outcome parsing: torn/unknown text counts nothing.
        assert_eq!(parse_update_outcome("landed"), UpdateOutcome::Landed);
        assert_eq!(parse_update_outcome("failed reason=proof\n"),
            UpdateOutcome::Failed);
        assert_eq!(parse_update_outcome(""), UpdateOutcome::Unknown);
        assert_eq!(parse_update_outcome("garbage"), UpdateOutcome::Unknown);
    }

    #[test]
    fn installed_equals_pending_is_landed_and_clears() {
        let fp = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: fp.into(),
            failed_fingerprint: fp.into(),
            failed_count: 2,
            failed_blocked_until: 1_000_000 + FAILED_BLOCK_SECS,
            ..Default::default()
        };
        record_pending(&mut st, fp, "1.2.6", "notes",
            "1.2.6 2026-12-24 01:00", "backup");
        assert!(pending_landed(
            &st, "1.2.6", "1.2.6 2026-12-24 01:00",
            UpdateOutcome::Unknown));
        let (_, action) = reconcile_update_state(
            &mut st, "1.2.6", "1.2.6 2026-12-24 01:00",
            1_000_000, UpdateOutcome::Unknown);
        assert_eq!(action, ReconcileAction::None);
        assert!(st.pending_proven);
        assert_eq!(st.failed_count, 0);
        assert!(st.failed_fingerprint.is_empty());
    }

    #[test]
    fn new_fingerprint_clears_old_failure_record() {
        let old = "UtilityCloset-Setup-v1.2.6.exe|1|t1|sha256:a";
        let patched = "UtilityCloset-Setup-v1.2.6.exe|2|t2|sha256:b";
        let mut st = UpdateState {
            installed_fingerprint: old.into(),
            failed_fingerprint: old.into(),
            failed_count: 2,
            ..Default::default()
        };
        // Same fingerprint, not installed: record stands.
        let mut st_same = st.clone();
        st_same.installed_fingerprint =
            "UtilityCloset-Setup-v1.2.5.exe|1|t|sha256:z".into();
        assert!(!failed_cleared_by_check(&st_same, old));
        // New patched build observed: old record clears.
        assert!(failed_cleared_by_check(&st_same, patched));
        // Failed build is the installed one: it landed.
        assert!(failed_cleared_by_check(&st, old));
        // No record: nothing to clear.
        assert!(!failed_cleared_by_check(
            &UpdateState::default(), patched));
    }

    #[test]
    fn stale_pause_clears_at_startup_genuine_pause_stands() {
        // Field case Dec 30: pause on an afternoon v1.2.6 asset,
        // a newer same-version patch landed by another route
        // (marker compiled that evening), installed fingerprint
        // still the older baseline, no failed_marker recorded.
        // The GitHub check that used to clear this never runs
        // while Launching Reality defers it.
        let paused = "UtilityCloset-Setup-v1.2.6.exe|100|\
            2026-12-30T15:29:20Z|sha256:d8459b8e05ed";
        let mut st = UpdateState {
            installed_fingerprint:
                "UtilityCloset-Setup-v1.2.6.exe|90|\
                 2026-12-29T10:00:00Z|sha256:old".into(),
            failed_fingerprint: paused.into(),
            failed_count: 2,
            ..Default::default()
        };
        assert_eq!(
            stale_pause_reason(
                &st, "1.2.6", "1.2.6 Dec 30 2026 21:59:57 9171d6da"),
            Some("installed marker is newer than the paused build"));
        // Genuinely current failure: still running the build the
        // failed install rolled back to (marker predates the
        // paused asset, installed fingerprint is the baseline).
        assert_eq!(
            stale_pause_reason(
                &st, "1.2.6", "1.2.6 Dec 29 2026 09:00:00 abc123"),
            None);
        // Recorded marker: unchanged marker stands, a changed
        // marker at the same version clears.
        st.failed_marker = "1.2.6 Dec 29 2026 09:00:00 abc123".into();
        assert_eq!(
            stale_pause_reason(
                &st, "1.2.6", "1.2.6 Dec 29 2026 09:00:00 abc123"),
            None);
        assert_eq!(
            stale_pause_reason(
                &st, "1.2.6", "1.2.6 Dec 30 2026 16:00:00 def456"),
            Some("installed marker changed since the pause"));
        // Installed fingerprint alone proves it: the paused
        // build itself, a newer same-version build, a newer
        // version. An older baseline proves nothing.
        st.failed_marker.clear();
        st.installed_fingerprint = paused.into();
        assert!(stale_pause_reason(&st, "1.2.6", "").is_some());
        st.installed_fingerprint =
            "UtilityCloset-Setup-v1.2.6.exe|110|\
             2026-12-30T22:01:01Z|sha256:new".into();
        assert!(stale_pause_reason(&st, "1.2.6", "").is_some());
        st.installed_fingerprint =
            "UtilityCloset-Setup-v1.2.7.exe|110|\
             2026-12-30T22:01:01Z|sha256:new".into();
        assert!(stale_pause_reason(&st, "1.2.7", "").is_some());
        st.installed_fingerprint =
            "UtilityCloset-Setup-v1.2.5.exe|90|\
             2026-12-29T10:00:00Z|sha256:old".into();
        assert_eq!(stale_pause_reason(&st, "1.2.5", ""), None);
        // A pending unproven update owns its verdict.
        st.installed_fingerprint = paused.into();
        st.pending_fingerprint = paused.into();
        assert_eq!(stale_pause_reason(&st, "1.2.6", ""), None);
        // No pause recorded: nothing to clear.
        assert_eq!(
            stale_pause_reason(&UpdateState::default(), "1.2.6", ""),
            None);
        // Marker shapes parse; junk proves nothing.
        assert!(marker_epoch("1.2.6 Dec 30 2026 21:59:57 9171d6da")
            .is_some());
        assert!(marker_epoch("1.2.6 12/30/2026 9:59:57 PM 9171d6da")
            .is_some());
        assert_eq!(marker_epoch("1.2.6 stamp-a"), None);
        assert_eq!(marker_epoch(""), None);
    }

    #[test]
    fn manifest_hashes_payload_not_stamp_or_asides() {
        let base = std::env::temp_dir()
            .join(format!("uc-manifest-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(base.join("data")).unwrap();
        std::fs::write(base.join("utility_closet_flutter.exe"), b"exe-v1").unwrap();
        std::fs::write(base.join("data").join("app.so"), b"dart-v1").unwrap();
        std::fs::write(base.join("version.txt"), b"1.2.6 stamp-a").unwrap();
        std::fs::write(base.join("Uninstall.exe"), b"uninst").unwrap();
        let a = payload_manifest(&base);
        assert_eq!(a.files, 2);
        assert_eq!(a.exe_size, 6);
        // Stamp-only change: manifest unchanged.
        std::fs::write(base.join("version.txt"), b"1.2.6 stamp-b").unwrap();
        assert_eq!(payload_manifest(&base), a);
        // Same-size content change: hash moves, size does not.
        std::fs::write(base.join("data").join("app.so"), b"dart-v2").unwrap();
        let b = payload_manifest(&base);
        assert_ne!(b.hash, a.hash);
        assert_eq!(b.total_size, a.total_size);
        // Renamed-aside leftovers are not payload, and cleanup
        // removes them.
        std::fs::write(
            base.join("utility_closet_flutter.exe.update-old-1"),
            b"exe-v1").unwrap();
        assert_eq!(payload_manifest(&base), b);
        assert_eq!(cleanup_asides(&base), 1);
        // Outcome marker round-trips atomically.
        let outcome = base.join("update-outcome.txt");
        assert!(write_update_outcome_to(&outcome, "failed reason=proof"));
        assert_eq!(std::fs::read_to_string(&outcome).unwrap().trim(),
            "failed reason=proof");
        assert!(write_update_outcome_to(&outcome, "landed"));
        assert_eq!(std::fs::read_to_string(&outcome).unwrap().trim(),
            "landed");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn legacy_proven_pending_is_not_a_failure_or_crash() {
        // State written before first-launch proof existed: pending
        // retained for the changelog, fingerprint already recorded,
        // old marker already advanced to the new marker.
        let mut st = UpdateState {
            installed_fingerprint: "new".into(),
            pending_fingerprint: "new".into(),
            pending_version: "1.2.6".into(),
            pending_notes: "notes".into(),
            pending_old_marker: "1.2.6 2026-12-24 02:00".into(),
            ..Default::default()
        };
        let (changed, action) =
            reconcile_update_state(&mut st, "1.2.6", "1.2.6 2026-12-24 02:00", 1_000_000, UpdateOutcome::Unknown);
        assert!(changed);
        assert_eq!(action, ReconcileAction::None);
        assert!(st.pending_proven);
        assert_eq!(st.failed_count, 0);
        assert_eq!(changelog_value(&st, "1.2.6")["version"], "1.2.6");
    }

    #[test]
    fn tray_apply_ok_partial_and_hard_failures() {
        // All promoted.
        assert!(tray_apply_ok(true, 14, 14, 0, 14));
        // Two unwritable entries: partial success, honest report.
        assert!(tray_apply_ok(true, 14, 12, 2, 14));
        // Nothing found / nothing promoted: hard failure.
        assert!(!tray_apply_ok(true, 0, 0, 0, 0));
        assert!(!tray_apply_ok(true, 14, 0, 14, 14));
        // Unpromoted beyond failed writes (Explorer reverted
        // them from memory; field log 71 of 99, 0 failed):
        // partial success, Audit keeps the strict verdict.
        assert!(tray_apply_ok(true, 99, 71, 0, 99));
        // Off: nothing recorded to restore is fine; all-failed is not.
        assert!(tray_apply_ok(false, 14, 3, 0, 0));
        assert!(tray_apply_ok(false, 14, 3, 1, 5));
        assert!(!tray_apply_ok(false, 14, 3, 5, 5));
    }

    #[test]
    #[test]
    fn redact_strips_profile_and_unc_host() {
        let out = redact_sensitive(
            r"failed C:\Users\bob\Docs\a.pdf on \\NASBOX\share\b.pdf",
        );
        assert!(!out.contains("bob"), "{out}");
        assert!(!out.contains("NASBOX"), "{out}");
        assert!(out.contains("a.pdf"), "{out}");
    }

    #[test]
    fn crash_report_never_overwrites() {
        let dir = std::env::temp_dir().join(format!(
            "uc-crash-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("diag.log");
        std::fs::write(&log, "recent line\n").unwrap();
        set_crash_context(dir.clone(), log);
        let a = write_crash_report("test", "boom one", "bt").unwrap();
        let b = write_crash_report("test", "boom two", "bt").unwrap();
        assert_ne!(a, b);
        let body = std::fs::read_to_string(&a).unwrap();
        assert!(body.contains("recent line"), "{body}");
        assert!(a
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("UtilityCloset-crash-"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_guard_contains_panic() {
        let ptr = ffi_guard("test_panic", || panic!("boom"));
        assert!(!ptr.is_null());
        let text = unsafe { std::ffi::CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        uc_free_string(ptr);
        assert!(text.contains("contained"), "{text}");
        // Watcher is lazy at process start: no tray readback.
        let v = watch_tray_json();
        assert_eq!(v["ok"], true);
    }

    #[test]
    fn disk_log_rotation_deletes_old_backup_first() {
        let dir = std::env::temp_dir()
            .join(format!("uc-log-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("utilitycloset.log");
        let backup = dir.join("utilitycloset.log.1");
        std::fs::write(&log, b"small").unwrap();
        rotate_disk_log_at(&log, 1024);
        assert!(log.exists() && !backup.exists());
        std::fs::write(&backup, b"previous").unwrap();
        std::fs::write(&log, vec![b'x'; 1024]).unwrap();
        rotate_disk_log_at(&log, 1024);
        assert!(!log.exists());
        assert_eq!(std::fs::read(&backup).unwrap().len(), 1024);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn diagnostic_bundle_lands_in_downloads_sanitized() {
        let base = std::env::temp_dir()
            .join(format!("uc-bundle-test-{}", std::process::id()));
        let downloads = base.join("Downloads");
        let log = base.join("utilitycloset.log");
        std::fs::create_dir_all(&downloads).unwrap();
        std::fs::write(&log, "close: decision=hide-to-tray\n").unwrap();
        set_crash_context(downloads.clone(), log);
        let path = write_diagnostic_bundle(
            "manual-export", "test", true).unwrap();
        assert!(path.starts_with(&downloads));
        let name = path.file_name().unwrap().to_string_lossy();
        assert!(name.starts_with("UtilityCloset-diagnostics-")
            && name.contains("manual-export"), "{name}");
        let body = std::fs::read_to_string(&path).unwrap();
        assert!(body.lines().next().unwrap_or("")
            .starts_with("health: app=UtilityCloset version="),
            "health summary first: {body}");
        assert!(body.contains("reason: manual-export"));
        assert!(body.contains("hide-to-tray"));
        assert!(body.len() < 64 * 1024, "bounded bundle");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn health_line_and_preflight_helpers() {
        // GitHub Date header -> epoch (2026-12-30T18:30:32Z).
        assert_eq!(
            parse_http_date_epoch("Wed, 30 Dec 2026 18:30:32 GMT"),
            Some(1798655432));
        assert_eq!(parse_http_date_epoch("not a date"), None);
        // Heartbeat fields do not count as errors.
        assert_eq!(count_recent_errors(
            "heartbeat failed_count=0\nERROR: download failed\nok\n"), 1);
        let health = health_line("paused failed_count=2",
            "ERROR: x failed\n");
        assert!(health.starts_with(
            "health: app=UtilityCloset version="), "{health}");
        assert!(health.contains("update=paused failed_count=2"));
        assert!(health.ends_with("recent_errors=1"));
        assert!(!health.contains('\n'));
        // Preflight is raw values; skew is local minus GitHub.
        let v = update_preflight_value(Some(now_epoch() - 3600));
        let skew = v["clock_skew_s"].as_i64().unwrap();
        assert!((3595..=3605).contains(&skew), "{skew}");
        assert!(v.get("temp_free_bytes").is_some());
        assert!(v.get("install_free_bytes").is_some());
        assert_eq!(update_preflight_value(None)["clock_skew_s"],
            serde_json::Value::Null);
    }

    #[test]
    fn watcher_no_entries_log_throttled() {
        assert!(watcher_log_due(1_000_000, 0));
        assert!(!watcher_log_due(1_000_000 + 30_000, 1_000_000));
        assert!(watcher_log_due(1_000_000 + 600_000, 1_000_000));
    }

    #[test]
    fn tray_entries_parse_reg_output_with_paths() {
        let text = "HKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\111\r\n    ExecutablePath    REG_SZ    C:\\Program Files\\App One\\app.exe\r\n    IsPromoted    REG_DWORD    0x1\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\222\r\n    ExecutablePath    REG_SZ    C:\\x.exe\r\n    IsPromoted    REG_DWORD    0x0\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\333\r\n    InitialTooltip    REG_SZ    No promotion value\r\n";
        let entries = parse_tray_entries(text);
        assert_eq!(entries.len(), 3);
        assert!(entries[0].is_promoted());
        assert_eq!(entries[0].exe.as_deref(), Some(r"C:\Program Files\App One\app.exe"));
        assert_eq!(entries[1].promoted, Some(0));
        assert_eq!(entries[2].promoted, None);
        assert!(!entries[2].is_promoted());
        assert_eq!(parse_tray_entries("").len(), 0);
    }

    #[test]
    fn tray_entries_parse_verbatim_field_sample() {
        // Verbatim shape from the Dec 26/27 field machine:
        // hash-named entries, GUID-prefixed expand paths,
        // IsPromoted after ExecutablePath, absent values.
        let text = "\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\11072849842081799638\r\n    ExecutablePath    REG_EXPAND_SZ    {7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}\\Epson Software\\Event Manager\\EEventManager.exe\r\n    IconGuid    REG_SZ    {11111111-2222-3333-4444-555555555555}\r\n    IsPromoted    REG_DWORD    0x1\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\4039870635637006367\r\n    IsPromoted    REG_DWORD    0x1\r\n    ExecutablePath    REG_SZ    C:\\Users\\agent\\AppData\\Local\\Picket\\Picket.exe\r\n\r\nHKEY_CURRENT_USER\\Control Panel\\NotifyIconSettings\\999\r\n    ExecutablePath    REG_SZ    C:\\x.exe\r\n";
        let entries = parse_tray_entries(text);
        assert_eq!(entries.len(), 3);
        assert!(entries[0].is_promoted());
        assert!(entries[0].exe.as_deref().unwrap().contains("EEventManager.exe"));
        assert!(entries[1].is_promoted());
        assert_eq!(entries[2].promoted, None);
        // Direct-query merge parser (probe format).
        assert_eq!(parse_is_promoted_value("    IsPromoted    REG_DWORD    0x1\r\n"), Some(1));
        assert_eq!(parse_is_promoted_value("ERROR: unable to find"), None);
    }

    #[test]
    fn watcher_explorer_reapply_once_per_stuck_set() {
        let stuck = vec!["222".to_string(), "111".to_string()];
        let sig = tray_stuck_signature(99, &stuck);
        // Order-insensitive, count-sensitive.
        assert_eq!(sig, tray_stuck_signature(99, &["111".into(), "222".into()]));
        assert_ne!(sig, tray_stuck_signature(100, &stuck));
        assert!(watcher_explorer_reapply_due(&sig, None));
        // Same immovable set: no Explorer restart loop.
        assert!(!watcher_explorer_reapply_due(&sig, Some(&sig)));
        // Changed set earns one more attempt; empty set never.
        assert!(watcher_explorer_reapply_due(&tray_stuck_signature(99, &["111".into()]), Some(&sig)));
        assert!(!watcher_explorer_reapply_due(&tray_stuck_signature(99, &[]), None));
    }

    #[test]
    fn update_state_round_trip() {
        let dir = std::env::temp_dir().join(format!("uc-state-test-{}", std::process::id()));
        let path = dir.join("update-state.json");
        let st = UpdateState { installed_fingerprint: "a|1".into(), dismissed_fingerprint: "b|2".into(),
            pending_fingerprint: "c|3".into(), pending_version: "1.2.6".into(),
            pending_notes: "n".into(), pending_old_marker: "m".into(),
            pending_attempts: 1, pending_proven: true,
            pending_backup_path: "bk".into(),
            failed_fingerprint: "f|4".into(), failed_count: 2, failed_blocked_until: 12345,
            failed_marker: "fm".into(),
            changelog_dismissed_fingerprint: "d".into(), last_result: "r".into() };
        assert!(save_update_state_to(&path, &st));
        let back = load_update_state_from(&path);
        assert_eq!(back.installed_fingerprint, "a|1");
        assert_eq!(back.dismissed_fingerprint, "b|2");
        assert_eq!(back.pending_fingerprint, "c|3");
        assert_eq!(back.pending_notes, "n");
        assert_eq!(back.pending_attempts, 1);
        assert!(back.pending_proven);
        assert_eq!(back.pending_backup_path, "bk");
        assert_eq!(back.failed_fingerprint, "f|4");
        assert_eq!(back.failed_blocked_until, 12345);
        assert_eq!(back.failed_count, 2);
        assert_eq!(back.failed_marker, "fm");
        // Legacy state files (pre-1.2.6 fields only) still parse.
        let legacy: UpdateState = serde_json::from_str(
            "{\"installed_fingerprint\":\"a\",\"dismissed_fingerprint\":\"b\"}").unwrap();
        assert_eq!(legacy.installed_fingerprint, "a");
        assert!(legacy.pending_fingerprint.is_empty());
        assert_eq!(legacy.pending_attempts, 0);
        assert!(!legacy.pending_proven);
        assert_eq!(legacy.failed_count, 0);
        assert_eq!(load_update_state_from(&dir.join("missing.json")).installed_fingerprint, "");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn single_instance_second_launch_never_starts() {
        assert_eq!(single_instance_decision(false, false), SingleInstance::First);
        assert_eq!(single_instance_decision(false, true), SingleInstance::First);
        assert_eq!(single_instance_decision(true, false), SingleInstance::FocusExisting);
        assert_eq!(single_instance_decision(true, true), SingleInstance::ExitQuietly);
    }

    #[test]
    fn close_to_tray_intercepts_wm_close_and_sc_close() {
        assert!(should_hide_on_close(0x0010, 0, true, true)); // WM_CLOSE
        assert!(should_hide_on_close(0x0112, 0xF060, true, true)); // SC_CLOSE
        assert!(should_hide_on_close(0x0112, 0xF063, true, true)); // SC_CLOSE low bits vary
        assert!(!should_hide_on_close(0x0112, 0xF020, true, true)); // SC_MINIMIZE
        assert!(!should_hide_on_close(0x0010, 0, false, true));
        assert!(!should_hide_on_close(0x0010, 0, true, false));
    }

    #[test]
    fn tray_defaults_on_fresh_install_only() {
        assert!(tray_default(None, false, false));
        assert!(!tray_default(Some(false), false, true));
        assert!(tray_default(Some(true), true, false));
        assert!(!tray_default(None, true, false));
        assert!(tray_default(None, true, true));
    }

    #[test]
    fn parse_reg_sz_keeps_spaces() {
        let text = "\r\nHKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run\r\n    UtilityCloset    REG_SZ    \"C:\\Program Files\\UtilityCloset\\utility_closet_flutter.exe\" --tray\r\n";
        assert_eq!(
            parse_reg_sz(text, "UtilityCloset").as_deref(),
            Some("\"C:\\Program Files\\UtilityCloset\\utility_closet_flutter.exe\" --tray")
        );
        assert_eq!(parse_reg_sz(text, "Missing"), None);
    }

    #[test]
    fn mapped_drive_entry_filters() {
        assert_eq!(
            mapped_drive_entry("x", r"\\server\share"),
            Some(("X".to_string(), r"\\server\share".to_string()))
        );
        assert_eq!(mapped_drive_entry("X:", r"\\server\share")
            .map(|(l, _)| l), Some("X".to_string()));
        assert_eq!(mapped_drive_entry("X", r"C:\local"), None);
        assert_eq!(mapped_drive_entry("XY", r"\\server\share"), None);
        assert_eq!(mapped_drive_entry("X", ""), None);
    }

    #[test]
    fn get_states_returns_safe_defaults_on_linux() {
        // No reg/powershell on Linux: every read must degrade to the
        // egui command-error defaults, never panic.
        let s = get_states_value();
        assert_eq!(s["forced_shutdown"], false);
        assert_eq!(s["instant_close_frozen"], false);
        assert_eq!(s["welcome_experience_on"], true);
        assert_eq!(s["show_all_tray_icons"], false);
        assert_eq!(s["copilot_enabled"], true);
        // No copilot_app_installed: the UI never read it, and the
        // Get-AppxPackage PowerShell spawn cost 0.6-2.5 s at startup.
        assert!(s.get("copilot_app_installed").is_none());
        assert!(s["backup_dir"].as_str().unwrap().ends_with("Utility Closet"));
        assert!(s["backup_file_path"]
            .as_str()
            .unwrap()
            .ends_with("UtilityCloset-Backup.json"));
    }
}
