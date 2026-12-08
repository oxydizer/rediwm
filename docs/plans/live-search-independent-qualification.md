# Live Search independent release qualification

PR #205; implementation branch feat/files-live-search-reconciliation.
Reference Debug evidence: 3bc4545a6a730b154a4cf230f686650c241e70a4,
1072 passed, 6 skipped, zero failures (owner report). Not final qualification.

## Fixture and observation

Use a disposable private directory, with two search roots A and B.
Under A create alpha/needle-one.txt, alpha/other.txt, alphabet/needle-two.txt,
and needle-root.txt. Under B create needle-independent.txt.
Search for needle using the ordinary recursive search UI. Compare full relative
paths, not just displayed basenames or counts. Keep a second search open on B.
Wait for search completion and subsequent update convergence, with a recorded
timeout. A timeout is not a pass. Record exact revision, build mode, query,
operation, expected and observed paths, and selection. Do not restart the
search to obtain a passing result.

## Functional acceptance

Each case starts with the initial fixture unless stated otherwise.

| ID | Ordinary operation | Expected A results (relative paths) |
| --- | --- | --- |
| LS-Q01 | Initial search | alpha/needle-one.txt; alphabet/needle-two.txt; needle-root.txt |
| LS-Q02 | Create alpha/needle-new.txt | Initial set plus alpha/needle-new.txt |
| LS-Q03 | Delete alpha/needle-one.txt | alphabet/needle-two.txt; needle-root.txt |
| LS-Q04 | Rename alpha/other.txt to alpha/needle-new.txt | Initial set plus alpha/needle-new.txt |
| LS-Q05 | Rename needle-root.txt to plain.txt | alpha/needle-one.txt; alphabet/needle-two.txt |
| LS-Q06 | Rename alpha to renamed | renamed/needle-one.txt; alphabet/needle-two.txt; needle-root.txt |
| LS-Q07 | Move alpha outside A | alphabet/needle-two.txt; needle-root.txt |
| LS-Q08 | Copy alpha to a new folder copied | Initial set plus copied/needle-one.txt |
| LS-Q09 | Change query to other | alpha/other.txt |
| LS-Q10 | Select alphabet/needle-two.txt, then delete alpha/needle-one.txt | LS-Q03 result set; surviving selection remains alphabet/needle-two.txt |
| LS-Q11 | Close search during traversal, reopen and search again | Initial set once; no obsolete rows |
| LS-Q12 | Create B/needle-new.txt while both searches are open | A unchanged; B contains needle-independent.txt and needle-new.txt |

Every result must occur exactly once. B remains unchanged except LS-Q12.
Use Files operations first; external filesystem changes are a separate
capability characterization, not assumed supported by the same notification
contract. Record whether the search was completed or still traversing.
For selection cases inspect the actual selected path, not merely selection count.

## Automation and release gates

Independent fixture/oracle tests validate expected sets and duplicate detection.
Actual UI or service observations are necessary for integration qualification;
oracle-only tests cannot qualify production behavior. Review existing
tests/files_drag.py and application test support before choosing integration
mechanism. No production instrumentation or new dependency required by this plan.

Run Debug, ReleaseSafe and production build against the final reconciled
candidate; record exact HEAD, skipped tests and reasons. Include existing
search engine, scheduler, session, worker, validation and projection suites.
Performance and resource limits require separate measured evidence.
Existing shared filesystem and conflict-policy dependencies are not waived.
A11 remains separate from this matrix. No merge authorization.


## Independent qualification evidence (2026-12-08)

- Python oracle: 8/8 PASS; validates fixture, complete expected sets, duplicate/missing/wrong-path/independent-root/selection rejection. Does not observe Files.
- Candidate b6f4fd4b6a5ac812f7f14030f375fa325f677354: injected projection lifecycle, 37/37 Zig test steps PASS, named test PASS. Fragment sha256 60440b69382f1b367e6a0efc3d7f4f75c07d8271bd0cee6ea0a67c6670bf5327. Synthetic worker batches, not filesystem events.
- Candidate 5488242951a7146480dd0b0efe7e0aa374d383eb: injected independent two-worker cancellation and unrelated-job conflict test, 20/20 Zig steps PASS, named test PASS. Fragment sha256 8f78deb79ffa5db27310caa79c79ffd508d665778ac93776a4865c74b16e6b02. Logical Manager only, no worker filesystem side effects.
- Later PR205 revision 6ae2500321e95290414585b1de474125e6804eef includes changes to io_manager.zig and io_operation_executor.zig; no retest or final qualification claimed.

## Unqualified mutation delivery boundary

Source review of PR205 revision 6ae25003 identifies bounded result and
validation wake/dispatch in src/files/main.zig pollWindows, but no observed
event or syscall notifier that converts ordinary completed filesystem
mutations into a per-search validation/reopen request.

- main.zig service wake calls window.app.serviceUpdated(); this only marks
  service.dirty (app_service.zig), and stepService consumes job records, transfer,
  archive, deletion and ghost updates.
- main.zig search/validation wake callbacks consume results already queued in
  search_engine.zig. They do not originate new mutation scopes.
- app_search.zig offers validateRecursivePath, validateRecursiveResult and
  acceptValidationResult; acceptance can prune or reopen. No consumer-driven
  call from serviceUpdated or stepService was found.
- search_engine.zig has explicit reopenDirectory, invalidateSubtree and
  validation APIs, but the reviewed call sites do not establish automatic
  observation of external filesystem changes.
- app_ghosts.zig watches transfer views in the current folder; this is not
  evidence of recursive-search mutation delivery.

This is a *source-level coverage gap*, not proof of broken running behavior.
The standalone engine's tests can prove explicit reopen and validation, but
cannot establish live automatic delivery. LS must identify a real producer,
the bounds/loss semantics, and the exact dispatch path before QA can credit
automatic LS-Q02..Q08 and LS-Q12 convergence. If notification is intentionally
unsupported, label this capability separately; do not imply convergence by
a timeout, requery, or restart.

Next independent end-to-end test should record (1) both window session IDs,
(2) a confirmed job mutation or external changed entry, (3) publication into
the search's generation-bound event/validation queue, (4) the resulting exact
projected path set and selected row. A test-only observer or reproducible
headless UI harness is acceptable; never add a production-only debug pathway
to establish evidence. Include event overflow/loss outcome, not just
successful steady-state delivery.


## Mutation delivery acceptance (LS-0036)

Automatic delivery is confirmed pending. The following controls supplement
LS-Q01..Q12. Use private regular-file fixtures; observe actual committed
effects independently of service reports. Snapshot only after operations
quiesce. Do not use the snapshot to drive production reconciliation.

| ID | Required production observation |
| --- | --- |
| QA-M01 | Ordinary create/delete/rename/copy/move; include move between A and B, both endpoints converge |
| QA-M02 | Partial completion and cancellation with confirmed effects; reflect only actual effects, including zero-effect control |
| QA-M03 | Establish real queue capacity and observed overflow; recover all affected sessions without manual requery; unrelated session remains correct |
| QA-M04 | Duplicate and delayed delivery; no duplicate rows or resurrection of removed paths after convergence |
| QA-M05 | Query generation transition and window retirement with pending work; old results cannot enter new query or reused slot |
| QA-M06 | Surviving selection remains selected, removed selection disappears, unrelated window unchanged |

For each case record exact revision, query/session/generation, operation
outcome, actual fixture changes, delivery/overflow evidence, projected paths,
selection and bounded convergence. Require evidence that the intended race,
partial effect or overflow occurred; otherwise INCONCLUSIVE. A final snapshot
alone cannot prove absence of transient stale publication. Observe intermediate
generation transitions for M04/M05. Use the actual configured capacity, not
the synthetic oracle's 64-file fixture, for overflow qualification.

tests/live_search_mutation_oracle.py supplies independent quiescent fixture
comparison and six synthetic controls. These do not execute Files, generate
real overflow, or exercise actual cancellation. External mutation support,
symlinks, permission failures, and large-tree resource bounds remain separate
capability cases. Integration adapter awaits LS delivery contract.


## Shared hub integration controls

Master source review: mutation_hub.zig, mutation_coverage.zig,
mutation_dispatch_tests.zig. Existing hub capacity 64, precise capacity 32,
consumer capacity 8, max scopes 8, path capacity 4096 bytes. Reconfirm at
candidate revision. Existing tests cover independent frontiers, retry,
multi-path ownership, reentry, close drain, membership and stale handles.

- M03a: exhaust precise slots or report path budget; global_dirty must
  reconcile every affected active search. Do not assume a precise scope.
- M03b: exhaust all lifetime slots; ScopeCapacity is an admission failure,
  not a delivered dirty report. Verify producer does not silently mutate
  without coverage, and eventual recovery after retirement.
- M03c: refuse sink retention; dispatch returns retry_needed. A later
  accepted report cannot advance deliveredThrough across an older gap.
  Observe actual consumer mailbox pressure separately from hub capacity.
- M04: retain owned report paths before returning true; borrowed report
  storage expires at callback return. Test delayed application after
  subsequent dispatch and retirement.
- M05: membership changes require quiescence. Test window close and slot
  reuse while reports remain owed; distinguish hub consumer identity from
  search session identity. Do not assume one registered sink per window.
- M06: unverified namespace or unknown effect cannot establish lexical
  independence; global dirty may revalidate unrelated roots but must not
  change their correct result sets or surviving selection.

A retained report is not proof of completed search reconciliation.
Require actual projection evidence after retention and bounded recovery.
Existing hub unit tests are not LS integration qualification. No production
changes; adapter awaits LS contract.


## Mutation hub integration acceptance supplement (2026-12-08)

Source review: master mutation_hub.zig and mutation_dispatch_tests.zig; PR205 remains 95204909. Hub retention acknowledgment is not search reconciliation completion. Existing hub tests establish logical delivery controls, not production search behavior.

- H01: distinguish precise-to-global degradation (32 precise slots, 4096 path bytes, 8 scopes) from total reservation exhaustion (64 slots). On ScopeCapacity no effect may begin without coverage. Record actual capacity and outcome; a synthetic burst alone is insufficient.
- H02: retain two overlapping lifetimes independently. End and acknowledge one while the other remains active; do not publish a result as current when its observation intersects the outstanding scope.
- H03: one consumer refuses an older report while accepting a later one. Check retained frontier and eventual reconciliation separately; older retry must not be discarded merely because its epoch is lower than a later report. No duplicate rows.
- H04: a retained global dirty report must survive allocation failure, query retirement and subsequent precise reports until the affected current session is reconciled or explicitly retired. Check both windows and bounded convergence; no manual refresh.
- H05: register/deregister requires hub-wide quiescence. Exercise window close with outstanding delivery and reopen; stable sink ownership must outlive callbacks, and one closed window must not prevent unrelated progress. Do not assume a consumer per window (hub limit eight).
- H06: legacy completeDelivery and synchronizedEpoch are unavailable with registered consumers. Verify existing folder-size consumer and search consumer coexist without losing invalidation or blocking publication. Check shutdown drains all retained reports and publication leases.
- H07: unverified namespace, unknown effect or malformed scope produces global dirty, not precise deletion. Verify actual filesystem snapshot after reconciliation; no inference of removal from invalidation alone.

These are acceptance obligations, not executed tests. Adapt to the integrated API and actual producer/consumer ownership. Native candidate and delivery instrumentation are pending. Existing QA-M01..M06 remain required.
