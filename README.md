# Greencord

A lightweight, native Apple Silicon macOS app for **wired USB** and **wireless Quick Share (Wi-Fi)** file transfers between your Mac and any Android phone.

Zero Electron. Zero `libmtp`. Zero `libusb`. Zero Android companion app or browser uploads. Powered by a pure-**Rust (`nusb`, direct macOS IOKit)** MTP engine and a native **Swift 6 / Network.framework / CryptoKit** Quick Share engine (**macOS 15 Sequoia+** vibrancy + full **Liquid Glass on macOS 26+**).

## Features

- **Two-Way Quick Share (Wi-Fi LAN)** — Works natively with your Android phone's built-in **Quick Share** on the same Wi-Fi network (or mobile hotspot), with zero Android app and zero browser tabs:
  - **Phone → Mac:** Your Mac appears directly inside Android's Quick Share sheet. Supports files, text snippets, and links with a native **Accept / Decline** sheet and matching 4-digit **PIN**. Saves received files to `~/Downloads` by default (configurable in *Settings → Quick Share*).
  - **Mac → Phone:** Send files wirelessly from the **Quick Share drop zone** (available even when no USB cable is plugged in) or directly from the **Menu Bar** once Quick Share (*Everyone*) is open on your phone.
  - Supports modern hidden-name Android Quick Share broadcasts (17-byte `n=` mDNS records), atomic `.part` receiving, live MB/s & ETA in the Transfers popover, and **Show in Finder** on completed files.
  - Implemented from scratch in MIT-licensed Swift (`QuickShareCore`) using native Bonjour (`_FC9F5ED42C8A._tcp`), P-256 UKEY2 handshake, and `AES-256-CBC` + `HMAC-SHA256`. *(Requires both devices on the same local Wi-Fi/hotspot; off-Wi-Fi AirDrop/Wi-Fi Direct isn't exposed to third-party macOS apps.)*
- **Smart Auto-Open & Auto-Close on USB Connect** — A lightweight background USB watcher (`greencord-watcher`, 0% idle CPU) manages Greencord's lifecycle automatically:
  - Verifies the phone exposes real MTP storage (`max_capacity > 0`) before launching, so plugging in while locked or in **No data transfer** mode won't pop the app open unnecessarily.
  - Launches automatically and loads your files right away as soon as you switch to **File Transfer** (with immediate loading feedback).
  - Detects when you switch back to **No data transfer** or unplug (when idle with no active transfers, dialogs, Quick Share prompts, or Settings open), clears stale files, closes cleanly, and re-arms itself so switching back to **File Transfer** reopens Greencord. Manually quitting (`⌘Q`) keeps it closed until you replug.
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

1. **Gatekeeper (unsigned open-source build):** Because Greencord is free and open source (MIT License) without paid Apple notarization, macOS may show a one-time *"Apple could not verify Greencord"* warning on first open. Either go to **System Settings → Privacy & Security → Open Anyway**, or run:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Greencord.app
   ```

2. **Quick Share Local Network Permission:** For wireless Quick Share to discover and advertise on Wi-Fi, enable **Greencord** in **System Settings → Privacy & Security → Local Network**, then click **Retry** (or relaunch). If you update an ad-hoc build and Quick Share stops discovering, toggle **Greencord** **OFF → ON** in Local Network (and allow incoming connections if macOS **Firewall** is enabled).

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

# 5. Package compressed DMG installer (dist/Greencord-0.2.0-arm64.dmg)
./scripts/build-dmg.sh
```

## License

[MIT License](LICENSE) © 2026 Greencord Contributors
