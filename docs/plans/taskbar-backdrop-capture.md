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

The owner found full resolution visually most accurate. Its Gaussian samples the fixed 49 taps at full resolution, which changes the effective Gaussian truncation in device pixels. Filtered capture removes both observed forms of flicker and retains the original reduced Gaussian. Half also removes both forms of flicker.

### Native performance results

Reconciled all 32 session records and 96 workload rows in `zig-out/test-artifacts/bc4-native-20261213-101845/` against `summary.csv` and the matched deltas in `paired.csv`. The RX 6700 XT ran GLES2, SDR, 2560 × 1440, scale 1 and fixed 164.958 Hz. The GPU figures are medians of the four normal-build overlap-motion trial p95 values.

| Capture | Overlap GPU p95 (ms) | Popup GPU p95 (ms) | Overlap peak (MiB) | Popup peak (MiB) |
|---|---:|---:|---:|---:|
| Reduced | 0.324 | 0.326 | 0.53 | 1.25 |
| Half | 0.382 | 0.382 | 2.09 | 4.97 |
| Full | 0.625 | 0.625 | 8.37 | 19.88 |
| Filtered | 0.376 | 0.378 | 2.46 | 8.24 |

The paired full-minus-reduced GPU p95 delta was 0.302 ms for overlap and 0.299 ms with the popup. The corresponding tracked texture storage deltas were 7.85 MiB and 18.63 MiB. All trials delivered their requested inputs and reported zero dropped GPU queries. The trace runs reported zero steady-state texture allocation attempts after warm-up. The movement generator requested 60 updates per second, so gaps in BC4 presentation feedback cannot establish how the compositor would perform with work supplied at every physical refresh.

### RX 6700 XT performance run

From the worktree, build both Debug binaries. Run the harness as a regular user from an active text VT with one physical output enabled at scale 1 and a fixed refresh rate. On multi-GPU hosts, identify the RX 6700 XT render node under `/dev/dri/by-path` and export `WLR_RENDER_DRM_DEVICE` to that path before starting. Leave the VT active for the duration.

```bash
zig build
zig build -Dframe-trace=true -p zig-out/bc4-trace
python3 tests/taskbar_backdrop_perf.py --bc4 \
    --out "zig-out/test-artifacts/bc4-native-$(date +%Y%m%d-%H%M%S)"
```

The runner owns every compositor restart, fixture window, warm-up, popup and timed interval. It builds the existing static Wayland fixture once, then uses a private Clear Air configuration, one scale-one GLES2 output and three overlapping server-framed windows. In each session it measures 20 seconds of idle, paced movement across the taskbar, and the same motion with the Start menu open. It removes inherited D3 diagnostics from child sessions. The results directory records the binary hashes and render node. Local settings and `.test-material/` are outside the private sessions.

For each build the runner executes two forward/reverse pairs. Each forward block runs reduced, half, full, filtered. Each reverse block runs filtered, full, half, reduced. Each candidate pairs with the reduced sample from the same build, repeat, direction and workload. This shares the reduced run across all three comparisons and avoids a separate compositor restart for each pair. The regular build supplies GPU and CPU timing. The trace build supplies hardware presentation intervals and storage diagnostics. Use the same output across the whole run and compare each build within its own series. The complete default run takes roughly 40 minutes and needs no input after launch.

Collect the results directory:

- `summary.csv` contains per-workload GPU and CPU p50/p95/p99, missed frames, reblurs, idle commits, late input steps and dropped GPU samples. Use the regular build rows for GPU and CPU comparisons. The IPC percentiles cover up to 512 recent samples per interval. Inspect sample counts alongside each percentile.
- The traced rows add hardware-vsync interval p50/p95/p99, missed refreshes in bursts, logical live and peak owned GLES texture bytes and storage events after warm-up. Driver padding and residency are outside the texture byte counts. The runner requires hardware-clock vsync during motion on DRM.
- Each session keeps raw IPC counters, configuration, log offsets and the compositor log. Use these when a trial has late inputs, failed storage requests or sparse samples. Idle can legitimately have no frame-time samples, so compare its commit, reblur and allocation counts.
- `paired.csv` reports the median mode-minus-reduced delta across matched trials and the number of contributing pairs for each metric. Check `summary.csv` for the individual forward and reverse observations. Keep the headless smoke output outside the native data set.

Headless runner smoke command:

```bash
REDIWM_TEST_RENDERER=gles2 python3 tests/taskbar_backdrop_perf.py \
    --bc4 --backend headless --repeats 1 --seconds 1 --warmup 1 \
    --out zig-out/test-artifacts/bc4-perf-smoke
```

The runner smoke passed in all 16 headless sessions, yielding 48 workload rows and paired comparisons in both builds. All traced sessions reported owned texture storage and no failed storage requests.

BC4 and BC6 qualification are complete. The owner selected full-resolution capture with the 25-lookup paired Gaussian as the production candidate.

## BC5 — Production hardening

1. **BC5.1 — Vulkan full-resolution capture.** Audit shared device-pixel geometry, active and allocated extents, edge sampling, occlusion, damage, cache ownership, SDR and linear HDR. Qualify Vulkan's image layouts, GPU synchronization, descriptor lifetime and in-flight references. Enable the same adaptive foreground sampling on both backends.
2. **BC5.2 — Vulkan paired Gaussian.** Share coefficient generation and blur geometry. Preserve effective sigma, normalized truncation, weighted sample positions on both axes, edge clamping and encoding. Keep the original 49-tap reference and regenerate and verify SPIR-V.
3. **BC5.3 — Numerical equivalence.** Compare original and paired within each backend, then compare GLES2 and Vulkan. Report maximum and mean errors with tolerances grounded in the measured backend precision. Cover uniform fields, impulses, thin features in three orientations, broad transitions, clipped captures, oversized scratch and reuse, overlapping materials, incremental and full reconstruction, SDR, linear FP16, adaptive contrast and Panorama.
4. **BC5.4 — Native Vulkan qualification.** Provide a text-VT launcher and exact artifact packaging instructions. Target a 10–15 minute paired forward/reverse screen and retain the exhaustive profile. Separate regular GPU and CPU percentile measurements from traced hardware presentation. Record physical refresh, missed refreshes, reblurs, commits, peak tracked texture storage, allocation and release events, dropped queries and late inputs. The owner performs native visual and performance qualification. Track autonomous animation cadence separately.
5. **BC5.5 — Output geometry.** Check integer and fractional scale, rotation, mixed-scale and mixed-refresh outputs, boundary-spanning materials and reconfiguration with cache reconstruction. Full-resolution material capture uses physical device pixels. Report any unsupported configuration explicitly.
6. **BC5.6 — Resource and failure hardening.** Qualify maximum capture and allocation sizes, storage limits, scratch reuse and growth, allocation failure and recovery, output destruction, renderer teardown, in-flight Vulkan retirement and invalidation after failed rendering. Document any fallback, its visual impact and how it recovers.

Production activation requires owner approval. BC7 and D3.6d resume after BC5 acceptance. Acceptance requires equivalent appearance, full-resolution material capture, paired blur and five-point median foreground contrast on GLES2 and Vulkan. Measure and document backend performance differences.

### BC5.1 implementation audit

The material replay already shares output-local capture origin, transformed device-pixel extent, occlusion, clipping and damage propagation across renderers. Full capture sets factor 1, and sigma is scaled to physical pixels before the shared blur divides by the capture factor. Scratch is grown per encoding and reused. The active viewport and the allocated image dimensions feed separate scale and clamp uniforms. The output intersection defines the nearest valid texel at each edge. Per-output cache entries retain the completed blur. A failed pass damages the whole output, invalidates seen effect caches and forces retained linear reconstruction. Panorama has its own wallpaper cache and quarter-logical blur factor.

Vulkan uses RGBA8 UNORM and RGBA16F attachments for SDR and linear processing. Internal images stay in GENERAL after initialization. Target switches end the render pass and external subpass dependencies order attachment writes and shader sampling. The scene queue records these draws in the existing frame submission. Frame references retain sampled and rendered images, and mapped uniform buffers and descriptor pools are recycled after the frame fence. Scratch growth drops the owner reference while recorded frames keep their references. Failed recordings are discarded before submission.

Vulkan previously rejected the adaptive blur in the scene pass and disabled the taskbar glyph layers at the caller. The shared contrast shader now receives the existing cached image as a bilinear sample on both backends.

Debug, the headless GLES2 and Vulkan renderer gates, and the glass registry and damage gates passed. The full-resolution Vulkan taskbar integration passed its light and dark pixel case. The renderer fixtures skipped unavailable linear NV12 and P010 allocations. Kernel and cross-backend numerical comparisons follow in BC5.2 and BC5.3.

### BC5.2 and BC5.3 headless Gaussian results

Vulkan uses the GLES2 coefficient cache and paired shader source. The std140 packing checks, GLSL validation and SPIR-V regeneration passed. Both renderers retain the original kernel as the default reference. The numerical gate measures the cached images before compositing. Its Vulkan fixture copies at exact texel centers to a target in the same encoding for test readback. The matching GLES2 fixture reads the original attachment.

The RX 6700 XT full-resolution gate measured 2,626,560 RGB channels per comparison and encoding. Each cell reports maximum and mean absolute error.

| Comparison | RGBA8 codes, max / mean | Linear FP16, max / mean |
| --- | ---: | ---: |
| Vulkan original vs. paired | 1 / 0.00304048 | 0.000976563 / 0.0000323681 |
| GLES2 original vs. paired | 1 / 0.00241114 | 0.000976563 / 0.0000337593 |
| Vulkan vs. GLES2 original | 2 / 0.00233690 | 0.000488281 / 0.00000130505 |
| Vulkan vs. GLES2 paired | 2 / 0.00252307 | 0.000488281 / 0.00000306477 |

The original limits remain two RGBA8 codes and 0.003 in linear FP16. The observed two-code cross-backend maximum fits one code per quantized filtering and store pass. For FP16 the cross-backend maximum was one binary16 step immediately below one. The within-backend maximum was two steps there. The existing FP16 budget covers rounding in the hardware interpolation, accumulation and stores for two passes. The half, reduced and fractional-scale reduced cases also passed on both renderers. The experimental filtered capture retains its GLES2-only gate.

At full resolution, both kernels passed all four taskbar reconstruction cases per renderer, including server-framed overlap at scales 1 and 1.5. The paired kernel passed all 25 taskbar contrast cases on each backend. The paired Panorama runs passed the wallpaper, transition, picking and drag cases and all four desktop modes on each backend. The linear-light contrast fixture passed on both renderers.

### BC5.4 historical Vulkan Gaussian screening

This profile remains available to reproduce the earlier kernel screen. Use the [native renderer comparison](#native-gles2-and-vulkan-comparison) for the current BC5 checkpoint.

Use an active text VT with one fixed-refresh, tear-free SDR output at scale 1. Set `WLR_RENDER_DRM_DEVICE` if the Vulkan display GPU uses another render node. The runner validates that the selected backend and output match throughout the run.

```bash
cd ~/Projects/rediwm-taskbar-surface-material
run="bc5-vulkan-quick-$(date +%Y%m%d-%H%M%S)"
scripts/taskbar-backdrop-vulkan.sh --out "zig-out/test-artifacts/$run"
tar -C zig-out/test-artifacts -czf "zig-out/test-artifacts/$run.tar.gz" "$run"
sha256sum "zig-out/test-artifacts/$run.tar.gz"
```

Send the archive and its checksum with the visual verdict, GPU and driver, physical output mode and refresh rate. The visual check switches between the original and paired full-resolution kernel on the same monitor. Inspect overlap motion, the Start menu, thin features and output edges, foreground polarity over light and dark regions, and Panorama with both kernels.

The screen schedules eight sessions. Each timing and tracing build runs an original/paired forward and reverse pair, with 36 seconds each of physical-refresh overlap motion and popup motion after two seconds of warm-up. Allow approximately 10–15 minutes with cached Debug builds. The physical refresh is read from the output mode and checked against hardware presentation feedback. The exhaustive profile preserves two repeats and the original idle, 60 Hz, refresh-paced and autonomous workloads. Run it separately without `--quick`.

```bash
run="bc5-vulkan-exhaustive-$(date +%Y%m%d-%H%M%S)"
WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 python3 tests/taskbar_backdrop_perf.py \
    --renderer vulkan --build --out "zig-out/test-artifacts/$run"
tar -C zig-out/test-artifacts -czf "zig-out/test-artifacts/$run.tar.gz" "$run"
sha256sum "zig-out/test-artifacts/$run.tar.gz"
```

Use regular rows for CPU and GPU p50/p95/p99 and traced rows for hardware intervals, missed refreshes and tracked texture storage. Texture storage counts logical internal image bytes through final Vulkan release, including images still referenced by frames. It excludes imported swapchain images, driver padding and other GPU allocations. The archive includes `metadata.json`, `summary.csv`, `paired.csv`, and the original session logs and counters. Check reblurs, commits, allocations, releases, dropped queries and late inputs before comparing times. Keep the autonomous animation cadence investigation separate from the quick-screen verdict.

The final headless smoke passed all eight Vulkan sessions and produced 16 workload rows. The regular series returned 961 GPU timing samples. Traced peak tracked storage was 9,171,268 bytes, with zero allocation attempts during the measured intervals. Physical presentation and owner visual qualification remain pending.

### BC5.5 output geometry

Both backends passed the headless mixed-output gate with full-resolution paired capture. The gate keeps a server-framed titlebar spanning the seam in Canvas mode and reconfigures the second output at scale 1.5 and transform 90, scale 2 and normal transform, then scale 1 and transform 180. It checks physical dimensions, a reblur on reconfiguration, incremental versus full reconstruction across both outputs and adaptive contrast after disabling and re-enabling the second output.

For native geometry qualification, use two outputs at different verified physical refresh rates with one at fractional scale. Run full resolution with the paired kernel on each renderer. Span a server-framed window across the seam in Canvas mode, move it in both directions, and inspect the titlebar, each taskbar and a popup close to the seam. Rotate or rescale one output, disable and re-enable it, and confirm that both sides rebuild their glass and retain the expected foreground polarity. Include each output's active device mode, scale, transform and refresh and any visual discrepancy with the qualification archive. Headless checks cover geometry and cache behavior. Physical mixed-refresh presentation requires the native display pair.

### BC5.6 resource limits and recovery

Backdrop capture enforces the existing 16,384-pixel dimension ceiling and checks that region endpoints fit in the coordinate type before intersection. GLES2 enforces its texture and viewport limits. Vulkan enforces framebuffer, viewport and format extents and checks requested memory against the format's resource-size limit. The allocator can still reject a legal image under memory pressure. Vulkan renders and clears only the active area of reusable images.

Scratch grows per encoding. If the grown extent fails, the existing active extent is retried at the original pixel density. If that fails, the scratch pair is released and the attempted frame is discarded. A failed kept-image resize drops stale storage. The display holds its last committed frame until a successful reconstruction, and a permanently unsupported capture size can keep the display held until the geometry changes. Full-resolution capture has no reduced-resolution fallback. The experimental filtered mode retains its logged reduced fallback.

Per-output caches release on output destruction. Queued Vulkan draws retain the images they recorded until frame-fence retirement, even after scratch growth or cache destruction. Renderer teardown drains remaining submissions before destroying shared Vulkan objects. Both headless gates exercise deterministic scratch and cache allocation rejection, discarded submission and fresh pixels after recovery, including dropping the cache before Vulkan fence dispatch. The fixture simulates rejection through device limits without exhausting GPU memory.

The Debug unit, renderer, HDR and glass gates passed, as did the backend selection and output failure integration. The hardened Vulkan build also passed the live mixed-output test and the final eight-session benchmark smoke. Linear NV12 and P010 fixture allocations were unavailable on the test host.

After the owner accepts native appearance and performance, change the unset material capture selector to full and the unset Gaussian selector to paired for both backends. Keep explicit original and reduced as the comparison and rollback selectors. The benchmark passes both selectors explicitly so earlier qualification profiles keep their meanings. Before activation, re-run the deterministic gates with selectors unset and verify that the startup logs confirm the two candidate choices. Owner approval gates that change.

### BC5 Vulkan performance audit

The fixed baseline is `b74443ba3e933f5fa084f95d57e24191ae837da0`. The audit used Debug builds, an RX 6700 XT (NAVI22), Mesa RADV 26.3.2 and Linux 7.3.8-zen1-1-zen. New runs used hardware rendering with a 1280 × 720 headless output paced at 60 Hz. Each pair ran in both directions with six seconds per workload and two seconds of warm-up. The existing physical BC5 screen at 2560 × 1440 and 164.958 Hz supplies historical context only. Its timed Vulkan paired overlap and popup GPU p95 values were 0.96 and 1.09 ms, respectively. Physical timer-off/on and candidate comparisons require a text VT with an available DRM output.

#### 1. Measurement overhead and semantics

Vulkan's eight-slot timer resets and writes a top-of-pipe timestamp in a separate submit before scene recording. A second submit writes a bottom-of-pipe timestamp after the output work. The interval can contain host submission gaps, queue backlog, semaphore wait time and auxiliary work within the frame. Empty or skipped scene work can also be bracketed. Collection polls the trailing fence and reads without `VK_QUERY_RESULT_WAIT_BIT`. Timestamp valid bits and period handle counter wrap and conversion. GLES2 issues `GL_TIMESTAMP_EXT` markers in the GL stream, flushes the trailing marker, and polls query availability and disjoint status. GL timestamps mark completion of preceding GL work. Both intervals can include an idle gap between markers. The current values should be treated as backend-specific elapsed intervals when comparing renderers. [Vulkan timestamp semantics](https://docs.vulkan.org/refpages/latest/refpages/source/vkCmdWriteTimestamp.html), [GLES timer query semantics](https://registry.khronos.org/OpenGL/extensions/EXT/EXT_disjoint_timer_query.txt)

| Renderer | Traced CPU p50 / p95 / p99 increase with stats enabled | Regular-build GPU p95 with stats enabled | Traced headless cadence delta |
| --- | ---: | ---: | ---: |
| Vulkan | +0.079 / +0.390 / +0.581 ms | 1.370–1.444 ms | −0.13 Hz |
| GLES2 | +0.111 / +0.108 / +0.060 ms | 0.689–0.696 ms | −0.19 Hz |

CPU and cadence deltas are medians of the two matched differences. Vulkan CPU p95 increased by 0.157 and 0.622 ms in the individual pairs. The stats requests also activate stage timing, so this experiment measures the combined cost rather than attributing it to the two queue calls. Both regular series sent every input. One traced Vulkan off trial skipped one of 360 inputs. Both renderers had zero dropped GPU samples. GPU time is unavailable in off trials. Headless presentation feedback is synthetic. A future same-submit timer experiment needs to isolate query commands from stage timing, define whether acquire waits and uploads enter the interval, and keep each query slot live through the associated fence. The existing nonblocking measurement path remains available.

#### 2. Synchronization constraints

| Operation | Current layout, ownership and visibility | Narrowing assessment |
| --- | --- | --- |
| Output DMA-BUF | `GENERAL` both ways. Foreign-to-graphics acquire allows attachment read/write. Graphics-to-foreign release publishes attachment writes. | Retain both transfers and completion-fence publication. Color-attachment access identifies the consumer but does not by itself establish a valid wait scope for the ownership operation. |
| Client DMA-BUF sampled by the scene | `GENERAL` → `SHADER_READ_ONLY_OPTIMAL` on acquire and the inverse on release. First use per `VkImage` transfers between foreign and graphics. | Retain layout changes and ownership transfers. Explicit acquire points and implicit per-plane read fences supply producer dependencies. An already-readable sync file skips semaphore import. |
| Internal scratch and cached images | First use transitions `UNDEFINED` → `GENERAL` with queue families ignored. Subsequent render-target and shader uses remain in `GENERAL`. | These barriers have no foreign ownership requirement. Check first read versus first write for every target before specializing them. |
| Same-queue visibility | One `ALL_COMMANDS` memory barrier after acquire processing makes prior writes visible for subsequent reads and writes, including wlroots uploads. | Inventory upload, scratch, cache and render-target consumers together before splitting this dependency. |
| Render pass boundaries | `GENERAL` attachment with `LOAD` and `STORE`. Incoming `ALL_COMMANDS` → `ALL_GRAPHICS` exposes writes to attachment and shader accesses. Outgoing `ALL_GRAPHICS` → `ALL_COMMANDS` exposes attachment writes. | Internal backdrop write-to-sample and later attachment loads are candidates for precise scopes. Keep both hazard classes covered in any experiment. |

Unsatisfied explicit and implicit sync files become temporary binary semaphore imports. The submit waits at `ALL_COMMANDS`. The published completion sync file covers the output write, sampled client reads and any explicit release point. The completion callback still waits for the submission fence before command buffers and retained resources can be recycled. A readable FD alone does not prove that the submission fence has signaled. The audit did not qualify a narrower scope.

Khronos synchronization validation was run with the scene fixtures and the live Vulkan client lifetime test. Both baseline and candidate passed four resize/disconnect cycles during recording, the 96 window-capture cycles and the spanning-client release check. Each of the two compositor sessions reproduced ten read-after-write and ten write-after-write diagnostics and one teardown report listing a live image and its memory, on both builds. The reported hazards involved wlroots render-pass transitions and attachment load/store. These baseline diagnostics keep synchronization narrowing open even though the functional checks passed.

#### 3. Descriptor and command counts

A separate Vulkan API dump captured 128 measured overlap commits. API dumping perturbs execution and was excluded from timing comparisons. Counting both submission entry points yields 512 calls. The order in each complete frame was a start marker (`vkQueueSubmit`), a wlroots pass (`vkQueueSubmit2KHR`), the owned two-command-buffer scene (`vkQueueSubmit`), and an end marker (`vkQueueSubmit`). The wlroots pass flushes uploads when the owned frame samples uploaded textures. There were 6,930 descriptor allocations and updates (53 median per frame), of which 128 were uniform sets. The 8,541 draw bindings and 6,802 texture updates imply 1,739 last-binding hits in this fixture. It entered and exited 1,320 render passes each (10 median per frame) and made 127 fence waits inside the capture window. The API count establishes frequency. It does not establish time blocked inside the fence calls.

#### 4. RADV hardware capture

The host had no RGP or Radeon Developer Panel executable. RADV enabled thread tracing with cache counters and queue events. A trigger-file attempt produced no compositor capture. `MESA_VK_TRACE=rgp MESA_VK_TRACE_PER_SUBMIT=1` produced captures, and the early, middle and late scene submits from the overlap window are retained with the log. These are per-submit captures from a heavily instrumented run and are suitable for inspecting individual draws and cache events once an RGP reader is available. They cannot establish the normal gaps between submissions. The GBM log confirms that DCC modifiers were allocated. DCC activity and cache-flush costs remain unquantified. AMDGPU sysfs showed 500/96 MHz graphics/memory before the session and 2400/1000 MHz in the motion samples that reported active levels. These readings are device-wide and show why workload order and warm-up matter. [Mesa tracing options](https://docs.mesa3d.org/envvars.html#envvar-MESA_VK_TRACE), [AMD capture and viewer support](https://gpuopen.com/manuals/rgp_manual/)

#### 5. Isolated allocation change

When no semaphore waits survive the readiness checks, `vk_frame_submit` now supplies a null wait-stage pointer without calling `calloc(0, ...)`. The driver ignores that pointer at count zero. The API dump found zero waits in 87 of 128 scene submissions, with 18 having one wait and 23 having two. On this glibc workload the change removes one allocation/free pair from each of those 87 submissions. All nonempty wait arrays keep the original `ALL_COMMANDS` stage masks.

| Headless workload | CPU frame p95 delta in AB / BA | GPU interval p95 delta in AB / BA | Cadence delta in AB / BA |
| --- | ---: | ---: | ---: |
| Refresh-paced overlap | −0.016 / −0.037 ms | −0.252 / −0.059 ms | −0.005 / +0.001 Hz |
| Refresh-paced popup | −0.031 / −0.011 ms | +0.001 / +0.012 ms | −0.001 / −0.012 Hz |

The allocation count is the direct benefit. These short runs cannot attribute the timing deltas to a single allocation. The paired runs recorded zero dropped GPU samples, reported zero synthetic missed refreshes and performed no tracked texture allocations in their measurement windows. The scene tests passed, including the full-resolution paired Gaussian Vulkan/GLES2 comparison (maximum two SDR code values and 0.0004883 in FP16). Linear NV12 and P010 allocations were unavailable. The Debug and ReleaseSafe builds and the focused GPU-timer tests passed. The latest sandboxed full unit run reported 108/112 successful steps. Its failures included Files/Git and subprocess tests and a `wl_client_create` assertion in the standalone color-output test, which does not link the changed renderer code.

The restartable checkpoint is `tests/taskbar_backdrop_perf.py --timer-audit --renderer vulkan --build --out <new-results-directory>` from a text VT. Repeat with `--renderer gles2`. Use `--backend headless` only to reproduce the hardware-rendering smoke. The script records binary hashes, input delivery, raw perf replies and presentation data. Off trials avoid stats reads and resets until the end of the window because both commands activate instrumentation. The traced build uses frame-end timestamps for windowed CPU comparisons. The `zig-out/test-artifacts/` directories `bc5-audit-vulkan-abba`, `bc5-audit-gles2-abba`, `bc5-audit-candidate-abba`, `bc5-audit-driver` and `bc5-audit-validation*` contain the local checkpoint data.

With full host access, `zig build test-color-output` passed on the detached `b74443ba` baseline and the audit checkpoint. The checkpoint's full `zig build test` also passed all 112 steps with full host access. The earlier sandbox run and its `wl_client_create` failure remain recorded above.

Moving both markers into the owned scene submission would exclude the wlroots pass seen in every complete measured frame. The current collection also feeds the late-render scheduler from the same samples as the IPC report. A scope-preserving redesign must attach the start before the first pass on the shared queue and put the end after the last relevant pass, including capture or output work that can follow the scene. Query slot reuse and destruction must remain ordered by the fence covering the last marker. A separate owned-scene metric could use the scene fence directly and would need its own contract for which samples feed scheduling.

#### Submit prefix qualification

The optional wlroots hook attaches the start marker to the first submission on RediWM's graphics queue inside the timing scope. RediWM's owned passes use the same reservation. The marker goes in the existing command list when that batch has no waits, or in a preceding batch of the same queue call so the existing waits cannot delay the start marker. Uploads, composition, and capture or output work on that queue remain inside the interval. The timestamp now reaches the queue with the first GPU work and can exclude idle time formerly introduced by the CPU between the standalone start and the first work submission.

The last queue submission is known only after output commit and capture callbacks return. The standalone bottom-of-pipe marker still closes that scope. Its fence covers both timestamp buffers, and collection still uses a nonblocking fence check and queries without a wait flag. The stock-library path retains the two standalone markers. With the hook installed, a scope that never successfully submits work leaves its slot free and contributes no GPU sample. The output scheduler still consumes samples through the same path with the same policy.

The before and after builds used the same private wlroots 0.20.2 build on RADV. The API dump showed four queue calls per complete baseline frame (62 frames) and three per complete candidate frame (64 frames). The number of batches stayed at five because this workload's upload pass already waited on the staging timeline. Separate six-second timer-off/on trials ran in forward and reverse order without API dumping. The paired CPU p50 overhead was +52/+62 µs before and −0.5/+24 µs after. The p95 results varied with run order, so the screen does not establish a tail-latency gain. Timer-on GPU p95 was 1.289–1.308 ms before and 0.936–0.937 ms after. The narrower pre-submit idle interval contributes to that change and the number cannot be treated as faster rendering. All timed trials sent all 360 inputs and reported zero dropped queries. The headless comparison records synthetic presentation only.

The patched and stock Debug fixtures passed query exhaustion, discarded recording, collection and teardown with queued work. A separate queue-call interposer injected `VK_ERROR_OUT_OF_HOST_MEMORY` on the first prefixed submission. Closing the failed scope issued no timestamp submission, and the next scope returned one valid sample. Synchronization validation on the patched build covered Vulkan/GLES2 scene parity, Vulkan clients resizing during recording and one explicit-sync client spanning two outputs with timing enabled. The existing wlroots attachment patch (`0003`) eliminated the previously reported attachment hazards in this run. The image and memory teardown report was still present at this checkpoint. The benchmark and test logs are in `zig-out/test-artifacts/bc5-submit-prefix-abba/` and `zig-out/test-artifacts/bc5-submit-prefix-validation/`.

#### wlroots image retirement follow-up

A combined API and validation capture tied both leaked handles to a wlroots `B8G8R8A8_UNORM` upload image and its bound memory. wlroots waited for device idle and drained deferred command-buffer resources, then went through its remaining live textures. A live upload still retaining its last command-buffer pointer was deferred again to a list that had already been drained. Patch `0006` clears that pointer during the final texture walk. It uses the existing idle wait. Replaying the same application binary with the patched library passed all 96 window captures, four Vulkan resize/disconnect cycles and the two-output release check. Khronos validation reported zero attachment hazards and zero teardown diagnostics in the replay. Stock wlroots builds require equivalent upstream or distribution fixes. Logs are in `zig-out/test-artifacts/bc5-teardown-objects/` and `zig-out/test-artifacts/bc5-teardown-fixed/`.

#### Frame-local descriptor reuse

Replaying the overlap binding sequence predicted 21.6% hits with one entry, 46.9% with eight entries and 52.1% with sixteen. The eight-entry cache keeps the consecutive fast path and looks for older sets by descriptor layout, both image views, both image layouts, and both filters. Entries belong to one frame. Eviction only forgets an entry and the immutable Vulkan set remains allocated in its frame chunk. The frame's existing fence still protects the descriptor pools and sampled image views.

Separate API captures confirmed 21.5% versus 46.9% hits in comparable overlap runs. Descriptor allocations, including the uniform set, fell from 54.7 per frame to 37.3 per frame, a 31.8% reduction. On the same patched wlroots build, paired headless CPU p95 fell by 0.169/0.044 ms for overlap and 0.013/0.008 ms for popup in forward/reverse order. Instrumented GPU p95 fell by 0.006/0.005 ms and 0.008/0.006 ms, respectively. Both directions delivered all inputs with zero dropped GPU samples and zero tracked texture allocations. These are short headless trials. The saved API counts isolate the descriptor reduction. Raw data is in `zig-out/test-artifacts/bc5-descriptor-abba/`.

Vulkan/GLES2 pixel gates and the explicit-sync capture and two-output stress passed with the cache enabled. The patched run reported zero Khronos attachment or teardown diagnostics. Logs are in `zig-out/test-artifacts/bc5-descriptor-validation/`.

#### Retained RADV captures

The offline Radeon GPU Profiler 2.7.1 viewer opened all three Mesa captures in a private Xvfb display on the Arch host. The capture path was RADV's per-submit recording. The preserved views and captures are in `zig-out/test-artifacts/bc5-audit-driver/radv-per-submit/`. [AMD RGP](https://gpuopen.com/rgp/), [Mesa capture format](https://gitlab.freedesktop.org/mesa/mesa/-/blob/mesa-26.3.2/src/amd/common/ac_rgp.c)

| Capture | RGP barrier share | Full graphics and DMA drain | Draw command buffer | Mean memory-unit stall samples | Mean L1 / L2 hit samples |
| --- | ---: | ---: | ---: | ---: | ---: |
| Early | 0.58% | 1.207 µs | 218.52 µs | 27.6% | 35.9% / 53.0% |
| Middle | 0.53% | 1.214 µs | 214.56 µs | 28.1% | 34.3% / 51.0% |
| Late | 0.64% | 1.130 µs | 221.92 µs | 27.4% | 35.3% / 50.7% |

Each capture reported twelve invalidations and four flushes. There were two invalidations each for scalar, L0, L1, L2, color and depth, plus two color and two depth flushes. The DCC decompression column showed no recorded decompression. DCC modifier use alone does not measure compression effectiveness. Counter values are arithmetic means of derived SPM samples inside each draw command buffer's GPU timestamp interval. They describe memory activity in these captured submits and do not identify the cause of individual shader stalls.

Each profile held one graphics submission with two command buffers. The acquire buffer took 2.8–3.4 µs and its end timestamp overlapped the draw buffer's start timestamp by 0.16–0.20 µs. The captures show no positive gap at that boundary and cannot establish normal inter-submit gaps. The ASIC metadata recorded graphics clocks of 2,387–2,390 MHz and a 1,000 MHz memory clock. The barrier cost in these samples does not justify narrowing a synchronization dependency.

#### Native GLES2 and Vulkan comparison

Use one enabled fixed-refresh SDR output at scale 1 and an active text VT. The launcher builds both Debug variants against the same private wlroots library, runs the comparison, and writes one `bc5-native-renderers-*.tar.gz` archive in your home directory. It defaults to `/dev/dri/renderD128`. Set `WLR_RENDER_DRM_DEVICE` if the display GPU uses another render node, or `REDIWM_WLROOTS_PREFIX` to reuse a cached private wlroots build.

```sh
scripts/taskbar-backdrop-renderers.sh
```

Each build runs GLES2 then Vulkan, followed by Vulkan then GLES2, with full capture and the paired 25-lookup Gaussian in every session. The screen measures refresh-paced overlap motion, refresh-paced popup motion, and autonomous menu animation. Each workload measures 26 seconds after a two-second warm-up. The eight sessions provide 10 minutes 24 seconds of measurement. Allow approximately 10–15 minutes with cached builds, including session setup and warm-up.

The archive includes `metadata.json`, `summary.csv`, `paired.csv`, and raw per-session logs and counters. `paired.csv` reports Vulkan minus GLES2 in the original units and as a percentage of the GLES2 measurement, with a blank percentage when the reference is zero. Read CPU and GPU p50/p95/p99 from the regular build and physical cadence, missed refreshes, and tracked storage from the tracing build. For autonomous menu animation, cadence and missed refreshes use the intervals within animation bursts. Both builds record dropped GPU queries and late inputs. GPU elapsed uses backend-specific timestamp boundaries, as described above. Compare appearance on the same output during overlap movement and with a popup open, including output edges, text polarity and incremental damage. The direct Python runner without `--screen` retains the earlier six-workload profile.

## BC6 — Paired Gaussian sampling

`REDIWM_BACKDROP_GAUSSIAN=original` selects the default 49-tap kernel. `REDIWM_BACKDROP_GAUSSIAN=paired` opts into the 25-lookup GLES2 kernel. The process reads the selector once and logs the effective mode once. Vulkan retains its original SPIR-V and kernel. GLES2 needs at least 23 bits of fragment precision and a linked paired shader. A draw with inverted valid limits or a degenerate effective sigma also uses the original path.

Both the material effect replay in `scene_output_draw.c` and the Panorama wallpaper cache in `scene_output_panorama.c` use the shared blur in `scene_pass_backdrop.c`. Material effects include taskbar, titlebar, panel, sidebar and client glass. The blur uses the same `sigma / blur_factor` on both axes. Panorama still supplies its own quarter-logical factor. The existing SDR and FP16 textures, filtering, active viewport, capture replay, area reduction, damage and cache ownership apply to both kernels. The 16-entry renderer cache holds normalized center and pair weights plus each fractional offset. The bound program keeps those uniforms until the effective sigma changes.

### Sampling contract

The original Gaussian assigns tap `i` weight `exp(-i² / (2σ²))` for `i = -24 … 24`. The paired kernel keeps tap 0 and groups taps `1,2` through `23,24` and their negatives. For adjacent taps of weights `w₀,w₁`, the pair has weight `W = w₀ + w₁`. Its interior position is `x₀ + w₁ / W` along the signed sampling direction. The center and paired weights share the original normalizer `1 + 2 ΣW`, accumulated on the CPU.

For output pixel `i`, interpolated UV times active extent divided by allocation extent gives `(i + 0.5) / allocation_extent`. Integer tap offsets therefore land at adjacent texel centers even when the active viewport occupies only part of scratch. The other axis is fixed for each pair. With `GL_LINEAR` and `GL_CLAMP_TO_EDGE`, the sampled value along the blur axis is affine over the interval between those centers. The original valid-region clamps either move the two coordinates inward within that interval or collapse both to the same coordinate. The paired shader mixes **the two clamped coordinates** with fraction `w₁ / W`. Evaluating the sampler there gives the same weighted sum in exact arithmetic. Clamping only the precombined position would give a different result when a fractional edge splits the pair. The argument applies to both passes and to the filled prefix produced by area reduction.

The direct pixel gate covers uniform fields, one-input-texel impulses, broad transitions and thin horizontal, vertical and diagonal geometry. It crosses all output edges, uses partial capture blocks and reuses larger scratch and cached backdrop images. Device sigmas of 0.5, 8, 18, 22, 24, 26, 32 and 48 cover the fixed material defaults, representative configurable widths and a narrow kernel. They are tested at blur factors 1, 2, 4 and 6, including the filtered factor-4 input. Adjustable material blur and output scale can produce intermediate effective sigmas, which obey the same sampling contract.

The comparison gate allows two RGBA8 codes per RGB channel, one code per pass for quantized sampling and storage. For unit-range FP16 RGB the limit is 0.003, about six binary16 steps near one, allowing precision loss from interpolation and storage in both passes. Exact arithmetic predicts zero error. The gate measures the combined effect of finite coordinate precision, hardware interpolation, summation order and two texture writes.

### Automated verification on the RX 6700 XT

The headless GLES2 gate compared 3,726,144 RGB channels per encoding. SDR errors are in 8-bit codes. FP16 errors are in linear units relative to SDR white.

| Capture | SDR max | SDR mean | FP16 max | FP16 mean |
|---|---:|---:|---:|---:|
| Reduced | 1 | 0.005152 | 0.000977 | 0.00002315 |
| Half | 1 | 0.009789 | 0.000977 | 0.00001715 |
| Full | 1 | 0.002411 | 0.000977 | 0.00003376 |
| Filtered | 1 | 0.003753 | 0.000977 | 0.00003722 |
| Reduced at scale 1.5 | 1 | 0.008382 | 0.000732 | 0.00002425 |

Shader regeneration and verification passed with unchanged SPIR-V. Both Debug builds, the GLES2, HDR, Vulkan and glass gates, and the Debug unit suite passed. The first unit invocation reported two failing subprocess steps. A rerun of the same suite completed successfully. The renderer gates skipped linear NV12 and P010 allocations unavailable on the host. The paired-selector runs passed 25 taskbar contrast cases, 10 incremental backdrop reconstruction cases across the four capture modes and Panorama's wallpaper and transition cases.

The headless benchmark smoke completed 16 full/filtered sessions with both kernels and both builds, including the autonomous menu workload. The final full-resolution smoke completed eight sessions and 48 workload rows. A controlled clock test covered 60, 120 and 164.958 Hz, including missed deadlines under overloaded IPC. The new presentation parser also matched the prior burst counts in all 48 traced BC4 hardware-feedback windows.

### Native benchmark

Run from an active text VT in this worktree with one fixed-refresh SDR output at scale 1. On the qualification host the RX 6700 XT is `/dev/dri/renderD128`. Use the matching render node if device enumeration changes.

#### Quick screening

```bash
WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 python3 tests/taskbar_backdrop_perf.py \
    --quick --build --out "zig-out/test-artifacts/bc6-quick-$(date +%Y%m%d-%H%M%S)"
```

Allow 12–14 minutes with cached Debug builds. The screen runs 16 sessions across full and filtered capture, original and paired kernels, both trial directions, and the regular and traced builds. Each session measures 12 seconds each of refresh-paced overlap, refresh-paced popup motion and autonomous menu animation, with a two-second motion warm-up per scene. Regular runs supply GPU timings. Traced runs supply hardware presentation cadence and peak tracked texture storage. Use these results to select the candidate for comprehensive qualification.

#### Full qualification matrix

```bash
WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 python3 tests/taskbar_backdrop_perf.py \
    --build --out "zig-out/test-artifacts/bc6-native-$(date +%Y%m%d-%H%M%S)"
```

The default matrix uses full and filtered capture to cover the owner's visual preference and the smaller Gaussian workload with area reduction. `--modes` can request any of the four capture paths. Each Debug build runs two original/paired forward/reverse comparisons per mode. Regular and frame-tracing builds have separate trial series. The runner starts and stops each private compositor session and records the binary hashes, output metadata, configuration and raw counters. The default 32 sessions each measure six 20-second intervals, plus motion warm-up, compositor start and fixture setup. Allow roughly 80–85 minutes, including cached builds.

- The 60 Hz overlap and popup workloads keep BC4's four-second round trip and scene geometry. The refresh-paced versions use output mode metadata and compute positions from elapsed schedule time. Both use monotonic absolute deadlines. Each delivered input records its deadline, dispatch and acknowledgement, and the summary records requested, delivered, skipped and late updates, half-period dispatch delays, round trips longer than one period and IPC p95. BC6 enables animations for the additional menu measurement and settles the scene before the timed motion intervals.
- The autonomous workload triggers Start menu opening and closing at one-second intervals. The compositor schedules frames during each transition. The trace summary counts intervals and missed refreshes within animation bursts, excluding deliberate gaps between bursts.
- Regular-build rows report GPU and CPU frame p50/p95/p99 and sample counts. Traced rows report hardware-clock vsync interval p50/p95/p99, cadence and missed refreshes, plus tracked peak scene texture bytes and allocation attempts after warm-up. Both report output commits, reblurs, idle results and dropped GPU queries. `paired.csv` summarizes paired-minus-original deltas within the same mode, build, repeat, direction and workload.
- A skipped input or an acknowledgement past the next deadline flags an input-limited trial. Dispatch delay and IPC round-trip duration help locate the limit. Compare that evidence with hardware presentation separately. A presentation gap at 60 Hz on a faster output can be expected. At output rate, input and vblank phase can still cause coalescing with every input acknowledged on time. Use the autonomous workload to check presentation through compositor-driven transitions without frame-paced IPC.

### Accepted native evidence

The owner confirmed that the original and paired GLES2 Gaussian results were visually identical and preferred the full-resolution capture. Pairing reduced texture lookups from 49 to 25 per pass. Native GLES2 screening reported 16–26% GPU execution time savings on full-resolution workloads. Continuous overlap motion sustained the physical 164.958 Hz refresh rate. The owner accepted the screen and visual qualification and selected full-resolution capture with the paired Gaussian for BC5.

## BC7 — Final qualification

Complete suspended D3.6d and D3.6e against selected production capture. Run all unit, renderer and taskbar integration tests, shader verification and native visual tests. ReleaseSafe qualification before PR.

## Scope

No temporal history, hysteresis, sentinel sampling, semantic border detection, production CPU readback or unrelated material changes. Do not replace Gaussian unless filtered capture fails. Preserve existing damage/cache behavior and five-point median.

Execution runs BC1 through BC4, then BC6 and the owner's candidate selection, then BC5.1 through BC5.6. BC7 follows owner acceptance of BC5.
