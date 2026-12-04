# Desktop DnD integrity — Batch A3 source audit

Date: 2026-12-04  
QA branch: `test/desktop-dnd-integrity`  
Audited production revision: `406e9f21162ed4304707d4f3566fe49d947c1c25`  
Scope: external Wayland drag producer → compositor Desktop receiver; source inspection correlated with the retained Batch A3 summary.

## Direction correction

The two A3 failures are **external producer → Desktop**, not external producer → Files. The runner constructs `desktop-copy` with destination (600,400), which its hit-test verifies is the Files window; it constructs `files-copy` with destination (1100,300), which its hit-test verifies is empty Desktop. The result table in `desktop-dnd-integrity-batch-a3-results.md` has the correct directions. The earlier handoff prose reversed them.

## Production path

1. `Desktop.dragHover` classifies empty desktop space as destination `.link` and prefers COPY.
2. `Desktop.drop` calls `drop_target.take(...)`. The return value includes both the URI pipe FD and the negotiated action.
3. `Desktop.drop` enqueues a worker `.drop` command with `.path = self.worker.dir`, `.value = ""`, and the FD. **The negotiated `taken.action` is discarded.**
4. In `watcher.zig`, the `.drop` command derives an operation only from `value == "trash"`, `folder` or a `cut\\n` URI-list header, or `value == "paste"`. For an ordinary external URI-list dropped on empty Desktop, operation is null.
5. With operation null, the worker creates a symlink at the Desktop destination for each URI. It submits no Files I/O job.
6. After processing, the worker unconditionally sets `drop_success = true`; the Desktop frame then calls `drop_target.finish(true)`, which sends `dndFinish` to the external source.

Relevant implementation:
- `src/desktop/embedded.zig`: `dragHover` and `drop`; empty space resolves to `.link`, and the negotiated action is not propagated in the worker command.
- `src/desktop_drop.zig`: `Target.take` negotiates and returns `{ fd, action }`; `Target.finish(true)` calls `dndFinish`.
- `src/desktop/watcher.zig`: `.drop` command maps ordinary URI-list/empty-space drops to symlink creation, then reports success.
- `src/desktop/AGENTS.md` and `docs/plans/desktop-dnd.md`: document the existing behavior that a copy drop on empty Desktop space creates a link. This is an explicit current design choice, not an accidental symlink caused by hit-test calibration.

## Findings and classification

### A3 external COPY → empty Desktop

**Observed:** the fixture's COPY action is accepted; Desktop creates an absolute symlink to the source, does not submit a Files job, and finishes the drop successfully.

**Classification:** production behavior matches the current `desktop-dnd.md` statement that a copy drop on empty Desktop makes a link. However, it conflicts with this integrity qualification's stated acceptance contract, which requires an actual independent copy and rejects implicit symlinks. This is a **specification conflict requiring an explicit product decision**, not a harness calibration failure. Keep it red against the QA acceptance contract until the contract is resolved; do not silently relax the assertion.

### A3 external MOVE → empty Desktop

**Observed:** the fixture negotiates MOVE (trace: `source-action 2`, `source-drop 2`), but Desktop discards the negotiated action, follows the same symlink path, and calls `dndFinish` as if the drop succeeded. No Files move job is submitted and the original remains in this fixture.

**Classification:** **confirmed production correctness and data-integrity defect.** A source is entitled to treat successful MOVE completion as permission to remove its original. Since the receiver has only created a symlink and has not moved the payload, a compliant external source could delete the only original. The fixture deliberately does not unlink, so actual deletion/data loss has not been demonstrated; the unsafe completion signal is directly established by source flow and fixture trace.

The receiver must not acknowledge MOVE unless it has completed the negotiated move semantics. The production workstream should either submit a real Files move and finish only after its successful result, or refuse/cancel the MOVE. It must not report success after creating a symlink.

## Harness defect found during audit

In `tests/desktop_dnd_qualification.py`, the expected operation is currently derived as:

```python
move = case.endswith("-move") and not producer
```

For producer-driven cases, this always makes `move` false. Therefore the external MOVE case is incorrectly configured to expect a COPY job. In addition, the producer completion assertion currently requires `source-drop 1` for every producer, even though the MOVE fixture correctly logs `source-drop 2`.

This is a **test-harness defect independent of the production defect**. Correct the expected action from the producer mode and validate the corresponding source action/drop event. Do not weaken the filesystem oracle. After correction, rerun the affected producer cases when the production behavior is ready; preserve the current run as baseline evidence.

The case names are also counterintuitive: `desktop-copy` means external → Files, while `files-copy` means external → Desktop. Rename or annotate these cases in a future harness cleanup, without changing their tested coordinates or evidence.

## Evidence limits

The retained evidence summary establishes:
- Original source remained a regular file (32 bytes; SHA256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`).
- Desktop destination was an absolute symlink to that source.
- COPY source trace: `source-start`, `source-action 1`, `source-drop 1`, `sent-uri`, `source-finished`.
- MOVE source trace: `source-start`, `source-action 2`, `source-drop 2`, `sent-uri`, `source-finished`.
- No qualifying Files job was observed for either Desktop case.

The original per-case evidence directories are operator-local under `/tmp` and are not present in this GitHub audit environment. Do not claim a complete independent log reinspection here. The source-level path explains the reported outcome; preserve the original logs and manifests on the operator machine.

## Required follow-up

1. Keep external COPY → Desktop red until the product contract decides whether empty-space external COPY should create a symlink or an independent copy. Current implementation docs say symlink; the QA contract says copy.
2. Treat external MOVE → Desktop as a production blocker: propagate negotiated action and gate `dndFinish` on the real operation result, or refuse MOVE.
3. Fix the QA harness's producer expected-action derivation and source-drop assertion without weakening integrity checks.
4. Add a regression proving MOVE cannot be acknowledged after symlink creation; a fake source should record whether it is told the drop completed. Do not make the fake source unlink the only test fixture until the non-destructive protocol assertions are established.
5. Continue to Batch B1 only after this investigation is recorded. The production fix can proceed in its own implementation workstream; QA branch remains test/evidence only.
