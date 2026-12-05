# Media discovery and transport lifecycle audit

Date: 2026-12-05. Audited baseline: `39f0bc5a`, branch `feat/media-controller`.
Companion: [Live MPRIS integration](live-mpris-integration.md).

## Status and scope

Static source audit, not runtime qualification. The reconciled baseline passed focused media and private-bus tests in Debug and ReleaseSafe. No new tests were executed during this audit. Cross-consumer compatibility was reviewed at the interface and representative consumer level, not exhaustively. Findings below distinguish demonstrated source behavior from potential starvation and proposed remedies.

The transport has a 256 pending-call limit and an 8 MiB outbound queue; media has 128 registry entries, owner request slots, snapshot request slots and deferred snapshot tokens each. Preserve bounded storage, event-driven operation, unique-owner epochs and revision-based stale reply rejection.

## Findings

| ID | Source and finding | Disposition |
| --- | --- | --- |
| A1 | connection_io.zig: replies and timeouts release pending slots without general capacity notification. Deferred work can potentially stall when no media completion drives it. | Implement |
| A2 | client.zig: existing saturation test releases a media snapshot request, whose completion already drains deferred work. It does not establish recovery from unrelated completions on the same connection. | Regression |
| A3 | connection_io.zig: QueueFull is independent of TooManyPendingCalls; socket write progress releases byte capacity. | Implement |
| A4 | client.zig: initial enumeration, owner lookup, reconciliation and snapshots handle submission failures inconsistently. | Classify and recover |
| A5 | connection_io.zig: Hello removes pending entry before parsing. wire.zig validates the entire declared body before dispatch, so malformed string parsing is not a demonstrated wire-level completion defect. Defensive handling and full unique-name validation remain desirable. | Harden |
| A6 | connection.zig / connection_io.zig: remove before completion, idempotent close, disconnect completion and callback depth tracking. | Preserve |
| A7 | client.zig: first-vacant insertion and forward drain do not guarantee fairness for older deferred snapshots. | Implement |
| A8 | client.zig: draining snapshots before reconciliation can deny discovery access to newly available capacity under sustained demand. | Implement |
| A9 | registry.zig: owner validation is primarily length and colon prefix; malformed names can enter registry before wire encoder rejects them. | Harden |
| A10 | client.zig and representative other consumers: media owns its connection. Other services' separate connections cannot directly exhaust its pending table. Future media operations may contend on the same connection. | Preserve isolation |
| A11 | client.zig: snapshotReply immediately resubmits refresh/revision-mismatch work ahead of deferred work. | Fix |
| A12 | dbus/README.md: callbacks may enqueue or close, but may not destroy or recursively dispatch; flush is callback-free. | Preserve |
| A13 | client.zig: stopped flag precedes connection destruction; request storage remains alive during completion. No demonstrated teardown UAF. | Preserve |
| A14 | client.zig / protocol.zig / registry.zig: even untracked or unchanged property signals advance revision, potentially invalidating snapshots unnecessarily. | Fix with freshness safeguards |
| A15 | client.zig: unsuccessful owner replies may lose discovery demand; timeout is not proof of disappearance. | Bounded recovery |
| A16 | connection_calls.zig / client.zig: submission rollback exists, but allocation failure demand handling is inconsistent. No reliable allocator-capacity event exists. | Harden |
| A17 | dbus/README.md: startup connection and EXTERNAL authentication use synchronous poll with a two-second deadline per address alternative. Subsequent traffic is asynchronous. | Separate checkpoint |
| A18 | client.zig: disconnect clears registry and marks failed; automatic reconnect is absent. | Separate checkpoint |

Totals: 12 implementation/hardening findings, four preservation findings, two separate checkpoints.

## Proposed design constraints (not yet implemented)

- Optional connection-local capacity notification for pending-slot release and outbound write progress. Deliver only at safe event-loop boundaries, after normal completion callbacks, without changing callback-free flush semantics. Coalesce notifications and suppress them after close. No recursive dispatch or destruction from callbacks.
- Bounded media dispatcher with rotating snapshot drain cursor and explicit fair scheduling between discovery and snapshots. Route refreshes through the same policy; future commands must not be starved. Do not retry merely because a prior attempt failed; require progress or another legitimate trigger. Distinguish local pool limits, transport limits, permanent errors, timeouts and allocation failures.
- Preserve ownership tokens, stale reply rejection, and invalidated request slots until completion. Validate unique names before registry admission. Do not retain borrowed message slices.
- Avoid unnecessary revision invalidation, but do not suppress a tracked-property observation solely because it equals cached state if an in-flight snapshot could overwrite that observation. Preserve invalidation semantics and prove freshness in regression tests.
- Bound timeout recovery; distinguish confirmed NameHasNoOwner from transient errors. Allocation failure must not cause an immediate retry loop; preserve safe state and report failure.
- Teardown: mark stopped, disable capacity notification, unregister signals, close and complete outstanding requests, free connection, then free client. No new threads, polling, unbounded queues or external dependencies.

## Implementation order

1. Transport capacity notification and callback contract.
2. Bounded fair media dispatcher.
3. Owner discovery and submission failure recovery.
4. Snapshot coalescing and revision correctness.
5. Protocol and allocation-failure hardening.
6. Batched regression qualification.

Asynchronous startup and session-bus reconnection remain explicit follow-up checkpoints, not part of this implementation. No metadata, artwork, playback commands or UI expansion until discovery/lifecycle qualification passes.

## Regression matrix

All entries are planned, not passed.

| Area | Acceptance |
| --- | --- |
| Transport | Successful reply releases capacity |
| Transport | Error reply releases capacity |
| Transport | Timeout releases capacity |
| Transport | Partial socket write restores outbound capacity |
| Transport | Failed submission rolls back reservation |
| Transport | No capacity notification after close |
| Transport | Callback-triggered close is safe |
| Transport | Flush remains callback-free |
| Scheduling | Recovery without existing media completion |
| Scheduling | Fairness under sustained snapshot demand |
| Scheduling | Reconciliation progresses under contention |
| Scheduling | Repeated invalidations coalesce |
| Scheduling | Bounded owner timeout recovery |
| Scheduling | No stale owner resurrection |
| Scheduling | No duplicate outstanding snapshot per token |
| Integrity | Malformed owner rejected |
| Integrity | Allocation failure cleanup |
| Lifecycle | Disconnect with deferred work |
| Lifecycle | Destruction with pending work |
| Lifecycle | No periodic idle wakeups |
| Qualification | Focused Debug and ReleaseSafe tests |

Run test-media, test-media-bus and test-dbus in both optimization modes; distinguish the known baseline ReleaseSafe signal-handler registration failure ([#189](https://github.com/oxydizer/rediwm/issues/189)) from new regressions. Do not disable tests. Preserve local selection changes and defer formatting per the integration plan.

## Source references

All paths below refer to the audited baseline.
- [Transport contract](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/dbus/README.md)
- [Connection](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/dbus/connection.zig)
- [I/O](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/dbus/connection_io.zig)
- [Calls](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/dbus/connection_calls.zig)
- [Wire codec](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/dbus/wire.zig)
- [Media client](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/media/client.zig)
- [Registry](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/media/registry.zig)
- [Protocol](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/media/protocol.zig)
- [Private-bus tests](https://github.com/oxydizer/rediwm/blob/39f0bc5a/src/media_bus_test.zig)
