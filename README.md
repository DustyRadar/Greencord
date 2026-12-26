# Greencord

A lightweight, native Apple Silicon macOS app for **wired USB file transfers** between your Mac and any Android phone.

Zero Electron. Zero `libmtp`. Zero `libusb`. Powered by a pure-**Rust (`nusb`, direct macOS IOKit)** MTP engine with a native **Swift 6 / SwiftUI** interface (**macOS 15 Sequoia+** vibrancy + full **Liquid Glass on macOS 26+**).

## Features

- **Smart Auto-Open & Auto-Close on USB Connect** — A lightweight background USB watcher (`greencord-watcher`, 0% idle CPU) manages Greencord's lifecycle automatically:
  - Verifies the phone exposes real MTP storage (`max_capacity > 0`) before launching, so plugging in while locked or in **No data transfer** mode won't pop the app open unnecessarily.
  - Launches automatically and loads your files right away as soon as you switch to **File Transfer** (with immediate loading feedback and a progress bar).
  - Detects when you switch back to **No data transfer** or unplug (when idle with no active transfers, dialogs, or Settings open), clears stale files, closes cleanly, and re-arms itself so switching back to **File Transfer** reopens Greencord. Manually quitting (`⌘Q`) keeps it closed until you replug.
  - Automatically registers and reloads its LaunchAgent when installed or updated in `/Applications`. Configurable in *Settings → Auto-Open*.
- **Open & Preview Without Manual Copying**
  - **Quick Look (`Space`)** for files and folders (shows folder contents breakdown & total size) backed by an auto-managed LRU preview cache (default 2 GB cap).
  - **Native Video Playback & Streaming** via a pure AppKit `AVPlayerView` window and authenticated loopback HTTP range server (`GetPartialObject64` / ADB byte-range reads). For containers macOS doesn't decode natively (`.mkv`, `.avi`, `.webm`), streams via IINA/VLC/mpv if installed or offers a temporary copy.
  - **Open in Default App + Edit-Back** — Double-click a file, edit & save in your default Mac app, and Greencord offers to save changes back to your phone.
- **Full Drag & Drop + Clipboard**
  - Drag files or folders onto any **folder row**, **grid folder tile**, or **breadcrumb pill** to move them directly inside your phone.
  - Drag files straight to **Desktop / Finder / Mail** via native macOS `NSFilePromiseProvider` with live transfer progress and atomic `.greencord-part` verification.
  - `Copy` (`⌘C`) and `Paste` (`⌘V`) copy real files between your phone, Finder, and other phone folders.
- **Dual-Engine USB Transport**
  - **MTP (Default)** — No Developer Options or USB Debugging needed. Pure-Rust `nusb` direct IOKit engine with fast `GetObjectPropList` listing, full 64-bit (>4 GB) file support, and cancellation/timeout drain recovery.
  - **ADB Mode (Optional)** — Automatically appears in the sidebar when *Developer Options → USB Debugging* is enabled for faster USB 3.x and batch photo transfers.
- **Modern Native macOS UI** — List & Grid views, dynamic folder window titles, sidebar hidden by default (`⌥⌘S`), instant per-folder scroll restoration on Back/Forward, Safari-style two-finger swipe navigation, Dual-Pane Mac view (`⌘D`), filter chips (`All · Photos · Videos · Audio · Docs`), `⇧`-click / `⌘`-click multi-select, transfer queue with live MB/s & ETA, Menu Bar companion, USB 2.0 cable detection, and conflict diagnostics (`ptpcamerad`, Image Capture, legacy Android File Transfer).

## Installation (DMG Releases)

1. Download the latest `Greencord-<version>-arm64.dmg` from **Releases**.
2. Open the DMG and drag **Greencord** into **Applications**.
3. If you previously used Google's legacy **Android File Transfer**, remove its background helper from **System Settings → General → Login Items** (and delete `~/Library/Application Support/Google/Android File Transfer/` if present) so it doesn't compete for the USB connection.

### First Launch Note

Because Greencord is free and open source (MIT License) without paid Apple notarization, macOS may show a one-time *"Apple could not verify Greencord"* warning on first open. Either open it once, go to **System Settings → Privacy & Security → Open Anyway**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Greencord.app
```

## Keyboard & Trackpad Shortcuts

| Shortcut | Action |
| --- | --- |
| `Space` | Quick Look selected file or folder (press again to close) |
| `Escape` | Close Quick Look / video preview |
| `↑` / `↓` | Move selection |
| `⌘`-click / `⇧`-click | Toggle / range multi-select |
| Two-finger swipe / `⌘[` / `⌘]` | Back / Forward |
| `⌘O` | Open selected item |
| `⌘I` | Get Info |
| `⌘C` / `⌘V` | Copy / Paste real files |
| `⌘N` | New Folder |
| `⌘U` | Add Files from Mac |
| `⌘D` | Toggle Dual-Pane Mac side-by-side view |
| `⌥⌘S` | Show / Hide Sidebar |
| `⌘F` | Filter current folder |
| `⌘R` | Refresh current folder |
| `⌘⌫` | Delete selected items |

## Building from Source

### Prerequisites
- macOS 15+ (Apple Silicon `arm64`)
- Command Line Tools (`xcode-select --install`) or Xcode
- Rust toolchain (`rustup` or `brew install rust`)
- Optional for ADB mode: `brew install --cask android-platform-tools`

### Build, Test & Package
```bash
# 1. Test the Rust MTP core
cargo test --workspace

# 2. Optional CLI USB diagnostic spike
cargo run -p greencord-probe -- diagnose
cargo run -p greencord-probe -- probe
cargo run -p greencord-probe -- ls DCIM/Camera

# 3. Build standalone Greencord.app (bundles Rust core + SwiftUI app + watcher + icon)
./scripts/build-app.sh
open dist/Greencord.app

# 4. Run Swift unit tests
cd app && swift test && cd ..

# 5. Package compressed DMG installer (dist/Greencord-0.1.0-arm64.dmg)
./scripts/build-dmg.sh
```

## License

[MIT License](LICENSE) © 2026 Greencord Contributors
