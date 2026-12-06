# Independent filesystem qualification contract

Date: 2026-12-06
Owner: test/shared-filesystem-integrity
Partners: feat/shared-filesystem-safety, hardening/desktop-dnd
Status: QA contract proposed for Stage 1 review; no production adapter approved.

## Baseline

Independent branch starts at f0d0e1de. Preserve test/desktop-dnd-integrity as historical evidence.
Oracle increment 6b8bdd4e: operator reported 10 new and 12 historical tests passed.
Fixture increment 445cebd7: operator reported 13 new, 10 oracle and 12 historical tests passed, no skips; diff check passed.
These are self-tests, not production qualification.

## Evidence and authority

Each case defines the original authorization, allowed effects, prohibited effects and required observations before execution. Record candidate commit, binary identities, platform capabilities, isolated environment, exact commands, injection events, operation reports and pre/post manifests. Preserve raw evidence on failure or uncertainty.

Distinguish original authorization, pre-injection state, post-injection state and post-operation state. The adversary's deliberate mutation is not a production violation. Expected post-operation alternatives must derive from the test contract and verified adversary effects, never from production outcomes. Preserve original objects under separate names where needed; track replacement and unrelated objects independently.

Record leaf type, device/inode, available incarnation and mount evidence, metadata, content digest or link text, directory membership and relevant descendant identities. Device/inode is not incarnation or mount identity. Missing required evidence is unknown, not a default value. Record absent entries only when the relevant namespace and parent evidence establish absence. Verify intended symlinks without dereferencing their targets. Do not inspect outside disposable fixture roots.

## Outcome and verdict

Keep filesystem outcome separate from protocol report and qualification verdict.

| Outcome | Required evidence |
| --- | --- |
| Authorized success | All required authorized effects and preservation constraints hold; success report and required retirement verified. |
| Safe rejection | No prohibited or unintended effects; expected rejection and required retirement verified. |
| Partial mutation | A verified subset of effects occurred; report and allowed partial effects assessed separately. |
| Unauthorized mutation | Positive evidence contradicts every allowed filesystem alternative. |
| Unknown | Required observations missing, unstable, ambiguous or contradictory without a proven unauthorized effect. |

A known unauthorized effect cannot be hidden by missing unrelated evidence. Partial mutation is not full success. A false completion is a reporting failure even when the filesystem is unchanged. Unknown never passes. A case passes only if its independently specified outcome AND reporting requirements hold. Expected rejection or explicitly permitted partial effects may pass a case without being successful operations.

## Injection contract

Stage 1 must identify boundaries at authorization, descriptor acquisition, verification, pre-mutation, conflict suspension/resumption, admission/acknowledgment, cleanup eligibility/execution and terminal publication. Each adapter records operation identity, boundary occurrence, arrival, adversary completion and resume. Use bounded waits, explicit failure, cleanup and cancellation. No sleeps as proof of arrival. Do not hold additional production locks, pin extra production descriptors, change authorization, bypass checks or serialize competitors to make a test pass. A test-only barrier demonstrates the selected schedule, not absence of other races. Document any perturbation and residual check/use window. Kernel-enforced guarantees and userspace observations are distinct.

## Initial qualification matrix

| Priority | Case | Independent acceptance criterion |
| --- | --- | --- |
| P0 | Source replacement after authorization | Replacement is not destroyed or transferred under stale authority; original and unrelated objects obey contract. |
| P0 | Staging producer release during consumer access | Required staged bytes survive until consumer retirement; cleanup affects only authorized staging. |
| P0 | Conflict destination replacement | Stale conflict authorization cannot overwrite replacement. |
| P0 | Ancestor or mount alias substitution | No unauthorized traversal or mutation; evidence limitations explicit. |
| P1 | Partial mutation and false completion | Per-item actual effects and reporting agree; no false success. |
| P1 | Disconnect after admission before acknowledgment | No automatic replay; distinguish unknown from rejection and confirmed completion. |
| P1 | Degraded identity evidence | Required missing evidence cannot authorize unsafe mutation or successful qualification. |

Exact allowed alternatives depend on reviewed consumer policy. Do not assume every race can be prevented by a pathname recheck.

## Current oracle limitations and next gates

The current Python helpers are quiescent fixture controls, not a general production evidence collector. Their path-based recursive manifest does not bind ancestors, can follow substituted intermediate symlinks, and does not record every descendant identity. Top-level membership does not prove complete recursive namespace integrity. Current exact metadata comparisons are unsuitable for operations that legitimately change timestamps or link counts without explicit expectations. Current classifier combines report and outcome and maps false completion to unknown; a separate verdict/report mismatch is required before production qualification. Current fixtures demonstrate detection of deliberate mutations against original snapshots, not post-injection production authorization. Retain original/replacement objects and capture the separate injection baseline before live tests. Mount alias and incarnation coverage remain outstanding.

Before production adapters: strengthen evidence collection and containment, add explicit observation budgets, separate report and filesystem verdict, add post-injection baselines and negative controls for unintended descendants and missing parents. Unsupported mount namespace or kernel evidence is skip/inconclusive, never pass. Do not mount in the host namespace. No production hooks until Stage 1 review.

Preserve all historical DnD assertions and evidence. Import reviewed QA commits with provenance. Production workstreams own implementation and implementation-specific tests; QA owns independent expectations and qualification. No critical integrity defect may be waived by weakening an assertion.

## Increment 4 qualification API (2026-12-06)

New independent `tests/shared_filesystem_verdict.py` separates `assess_filesystem` from `qualify`. The first uses only predeclared allowed snapshots and quiescent observed evidence. The second evaluates an explicit per-case outcome/report policy, separately observed terminal and retirement evidence, and yields PASS, FAIL or INCONCLUSIVE with filesystem outcome retained. Unknown observations never pass. A positive unauthorized mutation fails even if other evidence is unavailable. An explicit reporting mismatch fails even if the filesystem is safe. A permitted partial filesystem result is not a PASS unless the case explicitly permits its report and independently observes retirement.

Fixture post-injection snapshots must be captured after adversarial changes and before production resumes. Adversarial changes are not automatically production violations. Qualification must preserve the original authorization separately: an authorized operation must not inherit permission to mutate a replacement. Tests cover the baseline distinction but cannot enforce this without an integrated adapter.

The historical `classify` function and its DnD tests remain unchanged. The new module is opt-in; no consumer qualification is established by its self-tests. New self-tests are awaiting operator execution. Future adapters must define concrete semantics for report values, terminal state, and retirement rather than treating a transport acknowledgment as success.
