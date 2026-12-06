# Native Empty Trash — Recovery implementation plan

Repository: oxydizer/rediwm
Branch: feat/native-trash
Implementation baseline: 857f0265
Last qualified checkpoint: 6e59dc0c

## Objective

Complete native Empty Trash with safe, user-directed conflict resolution through the existing RediWM Files infrastructure. Reuse existing infrastructure by default.

## Stage 1 — Recovery safety

- Capture and pin identities of retained metadata, transaction and affected payload.
- Record the metadata contents presented to the user.
- Release the staging lock while awaiting a decision.
- Reacquire the lock and revalidate the transaction before acting.
- Use atomic no-replace restoration.
- Reject stale decisions and preserve recovery evidence.
- Correct interrupted and short-read handling in metadata comparison.

Qualification: vacant and occupied destinations, concurrent publication, inode replacement, content modification and cancellation.

## Stage 2 — I/O Manager integration

Extend the existing conflict queue with a Trash recovery conflict type. Reuse Manager conflict IDs and queue, coordinator request and response handling, worker scheduling, job cancellation and retirement, conflict ownership and orphan handling.

Suspend only the affected job. Do not occupy a worker or prevent unrelated jobs from progressing.

Qualification: stale and duplicate responses, cancellation, concurrent jobs, window closure and shutdown.

## Stage 3 — Conflict dialog integration

Extend the existing Files conflict dialog and styling. Identify the affected Trash entry and explain that a conflicting metadata record has been retained.

Actions:

- Restore metadata: attempt restoration without overwriting a live publication, subject to worker revalidation.
- Keep both: preserve live metadata and retain the displaced record for recovery.
- Cancel: stop Empty Trash and preserve recovery evidence.

User confirmation alone cannot make an unsafe filesystem operation safe. Disable Apply to all for recovery conflicts. Reuse the standalone conflict host when no Files window is open.

Qualification: all actions, keyboard navigation, stale dialog closure and Desktop-originated conflicts.

## Stage 4 — Production Empty Trash integration

Connect the qualified recovery engine to Files and Desktop through the shared I/O service.

| Area | Requirement |
| --- | --- |
| Execution | Background workers only |
| Deletion | Shared safe_fs engine |
| Progress | Existing transfer reporting |
| Cancellation | Preserve surviving data |
| Recovery | No automatic destructive replay |
| Directory-size cache | Safe invalidation |
| Trash discovery | Home and supported per-volume Trash |
| Linux | Native implementation |
| FreeBSD | Retain existing fallback until qualified |

Audit existing Restore, Delete and orphan cleanup paths for interference with active transactions. Do not expand their implementation scope unnecessarily.

## Stage 5 — Final hardening

| Category | Coverage |
| --- | --- |
| Filesystem safety | Symlinks, mount boundaries, replacement races |
| Concurrency | External Trash publishers, simultaneous jobs |
| Recovery | Partial deletion, crashes, retained transactions |
| Resources | Descriptor ownership, memory, worker availability |
| Performance | Large directories, large entry counts, cancellation latency |
| Compatibility | Files, Desktop, existing Trash producers |
| Regression | Full Debug and ReleaseSafe suites |

Remove superseded prototype code after production implementation passes qualification.

## Execution policy

Implement and commit complete stages. Batch related tests together. Do not interrupt implementation for approval of individual commits.

Reuse is the default. New infrastructure is justified only when existing infrastructure cannot satisfy the recovery contract.

The outstanding architectural limitation is coordination with independent Trash publishers. Advisory locks do not control those processes. Preserve data and reject unsafe restoration when a valid association cannot be established.

No production switch or merge to master until qualification is complete.
