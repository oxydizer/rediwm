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
