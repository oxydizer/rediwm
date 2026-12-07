# Shared text selection and filename-aware input

## Architecture decision (2026-12-07)
One reusable selection module, `src/ui/text_selection.zig`, is the source of truth for pointer-driven text selection across native input boxes. Generalize the existing filename_selection implementation rather than adding independent click handlers to each editor. Keep a temporary compatibility export while migrating existing callers; remove it after migration. No dependency on rendering, compositor, application state, allocation or filesystem I/O.

## Contract
| Mode | Single click | Double click | Triple click |
| --- | --- | --- | --- |
| Standard | Caret | Existing word selection | Entire field |
| Filename | Caret | Stem, extension or separator | Entire field |
| Whole name | Caret | Entire name | Entire field |

Filename mode selects complete stem or extension excluding the leading separator; double click on that separator selects only the dot. Internal dots and spaces in the stem remain part of it. Recognized compound archive suffixes (.tar.gz, .tar.bz2, .tar.xz, .tar.zst) are one extension, case insensitive. Leading-dot-only names and names without extensions select as a whole. Trailing dot without extension is part of the name. Folder names use whole-name mode. Preserve initial selection behavior except intentional compound-extension consistency fixes.

Standard mode preserves existing word classification and whitespace behavior per editor where they differ; expose a policy parameter if needed rather than silently changing behavior. Multiline fields retain existing line/paragraph semantics where applicable; secret fields must not expose contents or change security behavior. Third-party independent dialogs are outside scope.

## Module boundary
- Explicit selection mode and range type, pure range calculation, UTF-8 boundary normalization, shared filename stem and compound suffix policy.
- Field-local ClickRun state with deterministic timestamp/coordinate inputs, existing 400 ms / 4 logical pixel thresholds, 1-2-3 cycle and explicit reset. No global state or widget pointers.
- Shared press decision takes text, mode, click count/state, nearest caret boundary, hit character offset and modifiers; returns selection/caret range and whether drag may start. Shift-click retains existing anchor semantics. Drag continuation and lifecycle invalidation use shared helpers where compatible.
- Adapters own geometry, font shaping, scroll, focus, repaint, clipboard/PRIMARY publication, IME and editor mutation. Character hit and nearest insertion boundary are distinct. Reset runs on field change, dismissal/reopen, edits, interrupted clicks and actual drag; do not reset merely on release.
- Share compound suffix definitions with archive recognition without importing archive I/O into UI.

## Stages
1. Initial audit committed in docs/reviews/filename-smart-selection-audit.md. Expand inventory to every native editable field, including standard, multiline and protected inputs, and document intentional exclusions.
2. Generalize committed filename_selection foundation into text_selection. Export shared API, migrate existing stem consumers and archive recognition, preserve standard word behavior. Unit test all modes, empty/hidden/multi-dot/compound/uppercase/Unicode names, separator and out-of-range offsets, timing, distance, modifiers, reset and drag decisions.
3. Integrate generic UI text_input and dispatcher first. Preserve existing ordinary selection behavior and test focus identity, click cycling, drag and repaint. Keep secret and multiline behavior intact.
4. Integrate Files Editor and editor_field adapters; chooser (including portal), rename/new-file/folder, archive name and other ordinary Files fields. Audit archive suffix presentation and folder identity. Integrate Desktop rename/new-file/folder and Image Save; inventory remaining native application input boxes and migrate compatible pointer selection paths without rewriting editor models.
5. Remove temporary compatibility API and duplicate selection/click logic after all consumers migrate. Add integration tests for selection replacement, reset, cross-field clicks, reopen, drag, Unicode and scaled geometry. Verify keyboard, clipboard, PRIMARY, IME and ordinary text regressions.
6. Run test-ui, test-files, compositor and relevant native app tests/builds; batch manual dialog checks. ReleaseSafe qualification before PR.

## Current checkpoint
Initial filename range/click policy and stem integrations are committed through d8b6d96c. They have not been compiled or wired into pointer dispatch. Generalization precedes further dialog integration. No filesystem mutations or new dependencies required. No master merge without approval.
