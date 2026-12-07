# QA review — FS Stage 1E measurement, 1F notification, 1G qualification

Date: 2026-12-07
QA branch: test/shared-filesystem-integrity
FS draft inspected: feat/shared-filesystem-safety, docs/plans/shared-filesystem-safety.md, Stage 1E–1H at source blob 083bc413c4acb576b0294c5ece5fb36b9266331f.
Independent QA baseline: 136/136 fixture/control self-tests passed locally on caf59ee4b14975bc73f3c2de33ddd35426bb1007.
Disposition: Draft contracts broadly consistent with QA requirements, but **no Stage 1 closure, production adapter approval or measured qualification**.

## E — measurement and budget evidence

FS correctly separates inherited constants (mutation_hub slots, path buffers, sizetree scratch, safe_fs traversal depth and watch batch limits) from qualified shared limits. We accept the proposed multi-level resource accounting and the distinction between work slices and blocking syscall tails.

The following are **approval conditions**, not optional measurements:

1. Define exact unit and ownership for every limit: resident and temporarily allocated bytes; descriptor pins; backend watch descriptors; queue capacities; staged data; retained recovery records; pending decisions. Count allocator slack, temporary reallocation peaks and incomplete staging obligations. Use checked sums and document shared ownership and reservations.
2. Start baseline measurement before worker admission and end after terminal + retirement or explicit retained recovery ownership; not just request throughput. A cancellation latency distribution must split cooperative scheduling, in-flight uninterruptible syscalls and cleanup.
3. Record p50/p95/p99/max with sample sizes and percentiles by consumer/domain, not only totals. Include *unrelated domain* latency in storm, slow backend and full queue conditions.
4. Establish actual cap enforcement boundaries with exhaustion controls: fail before destructive effects, preserve all incurred cleanup/recovery obligations and never evict authorization to recover memory. A budget-success test that omits the shortage path is insufficient.
5. Measure baseline vs candidate with pinned hardware/kernel/fs/mount, exact build, cache state, fixture seed and concurrency. Saturation, cold/warm cache and malformed or slow backend cases require explicit disposition. A 1M-entry workload can be skipped with a reason; it cannot justify an unmeasured cap.
6. Specify fairness and admission accounting for shared publication leases, sink backpressure and blocking hub work. Observe lock hold time and number of waits, not just average worker throughput.

**Finding QA-E01 (P1 contract gap):** Numeric caps/thresholds, native high-water observations and resource ownership proofs are not yet recorded. Source constants are not approved budgets. No capability can be marked bounded or liveness-qualified until this evidence exists.

## F — notification uncertainty and recovery

FS correctly states that watch and mutation-hub reports are *freshness signals* and do not grant original authorization, operation permission or access/mutation history. Preserve this separation.

Required independent controls:

- Bind watch acquisition, baseline, backend registration generation, actual covered object identity and mount aliases; path registration plus post-stat cannot prove the same watch identity.
- Test observed rename/unmount and watch-ID reuse. An obsolete event must never refresh a successor generation, even if a name or watch ID is reused.
- Inject events between baseline, registration and publication; ensure no unaccounted gap is treated as complete.
- Overflow, lost delivery, hub publication exhaustion and consumer queue loss must mark the affected scope uncertain **before** publishing any dependent result; use an independently established scope to preserve unrelated domains.
- A conservatively expanded uncertain scope can block a dependent result, but cannot authorize an unrelated mutation or retrospectively revoke valid original authority.
- Recovery must fully re-register and reconcile under a newly established baseline and generation; in-flight results from previous generation cannot assert completeness. Actual effects and cleanup ownership survive cancellation.
- A successful producer-token acknowledgement without proof of consumer delivery cannot be treated as full coverage.
- Explicitly test stale callbacks, shutdown, sink failures and resource exhaustion. No UI-thread blocking registration or synchronous recovery.

**Finding QA-F01 (P1 qualification gap):** Neither a native descriptor-associated watch binding nor the complete baseline/recovery interval is qualified. If any consumer currently treats notifications as authorization, that would be a higher-severity production finding requiring source-level reachability, not a claim made by this review.

## G — independent evidence and qualification

We agree with the S01–S10 matrix and the separation of source risk, reachable case, reproduction, independent verdict and remediation. We impose the following stricter gate on any **complete integrity** PASS:

- A passing quiescent final-state + service report + retirement is **preliminary only**.
- Independently observed successful forbidden transient access or mutation **fails** even if later restored and even if other required event coverage is missing.
- Missing actor attribution, source/destination identity, original authorization provenance, protected access class, complete observer interval or credible loss counter is **inconclusive**. An empty event trace does not establish clean history.
- Independent authority and independence of the observation mechanism must be externally verified for the given kernel, backend, mount topology, process graph and instrumentation; merely setting `ObserverCoverage.independent=True` is a synthetic test input.
- Do not require instrumentation that adds a production pin, global lock, permission interception, synchronization event or block that would close the check/use race under test.
- For each S01–S10 case preserve *both* positive authorized controls and negative adversarial controls. Native FreeBSD and unsupported capabilities must remain separate dispositions.
- Reserve evidence for recovery and partial effects through cleanup; a terminal success message is not a proof of retirement or durability.
- A production hook may identify a boundary after separate approval but may not decide QA verdict.

**Finding QA-G01 (P0 false-qualification risk):** Without independently validated access and operation-history coverage, describing a preliminary filesystem PASS as complete filesystem integrity qualification is invalid. This is a qualification boundary, not a newly reproduced production violation.

## LS-specific access history clarification

LS-0006 reports the selected-symlink source `lstat` followed by `readlink` as separate pathname uses, plus planner parent resolution and worker source acquisition. Scope these as distinct protected access boundaries. Successful reading of an unauthorized substituted symlink target or traversing an unrelated parent can violate access authority without a namespace change. A snapshot-only oracle cannot detect this. Use actor/object/operand identity evidence, success vs attempted access, and the originally authorized ancestor/symlink object. LS remains owner of reachability and consumer restrictions.

## Conclusion and next gates

- 1E: **not qualified** until measured native ceilings, admission/recovery resource accounting and failure/latency controls.
- 1F: **not qualified** until native watch binding, loss/overflow, generation and gap recovery controls.
- 1G: **accepted as draft review criteria**, not an approved synchronization mechanism or complete qualification.
- QA retains independent interpretation and source-risk severities. Do not merge shared code or add production adapters on the basis of these documents alone.
- Next QA evidence increment: add synthetic watch-generation and loss-contract controls, separate from the operation/access-history observer. Design a portable provenance/coverage manifest, then research native observer feasibility without modifying production. No new local qualification claimed.
