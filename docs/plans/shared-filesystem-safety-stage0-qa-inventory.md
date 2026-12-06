# Shared filesystem safety — Stage 0 independent QA inventory

Date: 2026-12-06
Owner: test/desktop-dnd-integrity
Partner: feat/shared-filesystem-safety
Scope: existing Desktop DnD evidence and migration requirements; not a repository-wide safety audit.

## Evidence and reference revisions

- Initial source audit: e81089aae22858d1236931066fc78b2a83768de7 ([findings](desktop-dnd-integrity-findings.md)).
- Lifecycle audit: 6ac465f5bd2576e97aa3499e9d9b56bff6fbc4aa ([lifecycle](desktop-dnd-integrity-lifecycle.md)).
- Native inbound reproduction: 69b12839770e88496d9b0d0ce2acf9f42c23c1bf ([reproduction](desktop-dnd-integrity-reproduction.md)).
- Dangling link runner: 6668596a; resolver inspection: 9fa42a32 ([defect](desktop-dnd-dangling-symlink-defect.md)).
- A3 runner: 544f0740005304c44b0de4a80745e909136836b9; audited production: 406e9f21162ed4304707d4f3566fe49d947c1c25 ([results](desktop-dnd-integrity-batch-a3-results.md), [audit](desktop-dnd-integrity-batch-a3-source-audit.md)).
- [Living roadmap and evidence index](desktop-dnd-integrity-roadmap.md); [B1 conflict plan](desktop-dnd-integrity-batch-b1-plan.md).

These are historical checkpoints, not claims about current master or the shared safety branch. Raw operator logs remain in local /tmp directories; this inventory reviews committed reports, not the raw logs. No new live tests were run.

## Source inventory

| Area | Files | Safety boundary |
|---|---|---|
| Desktop receiver | src/desktop/embedded.zig, src/desktop_drop.zig, src/desktop/watcher.zig | Negotiation, URI handoff, operation selection, completion |
| Desktop submission | src/desktop/transfers.zig, src/desktop/embedded_drag.zig | Admission, job correlation, native drag ownership |
| Files receiver | src/files/client_dnd.zig, src/files/app_requests.zig, src/files/io_requests.zig | URI decoding, canonical resolution, source filtering, destination checks |
| Export lifetime | src/files/client_clipboard.zig, src/files/clipboard.zig | Drag completion and staging lease release |
| Service lifecycle | src/files/io_coordinator.zig, src/files/io_coordinator_resources.zig, src/files/io_coordinator_tasks.zig | Cancellation, retirement, resource ownership and cleanup |
| Source removal | src/files/io_detach.zig | Parent descriptor, no-follow identity checks, unlink boundary |
| Conflicts | src/files/app_dialogs.zig, src/files/app_transfers.zig, src/files/app_paint.zig | User authorization, asynchronous resolution |

See historical audits for exact source paths and control flow. Reinspect candidate revisions before applying these findings to them.

## Confirmed defects and contract gaps

| ID | Classification | Evidence and existing regression |
|---|---|---|
| D1 | Confirmed defect | Native Files to Desktop move and Ctrl-copy create implicit symlinks, preserve original, no qualifying job. Existing qualification runner files-move/files-copy, including modifier and re-entry cases; roadmap evidence index. |
| D2 | Confirmed defect | Standalone dangling links omitted; mixed selections complete with source_count 1 of 2. Existing desktop-move/desktop-copy --fixture dangling and grouped cases. Resolver uses realpath on complete source, then filters null results. Live canonical reply not captured. |
| D3 | Confirmed critical defect | External MOVE-only to empty Desktop accepted and finished after symlink creation. A3 case 05; source-drop 2 and source-finished. Actual external deletion not demonstrated. |
| C1 | Contract conflict | External COPY to empty Desktop creates a symlink, consistent with historical product docs but not QA independent-copy contract. A3 case 04 remains red pending explicit decision. |
| L1 | Confirmed UI limitation | Replace not exposed by Files conflict dialog; B1.2 blocked. Service capability is not UI qualification. |

A3: 4/6 passed, A2: 8/8 passed (negotiation only). The A3 failures are external to Desktop, not external to Files. The negative producer oracle intentionally requires cancellation for MOVE-only. This supersedes stale statements in the A3 results and audit follow-up that suggest a harness expected-action bug. No such bug was established.

## Unresolved risks (not reproduced defects)

| Risk | Required adversarial evidence |
|---|---|
| Early finish releases archive staging before receiver consumes it | Pause receiver before admission/open; finish or disconnect producer; verify staged bytes and authorized cleanup ordering. |
| Path replacement between inspection and execution | Replace source or destination with a different inode at controlled boundaries; verify original authorization is not transferred to replacement. |
| Conflict wait invalidates authorization | Replace destination while dialog is open; verify resolution cannot overwrite an unauthorized replacement. |
| Alias and mount transitions | Exercise symlink, bind mount and mount replacement; verify boundary decisions and no unrelated mutations. |
| Source detach race | Challenge identity checks immediately before destructive syscall; distinguish kernel guarantees from residual userspace windows. |
| False success or partial operation | Inject admission failure, disconnect, cancellation and partial copy; correlate protocol, terminal/retirement and actual filesystem effects. |
| Cleanup ownership/restart | Race staging cleanup with admission, consumer completion and restart; verify replacement and unrelated objects survive. |

These are requirements for future tests, not claims that deterministic injection already exists. Source audits establish early finish and asynchronous submission paths, but not every resulting failure.

## Existing independent mechanisms

- tests/desktop_dnd_qualification.py: private headless session, genuine gestures, hit tests, action parsing, job observation, executable identities and evidence retention.
- tests/desktop_dnd_integrity.py: lstat/readlink/recursive manifests, SHA256, independent-copy inode checks, job correlation and retirement. Six oracle tests cover wrong links, hardlinked copies, dangling links/directories, retirement, failed and partial jobs.
- tests/desktop_dnd_action_tests.py: matching Wayland offer/source, action changes, leave, missing drop, unresolved offer and launcher isolation (six tests).
- tests/desktop_dnd_target_client.c: separate Wayland producer/receiver, action masks, URI exchange, cancellation, disconnect and completion traces.
- tests/desktop_dnd_batch_a.py: existing negotiation matrix, including A3 external producer cases.
- tests/ipc_client.py: compositor launch, hit testing, pointer and key control, frame waits.

Reuse these mechanisms. Add controlled barriers at safety boundaries only where needed; do not duplicate existing cases or replace real UI gestures with service calls.

## Qualification gaps and limitations

- B1 Skip/Rename/Cancel not yet run; Replace blocked. Grouped conflicts, special destinations, internal Desktop operations, archive staging and failure injection remain open.
- External fixture exchanges URI data but does not consume payload or delete originals. A2 does not establish end-to-end transfer integrity.
- UI-originated service observer cannot obtain submitter-only per-source results; use independent manifests and record unavailable evidence. Do not impersonate submitter.
- Negative job observation is bounded; missing or ambiguous evidence is inconclusive. Renderer startup failures do not qualify a case.
- Cross-device and mount namespace cases require verified distinct devices and available namespace privileges. Unsupported environments are skipped/inconclusive, not passed. Availability has not been established for this QA inventory.
- No deterministic filesystem mutation barriers or restart recovery tests established in the reviewed DnD harness.
- Raw logs are operator-local; preserve them. No new build or runtime qualification in this inventory.

## Migration regression contract

Keep all existing regular, directory, valid and dangling symlink, grouped, modifier, cancellation, withdrawal/re-entry, external negotiation and A3 cases effective. Preserve independent oracles: exact object kind, link text, content, identity where required, absence of unintended entries, source retention/removal rules and terminal/retirement evidence. Do not weaken assertions to fit implementation. Resolve C1 through product decision, not silent test changes.

For each consumer migration record candidate SHA, binaries, environment, exact commands, manifests and logs. Run affected existing tests plus new adversarial cases, then relevant Debug and ReleaseSafe Files/compositor suites. A passing internal assertion is not a substitute for actual filesystem outcomes. Critical unresolved defects block affected qualification.

## Partnership milestones

Stage 1: challenge evidence lifetime, authorization, kernel guarantees and residual races.
Stages 2–5: review injection boundaries and missing adversarial cases.
Stage 6: independently qualify shared mechanisms against approved integrity contract.
Stage 7: requalify each affected consumer; historical passes do not transfer automatically.

QA remains independent, test/evidence only. Continue B1 without a shared branch dependency. No production changes or merge authorization.
