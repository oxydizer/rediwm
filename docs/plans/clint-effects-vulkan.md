# Clint special effects: one scene composition, measured Vulkan overlap

Status: proposed design, not an implementation or merge authorization.
Source audit: Clint hardware candidate `ddc2453d0194b9940ebaa551b42a761ae5c68c9f` (2026-12-31). Rebase implementation on the qualified integration head, not on an old proof branch. Keep Classic behavior and the current renderer defaults intact.

## 1. Goal and non-goals

Port Classic's effects without importing its wlroots scene ownership into Clint or reimplementing effect policy twice. In the ordinary SDR case, rasterize the visible scene once into the output image. Use GPU-parallel vertex/fragment work to apply effects as part of that rasterization. Draw additional transparent effect geometry in the same scene pass in correct order. Independent compute and transfer work may overlap composition when measured beneficial. Do not mandate a single literal Vulkan render pass for effects that must read previously composed pixels, or for HDR encoding. Aim for one presentation and no avoidable full-scene copy or CPU readback per output frame. This does not mean one draw call or one queue on all devices.

The priority is responsive dragging, accurate frame delivery and immediate cursor input, not maximum GPU occupancy or prettier benchmark numbers. No extra frame of buffering/latency merely to manufacture overlap. Do not couple this work to the unresolved direct-scanout or tearing changes. Keep GLES as the known-good reference and Pixman as a safe fallback. Do not require a newer Vulkan version or optional queue capability to keep the existing renderer working.

## 2. Audit and extraction map

| Classic source | What to share | Clint owner / renderer approach |
| --- | --- | --- |
| `src/config/effects.zig`, existing compositor animation options, UI animation clock | Presets, enablement, quality, reduced-motion, duration, cancellation rules | Shared policy; no duplicate config schema, controls or user-visible semantics |
| `src/effects/ribbon.zig`, `border.zig`, `resize_follow.zig`, `resize_mesh.zig`, `minimize_mesh.zig` | Geometry, bounds, mesh parameters and existing tests | Native effect leaf/draw adapter; shared ribbon shaders, not CPU-rasterized overlay bitmaps |
| `window_move.zig`, `window_resize.zig`, `window_minimize.zig`, `ribbon_scene.zig` | Move/resize/minimize trigger logic and appearance; existing numerical algorithms | Separate Classic and Clint host adapters for stable identities, leases, snapshots, damage and frame pacing. No `Toplevel`, `Server`, wlroots node or renderer dependency in shared pure modules |
| `window_motion.zig`, `scroll_liquid.zig`, `ghost_trails.zig`, `move_smoke.zig`, `close_smoke.zig`, `smoke.zig` | Cloth/liquid dynamics and motion timing, procedural effect parameters, previous-sample rules | Logical window state advances once, per affected head projects immutable effect data. Shader modes apply deformation/smoke in the actual window draw; trails/close effects use bounded, input-transparent retained content only when needed |
| `laser.zig`, `laser_focus.zig`, `laser_scene.zig`, `material_scene.zig`, `popup_material.zig` | Projection geometry, focus/preview/popup timing and material policy | Shell effect adapter, same ordering, clip and theme. Input immediately available once the popup opens, irrespective of animation |
| `crt.zig`, `desktop_cube.zig`, `snapshot.zig`, wallpaper effects | Transition state, scene snapshot lifetime and masks | Later port, only after common draw contract and lifecycle are proven; transition effects cannot delay actual shutdown, layout or lock/capture invariants |

Some effects are already native/shared (rounded frame, opacity/dim, backdrop blur, strip glide, shell projections and window motion policies where present). Verify each feature before adding code. Audit all config toggles and existing Classic tests; avoid porting unsupported or redundant code just to count files.

Clint already has per-head clipped draw records (`scene_view`, `scene_draw` in `src/native/server.h`) and native scene resolution. `native_vulkan_draw.zig::Frame.bindDraw` populates the shared Shaped shader's uniforms for opacity, dim, geometry, clip, sector and color conversion, while `native_gles.zig::paint` binds the corresponding GLES uniforms. `src/shaders/shaped.vert.glsl` and `shaped.frag.glsl` already include liquid/smoke paths; `ribbon.vert.glsl`/`ribbon.frag.glsl` and their SPIR-V families already exist for Classic. Verify feature flags, uniform layouts, premultiplied alpha and coordinate transforms against known-good Classic. Add only native transport/state and the missing shader inputs/pipeline variants; do not fork shader code.

## 3. Minimal native effect contract

Use the existing scene collection rather than build a second scene graph. Add a bounded tagged render intent for active effects (window/head identity + lifecycle generation, logical effect parameters, draw order, source image/mesh lease, damage bounds). This is immutable for one submitted frame. Ordinary layers have no allocation or extra work when effects are off. Prefer existing typed Zig structs and shared shader ABI; a thin C ABI record is fine if required. No generic plugin/render-graph framework.

The compositor loop owns input, window layout, hit testing and effect lifecycle. Sample state once per logical animation tick per effect/window, not once on every head or pointer event. Use elapsed monotonic time and the head's existing frame scheduler. Advance only on affected heads, cope with mixed refresh, output crossing and hotplug. Coalesce movement, preserve final pointer/window position and existing immediate resize/overlay paths. Effect visuals are input-transparent; do not feed a deformed frame back into collision policy or logical pointer geometry unless Classic already intentionally does so. Only host adapters know scene placement. Use old and new visual bounds (including blur/glow/trail extent) in damage and widen cull bounds before resolving occlusion.

Stable lifetime: create on valid map/move/resize/minimize/open/close actions. Clear on unmap, hidden/minimized transition as appropriate, workspace/output/scale changes, configuration, reduced motion, capture suspension, lock, greeter and renderer failure. Snap logical state immediately; animations may outlive it only via bounded retained snapshots. GPU release is tied to the actual completion of every reader; do not reuse a buffer or descriptor while in flight. No client protocol callbacks or captures should be driven by passive effect snapshots.

## 4. One scene rasterization with explicit dependencies

```
   update shared effect state / scene projection
                  |
   freeze per-head draws and resource leases
                  |
    optional independent GPU preparation / uploads
                  |
   render ordered scene (window + shade + effect geometry)
        |  only when needed: backdrop region copy -> blur -> resume
        |  only when needed: linear HDR -> output encode
                  |
   publish existing DMA-BUF sync-file fence -> KMS presentation
                  |
   retire resource leases on actual completion
```

**In the scene pass:** attach effect parameters to leaf draws so the existing shaped vertex/fragment pipeline produces color, grading, shape, opacity, procedural smoke and deformation together. Ribbons, trails and glow that sit over/under other layers are separate draws but part of the same ordered render scope. Use shared shader variants/Pipeline cache, lazily prepare or prewarm bounded variants outside the critical frame path. Preserve painter order, premultiplied alpha, rounded clip and source crop. Use a standalone draw for an effect only if it cannot be folded into the window draw without changing pixels.

**Dependencies:** backdrop blur samples earlier scene content including neighboring pixels. `Frame.drawScene` already ends a segment before `takeBlur`, copies the valid region, performs horizontal/vertical blur then resumes. Keep that dependency; do not read and write an overlapping attachment without an explicitly supported feedback arrangement. Same-pixel input attachments do not solve arbitrary neighborhood convolution. HDR uses FP16 scene color followed by encode; keep correct linear blending and output conversion. Use the smallest needed intermediate regions and merge only genuinely independent work. Do not fake a one-pass result by silently dropping blur, changing stacking, quantizing HDR or sampling stale pixels.

## 5. Vulkan parallelism in increasing order of risk

Current code requests a single graphics queue (`native_vulkan.zig::selectDevice/createQueue`), allocates one primary command buffer and completion fence, waits in `native_vulkan_draw.zig::compose`, and submits one buffer using `native_vulkan_dma.zig::submit`. Its direct target path exports a sync FD to KMS; readback waits for completion. Existing waits and imports are correctness boundaries, not an invitation to remove them.

1. **Single-queue baseline:** shader SIMD parallelism already handles vertex/fragment work in parallel. Port effect visuals on the current queue; no new submissions or temporary full-frame targets for independent effects. Start with CPU generation of small meshes where it is cheaper. Profile CPU record, uploads, GPU and fence waits. Use pre-sized reusable scratch and uniform blocks; make effect-off overhead negligible. Do not allocate or compile pipelines on every frame.
2. **Resource reuse:** if the wait gates latency, add a small bounded per-frame context ring (command buffer, transient descriptor/staging/effect buffers, completion receipt) only when actual lifetime and KMS buffer admission permit. Keep newest eligible scene, no queue buildup, and do not let the cursor wait behind effects. Existing direct target and explicit client sync remain authoritative; keep exported binary sync-file semaphores for external presentation.
3. **GPU preparation experiment:** only if mesh generation, particle updates or a regional filter is demonstrably expensive, generate the bounded vertex/instance data or effect tiles in compute before the necessary draw. Use a single queue compute dispatch plus a narrow compute/storage-write -> vertex-input/indirect/fragment-read dependency first. Compare against CPU baseline; avoid GPU round-trips. A procedural effect which is cheaper in the current shader needs no compute shader. Verify device graphics+compute capability before enabling.
4. **Optional async compute:** query queue families, counts and feature support (timeline semaphores core 1.2 or enabled extension; synchronization2 if available). An additional VkQueue is not proof of independent hardware; even a real compute engine may compete for the same graphics cores and memory bandwidth, particularly on an iGPU. Schedule only independent preparation ahead of the graphics dependency, while the CPU records or GPU processes truly independent work. Use a narrow producer/consumer synchronization, explicit ownership transfer for exclusive resources on different families, and timeline counters internally. At the actual graphics boundary, wait only for the data consumed. Same-frame dependencies cannot be parallelized by renaming a queue. Prefer no extra frame latency; do not split the scene into duplicate raster passes just to demonstrate concurrency. Single-queue path must remain functional.
5. **Transfer experiment:** separate upload queue only if measured wl_shm uploads are the bottleneck and appropriate resource ownership/format/sync can be honored. Reuse DMA-BUF imports, keep immutable source generations alive, avoid copies. Do not add queue-family handoffs per tiny draw when they cost more than the upload. Return to the baseline when unsupported or slower.

No secondary-command-buffer CPU threading before recording is a measured bottleneck. No global device wait in the steady-state interactive path. Never reset an in-flight pool, staging buffer, descriptor or semaphore. Handle submit/renderer failure predictably and release captures/leases only on trustworthy completion.

References (primary):
- [Vulkan queues](https://docs.vulkan.org/guide/latest/queues.html)
- [Synchronization examples](https://docs.vulkan.org/guide/latest/synchronization_examples.html)
- [Timeline semaphore sample](https://docs.vulkan.org/samples/latest/samples/extensions/timeline_semaphore/README.html)
- [Render-pass specification](https://docs.vulkan.org/spec/latest/chapters/renderpass.html)

## 6. Implementation portions (separate narrow commits, no overlap)

A. **Design/coverage:** inventory Classic vs current qualified Clint, shader contracts, existing geometry tests, identify actual Vulkan/GLES/Pixman draw differences, no new rendering behavior. Establish baseline metrics and a deterministic scene/effect record with actual pixels as oracle.
B. **First vertical slice, move glow:** extract/reuse pure ribbon/perimeter math and shared config; native stable effect leaf and same-pass GPU ribbon draw in GLES and Vulkan, policy parity and safe Pixman fallback. Verify no clipped corners, correct damage, no trails the owner previously disliked, reduced motion etc. No queue changes yet.
C. **Resize + minimize:** shared meshes and follow timing; no synchronous readback, minimize snapshot retained as needed; preserve paired resize performance and overlay/direct scanout gates. Focused red-before-green geometry and linked pixel test for each.
D. **Motion/cloth/liquid/smoke and ghost trails:** pass existing shaped parameters and evaluate within the current scene draw, keep mesh/particle allocation bounded. Add one effect family at a time, avoid resizing the world or duplicate simulation per head.
E. **Projection/popup/field effects:** reuse common beam and material math, align timing and usability, do not delay click delivery. Finish remaining CRT/cube/wallpaper effects as separate portions once base parity and renderer capability are established.
F. **Optional performance experiment after parity (not mandatory):** compare current single queue, in-queue compute, async compute and optionally transfer. Only keep an optimization if same pixels, same frame/seat semantics and actual timing improvement. Do not bundle unqualified experiments with routine effect parity.

Slot ownership: Claude/Astra receive one bounded portion on exact base, one focused regression and one linked run (at most one corrective rerun with reason), publish checkpoint. Dot integrates and runs standard CI on exact head. No CI marathons, independent testing before merge. No coding assignment until owner approves plan and qualified base.

## 7. Acceptance and benchmark matrix

Functional: identical effect definitions and controls in Classic and Clint; compare fixed animation time, same seed/geometry/scene on GLES, Vulkan and software where supported, bounded pixel tolerance documented (linear HDR and alpha must be compared correctly). 100%/125% fractional scale first, then mixed 60/144+ Hz, VRR, multiple heads, different transforms, window close/unmap/resize, menu open, reduced motion, lock/unlock and capture. Missing shader/optional feature or renderer failure must result in ordinary correct composition, not frozen or partially transparent protected content. Off-state direct scanout remains eligible; active effects that alter actual pixels veto bypass/overlay only as needed. No security/capture changes or forced GPU test if system is unstable.

Measure same seeded workload, same display resolution/refresh, drivers, power profile and exact pixel semantics. Use Craptop AMD Renoir (low-powered iGPU) first and Radeon RX 6700 XT desktop for optional queue experiment. Baselines: effects off idle, single-window move, high-frequency paired seam resize, several translucent windows, multiple simultaneous effects/popups and fullscreen unaffected. Compare existing GLES, existing Vulkan baseline, Vulkan single-pass effect draw, and only then optional compute/transfer. Record measured CPU per frame/input event, command recording, GPU timestamps per stage and total, submit-to-complete, p50/p95/p99 request-to-frame-ready/actual presented timestamps, missed vblanks and latency, resource allocations/bytes, import/upload/readback count, pass/submit counts. Compare visual result, not just fps or utilization.

Pass gates: no regression to the hardware-confirmed smooth seam/cursor path with effects off; no added steady-state frame latency; no wrong draw order, reveal, stale snapshot or fence reuse; no unnecessary full-screen intermediate copy for independent effects. Async path is opt-in until it beats single-queue on measured p95/p99 deadlines and does not increase missed vblanks or input latency on target hardware. Revert or disable it on devices where parallelism adds overhead.

The simplest correct path that meets these gates wins.
