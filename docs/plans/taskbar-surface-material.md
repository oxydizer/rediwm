# Taskbar surface materials — Version 5

Status: design; initial source audit recorded; implementation pending.

## Objective and scope

Optionally replace the taskbar background with the existing popup surface materials; default to the existing taskbar appearance. Preserve geometry, square corners for the flush bar, foreground controls, hit testing, and active-window and hover feedback.

Reuse Smoke, Frosted glass and Clear air, including the existing enable, intensity and animation settings. Respect reduced motion. Add one persistent taskbar opt-in key and one toggle; no separate material preset, intensity, animation controls or shaders. Disabled taskbar opt-in, disabled materials and unsupported renderers retain the original theme background and glass behavior. Rename the Appearance section to Surface materials; retain existing popup configuration keys.

## Architecture

Scene order, back to front:
1. Underlying output scene.
2. Existing taskbar glass effect, with blur selected according to the material policy.
3. Shared material scene node.
4. Existing background buffer (glass anchor), with its fill omitted when replaced by material; retain outline.
5. Existing independent foreground buffers.

Use the taskbar theme background as material tint. Own one Material per Taskbar. Keep material geometry in the same tree as the anchor, with existing clipping, radius and bleed semantics. Preserve flush, rounded and polygon shapes and all edge positions. Clear air can be active without a visible mesh. Distinguish that state from renderer or allocation failure; retain or restore conventional background on failure. Do not introduce a second blur node.

## Batch A — Rendering and ownership

- Taskbar.zig: own material state; release before tree destruction.
- taskbar/material.zig: centralize material selection, synchronization and fallback.
- taskbar/paint.zig: omit only the replaced fill, including polygon paint path.
- taskbar/shape.zig: preserve outlines and shape coverage.
- taskbar/layout.zig: synchronize geometry and clipping on layout, scale and output changes.

Painting and scene synchronization must agree on material availability. Review the existing material_scene and popup_material APIs before changing them.

## Batch B — Reveal, scheduling and live settings

- taskbar/reveal.zig: follow the existing tree slide and buffer opacity; hide material when parked.
- effects/laser_scene.zig: inspect hub registration, animation pacing, visibility and renderer teardown; reuse existing scheduler.
- control_center/sections/appearance_materials.zig: invalidate affected taskbar backgrounds when settings change; update section label and translations as needed.
- Configuration reload: apply material changes to every taskbar, including hidden bars on next reveal.

Implement A and B together to avoid incomplete rendering states. Close the outstanding audit items below before implementation. No material animation while parked or reduced motion applies.

## Batch C — Regression tests

Cover disabled materials, each preset, intensity and animation changes, reduced motion, auto-hide and reveal, output removal, renderer fallback, custom shapes and unchanged pointer interaction. Include live reload and multi-output ownership. Check zero-intensity and clear-air states separately from failure. Exercise lifecycle cleanup and foreground damage isolation.

## Performance acceptance

- Static materials introduce no additional idle frame requests.
- Smoke animation does not rerasterize foreground controls.
- Material animation does not invalidate its own backdrop blur.
- Hidden taskbars do not request material animation frames.
- Clock and title changes retain localized damage behavior.

Measure or inspect the existing rendering counters and damage paths to verify these conditions; do not infer performance from visual appearance alone.

## Qualification

Run native Debug build and relevant compositor, configuration, rendering and lifecycle tests. Visually qualify desktop-only, tiled and floating applications, auto-hide, multiple monitors, live material switching and custom shapes. Verify all edge positions and fractional scale where available. Record untested configurations explicitly.

Perform release qualification before opening the PR. Do not merge without owner approval.

## Execution order

1. Commit this design on feat/taskbar-surface-material.
2. Implement batches A and B together.
3. Add batch C regressions.
4. Native Debug qualification.
5. Visual and performance qualification.
6. Release qualification and PR.


## Source audit findings (2026-12-10)

| ID | Finding | Required correction |
| --- | --- | --- |
| TBM-01 | Material.sync returns void; mesh allocation failure is not distinguishable from intentional transparency. | Introduce an explicit presentation result. Suppress conventional fill only after successful presentation or intentional transparency. |
| TBM-02 | Material.moving does not account for ancestor visibility. | Suspend material when parked or fullscreen-hidden; resume on reveal. |
| TBM-03 | Background raster is independently cached. | Track effective presentation mode and invalidate only the background when fill suppression changes. |
| TBM-04 | Taskbar lacks a per-frame material update path. | Synchronize after reveal geometry and opacity; reuse the hub drift timer. |
| TBM-05 | Flush, rounded and polygon paint paths include outlines. | Omit only fill; retain outline, anchor, bleed and tree clipping. |
| TBM-06 | Hub append failure is ignored while listed is set unconditionally. | Set listed only after successful registration; permit retry. |
| TBM-07 | Zero intensity is not necessarily transparent. | Resolve preset properties rather than treating zero intensity as Clear air. |
| TBM-08 | Settings callbacks already schedule all outputs. | Reconcile on scheduled frames; avoid foreground invalidation and unnecessary background rasterization. |
| TBM-09 | Hub releaseAll drops mesh nodes but retains owners. | Reconcile availability before the next presentation; restore conventional fill on failure and recreate material on recovery. |
| TBM-10 | ribbon_scene.present and native update interface return void. | Use a checked native presentation API; reject missing addon or excessive vertex count, and distinguish installed visible geometry from intentional empty geometry. |

### Presentation contract

Distinguish conventional (theme fill, no material mesh), material (successful mesh, omitted theme fill), and clear (intentional transparency, no mesh). Hidden or invalid geometry is not evidence of successful visible presentation. Keep background raster and material state consistent within the same output frame. Investigate background raster allocation failure as part of this contract; do not publish an inconsistent transition.

The existing registry remains unchanged: Smoke tint 4–16%, no material-requested blur, optional drift; Frosted glass tint 28–62%, blur 8–24 logical px, static; Clear air no tint or material-requested blur. Zero intensity retains the preset minimum. Reuse the existing glass effect; zero sigma restores the effect kind's theme default; only Frosted glass requests a positive override.

### Remaining audit before implementation

- Trace the complete configuration reload call chain, including renderer reconfiguration and recovery scheduling.
- Trace the complete output frame call chain and verify ordering before scene submission, including background raster transition failure.

No architectural blocker identified so far; these items are not yet verified.

### Additional regression requirements

Exercise intentional Clear air separately from failed mesh allocation and zero-intensity presets. Verify minimum and maximum Frosted glass blur, renderer loss and recovery, registration failure and retry, parked and fullscreen-hidden scheduling, live changes across outputs, and outline/clip preservation. Verify background transition consistency and that intensity-only changes do not rerasterize foreground controls or an unchanged background.

## Final audit pass (2026-12-10)

| ID | Verified finding | Required correction |
| --- | --- | --- |
| TBM-11 | taskbar/paint.zig renderPart returns early on buffer allocation failure; caller clears background_dirty regardless. | Prepare the replacement raster before committing a presentation transition. Report success explicitly and retain dirty state on failure. |
| TBM-12 | server/taskbars.zig changes fullscreen visibility and tree enablement outside the regular taskbar tick. | Suspend material scheduling at the fullscreen transition as well as auto-hide; resume on the regular output frame path. |

### Resolved implementation contracts

- **Native ribbon presentation:** src/ribbon.c rejects missing addons and meshes above vertex capacity; it enables the node only for at least four vertices. Add a checked C/Zig presentation result without changing existing callers' behavior. The update itself performs no explicit heap allocation. Preserve leaf-local damage notification and node touch.
- **Background transition:** prepare the replacement raster and required material resources before publishing a consistent state. Keep the dirty flag on failure. If the renderer has already lost the old material, do not assume the old transparent raster is a valid fallback; provide a conventional fallback strategy that remains valid under allocation failure.
- **Glass:** reuse the existing taskbar effect. Effect.setSigma(0) restores the kind's theme default. Disabled, Smoke, Clear air and renderer-unavailable states use theme default blur; Frosted glass uses the resolved 8–24 logical px override. Clear air removes material tint, not theme blur. No second blur node.
- **Renderer reconfiguration:** effects/window_move.zig configure calls laser_scene.releaseAll before updating shader availability, even when ribbons remain enabled. Ensure affected outputs are scheduled and reconcile the material and conventional background before the next presentation.
- **Damage:** native ribbon updates attribute damage to their own painted leaf. Preserve material above its own glass and skip unchanged mesh updates. End-to-end frame ordering remains to be verified.
- **Settings:** update the Appearance section heading, visible labels, search index keywords, translations and configuration documentation to describe surface materials including taskbars. Preserve existing configuration keys and widget identifiers; add the taskbar opt-in key and toggle identifier.

### Audit status

Twelve findings recorded. Native ribbon rejection, glass sigma contract, background raster failure, fullscreen visibility, renderer reconfiguration and native leaf damage notification have been inspected. Complete configuration reload and output frame ordering remain partially verified; trace both before implementing batches A and B. No architectural blocker identified. No implementation changes yet.

### Additional regression cases

Verify checked native update rejection, raster allocation failure during both directions of presentation transition, renderer release while still enabled, fullscreen transitions outside the taskbar tick, restoration of theme sigma after Frosted glass, and unchanged-mesh damage suppression. Confirm material-only damage does not invalidate its own backdrop.

## Audit closure (2026-12-10)

| ID | Finding | Required correction |
| --- | --- | --- |
| TBM-13 | output/frame.zig calls bar.tick before laser_scene.tick and scene build; taskbar/tick.zig only renders when dirty. | Reconcile material every relevant output frame after reveal geometry, outside the raster dirty gate and before scene submission. Reuse the 33 ms hub drift pacing. |
| TBM-14 | taskbar/tick.zig clears bar.dirty after rendering, independently of background_dirty. | Preserve pending background transitions at both dirty-state levels; use bounded retry scheduling without a busy frame loop. |
| TBM-15 | config_runtime/apply.zig explicitly compares ribbon demand, but not all material settings for frame invalidation. | Compare old/new resolved settings inputs and explicitly schedule frames on change, including drift speed; avoid unnecessary renderer reconfiguration. |
| TBM-16 | Control Center mutates live config before watcher reload, so the reload diff may see identical values. | Retain live callback scheduling and explicit reload scheduling; converge on the same frame reconciliation. |

### Call-chain evidence and closure

- Configuration: config_runtime/watcher.zig reloadConfig / applyLoadedConfig publishes server.config before config_runtime/apply.zig applyDiff. applyDiff updates theme tokens, animation settings, ribbon availability and taskbar geometry. IPC reload and file watcher share this path. Keep live settings callbacks intact.
- Output: output/frame.zig calls bar.tick at line 245, laser_scene.tick at line 286, then checks scene damage and builds/commits the output. taskbar/tick.zig applies reveal and visibility before raster work. Material reconciliation belongs after reveal and before the raster dirty gate, with a consistent presentation committed before scene build. Hub drift advances after taskbar tick; sample the existing shared drift on the next paced frame rather than adding a timer.
- Regression additions: config-file reload with unchanged ribbon demand; direct Control Center changes followed by identical reload; stationary material animation with clean foreground; failure retry retaining both dirty levels; static material does not continuously schedule frames.

This section supersedes earlier outstanding audit lists. Both remaining source call chains have been inspected. Sixteen findings recorded; no architectural blocker identified. Source audit complete; implementation and native qualification remain pending. Implement approved batches A and B together, then C. Native allocation failure, actual damage behavior and visual output require qualification; source inspection is not runtime evidence.

## Owner-approved scope amendment (2026-12-10)

This amendment supersedes any earlier requirement that taskbar materials apply automatically or that no new configuration key or taskbar control may be added.

- Add persistent compositor configuration key `taskbar_material_enabled`, default `false`. Existing configurations without this key retain current taskbar appearance and behavior.
- Add **Apply to taskbar** toggle in Appearance → Surface materials. Persist it through the existing settings save path, provide a translated label and search entry, and apply changes immediately to all outputs.
- Off: preserve the original taskbar background, glass policy, geometry, input and scheduling. Do not allocate a taskbar material mesh or request taskbar material animation frames.
- On: inherit the existing global material enable, preset, intensity and animation settings. If global materials are disabled or unavailable, use the conventional taskbar presentation. Preserve the opt-in preference across global disable/re-enable.
- The taskbar toggle must not change existing popup behavior, settings, or forced-frosted context menus. No separate taskbar preset, intensity, animation setting or shader.
- Include the new key in configuration defaults, parsing, serialization/documentation as applicable, reload comparison and live settings invalidation. Retain all existing popup keys.
- Regression coverage: missing key and explicit false preserve baseline; true applies each inherited preset; live toggle in both directions; restart persistence; global disable/re-enable; multiple outputs and hidden taskbars; no idle animation when off; popup behavior unchanged.

Implementation checkpoint: checked native/material presentation foundation committed through 2cb3c209; native compilation pending. Continue batches A+B under this amended scope, then batch C.


## Approved follow-up — GPU-adaptive clock contrast experiment

Scope: Clear Air only, clock only. Preserve normal theme colors for other materials and when sampling is unavailable. Do not recolor application icons or other controls in this experiment.

### Batch A — Renderer integration
- Inspect retained taskbar backdrop access, cache validity, device-coordinate mapping, fractional scale, output transforms and damage propagation. Verify availability with theme blur disabled.
- Identify the independent clock scene buffer as adaptive and associate it with the correct taskbar backdrop. Preserve raster, alpha, geometry and reveal opacity.
- Sample a bounded set of points beneath the clock on the GPU. Calculate average luminance and choose black or white uniformly for the whole clock. Preserve premultiplied alpha and antialiasing. Use normal theme color when the backdrop is unavailable.
- Reuse the existing backdrop texture; do not introduce an additional backdrop pass for the initial experiment. Qualify GLES2 first, then Vulkan.

### Batch B — Performance and correctness
- Reuse backdrop damage tracking; ensure underlying window movement redraws the clock without CPU rasterization.
- Verify texture lifetime, output removal, renderer reconfiguration and cache invalidation.
- Evaluate threshold flicker; consider hysteresis only if needed, without CPU readback.
- No additional idle frames, animation timers, CPU pixel readbacks or foreground rasterization due to backdrop changes. No additional render targets when the existing backdrop is available. Bound GPU sampling cost.

### Batch C — Qualification
- Bright backdrop: black clock. Dark backdrop: white clock. Mixed backdrop: one uniform clock color.
- Moving windows: live adaptation. Auto-hide/reveal: correct opacity.
- Smoke, Frosted Glass, disabled material or unavailable backdrop: normal theme colors.
- Stationary desktop: no additional idle frames. Verify paint counters and damage behavior.
- Native Debug qualification after Batch A, then complete B and C. Record backend and configuration coverage.

The clock is the sole experimental consumer. Extend to tray icons or window titles only after owner review of the prototype. Backdrop access and damage propagation remain open audit items; no implementation is implied by this plan.

### Execution checkpoints — adaptive clock

- A1: Associate the clock with the correct retained backdrop cache without transferring ownership. Validate cache identity, coordinate mapping and availability.
- A2: Add GPU luminance sampling and uniform black/white selection, preserving premultiplied glyph alpha and existing opacity. Normal theme draw on unavailable sampling.
- A3: Enable the adaptive path exclusively for the clock when Clear Air is active.
- A4: Complete damage propagation, output transforms, fractional scaling, cache lifetime and fallback checks.
- B1: Vulkan parity.
- B2: Performance hardening, damage locality, idle behavior and threshold stability.
- C: Automated regressions and native visual qualification.

Execution groups: A1+A2 (authorized), A3+A4 (then native Debug qualification), B1+B2, C. No extra backdrop pass for the initial experiment; use theme colors if no valid backdrop exists. Do not expand scope beyond the clock without owner review.

### A1+A2 implementation (2026-12-10)

Committed renderer infrastructure; nothing marks the clock yet (A3).

- Opt-in: `rediwm_buffer.contrast_effect` (`Buffer.setContrastEffect`), the serial of the glass effect to read (`glass.Effect.serial`, unique for the effect's life and never reused), 0 for off. It is carried into `rediwm_content`, so a change restyles (damages) the node's box and keeps it from scan-out.
- A1 association (Q2), explicit identity: `scene_output_draw.c` (`contrast_backdrop`) takes the blur of the effect entry with that serial among the entries below the item, in this frame on this output. Effects below are drawn first, so the blur is this frame's. No pointer is retained and no cache is added. Several effects, restacking or an effect above the item cannot select another blur: a named effect that is not below the item, not on this output, destroyed, or without a valid blur makes the item draw normally. While drawing into another effect's blur, adaptive items draw normally, so sampling never recurses. A3 must set the serial from `bar.glass_effect` whenever the taskbar (re)creates it. A replaced effect's serial matches nothing, so a stale one fails safe to theme colours.
- A2 pass: `rediwm_scene_pass_add_texture_contrast`. Mode 4 of the shaped program reuses the `front` sampler (unit 1) for the blur. Five fixed points of the destination box (centre and four at 20/80 %, 30/70 %) are averaged as relative luminance: linear BT.2020 in linear passes, and gamma 2.2 decoded BT.709 otherwise. The threshold is 0.179, where black and white text contrast equally. The texture's alpha stays the coverage, with opacity, clip and shape unchanged. Fallback to the ordinary draw: no blur, a blur in the other encoding, a box beyond the blur's extent, a redirected pass, or Vulkan (B1).
- Q5: Vertex-stage sampling was rejected. GLES2 does not guarantee vertex texture units, and moving the sampler to the vertex stage would change every shaped variant's descriptor layout on Vulkan. Every fragment computes the same fixed sample points, so the colour is uniform per draw. Fully transparent fragments skip sampling. The blur is quarter-size and already Gaussian, so five taps are representative. No readback, render target, timer or frame request was added.
- Q3: A re-blur damages the effect's whole device box (`scene_output_decide_effects`), which contains the clock, so the clock is never split between two colours. A3/A4 still have to verify the carried (held) case.
- Q1: Clear Air sets the taskbar glass sigma to 0, which restores the taskbar kind's own blur (24 px). A taskbar effect entry exists whenever backdrops are available, so no extra pass is needed.
- Correction (after native qualification of 394ee143 failed `text over white is 255`): the shaped shader's shadow branch tested only `mode > 1.5`, so mode 4 drew a shadow in the last `color` uniform (white after a fill) over the whole box. Mode tests are now ranges. Reproduced and verified on llvmpipe through EGL surfaceless with the generated GLES sources (plain, shaped, polygon, linear and client-colour variants). The gamma 2.2 decode is a cubic fit (≤ 0.002 off near the threshold), because llvmpipe's JIT crashes on `pow()` of the samples. Explicit effect identity replaced the nearest-effect-in-tree rule. Stray `.o` files from local compile checks were removed from the tree.
- Tests: `scene_pass_test_backdrop.c` `gate_backdrop_contrast` covers black over light, white over dark, uniform over mixed, half opacity, and fallback without or beyond the blur (on Vulkan it expects fallback). `projection_test_damage.c` covers serial change damage and content propagation.
- Shaders: SPIR-V was regenerated with the pinned glslang 16.6.0; the pre-change baseline reproduced byte-identically.

### A3+A4 implementation (2026-12-10)

Authorized after A1+A2 passed native qualification at `aa887f46`.

- A3: `taskbar/paint.zig` `clockContrastEffect(preset, presentation, serial)` names the bar's glass serial only for the Clear Air preset with Clear Air presentation. Every other preset, the conventional background, and a bar without glass name nothing (theme colour). `syncMaterial` sets it on `clock_node` every sync, so a recreated effect is picked up immediately and a stale serial matches nothing. `hideMaterial` (parked, fullscreen, disabled, fallback) clears it. Only the clock is named. The clock raster is never repainted for it; the setter is a no-op when nothing changed.
- A4, damage (`scene_output_contrast.c`, `scene_output_decide_effects`):
  - When an effect re-blurs, the whole device box of every entry that names its serial is damaged, wherever it lies.
  - When a named effect is not drawn on the output for a frame (its cache is unseen: destroyed, hidden, moved away), its readers are damaged whole once, before the cache is dropped. They then draw their theme colour.
  - A change of the named serial (material switch, fallback) restyles the clock's box through the projection.
  - Movement and reveal move the bar's glass, which re-blurs. Clock moves damage its old and new boxes.
  - Partial damage that does not re-take the blur leaves the decision unchanged, so the redrawn part matches the rest.
- Unsupported paths: Vulkan and redirected passes draw the clock normally, as before. A re-blur on Vulkan still damages the clock box (cheap; no extra frames).
- Performance: no readback, render target, timer or frame request. Damage is limited to the clock box when a blur it reads changes.
- Tests:
  - `glass_test.c` `contrast_checks` (`zig build test-glass`, no GPU) runs projection, collect and `decide_effects` on a headless output. It covers association by serial with another glass stacked between, restacking above the reader, partial damage below the bar damaging the clock whole, a reader outside the glass box, an unrelated blur not damaging readers, effect destruction and recreation with renaming, and material switching damage. Mutation checked: dropping either damage union fails it.
  - `taskbar/tests.zig` covers the material policy.
- Native qualification pending: the visual matrix (white/black/mixed windows under the clock, a moving window, auto-hide, reveal, fractional scale, rotation, multiple outputs, Frosted/Smoke/disabled, stationary idle).

### Next: remaining foreground controls

Clock qualified natively (GLES2, nested): white over the dark RediWM wallpaper, black over the light Arctic Mountains wallpaper, other controls unchanged. Remaining clock qualification is listed above. The plan for tray icons, start logo, chip titles and other monochrome indicators is in [taskbar-adaptive-contrast.md](taskbar-adaptive-contrast.md), awaiting owner review.
