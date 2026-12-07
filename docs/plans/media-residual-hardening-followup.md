# Media residual hardening — isolated follow-up

Date: 2026-12-07
Branch: `fix/media-residual-hardening`
Base: `cd68212ab9eb85fcdeadda11e18fc89cbc01791b` (PR #202 documentation head)
Status: MH-01–09 implemented and targeted Debug-qualified on `d77607447931b098177a95264ecb35e19f5dc1da`. Full Debug/ReleaseSafe regression and PR qualification pending. PR #202 merged to master on 2026-12-07; do not modify it.

## Confirmed findings and implementation contracts

- MH-01: `Client.pump` clears `identity_needed` after failed submission, while the in-flight identity reply has no independent signal-era refresh demand. Preserve the refresh bit from signal invalidation; record whether a request was admitted and retry only transient transport errors. A failed old request must never consume newer demand.
- MH-02: `identityReply` and `snapshotReply` reset backoff before verifying the sender, reply shape and body. Validate and publish first, then reset the appropriate retry state. Wrong sender and malformed replies are permanent protocol failures, not timed retries. Newer signal/revision demand must survive stale response retirement.
- MH-03: `Lifecycle.onFallback` currently returns on any short/failed read without classifying EINTR, EAGAIN or persistent descriptor failure. A persistent failure must not spin.
- MH-04: `src/media_tests.zig` does not import `media/lifecycle.zig`.
- MH-05: Real Wayland timerfd dispatch and event-source retirement lack direct test coverage.
- MH-06: Recovery completion tests use synthetic responses and do not prove full asynchronous submit-to-publication behavior.
- MH-07: Audit owner retry backlog and reconciliation fairness under repeated transient failures.
- MH-08: Verify disconnection clears retries, sources, deferred queues and ownership epochs.
- MH-09: Verify D-Bus capacity eventfd error handling in `src/dbus/connection.zig`.

## Order and acceptance

1. Fix MH-01 and MH-02 with focused tests covering signal during in-flight request, failure, invalid/wrong-sender replies, stale revisions and valid data recovery.
2. Fix and test timerfd fallback, register lifecycle test and exercise real dispatch and retirement.
3. Audit owner discovery fairness, disconnect cleanup and capacity eventfd. Avoid changing the shared D-Bus API without necessity.
4. Add real transport recovery coverage and verify no playback retransmission.
5. Batch Debug tests during development; run full Debug and ReleaseSafe qualification before opening a PR. Record the tested SHA.

Invariants: fixed 128-player/slot limits, bounded scheduler work, asynchronous event loop, exact owner and revision fences, independent snapshot/identity retry, no optimistic state publication and no retries for playback commands.

Physical media-key testing remains deferred. Preserve local formatting-only changes to `src/media/selection.zig`; GitHub writes never touch that working-tree edit.

## Targeted qualification evidence (2026-12-07)

- `zig build test-media --summary all`: 52/52 passed.
- `zig build test-media-bus --summary all`: private D-Bus transport timeout, recovery, backoff reset, and no playback replay; all scenarios passed.
- `zig build test-media-restart --summary all`: full daemon restart, recovery and token continuity passed.
- `zig build test-dbus --summary all`: 64/64 passed (50 unit plus 14 additional tests); full D-Bus integration passed.
- `git diff --check origin/feat/media-controller...HEAD`: clean at tested revision.
- Tests exercised intended fault-injection warnings; no command failures. Media unit tests cover retry budget exhaustion; production long-lived poor owners need follow-up observation.
- Remaining qualification: full compositor/UI/config/Files regressions, production build, ReleaseSafe, base-master alignment, and physical media keys (deferred owner testing).
- Original media-controller implementation files on `master` equal `cd68212a` after PR #202 merge. Prepare a clean `master`-based follow-up branch for review; do not rebase the already-qualified worktree branch silently.
