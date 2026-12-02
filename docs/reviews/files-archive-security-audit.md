# Files archive security audit

Audit target: `Mel34/rediwm` master at `51f5732517719658159a780c9bc3760e0994bfc6`.

The hardening work is being prepared on `fix/files-archive-security-hardening`. This report distinguishes verified protections from items that still need a policy decision or manual validation.

## Verified protections

- Archive creation and extraction credentials are stored in dedicated secret buffers and sensitive I/O payloads.
- Secret buffers are scrubbed when fields are cleared or destroyed, when manager-owned credentials are transferred to worker payloads, and when libarchive readers/writers are closed.
- Job snapshots and ordinary archive status messages contain archive paths and state, not passwords.
- Archive errors are surfaced by error category/name; password values are not included in log formatting.
- Extraction stages are private directories; extracted regular files are created with owner-only access before publication.
- Worker-side extraction failures retain their staging path for coordinator-owned retryable cleanup; successful extraction transfers staging to the publication barrier.
- Archive staging already has a coordinator-owned cleanup queue with retry/backoff for physical deletion.

## Changes in this hardening branch

1. Reserve the archive staging ledger handle and map capacity before dispatch. Successful, failed, cancelled, stale and discarded worker results can transfer staging ownership to the coordinator.
2. Keep failed extraction and archive-creation staging paths alive through completion instead of attempting best-effort recursive deletion on the worker and then forgetting the path. The coordinator's existing retryable cleanup queue now owns those trees, including partial plaintext.
3. Add regression coverage that verifies a failed archive completion retains its staging path and ledger lease for coordinator cleanup.
4. Enforce the 4096-byte passphrase limit consistently in the archive-create service, manager, worker payload, archive reader and archive writer.
5. Make manager-side password copying exception-safe so allocation failure cannot leave a partially registered operation or an uncleared temporary password copy.
6. Match libarchive reader initialization-failure cleanup to normal close ordering: release libarchive while callback data and its file descriptor are still alive, then close and free those resources.
7. Reset keyboard focus to the archive name when switching to TAR.GZ, normalize focus on subsequent key events, and ignore password buffers for TAR.GZ submission.
8. Add regression tests for failed-stage retention, the passphrase boundary and disabled TAR.GZ password-field focus.

## Remaining release checks

- **Expansion/disk-space policy:** extraction currently has entry-count and pathname bounds but no aggregate decompressed-byte budget or free-space preflight. A compressed archive can therefore consume substantial disk space. Do not describe the current extractor as zip-bomb resistant. Prefer a filesystem-available-space budget with a safety reserve over an arbitrary small fixed archive-size cap; implementation and policy remain open.
- **Password retry policy:** attempts are counted but not capped. A local retry lockout is not a meaningful defence against offline password guessing, so no security claim should depend on it. Decide whether a modest UI retry cap is desirable for usability.
- **External interoperability:** internal libarchive round-trips do not prove compatibility with 7-Zip. Verify encrypted ZIP creation and extraction against an external AES-256 ZIP implementation.
- **Large archives:** manually test large encrypted ZIP browsing, member extraction, cancellation, and available-space failure behaviour once a space policy exists.
- **Final validation:** run the complete Files suite, full test suite, Debug build and ReleaseSafe build on the target Arch/Zig environment. Then review the resulting diff before merging.

## Current assessment

This branch closes the identified staging-ownership gap: extraction and archive-creation failures after staging exists now transfer the path to coordinator-owned cleanup instead of discarding it after a best-effort worker deletion. It also aligns libarchive reader initialization-failure teardown with normal close ordering and enforces the password boundary at the reader API.

The new code and regression tests still require formatting, the complete Files and project test suites, Debug/ReleaseSafe builds, and manual encrypted-ZIP interoperability checks on the target Arch environment. The aggregate decompressed-byte/free-space policy remains unimplemented, so this work must not be described as zip-bomb resistant or as a final security sign-off.
