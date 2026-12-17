# The Utility Closet

An all-in-one Windows maintenance app: network drive mapping, bulk printer
setup, backup and restore of drives, printers and monitor layout, System
File Checker and Windows image repair, display cache reset, and icon cache
rebuild — plus switches for common Windows annoyances — in one window,
no bloat, no command line needed.

Built with [Rust](https://www.rust-lang.org/) (core logic) and
[Flutter](https://flutter.dev/) (UI), RustDesk-style: the Rust core
handles drives, printers, repairs, annoyances, and backup/restore, and
the Flutter UI calls it through a plain C ABI. No egui — the egui
version is preserved on the `egui-legacy` branch.

Distributed as an installer, no dependencies, no console window.
Requests administrator rights on launch (every tool needs them) — the
installer is admin, and the Windows runner manifest is patched to
`requireAdministrator` in the build workflow.

## Screenshots

<p align="center">
  <img src="assets/screenshot-overview.png" alt="The Utility Closet Overview: network drives, printers, backup, and Windows annoyances at a glance" width="640">
</p>

<p align="center">
  <img src="assets/screenshot-network-drives.png" alt="Network Drives & Locations: drive-letter mappings and network-location shortcuts" width="640">
</p>

<p align="center">
  <img src="assets/screenshot-printers.png" alt="Printers: queue printer paths, add them in bulk, set the default" width="640">
</p>

<p align="center">
  <img src="assets/screenshot-backup-restore.png" alt="Backup & Restore: export and import drives, printers, and monitor layout" width="640">
</p>

<p align="center">
  <img src="assets/screenshot-repairs.png" alt="Repairs: System File Checker, DISM image repair, display cache, and icon cache" width="640">
</p>

<p align="center">
  <img src="assets/screenshot-annoyances.png" alt="Windows Annoyances: forced shutdown, instant close, welcome experience, tray icons, and Copilot toggles" width="640">
</p>

## What's new in v1.2.0

- **Auto-update, Homestead-style.** Every opening checks GitHub for a
  newer version — and for a same-version *patched* build, by comparing
  the release asset fingerprint (`name|size|updated_at|digest`) with
  the asset this install came from. **Update now** downloads the
  installer, verifies it (exact name, size, MZ header, SHA-256 against
  GitHub's digest), installs it silently, and relaunches the app.
  Dismissing is per asset: that exact build stays quiet on opening,
  a newer or re-patched build asks again, and **Check for updates**
  always shows it. If anything fails, **Run installer manually** and
  **Open releases page** are offered instead of stranding you.

## Download

Grab the latest `UtilityCloset-Setup-vX.Y.Z.exe` installer from
[Releases](https://github.com/shawnrodis/UtilityCloset/releases) and run it —
requires administrator. Installs to `%PROGRAMFILES%\UtilityCloset` with
Start Menu and desktop shortcuts plus an uninstaller.

## Features

- **Network Drives & Locations** — map/unmap drives with `net use`, plus
  network-location shortcuts in This PC. Starts with one blank X row;
  Add Drive for more, up to 12 rows. The list is saved to
  `UtilityCloset.ini` next to the exe and restored on launch, and the
  list is scanned on launch so drives this PC already has appear too.
- **Printers** — queue up printer paths, Add Printers adds them all at
  once (up to 6 rows); select an installed printer to set it as default
  or remove it.
- **Backup & Restore** — Export snapshots live mapped drives, installed
  printers, and full monitor layout (position, size, primary, orientation,
  refresh rate) plus app rows, to `Documents\Utility Closet\UtilityCloset-Backup.json`;
  Import maps drives back, re-adds network printers, and applies the
  monitor layout to currently-connected displays (missing skipped).
  Display registry keys are also saved as Display-*.reg fallbacks.
  Detect Monitors / Apply Monitor Layout work on their own via
  Monitor-Layout.json. Delete Backups removes only the known backup files.
- **System File Checker** — launches `sfc /scannow` in its own window.
- **DISM — Windows Image Repair** — Check Health, Scan Health,
  Restore Health, each in its own window.
- **Display Cache** — deletes the GPU display-configuration registry keys.
  Restart required afterwards.
- **Icon Cache** — clears the icon cache, restarts Explorer, offers a reboot.
- **Windows Annoyances** — Force shutdown / restart (no warning),
  Instantly close frozen apps, Windows welcome experience, Always show
  all tray icons, Microsoft Copilot (off uninstalls the app, on
  reinstalls it via winget; Microsoft 365 Copilot left alone), and
  Reset to defaults covering every toggle on the page.
- **Log + Copy Log**, **auto-update on opening** (new versions and
  same-version patched builds via asset fingerprint; verified
  download, silent install + relaunch, per-asset dismiss, manual
  fallback), **Check for updates**, **Reinstall / patch**, **About**.
- Follows the Windows light/dark app theme. Teal accent, sidebar
  navigation + Overview dashboard.

Windows-only. No Mac port, by design.

## Project layout

```
UtilityCloset/
├── lib/main.dart          # Flutter UI (1:1 with egui, same sections/labels/buttons)
├── lib/rust_bridge.dart   # Manual C-ABI FFI bridge (NOT flutter_rust_bridge)
├── rust/src/lib.rs        # Rust core (cdylib utility_closet_core.dll)
├── rust/Cargo.toml
├── installer/installer.nsi # NSIS admin installer
├── assets/                # icon, manifest (requireAdministrator)
└── .github/workflows/windows.yml  # Windows build (added via web UI)
```

## Build from source (Windows)

See `.github/workflows/windows.yml` for the exact steps: build the Rust
core with `cargo build --release --manifest-path rust/Cargo.toml`, then
`flutter create --platforms=windows`, copy `lib/` + `pubspec.yaml`,
patch the runner manifest to `requireAdministrator`, build with
`flutter build windows --release`, copy `utility_closet_core.dll` into
the Release folder, zip, and run the NSIS installer.

## Donations

The Utility Closet is free and open source, and it will stay that way.
If it helped you and you'd like to say thanks, donations are
completely optional — any amount is good, and no amount is expected.

- **Venmo:** [@Shawn-Rodis](https://venmo.com/u/Shawn-Rodis)
- **Cash App:** [$ShawnRodis](https://cash.app/$ShawnRodis)

## License

GPL-3.0 — see [LICENSE](LICENSE). Copyright (c) 2026 Shawn Rodis.
