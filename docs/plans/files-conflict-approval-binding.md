# Files conflict-approval binding audit

**2026-12-07 · LS workstream · source-level findings, not runtime reproduction**

**Baseline:** `feat/files-live-search-reconciliation` at `439efd55d806f4717920c62247c2dbf859433968`; last owner Debug run: 1,059 passed / 6 skipped / 0 failed. This document does not qualify concurrent hostile-writer behavior. FS owns guarded namespace mutations; QA independently qualifies access and mutation histories.

## Finding and severity

**LS-C01 — P0 candidate: replacement or merge can act on a different object than the one displayed.** An original conflict decision is currently bound to the Manager conflict ID, destination pathname and an observed entry kind, not an original destination object/incarnation and its authorized parent scope. An attacker or concurrent writer can replace the destination after the conflict is observed or after the dialog opens. A later retry may acquire the new object. Existing type checks and retained descriptors in worker operations are insufficient to prove that the new object was authorized by the user. This is a source-level authorization gap, not a demonstrated exploit.

**LS-C02 — P0 candidate: standing Merge approval is reused for later directory conflicts without object-specific evidence.** `Standing.answer` in `app_transfers.zig` categorizes the entire job by `can_merge`; `showConflict` automatically submits the saved action to the next conflict without a fresh dialog. This is intentional Apply to all behavior, but it needs an explicit policy for granting authority over previously unseen destinations. `skip`, `rename`, and `cancel` have different safety implications; do not silently equate these policies.

**LS-C03 — P1: free-name suggestion is not destination reservation.** UI and policy rename use an asynchronous `unique_name` worker. Between suggestion and publication, another item can occupy the suggested name. The worker's no-replace operation must remain mandatory and handle collision without overwriting unrelated data. A suggested name never conveys permission to replace an occupant.

## Verified source path

| Boundary | Current evidence | Missing |
| --- | --- | --- |
| Collision worker | `io_operation_executor.zig:registerCollision` performs a pathname `lstat` and derives `EntryKind` | Original object identity/incarnation, ancestor/mount scope; provenance across subsequent waits |
| Manager | `io_manager.zig:Conflict` and `ConflictView` retain ID, job/operation/entry, paths and kinds | Immutable destination authorization receipt and policy |
| Service reply | `io_coordinator_requests.zig:conflictDetails` returns ID, job, path, `can_merge` | Original destination evidence; explicit evidence availability |
| Dialog | `app_dialogs.zig:openServiceConflictDialog` stores path/job/ID/kind-derived option | Exact approved destination incarnation and parent scope |
| Answer | `app_transfers.zig:resolveConflict` → `createConflictResolution` → `io_coordinator.zig:resolveConflict` | Evidence binding/validation; currently FIFO conflict ID alone, and any window can answer |
| Manager grant | `mergeConflict` sets `merge_existing_directory`; `replaceConflict` sets `replace_existing_file` | Evidence-scoped grant; cannot authorize replacement object |
| Worker retry | `io_directory.zig` checks that an opened merge target is a directory; `io_copy.zig` opens a replacement descriptor and checks name/descriptor continuity | Verification that descriptor is **the approved** object and ancestor/mount authorization remains valid |
| Standing policy | `Standing` stores one answer per job and folder/nonfolder class | Authority scope for future, unseen occupants |

Existing `conflict.id` protects against answering a stale *queue entry*, not against substitution at that entry's pathname. Existing `lstat`, `openat(O_NOFOLLOW)`, descriptor/name checks, `renameat2` and exchange may reduce individual races without constituting a unified approved-object guarantee.

## Required interface contract

1. **Collision evidence:** A worker observes the actual colliding destination object and its parent/namespace scope through FS-approved acquisition. Propagate an immutable object/scope receipt and explicit evidence availability to the Manager. Merely retaining the name, kind, or current `lstat` is insufficient.
2. **Display evidence:** The service reply includes the original collision receipt, or records a deliberate **new observation** before displaying a decision. Distinguish collision-time and display-time observations: if they differ, do not silently use a previous grant. The dialog retains the exact receipt that was displayed.
3. **Decision binding:** A destructive action (`replace`, `merge`, and any `retry` that can mutate an occupant) carries the exact displayed receipt, conflict ID, job/operation generation, target path/scope and action. Check it against the outstanding Manager conflict without refreshing it from the pathname. A stale decision remains unanswered or fails clearly; the user must decide again on fresh evidence.
4. **Worker enforcement:** The eventual worker, not the UI or compositor thread, must re-acquire the target using qualified FS capabilities and prove that it is the approved object within the authorized scope **at the effect boundary**. On unsupported or incomplete mandatory evidence, fail before protected access/effect. A previous check followed by pathname mutation alone is not enough.
5. **Partial execution:** If a mutation has already occurred, preserve actual-effect accounting and cleanup/recovery obligations; never report a clean pre-effect rejection or release holds merely because UI resolution failed.
6. **Apply to all:** Preserve ordinary, non-destructive `skip` and name-exclusion `rename` semantics; a standing destructive grant needs an explicit owner-approved scope and independent QA. Possible disposition: disallow automatic Merge/Replace until per-object approval exists, or implement a qualified policy limiting authorized descendants/objects. Do not silently narrow or broaden current behavior without recording the user-facing change.
7. **Origin and authorization:** Any window currently answers any conflict to support orphan handling. This is a UI routing policy, not destination authorization. A receipt must bind to the actual outstanding conflict and display, not to an assumed same-window identity; Codex's private DnD job-origin association is separate.

## Independent controls and disposition

- **Positive controls:** unchanged file replacement, unchanged directory merge with descendants, ordinary copy, standing Skip and Rename, orphan/conflict-host resolution.
- **Negative controls:** substitute same-kind file/directory after collision, after display and between decision and effect; change parent directory or mount alias; replace symlink with real directory and vice versa; stale/duplicate dialog reply, job/operation generation changes; subsequent different occupant after Apply to all; alternate window and orphan host.
- **Outcome controls:** zero unauthorized access/mutation on pre-effect denial; no overwritten sentinels; accurate partial effects and recovery obligations; bounded retries/no busy loop. QA needs independent access **and** mutation observation; final state alone cannot qualify forbidden transient actions.
- **Current disposition:** LS-C01/LS-C02 open, awaiting FS worker/identity contract, consumer propagation and QA. LS-C03 remains guarded by no-replace worker behavior but needs end-to-end race coverage. The early draft PR must list these open findings and applicable restrictions; no merge or ready-for-review status based solely on Debug tests.

## Implementation order and ownership

LS can independently implement receipt carriage through `ConflictDetails`, dialog and `ConflictResolutionRequest` once FS publishes a stable neutral representation; do not invent a second filesystem authority model in `app_model.zig`. FS owns acquisition, effect-bound validation, parent/mount identity and recovery. QA owns independent hostile-writer qualifications. MOD records any cross-branch ownership and Apply-to-all policy decision. The private Wayland transfer protocol authenticates drag/drop admission, not destination conflict mutation.
