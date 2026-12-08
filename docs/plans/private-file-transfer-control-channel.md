# Protected transfer control channel decision

Review draft for MOD-0029 and LS-0021. The [protected Files admission proposal](private-file-transfer-service-admission.md) uses the serialized compositor decision and service reservation described here. Production integration requires review. The earlier shared atomic decision model is superseded.

## Capability and data ownership

Provision a dedicated bidirectional control channel through an inherited descriptor or an explicitly provisioned descriptor transfer. A compositor-managed Files process and the repository's [private recording connection](../../src/capture/recording.zig) provide patterns to review for creation and teardown. The ordinary Files socket, Wayland client identity fields and MIME types confer no control-channel capability. A public Files instance that already owns the per-display service must either complete approved provisioning or leave protected transfer unavailable. Prevent descriptor inheritance into unrelated subprocesses. Embedded Desktop enters through the trusted compositor endpoint and uses the same Files admission path.

Use distinct request types for a protected-required transfer and an ordinary path transfer. Missing, stale or unsupported original evidence for a protected-required selection is a terminal result. If LS policy permits filtering, retain the original ordered path/evidence pairs and allow removal only. Receiver input cannot supply replacement sources. Destination authorization retains the receiver's original selected operand, its resolution policy and required evidence. Canonical spelling cannot refresh the authorization. Protected FS access and effects require the agreed FS authority even during preparation. Allocate, validate structurally and reserve before the decision. Queue publication must hand the owned payload to the existing planner and workers.

## Preferred candidate for review

1. After confirming accepted drop and an exact bound surface/device/offer or embedded target, the compositor sends a bounded prepare request. The service constructs the owned job payload using the original source set and independent destination authorization. Under the service admission lock it reserves queue space and the existing job and outcome capacity, allocates a bounded receipt, and assigns a job ID. It returns `ready` with an opaque reservation identity, keeping the unpublished command and all reservations. The lock is released before any channel I/O.
2. Once ready, the compositor rechecks the exact binding, generation, channel epoch, cancellation state and deadline in a single event-loop dispatch. It serializes grant revocation and a one-shot commit decision. Commitment linearizes on the kernel accepting the complete commit record on the provisioned channel. A temporary send failure cannot commit it. No application-side buffered commit is allowed after the event-loop decision. For the first version, terminally reject on backpressure and retire the reservation through an ordered abort or channel shutdown. Any unexpected short or ambiguous send poisons the epoch and forbids replay.
3. The service reads one complete commit for that reservation. Under the service admission lock it converts the reserved queue capacity to one queued job and publishes the preallocated receipt. No payload cloning, fallible allocation, queue competition or further authorization choice intervenes. The coordinator runs planning, execution and recovery through the existing APIs. The receipt is observable only after queue publication. A planner failure appears as an execution outcome for that admitted job.
4. Before commitment, a compositor revoke or expiry wins and the reservation is retired. After commitment, offer, surface or endpoint teardown can end reply delivery while the admitted job retains both sets of evidence. A receiver can query the receipt only through its bound capability. A lost reply, unknown receipt or dead epoch never opens a second commit.

This requires a per-reservation queue slot alongside the existing live and outcome reservations in [Files service admission](../../src/files/io_service.zig) and [its job table](../../src/files/io_job_table.zig). The service validates the actual window handle or provisioned Desktop consumer and its generation against the compositor's receiver mapping before returning ready. Pin that exact route while the decision is pending. Any service-side route retirement that should invalidate the pending job must be ordered through the same decision authority. In particular, a window slot cannot become available to a different job origin while a ready reservation can still commit against it. LS review must confirm where current window lifecycle can provide that guarantee. If it cannot, serialized compositor decisions do not satisfy the origin-liveness requirement and this candidate cannot be used as written.

Use a service epoch and a compositor/channel epoch plus a fresh generation for each grant and reservation. Reuse storage only after detaching resources and retiring outstanding control records. Counters must not wrap within an active epoch. A stale message must never identify the new occupant of a reused slot. Bound provisional, ready and committed receipt storage, in-flight records and per-dispatch work separately. Exhaustion rejects. Release a ready reservation on a valid abort, on EOF without a prior valid commit, or after an expiry ordered by the decision authority. The service cannot reclaim a ready reservation just because its local timer fired while a valid commit could be queued. For a stalled or unresponsive peer use bounded teardown of the control channel and a terminal epoch outcome.

The compositor uses its monotonic clock and checks expiry immediately before the nonblocking send in the same event-loop dispatch that checks revocation. At or past the deadline on that sample, expiry wins. This defines an eligibility cutoff at the sampled time. It does not establish that kernel acceptance occurred strictly before the wall-clock deadline if the compositor was descheduled between the sample and syscall. MOD and QA should review that definition before selecting numeric lifetimes. The service does not reinterpret the compositor deadline after observing a valid commit. Its independent timeout is a liveness watchdog, with channel-teardown semantics that must be qualified.

Reserve all fallible resources and validate the local registry transition before that send. A complete accepted send consumes the grant through an infallible state update in the same dispatch, with no second clock check or callback that can revoke the prechecked grant. The current time-checking registry commit helper exercises the local state model. Protected wire admission remains disabled pending the transport transaction.

A connected Unix `SOCK_SEQPACKET` socket is a candidate. RediWM already uses a [private session socketpair](../../src/session/supervisor.zig). Verify that a bounded nonblocking commit record is atomic on each supported backend and that complete queued records are observable before hangup is treated as terminal. Handle truncation, malformed frames, backpressure and duplicate packets with no second admission. The platform documentation describes record boundaries, with different end-of-record details on Linux and FreeBSD. Neither the existing session usage nor the manuals qualify this transaction. [Linux socket documentation](https://www.man7.org/linux/man-pages/man2/socket.2.html) · [FreeBSD socket documentation](https://man.freebsd.org/cgi/man.cgi?query=socket&sektion=2&manpath=FreeBSD+14.4-STABLE)

## Process death and receipt visibility

| Point of death | Required outcome |
| --- | --- |
| Compositor exits before the complete commit record is accepted | No commit record can reach the service. EOF retires the pending reservation and its evidence without queue publication. |
| Compositor exits after the record is accepted and the service is alive | The service processes complete records before retiring the epoch and publishes that reserved job once. Delivery of the receipt to the compositor may fail. |
| Service exits before queue publication, including just after kernel acceptance of a commit | The service epoch ends with an unknown outcome to the receiver. No replacement service rebuilds the job from that claim. The unpublished command cannot have run. |
| Service exits after publication, including before sending a receipt | The receiver may have an unknown outcome. Any effects follow FS recovery policy. The private protocol cannot infer their extent and cannot permit a second admission. |

Service and compositor phases own no shared lock. The service synchronizes its reservations, queue and receipt under its existing lock by bounded operations. The compositor checks Wayland object state and sends a fixed-size, nonblocking record. UI threads submit work and observe asynchronous outcomes. Shutdown must not discard a complete commit due to readiness arriving with hangup.

A malformed or truncated record ends processing after the ordered prefix of complete, validated records. A previously committed reservation remains committed. The affected record and any suffix grant no work. Retire unresolved claims with the epoch and report unknown when a published receipt cannot be recovered. Peer death and pressure never authorize replay.

## Concrete v1 candidate for MOD-0028 review

### Provisioning and bootstrap

Use one unnamed, connected Unix `SOCK_SEQPACKET` socketpair between the compositor and the managed Files service. The compositor creates both descriptors with close-on-exec and nonblocking mode before publishing either. Its managed launcher passes exactly one peer to the designated service binary, closes its own copy of that peer, and keeps the other descriptor out of all child launches. The service adopts the inherited descriptor rather than connecting through a pathname. Neither this channel nor its bootstrap can be issued through the normal Files socket, a Wayland request, a PID or app ID claim, or the launch environment of an arbitrary application. Descriptor possession on this privately provisioned route authenticates the peer. Bootstrap messages identify the connection lifetime and protocol version. They do not grant authority to a connection that was never provisioned.

The compositor initializes a nonzero 96-bit incarnation nonce from the OS CSPRNG once per process startup, away from either UI event loop. A 32-bit counter starts at one and advances for every new pair, including failed spawns. Encode the nonce followed by the big-endian counter as the 128-bit epoch. Counter exhaustion disables provisioning for that incarnation. Unavailable entropy disables provisioning. No child inherits the authority to issue epochs, and a restarted compositor obtains a new nonce. This gives strict non-reuse within each incarnation. Across restarts the nonce supplies probabilistic uniqueness, while descriptor confinement independently prevents an old pair or buffered record from reaching the new connection. [Linux getentropy(3)](https://man7.org/linux/man-pages/man3/getentropy.3.html)

The compositor sends `hello` on the new pair. The service checks the expected version and unused channel state before echoing the epoch in `hello_ack`. Both sides reject additional bootstrap records once established. Use the connection only after bootstrap completes and an origin and evidence interface has been provisioned. If an ordinary Files instance already owns the display service, protected transfer stays unavailable until an approved service-lifecycle path exists. A bootstrap timeout closes the pair.

The parent never clears close-on-exec on a shared descriptor. The launcher declares a reserved child descriptor slot and uses a spawn file action to duplicate only the peer into that slot. If the peer already occupies the slot, first duplicate it to a different close-on-exec descriptor so the child action performs a real duplication. Close the old peer copy and the compositor end in the child where they are distinct from the target. Other launcher descriptors must be close-on-exec or closed by file actions. Run spawn off the compositor and UI event loops. The parent closes its peer copy immediately when spawn returns, including on failure. Successful spawn alone does not publish a usable capability. The service adopts the designated descriptor, verifies the connected socket type and nonblocking settings, then restores close-on-exec before starting other workers or children. The handle is unavailable through a public launch argument or a client-provided descriptor index. [Linux posix_spawn(3)](https://man7.org/linux/man-pages/man3/posix_spawn.3.html)

The provisioned connection authenticates the compositor and service as control peers. Origin lifetime, original source evidence, destination authorization and permission to access or mutate the filesystem require their own validations.

### Framing and limits

Use one 64-byte packet per record. Encode fields explicitly in byte order. The wire format has no native struct layout, paths, evidence payloads, credentials or descriptor attachments. The Linux manual documents ordered packet boundaries for Unix sequenced sockets. FreeBSD manual support is a candidate for native verification, including record completion flags. A backend without the verified message and close semantics cannot enable this transport. [Linux unix(7)](https://man7.org/linux/man-pages/man7/unix.7.html) · [FreeBSD unix(4)](https://man.freebsd.org/cgi/man.cgi?manpath=FreeBSD+14.4-STABLE&query=unix&sektion=4)

| Offset | Size | Field |
| --- | ---: | --- |
| 0 | 4 | ASCII magic `RFT1` |
| 4 | 2 | Protocol version, big-endian unsigned integer, currently 1 |
| 6 | 1 | Opcode |
| 7 | 1 | Flags, zero in v1 |
| 8 | 16 | Opaque channel epoch |
| 24 | 8 | Strictly increasing nonzero claim sequence, or zero for channel and origin messages |
| 32 | 8 | Generation, interpreted per opcode |
| 40, 48, 56 | 8 each | Three arguments, big-endian unsigned integers |

The receiver validates size, flags, version, direction, unused arguments and the epoch before dispatch. A claim sequence identifies one attempt and never wraps or rolls back after capacity refusal. An origin reference identifies a pre-registered lease with its own generation and validated receiving surface, device and offer. It cannot name a caller-selected window. Source and destination references resolve to independent service-owned records bound to the claim. A reservation is addressed by epoch, claim sequence, slot and generation. A reused slot must have a new generation. Exhausted counters retire the epoch or slot rather than wrapping.

| Opcode | Direction | Claim sequence | Generation | Arguments in wire order |
| --- | --- | --- | --- | --- |
| 1 `hello`, 2 `hello_ack` | Compositor → Files, Files → compositor respectively | 0 | 0 | All zero |
| 3 `prepare` | Compositor → Files | New claim | 0 | Origin lease, original source evidence lease, original destination authorization |
| 4 `ready` | Files → compositor | Claim | Reservation generation | Reservation slot, 0, 0 |
| 5 `refused` | Files → compositor | Claim | 0 | Reason, 0, 0 |
| 6 `commit`, 7 `abort` | Compositor → Files | Claim | Reservation generation | Reservation slot, 0, 0 |
| 8 `retirement_requested` | Files → compositor | 0 | Origin generation | One-based protected origin slot, WindowId, 0 |
| 9 `retire_origin` | Compositor → Files | 0 | Origin generation | One-based protected origin slot, WindowId, 0 |
| 10 `origin_retired` | Files → compositor | 0 | Origin generation | One-based protected origin slot, WindowId, 0 |
| 11 `query_receipt`, 12 `release_receipt` | Compositor → Files | Claim | Reservation generation | Reservation slot, 0, 0 |
| 13 `receipt` | Files → compositor | Claim | Reservation generation | Reservation slot, status, job ID if admitted or zero otherwise |
| 14 `associate_begin` | Files → compositor | 0 | Association serial | WindowId, compositor-issued receiver registration reference, 0 |
| 15 `associate_return` | Files → compositor | 0 | Association serial | Challenge high half, challenge low half, WindowId |
| 16 `associate_accept` | Compositor → Files | 0 | Association serial | WindowId, 0, 0 |

The proposed refusal reasons are `1 invalid_authority`, `2 capacity`, and `3 unavailable`. Receipt statuses are `1 admitted`, `2 aborted`, and `3 unknown`. Receipt `admitted` describes queue publication. A commit message or successful socket write carries no receipt. Before `ready` the compositor can record local cancellation and then send an exact `abort` on `ready`. Closing the connection resolves a missing or stalled reply by draining the valid prefix and retiring unresolved reservations at the peer.

The proposed retirement records take a wire slot in 1–16, an origin generation greater than zero, and the exact positive 62-bit Files `WindowId`. The channel header supplies the epoch. The acknowledgment must match all four values and a pending ordered retirement. A duplicate acknowledgment can never free a slot that has since been reassigned.

### Independent limits and retirement

Start with one pair for the current compositor guard. The following are provisional v1 ceilings per live epoch, with actual service capacity allowed to be lower. Charge all required budgets before sending `ready`. A full or unconfigured budget rejects preparation and releases unused reservations.

| Resource | Proposed ceiling | Charge and release |
| --- | ---: | --- |
| Staged evidence | 1 source lease and 1 destination lease | Charge original evidence records against separate FS byte, descriptor and borrowed-anchor limits. A staged record has its own absolute deadline, bounded by the originating authority lifetime when known. A matching prepare must atomically move the live lease to ready before that deadline. Expiry releases only a still-staged lease. |
| Ready reservations | 1 | Reserve queue position, job ID, origin pin, evidence custody, bounded reply space and a receipt slot before ready. Publication transfers job ownership. Ordered abort or uncommitted epoch teardown releases the hold. |
| Receipts | 16 including ready holds | Charge admitted and aborted results independently of the job queue. The ready hold converts to a terminal receipt after publication or ordered abort. Release on explicit receipt retirement, 30 seconds after the terminal result, or epoch teardown, whichever comes first. Refusal before ready creates no receipt. Queries never extend retention or return a used claim sequence. |
| Origin leases | 16 | Charge each window handle generation and its exact compositor binding. UI closure suppresses new prepares and delivery. A ready pin resolves through ordered commit, abort or epoch teardown before slot reuse. |

Service evidence budgets and ownership ledgers govern real payloads and descriptors. A receipt retains correlation and outcome only. An acknowledgment may retire delivery or authorize reuse of the route after all pins return. It cannot release job-owned descriptors, outstanding borrows or FS recovery obligations. The initial no-ancillary profile requires source and destination evidence already held by the service, per FS-0042/0043/0046.

### Readiness, pressure and watchdog

Use a level-triggered read watch. On readability, hangup or error, read at most 16 packets nonblocking. Keep the watch armed after a full turn so the next event-loop dispatch can drain the remaining prefix. A normal would-block leaves the same watch armed. With simultaneous readability and hangup, service complete valid packets first. EOF retires unresolved state only after the prefix. A malformed or truncated packet removes the watch immediately after the valid prefix. A permanent event error after the readable prefix closes the epoch. Do not rearm via an idle callback that can recursively run another drain in the same turn. Bind each callback to its epoch and detach its sources before freeing or reusing its state.

Reserve reply storage before ready. Commit has no application-side buffer and performs exactly one nonblocking send. On known would-block try one ordered abort. If that cannot fit, stop new sends and close the epoch. For ambiguous sends, suppress further decisions and preserve the unknown outcome unless a valid, exactly bound receipt is still recoverable. An orderly local shutdown may half-close writes and drain peer responses only on a qualified backend with bounded close behavior. Otherwise close the pair and invalidate the epoch. The peer must still account for the valid prefix already queued.

Use absolute monotonic deadlines. The provisional ceilings remain 5 seconds for bootstrap, 2 seconds for an unresolved control decision or origin retirement, and 500 milliseconds for a closing drain. A ready grant keeps its original eligibility deadline. Bind each timer to the epoch, timer generation and, for a per-lease timer, the exact lease generation. Disarm before reuse and ignore a stale callback even when its deadline has passed. Requests and duplicates cannot extend the deadlines.

The soft watchdog starts teardown. The compositor fences new decisions and closes its send side using the qualified shutdown path. The service stops taking new preparations and retains ready reservations while draining decision records. If its own soft watchdog fires before producer EOF, it keeps the read watch active for the bounded drain. Soft expiry has the same effect whether the timer or readable callback runs first. A complete valid commit read during the grace period publishes exactly once, including when hangup is also pending. Eligibility comes from the compositor's final sample. The service does not use the time of dequeue as a new eligibility check.

Set the hard cutoff from the original closing trigger and the closing-drain budget, without extending it for late timer dispatch. Sample that cutoff before starting further drain work or taking another record. A record already dequeued and validated before the cutoff completes its infallible transition, even if the clock later passes the cutoff. EOF after the valid prefix retires the epoch in order. At the hard cutoff or a fatal error that prevents further reads, detach the watch, discard unread records and invalidate the epoch. Release each unpublished staged or ready lease once, including queue, origin and reply reservations, and retain all published job custody. Unread decisions whose outcome cannot be established are unknown to the receiver, including a complete send that the service never reached. Never manufacture an aborted receipt from failed teardown. Do not hold a service lock across channel I/O.

Loss of a reply permits a bounded receipt query on the same live epoch and exact binding, while the original delivery route is open. Use the 2-second control watchdog, capped by remaining retention. UI close immediately blocks new queries and suppresses queued replies. Ordered origin retirement or generation reuse cannot make an old receipt visible again. Its bounded storage may retire separately through explicit release, expiry or epoch teardown. Neither receipt expiry nor staged lease expiry returns the old identity to the allocation pool. A missing response is unknown. Never resubmit or restage the claim. After either process dies, a receipt cannot establish the extent of any execution effects. That uncertainty follows the FS recovery contract.

### Commit, failure and receipt recovery

Preflight one commit in the compositor dispatch. Validate the live protected binding, current epoch and exact ready reservation, and reserve local outcome space before sampling monotonic eligibility. Build bytes in preallocated storage. Submit one nonblocking send with broken-pipe signal suppression. A complete return consumes the grant with an infallible local transition before any further callback. A verified would-block result admits no bytes for this attempt. Try one ordered abort or close the epoch. A short return or uncertainty poisons the epoch and leaves an unknown outcome. Do not send the same commit again, even across a new connection. A platform-specific error is a known non-commit only when the backend proves no packet was sent. [Linux send(2)](https://man7.org/linux/man-pages/man2/send.2.html)

Read one packet with truncation and ancillary detection. The proposed v1 profile accepts no ancillary data. Verify that the platform discards any attached descriptors when receiving without a control buffer and signals truncation. If that property is unavailable, a separately reviewed receive path must collect and close unexpected descriptors before failing the epoch. Reject short, oversized, ancillary-bearing and empty records. A zero-length receive may also indicate orderly shutdown. In both cases stop after the valid prefix and discard the suffix. Treat hangup as a reason to drain, subject to the dispatch budget and hard cutoff. An explicit malformed packet stops the prefix immediately. Earlier commits in the validated prefix publish into their reserved slots. Duplicate complete decision records cannot create another job. Any contradictory or stale identity has no authority. [Linux recvmsg(2)](https://man7.org/linux/man-pages/man2/recvmsg.2.html)

With either process dead, retire or invalidate the epoch. A live service consumes a valid queued commit before orderly retirement. A service that dies before publication has no recoverable in-memory command. If it dies after publication, execution effects require the FS recovery contract. A query only reads a retained receipt under the original epoch and exact authorized receiver binding. A closed endpoint, lost receipt beyond retention, or unknown result never permits retry or restaging of the claim. Job-owned evidence survives receipt expiration.

### Files origin binding and retirement proposal

The Files ownership paths below were checked against master `d462f963d615a2fb3630d22d824914aa2b9525c0`. The inspected Files files match this feature branch. The proposed pin and control-channel hooks are absent from those paths.

| Current ownership path | Proposed integration boundary for LS review |
| --- | --- |
| [Client creation](../../src/files/client_lifecycle.zig) gets `Service.Handle` before creating its surface. Each Client gets its own core data device on the shared display. | Once both objects exist, associate the service-validated live `WindowId` with the managed endpoint generation and exact surface/device through the one-shot exchange below. |
| [Client DnD](../../src/files/client_dnd.zig) filters enter by surface and retains sibling offers so their destruction does not reject the drag. The current drop path receives URIs into a pipe. | At protected preparation derive the exact offer from the compositor's [accepted delivery](../../src/input/file_transfer_drag.zig). Freeze endpoint generation, surface, data device, offer, registered `WindowId`, origin lease slot/generation and epoch. The receiver uses the same surface and offer when staging its destination. A sibling offer or new surface/device generation cannot inherit that binding. |
| [Files main](../../src/files/main.zig) calls `Client.destroy` on a finished window. Destroy removes offer, device and surface before closing its I/O handle. [The service](../../src/files/io_service.zig) moves the handle to closing via CAS and recycles the physical slot when its ordinary queues drain. A new registration receives a fresh monotonic `WindowId`. | Mark protected delivery closed at entry to destroy, before touching Wayland objects. Send `retirement_requested` from process-owned state that can outlive the Client. Keep a separate protected origin lease keyed by the old `WindowId`. Ordinary slot reuse with a fresh `WindowId` remains safe while the protected lease is still charged. No protected state may retain a raw Client or WindowSlot pointer. |
| `Handle.trySendOwned` reaches `Service.enqueue`, which accepts only open windows and can fail for capacity. [Closed-window sweeping](../../src/files/io_coordinator_resources.zig) drops window borrows and disposes window-owned resources. The windowless main-loop exit can also run when the public endpoint stops serving. | Prepare on a live route and reserve queue, job/outcome space and custody while it is available. Dispatch accepted commit through process-owned reserved publication, independent of the ordinary Handle or window-owned staging ledger. Every windowless exit path, including the endpoint-stopped branch, must settle unresolved protected work through ordered retirement or bounded epoch teardown before destroying the service. |

`WindowId` is the native service handle incarnation. The protected slot generation fences reuse within a channel epoch. Both are checked, and the service scopes `WindowId` to the managed Files instance. The compositor is the protected slot allocator, and the service retains the last generation for every reused slot until the epoch ends. A reused numeric Wayland name is usable only through a fresh association to the new live resources.

#### Trusted association exchange

1. On the provisioned Wayland connection, the compositor can issue a nonzero, generation-scoped registration reference for an exact live receiver surface and data device. The owning Client passes this reference and its captured handle to the managed service internally. The service validates the live handle and sends both values in `associate_begin` on the inherited control pair. It assigns a nonzero increasing association serial distinct from claim sequences. The intent has a bounded slot and absolute expiry. Its serial stays fenced on rejection, expiry or completion. Trusted process-local code dispatches it only to the owning Client. The public Files singleton endpoint, an app identifier and core Wayland access grant no intent authority.
2. The owning Client presents the intent on its provisioned private Wayland endpoint. The compositor checks that the presenting private receiver is the one already named by the intent and that the managed service, generation, surface and device all still match. It issues a nonzero 128-bit unpredictable challenge only through that private receiver. Bind it to the channel epoch, service instance, WindowId, intent serial, endpoint generation, and those exact surface/device lifetimes. Take challenge randomness from a qualified OS CSPRNG away from event loops and refuse if entropy, a challenge slot, or reply capacity is unavailable. No challenge is public or logged.
3. The owning Client hands the challenge and its own captured live handle to its service internally. The service revalidates the association intent and sends `associate_return` across the inherited pair. The compositor compares the exact nonce and fields and checks the bound resources are still live. Consume the challenge in the same dispatch before sending `associate_accept`. Missing acceptance or ambiguous send fails the association and is bounded by epoch teardown when necessary. An expired, used or closed intent cannot be reopened or echoed into another connection. Close, endpoint loss and surface/device destruction invalidate any outstanding intent or association. Bound outstanding intents by the origin ceiling and the 2-second control watchdog.
4. A protected drop still needs the compositor's accepted offer for that exact endpoint, surface and device. Association or transport possession alone authorizes neither offer substitution nor filesystem access. A managed launch that discovers an ordinary singleton already operating must leave protection unavailable for that process. Ordinary launch forwarding carries no capability. Representation and lifecycle of a deliberate future managed restart require separate review.

UI close blocks new prepares, queries and reply delivery immediately. Until the compositor sees the close notice or Wayland object destruction, an already-valid decision may still commit. The compositor fences further decisions first, then sends `retire_origin` in the same outgoing stream as commit. The service resolves the valid prefix, releases unpublished reservations for that route, and sends `origin_retired` when no route-owned pin or origin-dependent borrow remains. Published jobs retain their independent custody. Consume the exact acknowledgment before reassigning the protected slot. A delayed acknowledgment matches only its original epoch and generation.

If notice, retirement or acknowledgment cannot be established by the watchdog, fence the epoch and drain its valid prefix subject to the hard cutoff. Reclaim protocol slots only after local epoch teardown has detached the old sources. A replacement pair uses a fresh epoch. A missing acknowledgment or expired receipt provides no admission outcome and never permits pathname fallback or another commit. No third acknowledgment is required for slot assignment. A new authenticated registration on the original compositor stream proves that its allocator consumed the prior retirement acknowledgment in that epoch.

### Evidence custody proposal for FS review

The process-owned custody registry has a service epoch and nonwrapping lease IDs. The channel epoch scopes correlation and replay independently. A channel reset does not retire a job's service-epoch leases or its outstanding borrow tickets. Each lease preserves its original, separately authorized source or destination role, descriptor, operand, incarnation, and resolution policy. No descriptors or authority travel over the protected channel.

Reserve the lease slot, descriptor and immutable evidence budgets, exact borrow-return capacity, deferred cleanup and recovery accounting before acquiring or taking ownership of evidence. Reserve queue/job space and a receipt before ready. Missing original evidence or exhausted budget refuses preparation. The window close sweep has no custody over the prepared payload. Publication transfers already-reserved custody without allocation or reopening. [Admission interface proposal](private-file-transfer-service-admission.md)

The worker returns an exact service-epoch lease and borrow ticket after its final access, including stale/discard completions. A duplicate, foreign or malformed ticket cannot release anything. Keep descriptor ownership and accounting until exact return, dependent cursor retirement, and the owning state transition permit cleanup. Logical cancellation ends new access admissions. Origin retirement resolves ready pins, and a delivery acknowledgment only ends receipt delivery. Each event has its own accounting rule. Verify with FS whether the existing [resource ledger](../../src/files/io_resource_ledger.zig) can represent pre-job leases and worker returns. Window-close sweeping cannot establish that a worker stopped.

| Decision | Custody and acknowledgment |
| --- | --- |
| Valid commit | In the reserved transition, move both leases and applicable release obligations to the job, enqueue without allocation or reopening, then publish the receipt. Close, transport teardown and receipt retirement can end delivery while job custody continues. |
| Ordered abort or uncommitted teardown | Prevent new borrows. Release queue and route reservations where safe, and retire only unpublished custody after borrow return. If cleanup is deferred, keep it accounted under its service release owner until the actual cleanup acknowledgment. |
| Unknown or partial effect | Preserve custody and accounting under the job or transfer it to the pre-reserved recovery owner. A stale completion still reports effect disposition and returns its ticket. Channel closure or process death cannot resolve effects, and restart-safe recovery needs separate qualification. Receipt retirement cannot waive recovery or authorize another attempt. |

LS should review the Client close hook, authenticated association handoff and coordinator liveness. FS should confirm the owning release state, worker borrow-return event and cleanup or recovery acknowledgment ordering. Neither integration is enabled by this proposal.

### Implementation sequence and activation gates

1. Review the field layout, platform envelope and ownership ordering with MOD, LS and FS. Keep the current production gate closed.
2. Exercise fixed records on an unnamed native socketpair using synthetic state. Independently probe bounded nonblocking pressure, complete records before EOF, truncation and ancillary rejection. Verify Linux and FreeBSD separately before offering this backend on either supported target.
3. Connect the codec to the bounded transaction model. Before touching Files, test clock sampling, queue and receipt ownership, origin retirement ordering, process death at both publication boundaries and lost-reply recovery.
4. After review, integrate the managed launcher and Files service reservation/retirement points with LS and FS. Preserve the disabled admission gate pending effect authority, independent QA and activation approval. Protected export remains disabled pending owner policy.

## Bounded transaction mock

The [mock implementation](../../tests/file_transfer_admission_mock.zig) models the serialized candidate using fixed arrays and synthetic evidence. It uses the epoch and monotonic claim sequence as the reservation key. A real transport must define its reservation encoding and authenticate the channel before relying on any received key.

| Transition | Model invariant |
| --- | --- |
| Prepare → ready | Reserve a queue slot, a terminal receipt slot and a job identifier before returning ready. Keep the original source evidence, independent destination authorization and exact origin binding with that reservation. |
| Ready → commit record accepted | Use one compositor eligibility sample. Acceptance consumes the local grant immediately. Backpressure attempts ordered abort and closes the channel if that cannot fit. An ambiguous send closes the channel with an unknown outcome. |
| Commit record → published | A matching ready entry transfers evidence to its reserved job. Mark the receipt admitted after queue publication. Duplicate decisions and stale epochs have no publication effects. |
| Soft watchdog → ordered drain | Timer and readable callbacks use the same deadline arbitration. A queued commit can still publish during the grace period. Stale watchdog tickets cannot cut off the current epoch. |
| Hard cutoff → failed epoch | Retire unpublished leases and leave the outcome of any unread decision unknown. Already published jobs keep their evidence. |
| Ready → aborted or retired | Release the unpublished reservation once. UI closure suppresses delivery and new prepares. An ordered origin retirement or epoch shutdown resolves outstanding ready reservations before their routes can be reused. |
| Published → receipt or job retired | The exact original binding can read its retained receipt. Receipt retirement cannot affect the job or its evidence. An expired or unavailable receipt yields unknown and cannot revive the claim. |

A rejected preparation consumes its request sequence once the service has accepted the current-epoch envelope, including a capacity rejection. A staged evidence record that never became ready can retire separately. Reclaiming either kind of record leaves its sequence fenced for the epoch.

The [Debug tests](../../tests/file_transfer_admission_tests.zig) run with `zig test -ODebug tests/file_transfer_admission_tests.zig`. They inject complete records, backpressure, malformed records, ambiguous sends and process death with deterministic ordering. The watchdog tests advance a synthetic clock across bounded turns. The receipt tests fill storage with both admitted and aborted outcomes after retiring job evidence. This fixture models ordering, without qualifying the native watchdog integration, FS recovery durability or actual evidence ownership. LS still needs to identify the logical origin retirement events. FS-0042 and FS-0043 supply the custody ordering that the real service handoff must preserve.

The [native probe](../../tests/file_transfer_transport_probe.c) checks packet framing, actual would-block behavior, EOF ordering, ancillary discard and peer exit. The [composed tests](../../tests/file_transfer_transport_tests.zig) use the same decoder on a real socket and Wayland event loop. Timer and read callbacks share the admission model's watchdog ticket and cutoff rules. The injected clock exercises exact logical boundaries. The monotonic cases use the platform clock and real timer scheduling with an accelerated soft interval and the proposed 500-millisecond grace. They exercise simultaneous timer, socket readiness and hangup, delayed soft service and delayed dispatch past hard cutoff, peer exit, and timer and descriptor retirement. Dispatch is capped at 16 packets.

The admission model checks the proposed single ready reservation and the independent 16-receipt and 16-origin limits. It exercises the origin budget with synthetic service handles and an ordered retirement before reuse. Some stress cases explicitly allow two ready leases to check cleanup across several outstanding claims.

The [origin contract tests](../../tests/file_transfer_origin_contract_tests.zig) exercise one-shot association using injected challenge bytes and trusted synthetic client identities. They also pass acknowledgment frames over an unnamed socketpair into the modeled origin table. They cover exact tuple checks, UI closure, ordered retirement, missing acknowledgments, generation reuse and epoch teardown. Production challenge issuance, real Files association and descriptor custody are outside this fixture.

The [native association fixture](../../src/input/file_transfer_roundtrip_tests.zig) uses real managed Wayland receiver registration and a test-only Wayland carrier for OS-generated challenge bytes. The service mock uses the inherited-pair model with a real unnamed socketpair and the same fixed record codec. It verifies that an unprovisioned client sees neither private interface even with a managed client present. The singleton decision is modeled. No installed protocol, launcher or Files service is changed. Run the native fixture with `zig build -Doptimize=Debug test-file-transfer`.

The [lifecycle probe](../../tests/file_transfer_transport_lifecycle.c) independently exercises epoch issuance and exec descriptor confinement, including failed spawn. Linux passed these isolated checks. FreeBSD, the production reactor and launcher, and actual service receipt and evidence custody remain unverified. [Wayland server event-loop API](https://wayland.freedesktop.org/docs/html/apc.html)

```sh
zig test -ODebug -lc -lwayland-server \
  -cflags -std=c11 -Wall -Wextra -Werror -DREDIWM_TRANSPORT_COMPOSED_TEST -- \
  tests/file_transfer_transport_probe.c --dep transfer_clock \
  -Mroot=tests/file_transfer_transport_tests.zig -Mtransfer_clock=src/platform/clock.zig

zig test -ODebug -lc tests/file_transfer_origin_contract_tests.zig \
  -cflags -std=c11 -Wall -Wextra -Werror -DREDIWM_TRANSPORT_COMPOSED_TEST -- \
  tests/file_transfer_transport_probe.c

cc -std=c11 -Wall -Wextra -Werror -O0 -g \
  tests/file_transfer_transport_lifecycle.c $(pkg-config --cflags --libs wayland-server) \
  -o /tmp/rediwm-file-transfer-transport-lifecycle
/tmp/rediwm-file-transfer-transport-lifecycle
```

## Superseded shared atomic decision model

MOD-0029 supersedes the earlier service-local shared atomic model with the compositor-serialized transport direction. The older model is historical and non-normative. If a backend cannot establish the required ordering, protected admission stays disabled on that backend.

## Review gates

MOD should review the decision point, ordered retirement and deadline definition. LS should confirm the pinned route and original destination operand/resolution policy. FS should confirm preparation has no unauthorized access or effects and review the boundary with crash recovery. QA should independently test close before and after complete commit send, peer death before and after publication, full socket and service queues, expiry while ready, simultaneous cancellation and commit, exact offer/surface mismatch, stale generations and lost receipts. A job admission count and final filesystem snapshot do not establish execution history. This document is source-level design work.
