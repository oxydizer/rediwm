# Native Empty Trash — implementation plan

## Scope

Replace Linux gio trash --empty in Files and Desktop with a native batch permanent-delete operation. Reuse the existing I/O service, deletion engine, progress reporting and cancellation. Leave ordinary Move to Trash and Restore unchanged. Retain the FreeBSD fallback until native support is qualified.

This plan supersedes the earlier transaction-oriented recovery plan. Do not pursue atomic multi-object restoration or a general transaction engine.

## 1. Deletion and metadata cleanup

- Authenticate Trash directories and enumerate entries on a worker.
- Reuse shared safe_fs containment and identity checks.
- Delete each payload with the existing safe deletion primitives.
- Remove associated metadata only after successful payload deletion and validation.
- Preserve surviving payloads and metadata on failure or cancellation.
- Use no-replace rename where recovery requires a move.
- Retain existing staging evidence; never silently discard or destructively replay it.

Sequential filesystem operations are acceptable. Independent publishers are not controlled by RediWM advisory locks. Do not claim atomic payload/metadata association. Reject detected replacements and preserve ambiguous records.

Review existing staging code for reuse. Remove unnecessary transaction machinery only after confirming that retained recovery data remains accessible.

## 2. Shared service integration

Route Files and Desktop Empty Trash through the existing I/O service. Reuse workers, job lifecycle, cancellation and progress. No synchronous filesystem work on the UI thread.

Reuse the existing conflict queue and Files conflict dialog for retained recovery conflicts. Allow Restore metadata (no overwrite, subject to fresh validation), Keep both, and Cancel. No Apply to all. Reuse the orphan conflict host. Do not hold a worker or staging lock while awaiting a decision.

## 3. Compatibility

Support home and applicable per-volume Trash locations. Audit interference from existing Restore, Delete and orphan cleanup. Safely invalidate directorysizes. Avoid unrelated changes to Trash management.

## 4. Qualification

Batch related tests. Cover normal and repeated emptying, partial failure, cancellation, symlinks, mount boundaries, replacement races, retained recovery evidence, concurrent jobs, Files and Desktop entry points, resource ownership and large directories. Run full Debug and ReleaseSafe regression suites before production qualification.

Remove superseded prototype code after qualification. Do not merge to master without authorization.

## Engineering policy

Prefer existing infrastructure and small, testable changes. Do not build a transaction engine to implement batch deletion. Preserve data on failure and report uncertainty rather than promise unsupported atomicity.
