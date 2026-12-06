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
