# D-Bus capacity notification design

Date: 2026-12-05
Status: proposed; two API/lifecycle decisions remain open before implementation.
Branch: feat/media-controller
Audited baseline: 39f0bc5a

Companions: [Discovery and lifecycle audit](media-discovery-lifecycle-audit.md) (081e08c6), [Live MPRIS integration](live-mpris-integration.md).

## Objective

Provide demand-driven, connection-local notification when transport backpressure clears. The transport reports capacity; consumers own deferred work and scheduling policy. No general-purpose scheduler, polling, additional threads, unbounded queues or external dependencies.

## Proposed interface

Conceptual Zig types (not a finalized API):

```zig
pub const CapacityInterest = union(enum) {
    pending_slot,
    outbound_bytes: usize,
};

pub const CapacityObserver = struct {
    owner: ?*anyopaque,
    callback: *const fn (?*anyopaque, *Connection) void,
};
```

One optional observer per connection. Consumer registers, arms interest and cancels it. Transport retains no deferred requests, message bodies or media-specific state.

## Notification semantics

On recoverable submission backpressure, the consumer retains demand and arms interest. When the relevant capacity becomes available, disarm before notifying. The consumer may retry and rearm if blocked again. No recurring notifications while idle.

| Event | Behavior |
| --- | --- |
| Successful reply | Check pending capacity |
| Error reply | Check pending capacity |
| Request timeout | Check pending capacity |
| Successful socket write | Check outbound capacity |
| EAGAIN or EINTR | No progress notification |
| Connection closure | Cancel notification |
| Failed submission | Roll back reservation |
| Explicit flush | Preserve callback-free behavior |

Deliver notifications at safe event-loop boundaries after ordinary completion callbacks return, preferably at the end of onFd or onTimer. A coalesced, cancellable idle event is a candidate for capacity restored by explicit flush, so flush itself never invokes consumer callbacks. Recheck readiness before delivery; a notification is not a reservation or guarantee that a later submission succeeds.

## Outbound byte capacity

The existing queue limit is 8 MiB; the pending-call limit is 256. A pending slot and outbound bytes are independent resources. Do not wake a consumer merely because some bytes were written: the available bytes must meet the blocked message's encoded size. The transport knows that size in send(). Expose the requirement without retaining the encoded message or adding another allocation. A message larger than the entire queue limit is a permanent submission failure, not retryable QueueFull.

## Lifecycle invariants

- At most one observer per connection and one notification per arming.
- O(1) additional transport state; no periodic idle wakeups.
- Disarm before invoking callback; no recursive notification.
- Callback participates in existing callback_depth protection. Callbacks may enqueue or close, but may not destroy the connection or recursively dispatch.
- Cancel notification demand and any scheduled idle source before close completes pending calls; suppress delivery after close.
- Observer owner remains valid until cancellation. Media teardown marks stopped, cancels observer, unregisters signals, destroys connection, then frees client.
- Existing consumers remain unchanged unless explicitly opting in.
- Preserve exactly-once completion of accepted requests and callback-free flush.

## Adjacent finding: timer rollback

In connection_calls.zig, callInternal reserves a pending entry, arms the timer, and sends the message:

```zig
errdefer _ = self.pending.pop();
try self.armTimer();
try self.send(...);
```

If send fails after timer arming, the reservation is rolled back but the timer is not recalculated. This may cause an unnecessary wakeup, not a demonstrated pending-request leak. Include timer rollback correctness in the implementation; preserve the original submission failure and avoid callbacks during rollback.

## Implementation boundaries

| File | Responsibility |
| --- | --- |
| src/dbus/connection.zig | Observer state, registration, cancellation and ownership |
| src/dbus/connection_io.zig | Capacity detection and safe delivery |
| src/dbus/connection_calls.zig | Submission classification and timer rollback |
| src/dbus/connection_tests.zig | Deterministic transport regressions |
| src/dbus/README.md | Public lifecycle contract |

No media client modifications in this first phase. Subsequent media dispatcher design remains separate.

## Open decisions before coding

1. Exact API for communicating the encoded byte requirement on QueueFull, including how to represent simultaneous resource constraints and reject impossible requests.
2. Idle-event lifecycle for explicit flush and already-ready interests: source ownership, allocation failure, coalescing, cancellation, readiness recheck and callback ordering. Ensure no stranded demand or self-sustaining idle loop.

The interface above is illustrative, not a frozen ABI. Resolve these decisions before production edits.

## Qualification

Cover successful/error replies, timeouts, partial writes below and above the required threshold, no-progress writes, impossible message size, failed submission and timer rollback, callback-triggered closure, cancellation before delivery, rearming, callback-free flush, no notifications after close, and unchanged behavior for non-opt-in consumers. Run focused transport and media tests in Debug and ReleaseSafe in the agreed batched qualification; account for known baseline issue #189 without disabling tests.

No production implementation or new runtime qualification has occurred at this design checkpoint.
