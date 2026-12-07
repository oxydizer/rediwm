# Shared filesystem integrity — Increment 4.6 independent foundation audit

Date: 2026-12-07
Workstream: test/shared-filesystem-integrity
Source baseline: QA branch at ec3b8315ce01af2c9d1df41a4a14042582bc0081
Last user-qualified baseline: 2e537df082c7b63f78c2b60c1d79e0c2c27e1998, 88 Python controls passed.
Status: source-level QA foundation review, not production qualification or release approval.

## Independence and verdict scope

**Current Outcome/Qualification PASS describes only a quiescent final-state,
service-report and lifecycle match. It MUST NOT be cited as complete operation
integrity qualification.** Both `qualify()` and `BoundRejection.evaluate()`
can produce PASS when an unauthorized mutation occurs and is later reversed,
or when a protected object was read without leaving a mutation. The current
observer cannot detect either. They remain useful preliminary comparators.
Stage 6 must require additional independent history and access evidence.

A fixture adversary can perform a lawful injected swap; this must be recorded
separately from a worker's unauthorized mutation. A success report from
production is neither an authorization token nor an independent observation.

## Findings and mandatory restrictions

| ID | Priority for *qualification* | Source and evidence | Consequence and disposition |
|---|---|---|---|
| QA-F01 | P0 | tests/shared_filesystem_verdict.py qualify; shared_filesystem_authorization.py BoundRejection.evaluate | Final-state PASS must be explicitly labeled preliminary; add a separate complete-integrity gate which cannot PASS without history and access evidence. |
| QA-F02 | P0 | shared_filesystem_evidence.py collect, shared_filesystem_integration.py observe_domains | A quiescent snapshot is unable to prove no transient unlink, exchange, rename, chmod or unauthorized read. Independent history required; event-free logs without proven coverage are inconclusive. |
| QA-F03 | P0 where access scope matters | All current collectors are after-the-fact observations; no independent access trace | Root/descendant read, directory enumeration and symlink literal access require separate object-identity and actor attribution; namespace changes need not occur. |
| QA-F04 | P1 | shared_filesystem_integration.py non-directory leaf path | Non-directory entries currently have a single stat and no final name recheck; mid-observation replacement may yield stale known evidence. Add a final comparison, without claiming atomicity. |
| QA-F05 | P1 | shared_filesystem_evidence.py mount_id/collect; shared_filesystem_integration.py | Mount IDs are checked but omitted from evidence payload; symlink and non-directory domain mounts are not independently proven, and retained root may no longer be in the authorized namespace. No stable incarnation or mount-alias claim. |
| QA-F06 | P1 | collect per-domain entry/depth/byte budgets; observe_domains max_domains | No aggregate time/cancel budget or independently evidenced quiescence, and whole-domain unknown can conceal known child observations. A single known sibling violation still overrides another unknown domain. |
| QA-F07 | P0 for metadata-complete qualification | shared_filesystem_metadata.py; shared_filesystem_transfer.py | Mode/nlink/size/mtime/ctime coverage excludes uid/gid, atime, ACLs, xattrs, security labels, flags and object-wide hard-link alias effects. Metadata allowlists do not establish causal attribution. |
| QA-F08 | P1 | shared_filesystem_transfer.py CrossMountMove | Explicit mounted-ID arguments and fidelity rules are final-state candidates only; no independent mount lineage, publication/detach history, durability, provenance or recovery proof. Synthetic tests are not native platform qualification. |
| QA-F09 | P1 | shared_filesystem_authorization.py ReplacementContract | Original and injected states remain separately represented, but pre-capture provenance, inode reuse, mount alias, unobserved intermittent replacement and observer effects are not qualified. |
| QA-F10 | P1 | Qualifier fixture expectations and consumer audit | Positive authorized symlink-copy tests and ctime characterization are owned by LS; QA must validate exact source/build and preserve negative adversarial outcomes, not infer production qualification from their unit results. |

These describe QA proof gaps and source-level limitations. They do not claim a newly reproduced production defect. Severity is independent and specific to whether a claimed release qualification could falsely PASS.

## Increment 4.5 metadata constraints

- 4.5a permits size/mtime/ctime variation only on explicitly named, identified surviving directories. All other fields and tree membership are exact.
- 4.5b permits a *specific integer* link-count delta on a named directory; this is not a global ignore rule. A valid delta must come from the case contract, e.g. an authorized new subdirectory, never from the final observation. Changes to unrelated subjects and mode remain forbidden.
- Cross-mount copy-before-detach uses explicit before-source, empty destination, protected sentinel and two distinct mount IDs, plus exact content, mode, nlink, size, and case-chosen mtime fidelity. Ctime is not original-identity proof, and copied identity must differ. Publication with original source retained is partial, never full success. This is not a durability or access-history check.
- Parent metadata changes during authorized merge or deletion need operation-scoped permissions; an incidental directory change cannot authorize replacing that directory or modifying an unrelated child.
- Explicit metadata finalization and rollback must bind to original object authority, ancestry where needed, and all supported metadata fields. A filesystem-only comparator cannot infer which actor caused the change.

## Independent history evidence requirements (Stage 4.7 entry)

Each claimed complete qualification needs: evidence provenance; observer installation before actor admission; scope over involved source/destination, ancestors, aliases, staging and recovery; operation class coverage; kernel/platform/backend; independent actor/object attribution; original authorization and injected-object identities; event loss and dropped-record counters; bounded stop/drain; trace sequence or stronger order guarantees; and control tests that prove both capture of forbidden and permitted effects.

An unauthorized *observed* successful effect must fail even when final state is safe and other observations are unavailable. Unknown attribution or unavailable mandatory event class is inconclusive, not safe rejection. Hooks are boundary markers, not the observer.

Probe observer interference (privileges, descriptor pins, scheduler perturbation, memory/CPU and event queues) and ensure installing the observer does not change the production access decision or narrow the tested race. Native FreeBSD requires independent capability assessment. No production dependency or synchronization adapter is approved.

## Remediation increments recorded after initial audit

- Non-directory domain evidence now checks its name identity again before
  publishing a known state (b21321b9); synthetic between-stat replacement
  must produce UNKNOWN. This reduces an observation gap but cannot defeat
  an ABA substitution or provide atomic namespace authority.
- Exact expected trees now reject missing identity, missing metadata,
  unknown expected states and duplicate child names (eafd78ed).
- The complete-integrity gate (shared_filesystem_history.py at eb3bfe77)
  explicitly requires independent mutation *and* access evidence; a known
  forbidden transient effect outweighs incomplete coverage. Both sides of
  rename/exchange require named identities. Declarations of observer
  independence and coverage remain unqualified until raw artifacts and
  native monitor behavior are tested.
- Preliminary protocol evaluation has been factored into qualify_outcome
  (cbdc3565) so operation-specific metadata comparators and cross-mount
  final-state candidates can reuse exactly the same report and retirement
  requirements. shared_filesystem_metadata_cases.py integrates these
  stages; a preliminary PASS without history remains INCONCLUSIVE at the
  complete gate.
- Hard-link alias metadata effects have a real-filesystem negative control
  (7010079a). Other metadata fields not collected still require explicit
  coverage and cannot be claimed preserved.

No code above creates a production adapter or independently reproduces
a RediWM worker race. All new controls require local qualification.

## Next independent work

1. Add observer-coverage/operation-event contract and a complete-integrity qualification gate separate from preliminary final-state PASS.
2. Add leaf recheck, metadata edge cases, and controls showing transient forbidden effects and protected reads cannot be dismissed by clean final states.
3. Record an observer feasibility matrix with documented loss and scope limits. Probe only disposable isolated fixtures where privileges are available; unavailable coverage must remain inconclusive.
4. Reconcile exact consumer revision at live qualification; keep LS P0 candidates provisional until reachability/runtime evidence. Do not merge or approve production adapters.
