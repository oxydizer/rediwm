# Native Trash audit — Stage 1 (in progress)

## Ownership
Files, Desktop and shared native Trash primitives are in scope. Alex owns Dock integration and GIO library replacement. Do not change generic transfer primitives without coordinating their consumers.

## Confirmed source findings
- P0-01: ops.deleteRecursive uses lstat followed by opendir on a pathname. A substituted symlink can redirect traversal. Ancestor replacement also affects recursive pathname operations. Use anchored descriptors, no-follow opens and identity checks; explicitly define residual concurrent rename risks.
- P0-02: recursive deletion has no mount boundary check. Device number alone cannot detect same-device bind mounts. Require mount identity or equivalent safe platform mechanism; fail closed where unavailable.
- P0-03: ops.moveItem falls back to crossDeviceMove, which copies then deletes source recursively. Source deletion can fail after partial removal. Do not reuse this fallback for native Trash without a qualified recovery protocol. Restore also uses this path.
- P0-04: trash.readSmall opens metadata without no-follow or regular-file validation. A FIFO can block a worker; symlinks can redirect reads. Open anchored metadata safely and validate file type before reading.
- P0-05: trash.sweepOrphans checks absence then removes metadata later. Concurrent publication can invalidate the observation. Define coordination and conservative recovery, including external Trash writers.
- P1-01: trash.listEntries treats opendir failure as empty and ignores readdir errors. Distinguish absence, inaccessible roots and incomplete enumeration.
- P1-02: trash.deleteEntry has no recursive cancellation; worker checks only between top-level entries.
- P1-03: removeMetadata discards cleanup failures; directorysizes is read and rewritten per entry, potentially quadratic. Batch or invalidate cache safely; preserve authoritative metadata.
- P1-04: existing home-only path model cannot represent per-volume relative Path values.
- P1-05: io_deletion.runBatches counts an entire failed gio batch as failed even if some entries moved. Native operations need per-item outcomes.

## Retain subject to qualification
Owned service payloads, asynchronous deletion worker pool, atomic progress/cancel controls, metadata parser structure, no-replace restore intent.

## Next inspection
Platform rename and mount APIs, root discovery, restore destination containment, service mutation publication, Desktop request routing, and tests. No production changes or runtime qualification yet.

## Platform primitive inspection

- P0-06: platform.fs.renameNoReplace is atomic on Linux but FreeBSD falls back to link/unlink or check-then-rename for directories. Existing renameNoReplaceAtomic refuses unsafe fallback; extend strict API to accept source and destination directory descriptors. Do not change existing callers implicitly. Atomic destination exclusion does not establish source identity.
- platform.dirwalk.Reader already supplies bounded-buffer descriptor-relative enumeration and distinguishes end from failure. Reuse it. Names are borrowed until next call; FreeBSD duplicate descriptors share directory offset.
- P0-07: dirwalk.statAt and statFd collapse all errors to null; Linux mount_root attribute does not check attribute support mask. FreeBSD only compares device. Destructive callers require explicit errors and verified mount containment; do not infer absence or safety from null or unsupported attributes.
- platform.mounts.idOfFd already uses STATX_MNT_ID and checks returned mask on Linux. Reuse for opened descriptors. FreeBSD returns null. Define a safe platform-specific alternative or refuse operations whose containment cannot be established.
- P0-08: mounts.Table.find matches lexical paths, not opened object identity. Stacked mounts, symlinked ancestors and concurrent mount changes can invalidate path-based discovery. Add mount-ID-based root lookup and validate opened root against the source parent. The existing table is advisory, not authority for deletion.
- P1-06: readMountinfo caps input near 4 MiB but can return a truncated table as successful. Destructive discovery must reject incomplete snapshots; do not silently select a parent mount.
- Use Linux no-cross-mount/no-symlink resolution where available, and validate opened directory identity. Descriptor anchoring alone does not prevent concurrent rename of an opened directory out of the tree or substitution of the final unlink name. Define threat model and residual limits; do not promise immunity to arbitrary same-UID concurrent mutation.
- Keep OS-specific primitives in src/platform per AGENTS.md. Preserve Linux/FreeBSD build support. Bound traversal depth, descriptors and memory; check cancellation between filesystem calls (cannot guarantee interrupting a hung syscall).

Next: inspect restore destination handling, service ownership and mutation publication. No production changes or runtime qualification.

## Comparative upstream audit (GLib main, GVfs master)

References (independent implementation; no upstream code copied):
- https://github.com/GNOME/glib/blob/main/gio/glocalfile.c
- https://github.com/GNOME/gvfs/blob/master/daemon/trashlib/trashitem.c
- https://github.com/GNOME/gvfs/blob/master/daemon/trashlib/trashexpunge.c
- https://github.com/GNOME/gvfs/blob/master/daemon/trashlib/trashwatcher.c

GLib's generic Unix topdir discovery walks parents comparing st_dev. It acknowledges same-device multiple mounts and bind mounts through EXDEV handling at rename. It refuses cross-filesystem trash moves rather than copying/deleting. Retain refusal, improve mount identity validation. Shared .Trash requires a directory with sticky bit; private user directory requires ownership. Metadata names are reserved exclusively, full metadata written before item rename; home paths absolute, volume paths relative where possible. Ordinary rename does not independently protect an existing data entry from replacement. Require atomic no-replace. Metadata-first publication confirms absence of data is not proof of orphan metadata.

GVfs stages deletion by moving items into expunged and queues recursive background cleanup. Its recursive cleanup requests no-follow enumeration but has no explicit mount boundary guard, discards errors, changes directory mode and has no cancellation. Success at staging does not prove physical deletion. Consider staging only with explicit recovery and completion semantics; do not inherit this behavior by default. Watcher enumerates mount entries and filters mounts; this is discovery, not proof of safe traversal.

FreeBSD conclusion: upstream generic device-based discovery is not a sufficient destructive containment guarantee. Investigate fstatfs/getfsstat and nullfs/ZFS semantics independently. FreeBSD port patches and actual runtime guarantees not yet audited. No production code changed.

## Linux containment audit

The existing src/files/torrent/helper_transfers.cpp cleanup opens child directories with openat2, O_DIRECTORY/O_NOFOLLOW and RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV. It uses unlinkat and rechecks directory device/inode before final removal. This is a useful in-tree precedent, not a complete race-proof deletion contract. Do not migrate the torrent consumer in this branch without coordination.

Proposed strict Linux platform interface: acquire and validate Trash root descriptors separately from descendant traversal; use single-component names, openat2 with the above resolution constraints for descendant directories, verified STATX_MNT_ID for root identity and explicit errors, bounded dirwalk.Reader enumeration, and descriptor-relative atomic no-replace rename and unlinkat. Do not fall back to unrestricted pathname traversal if required kernel support is absent. Root discovery may legitimately cross mounts before the root is pinned; descendant traversal may not. Symlinks are leaf entries, never traversal targets. Mounted leaf entries must not be removed; report errors, including EBUSY. Recheck identity before destructive operations, but acknowledge the remaining check-to-unlink race and concurrent relocation of opened directories. Evaluate private staging and recovery separately before choosing a deletion protocol.

Qualification must cover same-device bind mounts, nested mounts, symlink substitutions, root and child replacement, concurrent relocation, unsupported syscalls, permission errors, cancellation and resource limits. No production implementation or runtime qualification yet. FreeBSD runtime investigation remains pending; Linux design proceeds independently.

## Shared extraction audit — torrent cleanup

User approved extracting shared primitives and migrating the torrent consumer after qualification. Source: src/files/torrent/helper_transfers.cpp; build/apps.zig builds the helper with an external C++ compiler. Preserve the existing build and FreeBSD-disabled default. Audit ABI/link integration before selecting implementation language.

Torrent policy stays with torrent: recorded uid/device/inode, source protection, detached-handle readiness, manifest v2 authorization, atomic sibling isolation, fsync and completion registration. execute_deletion_cleanup selects Trash or permanent removal only after authorization. Shared code must not bypass these gates or claim crash recovery on its own.

Extraction candidates: absolute component-wise no-follow directory acquisition (root discovery permits mount crossing), strict descendant openat2, explicit identity queries, descriptor-relative no-replace rename, bounded recursive deletion. Preserve caller ownership of root descriptors and explicit errors. The current recursive walker has no depth/fd budget or cancellation, uses dup/fdopendir at each depth, rechecks directories before rmdir but not leaves before unlink, and cannot prevent concurrent relocation of opened directories. Rechecks narrow but do not eliminate races. The sibling isolation name is not a private staging directory. Existing trash_storage also opens metadata without O_NONBLOCK, compares st_dev rather than mount ID and acquires four descriptors before entering its cleanup scope, allowing leaks on intermediate failure. Keep metadata and manifest policy separate from generic traversal; coordinate fixes with torrent owner.

Plan: audit build and tests, define C-compatible ownership/error/cancel contract, implement and qualify shared platform primitives in isolation, then migrate torrent with regression coverage before Files/Desktop integration. No production edits or runtime tests yet.

## Shared primitive build and regression audit

build/apps.zig builds rediwm-transfers with system c++17 to match distro libtorrent ABI; Files uses Zig with libc and existing C source integration. Prefer a shared C platform source and C ABI with thin Zig wrapper, compiled into each consumer; no new runtime library. Compile the C source as C, not implicitly as C++ through the existing driver; track source/header build inputs. Keep platform-specific code under src/platform per AGENTS.md. Preserve optional transfers builds and portable packaging. Confirm all Files/service/test build roots before integration. FreeBSD destructive operations must refuse unsupported containment until qualified.

Existing test-files-torrents runs tests/files_torrents.py and tests/files_torrent_browse.py. The former checks production deletion, authorization manifest, active/paused/pending disk barriers, interrupted deletion, pending data preservation, dedicated storage deletion with outside symlink and sibling preservation, and recoverable Trash moves. Preserve these tests. Add standalone platform tests independent of libtorrent for mount/bind containment, identity substitution, leaf symlinks, cancellation, depth/fd budgets, error propagation and descriptor ownership. Mount fixtures must be isolated and report explicit skips if unavailable. Run both Debug and ReleaseSafe and existing torrent regressions before migration qualification. No tests executed in this audit.
