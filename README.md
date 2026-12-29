# Blood Clean

Blood Clean is a native macOS cleaner, disk analyzer, application uninstaller, duplicate finder, and performance monitor for Apple Silicon Macs. It is written in **Blood (`v0.0.26`)** with Metal GPU rendering (`pkg/ui`, `ui.app.Runner`, `ui.desktop`, and `motion`) and a thin Objective-C/C macOS bridge (`native/macos_bridge.m`).

## Architecture

- **Native Metal desktop UI:** Renders directly with Blood's GPU UI stack (`pkg/ui`) inside a unified macOS sidebar window. It defaults to Light Mode (macOS Aqua) with a live Light/Dark toggle (`Cmd+Shift+D`, sidebar Sun/Moon button, or `--dark`). Icons come from Apple SF Symbols and `NSWorkspace`, and background `std.tasks.PoolTasks` workers keep scans off the UI thread.
- **Dry Run by default:** Launches in Preview mode so you can inspect scan results and simulate cleanups before changing files on disk.
- **Reversible live cleanup:** Moves cleaned items to macOS Finder Trash (`NSFileManager.trashItemAtURL`) instead of permanently deleting them.
- **Protected paths & hardened maps:** Hard-coded checks in `src/safety.blood` block `/System`, SIP directories, top-level home folders, Keychains, `.ssh`, `.gnupg`, `.aws`, `.kube`, and `.blood`. Untrusted filesystem paths and hash buckets use SipHash-keyed `std.SecureMap`, and cross-thread scan generation counters sit in `std.sync.CachePadded<Atomic<u64>>`.
- **Compile-time thread separation:** `shareable extern service MacSys` exposes read-only POSIX, Mach, IOKit, and Foundation queries to worker threads. `extern service MacUiSys` restricts AppKit and Finder Trash calls to the main UI thread.

## Modules

1. **Smart Care:** Shows a segmented Macintosh HD storage bar, radial disk usage gauge, and a one-click scan across System Junk, My Clutter, Applications, and Performance. Includes top memory processes, quick maintenance tasks, and a session safety audit log.
2. **Cleanup (System Junk):** Scans User App Caches, App Logs, Xcode & Apple Dev Junk, Developer Package Caches (Homebrew, npm, pnpm, Yarn, Bun, Cargo, Go, pip, uv, Gradle, CocoaPods), Browser Caches (keeping passwords, cookies, and history intact), AI & Model Caches (unchecked by default), and User Trash.
3. **Space Lens:** Pairs an Okabe-Ito 4-series plus Other donut chart with a ranked folder explorer and a native folder picker (`ui.desktop.open_files`). Disk usage is measured from actual APFS allocated blocks via `lstat` without following symlinks.
4. **My Clutter:** Finds exact duplicates with a 2-stage BLAKE3 pipeline (size bucketing, 4 KiB head/tail hash, then full 64 KiB streaming hash) that keeps the oldest copy unselected. Also lists large files (`>= 50 MB`) and forgotten `.dmg`, `.pkg`, `.iso`, and `.xip` installers in `~/Downloads`.
5. **Applications:** Scans `/Applications` and `~/Applications`, reads `Info.plist` files natively, and inspects Mach-O headers via Blood's `binfmt` to flag Universal Binaries (with Intel `x86_64` slice estimates) and Intel apps. Detects running apps and maps `~/Library` leftovers.
6. **Performance & Maintenance:** Reports live Mach and IOKit telemetry for Memory (binary GiB), CPU, APFS Storage and Purgeable space, Thermal state, Uptime, and Battery. Lists top memory processes, audits LaunchAgents and LaunchDaemons, and runs user-scoped maintenance tasks (Flush DNS, Clear QuickLook Cache, Reload QuickLook Generators, Reset User Font Cache, and Empty Trash).

## Shortcuts & CLI Flags

| Input | Action |
| :--- | :--- |
| `Cmd+1` to `Cmd+6` | Switch between the six modules |
| `Cmd+R` | Scan or refresh the active module |
| `Cmd+Shift+D` | Toggle Light and Dark appearance |
| `Esc` | Close a confirmation dialog or cancel an active scan |
| `--dark` | Start the app in Dark Mode |
| `--tab=cleanup\|space\|clutter\|apps\|perf` | Open directly on a specific module |
| `--autoscan` | Run the initial scan automatically on launch |

## Build, Test & Run

To typecheck, lint, and run all 17 unit, headless UI, and `pkg/verify` formal verification tests:

```sh
blood check
blood lint
blood test
blood test --engine vm --tag verify
```

To launch the release binary directly in a native Metal window:

```sh
blood run --release
```

To package a double-clickable macOS bundle at `dist/Blood Clean.app`:

```sh
chmod +x scripts/bundle_app.sh
./scripts/bundle_app.sh
open "dist/Blood Clean.app"
```
