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

## Scope and implementation rules

This work fixes stale search authorization, not the entire Files operation engine. Extend existing request, job and worker structures; prefer an optional expected incarnation and shared validation helper over a new authorization subsystem. Inspect existing execution primitives before changing them. Introduce a new primitive only when a concrete safety gap cannot be closed with existing mechanisms.

Do not retain descriptors for entire selections. Acquire, validate, operate and release within existing bounded worker concurrency. Do not introduce a generalized descriptor manager or filesystem transaction engine. Reuse existing atomic publication, conflict handling and cleanup mechanisms. Recoverable deletion staging belongs to the native Trash workstream. Coordinate with staging ownership and shared mutation infrastructure; do not duplicate their mechanisms or prematurely merge their branches.

## Stage 1 — Propagate

Audit transfer requests, SourcePlan, job ownership, scheduling, worker tasks and execution. Preserve the original expected incarnation (device, inode, birth time where available, conservative ctime fallback otherwise). Do not replace the expectation with newly observed metadata. Distinguish ordinary path-based requests from identity-bound requests; reject missing authorization for the latter. Check ownership, allocation failure, cancellation and retries.

Exit: No identity-bound worker task loses the original expectation. Regression tests verify propagation and stale rejection.

## Stage 2 — Enforce

Validate the expected identity at existing worker execution boundaries. Extend existing descriptor-based checks rather than adding parallel mechanisms. For copy and archive reads, validate the opened source and use that descriptor where supported. For permission changes, prefer existing descriptor-based operations. For move, rename and deletion, use pinned parents and explicit identity checks where applicable; reuse existing conflict and publication mechanisms. Audit destination authorization, symlink traversal, recursion and cross-device operations only where relevant to identity-bound actions.

Reject stale multi-source sets during existing preflight. Do not implement transactional rollback for multi-source execution. Do not claim that preflight prevents later races or that a check followed by renameat/unlinkat is atomic. Document residual namespace races and use existing recovery or refusal policies; escalate concrete gaps to the responsible workstream.

Exit: Known stale identities cannot authorize execution. Existing safety mechanisms are reused, resource use remains bounded, and residual limitations are explicit. Any proposed new primitive has a documented concrete justification.

## Stage 3 — Qualify

Add deterministic regressions at changed authorization boundaries: source replacement after preparation, ancestor or symlink substitution where descriptor access changes, stale destination, conflict retries, cancellation and resource failure. Test inode reuse and unavailable birth time where supported. Assert object identities and filesystem contents, not only errors. Use disposable fixtures. Test ordinary non-search operations for regressions.

Focus fault injection on changed ownership and safety paths; exhaustive fault injection across unchanged operations is outside scope. Run diff checks, Files Debug and ReleaseSafe tests, production builds and targeted interactive scenarios. Complete allocator peak qualification for recursive result capacity growth, including failure and reuse. Record results against exact commits. The unrelated CUPS fixture failure remains outside this workstream.

Exit: Relevant authorization call chains audited, regression tests pass, resource bounds verified, residual races and external protocol limitations documented, integration dependencies identified. Do not merge into master without explicit authorization.

## Implementation order

Propagate, enforce, qualify. Commit meaningful increments and qualify each stage before advancing. Filesystem integrity takes precedence over convenience and performance, but new infrastructure requires evidence of necessity.
