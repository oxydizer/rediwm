# Desktop DnD integrity — Batch B1 conflict qualification plan

Date: 2026-12-04  
Branch: `test/desktop-dnd-integrity`  
Scope: single-item Desktop → Files transfers into an existing destination entry. This is the first conflict batch; grouped and mixed conflicts remain out of scope until the single-item cases are qualified.

## Existing behavior confirmed by source

- Desktop → Files ordinary drag submits a move through the Files I/O service.
- The Files window owns conflict presentation and answers the service conflict.
- Service conflict actions include `replace`, `skip`, `rename`, and `cancel` (plus `retry` and `merge`).
- The Files service-conflict dialog currently exposes Skip, Rename and Cancel; its keyboard accelerators are Alt+S, Alt+R and Alt+C. Escape also resolves Cancel.
- The dialog does **not** expose Replace. The UI-side `app_dialogs.ConflictAction` has no replace variant, and `resolveConflictDialog` cannot send `io_service.ConflictAction.replace`. The service's replace capability therefore cannot be exercised through the current Files UI. Track Replace as a product/UI gap; do not claim it passed.

## Test fixture

Each case must run in its own isolated private compositor, HOME, XDG, runtime, Desktop, Files directory, Trash and D-Bus session. Use a regular source file and a pre-existing regular destination file with the same basename but different bytes and hashes.

Record before and after using `lstat`-based manifests, including:
- source path, type, size, mode, device, inode and SHA256;
- destination path, type, size, mode, device, inode and SHA256;
- all sibling entries in the destination directory;
- Files I/O job ID, terminal state, error/result details and conflict resolution event;
- conflict dialog appearance and selected action;
- exact compositor/Files binary identities and source revision.

No real user paths, services or files.

## Single-item cases

### B1.1 — Skip

- Start a normal Desktop → Files move with a same-name destination.
- Wait for the Files service conflict dialog; do not infer it from a timeout or a disappearing cursor.
- Resolve with Alt+S.
- Require the source to remain a regular file with its original bytes.
- Require the pre-existing destination to remain byte-for-byte and inode-identical.
- Require no extra destination entry or symlink.
- Record the job's terminal state and per-item result. A closed dialog alone is not success.

### B1.2 — Replace (blocked by UI)

- The current Files conflict dialog has no Replace control or keyboard action.
- Do not substitute Skip, Rename, or Cancel.
- Record the absence as an implementation gap. A separate service-level replace test may be added only if it can be exercised without bypassing the user-visible dialog contract; it does not qualify the Desktop drag workflow.

### B1.3 — Rename

- Start the same normal Desktop → Files move with a same-name destination.
- Resolve with Alt+R.
- Wait for the rename path resolution and terminal job state.
- Require the original destination to remain byte-for-byte and inode-identical.
- Require a distinct collision-safe destination name containing the complete source payload as a regular independent file.
- Require the source to be removed only after the move succeeds.
- Require no implicit symlink or hardlink.

### B1.4 — Cancel

- Start the same normal Desktop → Files move with a same-name destination.
- Resolve with Alt+C (also cover Escape in a separate case if needed).
- Require the source and existing destination to remain unchanged.
- Require no new destination entry, symlink or hardlink.
- Record whether the job becomes cancelled or another documented terminal state; do not infer cancellation solely from the dialog closing.

## Harness implementation notes

The existing `tests/desktop_dnd_qualification.py` already creates isolated source/destination directories, launches the compositor and Files, records job events and preserves manifests. Extend it rather than creating a second filesystem engine.

Required harness additions:
1. An explicit conflict fixture option that creates the destination collision before Files starts, with content distinct from the source.
2. A conflict action option for Skip, Rename and Cancel.
3. Wait for the Files conflict log/event before sending Alt+S / Alt+R / Alt+C.
4. Continue observing the same Files I/O job through its terminal state after the answer.
5. Add per-action manifest assertions; do not reuse the ordinary no-conflict `verify_transfer` oracle unchanged.
6. Keep the evidence directory even when the dialog does not appear, the action cannot be sent, or the job outcome is ambiguous.

The harness must not inject a Replace action directly into the service and label it as a UI qualification.

## Acceptance and sequencing

- Run B1.1 Skip, B1.3 Rename and B1.4 Cancel as isolated single-item cases first.
- B1.2 Replace remains BLOCKED until Files exposes a user-visible Replace action or the product explicitly decides not to offer replacement.
- Only after the single-item cases pass should grouped mixed-conflict cases be added.
- Every result must independently verify source and destination content and job state. Missing observations are inconclusive, never PASS.
