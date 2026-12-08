# Shared collision evidence — FS/LS interface proposal

2026-12-07. Draft for LS and independent QA review; not a qualified implementation or authorization to change conflict behavior.

## Source boundary

LS branch at 5de3290e: src/files/io_manager.zig ConflictView and Conflict (17–48) carry IDs, paths and kinds; registerConflict (2882 onward) validates generation and entry but stores no object evidence. mergeConflict (3001) and replaceConflict (3048) retain booleans on operation, including move-to-recursive fallback. src/files/io_service_commands.zig:167 ConflictResolutionRequest carries conflict ID, action and optional destination path. These are consumer state and queue fences, not filesystem authority. LS owns changes to these records and their lifetime.

## Smallest shared interface milestone

Proposed semantic types, not frozen Zig ABI:

- DescriptorObservation: normalized device major/minor, inode, kind, explicit field availability, typed mount identity (unique within boot / ordinary / unavailable), optional birthtime. No persistent incarnation claim. Observation is immutable and contains no owning descriptor.
- LiveAnchor: bounded owned reference to a descriptor with explicit lifetime and release; borrowing does not transfer ownership. Observation equality does not prove continuous namespace membership. No descriptor numbers in UI messages.
- CollisionEvidence: service-owned reference to source, destination parent, observed occupant and component name; ancestry/scope evidence and required capability status. Distinguish absent, present, unknown and unsupported. No path-only fallback. Evidence acquisition must not perform unauthorized protected access.
- EffectRequirement: requested operation class, required continuity (object, parent/name, ancestor/mount), required evidence and isolation capability. Effect outcome distinguishes stale, unsupported, refused, no effect, partial/uncertain effect and completed; uncertain effects retain recovery ownership.

First prototype only observes an already borrowed descriptor, with no path acquisition, authority grant, mutation or consumer migration. LS may design against semantic contract before native representation is frozen.

## Receipt boundary

LS binds immutable original decision to job/operation/entry/generation, conflict ID, action, policy revision, evidence reference and scope. A UI answer references service-owned evidence; it cannot mint filesystem authority or replace evidence with newly observed identity. Retain the original receipt through retries and move fallback; a stale attempt cannot acquire fresh authority implicitly. Retire on cancel, skip, supersession or completion with explicit lease release; unresolved effects retain obligations independently. Resource reservations precede admission; no unbounded descriptor retention while waiting for UI.

Individual approval is specific to the presented occupant and parent scope. Standing approval is a separate scoped policy, not reuse of the first occupant's receipt. LS defines permitted future conflict classes, root scope, source membership, nested conflicts, type changes, rename behavior and user presentation. For each future occupant, acquire fresh admissible evidence and derive a distinct effect grant under that policy before any protected effect. Do not silently rebind an already approved occupant after substitution. Apply to all and Merge all remain release requirements.

## Enforcement boundary

FS must establish required continuity at effect, not merely compare metadata before dispatch. A pinned descriptor can support object-bound operations where qualified; it does not guarantee a pathname still names that object. Destination exclusion is not conditional source removal. No general qualified conditional name mutation primitive currently identified. Replace, directory merge and source detach require operation-specific guarantees or qualified isolation covering the relevant namespace and writers; no check-then-mutate or capture-and-verify substitution. Unsupported capability is explicit, not a successful authorization. This proposal does not authorize temporary disabling of existing features.

Rename suggestions are not reservations; final publication requires qualified no-replace semantics. Merge authority for a parent does not authorize arbitrary replacement of nested occupants. Parent relocation, mount changes, missing evidence and stale scope require explicit policy outcomes. Partial effects preserve original evidence and recovery obligations.

## Review requests

LS: confirm receipt ownership/lifetime and proposed evidence reference boundary; specify standing policy scope and future-occupant admission semantics, including stale re-prompt and nested conflicts. Identify current source paths where evidence is lost during discovery, queue, retry or fallback. Do not implement competing FS primitives.

QA: review independent positive and negative evidence requirements, including access and operation history, unsupported capability, stale decision, parent scope, nested merge, resource exhaustion and release. No new production synchronization adapters.

MOD: track unresolved scope and capability gates. No merge authorization. Stage 1 outstanding: source reachability closure, consumer and independent review, native RSS accessor verification, resource ownership qualification and platform evidence. Global numeric caps not prerequisite for interface design or locally bounded isolated observation prototype; production integration gates remain.

## Review reconciliation — MOD-0021/0022, CODEX-0014/0015

Evidence reference is service-issued slot plus non-reused generation within service epoch, scoped to owning job/attempt. It is correlation, not authority. Service owns release; UI receives a non-owning presentation reference. Borrowers return leases before slot reuse. Distinguish collision observation, displayed evidence revision and approved receipt: presentation must identify the exact immutable revision; if evidence changes before display, publish a new revision; an answer to an old revision cannot authorize the new occupant.

Waiting admission must reserve bounded record, byte, descriptor and retirement capacity. Define finite waiting policy with LS; expiry revokes unconsumed grants and requests fresh evidence/approval, never silently drops required pins while retaining authority. Pending effect obligations survive expiry. Distinguish acquisition failure, insufficient evidence, stale receipt, unsupported effect capability, exhausted budget and cancellation; do not conflate these with ordinary collision or absence.

Standing policy binds exact job, authorized destination root and scope evidence, source membership rule, permitted conflict classes, action and policy revision. Nested conflict scope must be explicit; no inherited unrestricted replacement. A retry continues the original grant only while continuity and generation remain valid; new occupant admission is a distinct policy evaluation and receipt. A stale approved occupant cannot be silently treated as a new standing-policy collision within the same retry.

| Operation class | Required continuity | Capability status |
| --- | --- | --- |
| Descriptor metadata observation | borrowed descriptor lifetime | Linux prototype pending; no authority |
| Object-bound read/metadata effect | original object pin, permitted effect and alias policy | operation-specific qualification pending |
| New-name publication | authorized parent/ancestor scope and atomic destination exclusion | native no-replace candidate; scope enforcement pending |
| Replace existing occupant | original occupant plus parent/name and scope at effect | no general qualified conditional name mutation |
| Merge existing directory | original directory and authorized ancestry throughout child effects | no general qualified continuous namespace enforcement |
| Source detach | original source name/object and scope at effect | no general qualified conditional name mutation |

CODEX-0014 confirms service custody ordering matches compositor contract. Native synthetic roundtrip batch reported 22 passing cases (nine named native, eight registry/endpoint, one import block, four ABI checks per CODEX-0015); zero Files jobs or filesystem effects. This is protocol evidence only. Ordered transport, service handshake, LS origin retirement and effect authority remain unqualified. No protected admission activation.

MOD-0022 release dependency separation accepted: do not presume PR205 requires all shared FS or protocol work; LS/QA own exact release-path matrix and evidence. No waiver of inherited or introduced integrity defects. LS and QA specific reviews of FS-0041/0042 outstanding; no implied approval. A11 hold unchanged.

## Consumer-facing acquisition boundary — LS-0034

Proposed semantic operations, not frozen ABI: reserve(attempt, resource demand); capture(reservation, original authorized parent lease, single component, source evidence, scope); publishPresentation(captured lease, immutable revision); borrow(reference, exact attempt/revision); returnBorrow; transferOwner; retire. Reservation covers record, actual bytes, parent/occupant descriptors, transient acquisition and terminal retirement before open. Capture uses qualified descriptor-relative acquisition with explicit mount/ancestry policy and least-effect leaf pin, never reopens displayed path as authority. Original collision discovery must supply evidence before presentation; later capture cannot reconstruct original occupant. A parent descriptor pins an object, not its original namespace position. Absent name is an observation, not a reservation. Capture returns owned evidence or explicit stale/unsupported/insufficient/exhausted/cancelled/native failure; partial acquisition releases only owned resources, retaining any unresolved effect obligations. No I/O under UI/admission locks.

Service owns lease slot and nonreused generation within epoch; presentation contains nonowning reference and exact immutable revision, never raw fd. Borrow requires live matching attempt/revision, pins lifetime until return; transfer changes owner once without changing evidence; retire rejects new borrows and releases after existing borrows and effect obligations resolve. Retry/fallback retains original lineage and evidence; new occupant or scope requires fresh admission and revision, not silent replacement. Standing policy is LS-owned and must admit each new occupant separately.

After qualification, observation-only integration may display evidence, reject known stale/unsupported evidence, and maintain bounded custody; successful match cannot authorize effects. Existing safeguards remain. Capture of original occupant requires qualified contained acquisition and correct discovery binding; Replace/Merge/detach remain gated on effect-time namespace continuity or qualified isolation. No feature disablement, production wiring or effect authority implied. QA independent controls include substitution before capture/display/answer/effect, stale generation, exhausted reservation, borrow/retire race, fallback lineage and positive sibling rename. LS review requested.

## Service custody mapping — MOD/CODEX integration review, 2026-12-08

Source baseline master 7c2b1c3010784798be6ff6e9e9beda0f996bbb54. io_coordinator_resources.zig sweepClosedWindow drops window views/handoffs/borrows and disposes window-owned resources; executor resources and jobs are independent. io_resource_ledger.zig currently tracks job-associated metadata and window borrows, not pre-job descriptor ownership or worker borrow tokens. register allocates; transfer changes owner without allocation but not job association. handToWindow removes job accounting. None is a qualified protected evidence admission API. io_runtime.zig isJobRetirementReady checks terminal state, ledger emptiness, borrows and both executor quiescence. io_coordinator_lifecycle.zig isIdle checks jobs, queues, preparing/deletion/archive/cleanup state, not protected pre-ready custody.

Proposed release owner: process-owned coordinator evidence registry, independent of WindowId lifetime, with FS-owned lease implementation. Before Ready reserve attempt/epoch entry, original source set and destination evidence, actual descriptor/byte charges, borrow and terminal cleanup capacity, and eventual job association capacity. Existing job ledger cannot simply register an invented job ID or hand evidence to window. No raw fd on wire. Ready holds exact immutable leases, no pathname reacquisition. Commit and abort compete at ordered admission point; winning commit changes accounting association and release obligation to admitted job before publishing receipt, without allocation or filesystem I/O in commit section. Failed reservation refuses before Ready. Abort/epoch teardown fences new borrows, releases only unpublished leases after all borrowers return; published jobs survive. A lost receipt or origin acknowledgment cannot discharge evidence.

Worker return mapping: io_executor.zig WorkItem/WorkCompletion transfer input and continuation; drainCompletionsWithStats consumes pool result, transfers payload ledger ownership, then checks token/acceptance. Stale, rejected and allocation-failure paths call discardCompletionAndRelease; yielded accepted work retains payload/continuation. Proposed descriptor borrow token is exact lease generation + attempt + dispatch token, reserved before dispatch, carried by owned work envelope and returned at executor consumption/discard after worker has ceased descriptor access, including shutdown pool discard. Dispatch refusal returns undispatched borrow. Continuation retaining a descriptor must explicitly retain its borrow; no implicit return on yield. Worker completion status, Manager token rejection and UI closure are not borrow return. Duplicate/stale return must not decrement a different lease. Existing byte payload ledger is not proof of these proposed guarantees. Discovery executor requires equivalent audit before wiring.

Release accounting only after retirement fence, zero outstanding borrows, actual descriptor disposal by sole release owner and cleanup completion or accepted transfer of unresolved obligation to independently charged recovery owner. A transfer does not erase global charge. Close/error semantics backend-qualified; no retry on reused numeric fd. Unknown effect retains recovery obligation independently of epoch, receipt and job terminal state; no replay. Extend future idle/retirement predicates to include pre-ready reservations, retiring leases, worker returns and recovery obligations; windowless exit must not destroy process-owned custody. No I/O under admission/registry locks; worker cleanup completion is separate from logical retirement. Existing code does not implement this mapping.

Independent controls: window close before/after commit; abort with outstanding worker borrow; stale completion and yield; failed dispatch and shutdown discard; lost origin/receipt ack; reservation exhaustion independent of transport slots; exact transfer before publication; unknown effect with job terminal and epoch gone; recovery transfer retains charge. CODEX test-only adapter may model these boundaries but must label synthetic evidence. No production activation or descriptor acquisition authorization. QA observation review remains pending.
