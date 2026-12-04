# Desktop DnD independent integrity audit

Baseline: upstream master e81089aae22858d1236931066fc78b2a83768de7.
Reference: fix/desktop-inbound-dnd:docs/plans/desktop-files-integration.md.
Status: investigation pending. No production changes or merge.

## Sequence
1. Read TESTING.md and Desktop, Files and Input agent notes. Trace source, target, worker, I/O service and staging ownership. Record source references and distinguish observed code from live evidence.
2. Establish an isolated nested session with disposable HOME, Desktop, XDG data/runtime directories and separate service. Never stop the user's real service or drag real files. Capture baseline commit, Wayland debug trace, compositor/client logs, job history and filesystem snapshots. Preserve evidence after failure.
3. Implement a test-only fixture and filesystem oracle using lstat, hashes, symlink targets, source existence and explicit terminal job outcomes. Missing evidence is not a pass. Record before/after snapshots and retain fixtures.
4. Extend existing nested automation where supported; otherwise provide reproducible manual gestures with automated filesystem checks. Coordinate test interfaces with fix/desktop-inbound-dnd; no production test hooks.
5. Reproduce baseline failure before testing the implementation branch. Trace advertised/selected actions, native marker, drop dispatch, request ID, terminal job state, source completion, staging release and actual unlink/rename actor. Use syscall tracing of isolated processes if needed. Do not infer deletion from a move action or a dangling link alone.
6. Run matrix on baseline and candidate separately. Report confirmed defects with source references, exact gestures and evidence; list unresolved cases separately.
7. Run zig build test, zig build, zig build -Doptimize=ReleaseSafe and relevant integration tests where environment permits. User performs strict live QC. Do not merge.

## Matrix
- Native Files to Desktop and Desktop to Files: move, Ctrl copy, multiple items, directories, genuine and broken symlinks.
- Home and Desktop folder targets: move/copy; Trash: trash regardless of Ctrl, verify trash payload and metadata.
- Internal Desktop reposition: unchanged bytes and paths; duplicate: independent regular file.
- Ctrl pressed/released mid-drag including without motion; unsupported copy must not become move.
- Conflicts: cancel, skip, rename, replace; failed and partial transfers; cross-filesystem moves.
- Archive export: staging remains available until receiver is done; cancellation and failure release safely.
- External applications: copy-only, move-capable, unsupported actions, source ownership.
- Escape, rejected target, drag out/back; no premature completion.
- I/O service unavailable/disconnected before submission and during job; no false success.

For every transfer verify destination type, contents, source existence and terminal outcome. For no-op verify unchanged paths and content. For partial operations verify each item independently. No implicit links; genuine links retain intended semantics. Compilation alone is not integrity evidence.

## Evidence and ownership
Keep test files, scripts and investigation notes only on test/desktop-dnd-integrity. Production fixes belong to fix/desktop-inbound-dnd. Record commit, case, action trace, job identifiers, before/after lstat and hashes, and relevant syscall evidence. Do not claim a root cause until the actor and mutation are established. The design reports implicit symlink creation; source disappearance remains unresolved.
