# D-Bus capacity notification implementation plan

Date: 2026-12-05. Branch: feat/media-controller.
Companions: [Design](dbus-capacity-notification-design.md) (5c62246c), [Audit](media-discovery-lifecycle-audit.md) (081e08c6).

## Design refinements

Use a combined capacity interest rather than the illustrative union in the design:

```zig
pub const CapacityInterest = struct {
    pending_slot: bool = false,
    outbound_bytes: usize = 0,
};
```

All requested conditions must be satisfied. Use an optional caller-owned output parameter on the internal submission path to communicate the encoded byte requirement; preserve existing public call signatures and provide an opt-in submission path. Do not retain encoded messages or introduce shared last-error state. Reject messages larger than the entire queue as permanent failures.

Use one cancellable one-shot Wayland idle source per opted-in connection. Verify the actual dependency API and failure propagation before coding.

| Condition | Action |
| --- | --- |
| Armed, unavailable | Wait for transport progress |
| Armed, available | Schedule idle notification |
| Capacity restored | Schedule idle notification |
| Already scheduled | Coalesce |
| Capacity lost before delivery | Recheck and continue waiting |
| Cancelled | Remove idle source |
| Closed | Cancel all demand and source |
| Idle-source allocation failure | Report explicitly; never silently strand demand |

Clear the idle source handle and disarm satisfied interest before invoking the observer. Preserve callback depth, callback-free flush and no recursive dispatch. Rearming must not produce a self-sustaining idle loop. Notification is not a capacity reservation.

## Checkpoints

- [ ] 2.1 Submission accounting: connection_calls.zig and connection_io.zig. Distinguish retryable queue exhaustion from impossible message size, expose required bytes, preserve rollback and correct timer accounting.
- [ ] 2.2 Observer foundation: connection.zig. Registration, arming, readiness, cancellation and constant-size observer state.
- [ ] 2.3 Event-loop integration: connection_io.zig. Pending-slot release and socket write progress trigger one-shot delivery, including explicit flush without synchronous callbacks.
- [ ] 2.4 Lifecycle hardening: connection.zig and connection_tests.zig. Reentrancy, cancellation, callback-triggered closure, allocation failure and destruction ordering.
- [ ] 2.5 Batched qualification: transport and private-bus tests, public contract documentation, existing consumer compatibility.

Each implementation checkpoint gets a focused commit with accompanying regression tests. Local test runs are batched after the implementation checkpoints. No checkpoint is qualified merely by committing code.

## Resource budget

One observer and at most one scheduled notification source per connection, O(1) additional state, zero retained encoded messages, zero additional threads, zero periodic timers. Existing 256 pending-call and 8 MiB outbound queue limits remain unchanged. Non-opted-in consumers incur no additional event-source allocations.

## Qualification

Execute the design and audit regression matrices, including exact byte thresholds, rollback, closure, rearming, idle allocation failure, no-progress writes and callback-free flush.

```bash
zig build test-dbus
zig build test-dbus -Doptimize=ReleaseSafe
zig build test-media
zig build test-media -Doptimize=ReleaseSafe
zig build test-media-bus
zig build test-media-bus -Doptimize=ReleaseSafe
git diff --check
```

Known baseline ReleaseSafe failure [#189](https://github.com/oxydizer/rediwm/issues/189) is a documented exception, not grounds to disable tests or ignore new failures. Collect all results even if the known test fails.

## Scope

No media dispatcher changes, metadata or command expansion, unrelated consumer migrations, reconnection or authentication redesign, or master merge. Preserve local selection changes and existing formatting policy.

## Next action

Verify Wayland idle-source ownership, cancellation and failure semantics against the actual dependency, then begin 2.1. The combined capacity structure and unified idle-delivery approach are proposed refinements; exact implementation remains subject to that verification. No production changes or new runtime tests at this documentation checkpoint.
