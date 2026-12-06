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
