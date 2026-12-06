# Shared filesystem safety — independent Stage 1 review gates

Date: 2026-12-06
Owner: test/shared-filesystem-integrity
Partner: feat/shared-filesystem-safety
Status: Independent QA review criteria, not Stage 1 approval.

## Qualified QA baseline

- Independent QA head before this document: 6d91c332ef958bf57ac72738ee2ff354c3f7a883.
- Operator reported: 59/59 tests passed, 0 failed, 0 skipped, with diff check passing.
- Breakdown: verdict 16, descriptor evidence 8, adversarial fixtures 13, identity oracle 10, historical DnD integrity 6, DnD action 6.
- This demonstrates QA self-test behavior only. No production operation or race window has passed live independent qualification.
- The historical test/desktop-dnd-integrity branch remains unchanged.

## Conditions for approval of a Stage 1 synchronization contract

1. **Unmodified authorization**: Hooks must not transfer original source, destination or namespace authorization to a replacement, recalculate an expected identity on behalf of the consumer, or bypass consumer checks.
2. **Race preservation**: Neither the hook nor its test adapter may hold extra production locks or pin extra production descriptors, impose global process serialization, or narrow the normal check/use race window. Document any unavoidable perturbation; it limits qualification claims.
3. **Boundary identity**: Every pause/resume event identifies one operation and one attempt, the precise boundary, and whether it occurred before or after identity verification, admission, mutation, conflict resumption, cleanup, or publication. Do not infer boundary arrival from elapsed time.
4. **Bounded and recoverable**: Explicit start, arrival, adversarial action, resume, cancellation, timeout, and recovery semantics. Failed injection and missing trace are inconclusive, never successful.
5. **Evidence classes**: Record object/namespace identity, mount evidence and its availability, original authorization, post-injection baseline, final filesystem outcomes, service result, and independent terminal/retirement observations. Kernel-enforced containment must not be conflated with userspace revalidation.
6. **Isolation and provenance**: Private HOME, XDG_RUNTIME_DIR, Desktop and Trash; no personal data or host namespace mount mutations. Record candidate commit, build flags, executable hashes, fixture manifest, event trace, observation budgets and retained logs.
7. **Independent interpretation**: Production code emits events and results but does not decide QA success. The oracle remains under QA branch control. Preserve original DnD assertions.
8. **Reporting contract**: Admission and acknowledgment are not completion. Cancellation does not imply rollback. Retired partial mutations must remain visible as partial. Unknown service or filesystem outcomes never pass.
9. **Resource ownership**: Holds and cleanup obligations survive every failure/partial cleanup path until verified release or explicit unresolved recovery disposition. A cleanup event must not assume a pathname still names the original resource.
10. **Platform behavior**: Unavailable mount/incarnation evidence, FreeBSD limitations, unprivileged mount namespace restrictions and unsupported fault injection must be represented explicitly as unavailable, skipped or inconclusive; never reported as a passed safety property.

## Existing production audit points to challenge

The shared safety Stage 0 ledger, inspected on the feature branch during this review, identifies potential adversarial boundaries. Source audit findings below are not fresh runtime reproductions.

| Audit area | Required QA challenge |
| --- | --- |
| Staging creation: mkdirat succeeds, later identity acquisition fails | Preserve cleanup obligation and avoid deleting an unverified replacement; test deterministic failure immediately after creation. |
| Archive staging cleanup failure | Verify retry/ownership survives an unsuccessful removal; cleanup must not be silently abandoned. |
| Captured staging/quarantine root | Test replacement before capture, after capture, restoration failure, and cleanup against a distinct sentinel. |
| Source detach: verify then unlink | Replace source at the last permitted test boundary; distinguish kernel conditional guarantees from residual userspace windows. |
| Conflict destination: wait then exchange | Replace destination while user resolution is suspended and after resumption; verify authorization is not inherited by replacement. |
| Archive output cleanup | Replace temporary output before error cleanup; verify replacement survives. |
| Legacy lstat/opendir and copy/delete paths | Substitute intermediate directory and test no unintended traversal, deletion or false rollback. |
| Admission/ack and producer disconnect | Separate admitted, acknowledged, completed and unknown cases; no silent replay or early staging release. |

Do not require the production branch to implement duplicate QA fixtures or production-side success oracles. Production workstreams can provide bounded events and failure injection only after architecture review.

## QA foundation limitations still open

- The Python evidence collector uses a quiescent, trusted caller-owned root directory descriptor. It is not an atomic namespace snapshot or a hard guarantee against a malicious concurrent mount transition.
- Mount ID from /proc fdinfo establishes an observed mount relationship; it is not persistent incarnation proof. The symlink leaf is not opened, so its own mount identity is not established.
- The recursive collector currently uses strict identity and metadata snapshots. Real consumer success policies will need explicit allowed transformations without weakening preservation requirements.
- The evidence and verdict modules are separate. No production adapter yet binds the descriptor-relative tree result to the qualification verdict.
- Existing fixture self-tests do not demonstrate an injected scheduling event inside a RediWM worker or service.
- Candidate source reachability and operation-specific authorization must be rechecked against the final production commit, rather than inferred from Stage 0 audits.

## Review decision

**Not yet approved**: Stage 1 synchronization contract and live production qualification.

QA will review the formal Stage 1 specification against these gates when published. Until then, maintain independent branch development without production hooks. Critical integrity defects remain blockers.