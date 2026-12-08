# Shared filesystem safety

Status: Stage 0 — initial source survey consolidated; targeted audit follow-ups and runtime qualification pending. Stage 1 normative draft awaiting consumer and independent QA review.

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

## Stage 0 — consolidated audit and Stage 1 entry criteria

Consolidation of the nine preceding subsystem audits. This closes the planned initial source-survey increment, not all audit follow-ups or runtime qualification. Preserve the detailed ledger and pinned revisions as evidence. The baseline 70f38682 passed operator Debug tests/build and 12 independent oracle/action tests; ReleaseSafe and live DnD remain pending. Feature-branch observations are not master qualification.

### Risk register

| ID | Risk | Priority | Evidence and independent qualification |
|---|---|---|---|
| R01 | Original authorization lost across suspension/retry | P0 | Conflict Replace/Merge flags omit original destination identity; source authorization gaps in legacy move/detach/restore. Substitute original A with B while suspended, preserve both and unrelated sentinel. |
| R02 | Namespace substitution and boundary escape | P0 | Final-component-only opens, mount evidence gaps, path/watch mismatch, legacy recursive resolution. Replace ancestor, symlink, bind mount, unavailable identity; independently verify fixture and actual targets. |
| R03 | Unauthorized mutation or rollback | P0 | Check/unlink and check/exchange residual windows, path-only cleanup, orphan metadata sweep, FreeBSD fallbacks. Inject before mutation and rollback; inspect original/replacement/unrelated objects and partial outcomes. |
| R04 | Premature staging cleanup | P0 | Historical QA concern, not newly reproduced; staging registry/ledger protections exist. Suspend consumer, disconnect producer, race admission/seal, cancel and retire; verify payload survives until authorized completion. |
| R05 | Silent weaker platform guarantee | P0 | FreeBSD link/unlink and stat/rename fallbacks, capability detection limits, unavailable mount attributes. Native platform qualification and simulated unsupported/failure paths kept distinct. |
| R06 | Lost ownership and recovery obligations | P1 | Staging mkdir/acquisition failure, archive lease cleanup failure, restore parent allocation failure, ignored cleanup errors. Inject after creation and during partial cleanup; require retained obligation or explicit unresolved recovery. |
| R07 | Stale observation publication | P1 | Watch/acquisition mismatch, external notification uncertainty, namespace_verified Boolean without proof lifetime. Exercise overflow, backlog, alias changes, stale baseline and disjoint control. |
| R08 | Resource exhaustion and liveness | P1 | Wide-directory scratch, recursive descriptor/stack growth, global publication admission fence, stalled sink and cleanup retries. Measure budgets, cancellation, producer latency, shutdown and backpressure. |

Priority is impact-based: unauthorized mutation, data loss or premature destructive cleanup is P0 regardless of category. Source-confirmed unsafe patterns, historical reproduced defects, suspected risks and candidate runtime results remain distinct. Do not count these eight classes as eight reproduced defects.

### Unified requirements matrix

| Requirement | Reuse candidate | Acceptance evidence |
|---|---|---|
| S01 Original authorization remains immutable until explicit new authorization | io_transfer_plan, sparse io_tree root authorization | R01 replacement during conflict, dispatch and retry; unchanged positive control |
| S02 Explicit object, incarnation, namespace, mount and freshness evidence | safe_fs, io_discovery, dirwalk, mounts | R01/R02 missing birthtime, inode reuse, device encoding, mount alias, evidence lifetime |
| S03 Descriptor-relative acquisition with explicit containment policy | safe_fs openat2, io_discovery anchors | R02 ancestor/leaf replacement, dangling links, mount boundaries, unsupported capabilities |
| S04 Bounded cancellable resumable traversal | dirwalk, discovery cursors, safe_fs removal | R02/R08 depth/width/fd/memory budgets, cancellation, resumed evidence checks |
| S05 Guarded mutation and atomic publication with precise kernel guarantees | safe_fs rename, platform/fs, io_copy exchange | R03/R05 source/destination substitution, no-replace, partial mutation and rollback; no claim of atomic conditional identity |
| S06 Owned creation and cleanup obligation | staging quarantine, coordinator retry, ledger | R03/R04/R06 creation failure, ownership transfer, consumer completion, partial cleanup and recovery |
| S07 Structured outcomes and explicit capabilities | safe_fs errno and partial count as starting point | R03/R05/R06 distinguish rejection, authorized success, unauthorized mutation, partial mutation, unknown; unknown never passes |
| S08 Descriptor-bound notification evidence and freshness integration | watch, mutation hub/history/coverage | R07 external events, registration mismatch, overflow, acknowledgement gaps, alias invalidation |
| S09 Bounded concurrency and resource ownership | hub leases, bounded dispatch, sparse authorization | R08 no filesystem I/O under hub/service admission locks; measure existing global admission fence before finer granularity |
| S10 Independent deterministic verification | QA harness, trash metadata hook, worker gates | All risks: suspend/mutate/resume without altering authorization or closing race; independent manifests, identity, content and negative controls |

### Architecture and migration dependencies

Shared consumer-neutral mechanisms under src/platform; consumer policy and job/resource lifecycle stay with consumers. Mutation infrastructure remains independent and complementary. Reuse existing backends and protections; no universal filesystem engine, language choice or API layout selected. Linux and FreeBSD expose qualified capabilities, not silently weaker equivalent semantics.

Stage 1 specifies evidence lifetime, authorization continuity, ownership transfer, outcomes, resource budgets, capability contract, kernel guarantees versus residual races, and independent injection boundaries. QA and consumers review before production implementation. Stages 2–5 follow existing roadmap: identity/mount evidence, acquisition/traversal, guarded mutation/owned cleanup, notification/freshness integration. Stage 6 adversarial/performance/platform qualification; Stage 7 incremental consumer migration with repeat QA. Staging is first integration consumer; retain existing checks until equivalent or stronger replacements qualify. Migration order after staging is subject to dependency and risk review, not fixed here.

### Qualification and unresolved decisions

- Preserve exact imported QA blobs and all regression suites named in the ledger. Historical D1/D2/D3/L1 and C1 remain historical; revalidate against exact candidate. C1 external COPY semantics requires product decision; shared safety cannot resolve it. D3 completion semantics and UI Replace availability require consumer qualification.
- Pending targeted audits: current production caller reachability (legacy ops, Trash and non-Files rename), discovery continuation/descendant authorization, staging admission-before-preflight/shutdown/recovery, mutation producer admission/dispatcher lifecycle, advanced Native Trash branch, recursive alias handling. Track as explicit Stage 1 inputs or pre-migration blockers, not silently closed.
- Pending runtime evidence: baseline ReleaseSafe/live DnD, feature-branch latest increments, deterministic reproduction of source-confirmed gaps, native FreeBSD and privileged mount cases. Skips/inconclusive are not passes.
- Stage 1 may be drafted from this source survey; production implementation requires reviewed specification, resolved safety-critical design uncertainties and agreed independent verification contract. No affected consumer is qualified for migration with unresolved critical integrity defects.
- No production code changes in Stage 0 consolidation. Do not merge feature branches or remove existing safeguards on the basis of this audit.

## Stage 1 — Normative architecture specification (draft for review)

Basis: Stage 0 consolidation 3ad7a985d53584d98ec04203b56fd988555c6583. MUST is mandatory; SHOULD requires justification for exceptions; MAY is optional. This draft does not authorize production implementation or establish runtime qualification.

### 1. Invariants and boundaries (S01–S10)

I01 A pathname is not proof of object identity.
I02 Object identity is not proof of freshness.
I03 Missing evidence is not proof of safety.
I04 Verification followed by mutation is not atomic conditional mutation.
I05 Cancellation is not rollback.
I06 Resource consumption MUST remain bounded.
I07 Unsupported capabilities MUST NOT silently weaken guarantees.
I08 Existing safeguards MUST remain until equivalent or stronger replacements qualify.

Platform mechanisms under src/platform MUST be consumer-neutral. Consumers own intent, authorization policy, conflict choices, Trash pairing, staging admission, job completion, cache policy and recovery decisions. Mutation hub owns participating-producer freshness, not filesystem identity. No universal filesystem engine, language or ABI is selected.

### 2. Evidence and lifetime (S01, S02)

Evidence MUST distinguish object identity, incarnation, namespace relationship, mount attachment, observation freshness and descriptor ownership. Each field MUST distinguish observed value from unavailable/unsupported/error; absence of birth time or mount attributes MUST NOT become a negative fact. Device encodings MUST be comparable only after explicit normalization. ctime is change evidence, not stable incarnation. Mount IDs are scoped to the mount namespace and observation lifetime; reuse MUST be considered.

A descriptor pins access to an object, not its original name, ancestor chain or current metadata. Namespace evidence MUST identify the relevant parent/name relationship and containment boundary; lexical canonicalization alone is insufficient. Evidence MUST carry provenance and validity conditions, not a universal timeout. Rename, replacement, mount changes, notification loss, release of a required pin, or relevant mutation invalidate affected claims. Revalidation MUST be specific to the claim and operation. Unknown comparison MUST NOT grant authorization.

Original authorization MUST remain distinct from current observations and acquired descriptors. It MUST survive queues, conflict suspension, retries, continuation and worker handoff. Refreshing metadata MUST NOT refresh authorization. Replace/Merge decisions bind to the destination evidence presented for approval and original scope; distinguish collision, display and approval evidence. A changed target requires rejection or explicit new conflict authorization (Stage 1C.3). Standing policy MAY apply to a newly established conflict, not bypass evidence checks. Root authorization MUST NOT imply that every descendant was individually authorized; consumer MUST define descendant membership, relocation, ancestry and mount semantics before admission (Stage 1C.2). Preserve sparse evidence storage.

### 3. Acquisition and traversal (S03, S04)

Acquisition MUST declare whether leaf symlinks are objects or followed, permitted ancestor symlinks, mount transitions, required root/parent evidence and access mode. Destructive containment MUST NOT silently fall back to unrestricted path resolution. Return owned descriptors with explicit transfer/close responsibility; borrowed descriptors MUST NOT be closed by callees. Failure MUST NOT leak resources or lose a creation obligation.

Traversal MUST support bounded batches, cancellation checkpoints, explicit depth/descriptor/memory limits, and continuation ownership. Resumption MUST revalidate claims required by the consumer. Enumeration is not a snapshot; unreadable, missing, replaced and incomplete entries MUST be distinguishable from empty directories. No mandatory descriptor per discovered entry. Reuse buffered enumeration and combined metadata calls where possible. Symlink metadata and target MUST refer to the same verified observation or be reported uncertain.

### 4. Mutation and ownership (S05, S06)

Mutation requests MUST identify intended source, destination policy, required evidence, containment and permitted metadata effects. Namespace and object-wide metadata authority are distinct (Stage 1C.4–1C.5). Atomic no-replace protects destination exclusion, not conditional source identity. Exchange protects atomic name exchange, not original authorization or durability. Cross-device move is a multi-step copy/publish/detach operation, not atomic rename. Detach MUST retain original source authorization and MUST NOT occur on uncertain publication, required durability or destination continuity through the dependent mutation boundary. Verification-to-mutation race windows MUST be documented; if the consumer requires a guarantee the backend cannot enforce, reject or use a separately qualified isolation protocol that establishes authorization before and throughout mutation. Do not claim same-user isolation from mode 0700. Unauthorized capture is itself an integrity violation, regardless of restoration; retain recovery responsibility for any resulting unresolved effects.

Creation MUST establish an ownership obligation at the first successful mutation, including subsequent allocation/acquisition failure. Reserve sufficient tracking resources before creation or other obligation-producing effects. Obligation transfers explicitly between owners and persists until verified authorized removal or valid accepted ownership transfer, with durability where required. An unresolved disposition retains the obligation. Unverified replacement MUST NOT be deleted to satisfy cleanup. Staging seal MUST exclude new authorized holds; existing holds persist through consumer completion and retirement. Seal is not protection against external writers. Shutdown/restart MUST report unresolved obligations; stale names alone MUST NOT authorize recovery deletion.

### 5. Outcomes and capabilities (S07)

Report operation disposition separately from reason, progress and recovery obligation. Dispositions MUST distinguish authorized completion, rejection before mutation, partial mutation, cancellation with known progress, and unknown outcome. Unauthorized mutation is a QA classification and MUST be treated as integrity failure whenever detected. Reasons include missing, replaced, inaccessible, unverifiable, boundary violation, unsupported, resource limit, cancellation and ordinary I/O failure. Preserve native error detail where available. Report successful destructive progress and unresolved owned objects; failure MUST NOT imply zero mutation. Durability MUST be separate from visibility and logical completion. Trash metadata MUST survive uncertain payload removal; consumer owns pair recovery. DnD completion MUST reflect actual consumer contract, not merely submission or staging creation.

Capabilities MUST distinguish API presence, kernel/filesystem operation support and achieved guarantee. Linux openat2/statx/renameat2 and FreeBSD alternatives require explicit qualification. Unsupported required guarantee MUST reject before mutation where detectable; runtime failure MUST preserve actual progress. No link/unlink or check/rename fallback advertised as atomic no-replace. No promise of universal support.

### 6. Notification and concurrency (S08, S09)

Watch registration MUST bind to acquired object evidence where supported; otherwise expose uncertainty. Watch loss, overflow, reuse, alias changes and backlog MUST invalidate relevant coverage or trigger conservative reconciliation. Hub namespace comparability MUST derive from evidence, not strings alone. Publication MUST validate observation baseline and relevant dependencies; external writers are outside hub leases. Consumer MUST define how notification uncertainty affects authoritative publication and actions, not only displayed results. Block dependent authoritative claims when required coverage is unavailable. Preserve per-consumer acknowledgement and bounded history; no silent loss of dirty reports.

No blocking filesystem I/O under UI, hub or admission locks. Existing folder-size watch registration under service mutex is a migration gap. Prepare allocating reconciliation outside publication lease; lease MUST cover only prepared state publication. Retain existing global admission fence initially, measure before redesign. No new global filesystem execution lock. Budgets MUST specify max descriptors, traversal depth, batch size, memory, queued work, retained obligations and cancellation checkpoints; exhausted budgets MUST yield, reject or report incomplete work without dropping obligations. Numeric limits and latency targets require baseline measurement and consumer review before implementation. Blocking kernel calls may delay cancellation; do not promise hard deadlines without enforceable mechanism. Shutdown MUST define stop/admission/drain/join order and unresolved recovery handling.

### 7. Independent verification contract (S10)

QA owns expected outcomes and independent oracles. Subject to separate architectural and QA approval, production may provide narrowly scoped test-only deterministic suspension/failure boundaries at authorization capture, acquisition, verification, immediately before mutation, conflict suspension/resume, creation before ownership acquisition, publication, rollback, admission/seal, completion/retirement and cleanup failure. Hooks MUST NOT bypass checks, add protection, serialize competing operations beyond the requested test suspension, or determine expected outcomes. Test-only hooks MUST be excluded from normal production behavior. Reuse existing metadata hook and worker gates only after review of their semantics.

Tests MUST verify original A, replacement B and unrelated sentinel independently using object kind, identity, namespace, content/link text and terminal outcomes. Required operation-history evidence MUST independently cover transient effects; final state and production reports alone are insufficient. Include unchanged positive controls and negative oracle controls. Separate substitution before revalidation from residual check/mutation races. Classify authorized completion, safe rejection, unauthorized mutation, partial mutation and unknown; unknown/skip/inconclusive never pass. Record exact revisions, binaries, environment, fixtures, commands, manifests and logs. Preserve existing QA assertions and provenance. Native FreeBSD and privileged mount tests cannot be replaced by Linux simulation. Measure memory per million entries, peak fds, syscall counts, cancellation and publication/producer latency, throughput and unrelated progress.

### 8. Review and entry gates

Draft requires review by Live Search, Folder Size, Native Trash and independent QA; staging leads architecture. Reviewers MUST challenge guarantees, missing evidence, policy boundaries, resource budgets and testability. Stage 0 targeted follow-ups remain open: production reachability, discovery continuation, staging admission/shutdown/recovery, dispatcher lifecycle, advanced Trash, recursive aliases. Resolve safety-critical uncertainties before affected implementation; record owners and evidence. Baseline ReleaseSafe/live DnD and historical policy decisions remain pending. Stage 2 implementation requires approved specification, concrete capability/evidence design and agreed qualification plan. No production changes, no branch merges, no safeguard removal authorized by this draft.

### 9. External review disposition — Grok (2026-12-06)

Review supplied by project owner. All eight challenge areas accepted for specification refinement, with qualification that source-confirmed unsafe paths do not require runtime reproduction to justify investigation. Impact severity and evidence confidence are independent. Proposed evidence labels E0 hypothesis, E1 source-confirmed path, E2 controlled reproduction, E3 independently verified outcome, E4 remediation qualified; record reachability and exact revision separately. P0/E1 is potential critical impact, not demonstrated data loss. Historical results do not qualify current baseline.

Proposed Stage 1 closure work (not approved implementation decisions):
- Conflict lifetime: retain immutable compact authorization for bounded pending conflicts; expiry of required evidence or loss of parent relationship prevents execution. Propose explicit target-changed state and fresh conflict decision; standing answers advisory for newly established conflicts, never automatic reauthorization of changed target. Define queue budgets, timeout/eviction behavior and service/UI outcomes with consumers.
- Capability/product policy: operation-specific matrix by platform and filesystem, explicit unavailable reason before mutation where detectable, no weaker fallback. Product owner decides supported operation classes and FreeBSD availability; no blanket platform removal.
- Measurement: establish baseline workload matrix for wide/deep trees, concurrent jobs, evidence memory per million entries, syscall count, descriptor peaks, publication lease and producer wait percentiles, cancellation checkpoints and blocking-call tails. Set numeric budgets after measurements; do not promise hard cancellation deadline for uninterruptible calls.
- Recovery: specify durable ownership record or equivalent recoverable protocol, crash windows around creation/publication/cleanup, durable ordering and reconciliation. Lost pins, changed mount or unverifiable identity require preserve/quarantine where safely authorized, explicit unresolved disposition and bounded retry; no deletion based on stale names. Define quota/admission policy for unresolved objects; do not silently discard records or promise automatic reclamation. Durable ledger format and durability costs remain open.
- Consumer integration: map actual production callers and policy adapters before extraction; staging first, preserve current protections. Trash pairing and DnD completion remain consumer responsibilities.
- QA prioritization: first reproduce conflict substitution, source detach substitution, ownership loss after creation, premature staging cleanup and unsafe rollback where reachable; native FreeBSD tests require platform access. Group tests by shared mechanism and retain consumer-specific contract tests. Deterministic barriers test enforceable boundaries; document residual races and characterize outcomes rather than demand impossible atomicity. Accepted residual risk requires explicit guarantee limits, impact, mitigation, owner and review; monitoring cannot substitute for mandatory safety.
- Cross-device: specify source authorization retention, destination ownership, publication verification, durability policy, detach authorization, cancellation and crash recovery for every phase. No source detach on uncertain destination publication.
- External writers: define degraded coverage states, invalidation scope, bounded reconciliation, re-establishment of watch/object relationship and consumer display policy. Hub lease is not external exclusion. Do not label stale or uncertain observations verified current.
- Crash/durability: distinguish visible, logically complete and durable states; define recovery evidence and persistence ordering per consumer. No generic multi-object transaction promise.

Stage 1 remains draft. Before Stage 2 approval: prioritize P0 evidence work with independent QA, agree conflict policy and capability matrix with consumers/owner, obtain baseline measurements and approve budgets, specify recovery and cross-device contracts, resolve safety-critical caller/guarantee uncertainties. Review findings do not authorize production changes or acceptance of residual risk.

### 10. External review disposition — Lexi (2026-12-06)

Owner supplied independent review. Accept all ten challenge areas for refinement, with qualifications below. These are proposed specification amendments, not approved production changes or verified new defects.

- Interim enforcement: each potentially reachable P0 needs affected revision, reachability evidence, severity/confidence, owner, target resolution date, release gate and disposition (fix, mitigate, prove unreachable, restrict unsupported operation, or explicitly reviewed residual risk within mandatory guarantees). Do not wait for shared migration to fix urgent defects. No accepted risk may override mandatory authorization. Owner and dates require coordination; none assigned by assumption.
- Recovery priority: begin recovery protocol design alongside immediate P0 triage, before selecting evidence/ownership ABI. Define intent-before-mutation, crash windows, durable ordering, reconciliation and bounded unresolved obligations. Do not presume a universal durable ledger or require synchronous persistence for every read-only operation.
- Threat model: distinguish accidental concurrent writers, hostile same-uid writers, privileged/mount-namespace adversaries and untrusted filesystem implementations. State trust assumptions and limits explicitly. Required unavailable/untrustworthy evidence or unsupported guarantees MUST deny affected operation; filesystem type alone neither proves nor disproves capability. Qualify network, FUSE, overlay and local backends as applicable. Do not promise protection against compromised kernel or privileged adversary.
- Capture correction: supersede unconditional retain-capture recommendation. Moving a replacement is unauthorized namespace mutation even if later restored. Post-capture verification does not authorize capture. Review isolation and capture alternatives; copy/hardlink are not inherently safe. Reject when required guarantee cannot be enforced. Existing implementation remains subject to urgent reachability/mitigation review.
- Merge: define authorized destination directory, per-child collision decisions, source/destination evidence, partial progress, resume and cancellation. No implicit recursive replacement, blanket rollback or atomic merge claim. Consumer must report actual completed/remaining work and retain recovery obligations.
- Rename input: renderer-supplied destination is untrusted request data, not authority. Audit actual service validation and caller/session/job binding before claiming injection vulnerability. Require validated destination scope, component rules, parent identity/containment, collision policy and original source authorization; reject unauthorized absolute paths or traversal. Explicitly authorized destination changes need separate policy.
- Descendants: enumerate permitted semantics (read-only dynamic discovery, bounded copy of authorized tree with declared consistency, destructive removal of authorized descendants under qualified containment, explicit per-collision replacement). Root selection alone MUST NOT authorize substituted objects, unrelated mount contents or implicit destructive overwrite. Define evidence granularity and handling of new descendants before implementation; sparse storage is optimization, not safety policy.
- Budgets: baseline measurements are an active deliverable, not indefinite deferral. Audit current hard bounds and reachable unbounded growth; interim limits or mitigation where needed. Define conflict capacity rejection/visible terminal or retry state; no silent eviction of authorization. Set numeric targets with measured workload and owner review.
- Hooks: propose compile-time test-only instrumentation, production artifact verification and paired uninstrumented regression runs. Symbol absence alone is insufficient; inspect build configuration and relevant code paths. Instrumented deterministic tests and uninstrumented production tests are distinct evidence, not identical binary qualification. Exact build mechanism requires QA/build review.
- Removal: distinguish name detachment, quarantine transfer, verified removal of authorized namespace entry, object reclamation (hardlinks/open descriptors), and durable removal. Quarantine transfers obligation, does not discharge it. Unknown coverage MUST change behavior where freshness is required: block authoritative publication/action, mark incomplete and schedule bounded reconciliation. Display alone insufficient.

Revised proposed Stage 1 ordering: immediate P0 reachability/mitigation and independent reproduction; recovery/threat model and authorization contracts in parallel; capability and consumer merge/rename/descendant contracts; measured budgets and QA build qualification; final review. No production changes in this review record. No claim that rename input is exploitable or all P0 paths reachable. Product decisions, owners, deadlines, numeric budgets and implementation details remain open.

## Stage 1A — increment 1: current-master destructive caller reachability

Current master pinned 3308bbece771a75bbd92e7cadf9b3728ac1704d5; do not confuse with Stage 0 baseline or staging feature branch. Severity provisional impact, E1 source-confirmed path, runtime reproduction pending.

| Finding | Reachability evidence | Proposed disposition |
|---|---|---|
| A01 R02/R03 P0/E1 | io_coordinator_tasks.zig:81 queues delete_tree with handle/path; io_service_tasks.zig:184 executes ops.deleteRecursive. Legacy helper lstat then opendir, recursive path reconstruction, no identity/mount fence. Production worker route exists. | Urgent staging consumer mitigation: require retained authorized root evidence and qualified containment; if unavailable preserve object and report unresolved cleanup. Do not merely add fresh lstat. |
| A02 R06 P1/E1 (P0 if unauthorized removal) | io_operation_executor.zig:209 shutdown iterates archive leases; :46 deletes path ignoring error then releases ledger. :402 synchronous release checks terminal state and ledger owner, then path deletion; retains lease on error. :455 worker finish releases ledger even on failed deletion by documented design. | Separate cleanup failure from retirement; retain recovery obligation, avoid stale-name sweep. Audit full coordinator result route before selecting patch. |
| A03 R01/R02/R03 P0/E1 | app_trash.zig restoreSelected/restoreAll sends names/trash_dir; io_requests.zig:330 restore calls trash.restoreMany -> restoreEntry -> ops.moveItem; initial lstat not retained, metadata path read and rollback by name. | Native Trash consumer review: preserve original payload/metadata and destination authorization, restrict unsupported restore paths if necessary. |
| A04 R03 P0/E1 | trash.zig:365 deleteEntry calls legacy deleteRecursive; :446 sweepOrphans removes metadata after absence scan. Definitions confirmed; production callers not established. | Continue caller audit; no claim UI Delete Selected reaches this helper. |

QA first reproduction proposals: A01 suspend before opendir after directory lstat, substitute directory with symlink to isolated sentinel tree; verify original, replacement and unrelated tree separately. Also substitute root before worker execution. A02 inject cleanup failure and verify obligation survives shutdown/retirement (do not infer from ledger alone). A03 suspend between payload inspection and move; replace payload, verify original and replacement plus destination and metadata. Use disposable private fixtures, never user data. QA owns oracle and hook review. No runtime tests run in this increment.

Interim release disposition: propose affected-path qualification hold for A01/A03 until mitigation or evidence resolves required guarantees; not a blanket master release decision. Proposed owners staging lead (A01/A02), Native Trash consumer (A03/A04), independent QA reproduction; confirm with owner/contexts. Target dates pending coordination; do not invent deadlines. Next inspect current conflict Replace/Merge and rename request validation, remaining deletion callers and coordinator completion routing. No production edits authorized by this audit increment.

### Stage 1A — increment 2: conflict authorization and rename scope

Pinned current-master revision 3308bbece771a75bbd92e7cadf9b3728ac1704d5, same as increment 1 (not a claim about later master). Source-confirmed production service paths, runtime outcomes pending.

| Finding | Evidence | Proposed interim disposition |
|---|---|---|
| A05 R01/R03 P0/E1 | io_coordinator.zig:647 validates FIFO head and routes Replace. io_manager.zig:2874 registers paths/kinds only; :3040 validates regular-file copy and sets replace_existing_file. io_operation_executor.zig:548 prepares replacement without original destination evidence. | Disable/restrict Replace wherever original destination authorization cannot be retained and verified; retain safe Skip/Cancel/no-replace alternatives. Confirm UI availability separately. |
| A06 R01/R02 P0/E1 | io_manager.zig:2993 Merge validates kinds/state, may convert move_entry to recursive fallback, retains boolean only. Executor :543 passes merge flag and source identity, not original destination identity. io_directory.zig:399 opens current existing directory with O_PATH/O_DIRECTORY/NOFOLLOW. | Restrict Merge pending destination continuity and descendant scope contract; do not silently convert to replacement or auto-retry. |
| A07 R01/R02 P0/E1 conditional on unauthorized redirection | io_manager.zig:3071 renameConflict checks nonempty absolute path/no NUL, waiting state and FIFO ID, then stores arbitrary destination_override. :1075 ancestor override redirects descendants. No same-parent/component restriction in this handler. app_transfers.zig:344 normally requests unique name in original destination directory; io_coordinator_policy.zig:112 reconstructs policy rename from head parent. Normal UI convention is not service enforcement. | Require service-derived original parent and validated single leaf component; reject scope changes unless separately authorized. Preserve conflict on invalid request. Prefer service-owned name selection; parent identity still needs independent containment. |

io_coordinator.zig:647 explicitly permits any window to resolve any conflict (architecture section 4). This is intentional shared-window policy, not evidence of an authentication bypass. External endpoint access, upstream command admission and UI exposure require separate inspection; do not claim malicious renderer exploit. A07 is a confirmed missing scope check in manager/service handler, not demonstrated unauthorized write. Same-parent lexical validation alone does not establish namespace identity. A05/A06 proposed restrictions require owner approval and consumer review; no production changes here.

QA priorities: A05 suspend conflict against A, replace with B, answer Replace, independently verify source/A/B/sentinel and terminal state; A06 same with distinct destination directories and children, include move fallback and partial progress; A07 send invalid out-of-scope rename through authorized test service route, verify conflict remains and no external destination changes, positive sibling rename, directory descendant redirection, stale conflict ID and parent substitution. Separate input-scope tests from namespace race tests. Use disposable fixtures. Preserve existing FIFO/merge/replace/rename tests; audit exact rename test assumptions before patch. Proposed owners Files transfer/service workstream with Live Search coordination, QA independent reproduction; dates pending owner coordination. Next trace platform fallback callers, command admission and current ordinary delete/Trash deletion paths. No runtime tests run.

### Stage 1A — increment 3: platform fallback and deletion reachability

Pinned 3308bbece771a75bbd92e7cadf9b3728ac1704d5, not latest-master claim. This revision still has GIO paths; later GIO removal must be audited before proposing patches.

- A08 R03/R05 P0/E1: io_operation_executor.zig:1034 dispatches move_entry to io_move.execute; io_move.zig:108–116 selects atomic helper for rename-only and directory moves, ordinary helper for regular/symlink moves. platform/fs.zig:171–220 Linux both atomic destination exclusion, FreeBSD ordinary link/unlink and check/rename fallback. Legacy ops.moveItem :374 also uses ordinary helper, reachable via Trash restore A03. ops rename helper :97 also uses it; its caller mapping and non-Files callers remain pending. Proposed restrict weak fallback in integrity-sensitive operations, report unsupported, owner decides FreeBSD availability. Native reproduction pending; source identity race independent.
- A04 reachability update: io_deletion.zig:105 dispatches delete_from_trash to :200–209, lexical parent equality then trash.deleteMany -> deleteEntry -> legacy deleteRecursive and metadata removal. FreeBSD emptyTrash :177–189 runs gio then sweepOrphans; Linux :166–175 uses native C empty, not orphan sweep. Both legacy paths now have production worker routes at pinned revision. Proposed Native Trash targeted mitigation; recheck after GIO removal.
- A09 R01/R02/R03 P0/E1: io_service_commands.zig:92 DeletionRequest retains paths/kind/trash_dir only; :233 copies strings. io_coordinator_deletions.zig:36 queues payload; io_deletion.zig:122–149 invokes rm -r with -- and platform prompt flag for ordinary delete, gio trash for trash. No original object evidence in payload. -- prevents option injection, not namespace substitution. Child behavior not audited as a kernel containment guarantee. Batch failure counts all batch entries failed/done, cancellation can occur after partial mutation; no per-entry actual outcome. Proposed audit selection authorization and replace path-only destructive dispatch with qualified evidence-bound mechanism; interim restriction for unverified targets requires owner decision.
- A07 admission update: io_service.zig:442 checks lock, payload ownership, stopping and registered window; :773 Handle routes commands. io_service_commands.zig:533 resolve_conflict control class; coordinator :428 logs apply failure, no reply channel; :593 routes to resolveConflict. This is a registered-window route, not proof external socket clients can send Rename. Endpoint header lists pause/resume/cancel external controls; wire search found no resolve_conflict; full endpoint dispatch audit pending. Invalid rename response must be visible, not merely log failure. Do not infer external exploit.
- io_detach.zig:86–154 retains metadata comparison and final-component nofollow but unlinkat follows verification; no atomic conditional unlink. Full caller/authorization chain remains pending, do not count as new reproduction.

QA: A08 native FreeBSD link success/source unlink failure and rollback replacement, directory fallback race for reachable callers, positive atomic exclusion and unsupported capability; simulations separate. A04 selected Trash payload/metadata substitution, FreeBSD orphan scan gap only on revision with that path. A09 suspend queued deletion before child launch, substitute root, verify A/B/sentinel; cancel after partial deletion and compare actual outcome to job report. Disposable fixtures only. No runtime tests. Proposed owners platform/transfer and Native Trash/deletion workstreams; no dates assigned. Next refresh master and branch delta, trace remaining callers and consolidate interim dispositions with owner and QA. No production changes.

### Stage 1A — increment 4: initial triage consolidation and QA handoff

Master ref rechecked: 3308bbece771a75bbd92e7cadf9b3728ac1704d5, compare identical. GIO paths remain in inspected master; reported removal not established at this ref. Recheck relevant branch/merge before mitigation.

A07 external admission: io_service_external.zig:63–65 maps only pause/resume/cancel controls; :101 submitExternal requires submit_job and payload, valid consumer and bounded capacity. io_endpoint.zig:523 constructs submit_job. No arbitrary conflict resolution route established through these interfaces. A07 remains registered-window scope validation defect, not demonstrated external exploit.

A10 R01/R02/R03 P0/E1: io_operation_executor.zig:501 constructs detach input from entry.kind and entry.metadata, :1053 dispatches detach_source to io_detach. io_detach requires device/inode, verifies current kind and identity, then unlinkat. Existing protection must remain. Original authorization versus discovery metadata provenance and ancestor/mount evidence require further audit; residual check/unlink race is source-confirmed, not a demonstrated substitution outcome. Proposed preserve original authorization and qualify containment, reject when required guarantee unavailable. QA separate pre-verification substitution (negative control should reject) from post-verification residual race. Do not weaken existing checks.

Initial investigation coverage complete for planned seven areas; Stage 1A closure NOT achieved. Interim register (proposed, pending owner approval):
- A01 staging path deletion: staging lead; restrict unverified cleanup, retain recovery obligation; QA A01.1/2.
- A02 archive obligation loss: staging lead; separate job retirement and recovery ownership; QA A02.1.
- A03/A04 Trash restore/delete/orphans: Native Trash consumer; audit current branch and mitigate reachable legacy paths; QA A03.1/A04.
- A05/A06 Replace/Merge: Files transfer service with Live Search coordination; restrict missing original destination authorization; QA A05.1/A06.1/2.
- A07 rename scope: Files transfer service; service-derived parent/validated leaf and visible rejection; QA A07.1/2/3.
- A08 FreeBSD fallback: platform/transfer and affected consumers; require qualified atomic destination exclusion, explicit unsupported; native QA.
- A09 permanent deletion: Files deletion/Native Trash consumer coordination; evidence-bound dispatch and actual progress; QA queued substitution/partial cancellation.
- A10 detach: Files transfer/Live Search; preserve current evidence checks, audit provenance and qualify residual guarantees; QA pre/post verification.

All proposed P0 dispositions hold qualification of affected paths until required guarantees established or owner-approved restriction/mitigation; no blanket release freeze or accepted residual risk. A02 P1 unless unauthorized mutation established; A07 potential P0 conditional on redirection. All E1, no new E2/E3/E4. Owners are proposed roles, not confirmed assignments; target dates unset pending owner coordination. Remaining non-Files rename caller inventory, exact detach provenance, current consumer branch reconciliation, endpoint completeness, staging completion and runtime/platform evidence remain explicit followups.

QA handoff: prioritize A01/A05/A06/A09/A03/A04 for deterministic pre-mutation substitutions; A07 input validation separately; A02 failure ownership; A10 pre/post boundary distinction; A08 native FreeBSD when available. QA selects independent oracles, disposable fixtures, exact revision and build provenance; reuse existing harness and negative controls. No production hooks or edits authorized by this record. Ask QA for feasible test plan and blockers, consumers for actual current branch reachability and mitigation proposals, owner for release dispositions/owners/dates. Stage 1B recovery/threat model may proceed in parallel; Stage 2 remains gated.

### Independent QA coordination update (2026-12-06)

QA reports qualified 593507f6: 79 passed, zero failures/skips, diff check passed, historical DnD assertions intact; operator-reported QA foundation qualification only. Reviewed docs/plans/shared-filesystem-stage1-qa-review.md at that revision; its earlier 59-test baseline is historical, not additional tests. Adopt its ten review gates as Stage 1 draft acceptance requirements, subject to formal independent review: unchanged authorization; no extra production locks/pins or race narrowing (document perturbation); operation/attempt/boundary-specific arrival trace; bounded start/arrival/inject/resume/cancel/timeout/recovery; independent original/post-injection/final evidence plus service and retirement; private fixture roots and exact build/hash/trace provenance; independent oracle and historical assertions; partial/unknown reporting; ownership retention; explicit unavailable platform evidence. No timing-only arrival inference. Known violation takes precedence over missing evidence. Adversarial mutation does not grant authorization or count by itself as production defect. Metadata permissions must be operation-specific and never authorize identity replacement or unrelated mutation.

QA increments 4.5 metadata permissions and 4.6 foundation audit may proceed independently of Stage 1B. Collector quiescence/trusted root, directory-domain isolation, persistent incarnation proof and live synchronization limitations remain. No production adapters until formal Stage 1 review; no duplicate production oracle. Capture tests must reflect Lexi correction: unauthorized capture itself is a violation, even if restored. Include creation-before-acquisition, archive output replacement and producer disconnect/ACK boundaries in subsequent qualification plan. Stage 1A request at 6fdb03de remains active; QA to return feasible priorities/blockers, not assume hooks approved. Notify QA when formal Stage 1 draft is ready. No new production qualification or code changes.

### Stage 1 — operation-history integrity (accepted 2026-12-06)

S01, S05, S06 and S10 require both final-state integrity and operation-history integrity. Every mutation, including temporary capture, rollback and recovery, MUST remain within original authorization and its explicitly permitted transitions. Moving an unauthorized replacement into quarantine is a violation even if restoration succeeds. A correct final state is necessary but not sufficient.

Production self-reporting alone cannot qualify operation-history integrity. Independent QA MUST establish adequate observation coverage for the claimed property, including transient mutations. Assess event loss, coverage gaps, resource costs, platform limitations and interference with execution. Known violations take precedence over incomplete evidence; missing required history evidence leaves qualification incomplete. QA increment 4.6 will investigate observation mechanisms independently. No observation mechanism, production dependency or synchronization adapter is approved by this requirement.

## Stage 1B.1 — threat model and trust boundaries (2026-12-07)

Normative draft; independent review pending. Applies to S01–S10, including operation-history integrity. The unit of qualification is an operation with a declared authorization, execution environment, capability set and failure model, not a filesystem brand or an entire application.

| Actor or environment | Required behavior | Limit |
|---|---|---|
| Legitimate concurrent writers | Preserve original authorization despite rename, replacement, deletion, metadata changes and concurrent jobs. Reject or suspend when required evidence is lost. | No guarantee of a stable snapshot or successful completion under continuous changes. |
| Hostile same-UID writer | Treat accessible namespace entries and contents as mutable at every syscall boundary. Do not rely on secrecy of names, mode 0700, advisory locks or application leases for exclusion. | If the kernel cannot enforce the required mutation guard or qualified isolation, deny the affected operation. Process compromise, ptrace and credential theft are outside the filesystem mechanism's guarantee; do not claim a same-UID security sandbox. |
| Other unprivileged writers | Enforce actual kernel access controls and containment; account for ACLs, shared directories, delegated descriptors and inherited access. | Ownership and mode observations alone do not establish exclusive access. |
| Network, FUSE, overlay or other backend | Require operation-specific evidence semantics, atomicity, error behavior and durability qualification. Treat missing or untrustworthy evidence as unavailable. | A malicious server or filesystem implementation that can fabricate evidence or violate syscall semantics cannot be made trustworthy by repeated checks. Deny guarantees that depend on that trust. |
| Mount changes and aliases | Bind acquisition to qualified mount and namespace evidence; enforce declared crossing policy, including bind mounts and aliasing. Revalidate at continuation boundaries. | Mount IDs and topology snapshots are not persistent incarnation proof; descriptor pins do not prove continued attachment at the original path. |
| Privileged adversary or compromised kernel | Document the trust assumption and fail closed on observable loss of required capabilities. | No protection claim against an actor that can override kernel isolation, alter process memory or falsify all evidence. |
| Crash, power loss, disconnect or resource exhaustion | Preserve or explicitly report unresolved ownership; distinguish visible effects from durable effects and unknown outcomes. | No unconditional persistence or liveness guarantee under failed storage, unavailable mounts or exhausted resources. |

### Trust and authority rules

- Trust the kernel and qualified backend only for explicitly established semantics. A successful syscall is evidence of its documented effect, not proof of stronger authorization or durability.
- UI, IPC, clipboard, drag payloads, archive entries, filesystem names, notifications and recovery records are inputs, not independent authority. Validate request scope and provenance in the responsible service. Authorization must identify the permitted object, namespace relationship, operation and permitted transitions.
- Descriptor-relative acquisition can constrain lookup and retain an object reference. It does not by itself authorize subsequent mutation of a name. A separate check followed by unlink, rename or exchange leaves a race unless a qualified exclusion mechanism prevents substitution throughout that interval.
- Do not use capture-and-verify as a substitute for pre-mutation authorization. An unauthorized temporary mutation is a violation even if restored. A private destination directory does not prevent substitution at the source.
- An application lock can coordinate participating jobs but cannot exclude external writers. An isolation claim must identify all relevant writers, access paths, aliases and the lifetime of exclusion. No global execution lock is a substitute.
- Distinguish authorization of an object from authorization of its contents and metadata version. Consumers must specify which changes invalidate their authority. A read-only observation may be incomplete or stale without permitting any destructive action.
- A capability result must identify its scope and lifetime. Runtime errors, lost evidence, changed environment or unqualified semantics invalidate dependent operations. Do not downgrade to a weaker implementation without an independently authorized operation with an explicit weaker contract.
- Safety is mandatory; progress is conditional. Rejection, bounded retry, suspension and unresolved recovery are valid outcomes. Continuous adversarial change must not force unbounded work or silent authorization renewal.

### Qualification and coordination

Independent QA plan inspected: [Stage 1A verification](https://github.com/oxydizer/rediwm/blob/test/shared-filesystem-integrity/docs/plans/shared-filesystem-stage1a-verification.md). V1–V8 cover A01–A10 with separate positive controls, original/replacement evidence and explicit blockers. Accept the proposed prioritization as a review input, not hook approval or runtime qualification. Extend review to operation-history evidence, same-UID interference, backend capability loss and recovery across restart. Separate pre-verification rejection from post-verification residual races. Existing preparation gates require exact boundary and perturbation review. V5 lexical validation may proceed with an existing qualified service fixture; no new production adapter is authorized.

Open decisions: exact isolation mechanisms (if any), operation-specific capability matrix, trust establishment for remote backends, persistent evidence availability, consumer restrictions and resource limits. No platform is declared qualified by this threat model. Stage 1A closure and owner dispositions remain outstanding. Next: recovery ownership states and durable ordering.

## Stage 1B.2 — recovery ownership state model (2026-12-07)

Normative draft. These are logical states and obligations, not a selected enum, ABI or persistent record format. Multiple obligations may coexist within one operation. Job state and recovery state are independent.

| State | Required invariant |
|---|---|
| Reserved | Capacity and responsible owner established before an effect that could require recovery. No object creation implied. |
| Intent recorded | Authorized scope, intended effect, owner and recovery policy retained; durable before mutation where restart recovery is required. Intent is not proof of creation or authority over a later object at the same name. |
| Effect uncertain | Creation or mutation may have occurred but outcome or identity is not established. Preserve possible objects and obligation; no destructive retry based on name alone. |
| Acquired | Required object and namespace evidence obtained and bound to the obligation. Acquisition does not renew original authorization. |
| Active | Authorized consumer or worker holds the resource; cleanup cannot proceed while relevant holds remain. |
| Cleanup pending | New incompatible holds excluded; existing holds drained; cleanup still requires qualified mutation authority. |
| Quarantined | Authorized namespace transfer completed; destination evidence and ownership retained. Transfer is not removal or obligation discharge. |
| Published | Authorized destination effect established; publication visibility and durability tracked separately. Transfer to final consumer ownership requires explicit acceptance semantics. |
| Unresolved | Required evidence, capability, access or outcome unavailable; preserve objects, retain accountable ownership and expose reason. Retry only within bounded policy and original authority. |
| Discharged | All applicable obligations satisfied by verified authorized removal or explicit valid ownership transfer. Durable discharge requires the relevant persistence guarantees. |

### Transition requirements

- Reserve capacity before creating an object or entering a mutation phase that can create an unresolved obligation. Reservation failure rejects admission without filesystem effects. Preallocate or otherwise guarantee representation of failure outcomes; allocation failure after mutation must not erase ownership.
- Successful creation immediately establishes ownership even if subsequent acquisition, metadata recording or registration fails. An ambiguous syscall outcome enters effect-uncertain state; it does not imply absence.
- A cleanup request transitions ownership, not authorization. Seal admission and drain holds independently of filesystem validation. Cancellation, worker exit, client disconnect, job retirement and shutdown cannot discharge an outstanding obligation.
- Transfer ownership only through a defined acceptance boundary. Until acceptance is established, the sender remains accountable. Avoid both unowned intervals and two independent destructive owners. Acknowledgment of message receipt is not acceptance of cleanup responsibility.
- Cleanup failure retains the obligation and all available evidence. A retry may revalidate evidence but must not replace original authority with fresh observation. If the evidence cannot establish authority, transition to unresolved and preserve the object.
- A verified absence of the original name does not establish removal of the original object or authorize removal of its replacement. Define the required discharge property per operation: authorized namespace detachment, verified removal, ownership transfer, or durable removal. Object reclamation is separate and may be outside application control.
- Partial cleanup records completed and remaining obligations separately. Do not report rollback, completion or discharge for unverified effects. A known unauthorized mutation remains a violation in every later state.
- An operator may explicitly authorize a new operation after review; this does not retroactively authorize earlier effects or erase their history. Administrative abandonment, if permitted by product policy, is an unresolved disposition, not verified cleanup.

### Ownership and boundedness

Each obligation has one accountable owner, a stable operation/attempt association, original authorization reference, effect/evidence status and permitted next actions. Exact storage and synchronization design remain open. Consumers may retain compact aggregate obligations only if they can represent partial progress and uncertain effects without loss of authority or accountability.

Recovery capacity includes active, deferred, uncertain and quarantined obligations. Exhaustion stops affected admission before new effects; it must not evict unresolved obligations. Retry scheduling is bounded and must not block unrelated work or perform filesystem I/O under admission or mutation-hub locks. Shutdown must preserve restart-required obligations or report inability to establish a clean shutdown; a log alone is not durable ownership.

### Persistence boundary

Not every resource needs a persistent ledger. An operation may use volatile ownership only when its declared failure model and qualified mechanism establish that process loss cannot leave an unaccounted recovery obligation, or when no post-crash recovery obligation exists under the operation contract. Persistent obligations require a durable intent/effect/reconciliation protocol. Neither an application ledger nor a durable pathname establishes persistent object incarnation.

Next increment defines ordering and crash windows, including the interval between successful creation and acquisition, ambiguous mutation outcomes and loss of descriptors. Numeric budgets, persistent format, ownership transfer implementation and platform-specific durability mechanisms remain open. No production implementation or new qualification.

## Stage 1B.3 — durable ordering and crash windows (2026-12-07)

Normative draft. Durability claims require a qualified storage failure model, including process termination and, where claimed, power loss. Atomic visibility is not persistence. No record format or universal transaction engine is selected.

### Ordering contract

1. Reserve bounded recovery capacity and establish original authorization.
2. Before an effect requiring restart recovery, persist intent and the information necessary to identify and reconcile its possible effects. Confirm persistence before dispatch. If intent persistence fails or is uncertain, do not dispatch.
3. Execute only a qualified authorized mutation. Record its actual or uncertain outcome; do not infer success from dispatch.
4. Acquire and retain required identity and namespace evidence. If acquisition fails, retain the obligation without authorizing deletion by name.
5. Establish the operation-specific persistence barriers for data, metadata and affected namespace entries. A file data flush alone does not establish durable namespace publication. A rename involving two parents may require persistence of both parents. Exact barriers require backend qualification.
6. Persist the effect and ownership transition before releasing restart-required evidence or allowing dependent irreversible effects. Discharge only after the required effect and ownership transition are durable. A failed or ambiguous persistence barrier retains the obligation.

These are dependency constraints, not a requirement to flush after every syscall. Batching is allowed only when it preserves the dependencies, bounded recovery capacity and per-operation outcome evidence. No filesystem I/O under admission or mutation-hub locks.

### Crash-window analysis

| Window | Required reconciliation |
|---|---|
| Before durable intent | No authorized dispatch; incomplete intent cannot authorize a mutation. |
| After durable intent, before dispatch | Intent may be indistinguishable from a dispatched operation after restart; do not assume no effect without evidence. |
| During mutation or before outcome recording | Effect uncertain; retain all possible obligations and independently establish what can be proven. Do not blindly replay a non-idempotent mutation. |
| After successful creation, before acquisition | Ownership exists but object identity may be unavailable. Preserve candidates; do not acquire a replacement as the created object. A unique name or creation nonce alone is not proof. |
| After acquisition, before durable evidence | Live descriptors may be lost. Reconcile only with qualified persistent evidence; otherwise unresolved. |
| After visible publication, before namespace durability | Destination may survive or disappear after restart. Do not authorize dependent irreversible source detachment. |
| After durable effect, before durable transition record | Reconcile effect against original authority and persistent evidence. Do not repeat a completed destructive action. |
| During ownership transfer | Recover a single accountable owner and prevent concurrent destructive execution. Uncertain acceptance retains responsibility without granting duplicate mutation authority. |
| After removal, before durable discharge | Reconcile the original authorized effect; absence of a pathname is not sufficient evidence. Preserve replacement objects. |
| After durable discharge, before record reclamation | Replay must not recreate authority. Reclaim records only when no dependent obligation or replay path requires them. |

### Failure and evidence rules

A durable intent records a possible obligation, not a proof of an effect. Recovery metadata must itself have qualified integrity, ordering and access assumptions. Torn, missing, corrupt or contradictory records cannot authorize mutation; preserve affected objects and report the unresolved scope. If the scope cannot be determined, restrict admission to the affected recovery domain until reviewed. Do not silently initialize an empty recovery store over uncertain state.

An ambiguous syscall result, interrupted request or remote disconnect may leave an effect even when the caller receives an error. Classify outcomes by qualified semantics rather than assuming every error means no mutation. A persistence failure is not rollback. Retain available evidence and prohibit dependent irreversible effects.

A crash may destroy the only evidence that distinguishes an original object from a replacement. If the operation requires automated restart cleanup and no qualified persistent evidence or isolation exists, that recovery guarantee is unsupported. A preservation-only unresolved recovery contract may be proposed for owner review; it is not equivalent to automated cleanup and cannot weaken mandatory authorization.

QA must exercise process termination and separately qualified storage-crash scenarios at each relevant dependency boundary, including failure of intent persistence, creation-before-acquisition, publication-before-durability, ambiguous ownership acceptance and record reclamation. Process-kill tests do not establish power-loss durability. Independent observation must cover unauthorized transient mutations; missing history evidence leaves qualification incomplete. No production hooks approved.

Open: storage protocol, persistence barriers by platform/backend, recovery metadata protection, persistent incarnation evidence, batching policy and operator-approved preservation-only contracts.

## Stage 1B.4 — cross-device transfer and source detachment (2026-12-07)

Normative draft. Cross-device move is a multi-effect operation, not atomic rename. Preserve source authorization through acquisition, copy, destination publication and source detachment. The destination and source may require separate recovery obligations.

| Phase | Required guarantee | Cancellation or failure |
|---|---|---|
| Admission | Retain original source and destination scope, version policy, collision authorization and recovery capacity. | Reject before effects when required capability or evidence unavailable. |
| Acquisition and copy | Read authorized source through qualified acquisition; create destination work object under authorized scope and retain ownership. | Preserve source; clean up only with qualified authority, otherwise retain unresolved obligation. |
| Copy verification | Establish required content, metadata, descendant and consistency contract. Detect invalidating source changes. | No source detachment on incomplete or uncertain copy. |
| Publication | Publish only authorized destination object with qualified collision semantics and destination continuity. | Preserve source when publication fails or is uncertain. Track displaced-object obligations independently. |
| Durability | Establish required destination data, metadata and namespace persistence; persist recovery transition before irreversible source detachment. | Preserve source on failed or uncertain persistence. |
| Detachment | Revalidate original source authorization, required version, namespace and mount evidence; enforce mutation guard through effect. | Retain published destination and report incomplete move if detachment cannot be authorized or completed. |
| Completion | Establish actual per-entry effects and required durability, then discharge or transfer remaining obligations. | Report partial or uncertain outcome, not successful move or blanket rollback. |

### Irreversible-effect gate

Before source detachment, the operation MUST establish that the authorized destination represents the required source data and metadata, that publication and required durability are established, and that source removal remains authorized. The destination must remain protected against invalidating replacement or modification through the dependent mutation boundary where the move guarantee requires it. A historical successful publication is insufficient if the destination can be invalidated before detachment. A check followed by source unlink does not establish this guarantee. If qualified guards or isolation are unavailable, preserve the source and report incomplete move; do not silently weaken the contract.

A descriptor can retain access to destination data after namespace removal but cannot prove continued destination publication. Define the required destination relationship and version for each consumer. Concurrent independent deletion after a completed authorized move is not attributed to that move; the boundary and causal evidence must be explicit.

### Partial progress and recovery

Directory transfers require explicit descendant scope and consistency semantics under Stage 1C. Do not detach an entire source tree because a subset copied successfully. Per-entry detachment requires its own qualified destination and source evidence. Directory removal requires authorized containment and permitted empty-directory removal semantics; new or substituted children must not be implicitly deleted. Parent metadata changes caused by authorized child effects must not silently renew authority.

A cancellation before publication preserves the source and retains cleanup responsibility for work objects. After publication, cancellation may leave both copies. Do not remove the published destination as automatic rollback without separate authorization and qualified preservation of displaced objects. Once source detachment starts, cancellation stops future effects at defined boundaries; it cannot undo completed effects.

On restart, do not infer copy completion from matching sizes, names or destination existence. Reconcile durable evidence, source/destination authorization and actual effects. Never replay detachment from a stale pathname. Unknown destination persistence or source identity prevents automated detachment. A duplicate is preferable to unauthorized deletion; report it as incomplete move, not successful copy unless copy was separately authorized and accepted.

### Qualification

QA must independently observe source and destination originals, replacements, displaced objects and unrelated sentinels. Exercise source mutation during copy, destination substitution before publication and after publication before detachment, failed persistence, cancellation at every phase, partial directory progress, ambiguous detachment and restart. Verify operation-history integrity as well as final state. Distinguish source-side mutation guard from destination exclusion and cross-object continuity. Native same-device rename and cross-device paths require separate qualification.

Open: feasible cross-object exclusion mechanisms, version/consistency policy per consumer, metadata fidelity, descendant authorization granularity, persistence capabilities and owner-approved restrictions where guarantees are unavailable. No production implementation, runtime reproduction or platform qualification.

## Stage 1B.5 — restart reconciliation and bounded recovery (2026-12-07)

Normative draft. Restart is a new evidence lifetime, not a continuation of live descriptor authority. Recovery must not grant new mutation authority merely because an earlier process recorded intent.

### Reconciliation procedure

1. Establish qualified recovery-store provenance, integrity and exclusive execution ownership for the affected obligation domain. If unavailable, prevent automatic destructive recovery in that domain.
2. Restore bounded admission accounting before accepting new effects. Include uncertain and deferred obligations. Do not assume an empty in-memory registry means no outstanding obligations.
3. Validate record version, ordering, completeness, original authorization and dependency relationships. Contradictory, corrupt or unsupported records enter unresolved state; do not discard them.
4. Reacquire qualified persistent object, namespace and mount evidence where available. Live descriptor numbers, process IDs, reused mount IDs, paths, inode numbers alone, timestamps and content similarity are not sufficient persistent incarnation proof.
5. Classify each obligation as proven no effect, authorized effect established, partial effect established, unresolved, or known violation. Preserve known violations even when later reconciliation succeeds. Determine permitted next actions from original authorization and qualified current capabilities.
6. Resume only independently authorized effects whose prerequisites remain established. Persist the resulting transition before discharge or dependent irreversible work. Repeated recovery must not duplicate destructive effects or renew expired authority.

### Admission and scheduling

Define independent hard limits for obligation count, retained evidence bytes, persistent storage bytes, descriptors, queued recovery work, retry rate and work per reconciliation slice. Account for worst-case expansion before admission, including partial effects and uncertain outcomes. An operation that can create more obligations than its reservation must stop at a safe boundary before exceeding it. Aggregate representation is permitted only when it preserves every necessary distinction.

Recovery scans must be bounded, resumable and cancellable. Avoid unbounded startup enumeration, recursive sweeps of candidate names and repeated full scans. Recovery workers perform filesystem I/O outside UI, admission and mutation-hub locks. Use domain-scoped execution ownership rather than global filesystem serialization. A blocked domain must not prevent unrelated work when isolation and independent budgets are established.

Reserve sufficient capacity for recovery transitions and failure reporting even when new admission is stopped. Persistent storage exhaustion must not cause deletion of unresolved records or unrecorded effects. If existing evidence cannot be safely updated, preserve the last established durable state, mark the affected domain unavailable for dependent effects and report uncertainty. Retry with bounded backoff; repeated failure must not consume unbounded CPU, descriptors or memory.

### Operator-visible outcomes

Expose affected operation, obligation scope, last established effect, missing evidence or capability, retry eligibility and whether new admission is restricted. Do not present an unresolved obligation as completed cleanup. Avoid exposing sensitive path information to unauthorized clients. Operator review may authorize a new scoped operation with fresh evidence, but must not retroactively legitimize earlier effects. No generic force-delete recovery action.

A preservation-only recovery mode may retain objects indefinitely when authority cannot be re-established. It consumes bounded accounted capacity and may restrict affected admission. Product approval is required for the exact user-facing contract and escalation policy. Do not promise automatic cleanup in unsupported environments.

### QA and closure conditions

Exercise repeated restart, crash during reconciliation, duplicate workers, stale and corrupt records, unavailable/remounted storage, replaced names, missing persistent identity, full recovery capacity, allocation/storage failure and retry starvation. Independently verify effects, ownership continuity, resource peaks and unrelated-domain progress. Separate process restart from power-loss qualification. No production instrumentation approved.

Stage 1E must establish numeric limits and measurement workloads. Stage 1D must establish persistent evidence and storage capability contracts. Stage 1C must define authorization expiry and descendant semantics. Record format, recovery-store placement, ownership fencing implementation and operator interface remain open. Stage 1B.6 reviews consistency before independent review; Stage 2 remains gated.

## Stage 1B.6 — architectural consistency review (2026-12-07)

Internal specification review complete; independent acceptance pending. Reviewed normative sections 1–8 against Stage 1B.1–1B.5 and accepted external/QA corrections. Historical audit and review records remain historical.

Corrected six conflicts or omissions in the normative text: capture cannot substitute for pre-mutation authority; reservation is mandatory before obligation-producing effects; unresolved disposition is not discharge; notification uncertainty affects authority rather than display alone; production test adapters require separate approval; operation-history evidence and destination continuity are mandatory where claimed.

The recovery model separates obligation ownership, authorization, observed effect, durability and job lifecycle. Its logical states are not a single mutually exclusive implementation enum. For example, a published object may remain under an unresolved recovery obligation. An ownership transfer with uncertain acceptance must fence both parties from independent destructive execution until reconciled. A record of an effect does not establish authority for a later effect.

The ordering contract applies to operations requiring restart recovery; the volatile-only exception in 1B.2 remains subject to an explicit qualified failure model. A persistent intent is not an authorization token. Recovery metadata integrity and durable capacity accounting require qualification in their own right. Neither successful cleanup nor record reclamation can erase a known historical violation.

Feasibility gate: ordinary check-then-unlink/rename/exchange, including capture-and-verify, does not meet hostile-writer mutation guarantees. Cross-device moves additionally require the destination continuity contract through source detachment. No currently audited backend is declared to satisfy these complete guarantees. Stage 1D must establish an operation-specific capability matrix, including unsupported cases, and present practical consumer restrictions for owner review. Do not treat a normative requirement as evidence of implementation feasibility.

Stage 1B drafting complete, not qualified or independently approved. Stage 1C may proceed with authorization lifetime, descendant scope, conflict Merge/Replace and Rename contracts. Stage 1A closure remains independent and outstanding. Stage 1D/E/F/G/H gates remain open. No production changes, runtime qualification, instrumentation approval or implementation selection.

## Stage 1C.1 — authorization lifetime and continuation (2026-12-07)

Normative draft. Authorization is an immutable decision with explicit scope and validity conditions, not a refreshed filesystem observation. Logical fields below do not prescribe a per-entry allocation, ABI or storage layout.

### Authorization contract

An authorization identifies the responsible consumer and operation, authorized object or selection scope, original evidence and provenance, relevant namespace relationship and mount policy, allowed effects and metadata/version transitions, collision policy, and conditions that invalidate execution. Distinguish a request to operate on a name from authorization to mutate the object originally selected at that name. A name-based creation request authorizes creation under a qualified parent with specified collision semantics, not replacement of an existing object.

Retain original authorization through admission, discovery, queueing, conflict suspension, worker dispatch, retry, cancellation and recovery. Bind continuations and worker results to the operation and attempt generation. A stale completion may still report actual effects and outstanding obligations; reject its authority to advance current work without discarding its recovery information.

### Validity and reauthorization

| Event | Required response |
|---|---|
| Fresh observation matches all required original claims | Continue only within existing scope and qualified mutation guard. |
| Object replacement or incompatible incarnation | Reject affected action; require explicit new authorization. |
| Parent or mount relationship changes | Invalidate affected namespace claim; re-establish only if original scope permits and evidence proves continuity. |
| Metadata or content changes | Apply operation-specific version policy; permitted changes do not grant new object authority. |
| Required evidence unavailable or pin lost | Suspend or reject affected action; do not substitute weaker evidence. |
| Conflict waits or retry occurs | Preserve original decision; revalidate required claims, not merely elapsed time. |
| Operation cancelled or superseded | Revoke future effects at defined execution boundaries; retain completed effects and recovery obligations. |
| Restart | Apply Stage 1B persistent evidence rules; no automatic authority renewal. |

Authorization lifetime is claim-specific. A timeout may limit resource retention but cannot prove identity or freshness. An expired or evicted decision cannot be silently reconstructed from current paths. Queue exhaustion must reject or suspend visibly before losing required authority. Recovery obligations remain accounted independently.

A new decision must bind newly established evidence and explicit permitted effects. Standing conflict policies may authorize a newly presented conflict only within their declared scope; they cannot silently approve a replacement of the object covered by an already pending decision. The service owns the evidence and decision association; client-provided paths, identifiers and action labels are request data. Do not require the client to manufacture filesystem evidence.

### Execution and revocation

Validate operation/attempt association, original authority, current evidence and capability before dispatch and at every boundary where a dependent claim may become invalid. Revalidation does not close a check-to-mutation race. Define the actual enforcement boundary and required guard for each effect. Revocation prevents future authorized dispatch; an already executing kernel operation may have effects and must be reconciled. Do not claim instantaneous cancellation of uninterruptible work.

Keep authorization and recovery ownership independent: losing authority to mutate does not release responsibility for an existing effect. Recovery cannot bypass an expired decision; any new recovery mutation requires valid original scope or separately established authority.

### QA and open decisions

Verify immutable original evidence through suspended conflicts, stale worker results, retry, cancellation, generation reuse, allocation failure and restart. Test authorized unchanged controls, permitted metadata transitions and rejected replacement separately. Preserve actual effects from stale completions and verify no authorization refresh. Include operation-history evidence for destructive boundaries.

Stage 1C.2 defines descendant selection and mutation scope; subsequent increments define Replace/Merge and Rename. Exact expiry policy, version rules, sparse evidence representation, generation fencing and queue limits remain consumer/design decisions. No production changes or qualification.

## Stage 1C — live search coordination record (2026-12-07)

Reviewed live search audit at 63a220ec, docs/plans/files-live-search-authorization-audit.md, audited production revision 3a190318. Fifteen boundaries; source evidence, not runtime qualification. LS-A01–A05 proposed P0; do not silently promote severity or evidence. Map LS-A01 to A01/S05/S06 (related cleanup class, distinct path); LS-A02 to A05/A06/S01/S05; LS-A03 to S03/S06 creation gap; LS-A04 to A08/S05/S07; LS-A05 to S05/S06 and A10 residual guard class; LS-A06 to S01/S03; LS-A07 to S02; LS-A08 to S03/S05; LS-A09 to S06/S09. Do not count related paths as duplicate reproductions.

Accepted refinements for Stage 1C/D/E:
- Conflict evidence must distinguish collision observation, displayed target and approved target. Bind decision to displayed evidence and original scope; worker re-observation cannot renew it. Move blocking collision evidence acquisition off coordinator thread.
- Descendant acquisition must retain authorized root scope and ancestry policy independently of child evidence. Root incarnation cannot substitute for child identity; reconstructed absolute paths cannot establish continuity.
- Directory ctime is mutable change evidence, not stable incarnation. Authorized child removal can change it. Retained qualified descriptors can establish live object continuity, but not namespace continuity. When birthtime is unavailable, require a qualified alternative for the actual claim and lifetime; do not ignore ctime or refresh original authorization. No persistent identity mechanism selected. Characterize positive authorized directory detachment separately from substitution rejection.
- Metadata finalization requires explicit permitted effects, incarnation and applicable ancestry/mount claims. Descriptor-bound chmod can avoid leaf pathname substitution without proving original scope after reopen. Sync target evidence and durability are separate claims.
- Recovery cleanup, reverse exchange, disposal and stale completion handling must retain actual effects and obligations. Blocking filesystem recovery belongs in worker execution, not coordinator callbacks or UI/admission locks. Coordinator cancellation bookkeeping must have bounded cost; freeing payload memory cannot discharge ownership.
- Interim restrictions must prevent affected effects before mutation when mandatory guarantees cannot be enforced. No check-only fix, automatic copy fallback or blanket platform ban. Consumer identifies reachable paths and proposes precise restrictions; owner approves release/product dispositions. Existing safeguards remain.

Shared platform owns qualified evidence/acquisition/traversal/mutation primitives and capability reporting; consumers own authorization, conflict policy, metadata permissions, job and recovery decisions. Interface and ownership transfer design remain unselected. Live search may independently continue positive symlink-copy regressions and directory ctime characterization without weakening checks or duplicating primitives. Branch merge remains blocked per consumer report. QA observation and production instrumentation approval remain separate. No production edits or new runtime qualification.

## Stage 1C.2 — descendant authorization and ancestry continuity (2026-12-07)

Normative draft. Root selection does not establish individual descendant identity or authorize arbitrary objects subsequently reachable through the root pathname.

### Scope policies

Consumers MUST explicitly select a descendant policy before admission. The following are logical policy classes, not approved product defaults:

| Policy | Authority |
|---|---|
| Explicit selection | Only individually authorized objects; no implicit recursive mutation. |
| Bounded discovered membership | Descendants admitted under an authorized root and qualified ancestry at a defined discovery boundary; retain their original evidence through execution. Enumeration is not an atomic snapshot. |
| Dynamic subtree membership | Newly encountered descendants only where expressly authorized by consumer policy, with qualified root/ancestry and child acquisition at admission. Never substitutes for an already authorized child. |
| Owned construction | Objects created by the operation with established ownership and authorized destination scope; unrelated entries in the same directory are excluded. |

Dynamic membership requires separate owner approval for destructive operations. Neither discovery nor a recursive flag alone grants authority to delete new arrivals. Define whether relocation of the root or intermediate directories is permitted, whether membership is fixed or dynamic, and whether mount crossings and ancestor symlinks are allowed. Unknown policy rejects the affected effect.

### Evidence and execution

- Bind each descendant to its authorized root, relative component chain or equivalent qualified ancestry evidence, original child evidence, operation/attempt and permitted effects. Root identity is not child identity. A reconstructed absolute path is not ancestry evidence.
- Acquire relative to qualified anchors; validate required root and intermediate relationships and mount policy. A retained directory descriptor can refer to a relocated directory. If original namespace placement is required, enforce that relationship through the dependent effect, not merely at lookup.
- Treat symlinks as leaf objects unless explicit policy authorizes following them. Link text and identity must belong to the same qualified observation. Following a link does not implicitly authorize its target or crossing a containment boundary.
- Distinguish aliases and hard links: object identity alone does not authorize removal of every name referring to that object. Namespace mutation authority binds the relevant parent/name relationship. Account for alias effects on content and metadata policies.
- Revalidate continuation dependencies after yield, queueing, conflict and worker handoff. Do not admit a replacement under the old entry identifier. Preserve independent unaffected progress only where its scope and evidence remain valid.
- Directory ctime changes from authorized child effects do not establish replacement or stable incarnation. Require qualified live continuity or other evidence appropriate to the claim. Missing birthtime is not permission to ignore incarnation.
- Remove directories only under authorized directory identity, ancestry and qualified empty-directory mutation semantics. Unexpected children are not implicit cleanup authority. Partial removal reports actual effects and remaining obligations; no blind recursive retry.

### Bounded representation

Preserve sparse root authorization and share immutable ancestry evidence where valid. No mandatory descriptor per discovered entry. Compact references, bounded batches and reacquisition are permitted only when they preserve required evidence and lifetime. If evidence cannot be retained within budget, stop admission or yield without discarding authority or recovery obligations. Avoid repeated full ancestor/tree scans; measure depth-dependent costs in Stage 1E.

### Independent qualification

Test root relocation/replacement after discovery, intermediate ancestor substitution, child replacement, mount alias/crossing, symlink target inconsistency, hard-link aliases, new arrivals during recursive deletion, authorized child removal followed by directory detachment, and stale continuation. Include unchanged positive controls, permitted metadata transitions, independent operation history and unrelated sentinels. Distinguish incomplete enumeration from empty directory.

Open: consumer membership and relocation policies, qualified ancestry enforcement mechanisms, evidence representation and numeric budgets. LS-A06/A07 remain source findings; no remediation or runtime qualification claimed.

## Stage 1C.3 — Replace and Merge authorization (2026-12-07)

Normative draft. A conflict response authorizes specified effects against a particular evidenced destination, not a Boolean permission to overwrite whatever exists at a path.

### Decision lifecycle

1. Worker establishes collision evidence, original source authorization and destination parent/name scope. Unknown collision evidence cannot support destructive approval.
2. Service retains bounded immutable conflict evidence and publishes a decision identifier bound to operation, attempt, client/session authority and displayed target evidence. Presentation may summarize evidence but must not misrepresent target kind or scope.
3. Response selects an allowed action for that exact decision. Reject stale, duplicate, mismatched or unauthorized responses. Consume approval once for its defined scope; continuation does not create a new decision.
4. Worker re-establishes required source and destination claims before execution. Changed target, parent, mount or invalidating version requires rejection or a newly presented decision. A vanished collision does not authorize replacement; a separately authorized no-replace creation may proceed only if its original scope remains valid.
5. Enforce all required guards through the actual effect. Revalidation alone is not atomic conditional mutation. Report actual progress and retain recovery obligations even if decision expires or job is cancelled.

Collision acquisition and revalidation belong in workers; coordinator retains bounded decision state without blocking filesystem I/O. Standing answers may apply to newly established conflicts within explicit policy but must not silently renew a suspended decision against a replacement. Define allowed standing policy scope, target kinds and expiry with consumers.

### Replace

Replace requires original source authority, approved destination object/incarnation and parent/name relationship, allowed displacement and publication effects, and recovery capacity for all possible displaced/work objects. Both operands of exchange or rename require applicable guards. Atomic exchange alone does not prove either operand is authorized.

Distinguish publication, displacement, cleanup and rollback. Approval to replace does not authorize arbitrary recursive deletion, deletion of an unrelated replacement, or reversal of an exchange after either operand changes. Cleanup of displaced objects requires explicit scope and qualified authority. Type-changing replacement and directory replacement require separate consumer policy; do not infer recursive authority from a file replacement choice.

### Merge

Merge authorizes insertion and explicitly permitted changes within an approved destination directory, not replacement or deletion of its entire tree. Retain destination root identity, ancestry and mount scope through descendant operations. Apply Stage 1C.2 independently to source and destination. Newly discovered destination collisions require their own qualified decision or applicable explicit standing policy. Preserve unrelated destination entries and descendants. Directory metadata finalization requires separate permission; merge alone does not authorize chmod, ownership changes or restoration of source metadata onto an existing destination directory.

Partial merge must retain completed authorized effects and report remaining work. Do not fall back to unrestricted recursive copy/delete or whole-root removal. Cross-device move retains Stage 1B.4 source detachment gates per authorized effect. Cancellation is not rollback.

### Outcomes and qualification

Distinguish target changed, source changed, scope invalid, decision expired, unsupported guard, resource exhaustion, partial completion and unresolved recovery. Re-prompt only with newly established evidence and a fresh decision identifier; never silently reuse approval. User-facing wording and standing-policy defaults remain open.

QA: substitute destination before display, after display, after approval, after revalidation and during rollback; substitute source and parent independently; exercise stale/duplicate responses, vanished collisions, standing answers, type changes, unrelated merge descendants, partial progress and cancellation. Include positive unchanged controls and independent mutation history. No hook approval implied.

Open: concrete decision representation, guard capabilities, conflict budgets, metadata/version policy, allowed type-changing replacement and interim restrictions. LS-A02/A05 and shared A05/A06 remain unqualified source findings.

## Stage 1C.4 — Rename scope and destination validation (2026-12-07)

Normative draft. A rename request changes an authorized namespace relationship; it does not authorize arbitrary destination selection or source replacement.

### Request classes

Distinguish sibling rename, explicitly authorized relocation to another parent, conflict rename of a destination work item, and cross-device move. Each has separate scope and capability requirements. A conflict rename response must not implicitly become a relocation request. Existing product behavior and registered-window service access require consumer review; no external exploit is asserted.

For sibling rename, accept exactly one valid filesystem component under the originally authorized parent. Reject empty names, dot/dot-dot, separators, embedded NUL and platform-invalid components. Do not silently normalize a multi-component or absolute request into a sibling name. Platform-specific encoding and name limits require explicit validation; lexical validity is not containment.

For explicitly authorized relocation, establish a new destination parent scope and collision policy through the responsible consumer. A supplied absolute path is request data, not proof of authority. Resolve with qualified acquisition and mount/ancestry policy; reject unsupported transitions. Do not infer authority from a common textual prefix, canonicalized path or client registration alone.

### Execution contract

- Bind request to operation, attempt, decision and authorized client/session scope. Validate source identity, original parent/name relationship and destination parent scope independently. A conflict rename changes destination naming only within its authorized scope; it does not refresh source authority.
- Enforce destination exclusion for no-replace semantics and qualified source mutation authority through the effect. No-replace does not condition source identity. Replacement requires Stage 1C.3 approval; never silently overwrite on collision.
- Detect source/destination aliases, same-name and same-object cases, case-only rename and directory ancestry cycles using qualified semantics. Define no-op behavior and case-folding policy per backend; do not infer equivalence from string comparison. Do not implement case-only rename through unguarded temporary moves.
- A destination override affecting descendants must preserve the authorized mapping from source scope to destination scope. Revalidate affected pending work and conflicts; stale continuations cannot write into the old or new scope without valid authority. Preserve actual effects and recovery obligations from superseded attempts.
- Cross-device relocation requires the separate Stage 1B.4 contract. Do not automatically convert a failed atomic rename into copy/delete without authorized move semantics and qualified capability.
- Temporary names, rollback and cleanup require original or separately established authority, recovery reservation and operation-history integrity. Do not use a temporary unauthorized mutation to discover whether a rename is safe.

### Outcomes and QA

Reject invalid component, out-of-scope destination, stale decision, source/parent replacement, unsupported guard and collision distinctly. Preserve pending conflict on invalid response where its original evidence remains valid; otherwise invalidate it and require fresh evidence. No blocking filesystem validation in UI/coordinator admission locks.

QA: valid sibling rename, explicit relocation where supported, absolute/out-of-parent override, dot components, stale and mismatched decisions, ancestor substitution, mount transition, case-only rename, aliases, directory cycles, destination collision and descendant redirection. Observe transient effects independently; distinguish lexical rejection from mutation guard qualification. Native FreeBSD fallback remains a separate capability gate.

Open: consumer-approved relocation scope, platform component rules, case-only semantics, destination mapping representation and service authorization details. A07 remains source-level potential risk; no production change or runtime qualification.

## Stage 1C.5 — metadata mutation permissions (2026-12-07)

Normative draft. Metadata permissions are distinct from object authorization. Permission to change a field does not authorize changing that field on a replacement object. An expected metadata transition is not proof that an authorized operation caused it.

### Effect classes

| Effect | Required policy |
|---|---|
| Namespace insertion, removal or rename | Explicit parent/name authority; permit only qualified incidental parent metadata transitions. |
| Owned object initialization | Explicit fields, values and ordering within established creation ownership; no authority over replacement objects. |
| Existing destination merge | Preserve existing directory metadata except authorized incidental effects or separately approved explicit changes. |
| Copy metadata preservation | Specify source observation/version, destination fields, fidelity and failure policy; do not silently grant privilege or broaden access. |
| Recursive deletion | Permit incidental metadata changes to authorized parents; do not infer authority to modify unrelated descendants. |
| Cross-device transfer | Distinguish new destination identity and permitted metadata transitions from original source identity and detachment authority. |
| Explicit metadata edit | Bind target identity, applicable namespace scope, fields and permitted values to the user decision. |
| Rollback/recovery | Require separate authorized effect and current evidence; never restore metadata blindly from stale observations. |

### Evidence and enforcement

- Separate stable incarnation evidence from mutable change evidence. Directory ctime, mtime, size and link count may change during authorized child operations; neither matching nor differing values alone establish continuity. Do not replace original authorization with a post-effect stat. Birthtime availability alone does not establish sufficient incarnation evidence.
- Specify explicit metadata fields and permitted transitions, including mode, ownership, timestamps, ACLs, extended attributes, security labels and flags where supported. Distinguish requested changes, kernel side effects and unrelated changes. Do not use a blanket ignore-metadata rule.
- A descriptor-bound metadata operation can target a pinned object without a leaf pathname race; it still requires original object authority and any required namespace/mount continuity. Reopening a path and comparing device/inode alone is insufficient where incarnation or ancestry is required.
- Metadata operations may affect every hard-link alias of an object. Consumer policy must authorize object-wide effects or reject where required alias scope cannot be established. Never infer exclusive ownership from a single observed name.
- Preserve existing access restrictions until authorized finalization. Specify ordering and failure semantics for ownership, mode, ACL and other security-sensitive fields; backend-dependent implicit changes must be qualified. Do not claim exact metadata preservation when fields are unsupported or failed.
- Distinguish finalization from durability. A sync operation must target the qualified object or namespace required by the persistence contract; a successful sync of a reopened replacement cannot establish original effect durability.
- Where authorized effects and concurrent external changes cannot be distinguished, classify evidence as uncertain rather than attributing all changes to the operation. Retain obligations and reject dependent mutations requiring unavailable claims.

### QA and consumer policy

Coordinate with QA increment 4.5: define permitted metadata transitions separately from identity and independent history evidence. Include merge into existing directory, recursive child removal, directory detachment with missing birthtime, cross-device metadata fidelity, unrelated sentinel preservation, hard-link aliases, finalization after relocation/replacement, failed metadata application and wrong sync target. Positive controls must distinguish legitimate metadata change from unauthorized object substitution. Do not treat a metadata allowlist as a causal oracle.

Open: per-consumer field policies, platform side effects and supported metadata fidelity, incarnation alternatives, alias scope, ordering and failure behavior. LS-A07/A08 remain source-level findings; no production changes or qualification.

## Stage 1C.6 — authorization consistency review (2026-12-07)

Internal drafting review complete; independent acceptance pending. Reviewed 1C.1–1C.5 against S01–S10, Stage 1B, the live search audit at 63a220ec and QA Stage 1A verification plan. Updated core normative text to reference descendant scope, displayed conflict evidence and metadata permissions.

### Cross-contract conclusions

- Original authorization, current evidence, effect enforcement, metadata permissions and recovery ownership are separate. No transition in one automatically grants authority in another.
- Dynamic descendant admission is a distinct policy, not a mechanism to replace an already admitted child's authority. Destructive dynamic membership requires owner approval. Bounded discovery does not imply snapshot semantics.
- A conflict decision is scoped to presented evidence. Standing policy may apply to a genuinely new conflict only under approved policy; a changed suspended target must not be silently reapproved. A vanished collision permits no-replace creation only under independent original creation authority.
- Sibling rename is a proposed restricted request class, not an assertion about current service behavior. Explicit relocation requires separately established scope. Descendant remapping must fence old attempts without discarding their actual effects.
- Permitted incidental metadata transitions do not establish causal attribution or incarnation. Object-wide effects on aliases require explicit scope. A retained descriptor can establish live object continuity under qualified semantics but does not prove namespace continuity.
- Cancellation revokes future dispatch at defined boundaries; it does not erase effects or recovery responsibility. Worker-owned cleanup still requires mutation authority. No coordinator-thread filesystem cleanup or blocking admission validation.
- Every destructive effect requires a qualified enforcement boundary. Additional checks, no-replace, exchange and capture-and-verify are not general conditional identity primitives.

### Remaining decisions and entry to Stage 1D

Stage 1C drafting complete, not implementation approval. Consumer policy decisions remain open: descendant membership and relocation, conflict standing answers and expiry, type-changing replacement, metadata fidelity and alias scope, rename request classes, and interim restrictions. Live search reachability and restriction proposals remain pending. QA 4.5/4.6 evidence and independent review remain outstanding.

Stage 1D must classify actual capabilities per operation, platform/backend and threat model. Separate API availability, observed semantics and qualified enforceable guarantees; record unsupported and unknown cases explicitly. Prioritize source/destination conditional mutation, containment, live and persistent identity, owned creation, cross-object continuity, metadata and durability. A capability matrix must not presume that all mandatory guarantees are implementable. Present user-visible restrictions and feasibility tradeoffs for owner approval before production selection.

Stage 1A closure remains independent. Stage 1E–1H remain open. No production changes, tests, instrumentation approval or platform qualification.

## Stage 1D.1 — capability classification and access-history integrity (2026-12-07)

Normative draft. S01–S04 and S10 also require access-history integrity. Unauthorized content reads, directory enumeration, link-target reads and other protected access are violations even without namespace mutation. Define separately the minimum metadata inspection permitted for identity acquisition; this is not blanket permission to read replacement contents. Acquire the least-privileged reference available, establish original authority before protected access, and enforce required scope through the access. Opening an object may itself have effects (including device access or truncation); do not use an effectful open as an identity probe. Account for incidental metadata effects under 1C.5. QA must independently observe relevant access as well as mutations; final-state manifests and production reports alone cannot qualify either history. Missing required coverage leaves qualification incomplete. No observation mechanism or hook approved.

### Capability classification

Record API availability, documented semantic scope, source implementation, runtime support and independent qualification separately. A capability is scoped to operation, kernel, backend/mount, access mode, threat model, evidence lifetime and failure model. Use unsupported when a required guarantee is absent, unknown when evidence is insufficient, and qualified only with applicable independent evidence. API presence or successful probe does not establish stronger semantics. Runtime loss invalidates dependent authority; do not silently downgrade.

### Initial source inventory

Inspected src/platform/AGENTS.md, safe_fs.h, safe_fs.c and fs.zig on the feature branch before this increment. Source observations only; no new native execution.

| Interface | Existing behavior | Missing guarantee |
|---|---|---|
| safe_fs open_root (Linux) | Component-wise directory open, nofollow | Original root identity, continuous ancestry, explicit mount-crossing policy; opens directories before original identity validation |
| safe_fs open_child (Linux) | openat2 BENEATH/NO_SYMLINKS/NO_XDEV | Original authorization and post-acquisition namespace continuity |
| safe_fs identity | statx required mask, runtime mount/device/inode/type/uid | Stable incarnation across unpinned intervals or restart; metadata/version policy |
| safe_fs remove_tree_at | O_PATH pin, checks, recursive enumeration, unlinkat; depth <=64, cancellation and removal count | Atomic conditional unlink, qualified writer isolation, original descendant membership, resumable resource contract |
| safe_fs rename_noreplace | Linux renameat2 NOREPLACE | Conditional source identity and parent continuity |
| safe_fs non-Linux | ENOTSUP stubs | Native FreeBSD implementation/qualification |
| fs.stat | Linux statx or FreeBSD fstatat following links | Explicit evidence availability, normalized cross-interface identity, nofollow scope; Linux does not check returned statx mask |
| fs.renameNoReplaceAtomic | Linux renameat2; FreeBSD dynamically resolved renameat2 | Runtime backend support and source identity guard; symbol presence is not qualification |
| fs.renameNoReplace | FreeBSD link/unlink with rollback unlink, or check/rename fallback | Atomic destination exclusion for directory fallback, guarded source/rollback effects |
| fs.copyAttributes | Descriptor-bound xattr copying; unsupported attributes may return success; FreeBSD user namespace only | Explicit fidelity result, source version continuity and metadata authorization |
| fs.syncFilesystem | Linux syncfs error result; FreeBSD sync() then true | Operation-specific durability evidence; FreeBSD wrapper cannot report relevant persistence errors |

Existing safeguards remain. This inventory does not authorize replacing or removing helpers. Source-level limitations do not establish runtime reachability or observed violations.

### Proposed Stage 1D sequence

D2 containment and access acquisition; D3 live/persistent identity; D4 namespace mutation and owned creation; D5 cross-object continuity, metadata and durability; D6 capability matrix and consumer restriction proposals; D7 consistency and independent review entry. These are drafting subdivisions, not approved implementation decisions. Native platform evidence and exact backend semantics remain necessary.

## Stage 1D.2 — containment and access acquisition (2026-12-07)

Normative draft and candidate API analysis, not platform qualification. Inspected src/platform/dirwalk.zig and mounts.zig in addition to D1 sources.

### Distinct claims

Resolution containment (lookup stays within a specified anchor and crossing policy), acquired object identity, current namespace membership, continuous membership through an effect, and authorization to access contents are separate claims. A successful restricted lookup cannot establish future membership. Consumer must specify whether object-bound access may continue after relocation or whether namespace-bound access requires continuous membership. The latter needs an enforceable guard or qualified isolation; repeated checks cannot establish continuity.

### Candidate acquisition mechanisms

| Mechanism | Candidate claim | Limitation |
|---|---|---|
| Linux openat2 BENEATH / IN_ROOT | Restricted resolution relative to anchor, with distinct escape versus rooted resolution semantics | Does not freeze ancestors or establish original authorization; choose semantics explicitly |
| Linux NO_SYMLINKS / NO_MAGICLINKS / NO_XDEV | Restrict link resolution and mount crossings, including bind mounts for NO_XDEV | Does not establish authorized mount identity or future placement; qualify exact final-link behavior |
| Linux O_PATH + O_NOFOLLOW | Least-effect reference to leaf, including symlink object | Not a content-readable descriptor; subsequent access must bind to same authorized object |
| Linux readlinkat on pinned symlink with empty path | Candidate literal target acquisition from same object | Requires supported descriptor semantics and prior link access authority |
| Linux procfd reopen | Candidate conversion of pinned regular file to readable descriptor | Requires trusted procfs, descriptor lifetime, type and access semantics; not general pathname fallback |
| FreeBSD openat/O_NOFOLLOW and candidate O_RESOLVE_BENEATH | Component or restricted resolution | Native version/backend semantics and mount alias handling unqualified |
| FreeBSD O_PATH or other least-effect references | Candidate live identity acquisition | Native availability, symlink and reopen semantics require verification |
| Descriptor-relative stat | Minimal metadata inspection | Not atomic authorization of subsequent open/read; backend effects and evidence masks matter |

No candidate selected. Consult native documentation and qualify exact versions and backend behavior before implementation. Ordinary readable opens of unknown types are not safe probes: device/FIFO opens may have effects or block. Do not use truncation, directory enumeration or link-target reads to establish identity. If conversion from a least-effect reference cannot guarantee same authorized object before protected access, reject that access under the applicable policy.

### Existing traversal and mount interfaces

dirwalk.Reader enumerates an already-open directory via getdents64 or fdopendir/readdir; it does not establish authorization. FreeBSD duplicates the descriptor, sharing the underlying open-file description and offset; do not assume independent cursor state. Linux statAt/statFd request fields with STATX_DONT_SYNC but do not validate returned field or attribute support masks. mount_root false is not proof of no mount boundary. FreeBSD reports mount_root false and device identity only. Device equality cannot exclude mount aliases.

mounts.idOfFd checks Linux STATX_MNT_ID availability; FreeBSD returns null. Table.find uses textual mountpoint prefix matching for scheduling/display, not authoritative containment. Table.load has a bounded read loop but does not distinguish a truncated table from a complete table at the cap. Do not promote scheduling hints or partial snapshots to authorization evidence.

### Traversal and access boundary

Validate authorized root before enumeration; retain cursor ownership and scope through yields. Directory names returned by enumeration are observations, not authority. Copy borrowed names before buffer reuse where required; bind child evidence to actual acquired object. For each protected access establish type, original authority and required ancestry/mount claims before reading. A read followed by rejection is not prevention. Distinguish permitted minimal identity probes from protected access in QA policy. No symlink following or mount crossing unless explicitly authorized. If relocation is permitted, define the exact object-bound scope and prevent admission of unrelated new descendants under stale path mappings.

Retries on transient resolution errors must be bounded and preserve original authority. Unsupported flags, missing evidence or uncertain backend semantics must not trigger a weaker unrestricted open. Report unavailable evidence separately from absent object. Blocking acquisition and enumeration remain worker-side.

### Qualification

Independent tests: root/intermediate relocation during lookup and after acquisition, same-device bind mount, mount replacement, magic links, final symlink literal access, FIFO/device substitution without effectful open, pinned regular-file conversion, cursor resume and cancellation, unsupported flags, missing statx fields and truncated mount tables. Verify authorized positive access and independently detect unauthorized reads/enumeration even when final state is unchanged. Native FreeBSD and mount namespace fixtures remain prerequisites for relevant claims. No production instrumentation approved.

Open: consumer relocation policies, minimal metadata inspection policy, exact native API semantics, least-effect reference conversion, continuous namespace enforcement and resource limits. No runtime qualification or production edits.

## Stage 1D.3 — live and persistent identity (2026-12-07)

Normative draft. Identity claims have distinct lifetimes: a live pinned object, a namespace relationship, an unpinned observation interval, and a restart-persistent incarnation. Do not use one claim as another.

Linux descriptor-bound statx and FreeBSD fstat are candidate live evidence. Device/inode/type comparison is useful while the original object remains pinned under qualified backend semantics; it is not a general proof across close/reopen. Mount IDs distinguish runtime mount instances when supported, not persistent object incarnations. Linux unique mount IDs are a candidate improvement for runtime reuse, not restart evidence. Validate returned field masks and distinguish unavailable from zero. Normalize device representation explicitly across interfaces.

Birthtime, ctime, size, owner and mode are not universal incarnation tokens. Birthtime may be absent or insufficiently discriminating; ctime changes legitimately, especially during directory child mutation. Neither accepting all ctime changes nor rejecting every change solves authorization continuity. Require an independent qualified continuity claim; otherwise reject dependent effects. LS characterization informs this contract but does not qualify an alternative.

Candidate persistent file handles (Linux name_to_handle_at/open_by_handle_at, FreeBSD getfh/fhopen families) require native documentation, privilege and backend support review, generation/reuse semantics, mount provenance and stale-handle behavior. Do not assume unprivileged availability or introduce elevated helpers. A handle alone does not establish namespace scope or original authority. Persistent records must encode evidence provenance and version, not raw descriptor numbers or reusable mount IDs. Unknown recovery evidence permits preservation/reporting, not destructive replay.

Bound live pins by admission budgets; release only when dependent claims no longer require them or qualified replacement evidence exists. Do not evict pins and reconstruct authority from paths. Descriptor duplication, transfer and close require explicit ownership. Pinning does not freeze contents or ancestry. Content/version consistency requires a separate contract.

QA: inode reuse with and without retained pin, legitimate directory ctime change, missing birthtime/mount fields, alias mounts, descriptor number reuse, stale handles, restart/remount and backend-specific identity reuse. Positive unchanged controls and independent access/mutation history required. No native mechanism qualified or selected.

## Stage 1D.4 — namespace mutation and owned creation (2026-12-07)

Candidate capability analysis. Existing safe_fs and fs.zig inventory in D1 establishes no general conditional source mutation primitive. Linux renameat2 NOREPLACE excludes an existing destination at the effect boundary but does not condition source identity. EXCHANGE atomically swaps names but does not condition either operand's identity. unlinkat and ordinary renameat operate on names; preceding stat or pinned descriptor does not make them conditional. FreeBSD strict rename API availability and backend support remain native qualification questions; link/unlink and check/rename are not equivalent atomic fallbacks.

Creation: O_CREAT|O_EXCL can establish exclusive name creation and return a descriptor for a regular file, subject to qualified backend semantics. This is not continuing ownership of the name after creation. mkdir and symlink creation return no object descriptor; subsequent stat/open may acquire a replacement. O_TMPFILE is a candidate unnamed regular-file creation mechanism on supported Linux backends; publication by linkat requires separate capability, destination exclusion and namespace authority. It does not solve directory or symlink creation or source detachment. Do not assume support or elevated privileges. Reserve recovery capacity before creation; uncertain acquisition retains obligation without authorizing removal of the current name.

Isolation is a candidate guard only if it actually excludes relevant competing writers and aliases for the entire required effect interval. Private permissions, random names, process-local locks and advisory locks do not establish exclusion against same-UID writers. Mount namespaces alone do not exclude writers through other aliases. Capture then verify is an unauthorized mutation if the captured object was not authorized. No general portable conditional mutation solution established.

Distinguish atomic publication, authorized source detachment, authorized replacement displacement, cleanup and durability. A backend may support one without another. Never downgrade a required guard to check-then-act. Preserve source or unresolved owned objects when safe completion is unavailable; report partial effects accurately. Exact user-visible restrictions require owner approval in D6.

QA: independent source and destination substitution at effect boundary, creation-to-acquisition replacement, unnamed publication collision, rollback replacement, same-UID alias writer, unsupported backend, allocation failure before creation and cancellation after effect. Positive authorized operations and transient history evidence required. No production change or native qualification.

## Stage 1D.5 — cross-object continuity, metadata and durability (2026-12-07)

Candidate contract; no backend qualification. Cross-device move is a dependency graph, not an atomic rename. A successful copy, a pinned destination descriptor, and a successful sync do not establish that the published destination remains reachable under the authorized name when source detachment occurs. Require independently qualified source detachment and destination continuity through that boundary. If the backend cannot enforce both, retain source and report incomplete move; do not silently report copy as move. A snapshot can stabilize a read version but does not itself authorize removal of the live source. Per-entry progress cannot authorize recursive removal of uncopied or newly arrived entries.

Descriptor-bound read/write and metadata operations are candidate object-bound mechanisms, not namespace guards. Require original authority, qualified type, permitted alias-wide effects and version policy. Copying attributes through descriptors does not establish a consistent source snapshot; same-length changes can evade length checks. Existing fs.copyAttributes treats unsupported attributes as success and FreeBSD copies only user attributes. Record requested, applied, unsupported and failed metadata fields; do not claim exact fidelity from this interface. Security-sensitive ordering must account for ownership changes clearing privilege bits, ACL/mode interactions and implicit timestamps. Symlink metadata requires a separately qualified nofollow mechanism; do not reopen its target. Deferred finalization must retain evidence and ownership, not reconstruct paths.

Durability claims distinguish data, object metadata, namespace publication, recovery record and dependent effects. Candidate fsync/fdatasync and parent-directory fsync require exact filesystem semantics and error handling; cross-parent rename may require both parents. Linux syncfs reports a filesystem-wide result, not a per-object causal receipt. FreeBSD sync wrapper cannot establish operation-specific success. Close, successful rename, or a subsequent stat is not a persistence barrier. Remote acknowledgement and local cache flush need backend-specific contracts. No silent fallback to global sync or best-effort success. Record uncertainty on ambiguous errors and preserve obligations. Apply Stage 1B ordering before irreversible detach or discharge; a preservation-only restart policy requires owner approval.

QA: source mutation during copy, destination substitution after publication and before detach, metadata alias effects, same-length attribute changes, unsupported metadata, deferred symlink finalization, sync failure at each dependency boundary, crash/restart windows and independent history. Process termination is not power-loss qualification. LS-0003 characterization pending local evidence; QA-0003 fixture baseline 88 tests is not production qualification.

## Stage 1D.6 — operation capability matrix and restriction proposals (2026-12-07)

Draft for consumer review; not release policy. Apply per operation and backend, not blanket OS labels. Linux candidate APIs in D2–D5 are not qualified; FreeBSD shared safe_fs stubs are unsupported and other candidate APIs unknown. Local, network, FUSE and overlay backends require separate semantics evidence. No backend is presently qualified for the complete hostile-writer contract.

| Operation | Mandatory capability | Proposed response when missing | Restoration criterion |
|---|---|---|---|
| Search / size enumeration | Authorized root and child access, crossing policy, freshness | Skip or stop affected scope; mark incomplete, never publish exact size from incomplete evidence | Qualified acquisition, traversal and publication fence |
| File / symlink copy | Authorized source access, owned destination creation, required metadata policy | Reject before protected access or creation; retain/report partial owned output if already created | Qualified source reference, creation and finalization |
| Same-filesystem move / rename | Conditional source mutation, destination exclusion or approved replacement, parent continuity | Reject before namespace effect; no implicit copy | Qualified guard covering all operands |
| Replace / merge | Original displayed collision authority, descendant and metadata policy, guarded effects | Reject changed or unguardable collision; preserve unrelated entries and report partial progress | Qualified collision and per-effect guards |
| Cross-device move | Copy requirements plus destination continuity, durability and guarded detach | Reject move before effects when known unavailable; if discovered after copy, preserve source and report incomplete move | Qualified dependent boundary and recovery |
| Trash / restore | Guarded detach/publication, owned metadata, recovery | Reject affected transfer before mutation; preserve unresolved payload and metadata | Qualified source/destination and recovery protocol |
| Permanent delete / staging cleanup | Original membership, conditional removal or qualified isolation, retained obligation | Reject before removal; retain cleanup obligation and expose unresolved state | Qualified per-effect guard and ownership discharge |
| Restart recovery | Persistent evidence, record provenance, exclusive execution ownership | Preserve/report unresolved records; restrict affected domain, no stale path replay | Qualified persistent identity and recovery store |

Restrictions are capability predicates, not claims of current reachability. LS owns precise consumer-specific interim proposals; FS does not impose these on its branch. Stage 1A urgent mitigation remains independent. Existing safeguards remain; no weaker fallback. Known unavailable capability must reject before first dependent effect; late discovery preserves actual effects and obligations. Do not silently change operation type. User-visible outcome must distinguish unsupported, stale authority, partial, unresolved and cancelled.

Owner decision package for later review: (1) permitted object-bound relocation for read-only consumers versus continuous namespace requirement; (2) bounded discovered versus dynamic destructive membership; (3) metadata fidelity policy and explicit partial outcomes; (4) preservation-only recovery when persistent evidence unavailable; (5) operation-specific availability restrictions and restoration criteria. Recommend retaining strict authorization and explicit incomplete outcomes rather than accepting unguarded effects. No decision is assumed; defer final choices until reachability and QA evidence are assembled. No blanket release freeze proposed.

## Stage 1D.7 — internal consistency review (2026-12-07)

Reviewed D1–D6 against S01–S10, 1B recovery and 1C authorization. Candidate acquisition cannot substitute for original authority; object-bound access cannot imply namespace continuity; atomic destination exclusion cannot imply conditional source mutation; creation success cannot imply continuing name ownership; sync cannot imply destination continuity; persistent handles cannot imply namespace authorization. Missing evidence must remain explicit. Access-history and mutation-history qualification are independent of final-state correctness. Existing platform interfaces remain useful within their actual scope.

Stage 1D drafting complete, not native qualification or approval. No API, backend, language, privilege escalation, restriction or synchronization adapter selected. Native documentation and execution evidence remain required before capability selection. Stage 1A closure, LS reachability/restriction proposals, QA history feasibility and independent review remain open. Next authorized design work: Stage 1E baseline measurements and enforceable budgets; then 1F notification uncertainty, 1G independent QA contract and 1H review. Stage 2 remains unauthorized.

## Stage 1E — baseline measurement and enforceable budgets (2026-12-07)

Draft measurement contract, not measured performance. Source inventory refreshed: mutation_hub.zig has 64 slots, 32 precise slots, 4096 path bytes per slot, eight scopes and eight consumers; beginCoverage can wait on a condition variable. These are existing limits, not approved shared filesystem budgets. sizetree_worker.zig retains found/name scratch and reclaims excess capacity; reclamation does not bound peak allocation. takeBudgeted uses 64 as a work argument, not a wall-time bound. safe_fs removal depth cap is 64, not a global descriptor budget. watch.drainBounded limits batches, not elapsed time. No new measurements claimed.

### Accounting and admission

Use hierarchical accounting: service total, consumer/domain, job and attempt. Charge allocated capacity (including allocator overhead where measurable), retained evidence, names, indexes, cursor buffers, task/result queues, pins/streams, recovery records and pending conflict decisions. Count shared immutable objects once with explicit lifetime; charge ownership transfers without double release. Include transient resize peaks and reserved but unused capacity. Bound descriptors separately from memory. Reserve worst-case obligation and completion capacity before dispatch; recovery reserve cannot be consumed by ordinary work. On exhaustion yield/reject before dependent effects, or preserve an already incurred obligation. Never evict authority to make room. Checked arithmetic and allocation failure paths are mandatory.

Use bounded work slices measured in entries, bytes, syscalls and state transitions; no hard elapsed-time claim for blocking kernel calls. Fair scheduling across independent domains; cap retry rate and queue age without discarding unresolved obligations. No filesystem I/O under UI, hub or admission locks. Publication lease covers prepared state swap only; measure contention and producer latency before changing existing global publication admission fence. Cancellation latency separates request-to-observation, in-flight syscall tail and cleanup/retirement. Shutdown stops admission, fences new dispatch, drains completions and transfers unresolved obligations before releasing owners; no unconditional join deadline claim.

### Baseline workload and evidence

| Workload | Required measurements |
|---|---|
| Flat trees: 1k, 10k, 100k, 1M entries where feasible | Peak allocated bytes/RSS, bytes per entry, syscall counts, throughput, first result latency |
| Deep trees and mixed width/depth | Peak descriptors/stack, cursor state, resume cost, cancellation |
| Concurrent search, size, copy and mutation | Queue high water, producer wait p50/p95/p99/max, publication lease duration, UI latency, fairness |
| Collision storm, cancellation, failed cleanup | Conflict/obligation capacity, rejection boundary, recovery reserve, retry cost |
| Mount loss, slow backend, stalled sink | Outstanding work, cancellation observation and syscall tails, unrelated domain progress |
| Restart with pending records and corrupt/full store | Recovery scan bounds, retained ownership, admission fencing |

Run matched baseline/candidate fixtures with exact SHA, build mode, OS/kernel, filesystem/mount, hardware, cache state, workload seed and repetitions. Separate warm/cold observations; report distributions and sample counts, not single best runs. Record unavailable counters and skipped workloads. External measurement tools are candidates only; no production instrumentation or dependency approved. Historical test counts are correctness evidence, not latency/memory measurements. Numeric workload sizes above are proposed fixture sizes, not runtime limits.

Budget acceptance requires measured baseline and candidate high-water accounting, explicit numeric caps per resource/domain, approved regression thresholds, positive throughput controls and exhaustion tests. Numeric runtime limits remain open; no fabricated measurements. Stage 1E drafting complete; measurement execution and budget approval pending.

## Stage 1F — notification uncertainty and integration (2026-12-07)

Draft. watch.zig registers by path, supports bounded drain and overflow/lost flags. Registration is not descriptor-bound identity. mutation_hub.zig tracks internal mutation tokens and consumer delivery; it is not a kernel namespace guard. sizetree_worker currently registers watch separately from acquisition under service mutex (Stage 0 finding). Preserve existing freshness fences until equivalent or stronger qualification.

A watch claim binds consumer/domain, acquired object evidence, backend registration generation, baseline and coverage scope. Candidate descriptor-associated registration must prove that the backend watches the same object, including rename/unmount and watch-ID reuse semantics. Linux procfd path registration and FreeBSD descriptor-based notification are candidates requiring native verification, not selected mechanisms. A path registration followed by stat is not proof of same-object watch. No blocking registration under service/hub locks.

Establish baseline with registration/acquisition ordering and a qualified reconciliation interval; events between baseline and publication must be accounted for. Notifications are invalidation hints, not original authorization or complete history. Coalescing, overflow, lost watch, ambiguous mapping, backend failure, registration replacement and sequence exhaustion invalidate affected coverage. Unknown scope conservatively expands uncertainty; unrelated domains remain usable only with independently established coverage. No exact size or complete search claim while relevant coverage is uncertain. No mutation permission from freshness.

Recovery: mark affected coverage uncertain before publishing dependent results; stop stale continuations, schedule bounded re-registration/reconciliation, establish new generation and baseline, then publish only prepared state under existing publication gate. Reject stale callbacks/results by generation while retaining actual effects/obligations. Avoid repeated full scans and global invalidation when qualified precise coverage exists. Internal producer tokens must complete delivery or retain explicit uncertainty; shutdown drains ownership, not merely queue entries. Consumer policy owns presentation of incomplete results.

QA: registration/acquisition substitution, event before baseline, overflow and watch reuse, rename/unmount, lost delivery, concurrent producer/publication, stale generation, sink failure, bounded recovery and unrelated domain progress. Independent access/mutation observation is separate from production notification coverage. No adapter approved. Stage 1F drafting complete; native registration semantics and consumer integration review pending.

## Stage 1G — independent qualification contract (2026-12-07)

Draft review input for QA, not a replacement for QA-owned plans. Qualification unit: exact candidate SHA/build, operation/attempt, backend/mount and threat model, required capability, original authority, effect boundary and failure model. Require independent observation of protected access and mutation histories, final state, partial effects, recovery ownership and resource bounds. Positive authorized controls are mandatory. Production self-report is supporting evidence only. Observation loss or unobservable required effects means incomplete; known violation remains failure even with incomplete coverage.

Maintain separate source finding, reachability, controlled reproduction, independent verdict and remediation qualification levels. Record skipped cases with reason and capability scope. A successful Linux fixture does not qualify FreeBSD, remote backends, power-loss recovery or hostile same-UID isolation. Test hooks require separate review of exact boundary, unchanged production semantics, bounded arrival/release, no race narrowing or added protection, and build provenance. No new production adapter approved.

Qualification matrix covers S01 original authority; S02 identity availability/lifetime; S03 containment and protected access; S04 bounded traversal; S05 guarded effects; S06 owned creation/recovery; S07 capability/outcomes; S08 notification uncertainty; S09 budgets/liveness; S10 independent evidence. Each claim needs positive/negative controls, explicit observation scope and failure verdict. QA owns independent method and interpretation; FS supplies contracts and candidate boundaries; consumers supply policy and production regressions. QA-0003 88-test baseline qualifies fixture/control suite only. LS-0004 reports 1047 passed/6 skipped in both modes and build success for its positive regressions; does not establish native fallback across backends or adversarial history.

## Stage 1H — draft review package and remaining gates (2026-12-07)

Internal drafting review entry, not approval. Stage 1B–1G now contain draft contracts; Stage 1A closure and Stage 1E measurement execution remain open. No general conditional source mutation, continuous namespace guard, cross-object continuity or persistent incarnation mechanism qualified. Do not select an implementation based on candidate API availability. Existing safety checks remain.

Review sequence: consumer policy and reachability review; native capability documentation and targeted evidence; measured numeric budgets; QA independent observation feasibility and qualification plan; resolve contradictions and owner policy choices; owner approval of concrete Stage 2 scope. Stage 1A urgent mitigations do not wait for this sequence. No blanket restriction or merge authorized.

Request LS review of D6 operation predicates and F notification recovery against consumer reachability and interim proposals; request QA review of E measurement evidence, F coverage uncertainty and G qualification boundaries without changing QA independence. Folder Size, Native Trash and staging consumer review remain required. Owner choices from D6 and 1C remain pending; consolidate after evidence, not routine approval requests. Next authorized work: source-level Stage 1A reachability refresh against current master and consumer revisions, native documentation capability verification, measurement feasibility planning and incorporation of independent review. Stage 2 remains unauthorized. No production code or runtime tests in this batch.

## Stage 1A refresh — staging cleanup (2026-12-07)

Master pinned fcc4a9990b7998272b8fb6ae4a0bb292eff961ba. Direct source inspection, not runtime reproduction. A01 and A02 remain source-confirmed risks at this revision.

- io_coordinator_tasks.zig:34–99 retains handle and copied path, schedules delete_tree with another path copy and transfers ledger ownership. No original filesystem identity in this task. io_service_tasks.zig:181–185 calls ops.deleteRecursive on that path. Retry ownership improves lifecycle but does not authorize the current object at the path.
- io_coordinator_tasks.zig:396–409 releases ordinary window staging worker ownership when no retained archive cleanup record exists, without distinguishing deletion failure in that branch. A02 scope includes this separate discharge path; exact callers and failure reachability require follow-up.
- io_operation_executor.zig:36–53 ArchiveStagingLease.deinit ignores deleteRecursive failure, frees path and releases ledger. The terminal release path at 402 instead propagates deletion failure before freeing/removing. Do not conflate these paths. takeStagingForCleanup transfers ledger ownership and path, not filesystem identity; finishStagingCleanup at 455 releases worker ownership. Audit actual callers before classifying reachability.

Proposed interim boundary: no destructive cleanup dispatch without original object and descendant authority plus qualified effect guard. Retain obligation and report unresolved when guard unavailable. Do not merely disable cleanup while allowing unbounded staging admission: reserve recovery capacity and reject new staging when unavailable. No restriction implemented or approved. QA must observe transient unauthorized access/mutation and retained ownership independently.

LS-0006 adds planner lstat/readlink separation and exact admission-chain evidence; incorporate protected planner access before graph admission, not just worker mutation. QA-0007 identifies E01/F01/P1 and G01/P0 qualification gaps; accepted as evidence gaps, not production defects. QA-0008 151/151 fixture controls passed, not production qualification. Stage 1A remains open: trace cleanup callers/shutdown, refresh Trash/delete/conflict/detach paths and current staging branch; native evidence and measurements pending. Owner authorizes autonomous roadmap continuation subject to technical and independent QA gates; no merge authorization or waiver of safety evidence.

### Stage 1A refresh — staging callers and shutdown

Master fcc4a9990b7998272b8fb6ae4a0bb292eff961ba. Source-level reachability, not independent reproduction.

| Route | Evidence | Disposition |
|---|---|---|
| Archive terminal cleanup | io_coordinator_archives.zig pumpArchives waits for scan, detaches lease, deleteStaging:353–379 retains record before schedule, restores lease on failure | Preserve retry ownership; path-only deletion remains A01 |
| Window disposal / close | io_coordinator_resources.zig:31–69 validates holder, removes window_held record, takes ledger ownership, submits delete_tree; closed-window sweep invokes same route | A01/A02 reachable through ordinary disposal; no independent retry record. Worker failure or task admission OOM reaches finishCleanupResult without retained record and releases ledger |
| Worker result / discard | io_coordinator_tasks.zig:215–221, 245–265, 396–409, 491–499; io_service_tasks.zig:234–249 | Normal result, admission failure and discarded result share completion boundary; preserve actual outcome and obligation |
| Executor teardown | io_operation_executor.zig:202–210 calls lease.deinit after cancellation/join; lease.deinit:42–53 ignores deletion error | A02 conditional on remaining lease at teardown; normal coordinator idle gate may prevent this route; do not claim ordinary shutdown reaches it |
| Coordinator drain | io_coordinator.zig:253–311 pumps cleanup until idle; lifecycle.zig:22–51 cancels work but does not discharge cleanup; isIdle:146–158 requires zero cleanup records | Persistent retry failure can prevent idle indefinitely, including abort. Existing test explicitly checks pending cleanup prevents idle; no measured hang |
| Final teardown | coordinator thread deinitializes pools/backlogs before runtime; runtime.zig:28–36 asserts empty ledger; outer deinit frees maps | No durable transfer shown in these paths. Idle predicate does not explicitly count window_held or ledger records; investigate remaining holders and assertion reachability before declaring defect |

Additional concern: window disposal removes path record before fallible ledger transfer. Inspect ledger takeFromWindow conditions before classifying reachable ownership loss. Do not assume holder check proves transfer success.

Required shared contract: reserve cleanup ownership before detaching any holder; retain original filesystem authority and recovery evidence independently of job/window lifetime; no unguarded deletion or path-only retry. Permanent failure must transition to explicit unresolved ownership with bounded recovery capacity. Shutdown may complete only after qualified transfer/persistence of unresolved obligations or an explicitly approved preservation policy; do not solve hang by discarding ledger entries. No production change or new restriction.

QA targets: ordinary window close and explicit disposal, task admission failure, worker partial deletion/failure, discarded result, repeated failure during drain/abort, holder transfer failure, unrelated work progress, restart preservation. Verify history and ownership independently. Existing retry and idle tests remain positive controls, not proof of safe deletion. Remaining step 1 follow-up: ledger transfer conditions, actual direct release callers, staging feature branch comparison and startup sweep.

### Stage 1A refresh — ledger and staging feature comparison

Master fcc4a999: io_resource_ledger.zig takeFromWindow is allocation-free; checks record existence, owner, holder and non-window destination. In disposeWindowResource the preceding holder check and fixed operation_worker destination satisfy these under coordinator-exclusive execution. Retract ordinary allocation-failure hypothesis at this transfer boundary. However takeFromWindow does not check borrows; removeOwnedResource does. Investigate actual borrow admission and disposal overlap before claiming reachable deletion under a borrower. Ledger release failure is not filesystem rollback.

Staging feature pinned df2e067b72513982c41d11896caf44cd2f8ad55a. io_coordinator_resources.zig adds job holds and pending disposal, seals admission, retains cleanup record before takeFromWindow, removes window path only after successful transfer. This addresses the master ordinary window retry-record gap at source level; not qualification. acquireStagingHolds still uses lexical path containment in this inspected function; aliases and actual admission integration require separate review. sweepClosedWindow loops until windowResources returns zero, but pending disposal can retain window ownership while job holds or seal prevent progress. Source-level liveness candidate: coordinator may repeatedly request disposal without returning to pump job completions. Verify requestDisposal and windowResources implementation and positive close-with-hold tests before assigning severity.

io_staging_namespace.zig explicitly treats authenticated names as candidates, not object authority. io_staging_key.zig opens components nofollow and validates metadata; created flag followed by separate open and fchmod is not conditional acquisition. recoverTemporary validates pinned regular file and link relation then unlinkat by name; private mode and cooperating flock do not exclude hostile same-UID replacement. These are shared contract gaps, not reproduced defects. Key load ordinary open before type validation also requires least-effect acquisition review. No new implementation or competing primitive.

Next: verify feature ledger pending-window enumeration and close-with-hold behavior, startup sweep and direct release callers; then remaining Stage 1A routes. No runtime qualification.

### Stage 1A refresh — pending disposal loop resolution

At staging feature df2e067b, io_resource_ledger.zig:191–205 excludes disposal_pending records from windowResources; requestDisposal:270–275 marks pending before returning. The suspected repeated close sweep of a held resource is therefore ruled out at this boundary. io_coordinator.zig:284 onward pumps tasks/executors after sweep and pending disposals at 311. takeFromWindow:174–182 rejects outstanding job holds. Existing positive tests io_coordinator_resources.zig:281–375 exercise close with two consuming jobs and deferred cleanup; 518–532 distinguish unprepared queued loss characterization from prepared window/endpoint admission. io_resource_ledger_tests.zig:84 onward explicitly checks pending enumeration exclusion. Tests inspected, not executed in this increment. Do not confuse job holds with borrows or namespace authority. Remaining direct release, startup recovery, borrow admission and bounded retry evidence open.

### Stage 1A refresh — direct release and startup recovery assumptions

Master fcc4a999: inspected io_runtime, io_coordinator archives/resources/requests/results/tasks, io_service commands/tasks, app_archives, archive and executor. No production call to executor releaseResource, takeStagingForCleanup or finishStagingCleanup found in these modules; direct callers identified in executor tests and io_staging_cleanup_tests. This is a scoped search, not repository-wide absence proof. Active coordinator cleanup remains primary A01/A02 route. Executor finishStagingCleanup and coordinator tasks comments explicitly defer failed cleanup to a later startup sweep (roadmap phase 5). No sweep found in inspected Files main/app/app_service/coordinator/ops/archive modules. Do not credit promised startup recovery as implemented; inspect archive extraction/platform startup and service initialization next. No actual borrow call found in inspected coordinator/service modules; ledger-only tests are not production reachability evidence. Preserve distinction between live holds, borrows and recovery obligations. LS-0007 path-only admission findings consistent with original authority contract. No runtime test or behavior change.

### Stage 1A refresh — staging creation and Trash effects

Master fcc4a999 archive.zig:359–370 temporary allocates template, mkdtemp creates directory, then dupe allocates retained path; allocation failure attempts rmdir(template) ignoring result and frees template. executeArchive:1116 returns failWork on temporary error. A02 additional source route: successful creation followed by allocation failure and failed rollback can lose cleanup path; name-based rollback also lacks conditional identity. Reserve retained recovery representation before creation. No runtime reproduction. Service.init:252–275 initializes mutex/wake descriptors only; inspected src/startup.zig, startup_tasks.zig, startup_warmup.zig and session/startup.zig contain no staging sweep reference. No qualified startup recovery identified, scoped source search only.

Trash restoreEntry:246–298 lstat payload then reads metadata, creates parents, generates unique destination and calls moveItem without original payload identity. Failure defer rmdir on recorded created paths without identity guard. removeMetadata:302–306 unlinks metadata by name and ignores failures; removeDirectorySize:320–353 reads snapshot, writes O_EXCL PID temp, closes then rename replaces directorysizes without original version/identity guard, failure unlinks temp by name. Concurrent legitimate writers may lose updates; hostile replacement may cause unauthorized metadata mutation. O_EXCL protects initial creation only. deleteEntry:359–367 treats missing payload as done and removes metadata by name. A03/A04 remain source-level candidates; independently observe payload, metadata, parent rollback and cache publication history. io_coordinator_deletions:35–77 queues payload without I/O; terminal pump retires record, not independent recovery evidence. Next inspect current master Trash changes and worker deletion implementation, then conflict/detach. No production changes.

### Stage 1A refresh — master 4bc8c28da62bb0c512e87a7095a94e1dc37052e3

Linux empty Trash is wired to native C: io_deletion.zig emptyNative/emptyTrash and build.zig:87. FreeBSD empty still invokes GIO then sweepOrphans. Ordinary trash still invokes GIO, permanent delete rm -r batches, selected Trash deletion trash.deleteMany. trash.zig restore and metadata findings remain. Native trash_empty.c pins metadata O_PATH, validates type/uid/link count/mode, compares stat before unlink, verifies payload absent, validates root descriptors, removes payload via safe_fs with depth64 and cancellation. Improvement over broad orphan sweep, not atomic conditional unlink. Dynamic readdir membership and identity acquired at worker time do not establish original authorization; metadata check/unlink and payload absence/unlink gaps remain. Complete pass unlinks directorysizes without identity/version guard; partial pass preserves cache but reconciliation not shown. Native helper returns errno but Zig maps all to TrashFailed, discards removed count. A09 additional outcome defect candidate: run() returns completed if tally.failed==0 even when err nonnull and tally.done>0 (e.g. later batch missing executable); failed batch counts every item done/failed regardless partial effects. Cancelled child may have removed some entries with no per-entry progress. QA independent history and partial outcome required. trash_stage.c absent at pinned master (404); do not infer feature merge. No runtime reproduction. Next conflict and source detach refresh, then feature native Trash comparison and Stage1A closure matrix.

### Stage 1A refresh — conflict, move and detach (master 4bc8c28d)

Manager registerConflict:2874 onward retains paths/kinds and validates token, not original destination identity. mergeConflict:2993 onward and replaceConflict:3040 onward set booleans; prepared operation exposes these flags. io_directory:392 onward opens current destination O_PATH|O_DIRECTORY|O_NOFOLLOW, checks type, derives merged permission record from current identity, not approved identity. io_copy:760 onward checks existing destination; replacement opens current name O_RDONLY|NOFOLLOW|NONBLOCK. A05/A06 remain. renameConflict:3071 onward accepts absolute NUL-free override, redirects descendants; caller scope remains to verify. io_move:makeInputWithPolicy serializes paths/rename-only, execute lstat current source then renameNoReplaceAtomic or generic renameNoReplace; no original identity or conditional source guard. io_detach:makeInput serializes dev/inode/kind/size/mtime/ctime; execute opens parent with final-component NOFOLLOW only, fstatat then unlinkat, directory timestamps deliberately excluded. Preserve checks; A10 remains.

New A11 P0 candidate (source-level): io_copy_existing.sameFile uses size and mtime (coarse tolerance under 2 seconds), not content equivalence. io_copy:760–767 returns completed without copying on .same. Manager has fallback copy and detach operations (1475–1529, 2782, 2841). Verify exact dependency/publication path and whether fallback destinations can reach quick check; if reachable, distinct equal-size/equal-mtime content can be mistaken for transferred data before source detach. Do not claim reproduced data loss. Require explicit non-destructive skip semantics or verified content/destination continuity before destructive detach; independent QA fixture with different bytes and matching metadata. Next trace fallback graph and group publication, then closure matrix and native Trash feature comparison. No production changes or tests.

### A11 reachability refinement — master 4bc8c28d

io_operation_executor:1356 routes EXDEV completion to fallbackMoveToCopy for non-directory. Manager:2818–2858 changes move_entry to copy_file and registers detach_source dependent; addEntryOperation:2336–2340 binds detach to copy operation. Recursive discovery:1487–1503 directly schedules copy_file and detach_source for differing devices. Executor:508–557 prepares ordinary copy input unless explicit replacement or deferred sync; dispatch:1047–1053 invokes io_copy and io_detach. Ordinary copy quick check returns completed on equal size/mtime without writing or content proof. Source detach checks original source metadata, not destination content. Source-level destructive dependency established; exact native fixture and admission/collision ordering remain independent QA tasks. Prefer recursive cross-device merge fixture with existing destination child, different bytes equal length and exact mtime, unchanged source; verify actual source removal and destination bytes, positive controls. Do not rely on EXDEV vs EEXIST ordering for direct root fixture. Urgent consumer mitigation: disable quick-check success for destructive transfer dependencies; ordinary collision handling or independently verified equivalence, preserve source on uncertainty. No implementation or runtime reproduction. Next inspect initial planner graph and dependency completion, coordinate narrowly scoped mitigation and QA, native Trash feature comparison, closure matrix.

### A11 mitigation contract

Master 4bc8c28d Manager.completeWork:3510–3568 treats completed copy as full progress and decrements dependent counts, queues ready detach without distinguishing metadata shortcut from actual publication. Failed/skipped/cancelled propagate unmet dependencies. Therefore ordinary conflict on an existing destination is the narrow safe interim policy for copies with destructive dependencies; Skip must preserve source. Manager already has source_detach_indices keyed by entry; derive policy from graph at preparation, not pathname, device heuristic or UI mode alone. Carry explicit policy in immutable copy input including deferred variant, preserve replacement behavior and validate encoding. Default unknown policy must not authorize destructive shortcut. Regression matrix ordinary copy quick-check unchanged, direct fallback, recursive cross-device merge, skip/cancel, explicit replace, deferred publication and allocation failure; independent QA verifies distinct bytes and source preservation. This addresses A11 only, not A05/A06/A10 or general destination continuity. QA-0010 accepts fixture; LS-0009 investigating feature reachability. Request MOD coordinate ownership of urgent consumer patch to avoid competing changes. No production implementation yet. Next native Trash feature comparison and closure matrix; exact initial planner graph remains to inspect.

### Stage 1A refresh — native Trash experimental staging

Inspected exact 7757f9f026ff075ba1a813e02b511b7414d32e0d trash_stage.c and safe_fs.h, not assumed current feature head. Experimental helper explicitly not production Empty Trash caller. Borrowed source/staging fds, distinct directory identity, same mount, staging uid/mode0700, cancellation before acquisition, expected identity check then atomic destination-excluding rename. Sets staged=1 immediately after successful rename, verifies staged identity then recursive remove; removed count retained on partial failure. Improvements: explicit ownership transition and partial effect count; metadata deliberately outside helper. Limitations: private mode and caller serialization do not establish exclusion of hostile same-UID writers; source check/rename gap can capture unauthorized replacement, post-check detects only after mutation. No qualified durable intent or recovery owner shown; staged flag is effect evidence, not authority to delete current staging name. Runtime identity not persistent per header. Preserve experimental isolation precondition, do not migrate into production until enforceable authorization and recovery contracts hold. LS-0010 confirms A11 compatibility, QA-0010 accepts fixture; MOD ownership response pending, independent audit continues. No production changes or runtime qualification.


### Stage 1A closure matrix — 2026-12-07

Source baseline 4bc8c28d; feature observations retain their individual revisions above. All rows remain open for qualification. E1 denotes source evidence, not reproduced failure. Interim restrictions below are candidates, not authorization to deploy blanket restrictions. QA owns independent evidence; FS owns shared primitives; consumer owners own narrow mitigations. A11 implementation transferred to MOD by owner approval (FS-0018, MOD-0006).

| Finding | Evidence and remaining exposure | Closure requirement |
| --- | --- | --- |
| A01 | E1 staging cleanup uses retained paths | Original creation authority through cleanup, guarded removal; QA V1 history |
| A02 | E1 cleanup ownership lost on failure, creation rollback and shutdown paths | Reserve recovery before effects; retain unresolved ownership through failure/restart; QA V6 |
| A03 | E1 Trash restore reacquires payload and metadata by name | Original payload/metadata authority, destination publication and guarded parent rollback; QA V4 |
| A04 | E1 selected Trash deletion and Empty Trash; Linux native improvement not conditional removal | Explicit membership, guarded payload/metadata removal and cache reconciliation; QA V4 |
| A05 | E1 Replace approval retains path/kind rather than incarnation | Bind approval to acquired collision object; reject changed or unguardable replacement; QA V2 |
| A06 | E1 Merge approval not bound to original directory | Bind directory authority and descendant acquisition/publication; QA V2 |
| A07 | E1 absolute rename override accepted; external reachability unresolved | Trace registered callers; enforce sibling component or explicit relocation authority; QA V5 |
| A08 | E1 FreeBSD generic rename fallback weaker than atomic exclusion | Native backend evidence, strict capability selection, no silent fallback; QA V8 |
| A09 | E1 permanent deletion path batches and ambiguous partial outcomes | Original membership and guarded deletion, accurate partial outcomes; QA V3 |
| A10 | E1 detach check/unlink gap despite source evidence | Preserve existing checks; qualify source conditional mutation and destination continuity; QA V7 |
| A11 | E1 destructive copy dependency can consume metadata-only success | MOD patch qualification and independent cross-device fixture; no general continuity claim |

Closure is per reachable operation/backend/threat contract, not per source file. Record current SHA, caller reachability, original authority, effect boundary, mitigation, independent positive/negative evidence and remaining restriction for each row. Source-level mitigation does not establish E4. Unavailable native capabilities are not PASS. No row is closed by this matrix.

### Destination authorization continuity — LS-0013 through LS-0018

An authenticated transfer session establishes provenance of a decision, not authority over a subsequently resolved filesystem object. Source and destination evidence remain distinct. A selected destination directory is an original authorization operand, not merely a canonical path or a worker-time directory identity.

Retain original destination evidence through request admission, canonicalization, planning, worker dispatch, collision resolution, descendant creation, publication and any dependent source detach. Resolve each component with the required containment and mount policy before protected access. A symlink target requires explicit applicable authority; do not follow a replacement symlink merely to compare its target with an earlier stamp. Canonicalization is not a safe authorization primitive. Pre/post checks can reject sequential substitutions but cannot prove absence of unauthorized intermediate access.

An acquired directory descriptor pins an object, not its current namespace location. Ancestor relocation may invalidate namespace-scoped authority even when device/inode/type remain equal. The consumer must specify whether object-bound relocation is permitted; destructive destination publication defaults to requiring the applicable original namespace authority. Missing evidence must prevent the protected effect, not merely suppress its success report. Preserve partial owned output and recovery obligations without deleting a replacement.

Private Wayland transfer protocol and service-owned evidence can bind endpoint/session/decision provenance; they do not substitute for filesystem acquisition, incarnation, containment or guarded mutation. FS defines the evidence contract; LS owns transport and consumer policy. QA independently observes protected access as well as mutation, including replacement symlink, ancestor relocation, mount alias, stale session, ordinary positive transfer and late publication failure. No production adapter or protocol implementation authorized by this addendum.

Next: verify initial planner graph for architectural completeness (no A11 branch edits), native capability matrix and measured resource baseline. FreeBSD probe delivery HEAD 6756e8c5 is source-reviewed only; await native observations without blocking independent architecture work.


### Stage 1A — initial transfer graph audit

Pinned master 4bc8c28da62bb0c512e87a7095a94e1dc37052e3. io_coordinator_tasks.applyPrepared:281 onward discards cancelled planning result, applies successful plan or ends failed job. applyTransferPlan:296–384 creates tree roots from plan metadata and symlink target. Group destination creation sets rename-only, creates destination operation and each root move depends on it. Ordinary same-device directory move uses move_entry only when atomic destination exclusion capability is advertised; otherwise directory discovery. Regular/symlink same-device move uses move_entry; cross-device move registers copy and detach before queueing. Copy jobs alone call setDeferredSync; move jobs set destination device ID. Recursive move roots register create_directory and detach_source before enableDiscoveredEntryMoves and queueJobWithDiscoveryRoots. Recursive copy registers create_directory and ordinary discovery. Existing dynamic and fallback graph audit applies. Thus initial ordinary destructive file copies have indexed detach dependencies before dispatch; this is source evidence for MOD's A11 review, not patch qualification.

io_transfer_plan.prepare:59–205 optionally realpath-resolves destination then stat; records device ID, not original destination incarnation or pinned authority. Source lstat precedes optional source resolution and separate readlink. Source metadata can therefore describe a different observation from resolved parent or link target. Descendant check uses resolved spelling; mounted-directory rejection compares source and parent st_dev. Same-device selection compares source and destination st_dev. Neither device equality nor lexical containment proves mount-instance equality or continuous namespace authority. Group validates lexical sibling parent and atomic rename capability but does not bind original parent through creation and moves. Preserve current no-op, overlap, unsupported-kind and rename-only safeguards; strengthen, do not replace with weaker heuristics. QA must cover bind/nullfs aliases, ancestor relocation, source replacement before readlink, destination replacement between planning and publication, and partial group effects. These refine A03/A05/A06/A07/A08/A10 and access-history scope; no new reproduced defect claimed.

### Native capability evidence matrix — draft

| Required property | Linux candidate | FreeBSD candidate | Qualification status |
| --- | --- | --- | --- |
| Metadata-only leaf pin | O_PATH, no-follow | O_PATH where available | Native backend semantics and special/symlink controls pending |
| Contained acquisition | openat2 resolution flags | descriptor-relative no-follow, O_RESOLVE_BENEATH candidate | No general namespace continuity established |
| Live identity | fstat/statx with validated masks | fstat, generation/birthtime observations | Not persistent incarnation |
| Mount instance | statx mount ID / unique ID candidate | fstatfs fsid, device observations | FreeBSD equality not instance proof; Linux lifetime/alias scope pending |
| Destination exclusion | renameat2 NOREPLACE | strict native rename capability | Per-backend native tests pending |
| Conditional source mutation | no qualified general primitive identified | no qualified general primitive identified | Do not substitute check-then-mutate |
| Descriptor notification | inotify descriptor-associated registration candidate | kqueue vnode registration | Baseline/coverage/loss semantics pending |
| Durable effect evidence | object and directory sync candidates | object and directory sync candidates | Backend-specific ordering and failure evidence pending |

FreeBSD probe 6756e8c5 provides read-only observations for selected rows, not mutation, containment or notification delivery qualification. Native documentation and independent tests must establish guarantees separately. Resource measurements remain outstanding; no numeric cap selected from this table.


### Native documentation evidence — acquisition and notification

Reviewed Linux openat2(2), FreeBSD 13.4 and 14.4 open(2), and FreeBSD 14.4 kqueue(2) manual pages on 2026-12-07. Documentation evidence is not runtime qualification.

- Linux: https://man7.org/linux/man-pages/man2/openat2.2.html — BENEATH constrains lookup relative to dirfd; NO_XDEV excludes mount traversal including bind mounts. Explicitly request NO_MAGICLINKS rather than relying on incidental BENEATH behavior. EAGAIN on uncertain containment permits bounded retry with the same security policy; EXDEV can indicate containment violation or mount crossing, not necessarily a transfer requiring copy fallback. Preserve operation-specific error context.
- FreeBSD: https://man.freebsd.org/cgi/man.cgi?manpath=FreeBSD+13.4-RELEASE&query=open&sektion=2 and https://man.freebsd.org/cgi/man.cgi?manpath=FreeBSD+14.4-RELEASE+and+Ports&query=open&sektion=2 — O_RESOLVE_BENEATH constrains relative lookup; ENOTCAPABLE denotes escape. O_PATH and O_EMPTY_PATH are documented candidates for descriptor acquisition and conversion. O_SEARCH changes when directory search permission is checked; do not select it implicitly. Final-component O_NOFOLLOW is not a whole-path restriction; FreeBSD documents EMLINK for ordinary final symlink rejection. Exact O_PATH combination semantics and backend support require native verification.
- FreeBSD: https://man.freebsd.org/cgi/man.cgi?manpath=FreeBSD+14.4-RELEASE+and+Ports&query=kqueue&sektion=2 — EVFILT_VNODE identifies a descriptor and reports requested vnode event classes. This supports descriptor association as a candidate, not complete descendant coverage, ordered mutation history or a gap-free baseline.

Do not infer FreeBSD mount exclusion from BENEATH, or continued namespace authority from either platform's successful lookup. Do not interpret an unsupported flag as permission to retry without it. Documented availability is release-specific; runtime backend and evidence lifetime remain separate capability fields. Remaining native documentation: statx mount identifiers/masks, FreeBSD stat/fstatfs identity limits, native rename exclusion, file handles, sync ordering and notification loss semantics.

### Stage 1E — baseline measurement protocol

Measure existing master behavior before proposing numeric production caps. Use isolated synthetic fixtures, never scan the owner's home directory. Record exact commit, build mode, OS/kernel, filesystem/mount type, CPU/RAM, descriptor limit, fixture seed and actual counts. Keep Linux and FreeBSD samples separate.

Workloads: flat 1k/10k/100k entries; nested trees at bounded depths; mixed regular/directory/symlink entries; concurrent search and size consumers; transfer discovery with collisions; cancellation during discovery and publication; slow backend and saturated notification queue. A million-entry run is a later scaling check, not a prerequisite for initial baseline. Separate warm/cold cache observations without requiring privileged cache flushing. Repeat comparable runs and report individual values and median; do not claim tail percentiles from tiny samples.

Collect wall time, CPU time, peak RSS, live descriptor high-water, time to first result, cancellation acknowledgement and actual retirement, queue high-water, retained recovery records, and throughput. Process RSS is not allocator ownership; use existing instrumentation where available and identify unobservable quantities explicitly. External sampling may miss transient peaks; report sampling interval and limitation. No production instrumentation added by this plan. Independent QA verifies accounting and exhaustion behavior separately.

Start with source inventory of existing runners and measurable counters; choose the smallest reusable baseline harness before requesting owner execution. Numeric limits remain unselected. Budget exhaustion must reject admission before effects or retain already-owned obligations; never evict recovery evidence to meet a cap.


### Linux-first identity evidence contract

Owner directs Linux work to proceed independently while Matt reviews the FreeBSD probe. FreeBSD remains an explicit unqualified backend; do not silently map Linux evidence onto it.

Linux statx(2), https://man7.org/linux/man-pages/man2/statx.2.html, confirms returned mask controls field availability, fields need not describe a single atomic snapshot, DONT_SYNC may return cached approximations, and UNIQUE mount IDs are not reused within a boot (Linux 6.8 onward). Ordinary mount IDs correspond to mountinfo and have a different lifetime. Never compare these two ID classes as interchangeable.

Current branch source inventory: fs.zig:32–35 requests UID/MODE/INO without validating returned masks or requesting TYPE; dirwalk.zig:140–151 requests SIZE/BLOCKS/NLINK/INO/TYPE without checking returned masks, uses cached query and reads mount-root attribute without checking attributes_mask. mounts.zig:73–80 validates MNT_ID but returns ordinary mountinfo ID, appropriate for its documented lookup purpose. Do not change that ID namespace in place.

Proposed first isolated implementation: descriptor-bound observation with explicit required/optional field availability, normalized device pair, inode and kind, optional birthtime and typed mount ID (unique/ordinary/unavailable). Preserve errno and distinguish missing evidence from syscall failure. Request normal synchronization for authorization observations; cached traversal metadata is a separate class. No path acquisition, mutation, persistent identity, authority grant or consumer migration in this increment. A borrowed descriptor must remain valid throughout observation and comparison; an observation alone cannot extend its lifetime. Missing required fields fail closed. Equality is evidence of matching fields only, not proof of incarnation across an unpinned interval.

Controls: synthetic missing mask bits, unsupported mount-root attribute, mixed mount ID classes, absent optional birthtime, invalid descriptor, regular/directory/symlink pins, hardlink aliases, different objects, ordinary vs unique mount observations and unavailable unique ID. Native bind-mount controls require independently available fixtures, not privileged setup. Keep legacy consumers unchanged until replacement semantics and resource accounting are reviewed. QA review contract and controls before Stage 2 production integration; outstanding Stage 1 resource baseline and review gates remain.


### Stage 1E — existing Linux benchmark inventory

Branch source io_bench_tests.zig documents REDIWM_RUN_BENCHMARKS=1 zig build bench-files-io. Three windows, concurrent two 256 MiB copies, 10k 4 KiB files, 5k archive entries at scale 1. Reports UI service iteration p50/p99/p999/max, request RTT and unanswered count, refusal duration, worker counts and per-job throughput/state. Fixture root configurable; use private disposable directory with sufficient space. Do not enable stalled daemon options for initial baseline: SIGSTOP/SIGCONT of external daemon requires separate isolated fixture and approval. Deadline report is not a bound on cancellation or drain. Worker count is not live descriptor or allocation high-water. Timing sample arrays themselves grow with iterations; report observer overhead.

io_copy_bench_tests.zig documents bench-files-copy with configurable source/destination bases and rounds. Sets 10k x 4KiB, 400 x 1MiB, 2 x 256MiB. Default /dev/shm may lack space; use explicit private directories and verify capacity. Reports copy/sync minima independently across rounds but metrics from last round, so throughput and counters need not correspond. syncfs return ignored, open failure also yields timing; not durability evidence. PID-derived fixture paths and recursive cleanup require private parent isolation; do not run in shared writable directories. Baseline use one round per invocation, repeat externally, retain all observations; do not claim sync success from timing. Existing runner cleanup is not a filesystem safety qualification.

First baseline reuse service benchmark at scale 1, no stall, then copy benchmark single-round invocations with explicitly selected private source/destination bases. External GNU time may measure whole build process rather than test executable; isolate test process before interpreting RSS. Need dedicated traversal/search/size baseline and allocator/descriptor/queue/recovery high-water instrumentation later. No measured values yet. No production benchmark changes.

Linux identity contract clarification from statx(2): AT_EMPTY_PATH accepts AT_FDCWD as current working directory, so descriptor-only API must reject negative descriptors before syscall. Request unique mount ID separately from ordinary ID, validate returned mask and never infer class from numeric value. No retry on arbitrary syscall failure; optional ordinary mount observation only when unique evidence absent and caller policy explicitly permits it. AT_STATX_SYNC_AS_STAT is filesystem-dependent, not forced freshness. No identity observation may imply authorization or persistent incarnation.

### B5/B6 native comparison protocol

Use the same private fixture parent and scale as baseline 852d05b4. Run the existing service benchmark with REDIWM_IO_BENCH_CONSUMERS=1, then with both that setting and REDIWM_IO_BENCH_STRESS=1. Run FD sampling separately. No external daemon suspension. B5 uses immutable small-copy source for search and size; counts and logical bytes must match. Search measures engine delivery, not rendered UI. B6 pre-fills a dedicated window before coordinator startup to force admission refusal, then attempts a finite total of 256 canonical requests including prefill. Every accepted tag must receive exactly one valid canonical reply; a fresh request after draining must succeed. Unaffected jobs must complete. Small-copy cancellation is timing dependent: distinguish admission, observed cancel_requested, terminal state and whole-coordinator shutdown. Completion before cancellation is inconclusive for cancellation latency. The existing coordinator archive creation cancellation test provides a separate deterministic parked-worker positive control; do not treat it as native timing evidence. Shutdown time is not per-job retirement time. This experiment does not qualify aggregate saturation, hostile writers, persistent recovery, stalled backend or allocation exhaustion. No numeric resource caps selected. Compile and native execution pending.

### B5/B6 native evidence — 2026-12-07

Exact tested HEAD d6949c92d883be629992906e43c97d651b40abd6, owner Linux Debug, scale 1, explicit fixture parent, no external stall. Earlier test-files 1002 passed/2 locale skips with benchmark opt-in inherited. Three isolated bench-files-io invocations each 22/22 passed, exit 0. Mode order B5 consumers / B6 consumers+stress / B6 consumers+stress+FD sampling. UI service p50/p99/max us: 9/47/53, 11/44/53, 10/65/84; consumer iteration max us 391/415/383. Search 10100 entries each, no failures or truncation; first result us 801/808/745, completion us 577185/649652/632213. Size exact 40960000 bytes each, completion us 17443/17856/22309. Peak process RSS KiB 48356/35492/35220; measured CPU us 2362463/1035948/1046075. FD observer 9 samples, 0 failures, sampled peak 85, total observer ns 460811. B6 accepted/refused/replied 39/217/39 and 45/211/45; busy 21/20, reply full 196/191, window and aggregate full zero. Fresh recovery succeeded both. Small copy cancelled early both; observed cancellation us 639/49, terminal us 639/567, shutdown us 3395/3548. Big copy and extract completed all runs. All ordinary probes answered. Lower stress RSS/CPU confounded by early cancellation. No mid-copy retirement or aggregate/window saturation evidence, no exact FD high-water, no persistent recovery, no hostile-writer qualification. Single runs per mode, not statistical tail guarantees. RSS accessor still uses translated native ABI layout assumption; corroborating runner RSS is not a portability proof. Replace with native C field access before resource qualification. B7 must distinguish measured reference points from enforced budgets; no cap selected from these samples alone.

Standing conflict approvals remain release requirements per owner decision MOD-0018. LS owns policy; FS must support explicit scoped original authority and qualified effect-bound enforcement for each admitted occupant, including unseen occupants under a separately defined standing policy, without treating a path or approval token alone as identity evidence. No temporary disabling authorized. A11 on hold per QA-0020; no FS edits to A11.

### Stage 1E / B7 — calibrated reference envelope and budget contract

Reference machine: Ryzen 5 5600X, 6 cores/12 threads, 31 GiB RAM, Linux 7.3.7-zen1-1-zen, Btrfs noatime SSD, fd soft limit 1024; baseline 852d05b4, concurrent runs d6949c92, Debug. These are workload-specific reference observations, not portable limits.

| Workload | Observed reference | Candidate regression review trigger (not a release cap) |
| --- | --- | --- |
| 100k entries flat/deep/mixed enumeration | median 19.7–23.4 ms | paired median >1.25x |
| 100k entries with metadata | median 136.4–138.9 ms | paired median >1.25x |
| 10k small-file copy, reflink | median 584 ms | paired median >1.25x |
| Concurrent service iteration | max 53 us; FD sampling max 84 us | repeated max >1 ms or paired median >1.25x |
| Concurrent search 10,100 results | first 745–808 us; complete 577–650 ms | paired median >1.25x |
| Concurrent exact size 39.06 MiB | 17.4–22.3 ms | paired median >1.25x |
| Early cancellation | terminal 567–639 us | review repeated >10 ms; no claim for blocked syscalls |
| Coordinator shutdown | 3.40–3.55 ms | paired median >1.25x on identical completed workload |

Review triggers are provisional engineering choices, not inferred statistical bounds or permission to regress by 25%. Any correctness failure is a failure regardless of speed. Re-run baseline and candidate on same machine/backend/build mode, fixture, observer configuration and equivalent completed work; alternate order, at least five paired runs, retain all observations, report median and range; do not use tiny-sample p999 as a tail guarantee. Investigate regressions, separate intentional safety cost, never weaken enforcement to meet a timing target. Reflink logical throughput is not physical throughput. B6 early cancellation reduces workload; compare cancellation cases separately. Do not extrapolate RSS or descriptor samples to compositor-wide budgets.

Existing source limits at current branch: service 16 windows, 8 normal and 2 control commands/window, 64 aggregate normal commands, 4 reserved/queued replies/window, 64 live jobs and 64 tombstones, 4 external consumers, 16 external controls and 8 external submits; search 16 work capacity, 2 inflight/session, 16 results/drain, 6M session entries and 120s session duration. These are existing local bounds, not a new shared budget or proof of total memory/descriptor usage. Reply slots exhausted before normal queue in B6. Preserve existing backpressure and consumer semantics.

Budget derivation for Stage 2+:
- Charge actual owned bytes (including path storage, capacity, allocator overhead where measurable, resize overlap, result ownership, continuation, queued and in-flight payloads) to a hierarchical domain/job/attempt ledger. Shared immutable allocations charged once to an explicit owner. A count limit cannot substitute for byte accounting.
- Descriptor budget derives from actual soft limit minus baseline process usage, independently reserved non-filesystem capacity and recovery/completion reserves. Count owned, borrowed leases, in-flight acquisition reservations and transient duplicates; do not derive a cap from sampled 85 descriptors. No descriptor acquisition before reservation. No forced closing of another owner’s lease.
- Reserve recovery and completion capacity before effects; admission failure cannot consume protected reserves. Retained unresolved obligations remain charged until discharged; no eviction of authority or recovery records. Bound recovery backlog and refuse new effects when reserve unavailable.
- Traversal slices bounded by entries, bytes, syscalls and transitions, with monotonic elapsed-time observation; time check cannot preempt a blocking syscall. Separate cancellation admission, observation, terminal publication, actual retirement and recovery discharge. Never wait on backend I/O under UI/admission/hub locks.
- Fair admission across domains/jobs, bounded retries and continuations; no global serialization. Budget exhaustion returns explicit incomplete/deferred/refused outcome, not false exactness or silent fallback. Existing consumer budgets remain intact pending coordinated migration.
- For each new primitive, inventory worst-case simultaneous ownership and transient overlap, derive a finite local maximum, demonstrate allocation/fd failure before effect and cleanup after failure, and measure representative scaling. Only then propose numeric shared caps with owner/QA review; do not assign arbitrary global MiB or descriptor counts from these three runs.

B7 reference calibration documented. Numeric shared caps and enforcement qualification remain open because no shared primitive implementation or independent ownership high-water evidence exists yet. Native C getrusage accessor replaces raw translated ABI offset; native verification pending. Stage 1E remains conditional, not closed by this reference envelope.

### Stage 1 closure inventory and Stage 2.1 boundary — 2026-12-07

This inventory refines the review sequence, not the owner approval or independent qualification requirements. References: collision contract 84e113aa, descriptor observation 4951dce3, MOD-0019/0021/0022/0024, CODEX-0014/0015, QA-0022.

| Gate | Evidence available | Remaining work | Applies to |
| --- | --- | --- | --- |
| 1A source reachability | A01–A11 matrix at 4bc8c28d and subsequent consumer audits | Refresh affected current-master callers; resolve A07 external reachability; per-effect independent evidence; A11 separately held | affected consumer migration/effect qualification |
| 1B recovery | Draft ownership, crash and detach contracts | Consumer review, persistent store and barrier qualification | creation, mutation, recovery; not nonowning observation |
| 1C authorization | Draft plus collision contract and MOD refinements | LS policy/receipt review; owner policy choices; QA controls | consumer authorization and effects |
| 1D capabilities | Native documentation, descriptor specification | Exact native ABI/masks and error semantics, backend qualification | observation prototype review first; each later capability separately |
| 1E resources | B1–B7 Linux references and accounting contract | Native RSS verification; QA E01 review; actual ownership and exhaustion evidence | fixed local bound for isolated observation; full budgets before integration |
| 1F notification | Draft uncertainty contract, LS/QA review findings | Descriptor-associated coverage and independent recovery tests | notification consumers |
| 1G verification | Draft independent history contract, QA G01 | QA agreement on scoped controls and evidence, no final-state-only qualification | each milestone's claimed guarantees |
| 1H review | MOD and CODEX semantic agreement, LS D6/F and QA E/F/G earlier reviews | Specific LS/QA observation/collision reviews; Folder Size/Native Trash/staging review; applicable owner-approved scope | staged entry and integration |

Isolated Stage 2.1 entry package: borrowed descriptor only; no allocation, new fd, lock, persistent state, protected path acquisition or mutation; at most two statx calls; no production imports or consumer changes; explicit unsupported FreeBSD; pure decoding and private native fixture tests; independent review of scope and controls. Global budget numbers, durable recovery implementation and conditional mutation qualification are not technical prerequisites to designing this package. This does not declare Stage 1 closed or authorize implementation despite outstanding applicable review gates.

Production integration requires affected consumer reachability and policy review, native capability qualification, actual resource reservation and retirement evidence, independent tests and preservation of existing safeguards. Mutation requires effect-specific enforcement, not successful observation. Protected protocol admission remains closed. PR205 dependencies assessed separately by LS/QA, not blanket shared-FS dependency.

Native RSS accessor source review: C accesses native struct fields, checks sign/range/overflow; Zig extern matches pointer outputs and only consumes successful result; build/tests.zig attaches C source to shared Files test root module used by bench-files-io. Native build/run remains required. Existing monotonic usage test is a sanity check, not independent calibration of units. Run isolated IO benchmark with existing private fixture parent and stall disabled; no need to repeat full baseline suite. Record exact revision, exit status, resource output and test count. No FreeBSD execution claim.

Next authorized action: native RSS verification and remaining source-only gate review; obtain specific observation scope/controls review without diverting LS/QA from PR205. A11 hold respected.

### Native resource accessor verification — 2026-12-07

Owner native Linux Debug at 94c6229e3f7c0650d908c8468b42fb0e42b57d53: pull and diff check passed; isolated bench-files-io, scale1, explicit private fixture parent, consumers/stress/FD sampling disabled, external stall unset. Exit 0, 20/20 build steps, 22/22 tests. Native C accessor compiled and linked. CPU user 735189 us, system 1392636 us; lifetime RSS before 24420 KiB, after 45916 KiB. Setup 4.4s; UI 85 iterations, busy2, 255 fetches/2 refused, longest refusal16ms; service p50 7us/p99 52us/max98us; 8 probes answered (integer ms0). Big copy512MiB 0.45s 2/2, small39.1MiB 0.84s 10101/10101, extract4.9MiB 0.84s 5100/5100; all completed. Runner MaxRSS47M is separate accounting, not calibration. Zig stderr 'failed command' diagnostic does not override successful exit and summary. Native Linux accessor verification complete; no independent unit calibration, FreeBSD execution, concurrent pressure rerun or budget qualification. Stage1E remains conditional on actual ownership/exhaustion evidence and independent review.

MOD-0025 reports CLAUDE independent A11 reproduction/patched controls; recorded as reviewer evidence only, not QA verdict. FS does not execute or edit A11. CODEX mock transaction controls reported separately; no actual service custody qualification. LS/QA specific observation reviews still pending.

### Stage 1A refresh — 2026-12-08

Pinned master d462f963d615a2fb3630d22d824914aa2b9525c0. A11 supersedes earlier hold entries: PR207 merged a899da2a5f5ac8934eaffc3bb858bc80e8b92910; QA-0024/0025 scoped seven-case ReleaseSafe qualification at 82e5b764, owner CI exception. Current io_operation_executor.zig:554–555 selects makeDestructiveInput for copy with detach operation; io_copy.zig retains require_copy flag, suppresses deferred sync and converts metadata-same into conflict. A11 closed within qualified accidental-data-loss scope; no crash, FreeBSD, general source-detach or operation-history qualification. No FS edits.

A07 current-master source reachability: app_transfers.zig:344–366 normal Rename requests unique name under displayed destination parent; sendResolution accepts optional path and constructs resolve_conflict command. io_service_commands.zig createConflictResolution checks action/path presence and owns payload. io_coordinator.zig:647–677 checks current conflict ID, explicitly allows any window to resolve it, forwards supplied absolute path to Manager.renameConflict. io_manager.zig:3071–3095 checks nonempty absolute NUL-free path, waiting operation and queue head; stores destination_override without original parent/scope check. Therefore service-command-to-manager path is reachable in source, with insufficient destination-scope enforcement at that boundary. Ordinary UI sibling suggestion does not demonstrate arbitrary-path user exposure; external IPC/untrusted process access not established. No runtime reproduction or exploit claim. LS-C03 name contention controls do not close A07. LS owns consumer authorization: distinguish sibling rename from separately authorized relocation, bind original parent evidence and receipt, reject out-of-scope override before protected access/effect. FS owns contained acquisition and effect-bound enforcement; neither lexical dirname equality nor a successful statx establishes continuous parent authority. QA should independently exercise out-of-scope command and positive sibling control when scheduled; no new production adapter.

Next acquisition dependency: borrowed observation supplies evidence only; contained acquisition requires owned parent lease, explicit relative component policy, mount/ancestry constraints, reservation before open and explicit retirement. No acquisition implementation before applicable review; no new restrictions or production changes. Scoped observation review FS-0047 remains pending; LS-0032 accepts semantic custody only.

### Stage 2.2 candidate — contained leaf acquisition

Source review: platform/fs.zig statx uses AT_FDCWD; dirwalk.zig uses descriptor-relative statx/fstatat with nofollow but does not acquire a leaf pin; mounts.zig observes ordinary mount ID of an existing descriptor. None supplies the complete acquisition contract below. Stage 2.1 observation remains independently gated.

Initial isolated scope: metadata-only acquisition of one leaf relative to a caller-owned, already authorized directory descriptor. Caller supplies original scope, parent lifetime and explicit permission to discover a current occupant; this is not permission to reconstruct an earlier occupant. Component is nonempty, excludes NUL, slash, dot and dot-dot; preserve arbitrary other filesystem bytes, no normalization. Bound input bytes and reserve one descriptor, observation storage and release capacity before syscall. Parent borrow spans acquisition and observation. Linux candidate openat2 with O_PATH|O_NOFOLLOW|O_CLOEXEC, zero mode, RESOLVE_BENEATH|RESOLVE_NO_MAGICLINKS|RESOLVE_NO_SYMLINKS|RESOLVE_NO_XDEV. Final symlink may be acquired as a link object, never followed; qualify exact flag combination. No ordinary open, content access, enumeration, readlink, create or mutation. No AT_FDCWD or absolute fallback. Parent relocation is not prevented by pinning it; callers requiring original ancestry continuity need separate qualified enforcement, otherwise refuse. NO_XDEV is relative to parent mount, not proof parent belongs to original root. Mount IDs alone do not establish scope.

Result owns exactly one descriptor on success, with whole descriptor observation and acquisition provenance; caller transfers or releases once. Failure returns no descriptor and explicit invalid input, absent-at-lookup, containment/mount refusal, stale/insufficient evidence, unsupported, resource exhaustion, cancelled or native error. ENOENT is not proof of continuing absence; EXDEV is not a move fallback signal. EAGAIN may represent unresolved containment; initial isolated policy returns retryable refusal without internal retry. EINTR preserves native failure. ENOSYS/EINVAL/E2BIG do not trigger weaker openat fallback. No implicit fallback to pathname stat. Cancellation before open refuses; cancellation after successful open releases owned fd before returning; no promise to interrupt blocked syscall. Observation failure closes acquired descriptor and retains original failure classification; close semantics must be qualified, no blind retry of numeric fd. Linux close ownership rule and exact Zig openat2 ABI require source/native review. FreeBSD explicitly unsupported in isolated scope pending native qualification.

Initial local bounds: one open attempt, at most two descriptor observation calls under Stage 2.1 policy, one owned leaf fd, bounded component buffer, no heap growth, no locks held across syscalls. Caller owns parent; descriptor budget includes both parent and leaf in integrated service. No global cap inferred. No claim of namespace continuity after acquisition, nor protected content/effect authorization. Existing live anchor comparison can reject mismatched evidence; equality alone cannot authorize original name mutation.

Controls for isolated qualification: ordinary file, directory, symlink leaf (target not followed), dangling symlink, FIFO and socket metadata-only acquisition, invalid component variants and byte-preserving valid name, absent leaf, invalid/non-directory parent, cancellation before/after acquisition, observation failure, descriptor exhaustion, ownership transfer and release, parent relocation characterization, mount/bind crossing and magic-link refusal where fixture capability permits. Independent QA must distinguish successful leaf pin from continuing parent/name authority; missing mount fixture capability is explicit unqualified scope, not PASS. No production hooks, privileged setup or special-file content opens. Next exact native openat2 binding and isolated fixture design; implementation subject to applicable review. 

#### Stage 2.2 ABI and fixture refinement

Linux UAPI include/uapi/linux/openat2.h blob 575c2c59d14a9bb637d132f2c19cb6ba13ec4d37 defines open_how as three u64 fields flags/mode/resolve, 24 bytes, resolve mask 0x0f for NO_XDEV|NO_MAGICLINKS|NO_SYMLINKS|BENEATH. Zero mode, no creation flags, no CACHED or IN_ROOT. Use architecture-specific named O flags, not x86 numeric constants on other architectures. Upstream Zig master linux.zig inspection did not locate openat2/open_how/RESOLVE declarations; installed 0.17.1 binding remains unverified. Candidate native named wrapper if available, otherwise explicitly reviewed Linux syscall binding with extern three-u64 UAPI struct, compile-time size/offset checks and architecture syscall enum; no guessed syscall number. If unavailable return unsupported. No weaker fallback. Native compile and execution mandatory; defer installed binding diagnostic to consolidated implementation test batch.

Fixture matrix: private temporary directory with original parent and unrelated sibling, regular leaf, directory, dangling and live symlink, FIFO and local socket. Compare acquired descriptor observation against independently retained fixture identity; verify symlink kind and target identity difference without opening target via acquisition. Verify CLOEXEC with descriptor flags and O_PATH with status flags; no content access. Parent relocation characterization: retain original parent descriptor, rename parent into sibling scope using fixture setup, create replacement at old path, acquire leaf through original descriptor; expected original object only under explicitly object-relative discovery policy. Continuous namespace policy must refuse without qualified ancestry guarantee, not claim relocation prevented. Separate replacement-before-acquisition control: current occupant discovery may return replacement only as new evidence, never original approval. Absent lookup does not reserve name. Invalid components rejected before syscall; byte-preserving non-UTF8 name positive control. Negative parent fd rejected locally; closed fd and regular-file parent native failures. Resource reservation refusal before open; actual EMFILE test only isolated subprocess with controlled limits, no global limit changes. Mount crossing/bind and magic-link traversal tests separate optional qualified fixtures; final magic-link object pin is distinct from following it, do not demand rejection of all final link objects. No privileged fixture setup without separate approval. Test-only failure injection for post-open observation/cancellation and ownership accounting; no production synchronization adapter. Independent QA owns history evidence and skip verdicts. No implementation gate cleared by this specification.

#### Stage 2.3 candidate — object-bound access conversion and discovery custody

Source baseline preceding this increment bb70c7ea. io_discovery.zig Anchor.open uses pathname O_RDONLY|O_DIRECTORY|O_NOFOLLOW; openCursorAt opens "." and successive components with directory/nofollow flags, closes intermediate descriptors, then transfers final fd to fdopendir. These flags exclude final symlink traversal but do not bind previously authorized occupant identity or exclude mount crossing/ancestor relocation. io_discovery_executor.zig prepares raw anchor_fd or root_path, registers cursor/anchor ledger records before dispatch, retains cursors across batches, adopts newly opened anchors before manager acceptance, and uses job in-flight accounting to prevent releaseResource closing an anchor during worker access. Completion rejection/discard closes owned cursors; shutdown discard releases newly opened anchor. Existing job-level lifetime protection is useful, not exact original authorization or a generation-bound borrow. Adoption before token acceptance requires explicit review in protected design; no reproduced lifetime bug claimed.

Access conversion is separate from leaf observation. Require original live pin, independently authorized access class (regular read, directory enumeration, link-target read), trusted backend and scope policy before any access-capable open. Linux candidate regular-file conversion via verified procfs descriptor reference while original pin remains borrowed, with trusted procfs acquisition and namespace/lifetime contract; no user-controlled path, no numeric fd reuse, no fallback to original pathname, no O_TRUNC or write/create flags. Verify type before conversion; post-open observation is a consistency check, not the authorization guard. Procfs magic-link following is a narrowly scoped internal conversion exception, not permission to follow arbitrary input links. If same-object conversion or trusted procfs cannot be established, return unsupported before access. Directory candidate openat(pin,".",O_RDONLY|O_DIRECTORY|O_CLOEXEC) under explicit object-relative enumeration authority; does not prove original namespace position. Link candidate readlinkat(pin,"",bounded buffer) only after explicit link-target authorization and backend qualification. Special files never content-opened by this primitive. FreeBSD conversion unsupported until qualified. No claim of immutable content, alias exclusion or continuing ancestry from pin.

Reserve additional fd, buffers, cursor and retirement capacity before conversion; hold original borrow until converted descriptor is safely owned and any required lineage remains retained. fdopendir success transfers descriptor ownership to DIR, failure leaves fd with caller; one release owner, no double close. Directory cursor must carry original scope and generation across batches; before each descendant acquisition enforce membership policy, mount policy and required ancestry guarantee. Reopening components from root names cannot reconstruct original child authority. Bounded batches do not alone bound syscalls, bytes or blocked syscall latency. No protected traversal integration until acquisition and conversion qualified.

Discovery worker mapping: reserve exact lease/attempt/dispatch borrow before submit; failed submit returns it; worker ceases use before completion publication; completion/discard returns exact borrow once, even stale token or allocation failure. Retained cursor has independent ownership and retains any required original anchor borrow until destruction. Newly acquired evidence must remain provisional until exact token/scope acceptance, not adopted as current authority before acceptance. Job-level in-flight counter remains useful for retirement but cannot substitute for per-lease return. No new production hooks or changes.

Independent controls: replace original pathname after pin, verify converted regular descriptor reads original fixture only under object-relative authorization; namespace-continuity requirement refuses without guard. Directory relocation and replacement, symlink target substitution, denied access before conversion, unavailable/untrusted procfs, special-file refusal, fdopendir failure ownership, cancellation and stale completion, retained cursor retirement and descriptor exhaustion. Access-history evidence independent of final state required. No native conversion or backend qualification yet. Next audit bounded traversal cursor and reservation accounting; Stage2.1 scoped QA review remains outstanding.


#### Stage 2.3 continuation — bounded discovery cursor and resource accounting (2026-12-08)

Source reviewed at ca22ac22: src/files/io_discovery_executor.zig, io_discovery.zig and io_tree.zig. The existing Cursor owns DIR/fd, reads bounded record batches, and returns a live stream across worker batches. The executor has retained cursor and root-anchor maps keyed by job/entry or job/root, a ledger handle per descriptor class, a job-level in-flight counter, and completion acceptance through Manager. This is a useful scheduling baseline but is not a protected evidence lease.

**Source-level lifetime risk requiring isolation tests.** releaseResource for a retained anchor refuses while any task is in flight for its job. However cancelJob closes retained cursors and removes/closes each root anchor unconditionally; a worker's OpenRequest may simultaneously borrow anchor_fd. closeAnchorIfComplete also closes roots based on Manager discoveryComplete without an explicit per-anchor borrow count. Existing serialization assumptions may prevent some interleavings; no runtime use-after-close is claimed. A protected implementation must make cancellation/close defer anchor release until exact outstanding borrows return. Numeric fd reuse is explicitly a negative control. Separately, drainCompletions adopts a new root anchor before Manager.completeDiscovery accepts the token; such provisional acquisition must not become original authorized evidence just because it was inserted into the retained map.

**Cursor state and authority.** Each protected cursor has immutable {process epoch, job generation, original source scope, root authorization reference, entry ID, discovery attempt generation, authorized parent lease ID, mount policy, traversal capability} plus owned stream and read-position state. States: reserved -> acquiring -> provisional -> accepted/retained <-> worker_borrowed -> retiring -> closed, with rejected/failed/cancelled acquisitions proceeding to retirement. Retention may preserve a stream position, not authorize a later name reopen. The first worker must validate the retained original root pin and traversal domain before opening the directory. A worker may return a provisional batch and cursor; only exact Manager token/generation and scope acceptance permits publication and retention. Stale, cancelled, superseded and unrecognized completions drop the batch, return borrowed originals and retire cursor without replacing established authority. Cursor entry identity and the original root lineage must not be overwritten by freshly observed occupant identity. Authorization and fresh metadata are distinct records.

**Per-operation bounds.** Reserve before ready/dispatch: one worker task/completion slot, one cursor/converted DIR ownership slot, one exact parent/root borrow, one cursor ledger/retirement entry, fixed-size result budget, bounded name/metadata storage, and any required access-conversion descriptor. Enforce both count and byte caps: at most B non-dot entries per batch, at most N bytes of names/metadata and S native operations per dispatch; stop at a safe boundary when any cap would be exceeded. A single name larger than the remaining byte budget must fail explicitly or be handled by a pre-reserved maximum-name buffer, never grow without charge. Cancellation checks between syscalls; a blocking syscall requires separately qualified timeout/isolation, not a claimed synchronous stop. Preserve a stream's unconsumed records rather than dropping a record when a byte cap is reached. B, N and S are symbols pending measured, reviewed numeric caps. Bounded batch length alone does not bound descriptor count, cursor count, worker duration or memory.

**Hierarchical accounting.** Track process-wide caps and per-job/per-window allocations separately; charge each descriptor, DIR stream (same underlying fd, not double-counted), anchor/cursor object, task, completion, name bytes, retained batch and worker borrow once under an exact resource ID/generation. A borrowed fd is a liability against the owner's existing descriptor, not an independent owned fd, but the borrow token and its retirement reservation are charged. Conversion creates a separately owned fd and is charged until closed or transferred. A yielded cursor remains charged while retained; backpressure returns the exact lease and Manager token without changing original authorization. Shutdown waits for worker use to end before releasing borrowed anchors; if worker is stuck, explicit bounded-resource quarantine/isolation is needed, not unsafe close or false quiescence. Persistent unresolved effects transfer to independently budgeted recovery custody; UI close, channel teardown and receipt ack do not discharge them.

**Ordering invariant.** Reserve capacity -> validate frozen source scope -> acquire exact borrow -> dispatch -> worker access -> stop use -> publish completion -> accept/reject under exact token/generation -> release or transfer cursor and original borrow -> account terminal retirement. A failed submit, partial acquisition, allocation failure, cancellation, stale completion, discarded completion and executor shutdown must all perform one ownership/accounting transition for every resource; no unchecked decrement or double release. An accepted retained cursor may transfer original borrow into a retained dependency; it is released only when that cursor is closed. For each root anchor, the close precondition is closing_requested AND active_borrows==0 AND retained_dependent_cursors==0. Manager job quiescence is not proof of these predicates; service retirement includes all protected custody accounts.

**Independent test plan.** Instrument a test-only worker gate with a borrowed root anchor, then cancel and request anchor retirement while that worker is stopped before the descriptor-relative open. Verify the original fd remains valid, no wrong inode is opened, and release follows exact borrow return; force fd-number reuse only after valid release. Test completion-before-token-acceptance, cancellation/stale token, failure to reserve each resource tier, rejected submit, cursor yield/resume, directory relocation/replacement, very wide directory and oversized names, memory/FD saturation, worker shutdown and delayed completion. Independently account open/close, ledger register/transfer/release and each authorization/effect read; a final-state-only oracle cannot qualify no unauthorized access. A no-worker-progress scenario must record a bounded refusal/retained charge rather than falsely claim clean shutdown. Existing Debug baseline is not evidence that these adversarial interleavings pass.

**Disposition.** Specification and source audit only. No protected implementation, backend/capability qualification or numeric budget approval. Stage 2.1 isolated observation QA review remains pending; Stage 2.2 openat2 and Stage 2.3 content conversion remain unqualified. PR205 remains independent priority. Next inspect Manager discovery-token generation and full worker-pool discard/shutdown ownership, then reconcile proposed ledger extensions with CODEX protected-origin adapter and QA. No owner tests or merge requested.


#### Stage 2.3 continuation — Manager acceptance and worker retirement (2026-12-08)

Source reviewed at 9a23ce98: io_manager.zig:1106–1225,1353–1647,3101–3150; io_workers.zig:210–238,301–326,370–405; io_resource_ledger.zig; io_discovery_executor.zig:417–525,736–747. Existing Manager token {job_id,entry_id,generation} is checked against the one active discovery per job; dispatch increments generation and refuses exhaustion, yield requeues with a fresh generation, cancellation clears active token and marks queued/scanning entries skipped. Preserve this scheduling fence. It is not a physical borrow receipt. Cancellation can make discoveryComplete true before worker return. Actual reachability of executor cancelJob anchor closure remains to be traced; no runtime defect claimed.

Acceptance ambiguity: completeDiscovery returns true both for published batches and skipped-subtree consumption/discard. Executor treats true as permission to retain a returned cursor. Protected API must return explicit disposition published/consumed_without_publication/rejected, with independent cursor continuation and evidence adoption decisions. Newly acquired anchor cannot be adopted before this decision. Also completeDiscovery performs fallible tree/operation insertion inside its record loop after queue reservations; an error may follow partial graph publication. Do not assume error implies no effects. Protected publication must reserve all graph/evidence capacity before commit or explicitly account committed prefix and fence dependent effects; never replay a partially consumed stream as if untouched. Source-level concern, not reproduced loss.

Worker pool reserves outstanding capacity across queued/running/uncollected results; execute occurs outside mutex; result insertion is infallible under that invariant. tryPopResult frees pool capacity before coordinator reconciliation, so protected custody reservation must remain independently charged until reconciliation/discard. Shutdown stops submissions, executes accepted queued tasks, joins workers then discards uncollected results. Preserve result ownership and join-before-close ordering. This is not bounded shutdown: stalled native call can prevent join. Protected queued work must check revocation before new access, including shutdown drain; no force-close of borrowed descriptors. Existing discardCompletion releases result cursor/anchor ledger records but has no exact original-anchor borrow receipt. Extend result envelope with exact borrow ticket and reserved return record; both normal drain and shutdown discard use one allocation-free retirement path. No manager access from worker.

Ledger currently tracks cleanup ownership, stable monotonic handle IDs, job counts and window borrows. It is not a descriptor authority registry. Keep coordinator-owned protected registry separate initially; no direct worker mutation of registry. Reserve process-epoch lease ID, borrow ID, dispatch generation, owner and resource class before submit. Worker receives immutable ticket and borrowed fd, returns ticket in completion after last use; coordinator validates exact outstanding ticket, consumes once, rejects duplicate/foreign returns without decrement. Retained cursor dependency is distinct from dispatch borrow and survives fresh Manager generations. On admission transfer process-owned charge to job association without losing original lease identity; UI/receipt retirement cannot release it. Pool capacity and ledger count are independent of byte/fd/borrow/recovery caps. No new production code or numeric limits.

Next: trace actual coordinator/runtime cancellation and retirement callers, then specify isolated ownership model controls and graph publication failure contract with LS/QA. Stage2.1 independent QA review remains pending. No owner tests, merge or protected admission.


#### Stage 2.3 continuation — cancellation reachability and custody controls (2026-12-08)

Source reviewed at db5dc136: io_coordinator.zig:582,675; io_runtime.zig:31–95; io_discovery_executor.zig:233–330,532–589,615–638,688–747. Direct routed cancellation calls Runtime.cancelJob, which cancels Manager via operation executor or directly, then calls discovery Executor.cancelJob. That function closes retained cursors and removes/closes root anchors without the in-flight guard present in releaseResource. dispatchOpen passes the retained anchor fd to a queued worker. Thus the direct cancellation path permits anchor closure between submission and worker access; Manager generation rejection only fences publication, not native access. Job retirement quiescence checks occur separately and do not guard this earlier close. Reachable source-level hazard; no runtime reproduction or demonstrated unauthorized mutation. Conflict cancellation routes through Manager directly at coordinator:675; audit its downstream cleanup separately, do not assume identical path. Runtime shutdown joins executor pools before ledger destruction; preserve this ordering.

Isolated custody controls (proposed, not implemented): deterministic gate before first borrowed-fd access; cancel while queued and while executing; force numeric fd reuse with unrelated directory in private fixture; independently record actual object accessed and close history. Positive control completes authorized access; negative control deliberately closes/reuses descriptor before gate and must detect wrong object. Corrected path must revoke publication, prevent new access after revocation check, retain original descriptor until exact return, close exactly once, and leave unrelated directory unchanged. Revocation racing an already admitted native call cannot undo that call; distinguish admission from completion. Additional cases: duplicate/foreign return, stale generation, submit refusal, completion pop before reconciliation, skipped-subtree discard, retained cursor dependency, shutdown discard, resource saturation and allocation failure before reservation. Verify process/job accounting after each transition and zero outstanding custody at clean shutdown; blocked syscall remains charged. Test harness must not depend on production self-report alone. Use Debug, private fixture, no production mutation. Proposed separate isolated model before integration; coordinate with QA and LS. Existing hazard merits separate narrow repair review, not authorization to integrate protected production paths. Next trace conflict/terminal cleanup and define repair scope with MOD.


#### Stage 2.3 continuation — conflict cancellation and terminal cleanup (2026-12-08)

Reviewed at 4e6242e9: io_coordinator.zig:403–425,675,721–728; io_coordinator_policy.zig:74–79,126–132; io_coordinator_lifecycle.zig retireReadyJobs; io_runtime.zig:45–95; io_discovery_executor.zig:216–330,425–525,615–638. Explicit conflict cancellation, automatic cancel policy and failed policy rename call Manager.cancelConflict directly, bypassing Runtime.cancelJob. Manager invalidates discovery token and queues; pump drains completions then dispatches. A retained cursor/anchor with no outstanding completion can remain without a cleanup trigger after cancellation; retirement checks correctly refuse nonempty ledger/nonquiescent executor. This is a conditional source-level liveness hazard, not reproduced. Active completion paths call closeAnchorIfComplete after worker return; do not characterize all such calls as premature close. The current one-discovery-per-job invariant and synchronous coordinator reconciliation matter. Direct cancellation remains the confirmed reachable unsafe close path. Terminal retirement does not itself close discovery resources; it requires their prior release. Coordinator also sets retirement_requested even if requestJobRetirement allocation fails; separate retry/liveness concern, not part of descriptor safety repair.

Proposed narrow repair boundary: preserve Manager scheduling and ordinary ledger; unify terminal discovery cleanup in executor reconciliation independent of new dispatch or completion, with cancellation requesting retirement rather than immediately closing borrowed anchor. Existing per-job in-flight fence can conservatively protect all anchors in the narrow repair under one-task-per-job invariant; exact per-lease tickets remain required for future protected registry. Reconcile after completion return (including stale/failure) and after logical cancellation even with no active task; never adopt stale provisional anchor or retain cursor on consumed-without-publication. Ensure no allocations required to request cleanup; avoid unbounded global scans by using existing bounded job scheduling or explicit pre-reserved retirement work. Preserve shutdown join ordering and ledger/quiescence retirement gate. Do not change conflict policy semantics, operation authorization, or protected admission in this repair. Verify direct cancel, explicit conflict cancel, automatic policy cancel, failed rename cancel, terminal no-worker retained cursor, stale root-open result, unrelated concurrent job, shutdown and allocation failures. Separate retirement-request retry finding for coordinator owner. QA independent object/close oracle required. No implementation authorized by this design increment.


#### Stage 2.3 continuation — protected registry transition contract (2026-12-08)

Board review MOD-0034/0035, CODEX-0023, LS-0036, QA-0036: no new repair authorization. Define isolated registry semantics, not production integration. Registry is coordinator-owned, process lifetime; immutable lease key {service_epoch, lease_id}, nonwrapping IDs, source/destination role and authorization scope separately recorded. Transport epoch is correlation, not service custody epoch. A channel reset must not invalidate a published job's lease. Each lease holds original descriptor, evidence domain, qualified capability, owner association (preparation, ready, job, recovery), close-request flag, dependent cursor count and exact outstanding borrow set. Numeric fd is never a key. Reservation is distinct from evidence acquisition; reserve slot, descriptor budget, immutable evidence bytes, return slot and retirement capacity before opening or transferring ownership. Failure releases only acquired resources and reservations, in reverse order; no publication. Existing service has no qualified protected allocation path; this contract does not assert one exists.

Transition table (all registry changes serialized by coordinator): reserve -> acquiring -> owned preparation after evidence validation; preparation -> ready only after both independently authorized roles and all publication reservations exist; ready -> job atomically with admission publication, without allocation or fd reopen; ready/preparation -> retiring on abort/revocation; job -> retiring only after logical work ends and effect disposition established; any unresolved effect -> recovery with original evidence and accounting preserved. Retirement forbids new borrows; close only when exact borrow set empty, dependent cursor count zero and recovery obligation resolved or transferred to an explicitly reserved recovery owner. Close and accounting release are distinct: release charge only after backend-defined close disposition; never retry a numeric fd after ambiguous close. Backend close semantics require separate qualification. No UI/window/receipt owner for protected leases.

Borrow issuance: verify role, scope, job/attempt generation, capability and live owner; reserve exact return slot; mint nonwrapping borrow ID and immutable ticket; submit transfers task ownership only on success. Refusal returns ticket locally before retry. Worker never mutates registry or closes borrowed original. Return envelope contains ticket and effect disposition after last access; coordinator consumes exact ticket once, including stale completion and shutdown discard. Duplicate/foreign/malformed ticket cannot reduce count; quarantine invariant failure and stop new protected admissions, preserve unresolved custody. Revocation is ordered against access admission; a worker-side flag check alone cannot promise no syscall starts after cancellation. An already admitted access may finish; no new access admission after revoke. Native access admission implementation and memory ordering remain design gates. No lock held across native syscall. Dependent cursor lease has separate charge and lineage, not an implicit worker borrow.

Recovery: distinguish no effect, known effect, partial effect, unknown effect. Only qualified evidence can resolve effect; stale completion cannot publish graph results but must report effect and return custody. Unknown cannot be retried from correlation receipt or pathname. Transfer to recovery owner is allocation-free using pre-reserved capacity; original job retirement may proceed only after explicit transfer and durable-enough recovery accounting for the supported process lifetime. Process crash closes kernel descriptors but loses volatile evidence; no restart-safe recovery claim. Crash recovery requires separately qualified durable journal and namespace evidence or explicit unsupported outcome. Never claim unknown effect resolved by process exit. Origin-retired ack means all ready pins resolved to abort/retirement or published job ownership, not all job borrows closed; delivery ack only retires receipt delivery. Source and destination cannot substitute for each other even if numeric metadata matches.

Isolated controls: exhaust each reservation class independently; failure at each acquisition step; role substitution; epoch reset with published job; duplicate/foreign return; revocation before/after access admission; stale completion with partial/unknown effect; transfer recovery at capacity; origin ack while job borrow remains; abort with active borrow; dependent cursor retirement; close disposition fault; nonwrapping ID exhaustion. Model tests establish accounting and ordering only, native descriptor and effect controls separate. Next specify bounded registry data structures and exact reservation transaction, then isolated model implementation subject to stage gates. No numeric production limits or production changes.


#### Stage 2.3 continuation — bounded registry storage and reservation transaction (2026-12-08)

Proposed isolated design, following FS-0058. Use fixed-capacity slot tables allocated at registry initialization for leases, borrow tickets, dependent cursors, admission reservations and recovery obligations; bounded evidence arena or fixed-size evidence blocks, with explicit byte charge including allocator overhead. Free lists give constant-time slot allocation; slot index plus nonwrapping incarnation and service epoch identifies a record, never fd or address. Exhausted incarnation permanently disables that slot until qualified service restart; do not wrap. Intrusive owner lists and retirement-ready queue avoid global scans and allocation during cleanup. Queue membership bit prevents duplicate insertion; unlink before reuse. Each outstanding ticket reserves its own return storage, separate from pool result slot. Recovery record reserved before effect-capable access; if one attempt can create multiple independent unresolved effects, reserve worst-case distinct records or reject/split before access. No unbounded list of effects inside a fixed record.

Budget vector: lease slots, actual/potential descriptors, borrow tickets, cursor slots, evidence bytes, pending result bytes, retirement entries, recovery entries, task/completion capacity. Charge independently at process and applicable owner scope; a borrowed original fd consumes ticket but not another fd charge, converted or duplicated fd consumes a separate charge. Reservation must cover peak simultaneous usage, including transient acquisition and failure cleanup. Process reserve for recovery/retirement cannot be consumed by ordinary work. Capacity values remain symbolic pending measured platform limits and owner review; OS descriptor limit is not an application budget. Checked arithmetic, reject overflow before mutation. No unbounded allocations hidden in a record or worker result.

Transaction: coordinator validates immutable request shape and roles, computes checked worst-case vector, checks all process and owner limits, reserves all slots/bytes and publication/return/retirement/recovery capacity, then issues reservation token. Failed preflight changes no state. No allocation or external call in commit section; reserve from preallocated free lists only after complete feasibility check. Acquisition happens outside commit section under reservation; each acquired descriptor is immediately recorded in its preassigned custody slot before any subsequent fallible step. On failure mark acquired subset retiring and return unused reservations; acquired charges remain until actual close disposition. Ready publication requires exact reservation token and all required validated evidence; commit transfers association without releasing process charge or allocating. Reserve target job quota before Ready; transfer reservation to actual job on admission, return on abort. No partial source/destination publication. Worker submit refusal consumes exact unused ticket locally; accepted task must return ticket even when cancelled before execution. Result pop does not return registry capacity. Admission and return serialized by coordinator; access admission/revocation needs separate qualified synchronization. Recovery capacity is held through effect disposition, not merely task completion.

Exhaustion behavior: distinguish permanent unsupported capability, invalid request, per-owner limit, temporary process pressure, identity exhaustion, native acquisition failure. Temporary pressure permits bounded scheduling/backpressure before effect, never pathname fallback, automatic replay after unknown effect or bypass of reserved cleanup. Fairness uses existing scheduler where applicable; no unbounded retry loop or wait while holding coordinator lock. A blocked native call retains all charges; elastic worker growth cannot exceed registry budgets. Cleanup queue processes bounded work per coordinator turn, prioritizes returns and retirement over new acquisition; stalled cleanup remains visible and charged. Shutdown rejects new reservations, drains exact returns, closes only eligible leases; unresolved native access prevents clean shutdown, not permission to force-close. Invariant violation freezes new protected admission and preserves evidence for diagnosis.

Isolated model acceptance: conservation per class (free + reserved + live + retiring/recovery = capacity, mutually exclusive accounting states); owner totals reconcile with process totals including unassigned reserves; no slot reuse before exact return/close; all-or-nothing vector preflight; rollback at every acquisition boundary; target quota exhaustion before Ready; recovery reserve saturation before effect; queue deduplication and stale generation rejection; counter overflow and incarnation exhaustion; blocked borrow with unrelated progress; bounded retirement drain; zero live charges at clean shutdown. Negative controls intentionally omit one charge or reuse a slot and must fail independent oracle. Model-only, no native effect qualification. Next define concrete isolated model module/API and test inventory, subject to stage authorization. No production code, numeric limits or owner test batch.


#### Separate narrow repair proposal — discovery cancellation custody (MOD-0036, 2026-12-08)

Pinned audit tree e7d884738a54dfb4e55da079b856ac5e8be9eae9. Executor blob 76c1d9709e6ed95ffcd46d910ae954a0d3145362, Manager ad5d88eff1935a0d623369d1a94b9583538f1508, Runtime 56258192c8b84f19b8539d576dca59f0ca0cceb2. Revalidate on actual repair base (current master/A11 and LS changes not assumed identical). Direct route coordinator:582 -> Runtime:85–95 -> Manager:3101–3145 -> Executor:308–330. Executor:560–580 copies retained raw fd into task and marks job in-flight after accepted submit; coordinator serialization prevents cancellation interleaving before mark. Worker may still access after Manager invalidates token. Direct cancellation closes anchor without in-flight guard. Explicit/policy conflict cancellation coordinator:675, policy:74,129 -> Manager:3147–3151 -> cancelJob, bypasses executor cleanup. Manager discoveryComplete:1631–1647 is not a physical return predicate and can be false/null even for cancelled job (unscanned root check); do not rely on it alone for cancellation cleanup. Executor drain:425–525 adopts root before acceptance and defers in-flight finish; moving cleanup behind a guard without moving/reconciling after finish can strand anchors. Existing releaseResource:262–279 already checks in-flight. Runtime retirement:58–83 and lifecycle retireReadyJobs require ledger empty and executor quiescence. Shutdown executor joins pool before retained anchors close. No runtime reproduction.

Minimal proposed change: retain existing raw borrowed fd and conservative per-job in-flight fence, no new protected registry. Explicit cancellation closes only retained cursors (not worker-owned), marks existing anchor custody for retirement or derives cancellation from authoritative Manager state; no allocation-dependent cancellation marker. Conflict cancellation must reach same discovery cleanup, including when operation workers keep job logically running. Do not change operation cancellation behavior by blindly routing conflict through Runtime.cancelJob. Prefer common post-command/post-policy reconciliation hook or exact affected-job callback after successful Manager cancellation; cover every actual caller on target base. Terminal reconciliation also handles non-cancel terminal outcomes and no-worker retained resources. Avoid unbounded scan of all jobs/roots per turn: use existing retained resource index and bounded resumable cleanup or existing bounded job publication pass; prove progress without future external wake. No new work for cancelled job. Completion handling returns physical in-flight ownership exactly once after last worker access, then reconciles cleanup; ensure all error/continue paths use common epilogue. Do not adopt provisional anchor for stale/cancelled completion; dispose it and ledger handle exactly once. Distinguish accepted-but-discarded subtree from published batch before retaining cursor; if this requires Manager API expansion, isolate and review separately rather than silently expanding repair. Existing successful discovery and pause/yield behavior preserved. Keep retirement gate and shutdown join ordering. Fix coordinator retirement_requested flag only after successful request, with bounded retry and wake, as separate small liveness subincrement if approved. No effect authorization, protected integration, LS policy changes, or pathname fallback changes.

Regression plan: deterministic worker gate after task acceptance before first anchor access, direct cancel, independently force fd-number reuse in private fixture negative control, positive authorized access, exact close and ledger history; active syscall gate before return, cancellation cannot close original; stale root-open completion with newly acquired anchor; conflict cancel via explicit/policy/rename failure, including running operation and retained cursor without completion; cancellation of job A while B progresses; submit refusal, allocation failure in cursor/anchor adoption and retirement request retry; accepted-but-discarded subtree; normal yield/resume and normal completion; shutdown queued/running/uncollected tasks and zero ledger on clean join. QA independent object/close observation, not just self-report. Native Debug only until PR stage; pin repair revision and exact test names. Gate must not force-close descriptor in positive repaired path. No production edits until owner approval through MOD. Request QA review of fixture feasibility and scope; prepare separate branch from agreed base only after approval. This is proposal, not patch or qualification.
