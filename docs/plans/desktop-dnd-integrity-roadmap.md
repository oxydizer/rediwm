# Desktop DnD integrity — living QA roadmap

Checkpoint: 2026-12-04. Repository: oxydizer/rediwm. Branch: `test/desktop-dnd-integrity`. Latest live-tested runner: `80890fa8`; Batch A first run 8/10, both failures classified.

This is the continuation breadcrumb for Handoff D. The original audit contract is [desktop-dnd-integrity.md](desktop-dnd-integrity.md). Independent QA owns tests, fixtures, scripts and evidence only; production fixes belong to the implementation workstreams. Do not merge to master.

## Completed and known failures

| Coverage | Status |
|---|---|
| Source/lifecycle audit and isolated headless harness | Complete |
| Desktop → Files regular file move/copy, directories and valid symlinks | PASS |
| Desktop → Files grouped regular, directory and valid symlink cases | PASS |
| Standalone and grouped dangling symlinks | FAIL: omitted from transfer; grouped job can complete with only regular source |
| Files → Desktop baseline move and Ctrl-copy | FAIL: implicit symlink instead of transfer; original remains |
| Desktop → Files Ctrl press/release without further pointer motion | PASS |
| Files → Desktop Ctrl press/release without further pointer motion | FAIL: implicit symlink both ways, no qualifying job; source preserved |
| Files → Desktop Escape cancellation | PASS: original retained, no destination |
| Desktop → Files Escape, withdrawal and re-entry | PASS |
| Desktop → external reject, copy-only, disconnect, both modifier states | 6/6 PASS |
| Files → external reject, copy-only, disconnect, and withdrawal | 8/8 PASS; no mutation |
| Files → Desktop re-entry via rejecting target | 0/2 PASS; confirmed implicit-symlink defect, no qualifying job |
| Desktop/Files → external move-only and unsupported ASK-only targets | Batch A2: 8/8 PASS; URI receiver only |
| Integrity and action/isolation Python unit suites | 6/6 + 6/6 PASS at last checkpoint |

The initial report of original-file disappearance was corrected: ordinary originals were retained. No actual data loss was established by these runs. Do not conflate observed defects with potential staging or external-source cleanup risks.

## Remaining work, in execution order

### 1. Finish bidirectional negotiation — next task
- [x] Extend and live-test Files → Desktop Ctrl press/release during active drag, without subsequent pointer motion; both reproduce the implicit-link failure (see inbound gesture results).
- [x] Qualify Files → Desktop Escape: PASS, source unchanged and no destination.
- [x] Qualify withdrawal/release over a rejecting target from Files: move and Ctrl-copy both PASS.
- [x] Qualify Files → Desktop re-entry: both FAIL with confirmed implicit-symlink assertion; retain for candidate regression.
- [x] Record baseline failures without relaxing expected move/copy or no-implicit-link assertions.
- [x] Cover move-only and unsupported ASK-only external *receivers*: Batch A2 8/8 PASS, using URI-only target with no source unlink.
- [x] Live-test external *drag sources* → Files and Desktop (copy/move, Escape). Batch A3: 4/6 PASS. External → Files copy, move-only refusal and Escape passed; external → Desktop Escape passed.
- [x] Audit both external → Desktop failures against the production source path. They are not Files-receiver failures: empty Desktop resolves to `.link`, ordinary URI-list drops create symlinks, and the negotiated action is discarded. See [Batch A3 source audit](desktop-dnd-integrity-batch-a3-source-audit.md).
- [ ] Resolve the contract conflict for external COPY → empty Desktop: existing `desktop-dnd.md` specifies a symlink, while integrity QA requires an independent copy. Keep the case red until the product contract is explicit.
- [ ] Fix external MOVE-only → empty Desktop: hover and drop negotiation currently allow fallback from preferred COPY to MOVE, then the worker creates a symlink and reports success. Make empty Desktop COPY-only (no MOVE fallback) and require cancellation/refusal for MOVE-only sources. Confirmed production data-integrity blocker; actual source deletion was not exercised.
- Acceptance: exact negotiated action and intended filesystem outcome, one completed/retired job where required; cancellation preserves originals. A copy-only target must never trigger a move. External fixture is URI-only and does not consume file contents.

### 2. Conflict handling — critical
- [x] Source-audit Files conflict UI and service actions; single-item Batch B1 plan committed.
- [ ] B1.1 Skip, B1.3 Rename and B1.4 Cancel with existing destination entries.
- [ ] B1.2 Replace — BLOCKED: service protocol supports `replace`, but Files conflict UI exposes only Skip, Rename and Cancel. Do not mark Replace qualified until a user-visible action exists or the product explicitly removes it from scope.
- [ ] Mixed conflicts in grouped transfers, including partial outcomes.
- Acceptance: verify each source and destination independently; preserve skipped/untransferred originals and existing destination content unless replacement is authorized; no false success. See [Batch B1 plan](desktop-dnd-integrity-batch-b1-plan.md).

### 3. Special Desktop destinations
- [ ] Home and Desktop folder icons, default move and Ctrl-copy.
- [ ] Trash with and without Ctrl.
- Acceptance: same Files transfer semantics for folders; Trash always trashes; verify payload and restoration metadata, source removal only on successful operation.

### 4. Internal Desktop operations
- [ ] Single and multi-icon repositioning.
- [ ] Single and multi-icon Ctrl-drag duplication.
- Acceptance: reposition changes layout only, not filesystem paths or bytes; duplicates are independent regular files (not hardlinks or implicit symlinks), with correct names and unchanged originals. Capture layout evidence as well as manifests.

### 5. Archive staging lifetime — critical
- [ ] Drag archive entries onto Desktop and other relevant targets.
- [ ] Exercise delayed receiving operation, cancellation and failure.
- [ ] Observe staging ownership/release and cleanup after completion.
- Acceptance: staging remains available for the receiver until it no longer needs it; successful destination contents match the exported entries; cancellation/failure cannot remove unrelated data; eventual cleanup is verified. Potential lifetime race from source audit is not yet a confirmed live defect.

### 6. Failure injection — critical
- [ ] Cross-filesystem moves (verify distinct devices).
- [ ] Unwritable destinations and partial transfer failures.
- [ ] Files service unavailable before submission and disconnected during operation.
- Acceptance: no premature source removal, false completion, unintended overwrite or silent partial success. Distinguish accepted jobs continuing after disconnect from failed submission. Preserve evidence and verify per-item outcomes; do not equate cancellation acknowledgment with rollback.

### 7. Final candidate qualification — critical
- [ ] Coordinate candidate revision with production workstreams.
- [ ] Re-run full matrix, including inbound implicit-link and standalone/grouped dangling-symlink regression cases.
- [ ] Run Python fixture suites, `zig build test-files` and ReleaseSafe variant, `zig build test` and ReleaseSafe variant, `zig build`, `zig build -Doptimize=ReleaseSafe`, and `git diff --check`.
- [ ] Record exact candidate revision, binary identities, all results and unresolved cases; operator live QC before any release recommendation.
- Acceptance: all required cases pass or have explicitly documented blockers; do not declare full qualification while critical cases remain unresolved. QA does not merge production changes.

## Evidence rules and resumption

Use private HOME/XDG/runtime/Desktop/Trash, private D-Bus and disposable fixtures. Never use real user files or stop the real Files service. Keep raw Wayland traces, job events, screenshots, executable hashes, before/after lstat manifests and exact commands. A missing or ambiguous observation is inconclusive, not a pass. Negative job observations are bounded (currently five seconds); do not claim unlimited absence of delayed effects. Correlate service jobs without impersonating submitting clients.

Existing runner: `tests/desktop_dnd_qualification.py`; oracle: `tests/desktop_dnd_integrity.py`; parser/isolation tests: `tests/desktop_dnd_action_tests.py`; external target: `tests/desktop_dnd_target_client.c`. Operator worktree: `~/Projects/rediwm-desktop-dnd-integrity`. Fetch and fast-forward the QA branch before continuing. Existing calibrated Desktop source (1230,48), Files destination (600,400), outside Desktop (1100,300), external target (550,350) apply only to the tested layout; validate hit tests for each new scenario.

## Evidence index

- [Source findings](desktop-dnd-integrity-findings.md)
- [Lifecycle audit](desktop-dnd-integrity-lifecycle.md)
- [Baseline inbound reproduction](desktop-dnd-integrity-reproduction.md)
- [Inbound Ctrl-copy reproduction](desktop-dnd-integrity-files-desktop-copy.md)
- [Outbound qualification](desktop-dnd-integrity-outbound.md)
- [Extended results](desktop-dnd-integrity-extended-results.md)
- [Dangling symlink defect](desktop-dnd-dangling-symlink-defect.md)
- [Grouped results](desktop-dnd-integrity-grouped-results.md)
- [Gesture results](desktop-dnd-integrity-gesture-results.md)
- [Inbound modifier and Escape results](desktop-dnd-integrity-inbound-gesture-results.md)
- [External target results](desktop-dnd-integrity-external-results.md)
- [Batch A first live results](desktop-dnd-integrity-batch-a-results.md)
- [Batch A2 move-only / ASK-only results](desktop-dnd-integrity-batch-a2-results.md)
- [Batch A3 external producer first results](desktop-dnd-integrity-batch-a3-results.md)
- [Batch A3 external Desktop receiver source audit](desktop-dnd-integrity-batch-a3-source-audit.md)
- [Batch B1 single-item conflict qualification plan](desktop-dnd-integrity-batch-b1-plan.md)

Update this roadmap after each qualified batch. Keep detailed results in separate evidence documents. Resume at the first unchecked work package unless a dependency blocks it; record the blocker rather than silently skipping it.
