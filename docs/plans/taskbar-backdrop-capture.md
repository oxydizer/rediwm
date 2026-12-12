# Coverage-preserving backdrop capture

Checkpoint: 2817a430. D3.6b accepted; D3.6c closed; D3.6d suspended.
Objective: eliminate thin-geometry aliasing without full-resolution Gaussian cost.
Keep the five-point median and existing material composition.

## BC1 — Renderer audit (partially complete)

Direct reduced-resolution scene replay loses thin geometry coverage. Capture and blur share a factor of 4 times output scale. The Gaussian shader has a fixed 49-tap kernel per pass. Full-resolution capture and blur eliminated repeated native flicker, but also changed the effective Gaussian truncation. Exact defect remains unconfirmed.

For a 1168 x 188 device-pixel region at scale 1, reduced capture is 292 x 47. Two Gaussian passes issue 1,344,952 lookups reduced versus 21,519,232 full. These are analytical counts, not measured GPU times. Full capture plus four-tap reduction adds 54,896 lookups plus capture rendering cost.

Audit remaining shader registration, texture formats, resource destruction, redirected clipping, Vulkan dispatch and failure recovery before implementation.

## BC2 — Opt-in prototype

### BC2.1 — Separate capture and blur state

Add reusable full-resolution scratch storage per encoding. Keep reduced prefix, Gaussian intermediate and cached backdrop. Separate capture and blur factors; preserve cached extent, origin, sigma, scene ordering, occlusion and damage contracts.

Inspect/change scene_pass_internal.h, scene_pass_backdrop.c, scene_pass_draw.c, scene_pass.c, scene_pass_target.c and scene_output_draw.c as needed.

### BC2.2 — Area reduction

At scale 1, average aligned 4x4 source pixels using four bilinear lookups at the centers of four 2x2 blocks, each weighted 1/4. Preserve encoding, texel-center alignment and edge replication, including partial blocks and output boundaries. Never read stale scratch pixels. No CPU readback in production, per-frame allocation after warmup or extra persistent texture per surface.

### BC2.3 — Experimental selection

Read once and log once: REDIWM_BACKDROP_CAPTURE unset = existing path; half = half-resolution capture and blur; full = full-resolution capture and blur; filtered = full capture, area reduction, existing reduced Gaussian. Initially support filtered on GLES at scale 1 only; explicitly fall back on unsupported configurations. Preserve existing Vulkan behavior. Keep contrast diagnostic selectors.

Gate: Debug build, shader regeneration/verification and renderer unit tests.

## BC3 — Deterministic visual qualification

Extend renderer backdrop tests and tests/taskbar_backdrop.py. Compare reduction against CPU area-average oracle (test only). Sweep one- and two-pixel horizontal, vertical and diagonal features across sampling phases; quantify luminance variation and coverage rather than only screenshot equality. Test uniform fields, broad brightness transitions, moving windows, output boundaries, overlapping glass, incremental versus full reconstruction, stationary stability and scratch reuse. Require measurable improvement over existing capture.

## BC4 — Native visual and performance qualification

Compare reduced, half, full and filtered modes on RX 6700 XT. At scale 1 relative capture/blur pixel counts are 1/1, 4/4, 16/16, 16/1; filtered adds reduction. Reuse D5 infrastructure. Repeat AB/BA runs; measure GPU execution, frame p50/p95/p99, missed frames, reblurs, texture memory, allocation and idle behavior. Include taskbar, continuous window movement, overlapping windows, open popups and simultaneous glass surfaces. Check prompt contrast adaptation and residual surface/foreground flicker.

Owner decision gate before production hardening. If four-tap reduction is insufficient, investigate progressive bilinear reduction and Jimenez 13-tap filtering; do not implement speculatively. Dual Kawase is a larger optical/architectural change, not the initial approach.

## BC5 — Production hardening

1. Fractional scaling and general area reduction.
2. Rotated outputs and multi-monitor configurations.
3. Vulkan parity.
4. Resource limits, allocation failures and recovery.
5. Production policy and diagnostic cleanup.

Preserve material appearance and support all current output configurations.

## BC6 — Optional independent Gaussian optimization

After filtered capture qualifies, evaluate combining adjacent Gaussian weights using bilinear interpolation: W = wi + wi+1; offset = i + wi+1/W. Potentially 25 instead of 49 lookups per pass. Precompute weights and offsets when sigma changes; verify numerical equivalence including boundary clamping. Measure rather than assume savings. Do not mix this change into initial capture experiments.

## BC7 — Final qualification

Complete suspended D3.6d and D3.6e against selected production capture. Run all unit, renderer and taskbar integration tests, shader verification and native visual tests. ReleaseSafe qualification before PR.

## Scope

No temporal history, hysteresis, sentinel sampling, semantic border detection, production CPU readback or unrelated material changes. Do not replace Gaussian unless filtered capture fails. Preserve existing damage/cache behavior and five-point median.

Execution: BC1 -> BC2 -> BC3 -> BC4 -> owner decision -> BC5. BC6 optional; BC7 required. Prototype limitations are not production exemptions.
