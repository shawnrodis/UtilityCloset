# The Utility Closet

<p align="center">
  <img src="assets/icon-readme.png" alt="Utility Closet icon" width="128">
</p>

Windows maintenance chores in one window: network drives, printers,
backup and restore, SFC and DISM repairs, cache resets, and toggles
for common Windows annoyances. No command line needed.

I made this because I kept hunting down the same settings and commands
every time I set up a PC, and I wanted them all in one place.

It runs as administrator (the tools need it) and installs from a single
setup file with no dependencies and no console window. Windows only,
by design. It follows your Windows light or dark theme.

## Download

Get the latest `UtilityCloset-Setup-vX.Y.Z.exe` from
[Releases](https://github.com/shawnrodis/UtilityCloset/releases) and run
it. It installs to `%PROGRAMFILES%\UtilityCloset` with Start Menu and
desktop shortcuts and an uninstaller.

## Screenshots

<table>
<tr>
<td><img src="assets/screenshot-overview.png" alt="Overview"></td>
<td><img src="assets/screenshot-network-drives.png" alt="Network Drives & Locations"></td>
</tr>
<tr>
<td><img src="assets/screenshot-printers.png" alt="Printers"></td>
<td><img src="assets/screenshot-backup-restore.png" alt="Backup & Restore"></td>
</tr>
<tr>
<td><img src="assets/screenshot-repairs.png" alt="Repairs"></td>
<td><img src="assets/screenshot-annoyances.png" alt="Windows Annoyances"></td>
</tr>
<tr>
<td colspan="2"><img src="assets/screenshot-log.png" alt="Log"></td>
</tr>
</table>

## What's new in v1.2.6

Patched 2026-12-30: update proof no longer rests on
version.txt changing. A same-version reinstall of the same
asset rewrites a byte-identical stamp, which used to read
as a failed install — backup restored, failure counted,
automatic retry paused after two. The helper now renames
the exe and stamp aside before the installer runs (a
locked exe can be renamed when it cannot be overwritten),
proves the payload by hash/size/build stamp, never
restores over a verified install, and records
landed/failed explicitly so only real failures count; a
proven install, an installed build matching the pending
one, or a new patched build clears the failure record.
Proof inputs and outcome log once per attempt. Same
v1.2.6, rebuilt in place; the in-app update check offers
it as a patched build.

Patched 2026-12-30: copied/shared logs (Copy Log, Send log,
Export bundle, crash reports) start with a one-line health
summary — app, version, OS, uptime, update state, recent
error count. Before an update download/install, a warn-only
preflight logs free disk (temp + install volumes) and clock
skew vs GitHub; it never blocks the install. A UI stall
watchdog logs a >2 s UI-isolate block once a minute at most.
Same v1.2.6, rebuilt in place.

Patched 2026-12-30: update-pause logging and Launching Reality
deferral. A build paused after failed installs now logs the
pause once (with its failure count and expiry) instead of
repeating the updater lock/unlock lines on every periodic
check, and the hourly heartbeat names the persisted pause
state. When Launching Reality's published fleet state
(Documents\Launching Reality\state.json) is fresh and says
Utility Closet is current or already owed an update,
background checks skip GitHub that cycle; stale or missing
state, and explicit Check / Reinstall, behave as before.
The deferral also follows Launching Reality's macOS state
move to Application Support, with Documents only as a
fallback there; Windows is unchanged.
Same v1.2.6, rebuilt in place.

Patched 2026-12-28: the installed exe vanished twice after
pressing X (shortcut and uninstall entry remained; Windows
Security Protection history showed no Utility Closet entry,
so it was not a quarantine). The update helper's rollback
deleted the install folder before copying the backup back,
and a failed backup copy did not stop the install — either
failure left no app. Rollback and backup are now staged,
verified (exe present), and swapped atomically, the install
aborts if the backup cannot be verified, the helper retries
the restore until the exe is verifiably back, and the
installer never deletes its .old copy until the new exe is
verified in place. The close path, tray menu, and watcher
now log every step with exe presence, so a repeat is captured
in the disk log — and, like a crash report, an exe-missing or
close-path anomaly automatically writes a timestamped,
sanitized diagnostics bundle into Downloads to upload (Log
page also has Export logs to Downloads). Same v1.2.6,
rebuilt in place.

Patched 2026-12-28: hardening against Windows Security false
positives, so the app no longer looks like a trojan. Every registry read/write — toggles, tray promotion and
its watcher, backup .reg export — now goes through the
Win32 registry API directly instead of spawning reg.exe;
Start with Windows is a Startup-folder shortcut instead of a
Run-key value (the old value is removed on apply); the exe,
installer, and uninstaller carry real VERSIONINFO identity;
and the installer keeps the previous exe until the new one
is verified in place, restoring it if extraction is blocked.
Logs gained startup version/marker/fingerprint/autostart
state, tray-promotion audit counts, registry-write failures,
and an exe-missing line from the update helper naming the
full updater state, all in the bounded on-disk log. Same v1.2.6, rebuilt
in place.

Patched 2026-12-28: the Log page and the Rust panic log now
share one file, %APPDATA%\UtilityCloset\utilitycloset.log,
bounded at 1 MiB from both writers (the old
utilitycloset-diagnostics.log is moved onto it once), so the
log is there even when the app will not open. Startup names
arch/hidden/elevation, an hourly heartbeat proves a
tray-resident session is alive, identical log lines are
throttled with a repeat count, and update checks cache the
release catalog with its ETag and log catalog age and last
successful answer; a rate-limited or failed check says the
catalog state is unknown instead of guessing, and draft or
prerelease answers are refused. Check for updates and
Reinstall / patch now lock (disabled, with progress) from the
first press or the start of an automatic check/download until
a terminal state — up to date, paused, failed, or installing —
so a double-click cannot retrigger them, and the unlock reason
is shown and logged. Screen enters, sidebar button hits,
and action outcomes (with the screen they ran on) are logged
throttled and redacted, and a navigation table mismatch
warns instead of silently showing the wrong page. Same
v1.2.6, rebuilt in place.

Patched 2026-12-28: Copy Log now copies the newest ~24,000
characters of whole, sanitized log lines with a header saying
how many of the total lines are included (and verifies the
clipboard by reading it back), instead of the whole log. A
build that fails to install twice now pauses automatic retry
for at most 24 hours instead of being blocked permanently —
the pause is per build, a re-uploaded build is never blocked,
and a successful install clears it. The update/rollback
helper is now a hidden native copy of the app itself instead
of a batch file, background and diagnostic spawns (GPU probe,
Downloads lookup included) run hidden with no console, and
every console-capable spawn is logged with its pid, exe,
redacted args, creation flags, and parent context so a stray
console window can be traced to its source. SFC and DISM
still open their own visible window, as before. Same v1.2.6,
rebuilt in place.

Patched 2026-12-27: diagnostics and crash reports. The Log page
is now mirrored (redacted, rotating, always on) to
%APPDATA%\UtilityCloset\utilitycloset-diagnostics.log, with
startup/display/elevation, lifecycle and tray changes, every
tool action's result and duration, registry toggle
before/after, tool exit codes, and update trigger/timing.
Uncaught errors and Rust panics (contained at every FFI export)
write a timestamped UtilityCloset-crash-<timestamp>.log —
version, error, stack/backtrace, recent log tail, never
overwritten — into your real Downloads folder. Log redaction
also no longer recompiles its patterns per line. Send log on
the Log page opens a prefilled GitHub issue with the newest
sanitized log lines — you review and submit it yourself;
nothing uploads automatically. Same v1.2.6,
rebuilt in place; the in-app update check offers it as a
patched build.

Patched 2026-12-27: tray readback no longer trusts the bulk registry dump for absent verdicts — probe proved IsPromoted writes landed (direct query 0x1 in both views) while bulk readback reported 71 of 99 forever. Parser is token-based (REG_EXPAND_SZ paths included) and every parser-absent entry is verified by direct per-entry query before counting. Probe and Explorer-stop escalation removed; watcher does plain writes only, Explorer restarts once after a toggle for immediate effect.

Patched 2026-12-26: tray promotion now forces the 64-bit
registry view (/reg:64) for every NotifyIconSettings query,
write, and delete. The app is a 32-bit build, so its plain
reg.exe spawns could be WOW64-redirected away from the view
Explorer reads — writes succeeded yet readback stayed at
71 of 99 promoted with Explorer stopped. The Log names the
view used, probes one written entry in both views as proof,
and caps named unpromoted entries at five plus a count.

Patched 2026-12-26: tray promotion now writes with Explorer
stopped. Every IsPromoted write was succeeding, yet entries
were unpromoted again by readback (71 of 99, 0 failed
writes) — Explorer holds demoted state in memory and
rewrites it over external changes. The toggle stops
Explorer, writes every entry, verifies readback, restarts
Explorer, and re-verifies, naming any entry still
unpromoted (with its ExecutablePath) in the Log. Partial
promotion is a success with an honest report; Audit keeps
the strict all-promoted verdict. The watcher escalates to
one Explorer-aware pass only when the stuck set changes, so
an immovable set never restart-loops Explorer.

Patched 2026-12-26: tray-icon promotion was reading the wrong
registry key — Windows 11 keeps per-icon entries under
HKCU\Control Panel\NotifyIconSettings, not Explorer, so
enumeration found zero entries in every hive and the toggle
failed verification. Fixed the path; apply is now
partial-tolerant (unwritable entries are named in the Log
instead of failing the whole toggle), diagnostics name the
hive and promoted counts before/after, and the watcher's
no-entries warning repeats at most every 10 minutes instead
of every 30 seconds. The update helper's result line now
names the install directory it checked the marker in.

Patched 2026-12-26: "Always show all taskbar tray icons" is
enforced properly — every registered icon counts (one with no
IsPromoted value is hidden, not nonexistent; the old audit
passed vacuously at "0 of 0" and the watcher never acted), the
interactive user's hive is resolved when elevation lands in a
different account, the watcher re-promotes every 30 seconds,
and turning it off restores each icon's previous setting. Also
fixed the update helper rolling back good installs: it checked
for the new build under Program Files while the installer lands
in Program Files (x86).

Patched 2026-12-24: failed-install guard — if the installer
exits cleanly but the new build cannot be proven landed (its
version marker is missing, unchanged, or wrong), the previous
build is restored instead of relaunching the unproven one. A
build that fails to land twice stops auto-retrying instead of
retrying every check forever; Check for updates and
Reinstall / patch still install it manually, and a re-uploaded
build is offered again automatically. A new build that crashes
on its first launch now rolls back to the previous build on
its next start and is blocked the same way. Busy/fullscreen
restart deferral is unchanged.

Patched 2026-12-24: update timing simplified — an update
installs and restarts as soon as it is found, deferring
only for a fullscreen app or busy work.

Patched 2026-12-24: faster startup and a smaller installer —
the startup reads (toggle states, printers, mapped-drive
detection) now run in parallel instead of one after another,
a dead Copilot-app check that cost 0.6–2.5 s of PowerShell on
every launch is gone (nothing in the UI ever read it), and
the installer uses solid LZMA compression.

Updates now install themselves. Utility Closet checks on
opening and periodically while it runs (tray included), and a
new version or same-version patched build downloads, verifies
(SHA-256 against GitHub), installs silently and relaunches
with no press needed — hidden in the tray if it was hidden,
visible if it was visible. The sidebar button still checks
manually and installs right away. Automatic restarts wait out
only busy operations and a fullscreen app
(during a fullscreen game the download and verification still
happen silently in the background — no focus steal, no prompt —
and only the restart waits for a safe moment). A failed install rolls back to the
previous build; the sidebar shows an auto-update status line,
and after an update a dismissible note shows what changed.

Patched 2026-12-24: auto-update audit fixes — the silent
installer is now waited on so proof/rollback/relaunch cannot
race it, download verification fails closed when GitHub reports
no size or SHA-256 digest, automatic downloads are paced in the
background so a fullscreen game is not disturbed, and a manual
install deferred by busy work keeps its bypass.

Patched 2026-12-24: removed the staged-rollout wait (non-server
machines no longer wait about an hour, server copy no longer
goes first) — updates install as soon as they are found.

The "Print Screen opens Snipping Tool" toggle is removed,
hotkey, keyboard hook and all. Your current Windows Print
Screen setting is left exactly as it is — change it in Windows
Settings > Accessibility > Keyboard if you want it different.

Also faster: the tray poll no longer spawns an isolate every
700 ms, the tray watcher reads the registry with reg.exe
instead of launching PowerShell every minute, startup state
reads run in parallel, download progress and log lines batch
their UI updates, and installer verification streams instead
of loading the whole file into memory.

## What's new in v1.2.5

Two new Windows Annoyances toggles. "Print Screen opens Snipping
Tool (always a new snip)" makes Print Screen start a fresh snip
session every time, even when Snipping Tool is already open
(off by default; every press is logged, with retries if Snipping
Tool does not open). "Hide shortcut arrows" removes the arrow
overlay from shortcut icons. Audit and Reset to defaults cover
both. The whole app also got a blue theme: deep navy cards, cyan
accent, pill switches.

Patched Dec 21: Start with Windows (minimized to tray) and
Close minimizes to tray are on by default for fresh installs;
existing choices are kept. Print Screen presses are caught with a
keyboard hook so every press is logged and starts a new snip
even when Utility Closet is focused; Log page follows new
lines live; repair button hierarchy made consistent.

Patched Dec 21: theme made blacker — near-black background and
sidebar, charcoal-navy cards, blue accents kept. Earlier that
day the blue theme was polished — sidebar icons, aligned
toggle grid, clearer button hierarchy. Audit no longer flags a
lower (stronger) WaitToKillServiceTimeout as weaker.

## What's new in v1.2.4

Fixes the Start with Windows toggle reporting failure when it had
actually worked, and update checks now repeat while the app sits
in the tray.

Patched Dec 21: new app icon (installer, shortcuts, tray, and
title bar), with cache-busted icon filenames so Windows picks it
up instead of the cached old one; corners fixed to transparent
(no grey fill), icon files renamed again to bust caches. No
other changes.

## What's new in v1.2.3

Resident tray mode: a tray icon is always present while the app
runs (click to open, right-click for Open / Quit). Two new
checkboxes under Windows Annoyances: "Start with Windows
(minimized to tray)" boots it hidden in the tray at sign-in, and
"Close minimizes to tray" makes X hide the window instead of
quitting. While resident, a watcher re-promotes newly registered
tray icons every minute so "Always show all tray icons" stays in
effect for apps that appear later. Audit covers both new toggles.

Patched 2026-12-18: layout rework so maximized windows are not
mostly empty — sections use two columns where wide (Overview,
Backup, Repairs, and the Annoyances toggles), the printer list
and Log fill the window height, and the UI scales up larger.
Everything stays visible at any window size, same scale on
every tab.

## What's new in v1.2.2

Audit button under Windows Annoyances: checks every checked toggle
against the actual registry and system values, since a Windows
update can quietly reset them. It reports pass or drift per toggle
and offers to reapply anything that drifted. It also flags
settings an older version applied more weakly (tray global switch
without per-app promotion, Copilot policy without uninstalling
the app) as weaker than current, and reapplying upgrades them. Long operations
everywhere (drives, printers, repairs, resets, updates, toggles)
now show a labeled progress bar and a completion popup, success
or failure.

Patched 2026-12-18: the UI scales to fit the window, both
width and height, so everything in a section stays visible at
any size with no scrolling. Cards stretch to fill the width and
keep their natural height stacked at the top; shrinking scales
everything down proportionally, maximizing scales it up. The
scale is the same on every tab, and a follow-up patch fixed
buttons in the lower part of the window (like Audit) not
responding to clicks when the window was scaled down.

## What's new in v1.2.1

Classic context menu toggle under Windows Annoyances: right-click
shows the full menu directly, no Shift or "Show more options" needed.
Reversible, and it asks before restarting Explorer. Also, turning
Copilot back on now verifies the app actually reinstalled and tries
to restore its taskbar pin.

Patched 2026-12-18: the Copilot toggle now checks its work when it
finishes (policy, app, taskbar pin) and shows a completion prompt
listing each check. A failed check shows what went wrong and writes
the details to the Log. Turning it back on also launches Copilot
once after reinstalling, since the taskbar icon often only appears
after a first run, and a labeled progress bar shows each step while
the toggle works. The tray-icons toggle is more aggressive now too:
it promotes every per-app icon, reapplies after restarting Explorer,
and verifies the result.

## What's new in v1.2.0

Self-update, borrowed from my Homestead app. On opening, the app checks
GitHub for a newer version, and also for a same-version patched build
(by comparing the release asset's fingerprint). **Update now** downloads
the installer, verifies it against GitHub's size and SHA-256 digest,
installs silently, and relaunches. Dismissing an update quiets that
exact build only; **Check for updates** always shows it again. If
anything fails, you get **Run installer manually** and **Open releases
page** instead of being stranded. Older release notes are on the
[Releases](https://github.com/shawnrodis/UtilityCloset/releases) page.

## Features

- **Network Drives & Locations:** map and unmap drives, plus
  network-location shortcuts in This PC. Up to 12 rows, saved to
  `UtilityCloset.ini` next to the exe and restored on launch. Drives
  the PC already has are picked up on launch too.
- **Printers:** queue printer paths and add them all at once (up to 6
  rows), set a default, or remove an installed printer.
- **Backup & Restore:** export mapped drives, installed printers, and
  monitor layout (position, size, primary, orientation, refresh rate)
  to `Documents\Utility Closet\UtilityCloset-Backup.json`, then import
  them back on the same or another PC. Displays that are not connected
  are skipped. Display registry keys are also saved as `Display-*.reg`
  fallbacks, and monitor layout can be detected and applied on its own.
  Delete Backups removes only the known backup files.
- **Repairs:** System File Checker (`sfc /scannow`) and DISM Check,
  Scan, and Restore Health, each in its own window. Display Cache
  deletes the GPU display-configuration registry keys (restart needed
  after). Icon Cache clears the icon cache and restarts Explorer.
- **Windows Annoyances:** force shutdown or restart, instantly close
  frozen apps, Windows welcome experience, always show all tray icons,
  Microsoft Copilot (off uninstalls the app, on reinstalls it via
  winget; Microsoft 365 Copilot is left alone), the classic
  Windows 11 context menu (full right-click menu, no Shift needed),
  and hiding shortcut arrows. Reset to defaults
  covers every toggle on the page.
- Log with Copy Log, Check for updates, Reinstall / patch, and About.

A few safety notes: force shutdown and restart give no warning, so save
your work first. The cache resets and Copilot toggle change real system
state, which is why the app asks for administrator rights up front.

## Building

Rust core (`rust/`) with a Flutter UI (`lib/`), joined by a plain C ABI.
The exact Windows build steps live in `.github/workflows/windows.yml`:
build the Rust core, build the Flutter Windows app with an
administrator manifest, bundle the core DLL, and package with the NSIS
installer in `installer/`. The old egui version is preserved on the
`egui-legacy` branch.

## Donations

Free and open source, and staying that way. If it helped and you want
to say thanks: [Venmo @Shawn-Rodis](https://venmo.com/u/Shawn-Rodis) or
[Cash App $ShawnRodis](https://cash.app/$ShawnRodis). Entirely optional.

## License

GPL-3.0, see [LICENSE](LICENSE). Copyright (c) 2026 Shawn Rodis.

**Patched 2026-12-27:** crash hardening after a crash-on-open report — Rust panics are contained at the FFI boundary instead of aborting the app, tray readback direct queries are capped and timed out fail-soft, the watcher does no tray readback in the first 90 seconds after launch, and panics/contained failures log to %APPDATA%\UtilityCloset\utilitycloset.log, readable without opening the app.

