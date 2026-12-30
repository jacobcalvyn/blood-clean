# Security Policy

## Important Disclaimer (AI-Built & Pre-Alpha Stack)

Blood Clean is built end-to-end with **Google Gemini** in **Google Antigravity**, on top of **Blood (`v0.0.28`, early pre-alpha)**.

- **No warranty of security or stability:** This project has not undergone an independent security audit. Use it at your own risk, keep backups (such as Time Machine), and review targets in **Dry Run Mode** before enabling Live Safe Trash.
- **Pre-alpha language & stdlib:** Blood (`anomalyco/blood`) offers no backward compatibility before `v1.0`, and its `std.hash` / `std.crypto` / `pkg/tls` modules are unaudited. Blood Clean is an offline local desktop utility: it makes no network connections and uses `std.hash.Blake3` solely for local file-duplicate equality bucketing, never for cryptographic security or authentication.

## Safety Architecture & Guardrails

Although Blood Clean does not carry a formal warranty, it enforces several defense-in-depth measures for local disk operations:

1. **Dry Run by default:** Launches in preview mode (`dry_run: true`) so scans and clean actions simulate without changing files until you explicitly switch to Live Safe Trash.
2. **Reversible Trash deletion:** Live cleanups call macOS `NSFileManager.trashItemAtURL` to move items to Finder Trash rather than unlinking them directly. The only permanent deletion paths are **Empty User Trash** and opt-in **Trash Bins** entries, which require explicit confirmation and verify via `realpath()` that targets live strictly inside `~/.Trash`.
3. **Hard-coded path denylist:** `src/safety.blood` blocks `/`, `/System`, `/usr`, `/bin`, `/sbin`, `/etc`, `/private/etc`, `/Library`, `/Applications`, `/Applications/Utilities`, top-level home folders (`~/Documents`, `~/Desktop`, `~/Downloads`, `~/Library/Caches`, etc.), and credential directories (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.blood`, `~/Library/Keychains`, `~/Library/Cookies`, `~/Library/Passwords`) using case-insensitive APFS normalization, NUL-byte rejection, traversal rejection, and symlink parent resolution.
4. **HashDoS & FFI boundaries:** Untrusted filesystem paths, sizes, and hashes use SipHash-1-3 keyed `std.SecureMap` seeded from OS entropy. Read-only system queries live in `shareable extern service MacSys`, while AppKit/Trash mutations are isolated to main-thread `extern service MacUiSys`.
5. **macOS TCC & Full Disk Access:** When Full Disk Access is disabled, scanners skip macOS 14+ app containers (`~/Library/Containers`, `Group Containers`, `Safari`, `Mail`, `Messages`, `Photos`) instead of forcing repeated permission prompts.

## Reporting a Vulnerability

If you discover a path-guardrail bypass, symlink escape, privilege bug, or crash in Blood Clean:

1. **Do not open a public issue** for exploitable filesystem deletion or safety-bypass bugs.
2. Report privately via **GitHub Security Advisories** ("Report a vulnerability" in the repository's Security tab) with:
   - Steps to reproduce (exact paths, symlinks, or APFS edge cases)
   - macOS version and Blood toolchain version (`blood --version`)
   - Expected guardrail behavior vs. observed behavior
3. For non-security bugs, crashes, or UI regressions, open a regular GitHub Issue.
