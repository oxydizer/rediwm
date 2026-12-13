# Coverage-preserving backdrop capture

Checkpoint: 2817a430. D3.6b accepted; D3.6c closed; D3.6d suspended.
Objective: eliminate thin-geometry aliasing without full-resolution Gaussian cost.
Keep the five-point median and existing material composition.

## BC1 — Renderer audit

Direct reduced-resolution scene replay loses thin geometry coverage. Capture and blur share a factor of 4 times output scale. The Gaussian shader has a fixed 49-tap kernel per pass. Full-resolution capture and blur eliminated repeated native flicker, but also changed the effective Gaussian truncation. Exact defect remains unconfirmed.

For a 1168 x 188 device-pixel region at scale 1, reduced capture is 292 x 47. Two Gaussian passes issue 1,344,952 lookups reduced versus 21,519,232 full. These are analytical counts, not measured GPU times. Full capture plus four-tap reduction adds 54,896 lookups plus capture rendering cost.

- **Coordinates and consumers.** `scene_output_draw.c` converts the padded effect to buffer coordinates, culls opaque entries and replays the remaining entries bottom up. A replay can draw an existing lower effect's cache, and adaptive foreground draws are disabled in replay. `scene_pass_setup` subtracts the region origin and projects into the active viewport size multiplied by the capture factor. Shape origins use the same translation, `scene_pass_scissor` rounds clip edges outward in capture pixels, and ribbons divide their mesh offsets by the capture factor. Panes and cards use the same redirect with origin zero and factor one. Linear encoding rejects any redirect. The panorama wallpaper also uses the backdrop API with its own resolution and invalidation rules.
- **Orientation.** Owned GLES targets map device y = 0 to framebuffer row zero. The fullscreen blur quad maps `(0,0)` to that same row and samples it at texture v near zero. Reduction follows this convention. Output transforms and client texture orientation were handled before or during replay, so the capture texture requires no extra flip.
- **Valid pixels and filtering.** The valid device rectangle is the intersection of the capture region and the pass buffer. Scratch capacities grow independently by axis for each encoding. Viewports always use active dimensions, and GLES clears the entire allocation because `glClear` ignores the viewport. Bilinear sampling uses normalized coordinates divided by allocation size, with texture wrap set to clamp to allocation edges. The existing Gaussian additionally supplies explicit valid-edge clamp limits. These limits can be fractional in reduced coordinates. The area pass must clamp each pair's center to the first and last valid full-resolution texel centers before normalization. This replicates a missing member of a pair whenever the valid rectangle cuts through it. Reduced output includes the final partial block and its edge replicas, so the filtered Gaussian clamps to the filled prefix's active texel centers on both axes.
- **Encoding and resources.** SDR scratch is RGBA8 and stores display-encoded values. Linear scratch holds FP16 linear BT.2020, with 1.0 representing SDR white. GLES linear setup probes renderable and bilinearly sampleable FP16 support. Reduction averages the encoding stored by replay. Capture, prefix, horizontal scratch and cached image are distinct attachments, with texture reads occurring only after changing to a different draw target. Material caches own only their final images, sized to the active blur and mapped by device origin and extent. Renderer-owned scratch is reused across effects and destroyed with its renderer. GLES deletion and allocation happen in the owned EGL context.
- **Shaders and Vulkan.** `tools/scene_shaders.py` assembles GLES sources and generates uniform layouts from the `.def` files. `scripts/shaders.sh regen` regenerates tracked SPIR-V and its manifest, which normal `zig build` embeds. Shared backdrop draws use `scene_vk` for target sizing, viewport selection, clear, bilinear sampler binding and drawing. Vulkan scratch uses RGBA8 UNORM or RGBA16F, holds frame references to images until retirement, and ends its render pass on target switches. The prototype area pass uses GLES only. Unfiltered Vulkan draws keep the existing dispatch.
- **Failure and publication.** Scratch sizing can alter the bound GLES FBO even on failure. A filtered capture allocation failure can select reduced replay before any scene draws occur. Once replay begins, failures propagate through the owned pass and submission. GLES restores entry state and synchronizes failed reads, and Vulkan discards a failed recording. Output failure damages the whole output, invalidates used effect caches and forces retained linear reconstruction. Successful reblurs keep existing ordering, cache ownership and damage attribution. Underlying effect reblurs participate in invalidation of overlapping surfaces.

Checkpoint after BC1: audit complete. BC2 starts from the merged design and five-point median qualification history.

## BC2 — Opt-in prototype

### BC2.1 — Separate capture and blur state

Add reusable full-resolution scratch storage per encoding. Keep reduced prefix, Gaussian intermediate and cached backdrop. Separate capture and blur factors; preserve cached extent, origin, sigma, scene ordering, occlusion and damage contracts.

Inspect/change scene_pass_internal.h, scene_pass_backdrop.c, scene_pass_draw.c, scene_pass.c, scene_pass_target.c and scene_output_draw.c as needed.

### BC2.2 — Area reduction

At scale 1, average aligned 4x4 source pixels using four bilinear lookups at the centers of four 2x2 blocks, each weighted 1/4. Preserve encoding, texel-center alignment and edge replication, including partial blocks and output boundaries. Never read stale scratch pixels. No CPU readback in production, per-frame allocation after warmup or extra persistent texture per surface.

### BC2.3 — Experimental selection

Read once and log once: REDIWM_BACKDROP_CAPTURE unset = existing path; half = half-resolution capture and blur; full = full-resolution capture and blur; filtered = full capture, area reduction, existing reduced Gaussian. Initially support filtered on GLES at scale 1 only; explicitly fall back on unsupported configurations. Preserve existing Vulkan behavior. Keep contrast diagnostic selectors.

Gate: Debug build, shader regeneration/verification and renderer unit tests.

BC2 implementation checkpoint. The material entry point selects reduced (quarter logical), half (factor 2 in device pixels), full (factor 1), or filtered (factor 1 replay followed by factor 4 Gaussian input). Panorama wallpaper retains its explicit factor. Filtered uses a separate GLES-only program and renderer-wide capture texture for each encoding. Its aligned blocks start at the padded region origin, including for nonmultiples of four and offscreen regions. Each of the four bilinear centers is clamped before normalization by scratch capacity. The Gaussian reads the filled reduced viewport and retains its existing 49-tap kernel and device sigma. Unsupported backend/scale, shader or viewport limitations, and capture allocation failure select reduced replay before drawing. Shader regeneration and verification preserve the existing SPIR-V artifacts. Renderer gates passed with existing backdrop callers; BC3 exercises the new path and the material entry point.

## BC3 — Deterministic visual qualification

Extend renderer backdrop tests and tests/taskbar_backdrop.py. Compare reduction against CPU area-average oracle (test only). Sweep one- and two-pixel horizontal, vertical and diagonal features across sampling phases; quantify luminance variation and coverage rather than only screenshot equality. Test uniform fields, broad brightness transitions, moving windows, output boundaries, overlapping glass, incremental versus full reconstruction, stationary stability and scratch reuse. Require measurable improvement over existing capture.

BC3 qualification checkpoint. The renderer gate reads the reduced prefix before the Gaussian and compares it to 16 individually clamped source texels per cell. The GPU values agree within two 8-bit levels for uniform fields, brightness transitions, partial blocks, four output edges, a one-pixel-wide valid region and smaller captures reusing a larger allocation. The FP16 gate averages one white texel out of every four in linear light and checks the encoded output. The phase sweep visits all 16 x/y offsets with constant geometric coverage. For each of the six one- and two-pixel horizontal, vertical and diagonal cases, the summed gray-level range across phases is **765 reduced versus 0 filtered**, over 49 reduced pixels. Every filtered feature remains visible.

On headless GLES2, the taskbar contrast suite passed 25/25 in reduced and filtered modes. The backdrop suite passed 4/4 in each mode, including the framed window's glass titlebar overlapping taskbar glass, incremental versus full reconstruction, stationary stability and explicit filtered fallback at scale 1.5. Half and full each passed the scale-one framed sweep. The live framed sweep's four phase samples had a mean relative luminance range of about 0.000002 in both reduced and filtered modes. The live geometry can change coverage as it moves, and the measured improvement is from the constant-coverage renderer gate. Native flicker qualification remains open.

Debug build, renderer gates, shader regeneration and verification, and `git diff --check` passed. The full unit invocation reached 109/112 build steps with Files Git failures in two test targets. All three affected cases reproduced in `zig build test-files` at the pre-implementation BC1 checkpoint. They exercise Git detection for plain directories and initialization. The renderer, build, and taskbar tests had no capture-related failures.

## BC4 — Native visual and performance qualification

Compare reduced, half, full and filtered modes on RX 6700 XT. At scale 1 relative capture/blur pixel counts are 1/1, 4/4, 16/16, 16/1; filtered adds reduction. Reuse D5 infrastructure. Repeat AB/BA runs; measure GPU execution, frame p50/p95/p99, missed frames, reblurs, texture memory, allocation and idle behavior. Include taskbar, continuous window movement, overlapping windows, open popups and simultaneous glass surfaces. Check prompt contrast adaptation and residual surface/foreground flicker.

### Native visual checkpoint

Owner qualification passed at `ddd7cd06` on the RX 6700 XT.

| Mode | Surface flicker | Foreground flicker | Smoothness |
|---|---|---|---|
| Reduced | Minor | Minor | Minor stutter |
| Half | None | None | Smooth |
| Full | None | None | Smooth |
| Filtered | None | None | Smooth |

The owner found full resolution visually most accurate. Its Gaussian samples the fixed 49 taps at full resolution, which changes the effective Gaussian truncation in device pixels. Filtered capture removes both observed forms of flicker and retains the original reduced Gaussian. Half also removes both forms of flicker. These are qualitative observations. Quantitative native performance and the production choice remain open.

### RX 6700 XT procedure

Use one physical output on the RX 6700 XT at scale 1, a fixed refresh rate, and the same Clear Air theme, wallpaper and window geometry across every run. From the feature worktree, build both Debug binaries and copy the existing test configuration into the results directory. Select the RX 6700 XT render node from `ls -l /dev/dri/by-path` if the host has multiple GPUs, and export it as `WLR_RENDER_DRM_DEVICE` in the launch shell. Leave all `REDIWM_D3_*` diagnostics unset for the primary comparisons.

```bash
zig build
zig build -Dframe-trace=true -p zig-out/bc4-trace
bc4="$PWD/zig-out/test-artifacts/bc4-native"
mkdir -p "$bc4"
cp .test-material/config/rediwm/config.toml "$bc4/config.toml"
export REDIWM_SOCKET="$XDG_RUNTIME_DIR/rediwm-bc4.sock"

bc4_run() {
    local mode="$1" run="$2" bin="${3:-zig-out/bin/rediwm}"
    local -a capture=()
    if [ "$mode" != reduced ]; then capture=("REDIWM_BACKDROP_CAPTURE=$mode"); fi
    env -u DISPLAY -u WAYLAND_DISPLAY -u WLR_BACKENDS -u REDIWM_BACKDROP_CAPTURE \
        WLR_RENDERER=gles2 REDIWM_SCALE=1 REDIWM_CONFIG="$bc4/config.toml" \
        "${capture[@]}" "$bin" > "$bc4/$run.log" 2>&1
}
```

Launch each run from an active text VT and exit the compositor between runs. Compare reduced against each other mode in both orders, twice. This order is one repeat of the matrix. Run it again with fresh labels and perform the same sequence with `zig-out/bc4-trace/bin/rediwm` as the third argument for presentation intervals and storage diagnostics.

```bash
bc4_run reduced half-ab-a
bc4_run half half-ab-b
bc4_run half half-ba-b
bc4_run reduced half-ba-a
bc4_run reduced full-ab-a
bc4_run full full-ab-b
bc4_run full full-ba-b
bc4_run reduced full-ba-a
bc4_run reduced filtered-ab-a
bc4_run filtered filtered-ab-b
bc4_run filtered filtered-ba-b
bc4_run reduced filtered-ba-a
```

Use a second shell over SSH with the same worktree, `bc4`, and `REDIWM_SOCKET` values. Verify `zig-out/bin/rediwm-msg --json runtime`, `zig-out/bin/rediwm-msg --json outputs`, and the `backdrop capture:` line in each launch log. Use `zig-out/bin/rediwm-msg --json windows` to record the IDs and geometry of three overlapping server-framed windows with glass titlebars. Pick the same two x endpoints and one y for the front window across runs so it crosses the taskbar with a bright thin frame over dark content. Keep the other two overlapping at fixed positions and open a material popup for the popup workload. Repeat these 20-second cases after one warm-up traversal: idle with pointer outside the bar, continuous motion across the taskbar, and the same motion with the popup open. Run a light/dark window swap and watch the clock and a chip title for adaptation and repeated flicker. Keep startup, popup opening and resized-window allocations outside the measured steady-state intervals.

```bash
bc4_measure() {
    local run="$1" workload="$2" first last
    shift 2
    zig-out/bin/rediwm-msg --json perf > /dev/null # enable GPU timing before reset
    zig-out/bin/rediwm-msg perf-reset
    first=$(wc -l < "$bc4/$run.log")
    "$@" > "$bc4/$run-$workload.workload"
    zig-out/bin/rediwm-msg --json perf > "$bc4/$run-$workload.json"
    last=$(wc -l < "$bc4/$run.log")
    sed -n "$((first + 1)),${last}p" "$bc4/$run.log" > "$bc4/$run-$workload.trace"
}

# Arguments are the front window's ID, two x endpoints and the fixed y.
bc4_move() {
    PYTHONPATH=tests python3 - "$@" <<'PY'
import os
import sys
import time
from ipc_client import IPCClient

window, left, right, y = map(int, sys.argv[1:])
missed = 0
with IPCClient(os.environ['REDIWM_SOCKET']) as ipc:
    start = time.monotonic()
    for step in range(20 * 60):
        deadline = start + step / 60
        delay = deadline - time.monotonic()
        if delay < -1 / 60:
            missed += 1
            continue
        time.sleep(max(0, delay))
        phase = step % 240
        x = left + round((right - left) * min(phase, 240 - phase) / 120)
        ipc.action('move_window_to', {'id': window, 'x': x, 'y': y})
print(f'late input steps: {missed}')
PY
}

bc4_measure "$run" idle sleep 20
bc4_measure "$run" overlap bc4_move "$window" "$left" "$right" "$y"
# Open the popup before this command and confirm it stays visible during motion.
bc4_measure "$run" popup bc4_move "$window" "$left" "$right" "$y"
```

Read `gpu_elapsed` and `cpu_frame` percentiles, `missed_frames`, `glass_reblurs`, and idle `output_commits` from the JSON. Record dropped GPU queries and late input steps. For each traced workload, run `python3 tests/frame_latency.py --analyze "$bc4/$run-$workload.trace" --skip 0`. Compare presentation interval p50/p95/p99 and missed refreshes in bursts. Require hardware-clock vsync presentation before interpreting these as display timing. Compare paired runs within each build because trace logging adds overhead. Use the median of paired deltas and retain all individual runs.

For each trace launch, sum the most recent bytes per texture ID to obtain live logical scene texture bytes at the end of the warm-up. The trace reports owned GLES scene targets, including scratch and cached backdrops. Driver padding and residency are outside these byte counts. The timed trace slices report allocation attempts and releases after warm-up.

```bash
awk '/scene storage tex=/ { split($0,a,"tex="); split(a[2],b," ");
       split(b[2],c,"="); live += c[2] - bytes[b[1]]; bytes[b[1]] = c[2];
       if (live > peak) peak = live }
     END { print "live bytes", live+0, "peak bytes", peak+0 }' "$bc4/$run.log"
awk '/scene storage .* ok=/ {++alloc} /scene storage .* release/ {++release}
     END { print "allocation attempts", alloc+0, "releases", release+0 }' "$bc4/$run-$workload.trace"
```

Run the live-byte command while the windows and compositor are still open. Use startup log allocation sizes to distinguish scratch growth from output targets. Stationary steady-state windows should generate no further scene texture allocation attempts. The trace build passed the filtered scale-one headless framed sweep, and the frame analyzer and storage commands consumed its log. The Vulkan renderer gates also passed, including rejection of filtered capture on Vulkan. Physical-display timing remains pending.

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
