# Live search residual authorization audit

Date: 2026-12-07
Audited revision: 3a190318ab92331d320d390277d417995ee92a48
Qualification baseline: 1044 passed, 6 skipped in Debug and ReleaseSafe; production build passed (owner-reported).
Status: source audit increment; not runtime qualification or merge approval.

## Contract

Original selection authorization must survive preparation, retries and recovery. Final-state integrity does not establish operation-history integrity. No unauthorized temporary mutation is permitted. A descriptor pins an object, not its namespace position. No-replace and exchange are not conditional identity mutations. Shared primitives belong to src/platform; do not duplicate them here.

## Operation matrix

| Operation / source | Authorization and evidence | Ownership / mutation boundary | Residual risk | Shared dependency / evidence needed |
|---|---|---|---|---|
| Root discovery, io_discovery_executor:709 | Original selected root incarnation checked on new anchor | Retained anchor/cursor | Relocation, descendant substitution, mount transitions | S03; replacement and relocation tests |
| Descendant traversal, io_discovery:221,334,555 | Root scope, discovered child observations | Component descriptors; separate stat/readlink | Child replacement, mount alias, inconsistent symlink target | S03; controlled child and link substitution |
| Regular copy, io_copy:731,825 | Root incarnation on opened source | Source and exclusive staging descriptors retained across yields | Mutable contents; descendant source authorization not equivalent to root authorization | S03/S06; positive and stale root tests, descendant and content policy tests |
| Move, io_move:108–116 | Original root checked by pathname | Absolute-path rename | Source/ancestor substitution; type-dependent helper selection | S05; boundary injection, independent history |
| Directory create, io_directory:373–460 | Source descriptor and original root evidence | Parent descriptor; mkdirat then stat | Wrong parent, ownership acquisition gap | S03/S06; post-create substitution |
| Directory merge, io_manager:3032, io_directory:397–433 | Boolean merge approval, current directory type | Current destination opened then closed | Approved directory replaced during suspension; later child paths can redirect | S03/S05; conflict identity continuity and child containment |
| Symlink copy, io_symlink.execute | Original root stat, earlier literal target | Parent descriptor; symlinkat then fstatat | Target/evidence mismatch, parent substitution, replacement recorded as owned | S03/S06; positive immediate/deferred payload and creation race |
| New copy publication, io_copy:631 | Exclusive staging creation | Retained file/parent descriptors; renameat2 NOREPLACE | Staging name substitution; wrong parent scope | S05/S06; independent mutation history |
| Replacement, io_operation_executor:547, io_copy:787 and finishFlushing | Boolean replacement approval; current destination descriptor | Check both names then exchange | Conflict substitution and exchange race | S05; original destination evidence, two-name authorization |
| Replacement rollback and cleanup, io_copy.finishFlushing/unlinkOwnedDestination/unlinkOwnedDirectory | Retained descriptors, name checks | Reverse exchange or unlinkat | Unauthorized exchange/removal, ignored cleanup failure | S05/S06; failure and rollback history |
| Directory cleanup, io_directory:263–283,446,460 | Created result records device/inode, cleanup does not check them | Parent descriptor, direct unlinkat | Unrelated empty directory removed; failure and stale completion paths | S06/S05; deterministic replacement and allocation/sync failure |
| Symlink cleanup, io_symlink.unlinkIfOwned | Recorded device/inode after creation | Parent descriptor; check then unlinkat | Wrong ownership acquisition or replacement after check | S06/S05; independent history |
| Detach, io_detach:121–163 | Original root incarnation plus discovery metadata | Parent descriptor; unlinkat | Check/use race, ancestor replacement, ctime fallback false rejection | S03/S05; existing stale and positive file tests, directory fallback tests |
| Cross-device move | Copy-before-detach dependency | Separate publication and removal | Publication uncertainty, source replacement, partial completion | S05/S06; actual progress and durable publication contract |
| Finalization, io_finalize | Directory permission records | Reopened component descriptors | Namespace continuity and metadata authorization require further trace | S03/S05; audit remaining finalization paths |

S03/S05/S06 refer to the shared filesystem safety design. S08 notification evidence is separately required for search freshness; it does not authorize mutations.

## Source-confirmed findings and proposed disposition

- LS-A01 P0 candidate: directory cleanup ignores recorded identity at line 281; direct failure cleanup at 446 and 460. Preserve unrelated replacements; do not treat adding a stat check as an atomic fix.
- LS-A02 P0 candidate: conflict approval stores flags, not original destination identity. io_operation_executor prepares replacement from paths/token and merge from flag; current destination acquisition can reauthorize a replacement. Coordinate with shared audit; no duplicate primitive.
- LS-A03 P0 candidate: symlink and directory creation followed by pathname stat can acquire evidence for a replacement. Require owned creation and explicit unresolved recovery obligation.
- LS-A04 P0 candidate: ordinary move helper on FreeBSD uses link/unlink with unchecked rollback unlink, or check/rename fallback. Linux uses renameat2 NOREPLACE; neither provides conditional source identity. Native FreeBSD qualification pending.
- LS-A05 P0 candidate: new-file staging publication has no identity-conditional rename. Exchange and rollback have separate name checks. Require shared capability contract; fail closed when mandatory guarantees unavailable.
- LS-A06: io_tree.rootExpectedIncarnation:189–193 returns only explicitly selected root authorization. Worker preparation:615 uses entry ID, not ancestor root. Descendants require scope continuity and child evidence, not copying root identity into child payloads. Trace child operation preparation and re-acquisition before claiming coverage.
- LS-A07: io_discovery.matchesIncarnation:632 uses ctime fallback. io_detach excludes directory timestamps in ordinary metadata checks but still compares original incarnation. Authorized child removal can change ctime; final detach may reject. Do not refresh authorization or ignore ctime without approved evidence contract. Deterministic unavailable-birthtime test pending.

All severity assignments are proposed. Source evidence is not runtime reproduction. Reachability and release dispositions need owner/QA coordination.

## Qualification gaps

Existing operation executor tests cover stale authorized moves, directory and symlink copy rejection, direct stale detach and successful authorized regular-file copy/detach. No positive authorized symlink copy was found in the inspected operation executor suite. Inspect other suites before declaring global absence. Add immediate and deferred-sync positive tests, literal target verification, normal completion, and no leaked descriptors. Add ctime fallback characterization without weakening production checks.

For each mutation boundary, independent QA must observe transient mutations as well as final state, including cancellation, rollback and failure. Test hooks are synchronization aids, not independent evidence. Do not introduce production dependencies on QA.

## Remaining audit and release gates

Trace full conflict decision admission, descendant action scope, finalization, retry/cancellation and recovery paths; verify shared design revisions and interface availability. Audit discovery stat/readlink continuity and all cleanup callbacks. Record reachability, owners and dispositions with shared safety and QA. No production changes in this increment. No merge until mandatory guarantees are qualified or unsupported operations are explicitly restricted. No local execution performed for this document.


## Increment 2 — authorization chain and coordinator boundaries

Source revision remains 3a190318 (documentation-only successor e0b3625c).

- LS-A06 descendant scope: io_manager.sourcePath:1948–1970 reconstructs absolute paths from root pathname and relative entry path. io_operation_executor:615 only attaches explicit root authorization. A retained discovery anchor does not protect subsequent worker path acquisition. Require root scope evidence, child evidence, descriptor-relative acquisition and explicit relocation policy. Test replacing selected root after discovery but before child copy/detach, with unrelated sentinel objects; test child substitution independently.
- LS-A02 conflict admission: io_operation_executor.registerCollision:1412–1460 re-observes destination with lstat on completion handling, retains only kind, and retries if ENOENT. io_manager.Conflict:25–36 and registerConflict:2882–2932 retain paths/types only. replaceConflict:3048–3074 consumes approval into Boolean flag. Distinguish collision-time evidence, displayed evidence and approved evidence. Approval must bind to displayed object and destination scope; re-prompt or reject on mismatch. Worker acquisition must not silently replace approval. Rename override redirects descendants and requires destination scope revalidation. Existing lstat on completion handling is synchronous coordinator I/O; move evidence acquisition to worker as part of coordinated fix.
- LS-A08 finalization: io_operation_executor:622–649 reconstructs destination paths with recorded device/inode/mode. io_finalize:153–215 opens components without following symlinks, verifies leaf device/inode/type and chmods pinned object through procfs. This avoids a leaf pathname chmod race but does not establish stable incarnation across reopen, mount identity, or original destination ancestry. Merged directory identity may already be unauthorized (LS-A02). Deferred filesystem sync opens pathname without equivalent containment. Require metadata permission scope and explicit sync target evidence; distinguish durability from mutation authorization.
- LS-A09 cancellation/recovery: io_manager.cancelJob:3109–3154 allows running bounded units to finish. io_executor.cancelJob:340–380 synchronously discards pending/retained payloads; drainCompletionsWithStats:390 onward discards stale or rejected results. Waiting work rebuilds input, yielded work retains input/continuation. io_copy.discard:1085–1178 may reverse exchange and unlink; complete:1181 onward may remove original staging object and ignores cleanup outcome. io_directory.discard removes by name without identity check; symlink discard checks then unlinks. Cancellation does not revoke already executed side effects or authorize rollback. Require worker-owned recovery, explicit unresolved obligation and actual mutation disposition; do not release recovery ownership merely because payload is freed. Coordinator callbacks can perform blocking filesystem cleanup, contrary to UI responsiveness requirement. Repeated map scans during cancellation also merit bounded-cost review.
- QA boundaries: root/child substitution after discovery; conflict substitution before display and after approval; destination relocation before finalization; cancellation before publication, after publication, during reverse exchange and before cleanup. Observe independent operation history and final state. Do not count hooks or production status as independent evidence.
- Proposed priority: LS-A01/A02/A03/A05/A06/A09 safety-critical reachability and interim restrictions first; LS-A04 native platform qualification; LS-A07 positive fallback characterization; LS-A08 metadata scope and durability. Owners and release dispositions require coordination. No production changes or runtime tests in this increment.
