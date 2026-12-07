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
