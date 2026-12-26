# Guard and event availability diagnostics

The #777 physical matrix passed eight of nine lanes. All three retained
classified late targets from the schedule lane submitted immediately,
two in adaptive-aware (rendered inactive and demotion late arrival) and
one in writer-floor (legacy inactive). The writer floor raised every
eligible decision and increased p95 from 21 to 24.5 ms; a wider reserve
cannot help content that is not ready until the deadline is too close.
Do not change the existing policy or force a later refresh to improve its
statistics.

This opt-in diagnostic adds one exact evaluated late-eligibility decision
and a bitmask of all failing predicates to each completed flip. Bit order:

0 timer, 1 started, 2 session, 3 single head, 4 missing move,
5 future move, 6 stale move (>100 ms), 7 capture suspended, 8 locked,
9 disabled, 10 software, 11 HDR, 12 transform, 13 bypass, 14 CPU capture.

The recorded guard time is the same timestamp used for the actual decision.
An immediate run has no late timer and may have multiple failed predicates.
The new probe explicitly checks independently recorded mask vs actual
eligibility; a mismatch is a qualification failure, not a guess.

Track availability for the next dirty submission: first/latest dirty,
first/latest publication, first/latest repaint request after applied scene
changes, first/latest transaction ready to apply after pacing/acquire checks
(only dirty transactions in batched render mode), first/latest protocol frame
request, last measured move request/receipt even when inactive, pending
previous flip queue, previous callback arrival, slot release, callback
completion, and previous kernel vblank. These timestamps are monotonic.
Zero means no such recorded event; they are not hardware input timestamps
nor an assertion that every coalesced event caused the final presentation.
An outstanding unpublished repaint is recorded separately. No raw client
payload or object identity is logged.

At exit, per-guard counts and completion coverage are bounded. An outlier
receipt shares its actual sequence with the existing causal/KMS outlier
and must cover every retained outlier. Overflow, conflicting guard evidence,
missing sequence correlation, or impossible chronology fails qualification.
The existing target/fence accounting remains intact; unclassified targets
are not counted as matched or discarded. There is no new zero-late gate
because this is a diagnostic comparison; a late count remains explicit.

## Run

Build the exact pinned revision and private hardware prefix. Then, from the
normal user's spare VT:

```sh
python3 tests/native_scene/hardware_overlay_schedule_compare.py --head "$(git rev-parse HEAD)" --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1 --availability-comparison
```

Two identical integrated-repair 2,124-request sweeps (immediate and
adaptive-aware). Both include causal and availability instrumentation.
No writer-floor or other policy change, no sudo or manual movement.
All other #777 qualification modes preserve their original behavior; the
new event hooks are inactive unless the explicit availability probe flag
is enabled.

The next engineering decision should use the observed earliest availability,
guard cause, and previous flip retirement, not a larger arbitrary reserve.
