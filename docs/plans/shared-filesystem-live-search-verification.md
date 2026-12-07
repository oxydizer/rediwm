# Live Search authorization — independent QA extension

Date: 2026-12-07
Audit reference: 63a220ec
Audited production revision: 3a190318ab92331d320d390277d417995ee92a48
Base QA plan: docs/plans/shared-filesystem-stage1a-verification.md
Status: source audit reviewed; no runtime reproduction, production changes or hook approval.

## Priority review

Accept LS-A01–A05 as P0 candidates (A04 platform-specific). Elevate
LS-A06 and LS-A09 to P0 candidates pending reachability and reproduction.
LS-A07 is P1 false rejection, not permission to weaken identity checks.
LS-A08 is P1 with conditional P0 if unauthorized metadata mutation is
reachable. All classifications provisional; no independent runtime evidence.

## Reuse and additional cases

| Finding | Existing batch / extension | Boundary and required independent evidence |
|---|---|---|
| LS-A01 | V1 extension | After directory creation, before failure/stale-result cleanup: retain original and install replacement; verify neither unauthorized removal nor temporary relocation. Positive owned cleanup. |
| LS-A02 | V2 reuse | Substitute destination before conflict display and separately after approval. Bind approval to displayed object; preserve source, original and replacement. Positive Replace/Merge and stale approval controls. |
| LS-A03 | V1 extension | Between mkdirat/symlinkat and ownership stat: substitute directory or symlink; no adoption or cleanup of unrelated object. Positive owned creation; unresolved ownership/recovery evidence. |
| LS-A04 | V8 reuse | Native FreeBSD link/unlink, check/rename and rollback; Linux no-replace control does not establish conditional source identity. |
| LS-A05 | V2/V7 extension | Before staging publication, exchange, reverse exchange and cleanup: substitute each name independently; verify both identities and history. Positive publication and authorized rollback. |
| LS-A06 | V3/V7 extension | Replace selected root after discovery and independently replace child before acquisition. Preserve retained original, replacement and unrelated descendants; include read/copy and destructive detach cases. Positive authorized descendant traversal. |
| LS-A07 | V7 extension | Explicit unavailable birth-time capability, authorized child removal then directory detach. Distinguish false rejection from unsafe evidence refresh. Live Search owns characterization and positive regressions. |
| LS-A08 | V2 extension | Relocate destination before finalization/reopen; distinguish pinned object from authorized namespace scope. Verify chmod target and protected metadata, separately observe deferred sync target/durability. Positive authorized finalization. |
| LS-A09 | V6 extension | Cancel before/after publication, during reverse exchange and before cleanup; include stale completion and retained continuation discard. Verify actual effects, recovery ownership and retry scope independently. |

Reuse fixtures and oracle mechanisms, not historical runtime verdicts.
The Live Search workstream owns positive immediate/deferred symlink-copy
regressions and ctime fallback characterization. QA may consume those
results with exact provenance but retains independent qualification criteria.
No duplicate production regression implementation requested.

## Additional observation requirements

- Namespace events alone cannot prove correct ownership acquisition or
  absence of unauthorized reads, metadata changes or descriptor-based access.
- Track both exchange operands, original and replacement identities,
  namespace positions and actor attribution across rename/rollback.
- A pinned descriptor establishes object access, not continued namespace scope.
- Distinguish attempted mutation, successful mutation, actual object effect,
  rollback and durable completion. A syscall success alone is not proof of scope.
- Track adversary events separately from production and child-worker events.
- Observe metadata finalization, including descriptor-based chmod; distinguish
  sync/durability evidence from authorization evidence.
- Root/child read authorization requires independent access evidence in
  addition to mutation history and final-state evidence.
- Event loss, unresolved attribution, observation gaps and unavailable
  capabilities leave affected qualification incomplete.
- Observation must not pin production objects or serialize the race under test.

## Foundation integration

Increment 4.5: explicit subject-specific metadata permissions, including
directory finalization and surviving parent changes; no blanket ctime ignore.
Increment 4.6: audit ownership acquisition, descendant evidence, recovery
obligations, false-pass risks and operation-history gaps.
Proposed 4.7: investigate independent history/access observation mechanisms,
coverage, loss, costs and interference. No mandatory production dependencies.
Stage 1 hook review remains a prerequisite for new production adapters.

Exact source reachability, consumer revision reconciliation, available
service fixtures, platform capability and independent observation coverage
remain blockers. No new runtime tests run. No release disposition implied.
