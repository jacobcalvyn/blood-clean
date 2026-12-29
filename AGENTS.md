# Blood Clean Agent Instructions

This is a Blood package (`package.blood` + `.blood` files).
Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
Run `blood check`, `blood lint`, and `blood test` after edits (all auto-sync disk).

## Anti-AI-Slop UI Rules (Blood `pkg/ui`)

1. **Task & CTA Hierarchy:** Define 1 primary user task per screen. Allow at most **1 primary (`ButtonVariant.Primary`) button** in the initial viewport; demote all secondary actions to `.Secondary` or `.Ghost`. Never duplicate a primary CTA in both the top toolbar and an empty state.
2. **3-Tier Semantic Tokens:** Consume `Palette` and geometry constants from `src/theme.blood`. Never hardcode raw hex colors or off-grid pixel literals inside view files.
3. **Visual Bans:** No purple/indigo gradients, neon glows, nested bordered cards inside bordered panels, thick `> 1px` colored side-stripe borders, `vibrancy: true` white punch-through, or Unicode emojis/`✨` as UI icons (use Apple SF Symbols or `NSWorkspace` icons via `src/icons.blood`).
4. **WCAG 2.2 AA + APCA Contrast & Dark Mode:** Keep all text `>= 4.5:1` and all interactive control borders (`p.border_control`) `>= 3.0:1` across both Light Mode (default) and Dark Mode, plus Dark Mode APCA dual calibration (`|Lc| >= 75` body, `|Lc| >= 60` UI/muted/accent/danger). Build Dark Mode via the 4-step surface elevation ladder (`canvas -> sidebar -> panel -> surface_alt`) and always pair raised dark-mode accents with `p.ink_on_accent`. Keep decorative dividers (`p.hairline`) distinct from `p.border_control`.
5. **Typography & 4px/8px Grid:** Restrict spacing to `SP_1`..`SP_8` (`4, 8, 12, 16, 24, 32pt`), max 3 contrasting font weights (`FACE_REGULAR`, `FACE_SEMIBOLD`, `FACE_BOLD` + `FACE_TABULAR_MONO`), the locked 7-step type scale (`FS_XS=11`, `FS_SM=12`, `FS_BASE=13`, `FS_MD=14`, `FS_LG=18`, `FS_XL=22`, `FS_DISPLAY=36`), and `<= 4` non-pill border radii (`2, 4, 6, 12pt`). Keep macOS section and column headers in **sentence case** (never wide-tracked ALL-CAPS web eyebrows), use true typographic ellipses (`…`), and always apply `tabular_digits: true` on metrics, sizes, and counts.
6. **Component APIs, Charts & Targets:** Use `draw_button(..., ButtonVariant, ButtonTone, msg)` and `draw_icon_button(...)` (never fixed widths on buttons/tabs). Ensure interactive controls (checkboxes, icon buttons, toggles, nav rows) expose at least a `28x28pt` hit target (`draw_checkbox` wraps its `16x16` visual box inside a `28x28pt` clickable area). Cap donut/ring charts to at most **4 named Okabe-Ito colorblind-safe series + 1 neutral Other aggregate** paired with a sorted horizontal bar list.
7. **Complete States & Zero Context Leakage:** Differentiate empty-state subtypes (`EmptyKind.FirstUse`, `EmptyKind.ZeroFilter` with a Reset Filter CTA, and `EmptyKind.AllClear`). Write CTAs as `verb + specific object` (`<= 3` words), use specific keep/confirm labels in destructive dialogs, keep backend/syscall jargon (`lstat`, `libproc`, `BLAKE3`, `binfmt`, `Mach/IOKit`) out of end-user copy, and visually inspect `--headless-render` 2x Retina PNGs before shipping UI changes.

## Anti-AI-Slop Writing Rules (Docs & UI Microcopy)

1. **Concrete Over Evaluative:** Replace vague adjectives (`robust`, `seamless`, `precision`, `comprehensive`, `safe`) with observable behavior, counts, or limits.
2. **UI Microcopy Consistency:** Use sentence case on dialog titles, column headers, and progress labels. Name the exact target in single-item destructive dialogs, use proper singular/plural counts (`format_plural`) instead of `item(s)`, avoid raw Markdown backticks or shell commands in UI strings, and lock one term per concept (use `background items`, not mixed `startup items`/`LaunchAgent`).
3. **3+1 Error Copy:** State what happened in plain user terms, add cause if helpful, and name the concrete next step.
4. **Docs Discipline:** Keep `README.md` sentences concise (target 6–16 words average), put conditions before instructions, cap em-dash density at `<= 6` per 1,000 words, and verify all claims against the current codebase.

