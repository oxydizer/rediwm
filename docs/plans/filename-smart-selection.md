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

## Stage 3 — detailed implementation sequence

Baseline: 6340c49b; Stage 2 accepted on owner machine: 7 standalone tests, 326 shared UI tests, 745 compositor tests (2 skipped), 1006 Files tests (6 skipped), full test 105/105 steps. Debug only; ReleaseSafe deferred to release qualification.

### 3.1 Dispatcher click ownership and lifecycle
- Replace dispatcher timestamp/coordinate/count duplication with text_selection.ClickRun. Audit all references before removal. Keep one active run scoped to a live focused field and tree generation; never dereference a retired widget. Reset on focus change, tree reset/rebind, non-text press (including early-return scrollbar/slider/select paths), dismissal, and interrupted input. Ordinary release does not reset. Rebuilt trees conservatively start a fresh run; do not infer identity from reused addresses. Inspect Start Menu rebuild paths and preserve caret/selection persistence independently.
- Route timing and distance constants to the shared module, preserving 400 ms and 4 logical pixels. Cycle 1/2/3/1. Add deterministic timestamp-driven dispatcher tests for cross-field, interruption, fourth click, reset/rebind and same-field repeat.

### 3.2 Drag and edit invalidation
- Preserve immediate caret placement and existing drag selection geometry. Invalidate the click run when an armed drag crosses slop, not on incidental jitter or ordinary release. Keep drag ownership separate from click history. Clear stale drag ownership on focus loss/tree retirement. Audit keyboard, clipboard completion, IME and programmatic edits; reset on edits/navigation, including changes that rebuild the widget. Do not change clipboard, PRIMARY or protected input behavior.
- Inspect modifier routing before enabling shift-click; carry explicit modifier state through compatible APIs, retain defaults for existing callers, preserve anchor and reset the click run on shift-click. Test drag interruption, shift extension, keyboard interruption and release behavior.

### 3.3 Selection mode and widget adapter
- Add explicit selection mode to TextInputData with standard default. Expose a widget adapter applying text_selection.Decision through existing cursor/range primitives; mark dirty when caret or selection changes. Keep empty-field and standard word fallback behavior compatible. No filename mode activation in unrelated fields. Protected widgets and specialized multiline/document selection remain separate.

### 3.4 Hit geometry
- Inspect text shaping and caret metrics. Provide separate nearest insertion boundary and character-under-pointer hit for filename modes, with UTF-8 safe boundaries, scroll and scale accounted for. Preserve standard mode's existing nearest-caret word selection. Prevent stale metrics from another field from being used; document unpainted fallback and test it. Test both halves of separator glyph, compound suffix internal dot, ends, empty text and Unicode. Avoid modifying shaping/rendering beyond required hit-test support.

### 3.5 Integration and acceptance
- Exercise actual dispatcher and widget adapters with deterministic time, distinct fields, tree rebuild/reopen, edit interruption, drag, selection replacement and standard/filename/whole-name modes. Audit all generic dispatcher call sites and record newly discovered Stage 1 findings in the audit. Keep native Files/Desktop/Images activation for Stage 4. Batch owner tests only after integration is coherent: standalone text_selection tests, git diff --check, zig build test --summary all (shared UI and compositor suites are included; this branch has no test-ui step). Production and ReleaseSafe qualification later. No master merge or PR in Stage 3.

Commit each increment independently; do not mark Stage 3 accepted until tests pass. Escalate only behavior decisions that cannot be resolved from the agreed selection contract.
