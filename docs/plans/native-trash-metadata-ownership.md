# Native Empty Trash: metadata ownership contract

Status: Linux experimental primitives on `feat/native-trash`. This is not a production Empty Trash implementation.

## Problem

Independent GIO Trash publishers do not honor RediWM's staging `flock`. A live `info/<name>.trashinfo` can be replaced between a content check and a pathname-based unlink. An identical-content replacement is still a distinct object. Unlinking by the public name after the payload is removed can destroy a new publisher's metadata.

## Transaction contract

1. Authenticate the configured Trash root and its `files` and `info` descriptors.
2. Acquire the exclusive RediWM staging lock. Reject any retained contents.
3. Persist an intent record, then create a durable private copy of the metadata while **holding its original open descriptor**. Do not persist runtime mount or inode IDs.
4. Create a private `payload/` directory. Rename the selected payload into it without replacement, verify runtime identity, and synchronize both directories before recursive deletion.
5. On payload failure, attempt identity-checked no-replace recovery. Keep the intent, snapshot and any surviving payload for explicit inspection. Do not replay after a crash.
6. After payload deletion, verify the **pinned metadata inode** remains at the public info name and matches the snapshot. Atomically rename it into staging as `metadata-owned`.
7. Verify the staged inode is still the pinned original. If a concurrent publisher replaced the public name, return `ESTALE`, retain the displaced object, and do **not** unlink it. Do not infer ownership from byte equality.
8. Dispose of the verified private metadata object, sync staging, and then clear the snapshot and intent. A later failure retains available recovery evidence and blocks the next transaction.

The live `.trashinfo` is never unlinked by its public pathname. The private metadata is removed only after the original descriptor and staged object have matching runtime identities. A new publication at the old public name must survive.

## Limitations and gates

- There is no Linux atomic rename conditional on a previously observed inode identity. A publisher racing exactly between preflight and rename may have its **new** metadata moved into private staging. Post-rename identity detects this and preserves the object, but automatic restoration is unsafe if its public name was reused. This must be surfaced as a recovery-required error. The regression injects this race deterministically.
- The staging lock coordinates only RediWM processes. The private staging directory must not be writable or manipulated by untrusted actors. Same-UID interference with the private namespace, or a racing rename between identity check and unlink inside that private directory, is not covered.
- The shared recursive deletion engine requires isolated trees. Its identity checks do not provide an atomic check-and-unlink syscall. File holders and independent writers require further qualification.
- A returned `removed > 0` is not equivalent to a fully completed Empty Trash operation. Metadata errors can occur after irreversible payload removal. Retained transactions require explicit inspection and safe recovery tooling.
- `directorysizes` update policy is not implemented. Existing path-based orphan sweeps must **not** be reused during concurrent GIO publication.
- Per-volume Trash discovery, mount containment, FreeBSD behavior, cancellation budgets, and Files/Desktop worker integration remain pending.
- No production caller should use these functions until cross-process replacement tests and integration gates pass. Run the C fixture suites before integrating Zig callers.

## Qualification fixtures

`tests/trash_metadata_claim.c` tests a normal claim, a new publisher reusing the public name, identical-content inode replacement before claim, same-inode content mutation, and identical-content replacement between preflight and rename. The latter must return `ESTALE`, set `claimed=1`, and preserve the moved foreign metadata. `tests/trash_stage.c` simulates metadata replacement during live payload deletion and checks that the replacement survives. `tests/trash_recovery_inspect.c` reports retained `metadata-owned` separately and never deletes it.
