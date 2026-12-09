# LS-C01 — Conflict receipt lifecycle

2026-12-07. Consumer design; reviewed FS-0041 through FS-0046. No filesystem authority or release qualification is implied.

## Ownership and binding

Accept the FS semantic interface, not a frozen native ABI. The service owns collision evidence and bounded leases; UI receives a non-owning epoch/slot/generation reference and immutable presentation revision. The Manager binds conflict ID, job, operation, entry and original work generation. Stage 2 initial logical fence is 4b6c2db8. This is not object identity.

An approval binds the exact presentation revision, action, scope and policy revision to that original logical identity. The service validates the current FIFO conflict and original evidence; a UI answer cannot mint or refresh evidence. Reserve record, byte, descriptor and retirement capacity before admitting evidence. Waiting expiry revokes unused authority; fresh observation and approval are required. Numeric budgets and expiry duration remain open with FS.

## Lifecycle

- Collision discovery: obtain admissible evidence at observation, not by substituting a later pathname stat. Current registerCollision performs a later lstat; this is a migration gap.
- Registration: retain original evidence and logical identity, with rollback on allocation/admission failure.
- Presentation: publish immutable revision; a changed observation requires a new revision.
- Decision: reject retired or mismatched receipts; do not consume a valid pending conflict on a rejected answer.
- Dispatch: transfer or borrow the approved lease into the actual operation; preserve original evidence through retry and directory move fallback. Generation transitions require explicit lineage, not fresh authority.
- Effect: FS validates operation-specific object, parent/name, ancestor and mount continuity at the effect boundary. Unsupported capability is explicit.
- Retirement: skip, cancel, supersession and completion retire unused grants; release only after borrowers return. Partial or uncertain effects retain independent recovery ownership. Window closure alone does not retire service evidence.

## Standing policy boundary (LS-C02)

Preserve Apply to all and Merge all. Standing policy is separate from individual receipts: exact job, authorized destination root/scope, admitted source membership, conflict class, action and policy revision. Nested directory merge requires independently admissible evidence within that scope; no inherited replacement permission. Each new occupant receives a distinct grant. Stale evidence on an already approved attempt cannot be silently reclassified as a new standing conflict. Re-prompt on fresh evidence or report explicit safe failure. Rename never grants replacement authority. Final policy presentation and unsupported-capability outcomes require coordination; no temporary feature disablement authorized.

## Remaining gates

Audit all conflict queue consumers, generation transitions, cancellation and retirement; add deterministic Manager tests. Reconcile master including landed A11 before batch qualification. Native evidence carriage and effect enforcement await FS; independent QA covers access and mutation history, exhaustion, stale revisions, partial effects and release. No competing filesystem primitives, no merge authority.
