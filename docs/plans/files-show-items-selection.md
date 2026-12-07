# Files ShowItems selection — audit and remediation

Date: 2026-12-07
Branch: fix/files-show-items-selection
Status: Source audit; runtime reproduction pending.

## Problem and acceptance contract

Firefox's Show in folder opens RediWM Files in Downloads but does not visibly select the downloaded file. The standard org.freedesktop.FileManager1 ShowItems method must reveal the requested items in their containing directories. Select the exact items, set focus and selection anchor consistently, scroll the first selected item into view in both list and icon modes, and request window activation through the existing activation mechanism. Do not open the file itself. Preserve normal folder launches and configured external file manager behavior. No Firefox-specific workaround or GIO/GVFS dependency.

## Existing request path

- src/session/file_manager_service.zig registers ShowItems, ShowFolders and ShowItemProperties, decodes local file URIs, groups requests by parent, and launches the configured file manager.
- data/rediwm-files.desktop uses Exec=@BINDIR@/rediwm-files %f.
- src/start_menu/launch.zig expands the file field code and decodes local URIs.
- src/files/main.zig carries selected_file through Launch and the single-instance OpenWindow request, including activation token.
- src/files/client_lifecycle.zig calls App.selectOnLoad.
- src/files/app_listing.zig stores initial_selection and applies it when processing a listing, setting selected, focused_index, selection_anchor and calling revealIndex.
- tests/files_browser.py tests file-path startup and (under REDIWM_FORCE_DBUS=1) ShowItems by explicitly focusing the window, waiting and pressing Enter.

Reuse this infrastructure rather than adding a parallel launch path.

## Findings

### P0 — borrowed selection path outlives its owner

In main.zig the endpoint loop takes an OpenWindow request and defers request.deinit(a). Client.create receives request.select; client_lifecycle.zig passes it to selectOnLoad, which assigns the borrowed slice directly to initial_selection. The asynchronous listing handler later reads this slice. The request is already destroyed by then. This is a use-after-free risk on warm launches and the strongest source-level candidate for the reported symptom. Runtime causation has not been established.

Give the pending selection independent ownership. Audit allocation failure, consumption, cancellation, navigation, tab/window destruction and handover cleanup. Do not retain pointers into request or listing storage.

### P1 — hidden-file toggle

selectOnLoad calls toggleHidden for dot-prefixed basenames even when hidden files are already visible. Ensure visibility idempotently; do not turn it off. Decide whether a reveal changes persistent preferences or only the destination view; prefer avoiding unrelated persistent changes.

### P1 — selection lifetime and request association

The listing handler clears initial_selection before matching paths. An unmatched listing consumes the request. Bind selection to the intended directory and listing generation; inspect worker publication semantics before deciding whether an unmatched result is terminal. Ignore stale results and cancel pending selection on superseding navigation. Do not retain requests indefinitely or select an unrelated item.

### P1 — multiple items lost

The service deduplicates by parent directory and retains only one item per parent, with a maximum of eight folders. The desktop entry and launch state also carry only one item. Preserve all supported requested items per parent through an explicit bounded representation. Define limits and failure behavior rather than silently dropping requests. Keep ShowFolders separate; audit ShowItemProperties semantics without expanding this fix unnecessarily.

### P1 — visual reveal and activation not qualified

Existing tests verify Enter opens the intended file, but explicitly focus the window and use a fixed delay. They do not prove the selection is visible or that activation works without assistance. Audit revealIndex, initial geometry, sorting, folder view restoration and activation token handling. Respect compositor activation policy.

## Implementation plan and stage gates

### Stage 1 — Reproduction and baseline
- Trace CLI argument classification, endpoint encoding/decoding and request destruction, Client.create, App initialization, worker publication, and revealIndex geometry.
- Record the exact branch baseline and existing tests. Inspect request deinit and allocator ownership before changing code.
- Add deterministic warm-handover coverage that destroys the request before publishing the listing. Use allocator-backed tests to detect invalid lifetime, not reliance on freed bytes changing.
- Establish cold-launch control and reproduce the Firefox symptom where possible.
Gate: demonstrate the lifetime violation independently of Firefox; record any reproduction limitations.

### Stage 2 — Owned, fenced selection
- Introduce an App-owned pending reveal state with owned paths and explicit directory/request identity. Allocate transactionally and release on every exit path.
- Keep the existing single-item transport initially. Arm against the correct listing generation, including hidden-filter reloads.
- Apply only to an authoritative matching listing. Cancel on superseding navigation, tab switch where appropriate, teardown or terminal failure. Inspect tab state ownership before choosing the storage location.
- Resolve exact paths, update selection/focus/anchor consistently, and avoid stale indices across sorting or refresh.
- Test allocation failure, repeated requests, delayed and stale results, cancellation, missing targets and teardown.
Gate: no borrowed request memory survives handover; no stale selection crosses directory/tab boundaries; existing startup behavior passes.

### Stage 3 — Visibility and activation
- Make hidden visibility idempotent; prefer destination-view-only changes unless existing policy requires persistence.
- Inspect initial configure/layout and revealIndex. Defer geometry-dependent scrolling until layout is valid; clamp against the final sorted projection in both view modes.
- Use existing activation tokens and compositor policy; do not bypass focus-stealing protections.
- Test offscreen targets, restored views, hidden targets in both initial states, resize/configure ordering, and activation without test-forced focus where policy permits.
Gate: selected target is actually visible after layout; Enter acts on it; no unexpected preference changes.

### Stage 4 — Complete ShowItems transport
- Separate reveal intent from ordinary directory opening. Audit CLI and endpoint wire compatibility before choosing an explicit multi-item representation.
- Group decoded local paths by containing directory, deduplicate exact paths, retain all items within explicit bounded request limits. Define behavior for invalid URIs, excessive requests and partial launch failures; avoid silent truncation.
- Carry the bounded list through launch, IPC, window creation and pending reveal ownership. Preserve existing single-path CLI, external-manager fallback, ShowFolders and unrelated endpoint operations.
- Select matching items in one listing pass using bounded lookup; focus/reveal the first matching requested item. A directory requested via ShowItems must be selected in its parent, not entered.
- Test same-parent and cross-parent requests, duplicates, directory items, mixed missing targets, special characters, limits and wire compatibility.
Gate: every accepted item is represented through the full request path; normal launches remain compatible.

### Stage 5 — Qualification and PR readiness
- Run focused unit and integration tests, then zig build test-files --summary all, zig build test, and zig build rediwm plus the Files production target (verify target names in build definitions).
- Run ReleaseSafe qualification before PR. Batch local tests where practical; report skips and failures separately.
- Manually verify Firefox Show in folder with Files closed and already running, using a populated Downloads directory in both views.
- Review diff against current master, reconcile relevant upstream changes, check memory ownership, bounds, no UI-thread filesystem I/O, and no new dependencies.
Gate: all applicable tests pass, manual symptom resolved or explicitly unverified, documented limitations reviewed. Do not merge without authorization.

Each stage is a reviewable commit or series of small commits. Update this document with evidence and actual checkpoints. Do not treat planned tests as executed.

## Regression matrix

- Cold launch and warm single-instance handover, including windowless service.
- Delayed listing, request destruction before completion, cancellation and window close.
- Direct D-Bus ShowItems and Firefox Show in folder.
- Offscreen item in a populated directory, icon/list modes and different sort orders.
- Hidden target with hidden visibility initially on and off.
- Spaces, Unicode, percent signs and other valid filename bytes.
- Multiple items in one parent and across parents; duplicates and explicit request limits.
- Missing target, failed listing, stale result and navigation before completion.
- Ordinary folder launches and configured external manager behavior.
- Activation without test-forced focus; verify actual selected paths and visible geometry, not merely window creation.

Use deterministic readiness and assertions rather than arbitrary sleeps where possible. No synchronous filesystem work on the UI thread. No filesystem mutations are required by reveal itself.

## Qualification status

This document records source findings, not a completed fix. No runtime reproduction, test execution or production code changes are claimed. The exact Firefox request and installed binary behavior remain to be verified. The audit used the repository default branch; indexed search results referenced fcc4a9990b7998272b8fb6ae4a0bb292eff961ba.

## Stage 1 source checkpoint (2026-12-07)

Baseline: 6794fa9cfa876fbe435ac3673ee9241cca0dbccb.

- io_endpoint_wire.OpenWindow carries one absolute select path. io_endpoint.OpenRequest.fromWire duplicates it; OpenRequest.deinit explicitly frees it. main.zig defers this deinit around Client.create. client_lifecycle.create calls selectOnLoad, which retains the borrowed slice. applySnapshot reads it later. This establishes the ownership violation without relying on allocator reuse.
- files_main.resolveTarget classifies directories as navigation, not selection. Explicit reveal intent is necessary for directory targets in Stage 4.
- app_listing.applySnapshot rejects older request IDs and virtual-navigation snapshots before applying results. Pending reveal needs its own association and cancellation at navigation and tab parking boundaries; do not replace the existing stale-snapshot gate.
- app_scroll.revealIndex uses current columns, row dimensions and viewport height. Stage 3 must qualify initial configure ordering and final layout.
- app_listing already has owned grouped_folder_selection as a nearby lifecycle precedent. Startup reveal must not select synthetic/missing rows.

Stage 1 remains open: deterministic allocator-backed regression and runtime cold/warm reproduction have not run. No production code changed. The source ownership finding is confirmed; the reported Firefox symptom is not yet reproduced.

## Stage 2–4 implementation checkpoint (2026-12-07)

**Production changes on `fix/files-show-items-selection` are committed but not yet qualified.** This section supersedes the earlier Stage 1 status as a historical progress update; it does not assert a passing post-fix build.

- Baseline evidence from the project owner's local test: 995 Files tests passed, six skipped, and the new ownership regression failed as intended; the existing production build succeeded. The warm single-instance browser test reproduced lost startup selection. Neither failure alone proves Firefox's exact invocation path.
- Pending startup selections now have independent window ownership. They retire on consumption, replacement, navigation, window destruction and failure after window creation. Replacement allocation failure retains the prior valid request.
- Current-directory and stale-request checks gate reveal before selecting. Missing/ghost entries cannot satisfy selection. A valid reveal clears unrelated selections, focuses the file view and uses the existing geometry-dependent `revealIndex`.
- Hidden-file reveal enables hidden visibility only when necessary.
- FileManager1 groups ShowItems requests by directory, deduplicates items and enforces eight directory groups and 16 items per directory with an explicit D-Bus error rather than truncation.
- Built-in launcher now uses `%F`. Multiple CLI file arguments in the same parent pass through the version-1 Files endpoint as bounded `select_many` paths; legacy single-path launches remain supported. The receiving process duplicates request strings before handover and the window makes its own copy before asynchronous listing. External file-manager launches continue to receive folder paths.
- Tests cover ownership, replacement, allocation failure, stale result fencing, missing entries, offscreen icon/list reveal, grouped selection, grouped endpoint validation, and warm launches. Conditional D-Bus integration tests cover single and grouped ShowItems.

### Release gates still open

1. Run `zig build test-files --summary all` and `zig build` against the current branch, fixing all compilation or test failures.
2. Run `python3 tests/files_browser.py` on a capable compositor test host; specifically verify the previous warm regression and the grouped launch.
3. Rebuild and install the updated desktop entry, then verify real Firefox Show in folder and, if available, the conditional FileManager1 bus test. Verify activation without test-forced focus in the installed compositor.
4. Run ReleaseSafe tests, audit the master diff and check CI before opening a non-draft PR. Do not merge without project-owner approval.

The current browser script still uses short settling delays where it lacks a direct selection-ready signal; it verifies activated file paths, not precise pixel geometry or compositor activation policy. The compositor's launch code already creates an XDG activation token and the Files endpoint forwards that token, but independent runtime activation qualification remains necessary.

## Qualification batch 1 — owner-run tests (2026-12-07)

The project owner tested commit `fcc4d14b` in `~/Projects/rediwm-show-items-selection`:

- `git diff --check origin/master...HEAD`: pass.
- `zig build`: pass.
- `python3 tests/files_browser.py`: pass, including the formerly failing warm handover, grouped multi-file handover, cold file-path selection, and grouping/paste behavior.
- `zig build test-files --summary all`: compile succeeded, but the test runner aborted at `worker_git_tests.zig:237`. The existing Git listing test used `testApp()`, whose history started in `/tmp`, then published a `/repo` snapshot. With the new same-directory guard, the snapshot was rejected; the subsequent assertion force-unwrapped a null Git result.

At `5fe79ac4`, the test now navigates history to `/repo` before publishing, then confirms an unrelated `/other` snapshot leaves the current Git result intact. This is a test-fixture update rather than a production relaxation. The full Files suite has not yet been rerun after this correction. Locale and benchmark skips in the original output are expected environment-related skips; the listed cleanup mismatch is from an adversarial test fixture.

Real Firefox/desktop installation, compositor activation without forced focus, ReleaseSafe, and CI qualification are still pending. No master merge has been performed.

## Qualification batch 2 — owner-run tests (2026-12-07)

At commit `d62013dd256cfa41138de42494e9a1af54e18a68`, the owner reran `zig build test-files --summary all`: **1006 passed, 6 skipped, 0 failed**, and **20/20 build steps succeeded**. Git diff whitespace check also passed. The earlier full production build and headless browser integration passed at `fcc4d14b` before the Git fixture-only changes. The Git fixture correction is qualified by this run. Remaining: ReleaseSafe, current-head CI, installed FileManager1/Firefox verification, and compositor activation without test-forced focus. No merge has occurred.

## ReleaseSafe qualification — owner-run (2026-12-07)

At `d181d6c4bc674d29918cde30f060467b5386704a`, the owner ran `zig build test-files -Doptimize=ReleaseSafe --summary all`: **1006 passed, 6 skipped, 0 failed; 20/20 build steps succeeded**. `zig build -Doptimize=ReleaseSafe` also passed. GitHub Nix CI run `47735214946` completed successfully for that commit. The branch compared with master is 35 ahead and 0 behind as checked after CI. Remaining: installed desktop entry and live Firefox `Show in folder`, plus real compositor activation without test-forced focus. No PR or master merge has been performed.
