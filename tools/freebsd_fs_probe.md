# FreeBSD filesystem probe (draft v1)

Run the commands from an operator-owned private checkout/build directory (not a shared temporary directory). Use a FreeBSD base-system compiler. No root, packages or network required to build or run.

```sh
cc -std=gnu11 -Wall -Wextra -Werror -O2 tools/freebsd_fs_probe.c -o ./rediwm-freebsd-fs-probe
./rediwm-freebsd-fs-probe /absolute/existing/directory /absolute/existing/regular-file /absolute/existing/symlink
```

Replace example paths with operator-approved existing fixtures. Use quiescent, disposable local fixtures with non-symlink ancestors; do not use sensitive or special files, remote mounts or automount paths. The compiler writes the executable; the probe does not create fixtures or write filesystem objects. No file contents, symlink targets, directory entries or mount table are read. Directory opens and metadata queries can still trigger filesystem/backend activity, including automounts or implementation-specific timestamp effects. No guarantee of zero incidental effects. Avoid untrusted concurrent changes. Run without elevated privileges.

Up to eight absolute paths, 64 components each, bounded path length, at most three simultaneous probe descriptors (parent, leaf and kqueue) plus standard streams. No recursion, retries, subprocesses or event wait. Filesystem syscalls may block; no wall-clock guarantee. On systems without O_PATH only directory leaf acquisition is attempted. Ancestor traversal uses directory-only no-follow opens. Symlink leaf acquisition uses O_PATH|O_NOFOLLOW when available; failures are observations, not reasons to follow the target. Special leaves are rejected before acquisition; vnode registration is not attempted for acquired nonregular, nondirectory leaves. No mutation tests.

Output: versioned line-oriented key=value records, fixture numbers correspond to argument order. Numeric errno is retained; ENOSYS and EOPNOTSUPP are classified unsupported, other errors remain errors. not_attempted is distinct from failure. End marker indicates traversal finished, not all observations succeeded. No raw paths, usernames, hostnames, inode numbers, generations, fsids or absolute timestamps. Only timestamp nonzero/fraction-nonzero indicators and equality comparisons are emitted; these do not establish precision. Pair records compare acquired descriptor device and fsid values across fixtures, or report unknown if evidence is missing. Pair records describe acquired descriptors even if the path comparisons disagree. Comparisons are sequential observations, not simultaneous mount pins. Filesystem type and OS release/machine are disclosed. Review output before sharing.

Compile flags indicate header availability only. Descriptor/path equality compares device, inode and kind within a run, not persistent incarnation or namespace continuity. Nonzero generation/birthtime does not establish validity or reuse resistance. fsid equality is not proof of mount identity or alias exclusion. kqueue registration is not notification delivery or coverage qualification. No documented guarantees inferred from observations. O_RESOLVE_BENEATH/O_BENEATH presence is reported but runtime semantics are not tested. No atomic mutation, race safety, protected-access continuity or crash recovery claim.

Questions for FreeBSD expert: Which supported releases/filesystems provide metadata-only symlink descriptors, reliable birthtime/generation, mount-instance identity and descriptor-bound vnode notifications? What documented containment semantics apply to relative opens and ancestor relocation? Which observations are unavailable or misleading on ZFS, UFS, nullfs and network filesystems?

Draft source has not been compiled on FreeBSD. Independent QA review required before delivery.
