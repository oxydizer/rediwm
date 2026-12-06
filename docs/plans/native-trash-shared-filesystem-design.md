# Shared filesystem safety — proposed design

## Scope
Extract torrent filesystem mechanisms into a C platform implementation with thin C++ and Zig adapters. No GLib, GIO, libtorrent or application dependency. Preserve torrent authorization, manifests, source protection, isolation, fsync and completion policy. Trash root discovery, metadata and recovery are separate. Do not migrate unrelated generic transfer callers.

## Interface
Names below are conceptual, not frozen ABI. Prefix exported C symbols rediwm_. Use extern C guards, fixed-width identity fields and explicit result status plus captured OS error. Borrow input descriptors; returned descriptors are caller-owned and CLOEXEC. No global mutable state or threads.
- open_root: absolute component-wise no-follow directory acquisition, reject dot/dotdot and ambiguous components, permit mount crossing during discovery; caller validates root ownership and expected identity.
- open_child: single-component directory open beneath parent, no symlinks or mount crossing; Linux openat2 strict flags. No unsafe fallback.
- identity_at / identity_fd: explicit status, mount identity, device, inode, type and uid; check required statx masks. Mount identity representation must support FreeBSD without assuming Linux IDs. Do not compare persistent Linux mount IDs across boots.
- rename_noreplace: descriptor-relative atomic destination exclusion, no copy/delete fallback. Source identity checks are separate; EXDEV is explicit.
- remove_tree_at: authorized parent/name plus expected identity and pinned mount identity; remove leaf symlinks without following them, reject mount crossings, recheck identities before destructive operations. Never remove parent/root descriptor itself. Provide contents-only mode for torrent so existing fsync and root removal sequence is retained.

## Traversal and ownership
Use bounded depth-first traversal, no full directory listing. Proposed defaults depth 64 and additional descriptor budget 128, subject to implementation and qualification. Account for enumeration descriptors as well as opened directories. Use CLOEXEC and close all owned resources on every exit. Caller can supply limits within safe bounds. C implementation may use readdir with explicit errno and independent directory stream; do not change dirwalk.zig folder-size consumers. Reuse semantics rather than duplicate a second destructive walker. Cancellation callback with opaque context is synchronous, optional, must not reenter or block; check before each destructive call and between filesystem operations. No promise of interrupting blocked syscalls. Report removed count, first error, cancellation and partial progress; distinguish missing, replaced, mount boundary, unsupported, permission, resource limit and I/O failure. Missing expected entry is not silently successful. Saturate counters or return overflow explicitly.

## Threat model
No symlink traversal or mount crossing during descendant opens. Inspect leaves without following links; reject mounted leaves. Root discovery may cross mounts but must pin and validate root before descent. Validate identity before traversal and final removal; revalidate ancestry as feasible. Linux statx mount IDs are runtime identities; use unique mount ID where supported with a consistent comparison domain. Ordinary mount IDs may be reused; keep relevant descriptors pinned. No claim of atomic compare-and-unlink or immunity to same-UID concurrent rename. An opened directory can be relocated outside its original tree. Isolation reduces exposure but does not prove exclusive access; evaluate private staging and recovery in application design. Refuse unsupported kernel protections; FreeBSD destructive traversal remains unsupported until containment is qualified. Do not change existing FreeBSD behavior outside migrated callers.

## Build
Compile C as C with system cc for external C++ helper, and addCSourceFile for Zig consumers; track source/header inputs and use target-consistent flags. Verify optional transfers, Files service and test build roots and portable packaging. No extra runtime library. Audit actual build graph before wiring.

## Qualification and migration
1. Freeze API and test contract; implement strict Linux primitives in isolation.
2. Standalone tests for invalid components, missing vs inaccessible, symlinks, same-device bind mounts, nested mounts, identity substitution, concurrent relocation limits, cancellation, depth/fd budgets, descriptor leaks and unsupported syscalls. Use isolated roots, explicit skips for unavailable mount fixtures. Deterministic fault injection where possible; do not claim race immunity.
3. Migrate torrent low-level calls, preserving manifest and fsync ordering, diagnostics and authorization. Run test-files-torrents and Debug/ReleaseSafe builds. Do not silently alter torrent recovery semantics.
4. Integrate native Trash only after its separate root/metadata/recovery design and qualification. Coordinate shared mutation infrastructure.
5. Qualify FreeBSD with contributor assistance before enabling destructive traversal.

## Status
Proposed design; no production code or runtime tests. Remaining Stage 1 audit: restore destination safety, service ownership/mutation publication, Desktop routing, full build graph. FreeBSD runtime qualification pending.
