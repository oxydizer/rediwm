# Recursive search result index

Status: proposed stage 2 design; implementation and qualification pending. Companion to files-live-search-reconciliation.md.

## Ownership and invariants

The active search owns a StringHashMapUnmanaged keyed by the existing owned absolute result path, with values containing the result array index and filesystem identity (device, inode, kind). Keys borrow path storage, never array element addresses. The result array remains authoritative for ordering and projection. No second copy of path strings. Hard links at different paths remain distinct. Identity is not proof against inode reuse; ambiguous replacement requires validation under the mutation publication protocol.

The index and array must agree at every externally observable boundary. Clear the index before freeing paths on query replacement, navigation, cancellation that clears results, or teardown. Retain it for completed and paused searches. Audit every result mutation and App initialization/deinitialization path, including test fixtures.

## Admission and replacement

Construct the candidate absolute path using existing namespace rules. Look up before allocating name/label or charging a new result. An existing path with matching identity updates metadata in place if changed; unchanged entries are no-ops. A different identity replaces the entry only when validated against current namespace and revision; otherwise mark uncertain and schedule validation. Preserve owned path/name/label when unchanged. Mark projection dirty for changed metadata even below progressive thresholds. Do not transfer identity-dependent selection or focus to a replacement; audit projection selection keys and add explicit replacement handling. Recheck revision and shared publication gate before applying staged updates (stage 4).

For new entries, reserve array and index capacity before committing either structure; on allocation failure leave both logically unchanged, release temporary ownership, and report partial/truncated status as appropriate. Do not use getOrPut in a way that leaves a dangling borrowed key on failure. Count only unique entries toward result count and pause thresholds; all scanned entries, including duplicates, still consume traversal budgets.

## Removal and recovery

During stable bulk compaction, remove each deleted key before freeing its path, move surviving items once, and update surviving index positions using existing map entries. No repeated orderedRemove, no per-entry linear scan, no rebuilding the index for each batch. Parent reopening retains unrelated results and descendant scheduling records. A fresh parent scan can rediscover existing matches without appending duplicates. Missing entries require confirmed removal or typed asynchronous validation; a partial scan is not evidence of absence.

## Bounds and complexity

Expected amortized O(1) hash lookup/insertion per entry (plus O(path length) hashing), O(n) stable compaction and index repair for a single scope, O(n) retained index space. Hash table growth is amortized, not performed per batch. For multiple scopes use bounded coalescing as in the parent design. Account for actual reserved index capacity, including control bytes, alignment and identity/index values, rather than merely live count; inspect the Zig version's hash map allocation layout or use an explicitly budgeted allocator. Charge index capacity and temporary growth peak against an explicit bounded budget within the existing 64 MiB result budget. Account for retained capacity after clear, and release it when necessary. No permanent tombstones or unbounded retry loops. If exact capacity accounting cannot be established, use a conservative upper bound and document it before implementation. Preserve existing result ownership accounting and pause/resume behavior.

## Implementation sequence

1. Audit Item metadata, App lifecycle, all result mutations and projection selection identity. Choose identity storage and budget accounting with concrete Zig APIs.
2. Introduce index lifecycle and transactional insertion; add invariant checks and allocation-failure tests.
3. Implement duplicate admission, metadata refresh and replacement handling; integrate stable pruning and index repair.
4. Connect exact parent reopening and test interrupted parent traversal, stale cursor rejection, rediscovery and new children. Shared mutation gate and uncertain validation remain stages 3–4.

## Qualification

Test repeated batches and same-path rediscovery, metadata refresh, identity replacement, hard links, sibling prefixes, removal followed by reinsert, stable order, exact accounting, allocation failure at each reserve point, query reset, pause/completion, teardown and independent windows. Assert array/index agreement after each mutation. Use operation-count instrumentation on large repeated batches and bulk removals to detect quadratic regressions, not timing alone. Test budget exhaustion and retained capacity, and ensure duplicate batches still consume scan budgets. Run Debug and ReleaseSafe Files suites at the agreed batch checkpoint.

No live mutation integration or test execution is claimed by this design.


## Implementation note — incarnation checks

The live-search result index stores device ID, inode ID, and ctime (seconds and nanoseconds), in addition to the borrowed path and result position. Device/inode alone is insufficient because inode numbers can be reused. ctime is an additional incarnation discriminator, not a universal filesystem generation number; if identity evidence is incomplete or inconsistent, reconciliation must remain conservative rather than transferring selection or cache state.


## Implementation accounting update

The current implementation reserves 512 bytes per admitted index entry against the 64 MiB result budget. This is a deliberately conservative bound for the expanded identity/parent/revision value, hash-table slot over-allocation, control storage, and transient old/new table overlap during growth. Result-array accounting reserves three `Item` slots per admitted result to cover peak old/new array allocations. These slot/index reservations are retained after pruning because backing capacities and hash tombstones remain allocated; only payload-string charges are released. A failed second-stage reservation also retains a full slot/index reservation charge because the first allocation may already have grown backing capacity. `clearResults()` releases both backing stores and resets the reservation budget. Revisit these bounds only with allocator-layout evidence and equivalent or stronger peak-memory coverage.
