# Live recursive search: additions and deletions

## Goal

While a recursive name search is open on ordinary local storage, successful deletion removes matching files and folder descendants; creation or copy adds matching entries. No manual refresh. Preserve existing file operation safety. PR205 is not a dependency; start from master.

## Source audit

- app_service.zig finishDeletion calls refresh after terminal job state. app_listing.zig refresh requests an ordinary listing; syncRecursiveSearch does not restart for unchanged query/root.
- app_search.zig sync starts a generation only when eligibility or query/root changes. acceptResult checks session/generation and owns recursive_results separately from ordinary snapshots. finish marks projection dirty. app_listing.zig sync rebuilds the projection outside active gestures.
- search_engine.zig start/cancel and search_worker.zig bounded traversal already provide asynchronous scanning and generation fencing. Worker results include directory_path, including nonmatching directories.
- worker.zig uses platform.watch for the browsed directory, not the recursive tree. platform/watch.zig provides pollable watches, creation/deletion/move flags and bounded drain on Linux and FreeBSD 15+. main.zig pollWindows already polls search worker wake and dispatches results.
- Existing search pauses at result limits; a paused scan is not a complete inventory. Do not present it as one.

## Implementation

1. First deliver deletion and addition through a simple refresh of the existing search. Introduce a same-query refresh entry point and a staging result collection; keep the current projection visible while a replacement generation scans. Use existing result memory limits and paging; swap at a suitable completed or paused boundary, never interpret a partial scan as proof that unvisited entries disappeared. Rebuild through existing selection/path preservation and gesture guards. On query/root change or close, discard staging and cancel the generation. Keep the old projection on refresh failure and report incomplete results. Do not modify file operation authorization.
2. Connect terminal deletion and ordinary listing change to the refresh request. Use a short debounce (initial target 150 ms) and one refresh in flight; a change during refresh requests one subsequent pass. Avoid restarting on every event. Qualify same-search file and folder deletion and root-level addition in the actual desktop before extending scope.
3. Reuse platform.watch for directories discovered by traversal, including nonmatching directories and the root. Install watches outside the UI thread, before scanning a directory where practical; retain watches across refreshes and reconcile the watch set as traversal progresses. Use a simple dirty notification, not per-entry validation. Integrate wake/debounce into existing poll loop; no idle periodic scanning. On directory addition the next scan discovers its children. Stop watches when search closes or root changes. A watch failure means live coverage is incomplete; do not claim full coverage. For paused searches, retain paging semantics and explicitly test changes in already visited directories. Do not silently drop unseen results on partial refresh.
4. Test nested additions and deletions, folder copy, unrelated/nonmatching entries, rename (delete+add), query changes and closing a search. Keep tests focused on normal local use. No shared mutation hub, recovery-intent framework, new file operation authority, or FS dependency.

## Acceptance

Use a real Files window on the owner's local drive. Search a small nested fixture containing matching files and a matching folder with matching descendants. Delete a file from search; it disappears. Delete the folder from search; its descendants disappear. Create a matching file in root and nested folder; both appear. Copy a folder containing matches into the tree; matches appear. Add a nonmatching file; no new result. No manual refresh, visible clearing/flicker, or loss of unrelated results. Check normal response time on the owner's storage; debounce is not a guarantee of total scan latency.

Run Debug zig build, zig build test-files --summary all, and focused Files integration tests. ReleaseSafe deferred until PR per owner policy. Do not merge without approval.

## Tradeoff

A debounced asynchronous rescan is deliberately simpler than incremental reconciliation. Large trees may take longer to refresh; measure typical usage before adding complexity. No claim of complete coverage for unvisited directories in paused searches or unsupported watches. This is a plan, not implemented or qualified behavior.
