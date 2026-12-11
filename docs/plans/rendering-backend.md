# Plan: choosing the rendering backend (Vulkan beside GLES2)

**Implementation status, 2026-12-12.** Vulkan is available as an experimental
backend in Settings → Displays → Graphics & Rendering. The saved choice takes
effect at the next sign-in. Automatic selects GLES2. Driver qualification
for Automatic and for hardware cursors on HDR outputs is recorded in
[`src/vk/policy.c`](../../src/vk/policy.c). Physical qualification is pending for both capabilities.

## Implementation and qualification

* **December 12 recovery checks.** With a desktop output expected on an
  active seat, the first Vulkan frame has six seconds to become visible.
  A failed output backs off independently. Injecting a permanent first
  frame failure produced nine attempts before GLES2 recovery. With a
  second working display the compositor stayed on Vulkan. A rejected
  modeset, an accepted frame without presentation, a disabled second
  display and lock-preserving fallback are covered by
  [renderer tests](../../tests/rendering_backend.py) and
  [supervisor tests](../../tests/rediwm_session.py).
* On Intel Iris Xe (Mesa 26.3.1) and NVIDIA RTX 3070 Ti Laptop (620.85.02),
  the [two-output test](../../tests/vulkan_lifetime.py) held one reader's
  completion pending and verified that the spanning client could only
  reuse its buffer after both reads. The headless
  [display probe](../../tests/vulkan_drm.py) checked fullscreen DMA-BUF
  scanout, composited pixel reads, resumed scanout, windowed composition
  and blank/wake. The [physical run](../../TESTING.md#vulkan-buffer-lifetime-and-physical-outputs)
  still needs hardware timestamps, zero-copy feedback, cursor observations
  and reconnect on a real connector. Keep the qualification table empty
  until the corresponding physical and cost evidence is recorded.
* On Intel, two pre-change Debug runs of [the capture workload](../../tests/scene_baseline.py)
  at `1aa00994` matched each other. Updated Vulkan and GLES2 each matched
  all 16 regions on every RGB channel outside the taskbar mask. These
  runs used a temporary `camera_zoom_min = 0.25` so the workload could
  visit its 55% zoom step. The default minimum is now 60%.
* The two backends share shader sources, std140 draw data, geometry, clipping,
  redirect ordering and effect parameters. GLES2 keeps lazy programs and
  uploads changed parameters. Vulkan owns its images, descriptors, pipelines
  and submissions. Completed fences release texture and buffer references
  through the display event loop. [Shared pass](../../src/scene_pass_draw.c),
  [Vulkan backend](../../src/vk/device.c)
* **D7a** uses the flake's glslang for CI byte comparisons. The local compiler
  and pinned package both report 16.6.0. Regeneration compiles 21 GLES
  program variants, validates 26 Vulkan modules and checks their reflected
  offsets against the C layout. **D9** enables Vulkan in the shell and Nix
  wlroots recipes. A system build can use `-Dvulkan=false`. **D10** flushes
  wlroots' pending upload commands through a scratch pass when an uploaded
  texture is sampled. [Shader tools](../../tools/scene_shaders.py),
  [frame submission](../../src/vk/frame.c)
* Intel ANV and NVIDIA 620 passed the headless hardware pixel suite, including
  all six NV12 matrix/range combinations, explicit acquire/release, damage,
  FP16 composition, PQ encoding, Panorama and Cover Flow. On Intel, a real
  mpv Vulkan client playing HDR10 bars matched the colour references on both
  headless composition paths. The linear P010
  fixture did not yield a usable texture on these two drivers. The private
  wlroots 0.20.2 build includes the native attachment-load dependency fix
  found with Khronos synchronization validation. A lavapipe-only ICD on this
  DRM configuration exercised the GLES2 fallback.
* On Intel, two baseline runs agreed in all 16 deterministic capture regions.
  The extracted GLES2 pass and the optimized Vulkan pass both matched those
  regions at zero tolerance, across scale 1, scale 1.5 and mixed outputs.
  The existing harness masks the changing taskbar. [Workload and comparison
  rules](../../tests/scene_baseline.py)

The following measurements are from four-second scale-1 workloads on the
Intel render node in ReleaseSafe. Process CPU and RSS come from the clean
runs. Frame CPU and GPU timestamps come from separate instrumented runs.

| Workload | Backend | Process CPU | RSS | Mean frame CPU | Mean GPU interval |
|---|---|---:|---:|---:|---:|
| Spinner behind glass | GLES2 | 8.72% | 99.1 MiB | 0.728 ms | 0.125 ms |
| Spinner behind glass | Vulkan | 9.71% | 89.0 MiB | 0.460 ms | 0.444 ms |
| Resize | GLES2 | 14.29% | 99.3 MiB | 0.807 ms | 0.271 ms |
| Resize | Vulkan | 8.06% | 89.3 MiB | 0.678 ms | 0.776 ms |

Five shared-cache launches had median first presentation at 82.9 ms on
GLES2 and 71.7 ms on Vulkan. Three cold-cache Vulkan launches had a median
of 118.4 ms. CPU cost varies with the workload, and the GPU interval
includes time between the queued timestamps. Qualification still needs
physical DRM presentation and HDR cursor colour checks. The available
eDP panel advertises no HDR metadata. HDR uses the software cursor, including
for custom SDR white and night light. [Startup benchmark](../../tests/startup_perf.py)

## Original design and investigation

The request: Settings → Displays gets a **Graphics & Rendering** card with a
**Rendering backend** choice:

* **Automatic** (default, recommended): "Select the best supported renderer."
* **Vulkan**: "Modern rendering with HDR support." (shipped as "Modern
  graphics interface for current hardware.", D2)
* **OpenGL ES 2.0**: "Compatibility with older graphics hardware."

## The short version

* **The setting is small.** It is a config key, the renderer chosen at
  startup, a fallback when Vulkan fails, a card and IPC: a few hundred lines.
* **Vulkan needs a second backend for our pass, not a second pass.** The output
  pass is our own GLES2 code, and wlroots' Vulkan renderer gives us only a
  device, a queue family and each texture's `VkImage`.
  * The investigation found the **shader logic shareable**: every program we
    have compiles to valid Vulkan SPIR-V from the same source, with a
    four-line prelude.
  * Much of the **per-draw calculation is renderer-neutral** but sits
    interleaved with GL calls.
  * Keep one output pass with shared draw calculations and shaders. Each
    backend owns its targets, texture imports and synchronization. Do the
    extraction on GLES2 first, where the output must stay byte-identical.
* **This reverses a decision.** On 2026-11-24 the HDR plan dropped Vulkan,
  "not even as an opt-in renderer". HDR has since shipped in the GLES2 pass
  (d7d2cfeb … e6f10772). That makes "with HDR support" the wrong thing to say
  about Vulkan here (D2).

## Decided (2026-12-01)

* **D1:** Stage 0 first: the Vulkan interop spike and the sharing refactor.
  We commit to a Vulkan backend only after it.
* **D3:** a change applies at the next sign-in.
* **D4:** the card uses a radio list where each option has a description, a
  new `ui/widgets/` control.
* **D5:** the greeter always runs GLES2.
* **D6:** the card ships only once an experimental Vulkan works (Stage 3).
* **Automatic means GLES2** until Vulkan passes the parity and cost gate
  (Stage 5).
* **D2 (wording):**
  * Vulkan: "Modern graphics interface for current hardware." No HDR claim,
    since HDR works on both.
  * OpenGL ES 2.0 keeps "Compatibility with older graphics hardware."
* **D7 (where SPIR-V comes from):** the GLSL is the source of truth, and the
  compiled SPIR-V is committed beside it. A regeneration script needs
  glslang, and CI checks that the committed binaries are current. Users and
  packagers build without glslang. See "Shader binaries".
* **D8:** the uniform layout is an explicit std140 block generated from one
  X-macro list per program, with C `static_assert`s on the offsets.

## Baseline at `85b4fa84`

* `server/setup.zig:55` creates the renderer with `wlr.Renderer.autocreate`.
  At `:64` startup refuses any renderer but GLES2, the renderer policy decided
  on 2026-10-09 in the scene-graph plan. The config loads only afterwards
  (`:96`), so no config key can choose the renderer.
* There is one renderer per process, chosen at startup. Switching it means
  restarting the compositor, which closes every app.
* **The public pass boundary still fits.** Output traversal, damage, pane
  geometry and card draw order live above [scene_pass.h](../../src/scene_pass.h).
  The header now takes a pane sample rectangle and has card begin, end and
  release operations. Panorama caches a wallpaper blur through the existing
  backdrop path. Cover Flow reuses the pane shader and composes successive
  cards into one texture sized for the largest card. The draw clamps sampling
  to the part written for the current card. Both backends need those semantics.
* The cleanup named and checked the program bits in
  [scene_pass_internal.h](../../src/scene_pass_internal.h). They track which
  GLES programs have received the target size. Validation, parameter packing
  and redirect state are still mixed with GL calls in the pass, and the shaders
  are still C strings. GPU timing and the protocol's YCbCr capability check
  also call GLES directly. Startup and IPC each identify the renderer.
* **The programs:**
  * One shaped program covers texture, colour, shadow and backdrop draws.
    Variants are `#define`d in front of it: `POLY`, `LINEAR`, `CLIENT_COLOR`
    and an external sampler, up to 16 builds.
  * The others are the blur, the pane, the ribbon (plus its linear twin) and
    the encode.
  * Today they compile at run time, so a GLSL error first shows up on a
    user's machine.
* **CPU references already mirror the GLSL.** `rediwm_sd_polygon`
  (`scene_graph.h:129`) and `chrome.shadowCoverage` compute the same shapes
  and shadows. `scene_pass_test_shapes.c` and `scene_pass_test_shading.c`
  check the GPU against them.
* **wlroots' public Vulkan API** (`wlr/render/vulkan.h`, 0.20) has getters for
  the instance, physical device, device and queue family, plus
  `wlr_vk_texture_get_image_attribs` (image, layout, format). It doesn't
  expose render-target import, its command buffers, its YCbCr samplers or
  when texture uploads are submitted.
* **Displays page:** `sections/display.zig` is 679 lines. The cards are
  assembled in `control_center/tree.zig:217`. Night light and tearing
  (`[compositor] allow_tearing`) are the global settings already on the page.
* **GPU reset isn't handled** in either path.

## Sharing between the passes (investigated 2026-12-01)

**The method.** A scratch program included the four pass files and wrote out
12 shader sources: the shaped program (base, `POLY`, and
`LINEAR`+`CLIENT_COLOR`+`POLY`), blur, pane, ribbon and encode, vertex and
fragment. Each was compiled with
`glslangValidator -V -R --auto-map-locations --auto-map-bindings` and checked
with `spirv-val --target-env vulkan1.1`.

**The result: all 12 compile and validate.** The only change needed was a
prelude and one renamed name:

* vertex: `#version 450`, `#define attribute in`, `#define varying out`;
* fragment: `#version 450`, `#define varying in`, `#define texture2D texture`,
  and one `out vec4`;
* `gl_FragColor` renamed in the source. The GLES prelude can map it back,
  since `gl_` names can't be macros.

All the shape, polygon, sector, shadow, glow, dim, PQ, blur, pane and flame
code in the December 1 sample compiled. On December 5 the current pane/card
vertex and fragment sources also linked as GLSL ES 1.00 and, with the spike
prelude and output rename, as Vulkan shaders. Both SPIR-V stages passed
`spirv-val --target-env vulkan1.1` with glslang 16.6.0 used for compilation.
The current GLES2 scene-pass and HDR fixtures also passed on Intel, including
pane strokes and card reflections. The Panorama, switcher and scrolling
Cover Flow integration cases passed on the same GPU. Vulkan pixel parity
for these effects belongs to Stage 3.

**Differences the compiler doesn't report:**

* **The ribbon loses derivative filtering.** Its `#ifdef
  GL_OES_standard_derivatives` is false under Vulkan, so the filaments take
  the unfiltered branch (no `OpDPdx` in the SPIR-V). The shared source needs
  `|| defined(VULKAN)`; glslang defines `VULKAN`, which was checked.
* **Precision:**
  * The default precision is highp under Vulkan.
  * An explicit `mediump` becomes `RelaxedPrecision`: 15 decorations in the
    ribbon, from `mode` and `fade`. The colour math has none.
  * This is no worse than GLES, but keep PQ and colour code free of explicit
    `mediump` in both.
* **Layout:**
  * `-R` gathers loose uniforms into one std140 block whose order glslang
    picks, and the order differs per variant.
  * std140 pads every `vec2` array element to 16 bytes, so `poly[17]` takes
    272 bytes and the shaped `POLY` block 560.
  * That is more than the 128 bytes of push constants Vulkan guarantees, so
    each draw's uniforms go in a dynamic uniform buffer.
* **External samplers have no Vulkan counterpart.** Vulkan uses a YCbCr
  sampler conversion baked into the pipeline, so that variant dimension
  disappears there and per-format pipelines appear instead.
* **Coordinates:** both APIs put clip y = −1 at buffer row 0 when drawing to
  an image, which is how our shaders already address rows, so no flips are
  expected. To confirm in 0a.

**The proposed architecture:**

```
scene_pass.h                 public API, unchanged
scene_pass_front*.c          shared: validation, variant keys, per-draw parameter
                             blocks, geometry (UV transforms, shadow padding,
                             backdrop sizes and sampling limits, redirected
                             scissors, sector/polygon packing), and the order
                             rules (backdrop, pane, linear, encode, failure)
scene_pass_backend.h         small vtable: begin target, draw(variant, blend,
                             params, textures, scissors), offscreen begin/end,
                             blur, encode, submit(sync)
shaders/*.glsl               shared bodies; per-API prelude; the variant list
shaders/spirv/               committed SPIR-V and its manifest (D7)
scene_pass_gl*.c             today's GL code, minus what moved to the front
scene_pass_vk*.c             the new backend
```

* **Uniforms come from one list (D8).** An X-macro list of
  (type, name, count) per program generates:
  * the C parameter struct, std140-aligned, with `static_assert`s on the
    offsets;
  * GLES's loose `uniform` lines and location lookups, replacing the 35
    hand-written `glGetUniformLocation`s;
  * Vulkan's explicit `layout(std140) uniform` block.
* **The GLES backend uploads only fields that changed** since that program
  last drew, as `apply_dim` does today, so per-frame GL calls should drop,
  not grow. The cost gate checks it.
* **Tests compare each backend with the CPU references**
  (`rediwm_sd_polygon`, `shadowCoverage`), not with each other. That avoids an
  llvmpipe-versus-lavapipe tolerance for anything those references cover.
  Parameter code becomes testable without a GPU.
* **The standalone gain, with or without Vulkan:** the regeneration script and
  CI compile every GLES variant too, so a GLSL error no longer first shows up
  on a user's machine. The front half also gets unit tests. For example, the blur's 49
  `exp()` per fragment could become weights computed once on the CPU, which is
  worth measuring since re-blur is glass's per-frame cost.
* **What still has to be written per backend:** resources (images,
  framebuffers or render passes, scratch), pipelines, uniform delivery,
  binding textures, scissors, offscreen targets, sync, timing and YUV import.
  In Vulkan this is the bulk of the work (dmabuf import, barriers,
  descriptors), but it rarely changes when an effect is added.

**A new effect then costs** shared GLSL, a front entry and one line per
backend in the uniform list. It no longer has to be written twice.

## Shader binaries (D7)

* **Source of truth:** `src/shaders/`: the `.glsl` bodies, one prelude per API
  and the variant list (program × `POLY` × `LINEAR` × `CLIENT_COLOR`, and for
  GLES the external sampler).
* **Committed beside it:** `src/shaders/spirv/<variant>.spv` and a
  `manifest`. Each manifest line gives the variant, the SHA-256 of its
  assembled Vulkan source (prelude, defines and body) and the glslang version
  that compiled it. `.gitattributes` marks `*.spv binary`. All variants
  together come to a few hundred KiB; the 12 from the experiment were 100 KiB.
* **`scripts/shaders.sh regen`** needs `glslangValidator` and `spirv-val`. It
  assembles each variant, compiles it for Vulkan, validates it
  (`spirv-val --target-env vulkan1.1`), and writes the `.spv` and the manifest.
  It also compiles each GLES variant with glslang's ES 1.00 front end, so GLES
  mistakes are caught here too. **`check`** regenerates into a temporary
  directory and compares bytes.
* **`zig build` never runs glslang.** The GLES backend embeds the assembled
  GLSL text, and the Vulkan backend embeds the committed `.spv`.
* **`zig build test` catches stale binaries without glslang.** It re-hashes
  every assembled Vulkan source and fails on a manifest mismatch with
  "shaders changed: run scripts/shaders.sh regen". Editing GLSL without
  regenerating fails locally, before CI.
* **CI** gains a step in `nix.yml` (or a flake check): `scripts/shaders.sh
  check` with nixpkgs' glslang, pinned by `flake.lock`. That verifies the
  committed binaries are exactly what the sources produce, so no unreviewed
  bytes slip in.
* **Packagers who rebuild everything from source** get
  `-Dshaders=regenerate`, which runs glslang at build time instead of using
  the committed files.
* **Compiler versions:** glslang writes its version into the SPIR-V header
  (`0x0008000b` from 16.6 here). Output was byte-identical across two runs
  with the same version, but differs between versions. The development
  machine has Arch's glslang and no Nix, while CI uses nixpkgs'. A byte check
  therefore needs a rule for whose compiler counts (D7a).

## What the user sees

```
Graphics & Rendering
  Rendering backend
  (●) Automatic                                        Recommended
      Select the best supported renderer.
  ( ) Vulkan                                           Experimental
      Modern graphics interface for current hardware.
  ( ) OpenGL ES 2.0
      Compatibility with older graphics hardware.
  In use: OpenGL ES 2.0. Changes apply the next time you sign in.
```

* **Pending change:** "In use: OpenGL ES 2.0. Vulkan starts the next time you
  sign in."
* **Vulkan unavailable** (no Vulkan renderer in wlroots, no device, or built
  without the backend): the row is disabled with "Not available on this
  system".
* **After a fallback:** "Vulkan didn't start, so OpenGL ES 2.0 is in use."
  The user also gets one notification.
* Apps and games pick their own graphics API, so they are unaffected.
* **Search entry:** "Rendering backend", keywords "vulkan opengl gles gpu
  renderer graphics".

## Config, startup and fallback

* **Config key:** `[compositor] renderer = "auto" | "vulkan" | "gles2"`,
  default `"auto"`, handled like `allow_tearing`.
* **Precedence:** a `WLR_RENDERER` in the environment beats the config, which
  beats Automatic. Automatic means GLES2.
* **`setup.zig`:**
  * Load the config before creating the backend and renderer.
  * For Vulkan, set `WLR_RENDERER=vulkan` for `autocreate`, so device choice
    stays wlroots'. If it fails, log it, retry with GLES2 and record the
    fallback.
  * The GLES2-only refusal becomes "a renderer we have a backend for".
* **Vulkan loader:** keep NVIDIA's Vulkan driver unloaded where
  `gl_vendor.zig` proves there's no NVIDIA GPU. Which loader variable does
  this is checked in 0a.
* **Crash fallback:** if a Vulkan session crashes or dies before it is ready,
  `session/supervisor.zig` restarts it with `WLR_RENDERER=gles2` and queues
  `renderer-fallback` on `REDIWM_SESSION_FD`, the way it queues `lock`. Lock
  first, as now.
* **IPC:** `getRendererName` gains `"vulkan"`. The status reply reports
  `renderer`, `renderer_setting` and `renderer_fallback`, and `rediwm-msg`
  prints them.

## Planned stages

**Stage 0a: Vulkan interop spike, throwaway.** Run it on lavapipe and this
machine's i915 (ANV). Using only the public API, draw a wlroots Vulkan client
texture into an imported dmabuf target with the shaped pipeline built from
the shared source. It should answer:

* (a) Does it work without patching wlroots (we build against system
  wlroots)?
* (b) When are wlroots' texture uploads submitted, and in what image layouts?
* (c) Can YUV client buffers be sampled without wlroots' private conversion
  objects?
* (d) Which distributions' wlroots builds include the Vulkan renderer
  (Arch, Debian/Ubuntu, Fedora, Artix/CachyOS, FreeBSD)?
* (e) How do we filter Vulkan drivers (ICDs)?
* (f) What do idle RSS and startup time cost compared with GLES2?
* (g) Are rows the same way up, as expected?

**Stage 0a results (2026-12-01): (a) holds, with caveats.** The spike is in
`spikes/vulkan/` on branch `spike/vulkan-interop` (worktree
`~/Projects/rediwm-vulkan-spike`); its README has the details. It ran on
wlroots 0.20.2, with Intel ANV and NVIDIA 620, and every gate passed on both:

* a target dmabuf imported as our own attachment (compressed tiled and
  LINEAR);
* the shaped GLSL from `scene_pass.c` drawing corners, ring and body;
* shm, GL-client dmabuf and NV12 textures, the last through our own YCbCr
  conversion;
* buffer rows the same way up as in GLES2 (g);
* wlroots reading our output back.

The cost is a dependence on wlroots internals in four places:

* **shm uploads wait for wlroots' own pass.** wlroots submits them in a
  private stage command buffer only from its own pass, so our pass saw zeros
  without help. One empty wlroots pass per frame fixes it, at 0.01–0.03 ms of
  CPU.
* **The public layout is wrong for shm textures.** The attributes say
  `GENERAL`, but the real layout is `SHADER_READ_ONLY_OPTIMAL`.
* **Dmabuf clients need work wlroots does only privately:** the foreign-queue
  barriers and the implicit-fence wait, which we must repeat.
* **Texture lifetime follows wlroots' command buffers, not ours.** Our backend
  must hold buffer locks until our fence signals.

The gates must run on every wlroots bump.

Other findings:

* **wlroots calls its Vulkan renderer experimental**, in its own log.
* **The implicit modifier is refused.** Vulkan rejects
  `DRM_FORMAT_MOD_INVALID` dmabufs that GLES2 accepts.
* **Driver filtering:** `VK_LOADER_DRIVERS_SELECT` works. Without it, an
  Intel session also loads NVIDIA's Vulkan driver: +60 MiB, against +10 MiB.
* **Renderer creation on Intel, filtered:** Vulkan ~11 ms and +10 MiB, GLES2
  ~29 ms and +43 MiB.
* **Our pipeline:** under 1 ms warm, ~20 ms cold.
* **Distributions:** Arch and FreeBSD ports build wlroots with Vulkan;
  Debian, and therefore Ubuntu, don't. **Our own `scripts/build-wlroots.sh`
  passes `-Drenderers=gles2`**, so no release tarball has a Vulkan renderer
  (D9).
* **lavapipe and the Khronos validation layer** were unavailable for the
  original runs. Both remain unverified.

**December 5 recheck.** Regenerated the shaped SPIR-V from `85b4fa84` and
rebuilt the spike against wlroots 0.20.2. Its default headless run passed on
Intel and NVIDIA, including tiled target import, visible shm uploads after
the empty pass, fenced client dmabufs, NV12 sampling and wlroots readback.
The linear-only run and the startup measurements above are from December 1.

**Stage 0b: the sharing refactor, on GLES2 only.**

1. Record a repeatable baseline on the same GPU and driver. Run
   `zig build test-scene-pass test-hdr` and capture a busy scene twice before
   extracting anything. Include `pane_strokes`, `card_edges`, the ribbon
   and linear gates, plus Panorama's cached wallpaper blur. Run
   `tests/panorama.py`, `tests/switcher.py` and `tests/scrolling.py cover-flow`.
   Record ReleaseSafe frame cost with `tests/scene_baseline.py`.
2. Extract the shader bodies and preludes, preserving lazy program creation.
   Generate uniform declarations and offsets (D8), compile every variant,
   and add shader regeneration, the manifest and CI checks (D7). Include the
   pane/card uniforms and the linear ribbon wrapper.
3. Extract validation, parameter packing and redirect ordering behind the
   current public pass interface. Leave traversal, the wallpaper cache and
   card layout with their existing owners. GLES keeps its GL state restoration
   and per-program target-size cache.

**Gate:** repeat the same-GPU captures and require byte-identical pixels in
the deterministic scenes. Keep the existing tolerances for comparisons with
wlroots and the CPU references. Compare per-frame CPU cost against the
ReleaseSafe baseline under the same workload. Shader extraction and the front
end can each be reviewed and measured independently.

**Commitment point:** Vulkan goes ahead if 0a(a) holds and 0b passed its
gate. If 0a fails, 0b stays on its own merits and the card isn't built.

**Stage 1: setting, startup and fallback.** Everything under "Config, startup
and fallback", plus `sections/display_rendering.zig` and the radio widget.
Use the shared [row painter](../../src/ui/widgets/row.zig) for hover and
selection. Keep the radio group's selection and disabled-option behaviour
in `ui/widgets/`.
Tests: a config case. A headless start with `renderer = "vulkan"` and no
Vulkan device should fall back and report it. `control_center.py` gets
Displays assertions. This stays on its branch until Stage 3 (D6).

**Stage 2: the Vulkan backend's core.** Targets, textures, the shaped
pipelines (rects, textures, shapes, polygons, sectors, shadows, dimming),
scissors and explicit sync. First adapt the pixel fixture. Both Zig test
targets force GLES2, and [scene_pass_test.c](../../src/scene_pass_test.c)
includes the GL implementation, allocates targets with `DRM_FORMAT_MOD_INVALID`
and reads a GLES FBO directly. Give the shared pixel cases a target with a
negotiated explicit modifier and a readback path for Vulkan. Keep the GL
state-restoration cases on GLES2. Run the CPU-reference cases on both and
check the active renderer in Vulkan integration runs so fallback cannot pass
them. Exercise shm upload visibility, dmabuf fences and buffer release from
the 0a spike on each wlroots bump.

**Stage 3: effects and captures.** Glass, ribbons, Panorama's pane sampling
and cached wallpaper blur, Cover Flow's shared card target, antialiased edges
and reflections, the veil, YUV, screenshot and screencopy readback, GPU timing
and late render. Repeat the Stage 0b effect cases on Vulkan, including a
smaller card after a larger card. At the end of this stage Vulkan becomes
selectable as *Experimental*, and the card ships. Run the full cost gate.

**Stage 4: colour and HDR.** The linear FP16 target and the encode, from the
shared shaders. Verify SDR capture from the retained linear target here,
including `tests/hdr_linear.py --ten-bit-capture`. Check hardware cursor
colour on a physical HDR output before lifting the software cursor lock.

**Stage 5: the Automatic policy.** Automatic picks Vulkan once the gate
passes, and only on known-good drivers (`VkPhysicalDeviceDriverProperties`).
Everywhere else it picks GLES2. At this point *Experimental* is dropped.

## Options evaluated (D7a, D9 and D10)

* **D7a. Whose glslang produces the committed bytes.**
  * *Recommended:* CI's pinned glslang is the authority. A developer
    regenerates with any local glslang while working; the manifest records
    the version. When CI's `check` finds different bytes, it fails and uploads
    its regenerated `spirv/` directory as a workflow artifact to copy in and
    commit. No Nix is needed locally, and what lands is always CI's
    reproducible output.
  * Alternatively, regenerate with the flake's glslang locally
    (`nix develop -c scripts/shaders.sh regen`). That needs Nix on the
    development machine.
  * Either way, `zig build test` keeps catching stale sources locally, since
    the hashes don't depend on the compiler.
* **D9. A Vulkan renderer in the wlroots we ship.**
  * `scripts/build-wlroots.sh` builds the bundled wlroots for every release
    tarball and every Debian or Ubuntu source build, with
    `-Drenderers=gles2`. [The Nix derivation](../../nix/wlroots.nix) also
    sets that flag. Apply the decision to both build paths and retain a
    GLES2-only build check for systems without Vulkan support in wlroots.
  * *Recommended:* switch to `gles2,vulkan` when the card ships (Stage 3), not
    before. That adds Vulkan headers and glslang to that script's build
    dependencies, since wlroots compiles its own shaders, and `libvulkan` at
    run time.
  * Release builders then need glslang anyway; D7 still spares packagers who
    use their system's wlroots.
  * Without it, the Vulkan row reads "Not available on this system" on every
    tarball install.
* **D10. How shm textures reach our pass.**
  * *Recommended for Stage 2:* one empty wlroots pass per frame that uploads
    happened (0.01–0.03 ms), guarded by the spike's gates on every wlroots
    bump.
  * The alternative is our own upload path for shm buffers, with our own
    staging and textures outside `wlr_texture`. That's more code, but removes
    the largest dependence on wlroots internals.
  * Revisit if a wlroots release breaks the gate.

## Risks

* **The backend depends on undocumented wlroots behaviour** (0a): the stage
  command buffer, the wrong public layout for shm textures, foreign-queue and
  implicit-fence handling, and texture lifetime. Any wlroots release can break
  it without an API change. The spike's gates become a test that every bump
  must pass. wlroots itself calls its Vulkan renderer experimental.
* **Clients with the implicit modifier.** Vulkan refuses
  `DRM_FORMAT_MOD_INVALID` dmabufs. wlroots then advertises only explicit
  modifiers, but tests and old clients that allocate without modifiers fail
  under Vulkan.
* **The refactor's per-frame cost.** A function-pointer call and a parameter
  block per draw are new. Field-level dirty uploads must keep GLES at or below
  today's GL call count, and the cost gate decides.
* **Committed binaries can drift or hide changes.** The manifest hashes catch
  stale sources in every test run, and CI's byte check catches binaries that
  don't come from the sources. Without that CI step, the `.spv` files would be
  unreviewable.
* **Two backends remain:** resources, sync and YUV are still written twice.
  A Vulkan-only regression needs a real-GPU run to show.
* **Some distribution builds of wlroots lack Vulkan.** The option is
  disabled there.
* **Driver cost.** Vulkan drivers have their own RSS and startup time, and
  the loader loads drivers (ICDs), as 0a measures. More variants mean more
  pipelines, so a pipeline cache under `$XDG_CACHE_HOME`; the greeter never
  uses it.
* A Vulkan device loss ends the failed compositor and tells the supervisor to
  restart it on GLES2. The lock report takes precedence during recovery.
