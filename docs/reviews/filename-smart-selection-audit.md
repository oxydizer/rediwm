# Filename selection audit — 2026-12-07

## Findings
- `src/ui/input_pointer.zig` already dispatches single/double/triple clicks to cursor placement, word selection and select-all. Its counter uses time and distance but does not explicitly bind the run to a field in pressInText. Ordinary text selection must remain unchanged.
- `src/ui/widgets/text_input.zig` provides UTF-8 byte-boundary selection primitives.
- Files uses a separate `src/files/editor.zig` model, with cursor/anchor/select_all and stemLength. Its existing stem rule strips a preceding .tar regardless of final suffix. The chooser uses selectStem on initialization and tab focus.
- `src/files/app_chooser.zig` routes filename presses through app_paint.placeCaret and arms drag. `app_buttons.zig` does likewise for rename and generic dialogs; `app_archive_create.zig` handles archive name separately. `app_keyboard.zig` activeEditor also includes non-filename fields, so blanket changes are inappropriate.
- `src/files/editor_field.zig` performs Cairo-based hit testing. `app_pointer.zig` extends drag selections.
- Image viewer Save uses Files Editor but has separate hit testing in `src/images/app_dialogs.zig` and press/drag dispatch in `app_input.zig`.
- Desktop rename uses the UI widget primitives directly in `src/desktop/rename.zig`, with separate pointer dispatch in `app_pointer.zig`. Initial selection currently uses the last dot, and a test explicitly expects archive.tar for archive.tar.gz. Folder rename selects the whole name.
- `src/files/archive.zig` candidate recognizes .tar.gz, .tar.bz2, .tar.xz, .tar.zst (case insensitive), among other single suffixes. Share compound suffix policy without importing archive I/O into UI.
- `src/ui/input_caret.zig` defines 400 ms and 4 logical pixel multi-click thresholds. Files terminal selection already cycles click count modulo three.

## Remaining inventory
Trace all filename field constructors, portal launch paths, folder/name distinctions, archive name suffix presentation, and native application dialogs before declaring coverage complete. Confirm character hit testing versus nearest caret boundary at separator edges. Audit focus, dismissal, mutation and drag reset paths. Third-party independent dialogs are outside scope.

No builds or runtime tests performed during this source audit.


## Expanded selection architecture audit (2026-12-07)

Discovery used default-branch code searches for text_input, secret_input, selection_anchor, selectWordAt, placeCaret, characterAt, multi_click and editor.zig, followed by feature-branch source inspection. Search results are not an exhaustive branch tree inventory; remaining coverage must be verified before closing Stage 1.

| Consumer | Evidence | Migration |
| --- | --- | --- |
| Generic widgets | ui/input_pointer.zig, ui/widgets/text_input.zig, ui/input_caret.zig | Standard mode; preserve word-byte classification and whole-value fallback on whitespace/punctuation. Current click count lacks field identity and saturates rather than cycles. |
| Start Menu | start_menu/menu_keys.zig, menu_view.zig | Generic widget, persistent query anchor/caret across rebuilds; avoid transient pointer identity. |
| Control Center | control_center/search.zig, sections/{network,users,keys_forms,shortcuts,printers,services,bluetooth,input_sources}.zig | Generic text fields inherit policy; search clear explicitly resets anchor. Protected fields remain separate. |
| System Monitor | system_monitor/app.zig (search hit) | Verify generic dispatcher wiring. |
| Files / portal | files/app_buttons.zig, app_chooser.zig, editor_field.zig, app_paint.zig, app_archive_create.zig | Shared Editor adapter; nearest caret vs character hit; explicit mode for filename/folder vs ordinary search/location. |
| Open With | files/open_with.zig | Separate search_dragging and search_edit; standard mode. |
| Desktop rename | desktop/rename.zig, app_pointer.zig | Generic widget with custom pointer dispatch; explicit filename/whole-name policy. |
| Images Save | images/app_input.zig, app_dialogs.zig | Shared Files Editor; own filename_drag and cancelDrag. Distinguish release from interruption. |
| Text Editor search | editor/app_search.zig | Files Editor consumer; inspect pointer routing. |
| PDF | pdf/app.zig | Files Editor and dedicated secret input; inspect ordinary field routing. |
| Terminal find | rediterm/find.zig | Files Editor consumer; inspect pointer routing. |
| Git commit | files/git_commit_dialog.zig | Files Editor; preserve multiline semantics. |
| Text Editor document | editor/app_input.zig, view.zig | Document-specific wordRange, characterAt and tab identity. Do not impose whole-document triple-click selection; share click primitives only where semantics match. |
| Terminal grid | files/terminal/selection.zig | Cell/line selection and extended word/line drag; not a text input. Preserve grid semantics; optional click primitive reuse only after compatibility tests. |
| Protected inputs | ui/widgets/secret_input.zig; PDF, archive, network, session lock, polkit and Control Center credentials | Exclude content range selection and preserve existing masking, storage and clipboard restrictions. |

### Integration constraints
- Generic dispatcher must fence click sequences by logical field identity and lifecycle. Start Menu rebuilds widget trees; a raw pointer alone is insufficient.
- Existing generic word selection treats non-ASCII bytes as word bytes and traverses UTF-8 boundaries; preserve this policy, including whole-value fallback on non-word hits.
- Existing generic dispatcher uses 400 ms and 4 logical pixel thresholds. Centralize constants and deterministic click state without changing document/grid semantics.
- Files Cairo caret measurement uses buffer scale and midpoint insertion boundaries. Character hit testing needs full glyph advance intervals, not the midpoint boundary.
- Keep rendering, scrolling, damage, selection publication, IME and model edits in adapters. Do not store text or widget pointers in pure selection policy.
- Check standalone build module dependencies before adding UI imports to shared Files Editor and archive code; existing integration commits are uncompiled.

### Remaining Stage 1 closure
Inspect branch-specific inventory beyond search hits, PDF/Terminal/Text Editor search and Git commit pointer paths, generic dispatcher focus/reset and widget rebuild ownership, folder rename identity and build module dependency graph. Record explicit exclusions and verify all native editable fields are covered. No implementation changes in this audit increment.

### Stage 2 dependency verification

Branch build.zig explicitly supplies the same ui module to compositor, UI tests, Files, Images, Editor, PDF, Rediterm and their listed test roots. build/tests.zig reuses the Files test root for benchmarks and tests the shared UI module directly. No additional UI import is required for the migrated Files Editor, archive or Desktop consumers in these targets. Standalone text_selection.zig depends only on std. The UI text_area.zig is a separate wrapping/caret geometry helper, not a selection policy owner; preserve it. Runtime and compile validation of the migrated consumers remains required. Stage 1 is provisionally complete per owner direction; inventory discoveries continue to be recorded.

## Stage 3 edit routing follow-up

Start Menu asynchronous paste routes through editKey and Dispatcher.keyEvent. Control Center onPasted validates its target and routes through selectKey; verify the final dispatch during qualification. System Monitor direct character insertion now routes through keyEvent; its Escape search reset explicitly invalidates click and drag history before the existing operation. The empty insertion is an existing no-op and is not corrected in this selection change. No separate imeCommit symbol was found in default-branch search. This is not proof of complete IME coverage: native app keyboard delivery and specialized editor composition remain separate audit obligations. Search results are default-branch indexed; branch files were inspected for the paths listed above. No new protected-field behavior is introduced.

## Stage 3 Debug qualification (owner run)

At branch `27741123`, `zig test src/ui/text_selection.zig` passed 7/7; shared UI tests passed 330/330; Files test root passed 1006 with 6 skips; a second test root passed 744, skipped 2, and failed 1 (`src/files/git_ops_tests.zig:276`, `git_ops.init` assertion at line 287). Overall `zig build test --summary all` exited 1 (103/105 steps). No selection test failed and all tested code compiled, but Stage 3 full qualification is not green.

Git init test builds a unique temporary path under `/tmp`, calls `git_ops.init` and requires `.ok` without printing its failure reason. Production init rejects an ancestor containing `.git`, unwritable roots or claim contention, and reports a Git child-process failure. Likely relevant probes are `/tmp` Git ancestry (`/tmp/.git` or `/.git`), Git configuration/environment and direct `git init` on a fresh temporary directory. Cause remains undetermined; do not attribute to environment or edit unrelated Git implementation without evidence. Run a narrow retry before full suite. The branch's Stage 3 UI test additions passed in the recorded run.

### Stage 3 qualification retry

Owner reported exit 0 at 2c25e432: 105/105 build steps succeeded, shared UI 330 passed, Files 1006 passed / 6 skipped, integration 745 passed / 2 skipped. Standalone selection engine previously passed 7/7 at identical source revision. Git initialization failure did not recur; root cause remains unknown. Debug baseline accepted for Stage 4 development. IME coverage, first-press geometry without a valid paint, manual interaction and production build qualification remain open; do not interpret this baseline as final release acceptance.

### Stage 4 Files lifecycle audit

At cdf4d520, source inspection found FS-S01: direct chooser name replacement bypasses click reset; FS-S02: chooser Tab navigation bypasses editor key handling; FS-S03: archive name/password keyboard transitions bypass editor key handling; FS-S04: keyboard routing can leave text drag armed. Corrected by resetting chooser history on setChooserName and resetting chooser/dialog history and drag before handleKey routing. Password storage and editing are unchanged. Qualification remains pending. Verify actual dialog geometry, pointer consumption/release, IME and window focus lifecycle, and native field interaction tests before accepting Stage 4. Files ordinary fields and other native applications remain to migrate.

### Stage 4 geometry follow-up

FS-S05: generic dialog pointer bounds were independently derived from Footer.panel while rendering used editorRect. Route field presses through editorRect.contains instead. FS-S06: archive name was always painted focused even when password controls owned focus; use actual name focus to match scroll reset on reentry. Both corrected, pending Debug and visual qualification. Rename card and archive field rectangle sources match rendering. IME preedit shifts visible suffix advances and hitAt currently measures committed text only; composition interaction remains an open audit item.

### Stage 4 IME follow-up

FS-S07 corrected: accepted preedit/commit/delete batches interrupt click history and drag. FS-S10 confirmed: activeEditor returned archive name even during password focus; restrict to name focus, without enabling IME for protected fields. FS-S11: Editor declarations interleaved with fields; reordered fields before methods. FS-S08/09 remain open: composition-aware pointer geometry and same-editor composition retirement. All changes require compilation and regression qualification.

FS-S08/09 implementation: filename presses map visible preedit before clearing it; explicit reset request fences done events until sync disables/commits and re-enables the current target. FS-S12: left release could return through other handlers before retiring text drag; clear at routing entry. Qualification pending, including proportional suffix geometry, actual IME protocol and window focus.

FS-S13: pointer leave retired drag but retained filename click history; keyboard leave retained both. Reset chooser and dialog click histories on both surface leave paths, retire drag and advance edit revision on keyboard leave. Debug qualification pending.

## Stage 4 Files Debug qualification — 2026-12-08

At `04dd4407a77184f3486b63ac7b47ae5d694d24d5`, owner ran `git diff --check origin/master...HEAD`, `zig build test-files --summary all`, `zig build test --summary all`, and `zig build` in `rediwm-filename-smart-selection`; exit 0 throughout. Files: 1009 passed, 6 skipped; shared UI: 330 passed; compositor: 748 passed, 2 skipped; config: 157 passed; full test build: 105/105 steps succeeded. Debug compilation failures from the `selection` import collision and stale test references were resolved at `3d859dec` and `04dd4407`. Automated Files checkpoint accepted. Live IME, actual pointer interactions and further native host migration remain unqualified.

## Stage 4 combined Debug qualification — 2026-12-08

At `cb2ec7cd39ef1332701e4aae05ddf23563e46e99`, owner ran `git pull --ff-only`, `git diff --check origin/master...HEAD`, `zig build test --summary all`, and `zig build`; all succeeded, overall exit 0. The suite reported 105/105 steps succeeded; Files 1009 passed and 6 skipped; shared UI 330 passed; compositor 748 passed and 2 skipped; config 157 passed; an additional 83-test suite passed. The Images pointer-leave regression was included. This qualifies combined Debug compilation and automated coverage for Files, Desktop and Images. Manual click geometry, drag-and-drop replacement, clipboard interactions, external focus and live IME are not yet qualified. ReleaseSafe remains deferred until PR.

## Stage 5 inventory follow-up

Recursive Git tree at `61ffd4aa` returned 2560 entries, not truncated. Session and Video chooser launch Files with `--chooser-stdin`; no separate selection adapter is needed. `src/screenshot/save.zig` is a PNG writing backend, not an editable field. `src/files/selection_name.zig` builds common-prefix naming suggestions, not pointer selections; retain it. Shared app-kit text-input lifecycle and remaining field coverage require further review. Tree enumeration alone does not prove absence of compatibility references; retain the compatibility API until reference verification.


## Stage 5 follow-up: Save As and IME lifecycle

- Text Editor `App.save(true)` and untitled-document Save route through `App.choose(true)`; the chooser is the Files `--chooser-stdin` service. The document save worker receives the selected path through `startSave`. No separate Text Editor filename field needs migration.
- Files IME implementation is `src/files/ime.zig`, not the generic app-kit adapter. It binds composition to editor pointer, dialog kind, edit revision, cursor and anchor; validates UTF-8 and bounded payloads; rejects stale serials; and clears preedit on target loss, reset, or text-input leave.
- Pointer presses during preedit are hit-tested against the painted prefix/preedit/suffix advances before preedit is retired. Existing test `composition hit testing follows painted prefix and suffix` checks scale 1 and 2.
- Keyboard leave invalidates the edit revision, interrupts click/drag state, and resets Compose. Text-input leave separately disables the protocol object and clears preedit. These are two asynchronous protocol paths; retain explicit qualification for event ordering, focus loss during active composition, rapid re-entry, and stale `done` delivery.
- The app-kit `window_text_input.zig` is a separate generic adapter. Do not assume Files' `ime.zig` tests qualify it. Its enter/leave, target changes, preedit cursor boundaries, disable/enable ordering, and delayed `done` behavior need independent caller and test inventory.
- No production defect is established by this source review. The remaining gap is protocol-level and visual qualification, not an identified failing path. Do not change the IME protocol or compatibility exports without that evidence.

## Stage 5 app-kit IME consumer audit — 2026-12-08

### Consumer inventory

- Repository search for composition, commitComposition, and setPreedit identifies one production consumer: src/rediterm/app.zig exports the three declarations implemented in src/rediterm/ime.zig. src/app_kit/window.zig conditionally instantiates the adapter for Apps with composition.
- RediTerm uses the selected terminal tab ID as Composition.target, terminal content purpose, and a cell-sized cursor rectangle. It suppresses composition while unfocused, closing, menu-open, find-open, without an input tab/session, or when the PTY is no longer running.
- commitComposition sends printable commits as typed input and control-containing commits as bracketed paste. It clears terminal selection and cancels selection drag before delivery. setPreedit updates the preedit buffer/caret and marks the frame dirty.
- sessions.selectTab calls leaveTab before changing the selected tab. The next host-loop text_input.sync queries composition and resets the old target. Window keyboard leave sets app.focused = false; the same sync path disables the protocol object. Pointer leave is not keyboard-focus loss and correctly does not itself disable composition.
- The app-kit host syncs text input once per window-loop iteration, deinitializes its protocol objects with the client, and filters enter/leave by its own surface. Its setup occurs after the registry roundtrip and before the surface is committed.

### Finding AK-IME-01 — missing client-side done-serial fence

- src/files/ime.zig increments a local serial when it commits text-input state and rejects done batches whose serial does not match that latest committed state.
- src/app_kit/window_text_input.zig currently ignores the serial carried by TextInputV3.Event.done. It accepts a batch when the adapter is enabled and the App's current target ID matches the last sent target.
- Target comparison protects ordinary tab changes, but it is not a substitute for the protocol state serial. A delayed batch from an older committed state must not be accepted merely because the same target becomes current again before delivery. The adapter should mirror the Files serial fence, with wrap-safe serial handling consistent with the protocol's uint serial semantics.
- Status: confirmed implementation asymmetry; adversarial reproduction not yet run. Treat as a required hardening item, not as a demonstrated user-visible exploit. Do not claim that compositor-side input-method-v2 serial checks replace this client-side check: those checks fence method replies against compositor state, while this check fences the client event batch against the client's latest committed text-input state.

### Required qualification

1. Add deterministic adapter tests for done with the current serial, an older serial after a newer commit, serial wrap, disable/re-enable, and a target that changes away and back to the same ID.
2. Extend tests/terminal_ime.py with an adversarial delayed-reply case. Assert that no stale bytes reach either PTY and that the new target can still compose and commit normally.
3. Retain the existing real protocol checks for preedit rendering, commit routing, focus loss/re-entry, tab changes, caret geometry, and empty-preedit cleanup. The existing test does not cover stale serial delivery.
4. Verify invalid preedit cursor byte offsets against UTF-8 boundaries; the adapter currently suppresses an invalid cursor range but keeps the preedit text, which is an acceptable fallback if confirmed by rendering tests.

### Other reviewed paths

- composition() checks focus and current UI ownership; the host asks it again before applying a completed batch. This is a useful second fence, but it does not replace serial validation.
- The host deliberately holds the candidate rectangle steady while a preedit is visible. This avoids invalidating an active IME transaction when the terminal cursor moves during composition.
- No other app-kit consumer was found by repository-wide code search. This is a bounded source-search result, not proof that external downstream apps do not consume the public app-kit API.
- No production code was changed in this audit increment.


### Stage 5 app-kit IME serial-fence implementation — 2026-12-08

- Implemented on branch fix/app-kit-ime-serial-fence, commit 230c6959.
- The generic adapter now stores the latest client text-input commit serial, advances it after both normal state commits and disable commits, and checks the serial supplied by each text-input-v3 done event before applying the batch.
- Added an isolated deterministic test for current serial acceptance, stale serial rejection, disabled-state rejection, and uint32 wrap behavior. The away-and-back-to-the-same-target case is fenced by the same serial comparison: target equality cannot make an older serial current again.
- This is an implementation checkpoint only. Debug compilation and the real RediTerm IME test have not yet been run. The source-level unit test does not replace an adversarial end-to-end delayed-done test; that remains desirable if the protocol fixture can inject such a batch without bypassing the compositor's own input-method serial fence.
- Remaining qualification: run the app-kit/RediTerm test roots and full Debug build; run tests/terminal_ime.py for preedit drawing, PTY commit routing, focus re-entry and tab switching; inspect UTF-8 preedit cursor handling. Do not claim Stage 5 IME qualification until those runs pass.

### App-kit IME Debug qualification

Owner reports all four commands passed at the requested checkpoint `2c2c5e61`: diff check, full Debug test build (105/105 steps, 455/455 reported tests), and production build. Files 1009 passed/6 skipped; UI 330 passed; compositor 748 passed/2 skipped. D-Bus and MPRIS stderr warnings did not fail the overall build. Adversarial delayed-done delivery and explicit adapter test discovery remain to be verified. No ReleaseSafe or landing authorization claimed.

### Dedicated app-kit IME test qualification — 2026-12-08

Owner ran `zig build test-app-kit-ime --summary all` at `8a341f93`: 5/5 build steps succeeded; 2/2 tests passed. Explicit build registration at `10cddb30` resolves previous dependency-module test discovery gap. This is Debug unit-level qualification only. The end-to-end Wayland IME test and adversarial delayed-event injection remain unverified; neither production readiness nor merge approval is implied.

### Protocol correction (supersedes exact-equality proposal)

At `6e70afbf`, the adapter accepts done serials within the current enable epoch, including older same-target caret updates. Exact latest-serial equality was too restrictive for text-input-v3. Previous enable epochs and future serials are rejected using wrapping arithmetic. The existing compositor method-side serial check is a separate boundary. A target A→B→A transition entirely between sync calls is not proven fenced by this change; explicit lifecycle generation and real protocol testing remain open. Previous qualification applies to the superseded implementation, not this revision.

### Debug qualification — 2026-12-08

Owner ran `git pull --ff-only && git diff --check origin/master...HEAD && zig build test --summary all && zig build` at `11cdd6d8`; exit 0. Full suite reported 107/107 successful steps; Files 1009 passed, 6 skipped; shared UI 330 passed; compositor 748 passed, 2 skipped; app group 25 passed. Production Debug build passed. This is compile/unit qualification only, not live Wayland IME event or out-of-order response qualification. Exact-serial fence was superseded by enable-epoch fence. The focus-loss hook compile error was corrected at `11cdd6d8`.

### Live IME qualification — 2026-12-08

Owner ran `REDIWM_TEST_RENDERER=gles2 REDIWM_TEST_BIN="$PWD/zig-out/bin" python3 tests/terminal.py` at `8b2604d9` (production binaries built at `11cdd6d8`). Exit 0. Preedit rendering, PTY commit delivery, focus reactivation and per-tab reactivation passed. Full terminal integration passed; zsh unavailable. Delayed client-side events across ownership generations remain unqualified.

### Adversarial adapter qualification

Owner qualified `694ac0b1`: diff check passed, `zig build test-app-kit-ime --summary all` passed 5/5 steps and 2/2 tests. Expanded adapter regression models target A→B→A, previous enable epoch rejection, batch cleanup and valid delayed replies within the current epoch. Live delayed-event injection remains unverified. No production changes since the full Debug and live integration qualification.
