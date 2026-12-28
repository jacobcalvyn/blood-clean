# Blood Clean

A native macOS cleaner, disk analyzer, application uninstaller, duplicate finder, and performance monitor built with **Blood (`v0.0.25`)**, **Metal GPU UI (`pkg/ui` + `ui.app.Runner`)**, and a thin Objective-C/C bridge (`native/macos_bridge.m`) for Apple Silicon Macs.

## Architecture

- **100% Native Desktop App** — No WebView, no Electron, no browser runtime. Uses Blood's native Metal renderer with macOS unified sidebar titlebar, **Light Mode default (macOS Aqua + Apple Blue/Teal)** with a live **Light/Dark** toggle (`Cmd+Shift+D`, sidebar Sun/Moon button, or `--dark` flag), native Apple SF Symbols, real `NSWorkspace` app/file icons, and background `std.tasks.PoolTasks` worker threads so scans never block UI frames.
- **Safety-First by Design**:
  - Starts in **Dry Run (Preview)** mode by default so you can inspect every scan and simulate cleanups before modifying disk.
  - Live cleanups move items to **macOS Finder Trash** (`NSFileManager.trashItemAtURL`) rather than unrecoverable `rm -rf`.
  - Hard-coded protection rules (`src/safety.blood`) block `/System`, SIP directories, top-level home anchors, Keychains, `.ssh`, `.gnupg`, `.aws`, and `.blood`.
  - Thread safety is statically enforced by Blood: `shareable extern service MacSys` exposes only thread-safe POSIX/Mach/IOKit/Foundation queries to background workers, while `extern service MacUiSys` restricts AppKit/Trash mutations strictly to the main UI thread.

## Modules

1. **Smart Care** — Live Macintosh HD segmented storage bar, precision Metal radial disk gauge, one-click scan across System Junk, My Clutter, Applications, and Performance, live top memory processes, quick maintenance controls, and session safety audit log.
2. **Cleanup (System Junk)** — Split master-detail scanner for User App Caches, App Logs, Xcode & Apple Dev Junk, Developer Package Caches (Homebrew, npm, pnpm, Yarn, Bun, Cargo, Go, pip, uv, Gradle, CocoaPods), Browser Caches (bookmarks/cookies/passwords untouched), AI & Model Caches (unchecked by default for review), and User Trash.
3. **Space Lens** — Interactive Metal concentric Sunburst ring + ranked columnar drill-down explorer measuring real APFS disk blocks via `lstat` without following symlinks.
4. **My Clutter** — 2-stage BLAKE3 duplicate detector (size bucketing → 4 KiB head/tail BLAKE3 → full streaming 64 KiB BLAKE3 verification with Smart Select "Keep Original"), Large & Old Files (`>= 50 MB`), and forgotten `.dmg`/`.pkg`/`.iso`/`.xip` Downloads installers.
5. **Applications Uninstaller** — Scans `/Applications` and `~/Applications`, parses binary/XML `Info.plist` natively, inspects Mach-O headers via Blood's `binfmt` to highlight **Universal Binaries** (with estimated `x86_64` slice footprint) and Intel Rosetta apps, detects running apps, and maps `~/Library/*` leftovers.
6. **Performance & Maintenance** — Live Mach/IOKit Memory, CPU, APFS Storage/Purgeable, Thermal, Uptime, and Battery telemetry, `libproc` top memory processes, LaunchAgents/LaunchDaemons inspector, and safe user-scoped maintenance tasks (Flush DNS, Clear QuickLook Cache, Reload QuickLook Generators, Reset User Font Cache, Empty Trash).

## Shortcuts & CLI Flags

- `Cmd+1` .. `Cmd+6` — Switch between modules
- `Cmd+R` — Scan or refresh active module
- `Cmd+Shift+D` — Toggle Light / Dark appearance live
- `Esc` — Close confirmation dialog or cancel active scan
- `--dark`, `--tab=cleanup|space|clutter|apps|perf`, `--autoscan` — Optional launch flags

## Build, Test & Run

```sh
# Typecheck, lint, and run unit/integration tests
blood check
blood lint
blood test

# Run directly in native Metal window
blood run --release

# Build a double-clickable macOS .app bundle in dist/Blood Clean.app
chmod +x scripts/bundle_app.sh
./scripts/bundle_app.sh
open "dist/Blood Clean.app"
```
