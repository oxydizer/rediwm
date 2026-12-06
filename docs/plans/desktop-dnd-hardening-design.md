# Desktop drag-and-drop hardening design

Date: 2026-12-06

This design follows the [Stage 0 audit](desktop-dnd-hardening.md). The Desktop branch is based on master `16e82f9e`. Master advanced to `cc8d4fc6` with PR #192. The master delta has no changes in the audited Desktop, Files or input paths. Reconcile before integrating production fixes. Shared staging work is tracked at [0e26eed](https://github.com/oxydizer/rediwm/blob/0e26eed/docs/plans/files-staging-admission-ownership.md).

## Ownership at submission

Desktop owns the received pipe, decoded paths and request tracking. The Files window owns the producer lease until Wayland or clipboard teardown. Files I/O owns each job's staging holds. These three lifetimes can end independently.

Use the shared Files staging namespace and job-hold mechanism for window and endpoint submissions. Desktop continues to submit paths through the existing endpoint. The service identifies sources in managed staging and claims the applicable resource before it can be disposed. A recognized managed source for which Files cannot establish a valid hold must fail closed. Use the staging workstream's identity rules for aliases, stale generations and restart. The Wayland transfer marker only selects action policy.

Treat endpoint acceptance as a commitment to schedule an owned job. The shared staging contract must cover the gap between command queue admission and coordinator dispatch. If final hold registration runs on the coordinator, an earlier reservation or equivalent protection must exclude cleanup throughout that gap. Admission failure releases any provisional claims and queue reservations exactly once. Admission and cleanup sealing must share the service mutex. Validate identity before taking the lock. Under the lock, reserve the resource and admit the job as one transaction. If sealing wins, reject the request. If admission wins, cleanup waits until the reservation converts to a hold and the hold retires. A submit acknowledgment can be lost after job admission, so producer release and connection teardown must have no effect on the consumer's holds.

Hold each distinct resource once per job. Release it only when queued discovery, running tasks and any dependent retirement work can no longer access it. Terminal record publication alone does not establish that boundary. A producer disposal marks the resource eligible for cleanup once the final holder releases it. Give failed cleanup to the shared retry and recovery path, with bounded tracking and an observable error. During graceful shutdown, stop admission, retire users and then drain cleanup. Follow the shared namespace recovery contract after a process exit that prevents draining.

Staging covers temporary materialization. It does not authorize source destruction or protect a replacement entry at the same path. Qualify copy through the shared admission path. Initially reject move and Trash from managed staging before admission. A held resource can still be in use by another job, and the hold does not make a destructive operation safe. Report the refusal explicitly. Preserve ordinary native move and Trash for unmanaged sources. Any later copy conversion needs an explicit product decision and consistent Wayland signaling.

## Submission and outcome state

| State | Entry condition | Desktop behavior |
| --- | --- | --- |
| Unsent | No complete submit frame could have reached the endpoint. Includes local validation errors and discarded queued requests. | End the drop without success. Report the local failure when the user needs to act. |
| Rejected | A valid, matched endpoint error explicitly rejects admission under the command contract. | End the drop without success and show the refusal. |
| Awaiting acknowledgment | A complete submit frame can have reached Files. | Keep tracking. A disconnect, invalid reply or observation deadline leaves the outcome unknown. |
| Accepted | A valid acknowledgment binds the request to a job ID in this connection. | Track that job. Source or connection loss does not establish cancellation. |
| Confirmed terminal | A valid terminal frame matches the job and provides the evidence required for this operation. | Report the terminal state and per-item outcomes. Finish Wayland successfully only for the fully successful result defined below. |
| Unknown | Desktop loses observation after possible admission, or the terminal evidence is invalid or incomplete. | End the Wayland exchange without positive finish. Say that Files could not confirm the result and that some items may have changed. Never replay this request. |

Track write progress for the framed stream. An incomplete frame is definitively unsent only if the endpoint requires its delimiter and its connection is closed before any later bytes can complete it. Drain complete buffered replies before handling EOF or a recoverable read interruption. Validate the endpoint envelope and bind a positive job ID once. An identical acknowledgment may be ignored. A conflicting acknowledgment or malformed correlated response cannot establish refusal or success. Ignore unrelated IDs and traffic from an old connection. Retire each request and notify Desktop at most once. Use an instance-local transfer token when returning a completion to the Desktop host. A completion from a retired host must not finish a later drag.

Stage 2 uses explicit unknown reporting. The current subscription and results are scoped to a connection. Reconnect may service new work. It does not recover or replay older work. Durable identity and status lookup are a separate design requirement if product behavior later promises recovery across service restart or result eviction.

## Per-source results and mutation

Preserve the current all-items success rule. A positive Wayland finish requires a completed job and one validated successful result for every submitted source. Use the existing source field where it provides an unambiguous mapping. If path resolution changes that field or the planner omits a source, carry a stable request ordinal from admission through result generation. Validate ordinal bounds and uniqueness with a bounded indexed table. Do not use cardinality, result order or display paths alone to infer identity. Validate the same mapping before applying landed positions to the grid.

Define a same-directory move as an explicit unchanged result. A batch can contain unchanged and changed entries. An unchanged entry by itself cannot authorize a positive MOVE finish without a documented source-side contract. Preserve conservative finish behavior for these batches until that contract is qualified. A partial result reports the confirmed counts and explains when other entries may have changed. A known terminal failure or cancellation can follow mutation. Use language that preserves that fact.

Keep the planner checks for exact duplicates, move-root overlap, symlink handling and destinations inside source trees. Remove the worker's null-operation link path after confirming the production caller inventory. Use explicit actions at the worker boundary. Clipboard paste may derive copy or move from its supported payload format. External default COPY, Ctrl-copy and native Trash retain the policies from PR #190.

For same-filesystem moves, the rename is the mutation boundary. Audit how the executor can bind the intended source and destination parent identities to that operation. A new path check alone leaves a check/use window. For cross-filesystem moves, source detachment must depend on destination commit for the matching entry. Directory retirement also depends on required children and finalization. Validate the source identity at detachment. If supported filesystem primitives cannot provide the required replacement guarantees, document the limit and establish a safe refusal policy before enabling the affected path. Confirm the overwrite and rollback boundaries with the shared Files workstream. Preserve existing no-replace behavior unless an explicit conflict decision authorizes replacement.

## Cancellation and resource limits

Before a submit frame can be accepted, cancellation may discard work. After possible admission, Wayland cancellation, source destruction, Desktop reload and connection close only end Desktop's involvement. They do not certify a Files cancellation or an unchanged filesystem. A Files cancel stops work cooperatively. If mutation has started, report the resulting confirmed changes or uncertainty. On reload, retire local work without retaining pointers to the old host.

Keep one tracked inbound Wayland transfer per Desktop. Use the shared endpoint limits for request bytes, source count and paths before building a submit frame. Cap local queue and in-flight job counts and total retained path bytes. Derive the initial caps from Files admission capacity and existing Desktop consumers. Reject new local work at saturation while keeping previously admitted work observable. Use absolute deadlines for URI ingestion, socket writes and missing acknowledgment. For accepted jobs, use a bounded observation policy that accounts for long transfers and revisions while a conflict waits for user input. Loss of observation maps to unknown. Wake blocked pipe and socket loops when retiring Desktop workers. Keep parsed frames, result identity and placement work bounded and avoid repeated scans of growing buffers or arrays. Record concrete limits with the implementation and test the saturation behavior.

## Implementation sequence

1. Add Desktop outcome tracking and deterministic transport tests. This can progress while the shared staging work continues. Cover rejection, partial send, lost acknowledgment, complete terminal frame plus EOF, malformed frames, and late and duplicate messages. Keep the existing Wayland success gate throughout.
2. Integrate the shared admission hold contract once endpoint and window admission use it. Coordinate on the staging branch before changing Files. Use barriers to prove that producer disposal, disconnect, cancel and service shutdown cannot reclaim resources before job retirement. Check failed admission rollback and cleanup recovery.
3. Validate per-source outcomes, remove the legacy fallback and address shared mutation findings. Use barriers around destination commit and source detachment. Cover mixed results, same-directory moves, duplicate and overlapping roots, alias and replacement, conflicts, permission changes, full storage and symlink preservation.
4. Batch Debug qualification once production changes are ready. Use the independent QA branch for end-to-end fixtures and protocol oracles. Test Desktop reload, service exit, Firefox upload and external file managers. Reconcile current master and run ReleaseSafe during PR preparation. Record runtime results and any remaining integrity limits.

This is the design checkpoint. It does not qualify the proposed protections.
