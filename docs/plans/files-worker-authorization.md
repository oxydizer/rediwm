# Files worker-side filesystem authorization

Date: 2026-12-06
Branch: feat/files-live-search-reconciliation
Status: implementation plan; not release-qualified.
Qualified baseline: d3e5066e (959 Files Debug tests passed, 5 skipped; production build passed).
Companion: [Search action fencing](files-search-action-fencing.md).

## Mission and safety contract

A deferred operation must not silently substitute a replacement object for the original authorized object. UI index validation is not filesystem authorization. Transfer preparation currently validates the expected search incarnation, but SourcePlan does not retain that original expectation.

- Preserve the original expected identity through ownership transitions.
- Pin directory and object descriptors where possible; validate the opened object.
- Use descriptor-relative operations and avoid unintended symlink traversal.
- Stage output and publish atomically where supported. Enforce the conflict policy at publication.
- Fail closed on stale or uncertain authorization. Preserve unrelated data and recoverable staging.
- Bound memory, descriptor use and worker queues. No synchronous filesystem I/O on the UI thread.
- Linux renameat and unlinkat do not atomically compare an expected inode before mutating a directory entry. A pinned parent and a preceding identity check do not eliminate that race. Document residual races and require an explicit recovery or refusal policy before claiming safety.
- External path-only clipboard and drag protocols cannot convey this authorization guarantee.

## Stage 1 — Preserve authorization through dispatch

Audit the transfer request, SourcePlan, job ownership, scheduling, worker task and execution call chain. Preserve the expected incarnation (device, inode, birth time where available, conservative ctime fallback otherwise). Do not replace the original expectation with newly observed metadata. Distinguish ordinary path-based requests from identity-bound requests; reject missing authorization for the latter. Check allocation failure, cancellation, retries and ownership cleanup.

Exit: No identity-bound worker task loses the original expected identity. Deterministic tests verify propagation and stale rejection.

## Stage 2 — Pin filesystem objects

Inspect and reuse existing filesystem safety primitives. Pin source and destination parents; open source objects without following unintended symlinks. Validate identities against opened descriptors. Bound concurrent descriptors independently of selection size; use bounded preflight or refuse admission when the required safety contract cannot be met. Release descriptors on failure, cancellation and shutdown. Do not silently reopen an unvalidated path.

Exit: Ancestor replacement cannot redirect an authorized operation to an unrelated object. Descriptor lifetime and exhaustion tests pass.

## Stage 3 — Safe execution and publication

| Operation | Strategy |
|---|---|
| Copy | Read from validated descriptors; stage output before publication. |
| Move | Validate source and destination; enforce atomic conflict policy. |
| Rename | Use pinned parents and explicit identity checks; account for residual namespace races. |
| Delete | Prefer recoverable staging where supported; validate before removal; preserve unrelated replacements. |
| Archive creation | Read authorized sources through validated descriptors. |
| Permissions | Use descriptor-based changes where supported. |

Audit symlinks, directory recursion, cross-device moves, conflict retries and cleanup. For destructive operations, distinguish detection from prevention. Never claim that a check followed by a namespace mutation is atomic. Multi-source preflight rejects stale sets before starting; do not promise transactional rollback after execution starts unless implemented and tested.

Exit: No known stale identity authorizes an operation. Failure paths preserve unrelated data. Residual kernel limitations have explicit documented policies.

## Stage 4 — Adversarial qualification

Introduce deterministic barriers or test hooks at relevant execution boundaries. Test:

- Source replacement after preparation.
- Parent directory replacement and symlink substitution.
- Destination replacement and conflict-resolution races.
- Inode reuse and unavailable birth time.
- Partial multi-source failure.
- Cancellation during staging.
- Allocation and descriptor exhaustion.
- Cleanup encountering an unrelated replacement.

Assert filesystem contents, object identities, recoverability and resource cleanup, not just error codes. Use disposable fixtures. Verify ordinary non-search operations do not regress.

Exit: All applicable adversarial tests pass; remaining limitations are explicit and supported by evidence.

## Stage 5 — Release qualification

Run diff checks, Files Debug and ReleaseSafe tests, production builds, interactive safety scenarios and resource benchmarks. Complete actual allocator peak qualification for recursive result capacity growth, including allocation failure and reuse. Record results against exact commits. The unrelated CUPS fixture failure is outside this workstream.

Coordinate with shared mutation infrastructure, native Trash and staging ownership workstreams. Reuse their safety mechanisms after explicit coordination; do not prematurely merge or cherry-pick their branches. Do not merge into master without authorization.

Exit: All relevant call chains audited; worker authorization and ownership qualified; resource bounds measured; residual races and external protocol limitations documented; integration dependencies resolved or explicitly identified.

## Implementation order

Complete Stage 1 independently before changing execution primitives. Commit meaningful increments with regression tests. Qualify each stage before advancing. Filesystem integrity takes precedence over convenience and performance.
