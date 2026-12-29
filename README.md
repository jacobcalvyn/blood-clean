# Blood Clean

Blood Clean is an open-source native macOS cleaner, disk analyzer, application uninstaller, duplicate finder, and performance monitor for Apple Silicon Macs. It is written in **Blood (`v0.0.26`)** with Metal GPU rendering (`pkg/ui`, `ui.app.Runner`, `ui.desktop`, and `motion`) and a thin Objective-C/C macOS bridge (`native/macos_bridge.m`).

> [!WARNING]
> **AI-Built & Pre-Alpha Disclaimer:** Blood Clean was built end-to-end using **Google Gemini** in **Google Antigravity** on top of **Blood (`v0.0.26`, early pre-alpha)**. There is **no guarantee of security, data safety, or production stability**. Blood offers no backward compatibility before `v1.0`, and this project has not undergone an independent security audit. Always keep backups and review results in **Dry Run Mode** before enabling live cleanup.

## Preview

*Rendered with synthetic fixture data via `--demo` in Blood's official `ui.tokens` Light & Dark themes (switchable live to macOS Aqua with `Cmd+Shift+T`).*

| Smart Care (Blood Light, default) | Smart Care (Blood Dark) |
| :---: | :---: |
| ![Blood Clean Smart Care in Blood Light theme](docs/screenshots/smart-care-blood-light.png) | ![Blood Clean Smart Care in Blood Dark theme](docs/screenshots/smart-care-blood-dark.png) |

![Blood Clean Space Lens in Blood Light theme](docs/screenshots/space-lens-blood-light.png)

## Requirements

- **Mac:** Apple Silicon (`arm64`) running macOS 14.4+ (default Blood target: macOS 15.0+)
- **Compiler:** [Blood `v0.0.26`](https://github.com/anomalyco/blood) (pinned in `package.blood`)
- **Tools:** Xcode Command Line Tools 16.3+

## Architecture & Performance

- **Native Metal desktop UI:** Renders directly with Blood's GPU UI stack (`pkg/ui`) inside a unified macOS sidebar window. Defaults to Blood's official `ui.tokens` theme (Blood Crimson + Steel Slate, Light and Dark) with a live switch to macOS Aqua (`Cmd+Shift+T` / sidebar droplet icon) and Light/Dark (`Cmd+Shift+D` / Sun-Moon icon). Warm retained frames allocate `0` heap objects (`@budget(max_heap_allocs: 0)`).
- **APFS batch scanning & multi-core workers:** Measures directory trees via macOS `getattrlistbulk` (with `fstatat` fallback for non-APFS drives), skips non-local and cloud FileProvider mounts, and runs module scans and BLAKE3 hashing in parallel via `std.tasks`.
- **Dry Run by default:** Launches in Preview mode so you can inspect scan results and simulate cleanups before changing files on disk.
- **Reversible live cleanup:** Moves cleaned items to macOS Finder Trash (`NSFileManager.trashItemAtURL`) instead of unlinking them directly.
- **Protected paths & hardened maps:** Hard-coded checks in `src/safety.blood` block `/System`, SIP directories, top-level home folders, Keychains, `.ssh`, `.gnupg`, `.aws`, `.kube`, and `.blood`. Untrusted filesystem paths and hash buckets use SipHash-keyed `std.SecureMap`, and cross-thread scan generation counters sit in `std.sync.CachePadded<Atomic<u64>>`.
- **Compile-time thread separation:** `shareable extern service MacSys` exposes read-only POSIX, Mach, IOKit, and Foundation queries to worker threads. `extern service MacUiSys` restricts AppKit and Finder Trash calls to the main UI thread.

## Modules

1. **Smart Care:** Shows a segmented Macintosh HD storage bar, radial disk usage gauge, and a one-click parallel scan across System Junk, My Clutter, Applications, and Performance. Includes top memory processes, quick maintenance tasks, and a session safety audit log.
2. **Cleanup (System Junk):** Scans User App Caches, App Logs, Xcode & Apple Dev Junk, Developer Package Caches (Homebrew, npm, pnpm, Yarn, Bun, Cargo, Go, pip, uv, Gradle, CocoaPods), Browser Caches (keeping passwords, cookies, and history intact), AI & Model Caches (unchecked by default), and User Trash.
3. **Space Lens:** Pairs an Okabe-Ito 4-series plus Other donut chart with a ranked folder explorer, cached folder navigation, and a native folder picker (`ui.desktop.open_files`). Disk usage is measured in parallel from APFS allocated blocks via `getattrlistbulk` without following symlinks or crossing cloud mounts.
4. **My Clutter:** Finds exact duplicates with a parallel 2-stage BLAKE3 pipeline (size bucketing, 4 KiB head/tail hash, then full 64 KiB streaming hash) that keeps the oldest copy unselected. Also lists large files (`>= 50 MB`) and forgotten `.dmg`, `.pkg`, `.iso`, and `.xip` installers in `~/Downloads` in one pass.
5. **Applications:** Scans `/Applications` and `~/Applications` in parallel, reads `Info.plist` files natively, and inspects Mach-O headers via Blood's `binfmt` to flag Universal Binaries (with Intel `x86_64` slice estimates) and Intel apps. Detects running apps and maps `~/Library` leftovers.
6. **Performance & Maintenance:** Reports live Mach and IOKit telemetry for Memory (binary GiB), CPU, APFS Storage and Purgeable space, Thermal state, Uptime, and Battery. Lists top memory processes, audits background items (`LaunchAgents` and `LaunchDaemons`), and runs user-scoped maintenance tasks (Flush DNS, Clear QuickLook Cache, Reload QuickLook Generators, Reset User Font Cache, and Empty Trash).

## macOS Permissions

Blood Clean works without Full Disk Access by skipping protected app containers (`~/Library/Containers`, `Group Containers`, `Safari`, `Mail`, `Messages`, `Photos`, and `~/.Trash`) and reporting how many protected folders were skipped.

To inspect all app containers and Trash bins, grant **Full Disk Access** once in **System Settings → Privacy & Security → Full Disk Access** (or run via `blood run --release` from a terminal that already has Full Disk Access).

## Shortcuts & CLI Flags

| Input | Action |
| :--- | :--- |
| `Cmd+1` to `Cmd+6` | Switch between the six modules |
| `Cmd+R` | Scan or refresh the active module |
| `Cmd+Shift+D` | Toggle Light and Dark appearance |
| `Cmd+Shift+T` | Switch between Blood (default) and Aqua themes |
| `Esc` | Close a confirmation dialog or cancel an active scan |
| `--theme=blood\|aqua` | Select Blood (default) or macOS Aqua palette |
| `--dark` | Start the app in Dark Mode |
| `--tab=cleanup\|space\|clutter\|apps\|perf` | Open directly on a specific module |
| `--autoscan` | Run the initial scan automatically on launch |
| `--demo` | Launch with synthetic demo data (no disk scan) |

## Build, Test & Run

To typecheck, lint, and run all 19 native unit/UI tests plus 6 deterministic VM `pkg/verify` specs:

```sh
blood check --all-errors
blood lint
blood test
blood test --engine vm --tag verify
```

To launch the release binary directly in a native Metal window:

```sh
blood run --release
```

To package a local macOS bundle at `dist/Blood Clean.app`:

```sh
chmod +x scripts/bundle_app.sh
./scripts/bundle_app.sh
open "dist/Blood Clean.app"
```

## Contributing & Security

- Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) before opening a pull request.
- Read [SECURITY.md](SECURITY.md) for the full threat model, pre-alpha disclaimer, and private vulnerability reporting process.

## License

Released under the [MIT License](LICENSE).
