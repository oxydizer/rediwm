# Private Wayland file transfer authority

Status: owner-approved design direction, draft contract; implementation and qualification pending.
Provisional interface family: rediwm_file_transfer_v1.

## 1. Purpose

Preserve the original selected filesystem object across Files and Desktop drag-and-drop, including separate Files windows. Standard wl_data_device, wl_data_source and wl_data_offer remain responsible for drag transport and action negotiation. The existing native MIME marker is not authentication.

The protocol authenticates a transfer session and binds immutable evidence to it. It does not make pathname operations atomic, authenticate filesystem objects by itself, or replace the shared filesystem safety layer.

## 2. Trust and threat model

Treat ordinary Wayland clients and MIME payloads as untrusted. UID, PID, app_id and possession of a MIME string do not establish privileged Files or Desktop authority. Require a compositor-established trusted endpoint capability with explicit provisioning and revocation; inspect existing embedded/client registration before choosing its implementation. Same-UID hostile filesystem writers remain in scope for FS. Compromise of a trusted endpoint or compositor is outside the proposed session-authentication guarantee and must be documented.

Bind to actual compositor-owned source, seat, drag generation, destination offer and receiver, not client-asserted identifiers. A serial alone is insufficient. Never accept an arbitrary client assertion of original object identity as authenticated evidence.

## 3. Evidence and ownership

At drag initiation capture an ordered immutable set of source paths and original SearchIncarnation values, with explicit evidence availability and scope. No refresh to replacement identities. Use service-owned bounded records; clients receive opaque session references, not bearer authority that can be redeemed by any client. Preserve path-to-evidence alignment through filtering; reject mismatched paths, duplicates with conflicting evidence, unsupported identity or missing protected evidence. Destination authorization is separate and must be retained independently.

The compositor binds the session; Files service owns evidence and transfer admission; FS owns safe acquisition, namespace mutation, cleanup and recovery. Desktop must consume the same authority contract rather than invent a second transfer engine.

## 4. Proposed lifecycle

Logical operations (not final XML or wire signatures):

1. Trusted source prepares immutable evidence and associates it with its actual wl_data_source.
2. Compositor validates association at start_drag and creates a seat-scoped session.
3. Compositor associates the actual destination offer and eligible receiver with that session; leaving or replacing the offer revokes that receiver binding.
4. At accepted drop, freeze the actual receiver and negotiated action. Do not authorize move from a copy-only offer.
5. Receiver requests redemption for the actual offer. Service atomically admits the job and consumes the session authority once. Failed admission has an explicit terminal outcome; no implicit retry with weaker authority.
6. Cancel, source/receiver destruction, seat removal, timeout, compositor/service shutdown or failed negotiation revoke unconsumed authority. After admission, the job owns its evidence and recovery obligations independently of Wayland object lifetime.

State model: prepared -> dragging -> dropped -> admitted; terminal rejected/revoked/expired states. Duplicate or out-of-order requests must not admit a second job. Define precise ordering for drop, action negotiation, finish and asynchronous job admission after inspecting actual compositor implementation. Wayland finish is not proof of filesystem completion.

## 5. Compatibility and policy

Ordinary external URI-list transfers retain their existing path-based contract. Protected transfers between trusted RediWM endpoints must not silently downgrade if the private protocol is unavailable, evidence is invalid, or redemption fails. A native MIME marker alone never grants authority. An external application cannot be assumed to enforce original-object authorization. Owner decision required for protected export to external targets (copy, move, staging or rejection); do not silently change existing export behavior or claim protection there.

No change to standard clipboard semantics in this increment. Reuse only after separate lifecycle and replay review.

## 6. Resource and failure requirements

Bound active sessions per endpoint/seat and globally, source count, total path/evidence bytes, pending redemption and lifetime. Reserve admission and recovery resources before effects. Numeric limits require measurement and existing service budget review. Allocation failure, malformed input, stale evidence, unsupported action, wrong receiver, replay and expired session reject without dependent effects. No blocking filesystem I/O on compositor/UI threads. No unbounded retention of descriptors or records.

## 7. Implementation increments

A. Inspect compositor data-device routing, native marker, trusted endpoint registration, embedded Desktop and Files service transport. Record exact ownership and lifecycle boundaries.
B. Specify protocol XML, versioning, error semantics, capability provisioning, session state machine and bounded registry. Review with MOD, FS and QA before production integration.
C. Implement registry and protocol lifecycle with deterministic unit tests; no filesystem mutation authority inferred from protocol success.
D. Integrate Files source capture, authenticated receiver redemption and aligned source evidence in transfer requests. Preserve destination fences and ordinary transfer restrictions.
E. Integrate Desktop and cross-window transfers. Resolve external export policy with owner.
F. Integrate qualified FS acquisition and mutation contracts as available. No weaker fallback.
G. Independent QA and consolidated native qualification; draft PR may track open blockers, merge requires owner approval and mandatory safety gates.

## 8. Verification

Positive controls: same-window, cross-window, Files/Desktop both directions, copy/move negotiation, multiple sources, ordinary external transfer.
Negative controls: forged MIME, untrusted endpoint, wrong offer/seat/receiver, stale session, replay, changed action, source/receiver destruction, cancel before admission, duplicate redemption, path/evidence mismatch, allocation/budget exhaustion, replacement source and destination, symlink and ancestor substitution. Verify job admission count, evidence ownership, actual outcome and resource retirement. QA independently observes protected access and mutation history; final state alone is insufficient.

Protocol tests establish session integrity only. FS qualification establishes filesystem integrity. No production dependencies on the coordination board, no new external dependencies assumed, no merge authorization.

## 9. Open decisions

Exact interface names and wire signatures; trusted endpoint provisioning; registry placement and service handoff; external export policy; resource limits; integration order with shared FS. These remain draft decisions pending source audit and applicable owner approval.
