# Shared Desktop file opening and Open With

Status: Shared picker and asynchronous Desktop integration implemented; awaiting CI/build review and runtime validation.
Base: upstream master 9dd74c655bcdba3aa29d6f02b25301cfcd0de3c0.
Reference: Mel34/rediwm fix/desktop-inbound-dnd:docs/plans/desktop-files-integration.md.
Worktree: ~/Projects/rediwm-desktop-file-opening.

## Evidence and goal

Desktop watcher currently launches ordinary files through xdg-open; Files exposes associations.launchDefault and Applications.launch. Desktop has a separate catalog picker for Open With while already using files/open_with.State for Add App shortcuts. The shared widget owns geometry, rendering, filtering, navigation, scrolling and association persistence. Firefox selection is not yet proven: inspect detected MIME, GIO default, xdg-mime default and actual xdg-open dispatch for a disposable affected file. Do not change defaults or hardcode browsers.

The immediate goal is to make Desktop's ordinary **Open With** use the same picker implementation as Files. This is not a visual recreation: the shared widget must own the interaction and presentation in both hosts, while each host supplies a narrow adapter for lifecycle and asynchronous operations.

## Architecture and ownership

One host-neutral association and launch policy in Files modules. Desktop retains trusted launcher checks, app_scope placement, directory opening and shortcut creation. Audit whether GIO launch preserves placement and error reporting before replacing worker dispatch. Keep blocking MIME/catalog work off the compositor where practical; own paths across async boundaries, reject stale results and release resources on cancellation or destruction. No imports of Files App/Client into Desktop.

Use the existing Open With State and its geometry, draw/drawWindow, searchKey, key, click, motion, pointerButton, wheel and open methods. Audit Files host text editor and dialog lifecycle before choosing a narrow Desktop adapter. Match search editing, focus, scrolling, recommended/all filtering, remember checkbox, error handling, Escape, outside dismissal, scaling and theme. Preserve Add App shortcut mode and its distinct catalog and completion semantics. Coordinate dialog lifecycle changes with Properties; avoid broad changes to app.zig.

### Open With host boundary

The shared picker currently owns the interaction state and can launch through `State.open()`. Desktop must not call a potentially blocking GIO launch on the compositor thread. Refactor the shared boundary so the widget can report a launch intent (selected application plus remember-default choice) to its host, without taking away Files' existing launch behaviour.

The host adapter owns:
- The selected paths for the lifetime of the dialog and any pending launch.
- The application snapshot and its GIO references.
- Request identity/generation, so late discovery or launch results cannot affect a dismissed or replaced dialog.
- Worker submission and completion/error delivery.
- Cleanup on cancel, window destruction and failed submission.

Discovery and launch run through the existing Desktop worker and wake/eventfd path. The UI thread only consumes completed, owned results and updates the picker. Do not pass borrowed pointers across the worker/UI boundary. Do not import Files App or Client types into Desktop.

Files remains behaviourally unchanged: its current Open With and Add App flows continue to work through the shared widget. Keep the adapter narrow rather than introducing a generic dialog framework.

## Implementation progress

- Added `associations.LaunchIntent` as an owned request: it retains its GIO application reference and duplicates all selected paths, so it can outlive the picker and discovery snapshot.
- Added `State.prepareLaunch()` to separate shared-widget selection from execution. Files' existing `State.open()` now uses that same request and retains its current synchronous host behavior.
- Added an observed execution path for Desktop. Desktop GIO launches can report spawned child PIDs through the existing app-scope placement callback; D-Bus activation remains valid without a PID.
- Added worker commands and owned result channels for asynchronous Open With discovery and launch outcomes. The existing eventfd wake path is reused.
- Desktop now requests discovery asynchronously, constructs the shared picker from the returned GIO snapshot, submits owned launch intents to the worker, and routes keyboard/pointer input, wheel scrolling and rendering through the shared picker. The fixed eight-row selector and its dedicated key/pointer/paint paths have been removed.
- Open With launches now feed the existing Desktop app-scope child observation and window-placement path. Launch queue failures are reported instead of leaving the dialog stuck; a child PID is retained even if saving the requested default fails.
- Discovery/launch results carry request tokens. Closing or replacing the dialog invalidates the token; stale results are consumed and discarded.
- Add App shortcut mode still uses the same widget's shortcut catalogue path and remains separate from Open With discovery.

These are source edits committed directly to `feat/desktop-file-opening`. They have **not** been compiled or tested in this environment. Remaining work: finish the lifecycle and ownership audit, add targeted regression tests, inspect CI, run the full validation matrix and perform runtime checks. Do not treat this checkpoint as ready for user testing.

## Implementation sequence

1. **Audit and contract.** Trace Files default opening, MIME and explicit selection call chains, launcher execution and error handling; trace Desktop worker dispatch and picker lifecycle. Record exact divergence and unresolved live evidence. Confirm how GIO launch interacts with Desktop app placement before changing dispatch.
2. **Shared widget host API.** Separate selection from execution: expose a stable launch intent containing the selected application and remember-default choice. Preserve Files' current launch path through a Files-side host implementation. Add focused tests for selection, remember-default state and cancellation.
3. **Desktop worker adapter.** Add asynchronous application discovery and launch requests to the Desktop worker. Return owned snapshots/results through its existing wake mechanism. Ensure cancellation, stale-result rejection, GIO reference ownership and launch errors are covered.
4. **Desktop shared-widget integration.** Replace the fixed Open With picker with `files/open_with.State`. Use the same geometry, rendering, search, recommended/all filtering, navigation, scrolling, remember-default control and error handling as Files. Route keyboard, pointer, wheel and dismissal through the shared widget. Preserve selected paths and Desktop launch placement.
5. **Remove superseded code.** Delete only the old ordinary Open With catalog, fixed eight-row pagination, custom rendering and custom input handling, plus obsolete state/helpers. Keep Add App shortcut mode and its separate catalog/completion semantics intact.
6. **Regression validation.** Add targeted tests, run the relevant test/build/format checks, review the diff and record results. Keep implementation commits separate from this design checkpoint.

## Desktop Open With acceptance

| Scenario | Expected result |
|---|---|
| One selected file | Correct MIME-specific recommendations |
| Multiple same-type files | Shared applications; remember-default available |
| Mixed MIME selection | No invalid remember-default option |
| Search by name or application ID | Same filtering as Files |
| Large application catalogue | Scrolling and recommended/all navigation work |
| Keyboard navigation | Same focus, Tab/Shift-Tab, arrows, paging and Enter behaviour as Files |
| Remember default | Persisted through GIO and reflected by both hosts |
| Launch failure | Actionable error; picker remains usable |
| Cancel / Escape / outside dismissal | Clean dismissal and no late reopening |
| Reopen picker | Fresh selection, query and request state |
| Async completion after dismissal | Ignored safely; no stale UI mutation or resource leak |
| Desktop-specific launch | Existing app_scope placement and trusted-launcher rules preserved |
| Add App | Existing shortcut workflow remains unchanged |

## Validation

Run `zig build test`, `zig build`, `zig build -Doptimize=ReleaseSafe`, relevant integration tests, `zig fmt --check` on touched Zig files and `git diff --check`. Record actual results; live tests on the user's machine are required.

Manual validation should compare Files and Desktop side by side for recommendations, search, focus, scrolling, default selection and visual presentation. Exercise a successful launch and a failed launch, then confirm the remembered association is honoured by both hosts. Verify no unexpected default changes. Do not claim live validation from unit tests alone.

Do not merge master as part of this work.

## Exclusions

DnD, transfers, deletion, Properties and Trash properties. No whole-file rewrites or unrelated formatting. Keep changes reviewable and coordinate overlapping dialog fields with parallel workstreams.

## Shared policy migration

Files is authoritative. Extract host-neutral application selection first, migrate Files without changing its behaviour, then migrate Desktop. Include bundled editor, audio and PDF preference rules and explicit overrides. Delegate Files-specific navigation and archive/torrent workflows rather than duplicating them. Re-audit current upstream before editing; the earlier audit was against e81089aa.
