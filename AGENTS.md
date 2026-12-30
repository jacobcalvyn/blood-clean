# Blood Clean Agent & Contributor Instructions

This is an open-source native macOS desktop utility written in **Blood (`v0.0.28`, early pre-alpha)** (`package.blood` + `src/*.blood` + `native/macos_bridge.m`).

> **Transparency & Risk Notice:** Blood Clean was built end-to-end using **Google Gemini** in **Google Antigravity** on top of pre-alpha **Blood (`v0.0.28`)**. It is provided as-is without any guarantee of security or production stability. Always test disk-mutating changes in **Dry Run Mode** first and keep backups.

## Toolchain & Verification Gate

Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, `blood map --sig '<pkg>.*'` for live APIs, and `blood guide list` for all topics. Never guess pre-alpha Blood APIs before introspecting the installed toolchain.

Run all checks after every edit (all auto-sync disk):

```sh
blood check --all-errors
blood lint
blood test
blood test --engine vm --tag verify
```

When modifying `native/macos_bridge.m` or UI files, also run `./scripts/bundle_app.sh` (must compile with zero `-Wall -Wextra` warnings) and inspect 2x Retina screenshots via `--headless-render`.

## Repository Layout

- `package.blood` / `package.lock`: Pinned `toolchain: "0.0.28"`, runtime deps (`ui`, `ui.app`, `ui.desktop`, `ui.tokens`, `binfmt`, `motion`), FFI link rules, and test-only `verify` dep.
- `assets/AppIcon.icns` / `scripts/generate_icon.swift` / `scripts/bundle_app.sh` / `scripts/install_app.sh` / `Makefile`: Native macOS squircle `.icns` asset, reproducible CoreGraphics/SwiftUI icon generator, `.app` bundler (auto-detecting local `Apple Development`, `Developer ID Application` with Hardened Runtime, or ad-hoc `-` signing), and `/Applications` / `~/Applications` installer/uninstaller.
- `native/macos_bridge.m`: Thin Objective-C/C macOS bridge (`getattrlistbulk` APFS batch scanner with hard-link dedup, `F_LOG2PHYS_EXT` clone detection, `Security` code-signature App Groups, Mach/IOKit/pressure/swap telemetry, `libproc` processes, `NSStatusItem` menu bar, `SMAppService` Login Items, Finder Trash, `launchctl bootout`, and `realpath`-verified `~/.Trash` entry removal).
- `src/bridge.blood`: Typed FFI bindings separating thread-safe `shareable extern service MacSys` from main-thread `extern service MacUiSys`.
- `src/safety.blood`: Case-insensitive APFS path denylist, NUL/traversal checks, symlink parent resolution, and audited Trash wrappers.
- `src/scanner_fs.blood`: `ScanOpts`, SipHash-keyed `std.SecureMap` helpers, `CachePadded<Atomic<u64>>` scan generation counters, and macOS TCC/CloudStorage classifiers.
- `src/config.blood`, `src/junk.blood`, `src/space_lens.blood`, `src/clutter.blood`, `src/uninstaller.blood`, `src/performance.blood`, `src/worker.blood`: Saved preferences/exclusions, parallel `std.tasks` scanner engines, APFS clone/hard-link awareness, and background worker coordination.
- `src/theme.blood`, `src/icons.blood`, `src/ui_state.blood`, `src/ui_*.blood`, `src/main.blood`: Retained-frame GPU UI (`pkg/ui`), Space Lens navigation cache, and `ui.app.Runner` event loop.
- `src/core_tests.blood` / `src/verify_tests.blood`: Native unit, APFS, `FakeShell` UI, `ui.lint_layout` / `ui.lint_contrast`, `@budget(max_heap_allocs: 0)` warm-frame, and `pkg/verify` property, `ReachTracker`, exhaustive BFS model-checking, fail-first `verify.breaks` mutation, and VM taped fuzz suites.

## Systems, Safety & Concurrency Invariants

1. **Dry Run & Trash-Only Deletion:** Keep `dry_run: true` as the initial state. Never perform raw recursive unlinks on arbitrary paths; move user targets to Finder Trash via `NSFileManager.trashItemAtURL`. Direct removal is permitted only strictly inside `~/.Trash` after both Blood-side and C-side `realpath()` validation.
2. **HashDoS & Checked Math:** Use `std.SecureMap` (`new_secure_map` / `new_secure_str_set` seeded via `init_process_hash_seed`) for all maps/sets keyed on untrusted filesystem paths, sizes, or hashes. Use `saturating_add` / `saturating_mul` on accumulated disk byte totals and clamp all C buffer return lengths (`clamp_c_len`).
3. **Pre-Alpha Crypto Boundary:** Never expose Blood's unaudited `std.hash` / `std.crypto` / `pkg/tls` to network or security boundaries. `std.hash.Blake3` in `src/clutter.blood` is strictly for local offline file equality bucketing.
4. **Thread Isolation & APFS Alignment:** Keep AppKit/Trash mutations inside non-shareable `MacUiSys`. Pad cross-thread scan generation atomics with `std.sync.CachePadded<Atomic<u64>>`. In `native/macos_bridge.m`, always parse `getattrlistbulk` 64-bit fields with `memcpy` (4-byte alignment) and keep at most 1 open directory fd per worker thread.
5. **FDA-Aware TCC Discipline:** Never recurse into `~/Library/Containers`, `Group Containers`, `Safari`, `Mail`, `Messages`, `Calendars`, `Photos`, or `~/.Trash` when Full Disk Access is disabled; increment `skipped_denied` / `skipped_restricted` transparently instead of triggering repeated macOS TCC prompts.

## Anti-AI-Slop UI Rules (Blood `pkg/ui`)

1. **Task & CTA Hierarchy:** Define 1 primary user task per screen. Allow at most **1 primary (`ButtonVariant.Primary`) button** in the initial viewport; demote all secondary actions to `.Secondary` or `.Ghost`. Never duplicate a primary CTA in both the top toolbar and an empty state.
2. **3-Tier Semantic Tokens:** Consume `Palette` and geometry constants from `src/theme.blood`. Never hardcode raw hex colors or off-grid pixel literals inside view files. Blend tinted control surfaces in encoded sRGB (`ui.Color.mix_srgb`), never linear-space `.with_alpha(...)`.
3. **Visual Bans:** No purple/indigo gradients, neon glows, nested bordered cards inside bordered panels, thick `> 1px` colored side-stripe borders, `vibrancy: true` white punch-through, or Unicode emojis/`✨` as UI icons (use Apple SF Symbols or `NSWorkspace` icons via `src/icons.blood`).
4. **WCAG 2.2 AA + APCA Contrast & Dark Mode:** Keep all text `>= 4.5:1` and all interactive control borders (`p.border_control`) `>= 3.0:1` across both Light Mode (default) and Dark Mode, plus Dark Mode APCA dual calibration (`|Lc| >= 75` body, `|Lc| >= 60` UI/muted/accent/danger). Build Dark Mode via the 4-step surface elevation ladder (`canvas -> sidebar -> panel -> surface_alt`) and always pair raised dark-mode accents with `p.ink_on_accent`. Keep decorative dividers (`p.hairline`) distinct from `p.border_control`.
5. **Typography & 4px/8px Grid:** Restrict spacing to `SP_1`..`SP_8` (`4, 8, 12, 16, 24, 32pt`), max 3 contrasting font weights (`FACE_REGULAR`, `FACE_SEMIBOLD`, `FACE_BOLD` + `FACE_TABULAR_MONO`), the locked 7-step type scale (`FS_XS=11`, `FS_SM=12`, `FS_BASE=13`, `FS_MD=14`, `FS_LG=18`, `FS_XL=22`, `FS_DISPLAY=36`), and `<= 4` non-pill border radii (`2, 4, 6, 12pt`). Keep macOS section and column headers in **sentence case** (never wide-tracked ALL-CAPS web eyebrows), use true typographic ellipses (`…`), and always apply `tabular_digits: true` on metrics, sizes, and counts.
6. **Component APIs, Charts & Targets:** Use `draw_button(..., ButtonVariant, ButtonTone, msg)` and `draw_icon_button(...)` (never fixed widths on buttons/tabs). Ensure interactive controls (checkboxes, icon buttons, toggles, nav rows) expose at least a `28x28pt` hit target (`draw_checkbox` wraps its `16x16` visual box inside a `28x28pt` clickable area). Cap donut/ring charts to at most **4 named Okabe-Ito colorblind-safe series + 1 neutral Other aggregate** paired with a sorted horizontal bar list.
7. **Complete States & Zero Context Leakage:** Differentiate empty-state subtypes (`EmptyKind.FirstUse`, `EmptyKind.ZeroFilter` with a Reset Filter CTA, and `EmptyKind.AllClear`). Write CTAs as `verb + specific object` (`<= 3` words), use specific keep/confirm labels in destructive dialogs, keep backend/syscall jargon (`lstat`, `getattrlistbulk`, `libproc`, `BLAKE3`, `binfmt`, `Mach/IOKit`) out of end-user copy, and visually inspect `--headless-render` 2x Retina PNGs before shipping UI changes.

## Anti-AI-Slop Writing Rules (Docs & UI Microcopy)

1. **Concrete Over Evaluative:** Replace vague adjectives (`robust`, `seamless`, `precision`, `comprehensive`, `safe`) with observable behavior, counts, or limits.
2. **UI Microcopy Consistency:** Use sentence case on dialog titles, column headers, and progress labels. Name the exact target in single-item destructive dialogs, use proper singular/plural counts (`format_plural`) instead of `item(s)`, avoid raw Markdown backticks or shell commands in UI strings, and lock one term per concept (use `background items`, not mixed `startup items`/`LaunchAgent`).
3. **3+1 Error Copy:** State what happened in plain user terms, add cause if helpful, and name the concrete next step.
4. **Docs Discipline:** Keep `README.md` sentences concise (target 6–16 words average), put conditions before instructions, cap em-dash density at `<= 6` per 1,000 words, and verify all claims against the current codebase.
