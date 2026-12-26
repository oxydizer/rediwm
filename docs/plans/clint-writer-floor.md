# Conservative class-aware adaptive reserve

Physical #772 found 1,975 classified writerless position flips, all matched,
with a maximum measured ready cost of 79 microseconds. The position shadow
trained down to 3 ms. The writer class was 184 matched and one late, with
ready p95 upper 3 ms, maximum 4.537 ms, and final shadow reserve 9.833 ms.
The single late frame's actual class was legacy, so a position-only
optimization alone would not fix it. The predictor had 65 actual writer
completions among 1,354 candidate positions; even a perfect snapshot cannot
guarantee the real DRM ioctl accepts its position-only update.

The new opt-in policy conservatively treats **every upcoming submission as
ambiguous**. Position and writer training still see their actual class only.
Select the maximum of the existing operational reserve and the independently
learned writer reserve; use at least half a refresh if the writer evidence is
cold or uncertain. Preserve any higher risk-raised writer margin. This never
selects a smaller margin than the old policy for the same observations; a
larger margin means an earlier wake, or immediate submit if the safe window
already passed. The existing immediate global risk/uncertainty decisions,
fixed target classification, and timer non-extension rule remain unchanged.
No prediction grants a narrower active position margin.

The experiment does not enforce a later target, skip a refresh or change
frame ownership. A late client publication can still have insufficient slack;
the existing causal outlier receipt records actual timing. The policy's
success goal is zero *classified* late or early targets on the matched run,
with all unclassified counts reported separately. A failed zero-late goal
is retained as a failure, not converted into success by classification or
re-targeting. The evidence must show at least one actual independently
learned writer-margin increase, not merely opt-in flag activation.

Run the exact build and matched 2,124-request sweep:

```sh
python3 tests/native_scene/hardware_overlay_schedule_compare.py --head "$(git rev-parse HEAD)" --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1 --writer-floor-comparison
```

This runs immediate, integrated adaptive-aware, and integrated adaptive-aware
with the writer floor, all with causal diagnostics enabled. The two adaptive
modes enable the exact same repair profile and 2 ms readiness slack.
Each run has the existing complete causal, target, writer, and presentation
gates. The writer-floor mode also requires zero classified early/late targets
and actual independent writer reserve contribution. No sudo and no manual
movement. Report p95 and p99 alongside misses: reducing them at the cost of
consistent extra latency is not a free win. This is not a general hardware
or display-to-photon claim.
