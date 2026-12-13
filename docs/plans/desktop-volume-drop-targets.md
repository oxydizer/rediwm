# Desktop mounted volume drop targets

Status: planned; implementation not started.
Base: 23ff0c921d2f8fcbbc27fd652b27cf569dcd99d2.

## Objective
Extend existing Desktop DnD to mounted volume icons. Reuse the folder transfer path, Files I/O service, conflict handling and hover feedback. Do not introduce a separate transfer engine or drag protocol.

## Behavior contract
- Default drop moves; Ctrl at release selects copy. Preserve existing external offer/action negotiation; never silently substitute move for unsupported copy.
- Accept internal Desktop and external file drags onto mounted volumes.
- Volume icons themselves remain virtual: reposition only, no file payload, rename or deletion.
- Preserve Home, Trash, folder and empty Desktop behavior.
- Use existing cross-filesystem move and conflict handling. Reject stale/replaced destinations and report read-only failures without source loss.
- A detached mount must never become an ordinary underlying directory destination.

## Reuse inventory
- `src/desktop/dnd.zig`: existing destination and action classification; currently blocks volumes.
- `src/desktop/app_transfer.zig`: existing internal drop/source collection; currently explicitly blocks volumes.
- `src/desktop/watcher.zig`: existing inbound destination validation and transfer submission.
- `src/desktop/mounted_volumes.zig`: existing Target (mount ID and revision), provider and mount validation.
- `src/desktop/transfers.zig`: existing asynchronous transfer transport; currently serializes destination as a path.
- Files I/O service: existing job admission, execution, conflicts and completion.
- Desktop rendering: existing hover/drop highlighting.

## A — Audit and design closure
Trace internal and external drag paths from hover through release, asynchronous receipt, service admission and filesystem mutation. Identify all classifiers, destination evidence, ownership and cleanup boundaries. Inspect shared filesystem safety work and coordinate reuse with FS. Establish platform support and fail-closed behavior where evidence is unavailable. Record exact implementation seams before production edits.

## B — Destination authorization
Capture mount identity at release and preserve owned evidence through asynchronous admission and execution. Reuse existing Target and shared filesystem safety primitives where appropriate. Distinguish visibility revision from actual mount incarnation. A mount-table check followed by unrestricted path-based mutation is insufficient. Establish a destination authority that cannot redirect writes to an underlying or replacement mount, including during conflict waits and recursive operations. Preserve source safety for cross-filesystem moves and reject unsupported authorization rather than weakening it. Do not invent a competing filesystem authorization mechanism. If shared primitives are unavailable, record the dependency and stop before enabling unsafe drops.

## C — DnD integration
Extend existing classifiers and folder Move/Copy actions to authorized mounted volumes. Use consistent hover and release behavior for internal and external drags. Preserve virtual icon repositioning and mixed-selection protections. Reuse existing error reporting; legacy notification migration is a separate PR. Update existing tests that explicitly require volumes to refuse drops, retaining virtual source protections.

## D — Regression and adversarial tests
- Internal and external Move/Copy; Ctrl changes before release; unsupported copy never becomes move.
- Cross-filesystem moves, read-only destinations, conflicts and source preservation on failure.
- Detach before admission, replacement at same path, detach during execution and conflict waits: no fallback writes or unauthorized source deletion.
- Mixed selections, volume icon repositioning and no virtual file payload.
- Home, Trash, ordinary folders and empty Desktop regression coverage.
- Test authorization ownership and cleanup on rejection, cancellation and completion.

## E — Qualification
Run Debug build and full test suite, Desktop DnD integration and native tests with writable and read-only volumes and cross-filesystem moves. Record platform-specific limitations, any test exceptions and actual results. Open PR after qualification; do not merge without owner approval.

## Completion criteria
Mounted volumes behave like folder drop targets while retaining stronger destination identity guarantees. Maximum reuse, minimum new code, no reduction in filesystem safety.

## Checkpoint
Branch created and initial source inspection complete. Service-side authorization mechanism remains to be audited; no production changes yet.
