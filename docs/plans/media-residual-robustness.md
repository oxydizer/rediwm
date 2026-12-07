# Media controller residual robustness

Baseline: 20715455e24eadac8bae9c5d862690e90724f622
Status: Debug and ReleaseSafe PR-candidate qualification passed at `0f31253e3c5257a256246de13764d14e7fee4847` (2026-12-07). Full live-system media-key testing deferred.

## Scope

Native MPRIS backend and hardware playback keys only. Volume popup is a separate PR. Physical media-key testing is deferred until a primary compositor session. No master merge without approval.

## Stage 1 — Failure-path audit

Inspect client, registry, lifecycle, D-Bus connection/calls/I/O, authentication driver and opener. Classify capacity, transient, permanent protocol and lifecycle failures. Verify timer semantics and callback ownership.

Initial source findings:
- Client.pump consumes snapshot demand after non-capacity submission failure; identity demand is similarly cleared.
- snapshotReply and identityReply discard transport failures and invalid replies without scheduling recovery.
- Registry entries are bounded to 128 and owner replacement removes the old entry. Tokens and revisions fence publication.
- Capacity errors already have an independent wake mechanism; do not introduce timed retries for these errors.
- Lifecycle.retry logs timerUpdate failure and returns without another recovery mechanism.
- Initial owner lookup has a single timeout retry; noninitial enumeration failure clears reconciliation demand. Audit these related discovery paths before claiming complete recovery.

## Stage 2 — Snapshot recovery

Retain per-owner, per-request-type refresh demand. Use one outstanding request per type and bounded retry state. Preserve valid observations; do not restore invalidated properties. Retry transient failures with proposed 250 ms exponential backoff capped at 8 seconds; permanent protocol errors must not cause indefinite retries. Coalesce signals and use existing capacity wakeups for saturation. Capture current revision on submission; discard demand on owner loss, replacement, disconnect or teardown. Apply to root identity as appropriate. Never retry playback commands.

## Stage 3 — Reconnect scheduling

Verify Wayland timer failure semantics. Provide a bounded independent recovery path if supported; avoid immediate retry loops and repeated source allocation. If scheduling cannot be restored, report explicit degraded state and preserve compositor operation.

## Stage 4 — Regression tests

Deterministically exercise submission failure, timeout, identity recovery, backoff cap, permanent errors, capacity saturation, fairness across players, signal coalescing, owner replacement, disconnect, teardown, reconnect timer failure and persistent scheduling failure. Verify no playback retransmission. Prefer simulated deadlines over wall-clock sleeps.

## Stage 5 — Final audit

Review authentication descriptor ownership, event-source retirement, capacity notification reentrancy, merge semantics, retry fairness and resource bounds.

## Stage 6 — Qualification

Batch Debug and ReleaseSafe runs of test-media, test-media-bus, test-media-restart, test-media-input, test-dbus, test and rediwm. Record exact qualified commit. Preserve local selection.zig formatting changes. No further local builds for documentation alone.

Retry intervals are proposed defaults pending audit. Existing baseline passed automated Debug and ReleaseSafe qualification (Debug daemon restart before reconciliation); physical testing remains deferred.

## PR qualification record — 2026-12-07

- Qualified commit: `0f31253e3c5257a256246de13764d14e7fee4847` (before this documentation commit).
- Debug: `test-media`, `test-media-bus`, `test-media-restart`, `test-media-input`, `test-dbus`, full `test` (105/105 steps), and `zig build rediwm` all passed; no test failures.
- ReleaseSafe: same dedicated suites, full `test` (105/105 steps), and production compositor build passed; `test-media` reported 42/42 passed.
- Full suite included Files 995 passed/6 skipped, compositor 721 passed/2 skipped, UI 319, config 156, and editor 81. Skips were optional benchmarks and missing locales. Invalid-input warnings and expected D-Bus failure-injection logs were not test failures.
- Local-only diff: `src/media/selection.zig` enum layout changed from one line to multiple lines; formatting-only, not part of candidate commit. Preserve it unless the owner chooses to discard.
- Master check: branch 203 ahead/1 behind at qualification. The sole master-only change affected Files, session integration, and Start menu; GitHub comparison found no overlapping changed paths. No master reconciliation or merge is required for this PR candidate.
- Physical playback-key testing on the installed primary compositor remains deferred by owner direction; nested session is unsuitable.
- Residual audit issues remain open: stale/new identity refresh coordination, retry backoff reset after unvalidated replies, actual timerfd delivery/read-error qualification, fallback event-source retirement tests, and capacity/owner fairness under persistent transient failures. Automated suite success does not establish these are resolved; record as follow-up work, not closed defects.
- Scope: native media backend, asynchronous D-Bus lifecycle, and hardware playback keys. Volume popup is a separate workstream. No merge to master authorized.
