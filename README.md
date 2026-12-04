# Xguard

Native Universal macOS security, software update, LaunchAgent audit, APFS snapshot, backup, and battery telemetry companion built in SwiftUI (`arm64` + `x86_64`).

---

## Features

- **Unified App & CLI Updater**: Detects updates across `/Applications` bundles (Sparkle appcasts & vendor feeds), Homebrew Formulae & Casks, `npm`, `pipx`, and Mac App Store (`mas`), with **Apple Team ID pinning** and per-app backup before replacement.
- **LaunchAgents & LaunchDaemons Security Monitor**: Audits `~/Library/LaunchAgents`, `/Library/LaunchAgents`, and `/Library/LaunchDaemons` with code-signature verification (`codesign`), orphan detection, pause/enable/delete controls, and a persistent **Trusted Agents** allowlist (`Trust` / `Untrust`) that automatically re-flags if a binary path or Team ID ever changes.
- **Safety-First Confirmation Modals**: Every sensitive system change (deleting or pausing LaunchAgents/Daemons, toggling Startup Items, deleting APFS snapshots, restoring/removing backups, or applying `pmset` power edits) displays a detailed confirmation dialog summarizing exact targets and impact before executing.
- **MacBook Power & Battery Telemetry**: 24-hour battery & charger timeline (`pmset -g log`), cycle count & health diagnostics, live wattage/temperature readout (`ioreg`), and side-by-side Battery / Power Adapter `pmset` configuration.
- **APFS Snapshots & App Backups**: Inspect, create, restore, or prune Time Machine / APFS local snapshots and pre-update app archives with SHA-256 verification.
- **Live macOS Security LEDs**: At-a-glance status for Application Firewall, Stealth Mode, FileVault, Gatekeeper, XProtect, and SIP.
- **Built-in Audit & Zero-Token Self-Updates**: Runs integrity checks across dependencies and checks public GitHub Releases directly—no account, API key, or GitHub token required.

---

## Screenshots & Demo

<!-- Replace these paths with captures from docs/ once added to your repository -->
| Dashboard & Updates | LaunchAgents Audit & Trust | Battery & Power (`pmset`) |
| :---: | :---: | :---: |
| ![Xguard Dashboard](docs/screenshot-dashboard.png) | ![Xguard Agents](docs/screenshot-agents.png) | ![Xguard Power](docs/screenshot-power.png) |

---

## macOS Compatibility

- **Supported macOS**: **macOS 14.0 (Sonoma)** through **macOS 15 (Sequoia)** and **macOS 26 (Tahoe)**.
- **Architectures**: Universal Binary (`arm64` Apple Silicon M1–M4 + `x86_64` Intel).

---

## Installation

Download the latest release from [GitHub Releases](https://github.com/ranx-xerox/Xguard/releases/latest):

### Option 1 — Drag & Drop Disk Image (Recommended)
1. Download **`Xguard-Universal.dmg`** (and optionally `Xguard-Universal.dmg.sha256`).
2. Open `Xguard-Universal.dmg` and drag **`Xguard.app`** into the **`Applications`** folder shortcut.

### Option 2 — macOS Installer Package
1. Download **`Xguard-Universal.pkg`** (and optionally `Xguard-Universal.pkg.sha256`).
2. Double-click `Xguard-Universal.pkg` and follow the macOS Installer steps (installs `/Applications/Xguard.app` and the optional CLI helper `~/.local/bin/sequoia-autoupdate.sh`).

### Verify Download Integrity (Optional)
```bash
shasum -a 256 -c Xguard-Universal.dmg.sha256
# or
shasum -a 256 -c Xguard-Universal.pkg.sha256
```

---

## First Launch & Gatekeeper (No Paid Apple Developer Certificate)

Xguard is ad-hoc signed and open source rather than notarized with a paid Apple Developer Program certificate. On macOS Sonoma / Sequoia / Tahoe, macOS will show a standard Gatekeeper notice the first time you open it:

1. Try opening **`/Applications/Xguard.app`** once (click **Done** / **OK** if blocked).
2. Open **System Settings → Privacy & Security**, scroll down to the Security section, and click **Open Anyway** next to *"Xguard.app was blocked to protect your Mac"*.
3. Confirm with Touch ID or your Mac password. You only need to do this once per machine.

Prefer to compile directly from source on your own Mac? Run the included Universal builder script:
```bash
chmod +x ./build-xguard-universal.command
./build-xguard-universal.command
```
This compiles `Xguard.app` locally for both `arm64` and `x86_64` and exports both `Xguard-Universal.dmg` and `Xguard-Universal.pkg` to `~/Desktop/`.

---

## Privacy & Local Storage

- **100% Local Execution**: No telemetry, analytics, cloud accounts, or external tracking.
- **Zero GitHub Tokens**: Update checks use the public GitHub Releases API read-only; no credentials or Personal Access Tokens are stored or requested.
- **Local Configuration**: Preferences, pins, and trusted agents are stored locally under `~/.config/sequoiaguard/` and `~/Library/Preferences/`.

---

## License

Released under the [MIT License](LICENSE).
