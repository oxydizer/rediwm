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
