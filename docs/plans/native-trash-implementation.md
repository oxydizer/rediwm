# Native Trash implementation roadmap

## Objective
Remove the gio executable and GVfs dependencies from Files and Desktop. Include Dock Trash drops. Alex owns the separate GIO library replacement. Retain sound native code; do not merge to master without approval.

## Stages
1. Audit existing Trash code, consumers, executable dependencies, ownership, cancellation, errors, metadata, mutation notifications and tests. Record findings in native-trash-audit.md.
2. Design a shared application-neutral Trash subsystem in native-trash-design.md. Define asynchronous requests, progress, completion, ownership and mutation publication. Coordinate with Alex and the folder-size/live-search mutation workstreams.
3. Discover and validate home Trash (XDG_DATA_HOME or HOME fallback) and per-volume .Trash/$uid and .Trash-$uid roots. Check ownership, permissions, mount identity and symlink safety. Use directory-relative operations where appropriate.
4. Implement native Empty Trash using audited deletion primitives. Enumerate on workers, independent of UI selection. Preserve roots, report partial failures and cancellation, remove metadata only after successful item deletion.
5. Implement native Move to Trash: collision-safe names, specification-compliant .trashinfo encoding and timestamps, atomic same-filesystem moves, concurrency and interruption recovery. Never silently permanently delete. Cross-filesystem fallback requires a separate safety design.
6. Harden restore and permanent deletion across roots. Never silently overwrite on restore. Handle missing parents, unavailable volumes, malformed metadata and interrupted operations. Treat metadata as untrusted.
7. Integrate Files, Desktop and Dock. Expose reusable interfaces for Images and Keys; coordinate their migration with Alex.
8. Remove obsolete executable calls, dependency checks, errors, test substitutes and documentation. Retain GIO library replacement outside this branch.
9. Qualify functional behavior, multiple volumes, read-only mounts, permissions, symlinks, traversal, path substitution, concurrent collisions, cancellation, process termination, disk full, large directories, bounded memory, interoperability and operation without gio/GVfs.

## Invariants
- Filesystem integrity and recoverability take precedence over convenience.
- No synchronous filesystem operations on UI threads.
- No unbounded resource consumption or quadratic scans.
- Tests use isolated Trash roots, never the user's real Trash.
- Publish relevant filesystem mutations without stale cache or search authority.
- Commit coherent increments; qualify before merge.

## Baseline
On a system without GVfs, gio trash --list and gio info trash:/// fail with Operation not supported. Empty Trash delegates to gio trash --empty and fails. Native selected deletion and restore work. Diagnostic branch fix/files-empty-trash remains separate.
Module boundaries and detailed recovery protocol remain subject to the audit.
