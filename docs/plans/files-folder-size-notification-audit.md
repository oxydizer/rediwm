# Folder-size notification production audit

Date: 2026-12-06
Audited revision: 3279e74ef26ef632dc5208cd3bb35f9c4e9fdbf9
Branch: fix/files-folder-size-invalidation
PR: #197

## Verdict

The normal local-storage path works. Complete a small corrective batch before merge. Do not expand this release into shared dispatcher integration or a notification architecture redesign.

## Qualification evidence

The user verified automatic updates in Files after creation, deletion, nested modification, moves between measured folders, subfolder rename and subfolder deletion. Both Debug and ReleaseSafe Files suites passed: 967 passed, 6 skipped, 0 failed. The Debug build passed at the production integration revision 7f811113. The regression tests at 3279e74e use real filesystem operations and workers, without a second measurement request.

This audit is static source inspection, not fault-injection or resource-consumption qualification.

## Inspected paths

- src/files/sizetree.zig: registration, ownership, event delivery, lookup, shutdown.
- src/files/sizetree_worker.zig: scan ordering and publication.
- src/platform/watch.zig: notification backend and bounded event draining.

## Correct behavior

- Shutdown stops and joins workers before draining pending retirement and destroying the watcher, map and node storage.
- The service mutex serializes registration, event processing and retirement.
- Physical node reclamation releases watches.
- Workers register before scanning and drain notifications before accepting scan results. Bounded draining does not guarantee that all queued events have been processed.
- No obvious allocation leak was identified in the inspected notification code. This is not proof of leak freedom.

## Findings and release gates

### P1: Silent registration failure — before merge

watchDirectory returns silently on allocation or kernel registration failure. A scan can still publish an exact result with no notification coverage. Watch limits make this relevant to ordinary local storage.

Required: represent degraded coverage conservatively, and provide bounded recovery or revalidation without a busy retry loop. Test registration failure and recovery.

### P1: Incomplete overflow recovery — before merge

dirtyAllWatched invalidates measurements but retains registrations. An overflow can discard a watch-loss event. The cached watch ID can then prevent registration on a subsequent scan.

Required: rebuild notification coverage after overflow and invalidate affected measurements. Test lost coverage and subsequent mutations.

### P1: Broken stream recovery — before merge

drainNotifications closes the broken watcher, clears registrations and invalidates measurements. Nothing recreates the watcher, so automatic invalidation remains disabled for the service lifetime.

Required: bounded watcher recreation or conservative fallback while unavailable. Test failure, recovery and shutdown.

### P2: Watch ownership verification — before merge

forgetWatch checks generation but not the filesystem key. Verify both before removing a registration. Test that cleanup of an old node does not remove a replacement registration.

### P2: Directory identity race — follow-up

Registration resolves a pathname separately from the scan open. A concurrent namespace replacement can associate a watch with a different inode from the one scanned. Bind coverage to the observed directory identity in follow-up work. The initial release does not provide strict namespace-race guarantees.

### P3: Producer responsiveness — follow-up

Registration performs a filesystem syscall under the service mutex. Global invalidation can also hold the mutex for extensive work. Measure and reduce lock hold times in follow-up work.

## Release checklist

- [ ] Correct the three P1 findings and strengthen watch ownership verification.
- [ ] Add targeted regression tests for failure and recovery.
- [ ] Run Debug and ReleaseSafe Files tests and builds.
- [ ] Update PR #197 with qualification results and known limitations.

## Deferred scope

Identity-bound registration, moving registration outside the service mutex, event-driven wakeups instead of periodic polling, shared mutation dispatcher integration, and further wide-tree optimization remain follow-up work. Bounded event draining can permit transient stale publication under a backlog. Completed-write notifications do not guarantee continuous updates during an open write.

Do not merge into master without explicit authorization.
