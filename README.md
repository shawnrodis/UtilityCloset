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

Tray app with background automatic updates, Send log, and crash reports to Downloads. Patched 2026-12-31: updates download a small delta against the cached previous installer when one matches, verified by hash with a full-download fallback, and CI builds use exact-key caches with a weekly cold build. Patched 2026-12-30: update proof by payload hash/build stamp (a same-version reinstall no longer reads as a failure), health line at the top of copied logs, pre-update disk/clock warnings, and UI-stall logging. Older notes are on the [Releases page](https://github.com/shawnrodis/UtilityCloset/releases).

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

