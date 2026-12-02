# Files archive security audit

Audit target: `Mel34/rediwm` archive feature branch `feat/files-create-archives` at `17a6ffe`; hardening review performed on `fix/files-archive-space-budget`.

The hardening work is maintained on `fix/files-archive-space-budget`. This report distinguishes verified protections from items that still need a policy decision or manual validation.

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
9. Bound streaming extraction to 250,000 archive headers and 32 MiB of aggregate pathname metadata, including empty-file and directory-only archives.
10. Reserve estimated filesystem metadata space per selected path component, in addition to decompressed payload bytes.
11. Wait for an outstanding staging scan to finish before detaching or deleting its directory during cancellation.
12. Remove misleading pause controls for archive jobs and reject pause requests at the Manager boundary; archive workers currently support cancellation, not pausing.

## Remaining release checks

- **Expansion/disk-space policy:** implemented on `fix/files-archive-space-budget`. Extraction measures available blocks on the staging filesystem, reserves 10% of available space with a 256 MiB minimum and 1 GiB maximum, and enforces both the cumulative output budget and live free-space headroom before every data write. A separate streaming metadata budget now limits archive headers to 250,000 and aggregate pathnames to 32 MiB. Each selected path component also reserves 16 KiB against the same cumulative budget, so empty-file and directory-heavy archives cannot bypass the byte budget merely by carrying no file payload. `ENOSPC` is mapped to the dedicated space error on data writes, staging creation and symlink creation. No fixed archive-size ceiling is imposed.
- **Password retry policy:** attempts are counted but not capped. A local retry lockout is not a meaningful defence against offline password guessing, so no security claim should depend on it. Decide whether a modest UI retry cap is desirable for usability.
- **Cancellation semantics:** the worker checks cancellation between archive reads and bounded output writes. The coordinator waits for staging scans before cleanup, and already-published entries are not rolled back if cancellation arrives during publication. This matches the transfer model but should be documented as partial-publication semantics.
- **External interoperability:** AES-256 ZIP compatibility with 7-Zip or another independent implementation remains unverified. Internal libarchive round-trips are not sufficient evidence.
- **Crash recovery:** cleanup retries are retained in coordinator memory. A process crash can leave private `.rediwm-extract-*` staging directories behind; startup sweeping is still a separate recovery task. The directories are created privately, but this is not equivalent to crash-proof cleanup.
- **Final validation:** Files suite (826 passed, 5 skipped, 0 failed), full project build and ReleaseSafe build passed on the latest audit revision. The full project test suite and a separate Debug build were not part of this validation run.

## Current assessment

This branch closes the identified staging-ownership gap: extraction and archive-creation failures after staging exists now transfer the path to coordinator-owned cleanup instead of discarding it after a best-effort worker deletion. It also aligns libarchive reader initialization-failure teardown with normal close ordering and enforces the password boundary at the reader API.

The latest audit revision was validated on the target Arch environment: `zig build test-files` passed (826 passed, 5 skipped, 0 failed), followed by successful `zig build` and `zig build -Doptimize=ReleaseSafe`. Independent AES-256 ZIP interoperability with 7-Zip was not performed, and this report is not a claim of external interoperability or a complete security certification.
