# Rendering implementation notes

Read when changing projection, the output pass, glass, window shapes,
chrome, capture, or retained panel painting. General rules remain in
[AGENTS.md](../../AGENTS.md); test commands are in [TESTING.md](../../TESTING.md).

* **Shader and renderer changes.** Edit the GLSL and per-program uniform lists
  in `src/shaders/`, run `scripts/shaders.sh regen` and include the resulting
  SPIR-V and manifest. The normal Zig build assembles the GLES text and embeds
  the Vulkan binaries. Keep per-draw calculations in the shared scene pass.
  GLES saves and restores state. Vulkan retains images, buffers, views and
  uploaded data until its queue fence completes, including when a node drops
  its texture during a frame. The wlroots Vulkan path submits shm uploads
  from a wlroots pass. Version 0.20 reports the wrong layout for these images.
  On that path, surface commits and
  compositor-owned uploads also count toward a bounded batch in `vk/frame.c`.
  When a client keeps drawing with all displays off, the batch submits to the
  offscreen target so wlroots can recycle staging memory. Wallpaper replacement
  uses the same upload path. Window capture borrows the node's cached texture,
  including after the client drops its original buffer. Each window capture
  descriptor can serve multiple sessions. The final session releases its
  swapchain. After the descriptor and sessions are gone, the manager frees
  the source outside wlroots dispatch. Screenshot slots cover readback, PNG
  encoding and queued results until delivery. When GPU work backs up,
  display and capture passes share an admission limit. A deferred output waits
  for frame retirement and keeps its damage. The wlroots Vulkan importer
  retains the source of dma-buf textures. Re-run the interop and pixel tests
  on every wlroots update. [Renderer plan](../plans/rendering-backend.md)
* **Opt-in Vulkan renderer.** `WLR_RENDERER=owned-vulkan` constructs
  `src/vk/renderer.c` on the chosen DRM render node. The renderer owns its
  instance, device, queue and imports. Its buffer-pass callback borrows the
  same scene pass as output drawing. Use `rediwm_renderer_is_vulkan` for the
  family and `vk_owner` before accessing native handles. wlroots Vulkan
  getters only accept the stock implementation. Automatic selection and the
  hardware HDR cursor qualification table apply to the stock path.
* **Vulkan uploads and reads.** End shm access during upload. Keep pending
  damage on the texture until successful submission, then keep staging on
  the frame through fence completion. An in-flight texture refuses mutation.
  The owned renderer bypasses the wlroots upload observer and scratch pass.
  Cache sampled DMA-BUFs and render attachments separately on the producer.
  A texture holds its producer lock and a sampled texture survives node
  replacement. CPU capture waits for its own transfer fence. The renderer
  outlives the scene, so a read can occur without a current output.
* **Vulkan video.** Negotiate filtering and chroma support for each modifier.
  Import a shared image directly when possible. For independent luma and
  chroma storage, preserve each object's modifier and validate its single-plane
  layout. Copy once per submission to an optimal YCbCr image. The same copy
  path handles P010 on GPUs that filter the 16-bit format only. Never treat
  RGB auxiliary planes as separate images. Check both real VAAPI video and
  [the GPU fixtures](../../TESTING.md#rediwm-vulkan-renderer).
* **Owned allocation.** `src/render_device.c` selects the render node and
  intersects allocation requests with the renderer's target formats. Vulkan
  exports a dedicated image with the chosen explicit modifier, offsets and
  strides. GBM is a fallback for layouts that need it. The returned
  `wlr_buffer` owns its FDs independently of the graphics context. Output
  policy, release timelines and presentation stay in the shared output path.
  Prefer XB30 on NVIDIA owned Vulkan because its GBM clients cannot allocate
  XR30, even when Vulkan can export it. Keep both KMS candidates.
* **Opt-in GLES renderer.** `WLR_RENDERER=owned-gles2` selects the pair in
  `src/gles/` before wlroots renderer selection. `wlr_renderer_is_gles2`
  recognizes only wlroots' implementation. Use `gles/interop.h` for GL
  objects and `server.usesVulkan()` for Vulkan startup and recovery policy.
  Keep the scene pass attached only while the output renderer lives. The
  renderer callback borrows that same pass for wlroots cursor and copy draws.
  The swapchain still acquires ordinary `wlr_buffer` objects. The output
  state carries the submitted buffer and applicable DRM timelines.
* **Owned GLES lifetimes.** The allocator returns a DMA-BUF with owned plane
  FDs. NVIDIA's direct EGLDevice path matches the exact DRM render node,
  exports renderbuffer storage and accepts only an offered modifier and
  matching format (allowing the unused X bits of an opaque view). The
  exported FD keeps storage alive independently of EGL. GBM provides other
  driver and modifier paths. Keep it lazy on NVIDIA because the GBM driver
  can retain memory on teardown. The device lives until the renderer,
  allocator and final buffer have all released it. EGLImage and FBO addons
  follow storage without locking it. Each imported texture locks its producer. A CPU upload ends access
  immediately. Keep renderable modifiers separate from external-only sample
  formats. On supported kernels `scene_pass_sync.c` publishes the native
  completion fence to the destination and implicit sources before releasing
  their locks. Explicit client release points still follow each output read.
* **Driver checks.** NVIDIA's RGB-only XB30 target needs an RGB10_A2 blit
  for packed readback. On linear NV12 and P010 it ignores the declared EGL
  range and matrix hints, so the GLES external shader reads separate planes
  there. Keep modifier-dependent layouts together. Run the
  [renderer and capture checks](../../TESTING.md#rediwm-gles-renderer)
  after changing formats, imports, lifetime or synchronization.
* **Vulkan attachments.** RGB modifier planes must share a backing object.
  Check the plane count and memory identity before import. The bundled
  wlroots patch also checks disjoint client imports. Require both directions
  of sync-file semaphore exchange in Settings and startup.
* **Failed frames.** Keep the damage. `output/frame_retry.zig` paces retries
  per display, then waits for new demand. A successful frame, wake, lock or
  mode change can clear the backoff. Do not bypass it in late or tearing paths.
* **Colors are premultiplied** in wlroots rects; theme colors are
  `col.Straight`. Create/recolor rects only via `col.createRect`/`setRect`,
  pack pixels with `Straight.argb()`/`Premul.argb()`. Symptom of a mix-up:
  white border edges.
* **Window frames are shapes** (`docs/plans/scene-graph-stage4.md`).
  `Toplevel.applyShape` gives `frame_tree` one rounded clip carrying the ring
  color (× window opacity); the pass composites the ring over the body, so
  something must be drawn under every ring pixel: the titlebar `ChromeBuffer`
  (a plain band) on top and the three `frame_fills` rects beside and below the
  client. `chrome.outerBorder()` resolves `window_border_width` for the outer ring.
  `chrome.frameBorder()` adds `window_inner_border_width`, and with
  `window_controls = "border"` the control band (`chrome.controlBand()`), for client offsets,
  side fills, footer and resize/layout geometry. The optional inner ring
  (`toplevel/inner_border.zig`) paints `window_inner_border` in four disjoint,
  memoized perimeter strips, below corner accents and above the clipped client
  corners. Its width is reserved even when its color is transparent. Corner rasters
  and titlebar memos include it for live reloads. `shadow_tree`, the resize-grab tree and
  every xdg popup carry `setTreeUnclipped` (a new node that hangs outside the
  window needs it too). The shadow is analytic (`setTreeShadow` on
  `shadow_tree`, the CPU formula's smoothstep); its leaf `shadow_node` has no
  buffer and carries footprint, opacity and input only, so the projection
  damages that footprint itself. CSD windows have no shape and keep the
  `border_rects` outline. A theme's `window_shape` makes the clip a polygon
  (`ui/window_shape.zig`, anchored points resolved against the live frame in
  `Toplevel.shapePolygon`): `radii` is then unused, `rediwm_clip.inset` is how
  far in the largest rectangle wholly inside it lies (the opaque cover, the
  plain core and the damage rim all use it), and the shader's `sdpoly` walks
  the same edges as `rediwm_sd_polygon`; keep the two, and `window_shape.sdPolygon`,
  in step. Anything that mirrors `rediwm_pass_shape` in Zig must mirror it whole.
  The polygon distance is compiled only into two extra programs (`POLY`,
  `shaped_poly[_external]`, `rediwm_scene_renderer_enable_polygons`), built on the
  first `chrome.polygonsReady()` from layout code (never inside a pass); a polygon
  draw before that fails the pass, so draw and capture code reads `chrome.polygons`.
  Circular switcher clips use an analytic annular `sector` instead of polygon
  vertices (`scene_sector.h`/`.zig`): CPU picking and GPU coverage share its exact
  distance function. The same optional programs render sectors; scale radii
  uniformly and transform the center/axis with the output, so fractional snapping
  never stretches a circle. Sector clips claim no opaque rectangular core.
  A positive `sector_texture_height` opts a preview into radial texture mapping:
  the source's top follows the outer arc, and its full height extends inward.
  Changing that height damages the whole sector. Ordinary shapes keep rectangular
  sampling; the radial path removes the output transform from source UVs because
  the sector axis already carries it. Several buffers can share one radial image
  (a switcher thumbnail's surface and its subsurfaces): each covers the sector's
  box and names its part with `Buffer.setSectorRect` (fractions of the image),
  which reaches the shader as `sector_texture_rect`; nothing of that draw, ring
  included, lands outside its part.
  The taskbar uses the same clip on its tree (`Taskbar.applyClip`) with its raster
  outer edge left hard (`taskbar/shape.zig` `paintPolygon`: row spans, a distance
  only near an edge). Taskbar parts size their buffers to the difference of the
  rounded output-local edges (`geometry.deviceSpan`), as `device_box` draws them.
  Rounding just the logical size resamples small text at fractional scales.
  A changed clip damages its rim itself
  (`projection_resolve.c`); a point the shape cuts away is declined by the pick
  (`pick_world`), so the pick falls to what is below. Window capture draws the client alone and is
  handed the shape explicitly. The ring is one `max(1, round(border * scale))`.
  Without the shaped programs (`chrome.shapes` false) windows are square, with
  no ring or shadow.
  Optional `window_corner_*` accents are four small immutable rasters owned by
  the frame tree (`toplevel/corner_accents.zig`), following that same shape just
  inside its ring. They decline input, inherit opacity, and memoize scale and
  theme; maximized/fullscreen/undecorated windows hide them. Each corner is
  keyed by the part of the outline it shows (`window_shape.localKey`), so a
  resize or a size animation moves the four nodes and paints none of them.
  `window_corner_resize_extra` adds length during a live resize grab. The normal
  chrome frame tick eases that extension in/out, including split resizes; it
  stops scheduling when settled. Begin/end wake the tick even without a client
  commit, and pending configure acknowledgments do not prolong the feedback.
  The grow/return durations and easing are `window_corner_resize_ms`,
  `window_corner_restore_ms`, and `window_corner_resize_ease`; live timing edits
  continue from the displayed length. `window_corner_inset` adds space beyond
  the frame ring, and `window_corner_end_padding` shortens the stroke endpoints.
  `window_corner_casing(_width)` wraps the stroke in a band of its own (the
  stroke moves in by its width, `reach` covers it); `window_corner_cut_ends`
  cuts both at 45 degrees with the outer edge longest, the casing's sharp tip
  capped at its end.
  `window_title_plate*` paints an angled title label, limits text before its
  slant and leaves grouped tabs to their existing painter. Its tokens belong
  in `TitlebarMemo` so reload and partial title repaint agree.
  Plate inset, bevel, height-relative slant, control gap and text padding are
  theme tokens too; narrow frames clamp opposing cuts to prevent crossed edges.
  With a polygon outline (`ChromeState.outline`) the plate is also cut by the
  outline moved in by the inset (`chrome_plate.distance`), so chamfers keep an
  even margin; a step meant to hug the plate's slant has to be placed in px in
  `window_shape` to match the plate's width and slant. The memo keys only the
  outline's edges near the plate, and not the frame's height: a window resized
  in height alone keeps its titlebar raster.
  Rasters that follow a distance field (the plate, the accents) ask for a
  distance only where an edge can be: a distance changes by at most one per
  pixel, so `window_shape.saturatedRun` pixels after one are as covered as it
  is. A per-pixel polygon distance over a whole box costs milliseconds.
  The plate's coverage is the same for every titlebar of one theme, scale and
  outline, so `chrome_plate.mask` keeps the last one: a resize or a title
  change reads it and works out no distance.
  `Toplevel.shapePolygon` keeps the parsed outline and the last frame's
  polygon: every client commit asks for it several times. `resolveFitting`
  rejects fixed cuts that overtake their opposite anchors on small frames,
  before clamping can turn a raised step backward; the clip, plate, shadow
  and corner accents then share the rounded-rectangle fallback.
  `chrome_control_right_pad` and `chrome_control_offset_y` move the shared
  control rectangles, including painting and input. `controlInsets` measures
  the polygon at the shifted control rows while leaving the icon centered.
  `chrome_button_bevel` cuts the moving control highlight and is part of the
  titlebar memo. `start_menu_bevel` uses the shared beveled widget raster for
  both Start panels; their blur rounds inside the cut, and a beveled footer
  draws only its separator so it cannot leave square edges outside the panel.
* **Buffer size ≠ scene size** at fractional scale (`round(len*s)` vs
  `round((off+len)*s)-round(off*s)`). Chrome/panel buffers filter bilinearly:
  never re-raster per device-grid phase (`ChromeBuffer.create` costs 2–8 ms).
* **Nested sessions never set buffer scale:** judge sharpness at
  `REDIWM_SCALE=1`, and debug visuals with IPC screenshots/buffer dumps, not
  host `grim`. Brief vanishing after a startup scale mismatch is not a bug.
* **GLES can NULL `wlr_scene_buffer.buffer`** after upload (the texture
  stays): persist raster sizes.
* **Owned buffer destructors call `base.finish()` before freeing or pooling.**
  wlroots 0.20 delegates the destroy event and addon cleanup to the producer.
  Skipping it leaves consumers attached to freed storage (or the old incarnation
  of a pooled buffer). This applies to chrome, images, taskbar, panels and desktop
  tiles; `zig build test-lifecycle` checks finalization after the last lock.
* **Glass is drawn by the output pass** (stage 5, `docs/plans/scene-graph-stage5.md`).
  `glass.c` only registers effects: a bufferless node just below its target, to
  which resolve gives the target's box. When an effect re-blurs, `scene_output_draw.c`
  redirects the pass (`rediwm_scene_pass_begin_backdrop`) and draws the items
  below it into an image a quarter of the logical size of its padded extent
  (target + 3 sigma), blurs that and composites it through the shape (shaped
  program mode 3), keeping one blur per effect and output. A kept blur is
  re-taken only when a damage event from a leaf painted *below* the effect, or
  damage no event explains, meets that extent, or the region or sigma changed.
  Only leaves that put pixels on screen have damage events (an input-only node
  must not, or it reads as a change below glass), and the software cursor's
  damage counts as explained. Damage a new kind of change through the
  projection's events or it counts as below (safe, slower). Collect keeps items an
  effect reads even where surfaces above hide them (`reads`). Holds (a dragged
  titlebar at ≥ 0.98 opacity, camera motion) carry the blur and re-take it once
  released. Per output, so mixed scales stay idle (`glass_hold.py`); attribution
  is checked by `glass_reblur.py`. `REDIWM_D3_EXPERIMENT` (`A` full repaint,
  `B` forced refresh, `C` both) and `REDIWM_D3_HOLD_OVERRIDE=1` are D3.5d's
  opt-in taskbar-flicker diagnostics
  ([plan](../plans/taskbar-adaptive-contrast.md)); both are off unless set,
  and `tests/taskbar_backdrop.py` gates backdrop integrity on the contrast
  harness.
* **Adaptive contrast** (`rediwm_scene_pass_add_texture_contrast`, shaped
  mode 4): a buffer whose `contrast_effect` names a glass effect by serial
  (`Buffer.setContrastEffect(glass.Effect.serial(e))`) draws its alpha in
  black or white, as chosen from five points of that effect's blur. The
  decision is the spatial **median** of the five taps' relative luminance
  (black iff at least three exceed 0.179, strictly — D3.6a), so isolated
  bright or dark features cannot flip a control; the D3.5 arithmetic mean
  and the D3.6b stratified grids (3×3, 5×3) stay selectable for native
  A/B comparison while `REDIWM_D3_CONTRAST_MEAN=1` or
  `REDIWM_D3_CONTRAST_GRID=3x3|5x3` is set (modes 7–12, mean winning over
  a grid), read once per process like the other `REDIWM_D3_*`
  diagnostics. Mode 5's grayscale diagnostic shows the active statistic's
  own value (`tools/contrast_coverage.py` measured the strategies against
  a dense area median; the five-point median was retained, D3.6b). The effect
  is resolved per frame from the entries below the item
  (`scene_output_contrast.c`), so no other effect is ever read, and an effect
  above the item, on another output or destroyed is not read at all. The item
  never shows two colors: a re-blur damages every reader of that effect
  whole, wherever it is, and so does a frame in which the effect is not drawn
  (its cache unseen); a change of the named serial or of `contrast_under` (the
  item's own fill under its glyph, composited over each sample) restyles the
  item. Under Clear Air the clock and the tray glyph layers
  (`taskbar/glyph_layers.zig`: a tray item's glyph alone, in a raster of the
  same box as its body, so the two composite to the single raster when nothing
  is named) name the bar's glass (`contrastEffect`, renewed every
  `syncMaterial`). The split follows the policy, not the paint: `tick`
  reconciles `tray_split` against `glyphLayersWanted` for every shown item
  before the raster dirty gate, and a reload that changes only material
  settings must schedule frames itself (`config_runtime/apply.zig`) — or the
  transition back to Clear Air lingers theme-colored until unrelated
  activity repaints the bar. `test-glass` covers association and damage;
  `tests/taskbar_contrast.py` the pixels. A missing or unusable blur, a
  redirected pass draws the texture as it is. Every shaped mode
  test is a range: a new mode must not fall into an existing branch (mode 4
  once drew as a shadow). The gamma decode is a cubic fit, because llvmpipe
  crashes on `pow()` of the samples.
* **Owned GL beside wlroots:** wlroots draws with client-side vertex arrays, so
  any GL work of ours must put `GL_ARRAY_BUFFER` (and the rest of the state it
  touched) back before a wlroots pass runs, as `scene_pass_leave()` does; a quad
  VBO left bound makes wlroots draw half a rectangle. A border is drawn in the
  same pass as its body, never over it (`docs/plans/scene-graph-stage1.md`).
* **Commit only via `Output.commitFrameState`**, never
  `wlr_output_commit_state`. `commitIsRedundant` skips commits with no damage,
  color change, attach-render lock or cursor change; register anything new
  there. Skipped frames get callbacks from `vblank_timer`, never immediately.
  A client commit with nothing new (no attach, no damage, no remap) changes no
  node and schedules no frame: its callbacks go through the scene's
  `frame_callbacks` hook (`Output.frameCallbacksWanted`), which arms the timer
  at idle unless a frame is coming anyway. Keep it that way: a setter or listener
  that reports a change on every commit brings back a whole frame per commit.
  Build output state through `Server.buildOutputState`, including capture: the
  owned scene pass presents through GLES2 or Vulkan and keeps one swapchain
  damage history. It reads graph geometry and the buffers,
  textures and wait points of the source nodes
  (`docs/plans/scene-graph-stage3.md`, `scene-graph-stage6.md`).
* **Latches are not frame callbacks.** `Output.latch_seq` counts latching
  deadlines: a successful non-tearing buffer commit in `commitFrameState`, and
  the `vblank_timer` refresh after a skipped commit (`handleVblank`). fifo-v1
  barriers (`fifo.zig`) clear only on a latch of the surface's frame-pacing
  output, never on frame callbacks, which late render sends before it
  renders. A new commit path must go through `commitFrameState` or the
  barrier waits for its forward-progress fallback (two refreshes; the
  `rediwm-msg perf` `fifo.late` counter shows it). Releasing a held update
  applies client state: never from inside the frame or a projection walk
  (`fifo.zig` defers it to an idle callback).
* **Shapes in the owned pass** (`scene_pass.h`): a window's rounded clip, ring
  and shadow are `rediwm_scene_pass_add_*_shaped` calls, device pixels, snapped by
  the caller. The programs cost the driver about 430 KiB (a GL program costs
  130-150 KiB whatever its size), so `enable_shapes` builds them on request, never
  with the renderer; before it a shaped draw fails the pass. Blend NONE is only
  valid inside `rediwm_clip_opaque`, minus the ring (`scene_output_draw.c` draws a
  clipped item's ring-free core plain and the rest through the shape). The
  distance ramp is not area coverage (up to 18 of 208 levels at one pixel of a
  curved edge): that is expected.
* **Idle makes no wakeups:** timers only for real deadlines, workers signal an
  eventfd, `text.applySize` instead of re-sizing faces, title changes repaint
  only their span and taskbar chip. Measure with per-thread context switches.
* **Damage:** each reusable shm buffer tracks damage since its own last paint;
  never write a busy one. `panel_paint.Background` keeps the last full image
  (`paintIncremental` repairs; a buffer from `PanelBuffer.createRetained`
  carries a stamp, so only what it missed is copied in, and only the damage
  back out — pass null when drawing over the retained image); widget setters `markDirty`/`markPaintDirty`,
  moves damage old and new bounds; convert publish damage at the real raster
  scale. Compositor-owned world buffers send full damage unless reported
  (`Projection.damageBuffer` after `setBuffer`, or `presentOwned`). Cache keys
  include visual state, text, geometry and Cairo transform; round globally
  before subtracting projection group origins.
* **Projection is resolve, then present** (`projection_resolve.c`,
  `projection_present.c`, `scene_graph.h`; `projection.c` has the overview).
  `resolve` turns the source tree into typed items (kind, unrounded
  layout-space edges, composed scale, content) listed in paint order per group
  and shows nothing; `present` rounds once (`rediwm_edges_snap`, edges not
  origin+size) and turns what changed into damage events and screen damage.
  Geometry is derived only in `resolve`: a new rule (clip, opacity, fractional
  placement) is a field on the item, not a computation in `present_leaf`. A leaf
  or group leaves its `paint` list before the head is freed (`detach`,
  `destroy_group`). Buffer identity and damage are read from the source node by
  `present`, textures, single-pixel colors, wait points and opaque regions by
  the pass. A tree's rounded clip (`rediwm_projection_set_tree_clip`) is a field
  on each item (`item.clip`), resolved after the tree's own zoom and scale; an
  xdg popup lives under its parent's tree and must carry
  `rediwm_projection_set_tree_unclipped`.
* **The world has no second tree** (`docs/plans/scene-graph-stage6.md`). The
  source tree is disabled, so wlroots computes no outputs, frame callbacks,
  damage or picks for it; the graph does, with wlroots' own rules on our data.
  *Feedback* (`rediwm_projection_feedback_*`, called by the pass's `collect`):
  per build, the pixels of each client surface that nothing above hides, over
  every output; an output is active when it shows more than a tenth of that, the
  primary one shows most (the later wins a tie); `outputs_update` and
  `output_enter/leave` go out on the *source* buffer, again when an active
  output's scale, transform or subpixel changed. Frame callbacks of the world
  come from `Server.sendFrameDone`, never `wlr_scene_output_send_frame_done`
  alone; the pass emits `output_sample` on the source buffer. A layer-shell
  surface below the world (background, bottom) is no longer occluded by windows
  in wlroots' eyes: it keeps frame callbacks while covered. Workspace frames
  get their home from `rediwm_projection_set_tree_output`. Each descendant's
  resolved item inherits the output serial, including unclipped popups.
  Collection tracks opaque coverage per output so a restricted leaf can
  obscure a surface only on its home, even if output layout boxes overlap.
  Xwayland also picks against a single X11 root stack. Pointer entry gives
  the destination workspace's managed X windows priority in that stack,
  preserving their scene order. The XWM connection carries restacks and the
  Wayland connection carries seat events. Close the previous motion frame,
  wait for the XWM marker before sending input to the new workspace, and use
  the XI2 button receipt before changing the stack again. The compositor
  continues dispatching while these acknowledgments are pending.
  *Damage* is combined at sync end. Unrestricted changes use `p->pending`;
  scoped changes use the output's `projection_damage`. Reassignment damages
  the last shown bounds on the old home and the new bounds on the new home.
  A change of what a leaf itself shows is cut to what
  was visible of it at the last build (`l->visible`); a move, restyle or removal
  damages the old box (cut) and the new one; a restack damages what moved
  (`damage_restacked`), shadow footprints included; a destroyed node applies at
  once, because a capture can build before the next sync. A new kind of change
  that moves no leaf has to damage itself there (clip rims and shadows do).
  *Picks*: `rediwm_projection_node_at` (graph for the world, wlroots for the
  layout trees), never `wlr_scene_node_at` on the root. GLES2 lets go of a
  plain buffer once uploaded, so "has content" is a buffer, a texture or a
  single-pixel color (`present_leaf`, `collect`).
* **Linear passes** (`scene_pass_linear.c`):
  an output with `[[outputs]] hdr = "on"` that `output/hdr.zig` lets blend in
  linear light (headless, nested, or a display that takes HDR10; in the
  greeter, per the shown account's login snapshot, `hdr_login.zig`) is drawn through the `LINEAR` twins of the shaped programs into a
  kept FP16 image (`rediwm_scene_output_set_linear`, set before every build by
  `Server.buildOutputState`). Each frame draws only `pending_commit_damage`
  into it and then `rediwm_scene_pass_encode`s the swapchain buffer's age
  damage; scan-out or a failed frame makes the next one draw it whole. Every
  color a shader reads goes through `LIN()` (sRGB as displayed, gamma 2.2, to
  linear BT.2020, 1.0 = SDR white): a new draw kind or color uniform must too,
  or it shows too bright or dark on such outputs only. Glass blurs in FP16; a
  blur keeps the encoding it was taken in, so switching re-takes it. With no
  linear output nothing of this is compiled or allocated, and the plain
  programs compile to what they were (`LIN(c)` is `(c)`). The damage audit
  skips linear frames. `tests/hdr_linear.py`; the pass gates are in
  `scene_pass_test_linear.c`.
* **The HDR10 signal** (phase 3, `output/hdr.zig`, `hdr_policy.zig`): on a DRM
  output that takes PQ and BT.2020, `hdr.prepare` runs in `runFrame` *before*
  the build: it test-commits a 10-bit render format (XRGB2101010, then
  XBGR2101010) with the PQ/BT.2020 image description, puts both on the frame
  state, and `hdr.sync` switches the pass's encode to PQ (`sdr_white` capped by
  the EDID's suggested peak, `edid_hdr.zig`) for that same frame; the switch
  counts in `commitIsRedundant`, and `hdr.committed` (from
  `commitFrameState`) records the outcome. A refusal holds for the mode and
  setting. While the signal is on, night light is the encode's matrix
  (`night_light/color.zig` `hdrAdjust`) and the gamma table stays neutral,
  client gamma ramps fail, and software cursors are locked (wlroots'
  GLES2 cursor path ignores color transforms). No headless test reaches this
  path.
* **Client color** (`scene_pass_color.c`, `scene_pass_yuv.c`). Set the pass
  source for both textures and single-pixel surface colors. The managed
  shader decodes the straight sample and restores alpha before blending.
  The pass destination supplies absolute PQ scaling and selects SDR highlight
  roll-off. A change in desktop white or signal invalidates the retained
  image and blurs. The EGLImage for a tagged video buffer includes the plane
  modifiers, YCbCr matrix and range. Its lifetime follows the buffer addon.
  Changes to only a color description touch the node so projection damages
  its previous pixels. Live previews follow the same committed metadata.
  Preferred descriptions follow the primary visible output and its committed
  color serial. wlroots initializes late feedback objects to SDR, so
  `surface_feedback.c` refreshes them before a preferred-description query.
  `zig build test-hdr` and `tests/hdr_content.py` exercise these paths.
* **Window capture formats.** Keep the alpha-preserving SHM layout first.
  The constraints listener offers its opaque counterpart when supported,
  before the sessions see a resize. xdg-desktop-portal-wlr may negotiate
  that counterpart for opaque PipeWire consumers and then require an
  exact match in the capture source. Check both with `tests/portal_screencast.py`.
* **Captures of linear outputs are SDR** (phase 5, `capture_sdr.c`): an
  output whose frames come from the linear pass is captured from an sRGB
  encode of its FP16 image (`rediwm_scene_output_sdr_copy`, once per build),
  never from its committed buffer, which holds PQ under HDR. wlroots'
  ext-image-copy-capture output sources get a wrapped `impl` when a session
  starts (`Manager.handleNewSession`; resolve their output with
  `CaptureSdr.sourceOutput`, `toOutput()` no longer sees them), and
  `guardScreencopy` hands screencopy frames on such outputs to
  `rediwm_capture_sdr_take_screencopy`, which replaces the frame's private
  commit listener: both reach into wlroots 0.20 objects, so re-check them
  after an update. The screenshot tool and IPC `sample_pixels` read the same
  copy (`raw` reads the output's buffer). `capture_sdr_copies` in
  `rediwm-msg perf` counts them; `tests/hdr_linear.py` checks every path on
  a headless linear output, where both pictures are the same. wlroots
  negotiates shm formats from scanout. For a 10-bit shm request, encode SDR
  into a buffer matching the native swapchain format. An eight-bit FBO can
  leave a packed ten-bit GL read untouched. Both SDR buffers are allocated
  on demand and encoded once per build and depth. Screencopy substitutes
  the SDR buffer in the commit event and leaves damage tracking and frame
  cleanup to wlroots. `tests/hdr_linear.py --ten-bit-capture` checks both
  capture protocols and the screencopy buffer release.
* **Window motion** (`effects/window_motion.zig`) samples the frame before
  deformation. Liquid collisions stretch projected edges and clips without
  resizing clients. Cloth samples twelve springs from the
  grab point to the free edge. Drawing, picking and chrome coordinates share
  `rediwm_bend_offset`. Damage covers both extremes during rebound. The
  shaped pass keeps the fractional displacement across each band for
  antialiasing the sides. Keep `PassShape` in `capture/window_source.zig`
  in sync with `rediwm_pass_shape`. Bent leaves claim no opaque cover and
  temporarily skip glass because its mask assumes a straight frame.
* **Scrolling liquid** (`effects/scroll_liquid.zig`) samples the displayed
  strip view, including snap braking. For a focus reveal, subtract the
  remaining window travel from the target view. The springs never hold the
  view. `lift_fraction` caps the lower corner's lift at 55% of the frame
  on fast flicks. Measure each side's curve along its shortened height.
  The projection limit is 60% to keep the inverse bounded. `braking_impulse`
  controls its outward swing and `recovery_frequency` sets the return rate.
  Braking also loads a chain of up to four seams, starting at the leading
  pane in the destination view. Each spring follows the previous one.
  Both sides of a seam share the displacement in logical pixels, capped
  by the narrower column. Measure the bow against the full cross extent
  so different corner lifts cannot split the seam. Stacked or shorter
  windows move the seam uniformly. The gap and pressure together must
  stay within the projection's 20% side displacement limit.
  Keep `liquid_point` in `scene_graph.h` and `liquid_source` in
  `shaped.frag.glsl` in sync. Undo side travel before lift. The shader
  maps the whole frame through one basis, including its analytic shadow.
  Deformed leaves use their padded footprint for damage and claim no cover.
* **Window smoke** (`effects/smoke.zig`, `shaders/window_smoke.glsl`) uses a
  shaped GPU snapshot on an inert sibling tree. Keep the live frame pickable
  while hiding its surface, decorations and shadow together. A moving body
  follows the frame center with a damped spring. Wake samples stay in layout
  pixels. The node borrows the uniform array from a stable effect instance.
  Rebind it immediately when transferring a drag or opening to close.
  Increment the content revision and touch the buffer for changes within
  unchanged bounds. The projection damages the old and new quads.
  Refresh opening and unmaximize snapshots under dense smoke to include
  newly committed client pixels. On unmap, use the last presentation without
  synchronizing. Up to eight closing clouds stay above surviving windows
  through focus changes. A failed capture falls back to the normal animation.
  Reduced motion suppresses smoke. CRT takes priority on open and close.
* **Ghost trails** (`effects/ghost_trails.zig`) take one snapshot when a
  drag crosses the speed threshold. Four inert buffers share it below the
  live frame. Sample the path by distance in logical screen pixels and
  measure speed between position changes so idle repaints cannot trigger
  the effect. `window_motion.reset` also destroys the trail on unmap.
* **CRT transitions** (`effects/crt.zig`) play one timeline in both
  directions. Power-on uses the live frame and shares its vertical scale
  with projection picking. Shutdown samples the last presented frame
  before unmap clears it. Keep the explicit presentation sync in the
  minimize ribbon caller, since syncing in `captureWindow` during unmap
  would drop the client pixels. Shutdown takes precedence over smoke and
  the minimize ribbon. A restore during shutdown reverses from its current
  phase and releases the frozen frame.
* **Underwater** uses the wallpaper fog pass on ordinary wallpapers too.
  A negative phase skips Arctic grading. Only Arctic Blue arms the drift
  timer. Each wave records the previous window center, half size and
  corner radius. The shader measures distance from the entire outline and
  lights its crests with `relief_light`. Keep the front and band width in
  logical pixels for both refraction and old and new source-space damage.
  Run `python3 tests/window_ribbons.py` at 1× on one output for pixel
  checks of window motion, close smoke and both CRT transitions.
* **Arctic Blue's wallpaper fog** samples the same image UVs as the wallpaper,
  including its output crop and transform. `output/wallpaper.zig` advances it
  on a 67 ms deadline while the background is visible, and reports damage to
  the wallpaper leaf so glass can refresh. Keep the start of moving fog in
  `wallpaper_fog.glsl` aligned with that source-space damage bound.
* **The veil** (`rediwm_scene_output_set_veil`, driven by `reveal.zig`) is
  black drawn over every entry and under the software cursor: the session's
  fade in from black and the greeter's fade out. It exists only on DRM and
  nested outputs. A change damages the whole output and counts as explained
  damage, so glass does not re-blur for it; scan-out waits until it is 0.
* **Client buffers:** `wlr_client_buffer_apply_damage` works in place only
  without extra locks, so mark long-held locks ignorable. v4
  `attach(buffer, 0, 0)` still sets OFFSET; only nonzero dx/dy remaps. Don't
  resend unchanged `set_buffer_scale`; prefer compositor v5.
* **Desktop mode cube** (`effects/desktop_cube.zig`) uses the cover-flow
  renderer for a quarter turn on each output. Only taskbar choices start it.
  The first face holds a GPU snapshot. During collection the background,
  desktop and world layers feed the live second face with their own opaque
  cover. The wallpaper behind the cube uses the output crop. The taskbar
  and overlays stay outside both faces. The signed `fold` selects the
  shared edge for shading. The outgoing face extends under the incoming
  edge by one device pixel to avoid a translucent seam. Cancel the cube
  before opening cover flow, which shares its card texture and output state.
  Exercise both directions and reduced motion in `tests/taskbar_sections.py`.
* **Cover-flow cards** (the switcher's `cover_flow` style, `scene_cover_flow.h`)
  are panes by another name: subtree `i` has pane `REDIWM_PANE_CARD + i`, is laid
  out flat in its card's `capture` box and is composed into one shared texture
  (grown to the largest card, each card from its origin, sampling clamped to
  the part composed) right before its quad is drawn, deepest card first, where
  the `REDIWM_PANE_CARDS` shade is in the paint order. Card items neither hide
  nor are hidden by other items, take no input, and any damage over the cover
  flow's `source` redraws every card. The pane shader draws both: a card sets
  `card.x`, which turns the fold border into coverage antialiasing of the
  rounded outline (the quad reaches 1.5 device pixels past it) and mirrors the
  card below its floor line; panes pass the defaults, and their output is
  unchanged.
* **Laser projection** (`effects/laser.zig` geometry, animation and beam mesh;
  `effects/laser_scene.zig` the `Projector` and the server's `Hub`). Taskbar
  popups, Start (start mode only) and taskbar window previews
  (`taskbar/preview.zig`) grow out of their trigger: a projector moves and
  sizes the surface's own buffer node (one eased progress for position and
  size, input mapped back through `Projector.localPoint`) and draws the beam
  as a ribbon mesh (mode 5 of `ribbon.frag.glsl`) placed directly below that
  node: above its glass, so the drifting smoke never re-blurs the backdrop.
  The ribbon program is on while any projection is (`window_move.configure`
  asks `laser_scene.wanted`); `releaseAll` drops every beam before it can go.
  Every beam vertex is clipped to the inward side of the trigger's emitting
  edge. The drift is an angle the shader is periodic in, advanced at most
  every 33 ms by the hub's timer while a beam shows, never with reduced
  motion; settled, nothing else asks for frames. The drift, the rim light and
  the light around Start's and Settings' focused field use the hub's
  decorative clocks (`effects/idle_clock.zig`), not real time. After 10 s
  without input they ease to a stop over 500 ms. The moving surface and
  focused-field dots briefly brighten and fade to zero without changing
  the static rim or the insertion caret. Input
  (`Hub.noteInput`, called by `IdleManager.notifyActivity`) fades them back
  in over 180 ms at the saved phase before resuming movement. The shared
  timer stops at idle, so an open, idle surface asks for no frames.
  A new decorative loop reads it too. The caret's blink does not. A popup whose owner closes
  hands its node to the hub (`retire`): it loses its scene data and input and
  runs back into the trigger, then the hub destroys it; `outputGone` and
  shutdown finish those at once. With projection on, `popup_style` draws the
  whole box as panel at `projection_surface_opacity` (no tail) and the
  popup's glass uses `projection_blur` (`glass.Effect.setSigma`). Start (start
  mode) takes the same background opacity and stands on the popups' base
  (`taskbarPopupY` with `laser.popup_base_gap`), as do window previews.
  Not projected, Start takes the popups' tail (`popup_style.paintTail`) in
  a node of its own (`menu_present.syncChevron`) and stands where their
  panels do; glass themes, whose popups have no tail, keep it plain.
  Attach a surface's glass before its beam is placed: a beam created first
  stays inside the glass's kept blur.
  Motion (`effects/laser_motion.zig`): `scan_in` crops the surface's buffer
  (`setSourceBox`) to `laser.revealRect` and draws a reveal pass; settled,
  `passAt` gives the scan or trace pass for `projection_motion`; a scan
  runs away from the trigger, as the reveal does. Passes reach
  the shader through the ribbon `motion` uniform (scan crossings, trace
  position, strength; negative means none) and through the fan rows
  (w = 4+v scan, 6+v trace) that `laser.strip` adds; the hub's 33 ms timer
  runs them only while `Hub.motionAllowed`. Passes are timed from when both
  the opening and the outline tracing have finished
  (`laser_motion.restingSince`). The scan line is the projection's only
  foreground effect: its own node above the surface (`laser.scanOverlay`).
* **Widget projection** (`effects/laser_focus.zig`): on a settled projected
  surface the laser lights the control under the pointer. The host passes
  `ui.input.projectionTarget` (the interaction surface's eligible target by
  value: id, visible clipped bounds, corner radius; never a widget pointer)
  to `Projector.focusWidget` on pointer events and every frame, null during
  a press or drag; the projector ignores it while opening or closing (not
  while the outline traces). A faint, ray-free cone goes below the surface
  (`Projector.restack`, after the material, orders every mesh there; nothing
  else moves them, or two would swap places every frame), and a thin outline goes above.
  Both work with emitter smoke and popup materials off. The cone uses the
  haze and drift settings. They move meshes only. Start is the first host;
  a popup with a widget tree needs only the same two calls.
* **Popup background materials** (`effects/popup_material.zig` presets and
  mesh, `effects/material_scene.zig` the per-surface `Material`). A material
  is a ribbon mesh (mode 5, w = 12+v) on its own node directly below the
  surface's buffer node, so above the beam and glass and below every control;
  it reads the node's placement each frame (call `sync` after the projector
  or slide has placed it) and takes no input. `popup_style.surfaceFor` and
  `rootAlpha` leave the root fill out wherever `material_scene.current` is
  non-null; widgets keep their own backgrounds. It moves only its mesh: the
  hub's drift timer runs while a material drifts, never with reduced motion
  or `popup_material_animated` off. Smoke exists only with materials on:
  off, every popup is solid (the theme's fill, or the projection's opacity)
  and `popup_material.beamHaze` gives the opening beam none either. The haze
  and drift controls still apply to the independent hovered-control cone. A retiring popup hands its
  material to the hub with its node (`Material.take`). Without the ribbon
  program every popup keeps its theme background. A new preset is one
  `popup_material.registry` entry and its `types.PopupMaterial` name.
* **Scene nodes** live in `node_core.h`, `node.c` and the Zig mirror
  `node.zig`. RediWM owns tree order, geometry, input predicates and
  attachments. Keep the C and Zig layouts in sync. Use `node_attachment.h`
  for an extension on a RediWM node. Its destroy callback must detach
  before freeing the containing object. A wlroots surface or buffer keeps
  its backend addon set.
* **Content lifetime** follows the owner. `node_wlr.c` holds production
  buffer locks, uploaded textures and timelines. Native image leaves retain
  Pixman references, including DMA-BUF attachment lifetimes. A native
  commit can remain queued behind an acquire point or wait for a parent
  commit. Keep the applied image intact until the replacement takes effect.
* **Projection** uses `scene_graph.h` for scene items, buffer properties,
  snapped edges and mapping layout points back to buffer-local coordinates.
  The production world resolves groups and picks with `Projection.nodeAt`.
  Client surfaces have `buffer.surface` and use the bindings in
  `node_surface.c`, `node_subsurface_tree.c` and `node_xdg_shell.c`.
  The native adapter builds its visible stack with the shared node traversal
  and resolves a scene item for each buffer. Compositor-owned leaves do not
  have a client resource. Both renderers consume the same resolved bounds.
  Keep protocol surface feedback and output membership on client leaves.
* **Invalidation** follows the scene change hook. A sync resolves only the
  top-level subtrees whose nodes changed, and nothing when no group and no
  camera changed. A change no setter can see must call `Node.touch`. Groups
  depending on other groups' geometry, such as glass, are walked on each
  sync. The `-Ddamage-audit` build logs stale items. The scene serial lets
  input skip presentation sync until something changes.
* **Late rendering is opt-in** (`[compositor] late_render`; glue in
  `output/late.zig`, model in `late_render.zig`). Off, nothing in the frame path
  changes. On, a frame event that finds work and a trusted presentation
  timeline (vsync + hardware clock, a stream of frames, no VRR/tearing) is
  deferred: frame callbacks go out *then* so clients answer inside the wait,
  `late_timer` runs `runFrame`, which takes the plan and skips its own
  post-commit callbacks, and frame events meanwhile are ignored. Frames after
  idle always render at once. The deadline is `vblank - worst recent
  cost - margin`, cost = max(CPU to commit, build + GPU elapsed from
  `server.gpu_recent`); a missed vblank grows the margin, three in two seconds
  pause it with backoff. Headless presents synchronously and nested pipelines
  are deeper, so only `late_render_tests.zig` and a DRM run reach the engaged
  path (`tests/frame_latency.py`).
* The renderer's EGL context stays current once a pass has run
  (`scene_pass_enter`): never unbind it, or every wlroots upload goes back to
  bind, flush and unbind.
* **Explicit sync.** Each output that samples a commit registers its own
  release point. Only presentation feedback follows the pacing output.
  A headless output uses the renderer's DRM fd for GPU completion. Only
  backends with a display release timeline can scan out explicit-sync
  buffers. Unplug must leave pending GPU reads fenced. Other GPU reads use
  `ReadFence`, CPU reads check `AcquireWait.ready`. Screenshot and IPC pixel
  reads lock composition even on SDR so cropping and acquire waits apply.
