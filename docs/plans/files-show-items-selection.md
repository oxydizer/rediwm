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

## Implementation sequence

1. Reproduce cold and warm launches; isolate the ownership defect with a deterministic regression.
2. Fix ownership and all retirement paths; fence pending selection to the correct directory/listing.
3. Fix hidden visibility and qualify visual reveal in both views.
4. Extend ShowItems to bounded multi-item requests, preserving directory grouping and normal launch behavior.
5. Run focused tests, full Files tests, integration tests and production builds. ReleaseSafe qualification before PR.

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
