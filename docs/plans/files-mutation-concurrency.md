# Files mutation concurrency contract — Phase 2.6

Status: proposed implementation contract; not yet qualified. Extends files-folder-size-invalidation.md and files-mutation-consumers.md. Search implementation remains outside this branch.

## Ownership and linearization

A process-owned hub outlives producers and registered consumers. Producers report once, without knowing subscribers. A single dispatcher owns destructive draining. Consumers own their cache state, applied epoch and publication gate. Use a hub mutex to serialize begin, end, confirmed effects, registration baseline, and publication authorization. A monotonic epoch advances on each report; it is not a substitute for mutual exclusion. No filesystem I/O, allocation-dependent recovery, UI callbacks or consumer callbacks under the hub mutex.

A producer must begin before its first potentially visible filesystem change and end only after its last possible effect, including rollback or cleanup. Confirmed effects may be reported within the scope. End means execution quiesced, not success. Cancellation requests alone never end a scope. Every successful begin has exactly one end, including failure paths. Scope tokens are unique, not path keys; duplicate/stale end is a contract violation and must not release another scope.

## Bounded state and delivery

Store owned component-aware paths and available parent identities; distinguish potential effects from confirmed effects. Bound precise active scopes and pending reports. On allocation failure or capacity exhaustion, degrade to global coverage without dropping lifetime accounting: use a separate overflow-active count and unique move-only-by-convention token ownership, with checked counters and explicit exhaustion failure before mutation. A global active fallback persists until all overflow scopes end. Queue overflow records a global dirty epoch, not a fictitious confirmed removal. Never silently discard coverage. Producers do not wait for consumer reconciliation or retain consumer pointers.

Dispatcher snapshots reports and active coverage under hub lock, then releases it before handing off. Each registered consumer receives the same coverage or a conservative global dirty fallback. Serialize dispatch batches and registration/unregistration with a separate dispatcher lifecycle gate; do not hold hub lock while acquiring consumer locks. Registration establishes a baseline and active snapshot, with global fallback if precision unavailable; a newly registered consumer cannot publish until its baseline is applied. Unregistration quiesces in-flight delivery before freeing state. No unbounded history; a stalled consumer must not cause unbounded retention or block producers. Dirty handoff is bounded; expensive reconciliation is asynchronous.

## Publication protocol

Lock order: consumer mutex then hub mutex for final authorization; dispatcher never holds hub mutex while acquiring consumer mutex. No path takes dispatcher lifecycle gate while holding consumer or hub mutex. Begin/end take hub mutex only. Consumer applies a batch under its own mutex, then advances applied epoch only after all coverage is represented in its dirty state and active-scope view. A gap or failed precise handoff becomes global dirty coverage. Acknowledging an epoch does not mean reconciliation is complete.

Before starting a read, consumer checks applied epoch against hub epoch and active coverage under the publication gate. Capture relevant local revision and read authorization. Release locks for filesystem I/O. Before publishing any result (including missing, error, partial or search batch), hold consumer mutex, acquire hub mutex, validate applied epoch equals current hub epoch, relevant local revision and lifetime still match, and no overlapping active scope. Keep hub mutex through the bounded publication state transition, or use a separately proven equivalent protocol. Prepare expensive or allocating work outside hub lock; revalidate before committing. No check-then-unlock-then-publish. A read that spans a relevant begin/end is rejected by local revision even after active scope ends. Unrelated reports may temporarily defer publication until delivery catches up, but must not force unrelated rescans. Unknown coverage is global. Existing exact results must not be exposed as fresh while a relevant scope is active or coverage is unapplied; lookup/render authorization must obey the same ordering. Do not claim atomic filesystem snapshots across unrelated external writers.

## Folder-size adapter

Keep node lifetime, mutation revision and aggregate pending accounting separate. Begin dirties affected nodes and path bindings, including paused nodes; active coverage prevents overlapping reads and resolution publication. End dirties again where needed and releases only its own scope. Reconcile actual directory contents after the last overlapping scope ends. Existing totals remain approximate. Avoid busy retry: park blocked work and wake on delivery/end or demand change. Newly discovered nodes and paths must consult active coverage, not just flags set on existing nodes. Identity and path scopes must cover relocation aliases; if mapping is uncertain use conservative coverage. Cache mutation application uses invalidateMutation or locked equivalents. Refactor scan reconciliation into preparation and bounded commit if necessary; audit all publication paths including resolution, errors, and lookupIdentity. Do not hold hub lock across filesystem I/O or unbounded tree walks. Exact bounded commit strategy is an implementation prerequisite, not assumed solved.

## Shutdown

Stop accepting new producers before destroying hub; quiesce existing producers and their cleanup, drain or conservatively retire consumers, unregister and join dispatcher, then destroy hub. A lazy cache may register late and retire independently. No raw cache pointers in producer state. No waiting for a consumer while holding hub lock.

## Qualification gates

1. Deterministic interleavings: begin before read, during read, after read before publish, and immediately after publication; delayed dispatch; end before delivery; stale failures and resolution results.
2. Overlapping same-path, ancestor/descendant and disjoint scopes; reversed end order; cancellation and partial effects; duplicate/stale token misuse; newly discovered paths.
3. Two independent mock consumers, delayed delivery, late registration, unregister during dispatch, overflow and allocation failure; no silent coverage loss.
4. Verify no busy retries while blocked, wake on last overlapping end, unrelated measurements preserved, dormant demand recovery, global fallback and shutdown with outstanding work.
5. Exercise real concurrent threads using deterministic gates, not timing sleeps; assert lock order and aggregate invariants. Run Debug and ReleaseSafe test-files, then full qualification before producer integration.

## Implementation order

First implement and qualify bounded scope/epoch state and publication authorization in isolation. Next integrate cache-side scheduling, dirty state and publication gates. Then implement dispatcher lifecycle and multi-consumer delivery, and qualify with mocks before real producers. No live search implementation here. Revisit the bounded publication critical section and exact overflow token representation during implementation review; do not integrate producers until those choices are proven.
