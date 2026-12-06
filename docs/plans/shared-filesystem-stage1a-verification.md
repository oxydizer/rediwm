# Stage 1A — Independent verification plan

Date: 2026-12-06
Production reference: 3308bbece771a75bbd92e7cadf9b3728ac1704d5
Specification reference: 6fdb03def0a5935a5c681670d6934022527e8909
Qualified QA baseline: 593507f62a8aa84e306e51753a73a7c1d73a0261 (79 tests, no skips)
Status: proposed; no runtime reproduction or instrumentation approval.

All A01–A10 findings remain source-level E1 at the supplied reference.
Reconcile current consumer revisions separately. Do not silently substitute
a later candidate for the reproduction baseline.

## Prioritized cases

| Case | Boundary requested (not an existing hook) | Independent outcome and controls |
|---|---|---|
| V1 A01.1 | queued cleanup before worker acquisition | Rename authorized root A aside; install B with same bytes. Preserve A/B and unrelated sentinel; unresolved cleanup must remain visible. Positive unchanged authorized cleanup. |
| V1 A01.2 | after directory lstat, before opendir; separately ancestor acquisition | Substitute symlink to private sentinel or recreate ancestor. No traversal/removal of substituted tree. Positive ordinary nested cleanup; negative pre-acquisition replacement. |
| V2 A05 | conflict published, before Replace resolution and subsequent acquisition | Replace destination A with B; preserve source, A, B and sentinel on rejection. Positive authorized Replace; stale conflict ID control. |
| V2 A06 | conflict published, before Merge resolution; separately before descendant mutation | Substitute destination directory; preserve both trees. Positive authorized Merge, explicit collision scope, move fallback and partial-progress cases. |
| V3 A09 | deletion queued, before worker/child launch | Replace selected root; preserve original and replacement. Positive authorized deletion. Separate cancellation after verified partial mutation; compare actual per-entry effects with report. |
| V4 A03 | Trash payload/metadata inspected, before restore acquisition/move | Substitute payload and metadata independently; preserve original, replacement, destination and metadata on rejection. Positive restore; destination collision and rollback cases. |
| V4 A04 | selected Trash deletion before acquisition; separately orphan scan before metadata removal where reachable | Replace payload or metadata; preserve unrelated Trash entries. Positive selected deletion. Native FreeBSD orphan route requires separate platform/revision evidence. |
| V5 A07 | registered-window conflict control, no race hook needed for lexical scope | Out-of-parent absolute override, invalid component, stale ID; no unauthorized write, conflict remains and rejection visible. Positive sibling rename; descendant redirection and parent substitution separately. Do not claim external endpoint exploit. |
| V6 A02 | cleanup failure before ownership release; shutdown and worker completion | Inject bounded cleanup error, verify residual tree and independently observable recovery obligation; retry only authorized object, no stale-name sweep. Positive cleanup and successful retry. |
| V7 A10 | before identity verification; separately after verification before unlinkat | Pre-verification substitution should reject using existing protection. Post-verification substitution probes residual race; preserve A/B/sentinel or record actual violation. Positive authorized detach. Do not infer atomic conditional unlink. |
| V8 A08 | native FreeBSD fallback link/unlink, rollback and check/rename boundaries | Destination exclusion, source unlink failure, replacement during rollback, directory fallback collision. Positive supported atomic operation and explicit unsupported capability. Simulation is not native qualification. |

V5 lexical cases may proceed in parallel if an existing authorized service
fixture supports the request. V1–V4 take priority for destructive outcomes.
A02 recovery and A10 residual race are distinct from ordinary terminal reporting.

## Reuse and gaps

- shared_filesystem_evidence.py: bounded descriptor-relative recursive evidence,
  leaf symlinks, mount checks; quiescent trusted root only.
- shared_filesystem_integration.py: independent directory domains and exact
  root membership; a failed domain does not erase known sibling evidence.
- shared_filesystem_authorization.py: immutable original authorization,
  verified directory replacement with retained original, strict rejection.
- shared_filesystem_verdict.py: separate filesystem/report/lifecycle verdict.
- shared_filesystem_adversarial.py: existing disposable substitution controls.
- desktop_dnd_integrity.py and desktop_dnd_action_tests.py: historical oracles.
- Existing coordinator preparation gates are candidates for reuse only after
  source review confirms the exact boundary and absence of added protection.

Extend evidence to regular-file and metadata domains, explicit permitted
metadata transitions, alias/mount evidence, and recovery ownership observations.
Current directory replacement contract is not a general operation policy.
Current collector may lose known descendants within a failed domain.
No claim of atomic snapshots or persistent incarnation proof.

## Qualification gates

1. Pin source, test revision, binaries, build flags, platform and fixture roots.
2. Verify production caller reachability and exact service admission for each case.
3. Review compile-time test-only hooks separately: operation/attempt/boundary
   identity, bounded waits, no extra locks, production pins, serialization or
   authorization changes. Do not infer scheduling from sleeps.
4. Capture original authorization, pre-injection, verified post-injection and
   post-operation states; preserve original and replacement separately.
5. Record actual effects, report, admission/terminal/retirement where applicable,
   and recovery obligation independently. No success inferred from logs alone.
6. Run positive and negative controls, retain raw evidence and exact provenance.
   Distinguish reproduced violation, safe rejection, inconclusive and unsupported.
7. Pair instrumented tests with uninstrumented regression runs; they are distinct
   evidence. Requalify migrated consumers on exact candidate revisions.

## Blockers

Stage 1 hook and build review pending. Exact reusable gate coverage, conflict
Replace UI availability, registered-window service fixture, recovery obligation
observation and deletion child control require inspection. A03/A04/A09 current
consumer reachability after GIO changes requires reconciliation. Native FreeBSD
and mount namespace capabilities are unconfirmed. Missing capability is not pass.
Increment 4.5 metadata policy and 4.6 independent foundation audit remain active.
No production edits, no runtime claims, no blanket release decision.
