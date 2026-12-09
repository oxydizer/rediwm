# Recursive search: projected identity and action fencing

Status: audit and implementation plan; not release-qualified.
Branch: feat/files-live-search-reconciliation.
Companion: [Live search reconciliation](files-live-search-reconciliation.md).

## Findings

The authoritative recursive result index and the displayed projection have different lifetimes. app_listing.zig defers dirty projection rebuilds during selection-band interaction. A displayed row can therefore outlive its authoritative incarnation.

Ordinary listing entry_key contains device and inode only. Recursive search now has a separate SearchIncarnation (device, inode, birth time when available, conservative ctime fallback otherwise), introduced in 62773e66 and wired into projection restoration in fe6c4b50. These commits await compilation and regression qualification. Incarnation equality is not a filesystem authorization guarantee.

app_search.zig clearProjectedIdentity currently scans projected rows for each replacement and clears selection, fades, focus, anchor and last-click state. It does not cancel deferred operations. Repeated replacement scans can cost O(N*K). Keep this helper until its safety responsibilities have replacements.

| Component | Observed entry points / exposure | Required follow-up |
|---|---|---|
| app_listing.zig | rebuildView, deferred dirty projection | Authoritative row identity fence |
| app_pointer.zig | drag_ready, cancelDrag, selection band | Cancel stale gestures and validate drag sources and targets |
| app_menu.zig | openMenu, runMenu, dismissMenu | Bind menu to intended selection; dismiss or reject stale actions |
| app_keyboard.zig | selectIndex, bulk selection, keyboard dispatch | Validate selected targets before action |
| app_dialogs.zig | openRenameDialog, openTrashConfirmDialogWithMode, openWithDialog, confirmDialog | Preserve expected identities with captured paths; reject stale confirmation |
| app_fileops.zig | copySelected, cutSelected, executeDeletion, transfer submission | Validate at dispatch; audit clipboard lifetime and worker contracts |
| app_opening.zig | activateSelected, previewSelected, runSelected | Fence activation, preview and execution |

This is an entry-point audit, not a complete call-chain proof. Also inspect app_archive_create, app_archives, app_audio, app_requests, app_io, app_jobs, app_service, tab state and compositor/external drag integration for bypasses. Identify ownership and lifetime of every retained path, row index and operation payload before changing it.

## Safety contract

- A same-path replacement must never inherit selection, focus, a pending click, menu, gesture or deferred destructive action.
- A surviving incarnation should retain selection where appropriate. Birth-time availability changes and ctime fallback changes conservatively invalidate continuity.
- A stale or missing authoritative row fails closed. A multi-target action must not silently operate on a reduced or substituted selection; cancel and require explicit retry.
- Generation and session identity must accompany deferred targets; path and incarnation alone do not authorize a new search session.
- Index checks protect against known reconciliation changes, not unobserved external filesystem mutations or check/use races.
- No synchronous filesystem I/O on the UI thread. No new independent mutation bus. Do not hold a publication lease over filesystem I/O, allocation-heavy work, callbacks or event-loop turns.
- Ordinary listing, archive, Trash and chooser behavior must not regress.

## Implementation sequence

### 1. Authoritative projection fence

Verify the existing projection identity patches and batch-retirement patches compile. Audit result index invariants and root containment. Implement a shared search-only helper comparing session/generation, path, index position, authoritative item and SearchIncarnation. Reject missing, inconsistent or stale rows. Use existing index; no persistent duplicate map. Average O(1) per row, O(K) for K selected targets. Establish a common action entry contract and audit callers before wiring. Do not interpret a failed check as evidence of filesystem absence.

### 2. Pending interaction fencing

Trace pointer press/motion/release, double-click, selection-band completion, context menu opening/dispatch, keyboard shortcuts and compositor drag handoff. Cancel or reject interactions when their intended identities retire; avoid retargeting by reused row index. Use existing cancellation and dismissal helpers with correct ownership cleanup. For multi-selection, validate the complete intended set before dispatch. Avoid unconditional cancellation on unrelated metadata updates where continuity is proven. Keep immediate clearing until all relevant paths are covered.

**Implementation checkpoint.** Files binds a pending recursive-result press to its projected row until release or drag handoff. Projection rebuild cancels the press before reusing row indices. Motion that crosses the drag threshold checks the pressed row and the full selection against the result index. The Wayland client checks again immediately before assembling the URI list. If replacement cleanup clears a selected row, it cancels a pending press or dismisses a file menu before the smaller selection can authorize the original action.

Selection-band motion and completion reject stale targets. Cancellation restores only current rows from the original selection. Keyboard range, bulk selection, and file-menu entry also verify the intended rows. Click suppression and double-click history follow the same incarnation through projection rebuild and clear when that incarnation retires. Rejected interactions use the Files status notice.

The compositor validates the pointer-grab serial in `input/drag.zig`. It receives a Wayland offer with path data and has no search identity to check. For incoming folder drops, Files verifies the hovered search row against the index and rejects a stationary drop if the projection or search generation changed after acceptance. Moving to a new target renews the check. A projection rebuild can conservatively reject a stationary drop even when the folder survived. The check ends at the asynchronous receive boundary. Revalidating the destination and outgoing path payload after handoff belongs to Stage 3.

The directory-replacement regression now checks that retirement clears the pending press, file menu and click state. Debug compilation, the regression suite, and live pointer qualification remain pending at the batch checkpoint.

### 3. Deferred-action ownership and authorization

Trace rename, deletion confirmation, Open With, Properties, archive creation/export, clipboard and drag payloads from capture to execution. Where search owns a deferred target, retain owned path plus expected incarnation and session/generation, with bounded allocation and explicit cleanup on cancel, tab switch and shutdown. Reject stale confirmation atomically for the whole intended set. Audit operation-worker APIs and no-follow identity validation, including source and destination parent dependencies. Do not claim that UI index validation closes the filesystem check/use race. Coordinate worker-side validation and conflict-aware publication with the shared mutation infrastructure workstream; do not duplicate its hub or import unqualified APIs. External clipboard/drag consumers may have path-only protocols; document that boundary and avoid promising identity guarantees beyond RediWM's control.

**Rename and deletion checkpoint.** These dialogs keep the paths they already own and capture the search session, generation and incarnation of each path. The incarnation array has one slot per target, with an upper bound derived from the recursive result budget. A focused row used as a fallback is checked at capture. Confirmation checks every target against the result index before sending a rename request or submitting a deletion job. If any check fails, Files closes the dialog and asks the user to select the items again. Navigation, including a tab switch, closes the captured dialog. Normal close and shutdown release its memory.

The service still receives path-based requests. An unobserved mutation or a replacement after submission can race the service operation. Worker authorization remains a separate dependency. The replacement regression now exercises stale rename and deletion with one surviving target. Debug qualification is pending.

**Open With checkpoint.** The picker keeps search identity alongside its owned launch paths. This covers both explicit Open With and the fallback picker when a search result has no default application. Opening checks the full set before launching an application or saving the default association. The regression covers a picker left open across a search generation change.

**Properties checkpoint.** A recursive search Properties request keeps the ordered paths and incarnation array until the worker replies. Files discards replies after navigation and rejects a reply if any path is missing, out of order, has a different device or inode, or fails the authoritative search check. This matters for grouped reads, which can return only the surviving paths. The dialog takes ownership of the incarnation array after validation. Open and permission changes check the entire captured set again. The existing permission worker checks still apply. Properties replies carry device and inode, so this comparison cannot prove full incarnation when a worker observes inode reuse before search reconciliation. The size walk and path-based operations still depend on worker-side authorization for filesystem races. The reduced-reply test covers rejection before the reply state is taken. Debug qualification is pending.

**Archive creation checkpoint.** Create Archive keeps the search incarnation for each owned source path. Confirmation rejects the whole set before submitting the job if any captured source retires. A filename edit leaves the captured source set intact. Existing archive-member export uses the separately browsed archive namespace and does not consume recursive search rows. Later worker reads of archive creation sources still require worker-side authorization. A regression covers retirement while the creation dialog is open. Debug qualification is pending.

**Transfer destination checkpoint.** A drop onto a recursive search row retains the destination incarnation with its owned path during the Wayland receive and the service canonicalization request. Files checks it after reading the offer and again before transfer submission. Paste into a search folder retains the destination identity from menu dispatch through local paste or the asynchronous clipboard read. Both checks reject navigation, generation changes, and retired destinations. Ordinary folder, pin, Trash and terminal targets continue to use their existing routing. A regression covers retirement during canonicalization. Debug qualification is pending.

**Clipboard and drag sources.** A local clipboard source survives navigation, which is needed to paste into a different folder. The recursive result index does not survive that navigation. Checking the old source against the currently visible index would reject valid pastes. Source validation across navigation needs worker-side checks against the captured path and incarnation. Completed cut moves can remove paths from the retained clipboard, so the associated identities must be retired in the same operation. Wayland URI and GNOME clipboard payloads contain paths and cannot carry this guarantee to other clients. The outgoing drag is checked before handoff. The receiver-side checks above cover the destination. Filesystem races after transfer submission and changes to resolved aliases remain subject to worker authorization.

### 4. Remove repeated projection scans

Once all action paths are fenced, replace per-replacement clearProjectedIdentity scans with bounded invalidation bookkeeping and one projection reconciliation pass. Preserve selection fades, focus, anchor and last-click semantics. Ensure removal, replacement, root restart, parent replacement and allocation failure all invalidate correctly. Keep authoritative transitions short and defer projection sorting/reclamation outside future publication leases. Check memory ceiling behavior: locally detected replacement retirement currently follows admission, which may temporarily retain retired payload and cause conservative truncation; resolve or explicitly qualify this before release.

### 5. Batched qualification

Run git diff --check, zig build test-files, zig build test and zig build in one Debug qualification batch. ReleaseSafe deferred until PR readiness. Dedicated complexity instrumentation is not required; review algorithmic bounds and retain functional regression coverage.

Exercise same-path replacement (including inode reuse), metadata-only update, unavailable birth time, removed descendants, root/session change, selection-band deferred rebuild, stale context menu, pending drag, rename/delete confirmation, multi-target rejection, allocation failure and ordinary listing behavior. Verify no stale action reaches submission and no unintended filesystem mutation occurs using disposable fixtures. Worker-level race qualification remains dependent on the shared mutation contract.

## Exit criteria

All relevant call chains audited; authoritative and deferred fences implemented; no per-replacement projected-row scan on normal path; no UI-thread filesystem work; ownership and cancellation verified; batched tests and interactive safety scenarios pass. Document remaining external protocol limitations and shared-infrastructure dependencies. No merge to master or cross-workstream cherry-pick without explicit coordination.
