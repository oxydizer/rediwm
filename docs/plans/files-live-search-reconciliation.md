# Live recursive search reconciliation

Status: implementation in progress on `feat/files-live-search-reconciliation`; shared mutation API integration remains pending. The committed design is authoritative; implementation and test status are tracked below. Scope: Delete and Move to Trash initiated through the shared Files I/O service. No recursive external filesystem watcher, new traversal engine, or independent mutation bus. Current-folder filters retain their existing listing refresh path; verify it in qualification.

## Dependencies and ownership

The folder-size work owns process-wide mutation reporting, centralized fan-out, registration baselines, overflow recovery and ordering primitives (see fix/files-folder-size-invalidation, docs/plans/files-folder-size-invalidation.md and files-mutation-consumers.md). Search owns its consumer state, validation work and publication gate. Producers never address search windows. Integrate only after the shared API and lock ordering are established; do not assume a wake or dispatcher drain orders publication against reporting.

## Audit baseline

app_search.zig owns result strings and memory accounting; app_listing.zig copies strings into a separate projection arena and preserves surviving selection/focus by entry/path. Rebuilds defer during selection band, drag and wheel glide. app_tabs.zig parks history only, not live search state. main.zig dispatches search results by window session ID. worker.zig watches the current listing, not all descendants. search_engine.zig schedules children before forwarding results and retains pending directory/continuation work. search_scheduler.zig retains path deduplication records for the generation, with queued versus dispatched state; PathQueue.remove is linear plus ordered removal. search_worker.zig owns bounded batches and cursor continuations; new directory tasks reopen a pinned root without following symlinks, but continuations can outlive namespace changes. io_discovery.zig collects device/inode metadata and collapses stat failures into unavailable; that is not evidence of absence.

## State and invariants

Separate query generation (session/root/query), shared mutation epoch, and per-directory work revision. A task and continuation carry the revision of their original directory traversal, never a freshly stamped revision for an old cursor. A revision must not be reused while any stale task can return, including deletion/recreation of the same path. Use monotonic per-session tokens with checked exhaustion and conservative generation replacement. Scheduler records own paths; tasks own independent path and lease storage. No worker holds App pointers. A session retains its mutation baseline even when traversal is idle, paused or completed. Closing or navigating cancels validation and traversal, releases retained state and rejects late results.

Use component-aware absolute path matching (root slash, trailing separators, sibling prefixes); no lexical normalization that changes symlink semantics. Parent identity and worker-side namespace checks resolve aliases where supported; hard links are distinct directory entries, never remove all links by inode. If coverage cannot be mapped reliably, mark uncertain and recover conservatively. Root identity changes require cancellation and a new explicit validated baseline, not silent adoption of an unrelated directory.

## Mutation handoff and publication

The process-owned search consumer receives bounded dirty-state handoff, coalesces overlapping scopes and schedules work outside mailbox locks. Register before establishing search baseline; account for active opaque operations. Use the shared synchronized reporting/publication protocol at both traversal admission and final result publication. A delayed dispatch must not allow stale results to be advertised as fresh. Gate child enqueue, continuation reuse, result acceptance and completion status. A parent batch can contain a deleted child even when its own path is outside the removed subtree: invalidate or filter that batch using relevant parent coverage. Do not stamp an old cursor with a new epoch. If a mutation races with a staged commit, reject/reconcile it. No filesystem calls or expensive reconciliation under mailbox locks; no filesystem calls on UI thread. Define concrete lock order with infrastructure owner before integration.

## Confirmed removal fast path

For a confirmed removed entry, prune exact path and descendants for a directory (component boundaries). Invalidate affected directory revisions and parent traversal work that could rediscover the entry. Compact affected queues in bulk; release queued paths, update seen records and process/session counters, drop pending directory and affected continuations. In-flight work may finish bounded batches but cannot enqueue children, publish or resume stale cursors. Keep unrelated work and results. Reopen affected parent traversal only when necessary to recover unconsumed entries; reconcile its direct entries by path/identity rather than append duplicates. A removal report does not authorize deleting a newer incarnation: overlapping creation/replacement or ambiguous identity requires validation. Completed searches need no traversal restart for an unambiguous deletion. Remove result strings exactly once, subtract the same byte charge used at insertion, and mark projection dirty even below progressive thresholds. Preserve query, surviving selection, focus where possible and clamp scroll; defer visual reorder during gestures, but prevent stale gesture targets from being treated as validated entries.

## Uncertain scopes and partial operations

Opaque begin/end scopes may overlap; keep relevant work dirty until all overlapping operations end. Aggregate subprocess status or completed_items is not per-path evidence. Validate asynchronously using bounded worker tasks and typed outcomes: absent (ENOENT/ENOTDIR with verified namespace), present with identity/metadata, replaced, inaccessible, transient failure, cancelled/superseded. Never treat permission or generic I/O errors as deletion. Use no-follow semantics and verify parent/root identity; revalidate against the current mutation revision before applying. Preserve surviving entries; update replaced entries without inheriting old identity-dependent selection/cache state. If traversal was interrupted, reconcile affected directories and resume necessary work without duplicating matches. Do not claim completeness while coverage remains uncertain. Confirmed root removal clears obsolete results, cancels work, preserves query and presents unavailable location; root replacement requires a validated new generation. Existing navigation behavior remains intact.

## Boundedness and complexity

Bulk compact each queue and result array in a single pass per coalesced scope batch, rather than calling PathQueue.remove/orderedRemove for each match. Update seen-map entries safely (no invalid iterator use), free ownership once, maintain exact counters and queue priority/fairness. Aim for O(n) in retained entries for a single scope; for multiple scopes use bounded coalescing or component index, document worst-case O(n*s) with bounded s; never hide quadratic repeated removals. Average O(1) revision lookup by directory key. Slice large reconciliation passes across event-loop turns or use bounded staged work with publication validation; avoid long UI stalls. Keep scope/revision/validation storage bounded by explicit count and byte caps; no permanent tombstones. Retire invalidation state only after old work cannot publish. Existing scheduler queued limits (16,384/session, 65,536/process), queued path bytes (16/64 MiB), seen path bytes (64/256 MiB), 128-entry worker batches, 64 MiB result budget and pause/resume behavior remain authoritative. Charge additional state explicitly. Reconciliation work counts against bounded cumulative work/time budgets; do not reset budgets on every mutation or silently resume a paused traversal. Use coalescing, bounded retries and conservative dirty fallback on overflow, allocation failure, ambiguous identity or revision exhaustion. Fallback may replace the affected generation, preserving query and surviving selection where feasible, but must not loop indefinitely under continuous mutations. Unrelated mutations must not trigger ordinary full rescans.

## Implementation stages

1. Pure path/identity scope helpers, result compaction and accounting tests; no shared API dependency.
2. Scheduler bulk invalidation and revision-aware tasks/results/continuations; test queue counters, stale parent batches and fairness. Introduce bounded reconciliation state and duplicate-safe parent recovery.
3. Worker-side typed validation and root handling, including cancellation and partial outcomes; test deterministic races without UI filesystem calls.
4. Integrate shared mailbox consumer and publication protocol; prove registration, active scopes, delayed fan-out and teardown ordering. No parallel infrastructure.
5. Wire projection, completion/dirty status and current-folder regression coverage. Qualify Debug and ReleaseSafe, then interactive multi-window testing.

## Current implementation progress

Stage 1 primitives and the initial Stage 2 scheduler/result-index work are committed on the feature branch. The current implementation adds:

- A persistent per-window result index keyed by borrowed result paths, with device/inode/ctime incarnation metadata and array position.
- Scheduler-side incarnation records for every traversed directory, including directories whose names do not match the query. No-follow stat results identify directory-to-file, directory-to-symlink and directory-to-new-directory transitions before the UI callback.
- Search batches carry the verified identity of the directory that produced them; result-index entries retain that parent device/inode identity, its ctime validation stamp, birth time when available, and the parent traversal revision. Root identity is pinned by device/inode and available birth time; ctime is excluded because a directory's ctime changes as its contents change.
- Transactional admission: result-array and index capacity are reserved before either logical structure is changed.
- Stable result compaction with index-position repair and matching result/index memory charges.
- Identity replacement handling clears identity-dependent projection state. The preferred incarnation tuple is device, inode and statx birth time; ctime is retained as metadata and used as a conservative fallback on filesystems that do not expose birth time.
- Directory-to-file invalidation, directory-to-directory traversal replacement at the original depth, and file-to-directory admission. Replacement notifications reach the UI even when the directory name itself is not a search match, so stale descendant results are still pruned.
- Unavailable entries do not invalidate prior directory state; permission/stat failures are not treated as deletion.
- Engine APIs for subtree invalidation, directory replacement/admission and exact parent reopening.
- Allocation-safe scheduler reopening: the existing dispatched record remains intact if queue allocation fails.
- Regression coverage for result-index pruning/accounting, duplicate parent-batch admission, ctime-based inode-reuse detection, candidate-string and reservation allocation failures, scheduler reopening allocation failure, engine-level directory replacement/parent recovery, and deterministic linear-work operation counting for large subtree invalidation. A UI-level directory-to-file replacement regression now also verifies descendant pruning, stable result/index consistency, exact memory accounting, and clearing selection/focus/anchor/click state from the replaced object.
- Stage 3 validation workers now use a separate bounded pool, component-by-component no-follow root/parent resolution, root and parent identity checks, and typed absent/present/replaced/inaccessible/transient/cancelled/superseded outcomes. Results carry the parent traversal revision and are rejected if that revision changes before publication. UI reconciliation now distinguishes root, parent and entry replacement scopes: an absent root retires stale results while retaining the query, a validated root replacement starts a fresh generation, and a replaced parent invalidates only its subtree before rescheduling it beneath the unchanged grandparent.
- Validation admission is capped at 16 worker slots, 64 pending tasks, 8 combined in-flight/pending tasks per session, and 2,048 cumulative validation submissions per session generation. Pending work is retired on session cancellation and subtree invalidation. Identical requests are coalesced by session generation, path, expected target/parent identity and parent revision; overlapping but non-identical scopes still require mutation-consumer coordination.
- The main poll loop now drains validation completions separately from traversal completions. Validation result application checks the target and parent identity still match the indexed result.

The implementation deliberately keeps filesystem identity separate from pathname equality. A replacement is never treated as continuity merely because it occupies the same path. Descendants are retired when a directory identity changes, and the replacement directory is scheduled as new work.

**Verification status:** the commits and tests above have not yet been compiled or executed. Stage 3 still needs integration with the shared mutation mailbox, overlapping active-operation scopes, and a final publication gate; the current validator is a bounded worker/API foundation, not a completed mutation consumer. Do not treat this list as passing qualification. The agreed batch-testing checkpoint remains after Stage 2 and Stage 3 are ready.

## Qualification matrix

- Exact file deletion, directory descendants, sibling-prefix collision, root slash, symlink entry, hard links, alias ambiguity, delete/recreate same name.
- Queued, pending, running, completed and paused traversal; retained cursor and parent batch racing removal; no resurrection or duplicate entries.
- Partial rm/trash failure, cancellation, inaccessible parent, transient I/O, root deletion/replacement, overlapping operations and delayed dispatch.
- Two windows with overlapping roots and unrelated roots; query change, tab switch, close during validation, completed search receives mutations.
- Selection/focus/scroll, active gesture deferral, projection below threshold, exact result and queue memory accounting, allocation failures.
- Large subtree bulk compaction with operation-count assertions, bounded scope overflow, repeated mutations, fairness and no budget bypass.
- Deterministic barriers for reporting versus child enqueue, result acceptance, completion and projection publication; no sleeps as correctness proof.
- Run zig build test-files and zig build test-files -Doptimize=ReleaseSafe, plus full builds/tests and manual Delete/Trash qualification before merge.

Open integration questions: exact shared gate API, active-scope snapshot and identity coverage, and concrete bounded reconciliation budgets. Resolve with infrastructure owner before stage 4; stages 1–3 may proceed independently. This document is design only, not a claim of implemented or tested behavior.
