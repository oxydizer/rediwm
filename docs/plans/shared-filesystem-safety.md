# Shared filesystem safety

Status: Stage 0 — audit and baseline qualification pending.

Master baseline: 4f056053e3f9c5fff859990f8ee75ffa547d774a
Independent QA source: f0d0e1de6cffd0e2713609e5ac02f30a2c356fa5 (test/desktop-dnd-integrity).

The five Desktop DnD test sources are imported unchanged from the QA revision. The existing master IPC helper retains its renderer support and gains the QA optional base_env argument for isolated launches. No production source changes are included.

QA inventory: https://github.com/oxydizer/rediwm/blob/f0d0e1de6cffd0e2713609e5ac02f30a2c356fa5/docs/plans/shared-filesystem-safety-stage0-qa-inventory.md

Historical QA results are not qualification of this baseline. Preserve assertions and record failures, skips and inconclusive cases separately. Do not weaken the independent oracle. QA retains ownership of its test development.

Initial local checks:
- python3 tests/desktop_dnd_integrity.py
- python3 tests/desktop_dnd_action_tests.py
- zig build test-files
- zig build test
- zig build

Live DnD cases require calibrated gestures and the QA evidence protocol. Record exact candidate SHA, binaries, environment, commands, manifests and logs before interpreting results.

Stage 0 will audit existing safety mechanisms before selecting implementation language or API. Mutation freshness and containment remain separate. No production implementation is authorized by this baseline commit.

## Stage 0 — audit ledger (2026-12-06)

### Baseline qualification

Operator tested 70f38682aa48674b7a9e1c7179e565a2ecfb453f: worktree and diff check passed; independent oracle and action tests 6+6 passed; Files 995 passed, 6 skipped; full test suite and default build passed. Skips: four benchmarks and two unavailable locales. ReleaseSafe and live DnD qualification remain pending. Historical QA results are not current baseline results.

### Platform and folder-size findings

Source revision: 70f38682aa48674b7a9e1c7179e565a2ecfb453f. Findings below are source-confirmed limitations, not newly reproduced defects.

| Source | Reuse / extend decision | Evidence and gap |
|---|---|---|
| src/platform/safe_fs.c, safe_fs.h | Reuse kernel mechanisms; extend interface | openat2 BENEATH/NO_SYMLINKS/NO_XDEV for child acquisition; statx required-mask checks; renameat2 NOREPLACE. Root acquisition permits mount transitions. Identity lacks incarnation evidence; equality includes uid and type. Recursive removal requires caller isolation, holds pin and stream descriptors per active directory, depth <=64, cancellation and partial count. Check then unlink is not atomic. FreeBSD returns ENOTSUP. |
| src/platform/dirwalk.zig | Retain buffered reader; extend evidence | Linux getdents64, FreeBSD fdopendir/readdir. Linux statx returned field mask and mount-root attribute support mask unchecked. FreeBSD mount_root=false means unavailable evidence, not verified absence. Null stat result collapses errors. Device encoding differs from libc st_dev. |
| src/platform/mounts.zig | Retain topology support | idOfFd checks MNT_ID availability. Mountinfo snapshot is not mutation authorization. Runtime mount IDs can be reused; lifetime must be explicit. |
| src/platform/watch.zig | Retain event backend; extend registration | Bounded drain, overflow and lost-watch events. Path registration does not bind watch to an acquired descriptor. |
| src/files/sizetree_worker.zig | Retain worker architecture; migrate evidence | Watch registered under service mutex before separate pathname open. Read unlocked, dev/inode checked, no-follow final component only. Watch and read can name different objects. No cancellation check in directory enumeration; child/name scratch scales with width. Reclamation is not a hard peak bound. |
| src/files/mutation_hub.zig | Retain independent freshness mechanism | Publication fencing is complementary to identity and containment. Detailed concurrency audit pending. |

Existing tests: tests/safe_fs.c covers atomic destination exclusion, identity mismatch, cancellation, partial progress, descriptor ownership, depth, symlink and bind-mount rejection. Mount namespace unavailability is a skip. sizetree_worker.zig tests replacement rejection, allocation failure and mutation publication fencing. Preserve these during migration.

### Live Search findings

Inspected revision 78898514 (feature branch, not master; latest copy increment not locally qualified in evidence available to this audit).

| Source | Reuse / extend decision | Evidence and gap |
|---|---|---|
| src/files/io_discovery.zig | Extract/generalize evidence and cursor primitives | One statx call collects basic metadata and optional birth time; validates required mask. fstatat fallback loses birth time and error detail. No mount identity. ctime fallback is change evidence, not stable incarnation. Device encoding must be normalized across platform APIs. Root open protects final component only; descendant openat NOFOLLOW does not enforce mount boundaries or original descendant identity. Separate stat/readlinkat can observe different symlink objects; requires controlled replacement test. |
| src/files/io_transfer_plan.zig | Retain original authorization model | SourcePlan retains expected_incarnation distinct from refreshed metadata. Preflight rejects stale selected sources. Destination resolution/stat is pathname-based and not a durable destination authorization. Parent realpath preserves leaf symlink semantics but is not containment proof. |
| src/files/io_tree.zig | Retain sparse root authorization | root_authorizations map avoids per-descendant optional authorization cost (48 bytes per entry in reported layout). Metadata and authorization must remain distinct. Root authorization is not authorization of each descendant. |
| src/files/io_discovery_executor.zig | Retain cursor/anchor ownership pattern | Ledger-backed leases, bounded dispatch and nonblocking backpressure; original root authorization carried in tasks. Full continuation and descendant validation audit pending. |
| src/files/io_copy.zig | Reuse descriptor authorization pattern | Opened regular-file descriptor checked against expected incarnation before destination work. This does not authorize detach, destination replacement or namespace mutation. |

Existing tests: io_discovery.zig cancellation and stat device identity/birth-time availability; io_transfer_plan.zig retained clipboard identity rejects entire transfer after replacement; io_tree.zig sparse root authorization and entry layout. Preserve exact assertions. No new runtime defect reproduction in this audit.

### Architectural constraints derived so far

- Separate object identity, incarnation evidence, namespace/mount attachment, metadata freshness, original authorization and descriptor ownership.
- Represent unavailable evidence explicitly. Do not equate ctime with birth time or device identity with mount identity.
- Keep read-only acquisition and destructive containment policies distinct. Reuse buffered enumeration and avoid mandatory per-entry descriptor retention or duplicate metadata calls.
- No check-then-mutate sequence may be described as atomic conditional mutation. Atomic destination exclusion is a different guarantee.
- Preserve sparse authorization and bounded resource budgets. Cancellation is not rollback.
- Descriptor-bound watch registration and deterministic replacement barriers require specification and qualification.
- QA D2 (dangling symlink omission) requires leaf-object acquisition without dereferencing its target. D3 (false MOVE completion) remains a consumer completion contract issue. C1 requires product decision.

### Remaining audit work

Inspect full mutation concurrency paths, staging branch, copy/move/detach/delete/archive consumers and current Native Trash policy integration. Revalidate historical QA findings against the candidate baseline. Map confirmed defects and suspected risks to tests. Stage 1 API and language selection remain open. No production changes.

### Staging ownership, admission and cleanup audit

Source: df2e067b72513982c41d11896caf44cd2f8ad55a (feat/files-staging-job-holds; latest mount-evidence increment not locally qualified in available records). Findings apply to this revision, not automatically to master.

| Source | Decision | Evidence / limitation |
|---|---|---|
| io_staging_admission.zig | Retain consumer lifecycle | All-or-nothing bounded reservations, explicit disposal and seal states, independent job holds, allocation-free release/seal/retire. Registry seal requires coordinator to establish absence of ledger holds. Not filesystem containment. |
| io_staging_submit.zig, io_staging_source.zig | Retain staging policy; migrate acquisition | Signed namespace and object lookup, managed copy-only policy, preflight mount table requirement and missing mount ID/root rejection. Snapshot and realpath checks do not authorize later mutations. Recursive alias and execution-time containment remain open. |
| io_staging_fs.zig createNamedForParent/createQuarantine | Fix ownership gaps | Successful mkdirat followed by stat/open/identity failure can leave an object without retained cleanup obligation. Stage creation errdefer only attempts quarantine removal; quarantine creation itself has no retained obligation after mkdirat failure of later steps. Do not blindly unlink an unverified replacement. Source-confirmed failure path; deterministic reproduction pending. |
| io_staging_fs.zig Root.capture/remove | Retain capture strategy; extend evidence | Pinned parent/root/quarantine descriptors; atomic no-replace capture, post-capture verification, restore replacement or preserve in quarantine. Capture can temporarily move a replacement; restoration is not guaranteed. Mode 0700 does not exclude same-uid writers. |
| io_staging_fs.zig removeContents | Migrate removal primitives | Recursive no-follow opens, dev/inode/mount-root checks, verify then unlink. No cancellation parameter or structured partial progress. Descriptor/stack use scales with depth; mount evidence inherits dirwalk limitations. |
| io_operation_executor.zig ArchiveStagingLease.deinit | Fix cleanup ownership | Removal failure is logged, path freed and ledger handle released. This loses retry obligation and pinned evidence. Test-only path deletion fallback is not production qualification. Source-confirmed failure path; deterministic reproduction pending. |
| io_coordinator_resources.zig, io_coordinator_tasks.zig | Retain retryable cleanup lifecycle | Window disposal waits for ledger holds and registry seal; coordinator retains path and handle, transfers ownership to worker, retries failures with capped backoff, rejects mismatched result path. Audit remaining legacy release path, shutdown liveness and admission-before-preflight semantics. |

Preserve existing tests: io_staging_admission.zig admission wins until all reservations released, multi-resource atomicity, capacity exhaustion, allocation failures, cleanup state transitions; io_staging_source.zig alias/selected symlink and missing mount evidence; io_staging_fs.zig captured tree and quarantine removal; io_coordinator_resources.zig prepared window/endpoint holds and queued-loss characterization; io_coordinator_tasks.zig retry, mismatched result, replacement preservation, backlog ownership. The latter contains a test worker gate with atomic started/released flags; this is a useful existing synchronization mechanism, not yet an independent production mutation barrier.

Required ownership invariant: successful creation establishes an obligation that persists through acquisition failure, partial cleanup, cancellation and retry until verified removal or explicit unresolved recovery disposition. Preserve uncertain objects; do not infer identity from names. Resource lifetime and filesystem evidence are separate contracts. A cleanup seal prevents new authorized consumers, not arbitrary external namespace changes.

Candidate QA boundaries: immediately after mkdirat and before acquisition; before/after quarantine capture; after entry verification and before unlink; after cleanup failure before releasing ownership; admission versus seal; consumer completion versus retirement. Hooks must not add production protection. Source-confirmed ownership gaps are P1 recovery defects pending deterministic reproduction; unauthorized mutation or premature cleanup is P0.

### Independent QA coordination

QA accepted the division of responsibilities and proposed test/shared-filesystem-integrity as the continuing independent branch, preserving test/desktop-dnd-integrity as historical evidence. Our workstream retains original Desktop DnD production hardening responsibilities as well as shared architecture. QA owns independent fixtures, negative controls and outcome verification. Reviewed increments will be imported with provenance. Production synchronization adapters await Stage 1 review. Unknown outcomes are not passes. Hooks must not alter authorization, bypass checks, serialize competing operations or conceal residual races. No production implementation changes in this audit increment.

### Destructive execution audit

Source: master baseline 70f38682aa48674b7a9e1c7179e565a2ecfb453f. These are source-confirmed unsafe patterns or limitations; runtime reproduction and complete caller reachability remain pending.

| Source | Decision | Evidence / limitation |
|---|---|---|
| ops.zig copyFileContents/copyRecursive | Migrate legacy helpers | Source open follows symlinks; lstat then opendir permits directory substitution. Error cleanup unlinks destination by path or recursively deletes it without retained identity. |
| ops.zig deleteRecursive/crossDeviceMove/moveItem | Migrate destructive helpers | lstat/opendir and reconstructed child paths can resolve replacements; copy then delete source lacks original authorization binding; cancellation deletes destination by path. No-replace rename protects destination exclusion, not source identity. |
| io_copy.zig | Retain descriptor continuation and publication | O_EXCL creation, descriptor ownership checks, atomic no-replace publication and exchange, no weaker exchange fallback. Baseline source acquisition checks regular type but not original incarnation (feature branch adds this). Destination parent follows symlinks. Replacement opens current destination on retry; original conflict authorization propagation requires further audit. Check then exchange/unlink is not conditional mutation. Cleanup ignores unlink failure. |
| io_detach.zig | Retain source version policy; migrate acquisition and mutation | Parent descriptor, no-follow final stat, kind/dev/inode checks; non-directory size/mtime/ctime checks. Directory timestamps excluded because child removal changes them. Parent final-component protection only, no mount evidence, check/unlink race. |
| io_move.zig | Extend atomic rename boundary | Atomic no-replace for directories and rename-only operations; ordinary file path uses platform renameNoReplace. Source identity binding and platform fallback audit pending. |
| archive_create.zig | Retain traversal and version checks; fix output ownership | Descriptor-relative node traversal, opened version comparison, symlink stat/readlink/stat checks, own-output exclusion. Source parent opened by path. mkstemp error cleanup unlinks unverified pathname; successful return transfers path only. Need retained output identity and publication/cleanup contract. |
| io_operation_executor.zig | Migrate legacy staging cleanup | Baseline ArchiveStagingLease.deinit calls ops.deleteRecursive and ignores errors before releasing ledger. Staging feature branch improves containment but still loses obligation on failure (previous audit). |

Production caller evidence: io_operation_executor.zig baseline archive staging disposal calls legacy deleteRecursive; archive creation invokes createTemporaryFormatWithPassphrase. Do not assume all other legacy helpers are reachable from modern transfer operations until call sites are mapped.

Preserve archive_create_tests.zig ZIP contents, symlink semantics, duplicate roots, destination aliases, cancellation/missing source cleanup, escaping/cyclic symlink rejection, encryption and TAR.GZ tests. io_coordinator_transfer_tests.zig contains an existing io_service_tasks.test_gate for suspended preparation and cancellation; inspect before designing new adapters.

Candidate P0 qualification: replace source between validation and detach; replace destination during conflict suspension and before exchange; replace created output before error cleanup; substitute directory between lstat and opendir. Preserve original, replacement and unrelated sentinel separately. Partial mutation and cleanup failure must not be reported as rollback or safe rejection. No production code changed.

### Conflict authorization continuity audit

Pinned baseline: 70f38682aa48674b7a9e1c7179e565a2ecfb453f. P0 source-confirmed authorization gap; runtime reproduction pending. Historical QA reported Replace unavailable in UI; service capability is not UI reachability qualification.

- app_transfers.zig showConflict/resolveConflict/sendResolution: UI sends conflict ID, action and optional rename path. Standing answers are job-scoped policy. Retain this separation; service should own original filesystem evidence, not trust UI-supplied evidence.
- io_coordinator.zig resolveConflict routes actions to manager. io_manager.zig registerConflict validates work generation and entry, retains paths and kinds, not filesystem identity. FIFO and state checks protect operation identity, not filesystem object identity.
- io_manager.zig replaceConflict validates kinds and operation, sets replace_existing_file=true, consumes conflict and requeues. mergeConflict similarly sets merge_existing_directory=true, including directory move fallback.
- io_operation_executor.zig dispatch constructs io_copy.makeReplacementInput with source/destination paths and token, no original destination identity. io_copy.zig opens current destination and verifies current descriptor/name match. Thus substitution during conflict suspension can silently reauthorize a different object. Atomic exchange does not close check-to-mutation race.
- io_directory.zig merge input includes optional source dev/inode evidence, not original destination identity. Existing directory is acquired with O_PATH|O_DIRECTORY|O_NOFOLLOW; type protection does not bind merge to original directory. Descendant destination anchoring needs separate audit.

Required contract: retain original destination evidence at conflict detection, preserve through suspension, resolution, dispatch and retries. Revalidate namespace relationship and object evidence before use. Changed or unavailable required evidence must reject or require a new conflict decision, not silently refresh authorization. Standing decisions are policy for newly observed conflicts, not authority to bypass revalidation. Retain sparse conflict/operation evidence rather than adding per-entry overhead to all tree entries. No API or storage layout selected.

Preserve existing tests: io_manager_tests.zig global FIFO, unrelated operation progress, merge/replacement operation scope and invalid-kind rejection; io_copy_tests.zig atomic replacement of regular file/empty directory, rejection of nonempty directory, stale completion preserving replacement, discarded replacement restoration; io_directory_tests.zig source replacement rejection, explicit merge preserving directory and refusing symlink. Existing tests do not establish original destination continuity.

Independent QA: suspend after conflict detection, rename original destination A aside, create distinct B at same name, resolve Replace or Merge, verify A/B/source/unrelated sentinel and terminal result independently. Separate suspension-time substitution from post-verification/pre-mutation race. Include unchanged positive control, missing destination, changed parent and standing policy. UI Replace availability must be verified separately; service-level tests can qualify underlying mechanism without claiming UI coverage.

### Platform rename capability audit

Pinned baseline 70f38682aa48674b7a9e1c7179e565a2ecfb453f.

- platform/fs.zig Linux renameNoReplace uses renameat2 NOREPLACE (libc when linked, raw syscall otherwise). No weaker fallback. safe_fs.c provides descriptor-relative Linux variant, validates components and returns errno. Neither conditions mutation on source identity.
- FreeBSD renameNoReplaceAtomic dynamically resolves libc renameat2; absent symbol fails. hasAtomicRenameNoReplace reports symbol availability, not kernel/filesystem qualification. Linux reports true regardless of individual filesystem support.
- FreeBSD ordinary renameNoReplace uses linkat then unlink(source). On failure it unlinks destination without identity verification and ignores rollback failure. Source substitution, destination substitution and partial mutation are P0 risks. EPERM is treated as directory indication, then fstatat destination followed by ordinary rename; any stat failure permits rename, not just ENOENT. A racing empty directory can be replaced. These are source-confirmed unsafe patterns, not reproduced failures.
- io_move.zig uses atomic helper for rename-only and directory moves; ordinary regular/symlink moves use weaker helper. Source lstat type check is not bound to subsequent rename; substitution can invalidate helper selection. ops.zig legacy rename/move also use ordinary helper. Full non-Files caller inventory pending.
- RenameError collapses unsupported capability, missing evidence, ordinary failure and partial mutation into Failed; classify maps only EXIST, ACCES, XDEV explicitly. Do not infer no mutation from error.
- io_copy.zig atomic exchange and no-replace publication are Linux-only in baseline; safe_fs.c FreeBSD containment is ENOTSUP. Preserve fail-closed behavior.

Stage 1 requirement: separate atomic destination exclusion, source authorization, namespace anchoring, exchange, durability and partial mutation. Capability must distinguish API presence from operation support; unsupported required guarantees reject, never silently select weaker semantics. No decision to remove FreeBSD support; qualify a safe backend or explicit unsupported outcome. Preserve fs.zig rename collision/content tests and tests/safe_fs.c descriptor-relative tests. Existing tests/screenshot_save_hook.c is referenced by libc rename path for LD_PRELOAD injection; inspect hook before reuse, raw syscalls are not intercepted by that mechanism.

Independent QA cases: destination creation at publication, source substitution before rename, FreeBSD link/unlink partial failure and rollback substitution, failed destination stat other than ENOENT, absent API and filesystem rejection. Distinguish native FreeBSD runtime qualification from simulated failures on Linux. No production changes or runtime tests in this increment.

### Mutation infrastructure concurrency audit

Pinned baseline 70f38682aa48674b7a9e1c7179e565a2ecfb453f. Retain the existing hub, history and coverage architecture; filesystem evidence and freshness remain separate contracts.

- mutation_history.zig: fixed 128 transitions, eight scopes and 4096 path bytes per transition (512 KiB path storage plus metadata). Owns paths, expires baselines, treats gaps and oversized coverage as unknown. No reader pins history.
- mutation_hub.zig: 64 slots, first 32 precise, eight consumers. Begin/end epochs, generation-checked tokens, pending delivery ownership. No allocation or filesystem I/O under hub mutex. Capacity exhaustion returns ScopeCapacity; producer call-site behavior still requires audit.
- Publication leases release hub mutex but globally block new mutation admission until all leases end. Waiting producers prevent publication barging. Preserve ordering initially; measure lease duration and producer wait latency, including wide-directory reconciliation. Do not extend lease to filesystem I/O, allocation, callbacks or traversal of live filesystem. Existing global admission fence is not a global filesystem execution lock.
- Registered publication checks history and active/owed slots under one lock. Consumer state lock and unchanged baseline are caller obligations. Legacy folder-size worker still uses beginPublication with exact global epoch and delivery synchronization. It prepares reconciliation before lease, publishes under service mutex, releases lease before transferring removed state; parking releases service mutex.
- mutation_coverage.zig: typed entry/directory/subtree dependencies, canonical lexical paths, unknown dominates disjoint unless definite conflict. namespace_verified defaults false; Boolean carries no proof lifetime, mount or alias identity. Shared filesystem evidence should establish comparability; do not set verified from canonical strings alone. No API layout selected.
- Dispatcher snapshots bounded tickets, freezes membership during pass, calls sinks outside hub mutex, retains individual acknowledgement gaps. Failed retention keeps required bit and slot; persistent failure can exhaust capacity. Owner must schedule retries and retain conservative dirty fallback. Callbacks are synchronous and can delay other consumers, though not holding hub mutex. Registration/deregistration requires quiescence; shutdown requires owner to stop/join callers and finish deliveries. Verify owner lifecycle and recovery before consumer migration.
- External writers do not participate in hub leases. Notification backlog, overflow, descriptor/path mismatch and unobserved external mutations remain separate uncertainty; publication grant is not proof of filesystem identity or atomic external snapshot.
- Preserve mutation_hub_tests.zig (16 named tests) and mutation_dispatch_tests.zig (4 named tests): stale tokens/epochs, delayed delivery, bounded degradation, producer waiting and anti-barging, close, history expiry, verified siblings, relocation union, per-consumer frontiers, reentry, registration and fresh baseline dependency checks. Preserve mutation_history.zig and mutation_coverage.zig tests and sizetree_worker.zig stale scan/parked recovery tests.
- Qualification gaps: actual producer/dispatcher owner call-site inventory, failed admission behavior, stalled sink recovery and shutdown, wide-directory publication latency, external notification races, namespace evidence invalidation across alias/mount changes. Source-confirmed design constraints, not newly reproduced runtime defects. No production changes.

### Native Trash policy integration audit

Pinned baseline 70f38682aa48674b7a9e1c7179e565a2ecfb453f. Scope is merged native basic infrastructure and legacy Trash helpers, not the advancing feat/native-trash recovery branch.

- trash_root.c: retain policy for configured trusted root, effective-user ownership, no group/other write, distinct root/files/info identities, same mount, child name-to-descriptor validation. Reuse shared acquisition and comparison; validation does not establish configured root's continued absolute namespace relationship. Per-volume candidate authentication is separate policy.
- trash_empty.c: retain payload-first deletion, metadata O_PATH pin and regular/user-owned/single-link/non-group-other-writable checks, payload absence and metadata version revalidation. safe_fs removal count is collected but not propagated; errno-only result loses partial progress. Same-user check/unlink races remain. directorysizes unlink after complete pass lacks retained identity; cache is disposable but unrelated replacements are not. Enumeration is not a snapshot.
- trash.zig restoreEntry/readInfo: initial payload lstat not retained through ops.moveItem; metadata open follows symlinks, lexical within check not namespace containment. Restore collision naming, metadata parsing and original-path policy remain consumer responsibilities. Legacy move inherits cross-device and platform fallback limitations.
- trash.zig makeParents: mkdir precedes allocation/append of ownership record; failure can leave untracked directory. Rollback rmdir uses path only and can remove replacement empty directory. Reuse owned creation/cleanup contract.
- trash.zig deleteEntry/removeMetadata: legacy recursive deletion treats missing payload as done, then unconditionally unlinks metadata and ignores failure. No original payload/metadata pair authorization. P0 substitution risk; production caller mapping and deterministic reproduction pending.
- trash.zig sweepOrphans: collects names after payload ENOENT, then removes metadata after scan without revalidation of absence or metadata identity. New payload/metadata may appear in interval. P0 source-confirmed unsafe pattern, runtime reproduction pending.
- trash.zig removeDirectorySize: bounded read (16 MiB) and exclusive temp creation, but closes descriptor before ordinary rename; failure cleanup unlinks path without identity check. Concurrent read-modify-write can lose updates. Cache reconciliation policy separate from safe owned publication. listEntries collapses open failure into empty result and ignores readdir error; absence of observation is not empty proof.

Preserve tests/trash_root.c and tests/trash_empty.c (root admission, cancellation, metadata replacement, symlink containment, repeated emptying); trash_tests.zig parsing, restore collisions/dangling links, parent creation/failure, metadata cleanup, batch and orphan behavior. Existing REDIWM_TRASH_TEST_HOOK standalone callback before metadata revalidation is a concrete deterministic fault boundary; preserve independent replacement oracle and do not extend hook to alter authorization.

Stage 1 contract: separate shared evidence/acquisition/traversal/mutation/owned cleanup from Trash layout, naming, metadata pairing, restore policy, volume eligibility, cache and recovery. Sequential payload/metadata changes are not transactions. Report partial progress and preserve metadata when payload removal is uncertain. Test replacement during restore, orphan scan-to-cleanup, parent rollback, metadata acquisition/removal, cache publication and cancellation after partial deletion. Advanced native trash branch and current production caller mapping require follow-up review; no production changes or new runtime qualification.
