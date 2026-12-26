# Causal scheduling experiment (shadow only)

The cumulative #769 test had three classified one-refresh-late frames in
adaptive-aware mode. Each writer signaled within 1 ms of the nominal deadline;
actual ioctl return margins were 1.136, 1.389 and 1.399 ms. The adaptive
2 ms slack is training slack, not a guaranteed actual submission margin.
A late publication or late event-loop dispatch can still reduce the lead.

This opt-in run adds observation without changing the existing scheduling
policy. Both shadow trainers use the existing 120-healthy-sample tightening,
2 ms readiness slack and risk backoff. They see their own class of completed
frames only: position-only, or conservative writer (rendered, demoted, legacy).
A candidate from the read-only unculled snapshot and cursor match is sampled
after the existing timer has been armed, not used to change it. The real
position-only ioctl can still reject and lead to a writer fallback, so a
candidate is not a guarantee. The per-completion candidate/writer count
includes any intervening scene changes. The probe has some CPU cost; the
unmodified adaptive-aware baseline measures that instrumentation effect.

The bounded records retain the arm decision and timestamp, programmed due,
timer fire, deferred publication, prior arm/fire if rearmed, dispatch,
requested margin, actual submit begin/queue/ioctl return, scene publication,
nominal deadline, fence signal and kernel presentation. Distinguish missing
scheduling window, late dirty arrival, risk-forced immediate, timer and
already-elapsed deadlines. A zero timestamp denotes no recorded event.
The reported timer-late metric compares actual fire with the existing
scheduler's recorded due, not a new timer or a photon measurement.

The class-specific shadow summaries include complete classified/matched/late/
early counts, unknowns, validated near-fence evidence, actual writer readiness
and minimum observed ioctl margin. All class/reason totals and retained
outliers must reconcile with the original physical KMS counters. Shadows do
not alter the operative reserve, target classification, timer, dirty state,
framebuffer ownership or actual atomic commit. Do not infer an isolated
performance gain from these diagnostic runs.

Run the exact build and matched 2124-request sweep:

```sh
python3 tests/native_scene/hardware_overlay_schedule_compare.py --head "$(git rev-parse HEAD)" --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1 --causal-comparison
```

It runs immediate with diagnostics, integrated adaptive-aware without
diagnostics, then integrated adaptive-aware with diagnostics. Each session
uses the existing physical presentation/accounting gates and exact rendered
writer fences. No privileged tracing or manual movement is needed. Use the
evidence to decide whether a separate writer reserve can safely be activated.
Do not widen a reserve to conceal missed refreshes, rewrite nominal targets,
or deliberately defer work to a later vblank. The idle battery-origin
diagnostic is a separate concern and not part of this change.
