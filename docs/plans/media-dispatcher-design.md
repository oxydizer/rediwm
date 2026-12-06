# Bounded MPRIS dispatcher design and implementation plan

Date: 2026-12-06. Branch: `feat/media-controller`. Source baseline: `da25ea89`.
Status: dispatcher and lifecycle hardening passed batched Debug qualification at `25bd8a05`.

Companions: [Discovery and lifecycle audit](media-discovery-lifecycle-audit.md), [Transport implementation and qualification](dbus-capacity-notification-implementation.md), [Transport contract](../../src/dbus/README.md).

## Scheduling and demand

Use one dispatcher in the media client for initial ListNames, reconciliation, GetNameOwner and GetAll. Keep Hello and the two AddMatch calls as bootstrap. Enable enumeration only after both match acknowledgements. Keep processing subscribed owner signals during bootstrap, and preserve their snapshot demand until dispatch is enabled.

Callbacks record demand and release completed slots before invoking the dispatcher. A running guard prevents nested pumping. Publish registry changes independently of request admission. Gate every dispatch on client and connection liveness.

| Work | Pending demand | Eligibility |
| --- | --- | --- |
| Initial enumeration | One bit | Both matches acknowledged, no list in flight |
| Reconciliation | One coalesced bit and scan continuation | Registry has room, no list or prior owner batch outstanding |
| Owner lookup | Copied name in one of 128 owner slots | Slot queued, name still relevant, registry has room |
| Snapshot | One dirty flag per live registry token, using the existing 128 deferred-token budget | Token still live, no request in flight for it, one of 128 snapshot slots free |

Hold queued and in-flight owner requests in the same fixed pool. A slot passed to D-Bus stays at a stable address until completion, even after invalidation. Use counts and free-slot tracking so eligibility checks do not repeatedly scan request pools. Use FIFO order for ready owner work and snapshot tokens. On owner removal, unlink its queued snapshot before inserting a replacement; an old in-flight request releases only its own slot. An invalidation during GetAll sets one follow-up flag. On completion, append the follow-up at the tail. Capture the revision and unique destination at submission.

ListNames returns borrowed data. Scan the validated reply once and copy only a bounded batch of eligible names. For a truncated reconciliation scan, retain a lexicographic name cursor and select the next bounded batch in name order on the next ListNames reply. Bus reply order may vary. Advance the cursor only after all candidates through that point have been assigned slots. A bounded heap can select the next batch in O(N log 128) time and fixed space; registry and owner membership checks are bounded by the existing 128-entry pools. Stop a scan when the registry fills. A vacancy or signal that invalidates discovery can request a fresh pass. Coalesce restart demand and finish the current bounded batch first. End at the last candidate. A timed-out lookup may retry its copied name once at the tail, after validating that its demand is still current. A second timeout or unexpected error is logged and retired. NameHasNoOwner is definitive for that lookup. Neither outcome alone restarts a full scan.

## Fairness and backpressure

Rotate between enumeration, owner lookup and snapshots. Skip locally ineligible classes and advance the rotation after each admission or retired item. Preserve the chosen candidate across transport blockage while it remains eligible. This gives an older large request first use of the capacity it needs and prevents a stream of smaller snapshots from taking every newly available slot. With one slot released at a time and all classes eligible, each class gets a turn within three admissions. New demand and snapshot refreshes join their respective tails.

Bound each pump to one attempt per eligible queued item plus fixed discovery work. Count failures that retire demand as attempts. If the budget ends with eligible work and usable capacity, schedule one continuation at the next event-loop boundary. Schedule a continuation only after measurable progress. Local pool exhaustion waits for a corresponding completion or registry vacancy. It does not arm transport interest.

Use callWithCapacity for each dispatched method. On TooManyPendingCalls, arm pending-slot interest and retain any exact byte requirement already measured for the same candidate. On QueueFull, arm both a pending slot and the exact reported byte requirement, since the failed call rolled back its pending reservation. Revalidate demand when woken. Clear obsolete interest when a candidate disappears. Treat MessageTooLarge, invalid arguments and other permanent submission errors as terminal for that item. Treat allocation failure as a distinct failure: retire and report an individual lookup or snapshot, preserve current registry state, and permit a later independent demand. An initial enumeration that cannot safely proceed fails discovery explicitly. Reconciliation failures wait for an independent discovery trigger. Disconnect stops all admission.

## Wakeup guarantee and ownership

The observer disarms before invoking media. A callback that drains until a real resource is unavailable may rearm for that resource and rely on subsequent reply, timeout or write progress. A callback that yields solely for its work budget must arrange a later turn. Rearming immediately ready interest inside a Wayland idle callback does not provide that turn.

Media registers one nonblocking eventfd with Wayland before accepting observer demand. Use it for all media capacity wakes so an idle-source allocation failure cannot strand media work. Other observers still use the idle path. The fd callback drains the coalesced wake and rechecks demand and readiness. Flush never delivers a callback synchronously. A readiness loss before delivery leaves interest armed. Cancellation clears demand and an already queued fd wake becomes a no-op unless a new ready demand has been armed. Unregistration removes the fd source and closes it. The dispatcher requests a later fd turn after 32 attempts when runnable work remains. A transport-blocked item instead arms its resource requirements.

On owner change, invalidate affected in-flight owner queries and drop obsolete queued work. On unique-owner disappearance, invalidate the unresolved in-flight batch and retain reconciliation demand as today. Validate unique names before admission using the wire grammar. Reject stale token, revision or sender before publishing a snapshot. For A14, distinguish untracked signals from observations of tracked values, including equal values and invalidations. A tracked observation must still protect against an older in-flight snapshot overwriting it.

During teardown, mark stopped, unregister capacity and remove its wake sources, unregister signals and disable the disconnect hook. Destroy the connection while request slots remain alive. Every accepted request receives exactly one completion and releases its slot even when stopping. Free the client last. On disconnect, clear deferred demand and the registry once. Preserve callback-free flush and the transport prohibition on destruction or recursive dispatch during a callback.

## Implementation and acceptance

- [x] 3.1 Review current source and record the design.
- [x] 3.2 Centralize admission and error handling. Enumeration, queued owner lookups and snapshots share one pump as of `92e61b65`. Existing owner epoch tests remain in place, and the transport saturation test also checks that a blocked owner lookup retains its copied name. Source reviewed, Debug qualification pending.
- [x] 3.3 Integrate opt-in capacity delivery. Source commits \`48b760d5\`, \`9906734b\` and \`847e1265\` cover transport integration, an unrelated timeout, and write progress with readiness loss and cancellation. Media bypasses idle allocation entirely after setup. Wake regressions passed in Debug. Wake-source attachment fault-injection source is committed. That regression passed in Debug at `a3250e87`.
- [x] 3.4 Implement fair ordering, next-turn continuation, coalescing and bounded enumeration continuation. Source commits `f5c4a535` and `a9c68d23` add rotating admission, a stable blocked candidate, a FIFO for snapshots, and lexicographic batching. Test single-slot releases, continuous snapshot invalidation, differently sized messages and unavailable local pools. Verify discovery progress, no duplicate GetAll, and recovery past a truncated batch and after a registry vacancy.
- [x] 3.5 Harden lifecycle, parsing and failure paths. Reuse wire name validation for Hello and registry admission. Bound owner timeouts to one retry, preserve snapshot freshness on tracked observations, and keep a later reconciliation failure from clearing a live registry. Regression source covers malformed Hello and owner names, Hello and owner submission allocation failure, the owner retry limit, equal tracked observations during GetAll, and close with pending work and a signaled wake.
- [x] 3.6 Batch local Debug qualification with `test-dbus`, `test-media`, `test-media-bus` and `git diff --check`. Results follow.

Retain the 256 pending calls, 8 MiB outbound queue, 128 players, 128 owner requests and 128 snapshot requests. Preserve one observer per connection, one queued idle at most, and a single opt-in fd wake source. No periodic wakeups, additional threads or external dependencies. Defer ReleaseSafe to PR preparation. Asynchronous startup, reconnect, metadata expansion, artwork, commands and UI work remain later checkpoints.

### Checkpoint 3.2 scope

The pump runs from bootstrap acknowledgement, media reply and relevant signal handlers. It retains demand on either transport capacity error. An owner slot holds a copied name before submission and stays allocated until the callback after submission. Locally exhausted snapshot storage leaves the token queued. Checkpoint 3.3 adds external capacity wakeups. Checkpoint 3.4 replaces fixed scan order with rotating admission and preserves the blocked candidate and its byte threshold. The saturation regression checks that a newly requested refresh does not overtake the blocked owner lookup. A reverse-order ListNames fixture checks that a second batch reaches names beyond the first 128.

## Debug qualification at `25bd8a05`

- `zig build test-dbus --summary all` passed 46/46 tests and the bus integration suite.
- `zig build test-media --summary all` passed 24/24 tests. The stderr diagnostic included the timeout, disconnect, unregistered and allocation failure paths exercised by fixtures. The build and command both succeeded.
- `zig build test-media-bus --summary all` passed both private-bus scenarios. They covered registry capacity, excluded-player recovery, discovery, owner replacement, snapshots, signals, invalidation and refresh coalescing.
- `git diff --check` passed. Local status showed the pre-existing edit to `src/media/selection.zig`.

The command block passed 7/7. ReleaseSafe and full production builds remain deferred to PR preparation. 
## Transport failure regressions qualified in Debug

- `914aba31` injects failure after the eventfd opens and before it attaches to Wayland. It checks that the fd closes, observer state clears and registration can succeed on retry.
- `cafa8a6e` injects failure while restoring the timer after a rejected send. It checks that the original error survives, the unrelated pending call remains intact and neither the call nor the connection is completed or closed during rollback.

At `a3250e87`, `zig build test-dbus --summary all` passed 48/48 tests and the integration suite. Both new regressions and `git diff --check` passed. The prior media and private-bus results remain recorded against `25bd8a05`.
