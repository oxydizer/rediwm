# Live Search — authorization reachability and interim restriction proposals

Date: 2026-12-07
Branch: `feat/files-live-search-reconciliation`
Source baseline: `1d6ff50a9189002a69dc6b90fe23feb712026b9d`
Status: consumer policy proposal, not an approved restriction or release qualification.

## Qualification evidence and limits

Owner-reported Debug and ReleaseSafe `zig build test-files`: 1,047 passed, 6 skipped, zero failures each; production `zig build` and `git diff --check` succeeded at 1d6ff50a. These results qualify the positive symlink-copy and directory change-time characterization regressions on that system. They do not establish absence of unauthorized concurrent access/mutations, atomic identity-conditional effects or cross-platform capability. QA owns independent adversarial verdicts.

This matrix maps source-level reachable effects and proposed fail-before-execution policy. It does not assert a confirmed exploit or universal unsupported capability. Backend ability and simultaneous external mutation are distinct conditions. No runtime restriction is introduced.

## Verified source dispatch and decision chain

1. `io_manager.zig:1948–1970` rebuilds descendant source paths from root path plus relative entry. `io_operation_executor.zig:460–620` prepares create-directory, file/symlink copy, move and detach by pathname. Only explicitly selected roots have `rootExpectedIncarnation` attached. A retained discovery cursor does not pin later worker path acquisitions.
2. `io_operation_executor.zig:1051–1070` dispatches workers. `io_manager.zig:2826–2862` converts cross-device file/symlink move into copy and detach; directory fallback is distinct. Thus ordinary transfers and selected-search actions share effects. Root incarnation checks constrain only some root actions.
3. Collision completion calls `registerCollision` (`io_operation_executor.zig:1412–1460`): coordinator `lstat` captures destination kind only, stored with paths in `io_manager.Conflict` (`io_manager.zig:15–36,2882–2932`). `replaceConflict` and `mergeConflict` at 3001–3074 retain Boolean permission, not displayed/approved object evidence. Subsequent worker resolves the current pathname.
4. `io_directory.zig:394–460` creates, merges and records directories; post-mkdir observation may capture a substituted object, failure cleanup uses `unlinkat`, and `removeCreatedDirectory` at 263–283 discards results without comparing recorded identity. `io_symlink.zig:213–282` observes post-`symlinkat`; later check-before-unlink does not establish atomic conditional removal.
5. `io_copy.zig:550–670` publishes staging with NOREPLACE and uses exchange/reverse exchange for approved replacement and rollback. Name-vs-descriptor guards precede effects but are not atomic with them. `io_copy.discard/complete:1085–1217`, `io_directory.discard:475–492` and `io_symlink.discard:286–303` can perform mutation from executor callbacks. `Runtime.cancelJob:290–297` calls executor cancellation; payload disposal cannot erase side effects.
6. `io_move.zig:86–145` checks source then pathname-renames, not as one conditional operation. Native FreeBSD fallback needs qualification. `io_detach.zig:105–166` checks incarnation/metadata before pathname unlink. Directory ctime is excluded from ordinary metadata checks but still used as fallback incarnation.
7. `io_operation_executor.zig:622–649` packages directory finalization by destination pathname and device/inode/mode. `io_finalize.zig:153–215` opens components without symlink following and chmods a pinned descriptor but does not prove original ancestry, stable incarnation, or field-specific authorization; deferred filesystem sync reopens a path with weaker controls.

## Consumer reachability and proposed interim fail-closed gates

| Finding | Reachable effects | Proposed gate before dispatch | Restoration evidence |
|---|---|---|---|
| **LS-A01** directory cleanup | Stale result, failed sync or allocation after `mkdirat` can trigger name-based `unlinkat` and remove a replacement | Reject directory creation that cannot guarantee creation/recovery ownership; no post-effect failure alone counts as safe rejection | S06 owned creation, guarded cleanup and QA failure/cancellation history |
| **LS-A02** conflict authorization | `replaceConflict` can replace file/empty directory; `mergeConflict` can enter a changed destination directory | Reject Replace/Merge before consuming decision if displayed destination identity/scope cannot be maintained through effects | Stage 1C.3 evidence-bound approval and qualified effect; QA substitution tests |
| **LS-A03** ownership acquisition | `symlinkat`/`mkdirat` followed by `fstatat` can record substituted entry as owned | Reject affected symlink/directory creation at job admission absent qualified S06 ownership; no post-create stat as proof | Creation receipt, recovery obligation, independent operation history |
| **LS-A04** rename fallback | Regular file/symlink move uses `renameNoReplace`; directory and rename-only use atomic helper; source replacement remains possible | Reject rename/move before effect where conditional source authority or destination exclusion is unavailable; no weaker fallback | Native Linux/FreeBSD capability, QA source/destination history, approved move policy |
| **LS-A05** staging, publication, replacement | Staging name may change before NOREPLACE publication; exchange/rollback affects two objects | Reject publication/replacement/cleanup if source staging and target authorization cannot be enforced through whole effect | S05/S06 cross-object guards, recovery and QA both operands |
| **LS-A06** descendant authority | Recursive discovery children later acquired by reconstructed absolute path without retained ancestor/child authorization | Reject protected child read or mutation before acquisition without authorized root ancestry, mount scope and admitted-child identity | S03/1C.2 source/child and relocation evidence; owner decision on dynamic membership |
| **LS-A07** directory ctime | Authorized child removal changes fallback ctime; same directory may fail source detachment | Preserve original evidence, reject directory detachment if no qualified alternative; never refresh selected authorization or ignore ctime | Native unavailable-birthtime control, live identity and namespace continuity |
| **LS-A08** metadata/durability | Finalization chmods reopened pinned directory; deferred sync path may now identify another object | Reject finalization or durability success where target scope, incarnation or field authority is missing; preserve merged metadata by default | Field-specific policy, approved target/sync identity, QA metadata/access history |
| **LS-A09** cancellation/recovery | Stale/discard/completion callbacks may unlink, exchange or sync after cancellation; partial effects can survive payload disposal | Reject admission when required recovery cannot be owned/guarded; on cancellation preserve effects and unresolved obligations, move blocking cleanup to workers | Stage 1B durable ownership, bounded queues and QA independent observation |

## Proposed user-visible outcomes and approval boundary

- Admission rejection must occur **before** any effect that may create an unrecoverable obligation. A refusal after publication is not an interim safety guarantee. Report **unsupported safety guarantee**, preserve source and explain the operation was not performed when rejection genuinely precedes any effect.
- Distinguish stale selected item, destination changed/re-prompt, scope changed, partial transfer/recovery pending, unsupported capability and incomplete metadata/durability. Cancellation is not rollback.
- Copy must not access a substituted source's protected contents; Move additionally needs authorized source detachment. Recursive descendants need their own admission policy. These operations share a worker engine with ordinary Files transfers: apply operation/scope-specific gates, not a blanket limitation on search results.
- Positive authorized operations remain allowed only when relevant required properties are qualified; the passing tests are not concurrent-adversary qualification. No silently downgraded copy/move semantics.
- No production restriction is approved by this document. Consumer UX/availability choices needing owner decision: dynamic descendant membership, relocation, standing conflict answers, type-changing replacement, metadata fidelity and availability on weak backends.

## Dependencies and evidence

1. **FS** specifies S03/S05/S06 and Stage 1B capability predicates, distinguishing unsupported from unknown; LS does not introduce competing platform primitives.
2. **QA** independently verifies unauthorized access without mutation, operation history including transient effects, both exchange operands, metadata causation and recovery obligations. Namespace-only observation is insufficient.
3. **LS** will refine the consumer/API entry-point inventory against current master, propose narrow rejection boundaries and track user-visible outcomes. Actual restriction implementation requires owner approval and compatible shared enforcement.
4. No merge until mandatory guarantees are qualified or affected operations are explicitly restricted, owner-approved and independently tested.

## Restart checkpoint

Last qualified code `1d6ff50a`; this document is the next non-runtime increment. Continue consumer and service entry-point reachability, policy classification, and compare proposed gates with FS Stage 1D.6 and QA coverage. No production restriction or merge without owner approval.


## Increment 2 — exact Files admission and conflict-response inventory

Source inspected on `feat/files-live-search-reconciliation` after the preceding matrix; no local execution or new code.

- **Job admission:** `io_coordinator.zig:428–505` routes `submit_job` and creates an immediately visible planning job, then queues a `prepare_transfer` task. Any future pre-effect rejection must preserve the service's submit-tag/failure-record lifecycle and occur before an effectful transfer graph can execute. Validation belongs in the worker's `io_transfer_plan.prepare` or a qualified worker admission phase, not synchronous coordinator filesystem access.
- **Original selected authority:** `io_service_commands.zig:49–75` gives each `TransferSource` an optional `expected_incarnation`. `io_transfer_plan.zig:105–143` performs `lstat` and conditional `inspectStatAt`, compares original incarnation and current inode/ctime, then retains original expected evidence rather than refreshing it; `io_coordinator_tasks.zig:292–390` attaches this to each Manager root. Sources without explicit search authorization still use the shared engine but must not be described as selected-search-authorized. The old scanner is not a general descendant authorization grant.
- **Planning-time access:** `io_transfer_plan.zig:61–221` performs `stat` on destination, possible `realpath` on destination/parent, `lstat` of source, and `readlink` for symlink before the worker's final effect. For a selected source, `lstat` and optional `readlink` can occur before or separately from the final original-incarnation comparison. Therefore a gate only at `applyTransferPlan` or worker dispatch is **too late** to enforce LS-A06's no-unauthorized-protected-access claim. Future design must distinguish minimally permitted identity acquisition from protected symlink-target reads and content access, and bind a qualified original authorization before those accesses. This is a source-level sequencing observation, not a reproduced unauthorized read.
- **Graph selection:** `io_coordinator_tasks.zig:292–390`: same-device directory move uses `move_entry` when `hasAtomicRenameNoReplace`, otherwise directories use recursive discovery/create/detach. Files and symlinks use direct move on same device or copy/detach otherwise. `create_destination` builds `create_transfer_destination` with a dependency edge. Copy adds deferred finalization, while move normally syncs effects per entry. This is a more exact gate map than applying all source operations to every submitted job.
- **Conflict response:** `io_coordinator.zig:647–678` routes `retry`, `replace`, `merge`, `rename`, `skip`, `cancel` straight to Manager; comments state any window can resolve the current queue head. `io_coordinator_policy.zig:62–127` supports automatic **skip, cancel, rename** but **not** standing replace/merge. Automatic rename uses a worker-selected unique name, then Manager's path override. Consequently LS-A02 Replace/Merge requires interactive decision binding, while LS-A06 rename/descendant scope affects both interactive and automatic rename policies. A mitigation must not assume disabling automatic replace/merge would close any existing path.
- **Early operation effects:** `io_operation_executor.zig:1051–1070` dispatches `create_transfer_destination` as well as directory/symlink/file creates. A future restriction must reserve worst-case recovery before the first dependent worker op, including group destination creation, rather than merely checking `copy_file` dispatch.

### Refined fail-before-effect points

| Phase | Allowed narrow gate | Must not defer until |
|---|---|---|
| Submit worker plan | Verify original selected authority, authorized root/destination scope, type and backend capability before protected target read; abort entire unsafe plan with explicit rejection | `applyTransferPlan` if planner already read protected content or link target |
| Graph admission | Compute operation classes (same-device move, recursive copy/move, symlink copy, conflict-capable destination, group mkdir, finalization, detach), reserve recovery and required capability, fail planning job before `queueJobWithDiscoveryRoots` | First worker operation or partial directory creation |
| Discovery child admission | Establish original root ancestry and child's allowed dynamic/snapshot membership before child content/link access; block dependent mutation if evidence changes | Worker post-read or later source deletion |
| Conflict prompt/response | Capture displayed object and scope in worker, bind decision identifier and type; reject changed/unknown evidence before consuming Replace/Merge | Exchange/merge execution; post-mutation rollback cannot substitute |
| Rename policy and overrides | Validate resolved destination parent/ancestry and all descendant mapping while still waiting; reauthorize new scope without refreshing original source identity | Requeued child execution under unqualified new path |
| Cancel/stale results | Move blocking cleanup to owned recovery worker and preserve unresolved obligations, including source and destination actual effects | Payload discard/completion that performs mutations synchronously |

**Additional QA request (not an implementation blocker):** include selected-symlink `readlink` timing and source-parent resolution in access-history coverage. Current `io_transfer_plan` planner checks a selected symlink's original incarnation but obtains a target via the earlier `source_z` pathname; even matched incarnation at an earlier observation cannot itself establish that the later target read belongs to the same object.

**Shared design alignment:** FS Stage 1D.6 capability matrix and Stage 1F notification recovery match the above effect classes. Watch/hub invalidation is freshness evidence only, not authorization or history. A precise consumer gate will need separate capability predicates for protected planning access, selected-root/child scope, each namespace effect and recovery. No blanket search-result restriction follows merely from a known gap.

Next authorized action: compare master admission/plan differences and refine the remaining service/API entry points and user-visible rejection mapping. No restriction implemented or approved; merge remains blocked.


## Increment 3 — master comparison and authorization delta

`compare_commits(master, feat/files-live-search-reconciliation)` at review time: feature branch 296 ahead / 6 behind. Current master `io_transfer_plan.zig` has 269 lines versus 332 on feature; the feature adds 63 lines, including `TransferSource.expected_incarnation` propagation, original-incarnation comparison and tests. `io_coordinator_tasks.zig` adds 2 lines attaching root authorization; `io_service_commands.zig` adds 1 field. No unreviewed merge was performed.

**Consequences:** the live-search authorization additions are feature-specific, not inherited by current master. The generic Files transfer planner on master retains pathname-based lstat/readlink acquisition; the feature's selected-source checks narrow stale-root exposure without establishing continuity across the actual read/mutation. Stage 1A master review must not assume selected search authority is present for generic transfers or already merged. The service `handleSubmit` architecture remains the same shape, but FS must independently verify any differences from latest master before implementing shared guards.

**Release posture:** remain on production feature branch, do not merge or rebase without deliberate reconciliation and full qualification. A restriction added only to a selected-search UI action would not protect other Files consumers sharing the Manager/executor. Admission must distinguish explicit search authority from ordinary transfer policy; the latter needs its own original-authority model and owner-approved scope.

**Checkpoint:** next audit step traces specific UI/service action submit sites and existing rejection codes. Refine policy map, rather than implementing restrictions without owner approval.


## Increment 4 — UI, endpoint and rejection propagation

Inspected feature-branch sources; no runtime change.

- app_transfers.zig:77–145: submitLocalPaste carries clipboard_incarnations into SubmitOptions and copies them into each TransferSource. submitTransfer, submitFolderMove and submitPasteIntoFolder do not themselves supply incarnations. This is a distinction between entry points, not proof that their callers expose a search selection. Audit callers before declaring bypasses.
- io_endpoint.zig:598–612: copy/move/duplicate construct path-only transfer payloads; trash/delete use separate deletion payloads. Endpoint conflict policy is retained. Do not invent selected-search authority for endpoint paths; ordinary transfer authorization is a separate policy.
- io_coordinator.zig:516–546: failSubmit/endPlanningJob convert errors to bounded record.error_code and retire the record. io_coordinator_codes.zig maps StaleTransferSource to other (255), not a distinct code. app_transfers.zig:233–278 renders generic failure for this code. io_endpoint_wire.zig:464–480 emits both numeric code and enum name, so additive codes require wire compatibility review.
- io_job_table.zig retains bounded outcome records (64 live jobs, 16 outcome slots per window, 64 tombstones). These records describe job lifecycle, not independent evidence of actual effects or recovery ownership.
- app_transfers.finish clears cut clipboard paths only on completed move and matching clipboard revision; cancellation displays a generic cancelled notice. Preserve that clipboard rule, but distinguish partial effects/recovery from pre-effect rejection. Do not automatically reauthorize stale clipboard paths.

### Proposed reporting contract

| Outcome | Required meaning |
|---|---|
| stale source | Original selected identity no longer matches; reselect, never silently refresh authority |
| unsupported safety capability | Required guard unavailable or unqualified; no dependent effect dispatched |
| changed conflict | Prior approval no longer valid; new evidence and decision required |
| partial move/copy | Some authorized effects occurred; do not imply rollback |
| unresolved recovery | Retained obligation remains; do not discharge merely on job retirement |
| incomplete durability/metadata | Required fidelity or persistence not established |

A dedicated stale-source rejection code and localized notice are a narrow reporting improvement, independent of new shared guards. Do not overload atomic_rename_unavailable: destination exclusion and conditional source mutation are different claims. Preserve existing numeric values and distinguish planning rejection from worker failure. No new code numbers or UI strings selected yet. Future tests must cover planning rejection, worker failure, terminal record, endpoint serialization, clipboard preservation and cancellation with partial effects.

Next: trace callers of path-only submission APIs, including drag/drop and folder paste, and selected-search action restrictions. Review deletion/open action paths separately. No production changes or tests in this increment.


## Increment 5 — Drag source authorization boundary

At dfc82a0f, client_dnd.zig startFileDrag checks pendingFilePressCurrent, then collects selected nonmissing paths. startFileDragPaths encodes a URI list and advertises text/uri-list and application/x-rediwm-file-transfer. Neither carries the original search incarnation. The native MIME marker identifies transfer intent, not authenticated source authority. A receiver must not infer authorization from that marker. Source lifecycle is owned by ClipboardSource and client_clipboard.zig; cancellation and finish release that object.

The receiving client collects paths, canonicalizes source and parent spellings, filters the list and submits a path-only source request. Destination evidence added in 26c82300 does not repair this source gap. The same-window case must not be assumed to cover other windows, Desktop, or external clients.

Required design: capture an ordered immutable source path/incarnation set at drag initiation, bind it to the actual transfer session, preserve it through asynchronous receive and filtering, and attach each surviving identity to TransferSource. Reject mismatched or missing evidence for a transfer known to originate from an authorized search selection; never silently downgrade that transfer to path-only. Ordinary external URI-list transfers retain their separate path-based contract. Do not treat arbitrary MIME data as authenticated authority. Source and destination evidence are independent. A cross-process protocol or service-owned capability requires review of compositor routing, lifetime, replay, cancellation and Desktop interoperability before implementation. External consumers cannot be assumed to enforce Files authorization; any restriction on export or move requires explicit policy disposition.

This is source inspection, not runtime reproduction or qualification.
