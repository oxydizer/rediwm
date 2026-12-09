# Shared Files mutation consumers — design addendum

Companion to [Mutation-aware folder sizes](files-folder-size-invalidation.md). This is a proposed contract for review before mailbox integration, not a second implementation plan. The folder-size branch owns producer integration and shared infrastructure; a subsequent live-search branch owns search reconciliation.

## Shared service boundary

- Keep mutation reporting process-owned and independent of windows, jobs, size-tree nodes and search sessions. Producers report once; they must not know consumers.
- Use owned, component-aware path scopes, changed parent directories, recursive affected roots, relocation/removal and access-change information. Preserve parent identities where available. Distinguish confirmed effects from potentially affected scopes; aggregate subprocess success/counts do not prove individual removal.
- Preserve begin/end semantics for opaque operations, overlapping active scopes, failure/cancellation, and conservative fallback from the existing plan. Do not infer a deletion merely from a dirty scope.
- Keep ordinary Files windows in scope; external writers and independent chooser processes are not guaranteed coherent.

## Delivery and ordering

A destructive queue may be drained by one central dispatcher that fans out to all registered consumers, or use bounded independent consumer cursors with explicit gap detection. Do not allow the size tree to consume notifications before search can observe them. A single dispatcher is a reasonable initial choice; the implementation owner should select and document the concrete protocol.

Every interested consumer must observe either relevant mutation coverage or a conservative invalidation covering any missed events. A slow, absent or newly registered consumer must not block producers or cause unbounded retention. Registration/initialization must establish a consistent epoch and active-scope snapshot; teardown must quiesce callbacks and release owned data safely. Overflow/allocation failure must preserve an allocation-free dirty fallback for each consumer, including active-scope uncertainty.

Use a common monotonic mutation epoch and synchronized publication validation, as required by the folder-size plan. Each consumer owns its own content revision, dirty state and publication gate. Unrelated mutations need not force global rescans in normal operation. A wake alone is not an ordering guarantee. No UI filesystem calls, filesystem I/O under cache locks, or callbacks under mailbox locks. Document lock ordering and lifetime ownership before integration.

## Live search consumer (follow-up, not this branch's implementation scope)

- Reconcile active current-directory filters and recursive searches, including inactive tabs retaining search state where applicable.
- Confirmed removal invalidates matching paths and descendants. Uncertain scopes require bounded asynchronous validation or conservative refresh, not blind removal.
- Prevent in-flight search batches from resurrecting removed results. Existing query/session generation checks alone do not establish mutation ordering; validate against relevant mutation revisions or replace the affected generation when needed.
- Preserve query, root, selection of surviving entries, result limits, pause/resume behavior, memory budgets and safe ownership of strings borrowed by projections. Do not restart every recursive search for every deletion.
- Start with Delete and Move to Trash; extend to relocation, creation and other mutations separately. Existing listing refresh mechanisms remain in place until deliberately integrated.

## Acceptance for shared infrastructure

In addition to existing size-tree tests, prove with deterministic tests that two consumers observe the same mutation coverage; a stalled consumer or overflow cannot silently lose coverage; late registration sees a consistent baseline; overlapping scopes remain active until all relevant ends; publication racing with mutation reporting cannot advertise stale state as fresh; and shutdown cannot call a destroyed consumer. Test partial deletion/failure and cancellation without assuming all requested paths disappeared.

No search implementation or directory-listing refactor is required in the folder-size branch. Avoid a speculative general event framework: a small typed mutation contract and bounded dispatch mechanism are sufficient. Agree on this contract before producer integration; report any incompatibility with the existing plan rather than creating a parallel notification system.
