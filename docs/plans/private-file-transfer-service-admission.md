# Protected Files admission interface proposal

Review draft for MOD, LS, FS and QA. This proposal follows the [architecture audit](private-file-transfer-architecture-audit.md) and LS-0018. It uses the current Files admission model on master `b049fe03b02f6d190dab6f6b8c57c4e2ab929a99`. The names below describe interface roles. Wire encoding, provisioning and numeric limits remain open.

## Inputs and ownership

| Input | Owner and contract |
| --- | --- |
| Compositor claim | Issued only on the provisioned service control channel after an accepted drop. Binds a service epoch, drag generation, source endpoint, seat, exact receiver endpoint and surface, and the delivered device and offer. Desktop uses a compositor-owned target binding. The frozen action is copy or move. Client object IDs and request IDs are correlation data. |
| Prepared source set | Service-owned, immutable, ordered, and bound to the originating endpoint. Each entry carries its path and original evidence with explicit availability. The service resolves it through the authenticated claim. A receiver cannot replace it with paths or add, reorder or refresh evidence. If consumer policy filters entries, each survivor retains the original path and evidence together. |
| Destination authorization | Receiver-owned authorization prepared through LS policy and transferred to the service as an independent input. It is bound to this receiver and its chosen target. Any required FS acquisition or validation runs off the compositor and UI threads. Source evidence confers no destination rights. |
| Job origin | A live Files window handle or a provisioned Desktop consumer. It routes outcomes and conflict handling. It must match the receiver associated with the claim and cannot establish that association by itself. |

LS owns `SearchIncarnation` capture, `TransferSource` evidence propagation, destination authorization and consumer policy. FS owns worker acquisition, mutation and recovery. The compositor registry stores binding metadata, an opaque service reference and lifecycle state. It does not need the LS evidence layout.

## Service entry point

An internal asynchronous operation takes a compositor claim, destination authorization and job origin. Its terminal result is `admitted(job_id)`, `rejected(reason)`, `revoked` or `expired`. A pending reply means that no terminal result has been delivered. Publish no protected method on the existing pathname-based JSON endpoint. For each claim, a separate receipt query through the authenticated route returns the existing result or unknown. It cannot create a job. Queue pressure, invalid authorization, changed action and service unavailability terminate the claim. No outcome permits an ordinary pathname retry.

Use this operation to assemble the normal service-owned transfer payload from the prepared source set, the separately authorized destination and the frozen action. The same protected entry point feeds the existing window or external admission path. Enqueuing a UI outbox item or sending an IPC message is only a handoff. The proposed contract starts with copy and move. Trash and other consumers need an explicitly reviewed operation and authorization contract before redeeming a protected drop.

## Admission and revocation ordering

Use one commit decision observable by both the compositor and the service. Source or receiver destruction, cancellation, expiry and admission compete for that decision. A validation followed by an independent enqueue across an IPC boundary leaves an interval in which revocation can be lost. A reserve/reply/submit sequence has the same problem unless it defines one shared decision point.

The service admission sequence would be:

1. Resolve and validate the prepared source reference and receiver authorization. Construct the owned command and allocate any receipt storage needed before the decision. Until the decision, the command cannot enter the execution queue. The protected service handoff and any FS preparation are asynchronous.
2. Under the existing service admission lock, validate the job origin and service epoch and reserve the live job, queue and applicable outcome capacity. Assign a job ID. Use the same capacity constraints as ordinary admission.
3. Attempt the one-way claim transition `redeeming → admitted`. This is the admission point. It must check the claim generation and deadline and compete atomically with revocation. If revocation or expiry wins, undo the reservation and release the unqueued command. The job table already provides `cancelReservation`.
4. After a successful transition, perform only infallible in-process operations through queue insertion and publication of the reserved receipt. The coordinator takes the normal planning path. The admitted job owns its source and destination evidence even if a later planning or filesystem check fails, an offer is destroyed, or the originating endpoint disconnects.

A candidate for review is a generation-scoped atomic decision record on a dedicated compositor and service control channel. Only those two trusted processes would have write access. It must support lifetime-safe slot reuse and publication of the job receipt. Its layout, cross-process atomic support and provisioning require validation. An alternative transport must demonstrate the same ordering, including when both processes have runnable work before either sees an IPC notification. Until this contract is demonstrated, a registry-only implementation cannot authorize a protected job.

An orderly shutdown must retire pending claims and serialize against admission. Unexpected service exit invalidates that epoch; an unknown receipt after an outage never allows re-admission, even in a new service process. The receipt is bounded session state, not a durable job journal. Unexpected compositor exit must invalidate its pending grants under the eventual control-channel design. A protocol receipt never substitutes for FS crash recovery.

## Review and acceptance

- An attempted claim using a sibling offer, a different surface or a stale generation never reaches service admission. The receiver may read a receipt only for its own claim.
- A revoke before the commit decision produces zero enqueues and leaves no admission reservation. A revoke after the decision leaves exactly one job with its owned evidence.
- A full queue, unavailable outcome slot or allocation failure before the decision leaves zero enqueues. Any later planner failure is reported on the admitted job.
- Duplicate redemption, lost response and expired receipt never enqueue a second job. A supported receipt query can recover the original job ID after a lost response within the retention window.
- Destination rejection cannot alter the source set. Filtering retains path/evidence order and alignment. No test should infer filesystem integrity from job admission alone.

LS review should confirm the evidence ownership boundary and job origin mapping. FS review should confirm the destination preparation and worker ownership boundary. MOD should coordinate the control-channel and commit-decision design. QA can use the ordering cases without waiting for unrelated LS authorization increments.
