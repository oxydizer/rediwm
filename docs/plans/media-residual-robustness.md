# Media controller residual robustness

Baseline: 20715455e24eadac8bae9c5d862690e90724f622
Status: Stage 1 audit started; implementation not qualified.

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
