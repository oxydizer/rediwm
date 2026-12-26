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

## Repaint producer diagnostic (optional, retain for future investigations)

The physical #779 receipt matched immediate and adaptive-aware workloads.
Each had one classified late target. The retained adaptive-aware legacy
outlier had guard mask 16 (no measured move), no recorded dirty transaction
or protocol frame request, no blocked prior queue, a repaint 1.563 ms before
its nominal deadline, and a fence signal 0.594 ms before that deadline.
Changing the adaptive reserve cannot create an earlier event. Identify the
producer before proposing a fix.

Opt in with `--origin-comparison` instead of `--availability-comparison`.
This runs the same two 36-second, 2,124-request integrated sweeps, with the
additional `REDIWM_NATIVE_ORIGIN_PROBE=1` environment toggle in the private
hardware harness. The toggle requires availability, causal and fence
instrumentation; it is off by default. The harness clears inherited
diagnostic environment variables before setting its selected options.
Normal runs do not collect or print producer receipts. No new timer,
wait, frame request, scheduling rule, or target sequence is introduced.

```sh
python3 tests/native_scene/hardware_overlay_schedule_compare.py --head "$(git rev-parse HEAD)" --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1 --origin-comparison | tee "$HOME/clint-origin.log"
```

```sh
grep -E '^(=== Overlay drag scheduling:|clint-(origin-|guard-|causal-outlier|kms-outlier )|repaint-origin-|guard-availability|drag-schedule-result)' "$HOME/clint-origin.log"
```

The callsite dictionary in `src/native_repaint_origin.zig` describes direct
repaint requests, with separate names for actual shell deadline, worker
and idle dispatches. Other sites distinguish client transactions, input
and drag, focus/window changes, Xwayland, lock, capture and output/session
changes. Shell steps report which views changed and actual panel subcauses
(clock text/date changed, a window revision, recording, workspace or
capture change, or an individual menu/animation tick reported dirty).
The `panel_preexisting` bit says the panel was already dirty on entry;
it does not guess which prior event dirtied it. A timer or worker wake
alone is not a repaint, and a changed animation tick is attributed only
when it reports actual damage. Multiple causes can appear together.

A producer is recorded at the real repaint entry after the normal failed
or unavailable publish guard. Before layout can reenter repaint, the
pending callsite/detail is consumed. Every applied repaint contributes
one call to the bounded batch. Publications transfer their mask, first
and latest callsites and exact call count into the next dirty submission,
preserving coalescing. A separately pending unpublished batch is never
attributed to a submitted flip. Unknown means a repaint had no marked
callsite; none means no recorded repaint was part of that publication.

At exit only, `clint-origin-coverage` reports exact completion coverage,
total included repaint calls, absence, mixed-source frames and conflicting
receipts. `clint-origin-count` and `clint-origin-detail` report how many
completed flips included each source, not how many individual times it
ran. Their `no_move_only` counts restrict coverage to the exact guard
mask 16, even if a later physical run has no outliers.

`clint-origin-outlier` records every retained KMS outlier's actual sequence,
published source mask and first/latest names, detail bitmask, and the
separate unpublished batch. The harness prints readable
`repaint-origin-outlier` lines. If the mask has multiple bits, no unique
cause is asserted. A source label is not an end-to-end input timestamp.
The bounded outlier store is unchanged; overflow or missing/conflicting
correlation fails qualification. A `repaint-origin-PASS` establishes
receipt integrity, not zero missed deadlines or a speedup. The existing
guard, target, fence and causal checks still apply.

Do not activate the probe for default production sessions. Keep the
dictionary stable for parsing archived receipts. If a future source
requires an additional bit, extend both the fixed-width mask and parser
dictionary together. The diagnostic does not change Settings behavior.
