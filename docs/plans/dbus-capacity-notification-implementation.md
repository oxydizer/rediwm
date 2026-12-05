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

- [x] 2.1 Submission accounting (Debug qualified through `a2996d55`; pre-PR ReleaseSafe pending): connection_calls.zig and connection_io.zig. Distinguish retryable queue exhaustion from impossible message size, expose required bytes, preserve rollback and correct timer accounting.
- [x] 2.2 Observer foundation (Debug qualified through `1bd1aaba`): connection.zig. Registration, arming, readiness, cancellation and constant-size observer state.
- [x] 2.3 Event-loop integration (Debug qualified through `1bd1aaba`): connection_io.zig. Pending-slot release and socket write progress trigger one-shot delivery, including explicit flush without synchronous callbacks.
- [x] 2.4 Lifecycle hardening (initial Debug qualified; remaining edge cases under review): connection.zig and connection_tests.zig. Reentrancy, cancellation, callback-triggered closure, allocation failure and destruction ordering.
- [x] 2.5 Batched Debug qualification (pre-PR ReleaseSafe and remaining failure injection deferred): transport and private-bus tests, public contract documentation, existing consumer compatibility.

Each implementation checkpoint gets a focused commit with accompanying regression tests. Local test runs are batched after the implementation checkpoints. No checkpoint is qualified merely by committing code.

## Resource budget

One observer and at most one scheduled notification source per connection, O(1) additional state, zero retained encoded messages, zero additional threads, zero periodic timers. Existing 256 pending-call and 8 MiB outbound queue limits remain unchanged. Non-opted-in consumers incur no additional event-source allocations.

## Qualification

Execute the design and audit regression matrices, including exact byte thresholds, rollback, closure, rearming, idle allocation failure, no-progress writes and callback-free flush.

```bash
zig build test-dbus
zig build test-media
zig build test-media-bus
git diff --check
```

ReleaseSafe tests are deferred until the pre-PR qualification. Known baseline ReleaseSafe failure [#189](https://github.com/oxydizer/rediwm/issues/189) is a documented exception, not grounds to disable tests or ignore new failures. Collect all results even if the known test fails.

## Scope

No media dispatcher changes, metadata or command expansion, unrelated consumer migrations, reconnection or authentication redesign, or master merge. Preserve local selection changes and existing formatting policy.

## Next action

Pinned dependency verification completed against ifreund/zig-wayland v0.7.0, `src/wayland_server_core.zig`: `EventLoop.addIdle(T, callback, data)` returns `error.OutOfMemory` on failed source allocation and an `*EventSource` on success. `EventSource.remove()` wraps `wl_event_source_remove`. The libwayland server event-loop source documents and implements one-shot idle callbacks, automatic source destruction after callback return, and undefined behavior for removing an idle source from or after its callback. Thus, clear the stored handle on entry and never remove the currently executing idle source. Cancellation is valid only before callback entry. This finding applies to 2.2–2.4.

Checkpoint 2.1 source and regression changes were committed on the GitHub feature branch (commits `e2f805d1`, `9646680e`, `0c2b76ac`, `451a2f62`). They have since been compiled and Debug-qualified in the user's worktree. Opt-in `callWithCapacity` reports encoded bytes on retryable `QueueFull`; `MessageTooLarge` is permanent and `TooManyPendingCalls` remains distinct. On failed send, pending state is removed and timer state recalculated without replacing the original submission error. The following phase is observer foundation and event-loop integration. Local uncommitted files were not accessed.


## 2026-12-05 qualification evidence

The user pulled `a9de8f68` and ran all six tests successfully:
- `test-dbus`: 37/37 tests in Debug and ReleaseSafe.
- `test-media`: 20/20 tests in Debug and ReleaseSafe (expected nonfatal disconnected/not-registered fixture warnings).
- `test-media-bus`: both private-bus integration scenarios passed in Debug and ReleaseSafe.
- `git diff --check` passed. Local `src/media/selection.zig` remained modified and untouched.

Follow-up code review identified that timer rollback failure after a rejected send could previously invoke unrelated callbacks by closing the connection. This was corrected in subsequent branch commits: retain existing timer and pending ownership, preserve the original send error, and never synchronously close during rollback. A targeted regression now checks rejection does not invoke or remove unrelated pending work. **The user pulled through `a2996d55` and reran `zig build test-dbus --summary all`: 37/37 tests passed. `git diff --check` also passed.**


## Observer foundation source checkpoint

Committed opt-in connection-local observer state (`7313dec5`), readiness checks with combined AND semantics, cancellable one-shot Wayland idle notifications, and regression cases for thresholds, cancellation, duplicate registration, callback depth and disarming (`80fe14d3`, `4441f542`). These commits have now passed the user's Debug D-Bus qualification. Source re-arms only upon new consumer demand; transport progress events will be wired in 2.3. The capacity observer does not reserve queue space or invoke callbacks from flush. Preserve local modified media selection files.


## 2.3 event-loop integration source checkpoint

Connection reply dispatch, pending timeouts and successful socket writes now request capacity scheduling only when an observer is armed, with coalesced one-shot idle delivery. `flush` continues to invoke no callbacks synchronously; write progress merely schedules an idle notification. Regressions cover a previously full pending table, asynchronous reply delivery, and outbound queue recovery after flush. Commits `39f4c820` and `69cddcff` have passed the user's Debug D-Bus qualification. 2.4 must examine callback closure, idle rearm loops, schedule failures, and destructor ordering before batched Debug qualification.


## 2.4 lifecycle hardening source checkpoint

Idle notification rearming from inside the callback is intentionally deferred to a subsequent external transport-progress event or explicit `checkCapacityInterest()`, avoiding libwayland's same-dispatch idle drain loop. `capacityReady()` protects queue arithmetic against inconsistent oversized state. Added deterministic regressions for rearm, callback-triggered unregistration/close, cancellation before pending completions, and callback-free `flush`. Public opt-in lifecycle documented in `src/dbus/README.md`. Relevant commits: `74f971f1`, `738bace5`, `a4aed32c`, `cb927f00`, `70d6c03a`, `8617fab1`. **The user completed initial Debug qualification through `1bd1aaba`: 44/44 D-Bus tests passed.** ReleaseSafe is reserved for the pre-PR qualification per user preference.


## 2026-12-06 Debug qualification update

User pulled branch through `1bd1aaba`. `zig build test-dbus --summary all` succeeded: 44/44 unit and integration tests passed (30 transport tests, 14 supporting tests); `git diff --check` succeeded. No new runtime failures. Previous first run through `f2703ba9` failed at compile time because local variables named `interest` shadowed the existing `Connection.interest` declaration, fixed in commit `1bd1aaba`. Media unit and private-bus targets have **not** been rerun after that fix: their prior attempt encountered the same compile-time shadowing error, so 2.5 cross-consumer qualification remains open. The user's uncommitted `src/media/selection.zig` has not been modified by this branch work. ReleaseSafe deferred to pre-PR.


## Post-qualification review checkpoint

Review after the user's 44/44 Debug transport pass uncovered a failure propagation mismatch: `Connection.write()` treated an `addIdle` scheduling allocation failure like a socket I/O failure; the `onFd` caller would then close a healthy D-Bus connection. Commit `ea093fdc` makes idle scheduling failure callback-free and nonfatal for successful socket progress, logging it and retaining armed demand for explicit retry or later progress. Added a non-opted/registered-but-unarmed write regression (`951797ad`) so the ordinary socket path remains unaffected. **These follow-up commits remain unqualified by local Debug tests.**


## 2026-12-06 cross-consumer Debug qualification

User pulled through `d66ff8e5` and ran `zig build test-dbus --summary all`: **45/45 passed** (31 D-Bus transport/module tests and 14 supporting tests). `zig build test-media --summary all`: **20/20 passed**. `zig build test-media-bus --summary all`: private-bus registry capacity/excluded-player recovery and discovery/owner epochs/snapshot/signals/invalidation/coalescing both passed. `git diff --check`: passed. `git status --short` showed only the pre-existing uncommitted `src/media/selection.zig`. D-Bus systemd activation refusal and MPRIS disconnected/not-registered warning diagnostics were nonfatal fixture outputs.

This qualifies current Debug transport and existing media consumer compatibility at `d66ff8e5`, but **does not** qualify the future media dispatcher or complete pre-PR ReleaseSafe/fault-injection tests. Continue media discovery/lifecycle implementation on the feature branch, preserving the user's local edit. ReleaseSafe remains deferred by request.
