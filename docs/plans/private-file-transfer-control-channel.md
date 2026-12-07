# Protected transfer control channel decision

Review draft for MOD-0010 and LS-0021. This compares transport choices for the [protected Files admission proposal](private-file-transfer-service-admission.md). The earlier service-local commit transition describes the shared atomic candidate. The preferred candidate below places the commit decision on the compositor event loop and gives the Files service a pre-reserved admission. Both require review before protected transfers can be enabled.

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

The compositor chooses a fresh, nonzero 128-bit epoch for each pair and sends `hello`. The service enforces the expected version and unused channel state before echoing the epoch in `hello_ack`. Both sides reject additional bootstrap records once established. Never reopen the old endpoint, attach a new service to its epoch, or replay queued application records after a restart. Use the connection only after bootstrap completes and an origin and evidence interface has been provisioned. If an ordinary Files instance already owns the display service, protected transfer stays unavailable until an approved service-lifecycle path exists. A bootstrap timeout closes the pair. Keep Files admission and protected external export disabled during design and native probe work.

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
| 8 `retirement_requested` | Files → compositor | 0 | Origin generation | Origin lease, 0, 0 |
| 9 `retire_origin` | Compositor → Files | 0 | Origin generation | Origin lease, 0, 0 |
| 10 `origin_retired` | Files → compositor | 0 | Origin generation | Origin lease, 0, 0 |
| 11 `query_receipt`, 12 `release_receipt` | Compositor → Files | Claim | Reservation generation | Reservation slot, 0, 0 |
| 13 `receipt` | Files → compositor | Claim | Reservation generation | Reservation slot, status, job ID if admitted or zero otherwise |

The proposed refusal reasons are `1 invalid_authority`, `2 capacity`, and `3 unavailable`. Receipt statuses are `1 admitted`, `2 aborted`, and `3 unknown`. Receipt `admitted` describes queue publication. A commit message or successful socket write carries no receipt. Before `ready` the compositor can record local cancellation and then send an exact `abort` on `ready`. Closing the connection resolves a missing or stalled reply by draining the valid prefix and retiring unresolved reservations at the peer.

Start with one pair and one in-flight protected decision, matching the current compositor guard. Retain at most the configured receipt budget, which must fit a separate bounded service reservation. Admit no more ready records than the minimum of job, origin, evidence, queue and receipt capacity. Per dispatch use a fixed record budget with another event-loop turn scheduled if a pending read remains. A limit of 16 records per dispatch is proposed for review. Provisional limits do not replace measured service budgets. There is no heap-backed commit queue. Reserve bounded control reply storage before ready and close the epoch on watchdog expiry or unrecoverable control backpressure. Never block either UI thread or hold a service lock across socket I/O.

### Commit, failure and receipt recovery

Preflight one commit in the compositor dispatch. Validate the live protected binding, current epoch and exact ready reservation, and reserve local outcome space before sampling monotonic eligibility. Build bytes in preallocated storage. Submit one nonblocking send with broken-pipe signal suppression. A complete return consumes the grant with an infallible local transition before any further callback. A verified would-block result admits no bytes for this attempt. Try one ordered abort or close the epoch. A short return or uncertainty poisons the epoch and leaves an unknown outcome. Do not send the same commit again, even across a new connection. A platform-specific error is a known non-commit only when the backend proves no packet was sent. [Linux send(2)](https://man7.org/linux/man-pages/man2/send.2.html)

Read one packet with truncation and ancillary detection. The proposed v1 profile accepts no ancillary data. Verify that the platform discards any attached descriptors when receiving without a control buffer and signals truncation. If that property is unavailable, a separately reviewed receive path must collect and close unexpected descriptors before failing the epoch. Reject short, oversized, ancillary-bearing and empty records. A zero-length receive may also indicate orderly shutdown. In both cases stop after the valid prefix and discard the suffix. Treat hangup as a reason to drain, subject to the dispatch budget, until the readable prefix is exhausted. An explicit malformed packet stops the prefix immediately. Any earlier accepted commit still publishes into its reserved slot while the service is alive. Duplicate complete decision records cannot create another job. Any contradictory or stale identity has no authority. [Linux recvmsg(2)](https://man7.org/linux/man-pages/man2/recvmsg.2.html)

With either process dead, retire or invalidate the epoch. A live service consumes a valid queued commit before orderly retirement. A service that dies before publication has no recoverable in-memory command. If it dies after publication, execution effects require the FS recovery contract. A query only reads a retained receipt under the original epoch and exact authorized receiver binding. A closed endpoint, lost receipt beyond retention, or unknown result never permits retry or restaging of the claim. Job-owned evidence survives receipt expiration.

### Origin and evidence decisions still required

An origin is keyed by the exact compositor receiver surface, data device, offer and endpoint generation plus the service window handle generation. UI close may stop notification delivery immediately and initiate `retirement_requested`. It cannot independently invalidate a ready reservation or recycle the handle. The compositor inserts `retire_origin` in the same outgoing record order as commit. The service acknowledges `origin_retired` only after resolving all ready reservations for that generation and releasing its pin. A prior commit leaves job-owned evidence intact. LS must identify where the existing window and service lifecycle can enforce that ordering, including what happens when the request or acknowledgment cannot be delivered.

The service reserves the source and destination custody it needs before ready. An ordered abort or uncommitted epoch retirement releases the leases it still owns. Publication moves them once to the job, including the obligation to release or recover mutable resources later. FS must specify descriptor borrowing, release acknowledgment and any recovery ownership that outlives the channel. Transport carries correlation only and never confers filesystem authority. [Admission interface proposal](private-file-transfer-service-admission.md)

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
| Ready → aborted or retired | Release the unpublished reservation once. UI closure suppresses delivery and new prepares. An ordered origin retirement or epoch shutdown resolves outstanding ready reservations before their routes can be reused. |
| Published → receipt or job retired | The exact original binding can read its retained receipt. Receipt retirement cannot affect the job or its evidence. An expired or unavailable receipt yields unknown and cannot revive the claim. |

A rejected preparation consumes its request sequence once the service has accepted the current-epoch envelope, including a capacity rejection. A staged evidence record that never became ready can retire separately. Reclaiming either kind of record leaves its sequence fenced for the epoch.

The [Debug tests](../../tests/file_transfer_admission_tests.zig) run with `zig test -ODebug tests/file_transfer_admission_tests.zig`. They inject complete records, backpressure, malformed records, ambiguous sends and process death with deterministic ordering. The fixture does not exercise socket behavior, cross-process locking, recovery durability or actual evidence ownership. LS still needs to identify the logical origin retirement events. FS-0042 and FS-0043 supply the custody ordering that the real service handoff must preserve.

The [native probe](../../tests/file_transfer_transport_probe.c) and [composed tests](../../tests/file_transfer_transport_tests.zig) separately check packet framing, actual would-block behavior, EOF ordering, ancillary discard and peer exit. The decoder feeds validated commit and abort records to the synthetic admission model. Linux passed this batch. FreeBSD, managed launcher provisioning, and actual service receipt and evidence custody remain unverified.

```sh
zig test -ODebug -lc tests/file_transfer_transport_tests.zig \
  -cflags -std=c11 -Wall -Wextra -Werror -DREDIWM_TRANSPORT_COMPOSED_TEST -- \
  tests/file_transfer_transport_probe.c
```

## Shared atomic decision record

This candidate keeps the admission decision with the service. The compositor publishes revocation in the same generation-scoped record. After reserving resources under the service lock, the service would compare-and-exchange the exact pending generation to committed. A losing side retires its unused resources. Before a successful decision, a service failure or compositor revocation schedules no work. After decision, queue insertion and receipt publication remain in-process steps.

A service process can die after a successful compare-and-exchange and before queue insertion. In that case the shared word may show the winning decision, but the queue was never published and the epoch has failed. A committed word cannot serve as a receipt or restore work. If the service dies after enqueue, only FS recovery can settle execution effects. Both cases forbid replay on an unknown outcome. Compositor death likewise needs an explicit channel-death rule. A process cannot be assumed to publish a final revocation after it dies.

This candidate needs a verified interprocess atomic ABI on each supported OS/architecture, including lock freedom, alignment, endianness and release/acquire publication. It also needs a versioned bounded mapping, explicit writable-descriptor ownership, a generation and reclamation protocol that excludes ABA and use after unmap, and a tested method for ordering peer death and deadline checks against the decision. A shared writable mapping increases the state both endpoints can alter. Favor proving the serialized design first because it preserves single-process ownership and avoids relying on unqualified cross-process atomics. Preserve the atomic candidate if ordered origin retirement or record delivery cannot meet the contract.

## Review gates

MOD should review the decision point, ordered retirement and deadline definition. LS should confirm the pinned route and original destination operand/resolution policy. FS should confirm preparation has no unauthorized access or effects and review the boundary with crash recovery. QA should independently test close before and after complete commit send, peer death before and after publication, full socket and service queues, expiry while ready, simultaneous cancellation and commit, exact offer/surface mismatch, stale generations and lost receipts. A job admission count and final filesystem snapshot do not establish execution history. This document is source-level design work.
