# Contributing to Blood Clean

Contributions from both human developers and AI coding agents are welcome. Blood Clean is an open-source native macOS desktop utility written in **Blood (`v0.0.28`)**.

Read [AGENTS.md](AGENTS.md) before making changes. It documents the architecture, safety invariants, UI design rules, and microcopy standards enforced across the repository.

## Prerequisites

- **Hardware & OS:** Apple Silicon Mac (`arm64`) running macOS 14.4+ (default Blood target: macOS 15.0+)
- **Xcode Command Line Tools:** 16.3+ (`xcode-select --install`)
- **Blood Toolchain:** `0.0.28` (pinned in `package.blood`)

Verify your local toolchain:

```sh
blood --version
```

## Development Workflow

Run all checks from the repository root after every change:

```sh
# 1. Typecheck (all errors)
blood check --all-errors

# 2. Static lint (must report 0 findings)
blood lint

# 3. Full native unit, APFS, FakeShell UI, contrast, and zero-alloc tests
blood test

# 4. Deterministic VM verification (pkg/verify properties, state-machine models, mutation gates)
blood test --engine vm --tag verify

# 5. Optional VM fuzz pass
blood test --engine vm --fuzz 100 -k "taped fuzz"
```

To run the app locally from source without touching an installed `/Applications/Blood Clean.app` (uses isolated `dev.bloodclean.app.dev` preferences and the `Blood Clean (Dev)` window title):

```sh
blood run --release
```

To build an isolated dev `.app` bundle at `dist/Blood Clean Dev.app` (runs side by side with `/Applications/Blood Clean.app`):

```sh
make bundle-dev
open "dist/Blood Clean Dev.app"
```

To build a local `.app` bundle at `dist/Blood Clean.app`:

```sh
./scripts/bundle_app.sh
open "dist/Blood Clean.app"
```

To install directly into `/Applications` (or `~/Applications` with `--user`) and uninstall cleanly:

```sh
./scripts/install_app.sh --open
./scripts/install_app.sh --user
./scripts/install_app.sh --uninstall
```

You can override the bundle identifier or signing identity locally without editing tracked files (`Developer ID Application:` identities automatically enable Hardened Runtime and secure timestamps):

```sh
BLOOD_CLEAN_SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./scripts/install_app.sh
BLOOD_CLEAN_BUNDLE_ID="com.yourname.bloodclean" BLOOD_CLEAN_SIGN_ID="-" ./scripts/bundle_app.sh
```

## Visual Verification for UI Changes

Before submitting a PR that touches `src/theme.blood` or `src/ui_*.blood`, capture 2x Retina screenshots in both Light and Dark modes and inspect them:

```sh
BIN="./dist/Blood Clean.app/Contents/MacOS/BloodClean"
"$BIN" --headless-render /tmp/bc_light.png --frames 4
"$BIN" --tab=perf --dark --headless-render /tmp/bc_dark.png --frames 4
```

Also ensure `ui.lint_layout`, `ui.lint_contrast` (`>= 4.5:1` text, `>= 3.0:1` UI borders), and `@budget(max_heap_allocs: 0)` pass in `blood test`.

## Pull Request Guidelines

- Keep PRs focused on one clear change (bug fix, module improvement, performance win, or verification spec).
- Write all code, comments, identifiers, docs, and commit messages in **English**.
- Never weaken path guardrails in `src/safety.blood`, `bc_remove_trash_entry`, or the default `dry_run: true` behavior.
- Never commit `dist/`, `.app` bundles, signing certificates, personal paths, or temporary screenshots.
- Add or update tests in `src/core_tests.blood` or `src/verify_tests.blood` for every behavior change.
