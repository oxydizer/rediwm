# Mutation-aware folder sizes

## Findings
The process-wide size tree is lazy and shared by ordinary Files windows. Choosers are separate processes. Listing refresh only resets viewport demand; age-based revalidation is 120 seconds. A known mutation must bypass that threshold.
sizetree_worker reads unlocked and validates node lifetime/identity, not content revision. finishScan reconciles before honoring rescan. Resolution jobs have independent IDs and can bind obsolete paths. markSubtree skips paused nodes; demand.refresh already resumes pending nodes. Reconcile reattaches existing identities but source-first reconciliation may free moved subtrees. Preserving such subtrees is an optimization, not a correctness prerequisite.
The operation executor dispatches copy, move, directory creation, detach, archive and finalization. Metadata requests separately handle rename, creation, restore, permissions and Git. Deletion workers run rm -r and gio trash in batches; terminal counts cannot describe partial effects. Archive workers write staging and return waiting, not publication; cleanup is another mutation. No window reply or job success can be the sole invalidation trigger.

## Contract
Use a process-owned bounded mutation mailbox, independent of window/job lifetime and of lazy cache lifetime. Producers must not call UI or retain a size-tree pointer. Consumer applies events under tree mutex; no filesystem I/O under that mutex or on UI thread. Reuse service wake or dedicated wake with drain-before-sleep semantics. Drain before rendering and ensure scan/resolution publication is ordered against mutation reporting (a shared monotonic epoch checked at publication, with a synchronized drain/validation protocol; do not rely on wake timing). Never hold mailbox lock while acquiring tree lock if any reverse acquisition is possible. Establish teardown ordering and producer quiescence. No cache means no retained measurements to invalidate, but initialization must not miss concurrent mutations.

Events describe changed parent directories, recursively affected roots, relocation/removal paths and access changes. Prefer parent identity captured from actual descriptors where available; also retain owned path scopes for aliases and resolution invalidation. Match path components, not raw prefixes. Unknown identity, opaque subprocess effects, allocation failure or queue overflow must escalate to conservative dirty scope or allocation-free global dirty epoch. Coalesce without dropping coverage. No new IPC for ordinary windows. Independent chooser processes, other displays and arbitrary external writers are outside the initial guarantee; preserve age-based fallback. Git switch and external torrent writers require explicit coverage decisions; do not imply full external coherence.

For opaque operations bracket potentially mutating execution with begin/end scope, including failure and cancellation. For native operations report actual publication, unlink, replacement and cleanup, or conservatively bracket affected scope. While a scope is active, overlapping measurements must not be advertised as fresh; avoid busy retry loops, resume on end. Concurrent overlapping scopes must not clear each other. For rm/gio invalidate source parents and affected surviving subtrees even on failure; unknown Trash destination requires conservative recovery. Restore must capture actual destination, including newly created ancestors, or conservatively invalidate. Archive staging is counted by the current scanner; cover staging creation, publication and cleanup. Copy replacement and cross-device detach require independent source/destination reporting. Permissions affect readability. Do not change transfer semantics or staging ownership.

## Cache invariants
Separate node lifetime generation, content mutation revision, and pending/rescan state. Mark direct nodes pending once and propagate pending counts through existing aggregate machinery; mark paused nodes too, but enqueue only demanded nodes. Retain last totals as approximate, never exact while dirty. Reject obsolete scan results (including failures and missing paths) before reconciliation; clear scanning and retry only when eligible. Invalidate overlapping path resolution IDs and bindings, including descendants of moved/replaced paths. Preserve independent demand and cancellation. Reconcile by device/inode; source-first freeing is acceptable if correctness holds. Do not transfer identity across filesystems. Preserve mount/symlink policy and cache budgets. Unaffected nodes should not be rescanned in normal operation.

## Implementation sequence
1. Add cache-level dirty/revision primitives and deterministic unit tests for stale scan/resolution results, paused demand, aggregate accounting, relocation and eviction.
2. Add bounded mailbox and lifetime/ordering tests; prove overflow and allocation failure recovery, overlapping active scopes, lazy initialization and shutdown. Choose concrete lock protocol before integration.
3. Integrate native transfer handlers, including cleanup/discard paths, and metadata requests. Trace archive publication and cleanup and deletion subprocess lifecycle to exact call sites before editing those paths. Cover opaque operations conservatively.
4. Integrate UI wake and existing generation-driven repaint; no per-window invalidation hacks. Verify explicit and automatic demand separately.
5. Integration tests with real filesystem ground truth: cut, copy, same/cross-device move, nested ancestor, overwrite, rename, create, Trash/restore/delete, archive publication and cancellation, partial failure, independent windows, external endpoint submit, active scan/resolution, overflow, no demand then reactivation. Use deterministic gates rather than timing sleeps for races.
6. Local Debug and ReleaseSafe test-files, full test, production builds, diff check and human qualification before PR.

## Phase 2.6.2 — consumer publication barriers

The folder-size service now has an optional association with the process-owned mutation hub. This remains unattached until the central dispatcher is integrated.

The ordering protocol is explicit:

- A mutation token reserves a slot and advances the hub epoch at begin. Ending the filesystem mutation advances the epoch again, but does not make it publishable.
- Each ended token remains reserved as a pending delivery until the consumer has applied its cache invalidation and acknowledges that exact token. Multiple concurrent mutations cannot advance the applied watermark prematurely; only the final outstanding delivery advances it to the current epoch.
- Scan and resolution jobs capture the service's applied watermark, not the hub's raw current epoch.
- A publication lease is acquired only when the captured epoch is still current, all deliveries are acknowledged, and the path is not covered by an active scope. The hub mutex is released for the entire consumer commit. New mutation lifetimes wait for active publication leases to drain.
- Workers park on the hub condition variable while the applied watermark is behind, then resume with a fresh job. Service shutdown cancels those waits.
- The service lock is acquired before the short hub lease acquisition. No hub mutex is held while allocating, performing filesystem I/O, invoking callbacks or restructuring the cache.

Scan reconciliation is split into allocating preparation and non-allocating commitment. Successful reads and failed/missing outcomes both pass the publication gate. Path resolution reserves node name and index/tree capacity before acquiring the lease, then commits the identity binding without allocation.

The service exposes `mutationDeliveryComplete(token)`; the dispatcher must call it only after the corresponding cache delivery has been applied and the token has ended. If several tokens overlap, only the final acknowledgement advances the service watermark. `invalidateMutation` remains the cache-side transaction; producer/dispatcher integration is still pending.

Regression coverage added for stale scan rejection, stale path-resolution rejection, per-token delivery acknowledgement, overlapping token lifetimes, publication leases, parked-worker wakeup and shutdown cancellation. No runtime test results are claimed yet.


## Phase 2.6.2 — publication latency qualification (2026-12-05)

Debug qualification at commit `f8981a58`: ordinary `zig build test-files` 935 passed, 6 skipped, 0 failed; opt-in `REDIWM_RUN_BENCHMARKS=1 zig build test-files` 939 passed, 2 skipped, 0 failed. The opt-in run includes unrelated Files I/O benchmarks. No ReleaseSafe qualification was requested.

In-memory reconciliation benchmark, five samples each, medians (milliseconds):

| Cached descendants | Wide (depth=1) | 32-level branches | Producer wait, wide / 32-level |
| ---: | ---: | ---: | ---: |
| 1,000 | 0.535 | 0.417 | 0.542 / 0.428 |
| 10,000 | 5.398 | 4.363 | 5.416 / 4.378 |
| 100,000 | 59.295 | 48.155 | 59.321 / 48.175 |

The benchmark removes the cached subtree under a publication lease; a producer is registered as waiting before commit begins. Preparation is effectively empty because no children are listed, so these figures isolate the removal-heavy commit rather than realistic nonempty scan preparation. They are Debug timings on one host, not portable latency guarantees. The producer wait spans the contested interval and closely tracks commit time. `checkTree` validates indices, ownership, queues and aggregates after each run.

**Release blocker before connecting real mutation producers:** an authorized publisher may retain the lease for O(removed cached subtree size) work, holding up mutation begins for approximately 59 ms at 100,000 nodes in the wide case. Producer priority prevents *new* publishers from overtaking a waiting producer but does not preempt a lease already held. The service mutex is also held for the commit, so Files cache queries can experience the same long pause.

**Next design, not yet implemented:** split atomic cache invalidation from expensive reclamation. During the short leased commit, detach removed subtree roots and perform all externally visible consistency changes (indexes, aggregate counts, demand and path bindings, generation/revisions) atomically; reclaim detached nodes outside the mutation lease with carefully defined locks/lifetime rules. Merely moving `freeSubtree` outside the lease is **unsafe** because it still mutates shared maps, paths and queues. Preserve the existing move-before-remove reconciliation behavior, generation-based stale-worker rejection, allocation-free commit, failure atomicity, memory budgets, and shutdown draining. Introduce a bounded retired-subtree queue or equivalent admission control; if capacity is exhausted, fall back to a correct conservative behavior, not silently drop invalidation or leak storage. Characterize the service-lock and mutation-lease critical sections independently. Benchmark 1k/10k/100k nodes again, plus mixed retained/moved children, under producer contention; require regression coverage for cancellation, concurrent old-worker references, OOM, multiple removals, and close/drain.

## Remaining verification
This is a source-audit and implementation checkpoint, not a claim of exhaustive syscall coverage. Before integrating each producer, inspect its publication/rollback/discard paths and the coordinator's request and resource cleanup lifetimes. Phase 2.6.2 still requires Debug and ReleaseSafe qualification, deterministic race tests, and review of the concrete delivery acknowledgement call sites before producer integration.

## Multi-consumer refinement (review of 2c1d1dc)
The [shared mutation consumers addendum](files-mutation-consumers.md) is accepted; no architectural conflict with cache primitives. The mailbox is process-owned, not size-tree-owned. Select a single central dispatcher as the sole destructive drain, fanning out the same coverage to independent consumers. Producers never know subscribers. Consumers receive bounded synchronous dirty-state handoff only; expensive reconciliation is asynchronous. A consumer unable to accept precise coverage must receive a conservative dirty epoch, not silently miss events. No callbacks under mailbox lock; no unbounded history or producer dependence on consumer progress. Preserve confirmed effects separately from uncertain scopes, including partial subprocess outcomes. A dirty scope is not evidence of removal.

Registration must establish an epoch and active-scope baseline atomically relative to reporting, with conservative dirty recovery if precise scope snapshot is unavailable. Teardown must quiesce delivery. Each consumer owns its publication gate and applied epoch; a dispatcher drain or wake alone is insufficient. Before integration prove that publication and reporting are ordered even when dispatch is delayed, without requiring unrelated rescans in ordinary operation. Concrete lock order and bounded scope overflow protocol remain implementation prerequisites.

Extend mailbox qualification to two mock consumers, delayed/failed precise handoff, overflow, late registration, overlapping scopes, publication races, partial failure/cancellation and teardown. Keep size-tree-specific revisions in the size tree. Live search implementation and listing refactors remain out of scope; the follow-up branch owns them. Existing cache stages 2.1–2.2 remain valid; continue cache primitives before shared dispatch and producer integration.
