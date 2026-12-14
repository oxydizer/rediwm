# Taskbar adaptive contrast: remaining foreground controls

Status: architecture and batch order accepted by the owner (2026-12-10), with
the decisions recorded under "Owner decisions". D0+D1 start once the clock's
remaining native qualification is complete. D2–D4 start only after the D5
measurement checkpoint.
Predecessor: the Clear Air clock experiment in
[taskbar-surface-material.md](taskbar-surface-material.md), qualified natively
at `afc8b960` (GLES2, nested).

## Goal

Under Clear Air, each remaining monochrome taskbar foreground element turns
black over light content and white over dark. Each control makes its own
uniform decision. Elements:

- system tray icons;
- the start button logo;
- application button (chip) titles;
- other monochrome indicators.

Full-colour application icons and semantic colours keep their colours.

## Constraints carried over

- No GPU readback.
- No CPU repaint because the backdrop changed.
- No new render targets, timers or idle frame requests.
- Damage stays driven by real changes.
- The existing mechanism is reused: a node names the bar's glass by serial
  (`contrast_effect`), and shaped mode 4 samples five points of that glass's
  blur under the node's box.
- Vulkan stays on the ordinary draw (separate batch).
- Every element falls back to its theme colour when materials are not Clear
  Air, the glass has no usable blur, or the pass cannot do it.

## What the source shows

Mode 4 recolours every covered pixel of a texture. The clock works because its
raster is text over transparent pixels. Every other control mixes glyphs with
pixels that must keep their colour:

| Control | Raster today (one buffer node each) | Must keep colour |
|---|---|---|
| Tray (wifi, wired, volume, power, desktop mode) | Hover pill (`paintTrayPixel`, `hover_fill × hover`), then the icon in `lerp(tray_icon, tray_icon_hover, hover)`; the icon shrinks with `press` | Alerts: muted volume and offline network draw in `danger`, which blinks dimmer offline |
| Input source tray item | Hover pill, then text label | none |
| Transfers tray item | Hover pill, then strokes and track (icon colour, track at 22 % alpha), progress arc in `accent`, attention dot in `accent`, failure dot in `danger` | Arc, dots |
| Start button | Hover or open highlight (`start_button_hover`, transparent at rest), open indicator dot (`start_button_indicator`), logo tinted by `start_button_logo_color`, or the "R" fallback glyph, or a custom `start_button_icon` | Indicator dot; a custom full-colour icon |
| Chips | Themed button body (`chip_button.paintBody`: surface, relief, hover elevation, selected tint, proximity glow, attention outline in `danger`), full-colour icon tile, title (`chip_text`, with title-only column repaints) | Body, icon tile, attention outline |
| Battery | Badge: border, background, level fill (`full`, `low`, `critical`), shimmer, charging bolt | Level fill and its colours |
| Capture indicator | `danger` pill ("Stop sharing") | All of it (semantic) |
| App tray (StatusNotifier) | Application icons | All of it (full colour) |

## Design

### 1. Glyph layers

Each adaptive control gets a second buffer node directly above its existing
one:

- The glyph layer holds only the monochrome glyph, painted in the colour
  painted today (alpha is coverage).
- The existing node keeps everything else: pills, bodies, tiles, dots, fills.
- Only the glyph layer names the glass.

Because each control has its own glyph node, it has its own sample box, so
its decision is its own and uniform across it.

Fallback is pixel-identical to today. The glyph layer composites over the body
exactly as the glyph is now drawn over it in one raster (premultiplied over,
same order). A regression compares the two-layer composite with the current
single raster.

The split is a one-off structural change. It repaints only on the state
changes that repaint today (hover, press, title, level). A backdrop change
repaints nothing.

### 2. What lies under a glyph: the `under` colour

A glyph over its own translucent fill (hover pill, start highlight, chip body)
should be judged against that fill over the glass, not the glass alone. The
node therefore also carries `contrast_under`: the premultiplied colour of its
own flat fill beneath the glyph (for chips, the button surface for its state
without relief or glow). The clock's value is 0.

At each of the five taps, mode 4 composites `under` over the blur sample
before taking luminance. This is the same "over" the pass does, decoded with
`LIN()` in linear passes.

- When hover or press animates `under`, the decision moves smoothly with it.
  No threshold pop from switching modes.
- An opaque fill makes the decision follow the fill. A transparent one makes
  it follow the glass.

No new uniform slot is needed. In texture modes the `color` uniform is
computed and then overwritten, so mode 4 can carry `under` in it. There are
no `.def` or std140 layout changes; the shaders are regenerated with the
pinned glslang.

The node field changes with hover. That restyles (damages) only that glyph's
box, which the hover repaint already damages today.

### 3. Semantic states suspend adaptation

While a glyph shows a semantic colour, its layer names no glass
(`contrast_effect = 0`). The name change restyles it whole. This covers:

- muted or offline tray alerts, including the offline blink, which keeps
  blinking in `danger`;
- a custom start icon without `start_button_logo_color`;
- any transfers state other than idle.

Semantic parts that sit beside a glyph stay in the body layer and keep their
colours: the start indicator dot, the chip attention outline, the battery
level fill.

### 4. Policy

`taskbar/paint.zig` `clockContrastEffect` generalises to
`contrastEffect(preset, presentation, serial, element_state)`. It is pure and
unit-tested. `syncMaterial` applies it to every glyph layer each sync, so a
recreated glass is picked up at once. `hideMaterial` clears all of them.
Elements not in this plan (capture, app tray, chip icon tiles) never get a
glyph layer.

### 5. Damage

There is no new mechanism. A re-blur damages every reader of the glass
whole, and a missing glass damages them once (`scene_output_contrast.c`).
Moves, reveal, chip scrolling and flips already damage old and new boxes.
`under` and name changes restyle one glyph box.

Glyph layers get the same reveal opacity (`applyReveal`), tree clip and chip
clipping as their body nodes. A regression checks that a partly revealed or
scrolled control is clipped identically in both layers.

## Batches

| Batch | Scope | Tests |
|---|---|---|
| D0 renderer | `contrast_under` on `rediwm_buffer` and `rediwm_content` (equality, projection copy); `under` in `rediwm_scene_pass_add_texture_contrast`; mode 4 composites it per tap | `gate_backdrop_contrast` gains cases: opaque light fill over dark glass → black; translucent fill → mixed decision; linear twin. Projection restyle test for `under` |
| D1 tray | Glyph layers for wifi, wired, volume, power, desktop mode, input source; transfers while idle only; alert suspension; `under` from the hover pill | Two-layer vs single-raster pixel equality at scales 1, 1.25, 1.5 and 2; alert names no glass; hover changes `under` without a backdrop repaint; policy unit tests |
| D2 start button | Logo layer (tinted logo or "R" glyph); custom untinted icon excluded; indicator dot stays in the body | Equality; exclusion; open/hover `under` |
| D3 chip titles | Only in themes passing the resting-alpha gate (≤ 0.25, to be confirmed); a title node per chip; the title-only repaint path moves onto it; `under` = chip surface for its state; horizontal bars only (vertical and icons-only have no titles) | Equality incl. title-only repaints; clipping under scroll, flip and reveal; per-chip independent decisions in `test-glass` (two chips over light and dark glass sample separately) |
| D4 battery | Border and monochrome charging bolt into a glyph layer; level fill, background and shimmer stay | Equality; level colours unchanged |
| D5 measurement and qualification | GPU time per frame (`scene_baseline.py` GPU timing) with all layers adaptive versus clock only; scene item counts; raster memory; idle frames; threshold consistency between neighbours | Native visual matrix: the remaining clock items, plus hover, alert, chip scroll and title changes |

Order: clock native qualification → D0 + D1 → D5 measurement checkpoint
(mandatory) → D2 → D3 (after the threshold is confirmed) → D4.

## Cost estimate

- **Scene items:** up to 6–7 tray layers, 1 start layer, 1 per chip, 1 battery.
  Each is a small premultiplied draw over its glyph box.
- **GPU:** 5 taps on the quarter-size blur, only for covered fragments
  (transparent fragments skip sampling). Glyph areas are a few thousand device
  pixels each. D5 measures the cost rather than estimating it.
- **CPU:** no new repaint triggers. Tray glyphs in adaptive mode could skip the
  hover colour lerp, which removes repaints.
- **Memory:** about one extra glyph-sized raster per control. Chip title
  rasters span the title rect only.

## Alternatives rejected

- **Recolour by key colour in the shader** (only pixels matching the theme
  foreground): antialiased glyph edges over a hover pill do not match the key,
  and they leave fringes. Full-colour icons can contain the key colour.
- **Suspend adaptation while hovered or pressed instead of `under`:** pops
  between theme colour and black or white at the threshold during the hover
  animation.
- **Per-pixel adaptive colour:** breaks the requirement of one uniform colour
  per control, and multiplies taps.

## Owner decisions (2026-12-10)

1. **Fill included.** The control's own fill (`under`) is composited per tap
   (design §2). Adaptation is not suspended while hovered or pressed.
2. **Transfers: idle only** for the first implementation. The glyph layer
   names the glass only while the summary shows a plain arrow: no active
   transfer, no attention, no failure. Any other state names no glass, so the
   arc, track and dots draw exactly as today in theme and accent colours.
3. **Chip titles only on sufficiently transparent buttons.** Theme-defined
   title colours stay on opaque buttons. The threshold is below.
4. **Battery included:** the border and the monochrome charging bolt go into
   a glyph layer (D4). The level fill (`full`, `low`, `critical`), background
   and shimmer keep their colours in the body layer.
5. **Independent decisions between neighbours are accepted.** No CPU-managed
   tolerance or hysteresis state.
6. **StatusNotifier application icons stay excluded.**

### Proposed chip opacity threshold (to confirm before D3)

A theme qualifies for adaptive chip titles when the **resting** alpha of
`taskbar_surface` is **≤ 0.25**. Hover, pressed and selected states do not
re-evaluate the gate; their fill only changes `under`. So no state change
mid-animation switches between adaptive and theme colour, and a hover never
pops.

Rationale:
- At 0.25 or below, the glass still makes up at least three quarters of what
  lies under a title.
- The shipped themes split cleanly at that value:

| Resting `taskbar_surface` alpha | Themes | Adaptive titles |
|---|---|---|
| 0.025–0.045 | rediwm-dark, rediwm-light, graphite-amber, graphite-scarlet, amber-dusk, lime-dusk, rose-dusk, teal-dusk, gruvbox-ember, gold, candy-arcade, chamfer-blue, redi-blue; built-in default 0.025 | yes |
| 0.20 | classic-95 | yes |
| 0.40 | amber-dawn, paper-slate | no |
| 0.55 | arctic-blue | no |
| 1.0 | blackout, redi-mocha | no |

The value is a named constant next to the policy, with a unit test over the
shipped themes, so a new theme's classification is visible in review.

## Additional requirements (owner)

- **Pixel equivalence when adaptation is off.** For every split control, the
  two-layer composite with no glass named must equal the single raster
  painted today: same premultiplied over, same order. It is tested at scales
  1, 1.25, 1.5 and 2, for every state the control paints (rest, hover, press,
  alert, transfers states, start open).
- **No unnecessary glyph buffers or rasterization:**
  - A glyph layer exists only for a control that can adapt: shown, in the
    eligible set, and in a qualifying theme for chips.
  - A layer that cannot adapt now (Clear Air not active, materials off, the
    control excluded or suspended) is not allocated. Its glyph stays in the
    body raster as today, so nothing is painted twice.
  - Switching between split and combined happens only on the material,
    theme or semantic changes that already repaint the control.
  - Glyph rasters cover the glyph's own box, not the control's hit area.
  - In adaptive mode, glyph colour animation (the tray hover lerp) is not
    repainted, because the shader replaces the colour. Only `under` changes.
- **Hover transitions near the threshold (D1 tests):**
  - A renderer gate drives `under` through a hover ramp over a glass blur
    whose luminance sits just above, then just below, 0.179. Each step's
    decision must be the one computed from the composited luminance. The
    whole control must be one colour at every step. Across the ramp the
    colour must change at most once, at the crossing.
  - A `test-glass` case checks that each step's `under` change damages that
    tray glyph's whole box and nothing else.

## D5 measurement checkpoint (mandatory before D2–D4)

The two configurations run the identical workload on the same build, output,
scale, theme and wallpaper. Only the set of named controls differs:

- **A:** clock only.
- **B:** clock plus tray (D1).

Each runs on GLES2, nested and native, at scale 1 and 1.5.

The workloads are scripted through IPC and repeated: idle desktop; a window
dragged across the bar; a light/dark window swap under the bar; tray hover
sweeps; reveal/auto-hide cycles.

| Metric | Source |
|---|---|
| Incremental GPU time per frame (B − A) | Scene baseline GPU timing (`tests/scene_baseline.py`, `gpu_timing_available`) |
| Draw calls per frame, total and taskbar | Pass draw counter, to be added in D5 if no existing counter separates them |
| Texture memory: taskbar raster bytes, glyph layer count and bytes | Taskbar raster accounting (`stats.recordTaskbarPaint` sizes), summed per configuration |
| CPU frame preparation time (collect, decide, build) | Existing output frame timings / perf stats |
| Idle frame activity | `output_commits` and frame requests over a fixed idle interval; must equal A's (zero on a stationary desktop) |

The results and the go/no-go for D2–D4 are recorded here.

## Qualification harness

`tests/taskbar_contrast.py` covers the clock's remaining qualification and is
the base for D1–D4 and the D5 workloads:

- **Controls.** `CONTROLS` lists the adaptive controls. D1–D4 append theirs,
  and every scenario then covers them.
- **Profiles:** scale 1, 1.5, rotated 90°, two outputs.
- **Scenarios:**
  - light/dark;
  - mixed (with a partial against full redraw comparison);
  - moving window;
  - partial damage (partial against full);
  - independent outputs;
  - auto-hide/reveal transitions;
  - material switching by reload;
  - no-glass fallback;
  - idle frames against the materials-off baseline (same glass and blur).
- **Backgrounds.** They never reach the luminance extremes of black or white
  ink. A control's colour is read from which extreme its pixels reach, and
  it must be one of them.
- **Full redraws.** Switching between two wallpaper files with identical
  pixels redraws every output whole, which gives the reference for partial
  damage.
- **Theme colour.** A theme-colour fallback is recognised by ink that stays
  the same over light and dark backgrounds.
- **Workloads.** `WORKLOADS` (idle, drag across bar, light/dark swap, reveal
  cycles) and `Session.measure` are the building blocks for the native D5
  measurements, which are kept separate: headless numbers are behavioural
  only.

## D0+D1 implementation (2026-12-10)

Authorized after the clock's native qualification (19/19 at `7639dd8b`).

### D0: renderer

- `rediwm_buffer.contrast_under` (`Buffer.setContrastUnder`): premultiplied
  sRGB as displayed, carried in `rediwm_content`, so a change restyles only
  that node.
- `rediwm_scene_pass_add_texture_contrast` takes a `rediwm_pass_contrast`
  (blur and fill). Mode 4 reads the fill from `color`, which texture modes
  otherwise overwrite, so the uniform layout is unchanged.
- Each tap composites the fill over the blur sample before taking luminance
  (`LIN()` in linear passes).

### D1: tray

- **Layers.** `taskbar/glyph_layers.zig` (pure, unit-tested) decides:
  - The bar paints glyph layers when taskbar materials are on, Clear Air is
    chosen, it has glass, and the renderer is GLES2.
  - Transient states (parked, fullscreen, a conventional fallback) only stop
    naming the glass, so the layers are not repainted for them.
  - An item adapts unless it is in alert (muted volume, offline network) or
    is a busy transfers item.
- **Glyph node.** Each tray node has a glyph node directly above it
  (`tray_glyph_nodes`). It has no raster and is disabled unless its item is
  split.
- **Painting.** `renderTray` paints the body (pill only) and the glyph alone
  (`Layers` in `renderPartChecked`).
- **Glyph raster box.** The glyph raster has **the body's box**, not the
  glyph's own (a change from §Additional requirements): a raster with
  another origin lands on another device-pixel phase at fractional scales and
  antialiases differently, which would break pixel equivalence. The cost is a
  raster the size of the tray item's, mostly transparent.
- **Glyph reuse.** The glyph raster is repainted only when `glyph_layers.key`
  changes. The key covers kind, box, bar size, scale, part position, press,
  colour, volume icon, desktop mode, transfers direction and input label. A
  hover step therefore repaints the pill alone, and the glyph's `under`
  (`hoverUnder`: hover fill × hover, premultiplied) follows it.
- **Naming the glass.** `syncMaterial` names the glass on split glyph layers
  only, and `hideMaterial` clears them.

### Tests

- `glyph_layers` unit tests: policy, fill, key, and the premultiplied `over`
  rounding.
- `taskbar/tests.zig` pixel equivalence: a tray item painted as one raster
  against body plus glyph composited with `over`, within one level, at scales
  1, 1.25, 1.5 and 2, hover 0, 0.5 and 1, press 1 and 0.92.
- `gate_backdrop_contrast`: a fill over the blur, and a hover ramp near the
  threshold (one colour, at most one turn).
- Projection: a fill change restyles the node.
- `tests/taskbar_contrast.py`:
  - The tray items (desktop mode, power, volume) join `CONTROLS`, so every
    existing scenario covers them.
  - `tray_hover`: live hover in and out over grays around the threshold, one
    colour per frame and at most one turn.
  - `tray_lifecycle`: items removed and added back by reload leave no glyph
    behind and adapt again.
  - `tray_alert`: a muted volume keeps its danger colour, if an audio service
    exists.

### D0+D1 regression investigation (2026-12-10)

The D0+D1 qualification run failed 19 of 23 scenarios. All three observed
batches (clock white over light, volume classified `none`, auto-hide
timeouts) had one harness origin: the D1 harness change wrote
`taskbar_items` lists that the parser fail-closes on (every non-optional
item must be named), so the compositor rejected the whole session
configuration and ran on defaults — materials off, auto-hide off, the
default item set. The original clock-only harness passed 19/19 against the
unchanged D0+D1 executable, proving the renderer and tray code had not
regressed. The harness now writes complete lists, verifies
`get_config_status` after every load and reload (a rejected file is a
hard error, not silent defaults), restores its runtime wallpaper after
each reload (a reload re-reads a file that does not name the
non-persisted wallpaper), and starts the private PipeWire fixture from
`hardware_keys.private_audio` for `tray_alert`, whose mute previously
timed out against no audio service at all.

Two production defects surfaced once the harness actually exercised the
reload paths, both confirmed by instrumentation and fixed:

- **A material-only reload scheduled no frame** (`config_runtime/apply.zig`
  diffed ribbon demand but no material settings): the presentation
  transition and the glyph-layer policy lingered until unrelated
  activity. `applyDiff` now schedules frames when any of
  `taskbar_material_enabled`, `popup_material_enabled`, `popup_material`,
  `popup_material_intensity` or `popup_material_animated` changes.
- **The glyph-layer split never reconciled back to Clear Air**
  (`taskbar/tick.zig`): under another presentation a render flattens
  every tray item to one raster (`tray_split` false); returning to Clear
  Air marked nothing dirty, so `render` never ran again, `syncMaterial`
  named no glyph, and the tray stayed theme-coloured (the clock, named
  unconditionally, adapted) until an unrelated event repainted the bar.
  The tick now reconciles `tray_split` against the wanted policy for
  every shown item before the raster dirty gate, so a frame after the
  reload repaints what the policy moved — with no idle cost when nothing
  differs.

`material_switching` (its message suspected this from the start) and
`idle_frames` are the regression scenarios for both. Qualification after
the fixes: 23/23 scenarios, Debug and ReleaseSafe; `zig build test`,
`test-glass` and `test-scene-pass` pass; the taskbar suites
(`taskbar_auto_hide`, `taskbar_title_repaint`, `taskbar_peek`,
`taskbar_perf`, `tray`) pass and show no added idle frames or paints.
`tests/taskbar_sections.py` fails on HEAD itself (desktop-mode menu row
click; reproduced identically in a HEAD worktree), and the Qt6 palette
probe of `app_colors.py` fails without `qt6ct` installed — both
pre-existing, neither related to this work.

### Next

D5 measurement is due now; D2–D4 have not started.


## D5 checkpoint closure (2026-12-10)

Owner accepts D0+D1 performance and native visual behavior. D2–D4 may
proceed in order; the D3 resting-alpha threshold still requires confirmation.

### Method and evidence

Two detached Debug builds from `5cf6c901`'s successor `9feff665`
differ only in the clock-only glyph-layer policy. Diagnostic builds from
`eecb0d29` add symmetric temporary probes. No production instrumentation
is committed. Headless GLES2, scales 1 and 1.5, alternating AB/BA,
two repeats per condition. Diagnostic smoke: two steps; timing: ten steps.
Both runs completed 40 sessions, with no late steps or failed commits.

Raw local artifacts: `zig-out/test-artifacts/d5/{builds,diagnostic-builds,diagnostic-smoke,timing}.json`.
Timing results below are medians of per-run p95 values, in milliseconds.
A = clock only; B = clock plus eligible tray.

| Scale | Workload | CPU A | CPU B | GPU A | GPU B | Commits A/B |
|---|---|---:|---:|---:|---:|---|
| 1 | Idle | 1.743 | 1.991 | 0.05208 | 0.05276 | 2/2 |
| 1 | Move | 0.852 | 0.798 | 0.11658 | 0.11780 | 11/11 |
| 1 | Swap | 0.588 | 0.714 | 0.13736 | 0.13774 | 12/12.5 |
| 1 | Hover | 1.175 | 1.202 | 0.04860 | 0.05172 | 120/120.5 |
| 1 | Reveal | 0.525 | 0.547 | 0.11596 | 0.11364 | 287.5/286 |
| 1.5 | Idle | 2.382 | 2.373 | 0.05434 | 0.30541 | 2/2.5 |
| 1.5 | Move | 1.097 | 1.207 | 0.12442 | 0.12994 | 11.5/11 |
| 1.5 | Swap | 0.909 | 0.618 | 0.18168 | 0.18180 | 12.5/12 |
| 1.5 | Hover | 1.944 | 2.109 | 0.05048 | 0.09433 | 120/120 |
| 1.5 | Reveal | 0.518 | 0.531 | 0.11936 | 0.12284 | 288/288 |

Diagnostic smoke: three additional split layers; estimated RGBA glyph
storage 18,480 bytes at scale 1 and 41,712 at scale 1.5. No glyph
rerasterizations after warmup. Hover repaints bodies rather than glyphs.
Instrumented scene-pass draw counts A/B at scale 1: idle 4/5, move 30/36,
swap 26/33, hover 106/135, reveal 472/610. At scale 1.5: 4/5, 38/44,
26/33, 99.5/122, 472/610. These are workload totals, not all GPU draws.
Adaptive submissions are not necessarily actual GPU draw calls.
Both builds preallocate tray scene nodes; split layers add no nodes
relative to A. No consistent increase in output commits.

### Acceptance and limitations

Owner installed the branch at `eecb0d29` using the Arch ReleaseSafe
PKGBUILD, enabled Clear Air and taskbar materials in configuration, and
reported correct visual behavior and smooth operation without perceptible
GPU issues on the native desktop (RX 6700 XT, GLES2 environment).
Native quantitative GPU timings and the full native visual matrix were
not collected. Headless timing has only two repeats; idle p95 in particular
has too few frames for reliable inference. Texture bytes are estimates,
not driver allocation measurements. CPU frame time is not isolated
preparation time. Diagnostic logging perturbs timing and is excluded from
the timing builds. Raw median/p99 availability must be checked in the
local JSON before reporting those values.

Owner accepts these limitations for D0+D1. Repeat targeted measurements
if later layers introduce a regression. Vulkan remains theme-colour
fallback until parity is implemented after D2–D4. The Control Center
taskbar-material toggle remains required before merge.

## D2 qualification checkpoint (2026-12-11)

Debug build and unit tests passed at `0ac4a729`. Native host headless
GLES2 contrast suite: 25 passed, zero failed or skipped (scale 1: 12;
scale 1.5: 7; rotated: 3; dual: 3). Start logo policy passed at both
scales. Appearance suite stopped at the Qt6 palette probe, reproduced
identically on master `d52ee643` and reported as issue #251. No assertion
was weakened. This is an independent baseline failure. Native interactive
visual checks and release qualification remain pending. D3 resting-alpha
threshold requires owner confirmation before implementation.

## D3.5d: taskbar backdrop integrity (2026-12-12)

Investigation of the taskbar surface flicker when a floating window moves
towards, across or away from the bar under Clear Air (batch D3.5d.1–.4).
The earlier title-glyph flicker did not reproduce again; the surface
flicker remains, in recordings with shadows on and off. Shadows are not
necessary for it. The recordings do not establish whether the backdrop
changes are legitimate optics or incorrect rendering, so this batch
establishes the mechanism first and defers any production correction.

### What the source audit confirmed (D3.5d.1)

Complete path from window movement to presentation, with the
reproduction's geometry (bar 44 px, sigma 24, capture pad 72, quarter-size
image 292×47):

- **Stacking.** The root trees are created background → desktop → world →
  taskbar → overlay → ime → lock (`server/setup.zig:79-88`): the taskbar
  composites *above* world windows. A floating window is below the bar's
  glass effect in paint order, so the bar's blur legitimately reads the
  window as it slides under the bar and as it crosses the 72 px padded
  strip above it (`scene_output_collect.c:131-147` builds the padded
  region; entries the blur reads stay collected even where hidden,
  `reads`, `scene_output_collect.c:101-103`).
- **Backdrop reconstruction.** `render_effect()` (`scene_output_draw.c:125-210`)
  replays the entries below the effect bottom-up into a scratch image
  cleared opaque (`scene_pass_backdrop.c:43-44`), culls within the region
  exactly as the screen is culled — an item hidden by an opaque item
  above it (below the glass) is skipped (`scene_output_draw.c:148-172`)
  — then blurs separably with reads clamped to the part of the region
  inside the buffer (`scene_pass_backdrop.c:76-92`). Verified: the
  opaque-cover culling is resolution-independent (decisions are in device
  pixels; only the image is quarter size), the redirected scissor rounds
  outward (`scene_pass_front.h:64-71`), and the composite's mappings
  (`bmap`, `fmap`, `local`) are region-relative and identical between the
  redirected capture and the screen (`shaped.vert.glsl`,
  `scene_pass_draw.c:55-86`, `scene_pass_backdrop.c:120-137`).
- **Self-inclusion and recursion.** The bar's effect node is created below
  the body node and is never re-placed (`glass.c:111-138`,
  `Taskbar.zig:315`); the Clear Air mesh and every glyph node sit above
  the effect (`material_scene.zig:132-135` inserts immediately below the
  body, i.e. between body and glass). Under Clear Air the mesh draws
  nothing at all (`popup_material.zig:34-38, 74-76`), so the visible bar
  surface is exactly the glass composite plus the outline-only body
  raster. Capture replays only entries *below* the effect
  (`scene_output_draw.c:169-170`), and adaptive contrast is disabled
  inside a capture (`scene_output_draw.c:399`), so the bar captures
  neither its own surface nor its glyphs and cannot recurse.
- **Invalidation.** `scene_output_decide_effects()` re-takes a blur when
  its region or sigma changed, when a damage event of a leaf *below* the
  effect meets the padded region (`at > here`, position test
  `scene_output_effects.c:114-121`), when damage no event explains meets
  it (`:122-124`), or when a lower effect re-blurs within it (`:126-132`).
  A window moving within the padded region therefore re-takes the bar's
  blur every frame — correct and expected. The re-blur damages the effect's
  whole box and every adaptive reader of its serial (`:141-147`), which
  reaches the damage ring and the pending commit damage
  (`scene_output.c:444-461`).
- **Holds.** A plain titlebar drag holds only the *dragged window's* glass
  (`input/grabs.zig:205-210`); the bar's glass is held only by camera
  motion (`world/camera.zig:62-65`, `output/frame.zig:336-337`). During a
  window drag the bar's blur is therefore re-taken per frame. During
  camera motion (edge pan, overscroll, workspace strip glides) every
  glass is held: the bar keeps its old blur (`carried`,
  `scene_output_effects.c:103-139`) and **refreshes it in a single frame
  when the hold ends** (`:104`, `scene_outputs.c:85-87`).
- **Failure recovery.** A failed frame keeps all damage, invalidates every
  seen cache and repaints the output whole (`scene_output.c:565-573`,
  `:47-53`), so a transient failure produces one corrected frame, not a
  sustained flicker.

### Confirmed defects

None. Every mechanism the audit traced behaves as designed for the
reported scenario. In particular the per-frame re-take during a window
move is *correct*, and the blur's content changing as a window crosses
the padded strip is the designed optical behaviour, not a defect.

### Remaining hypotheses (ranked, each with its discriminator)

1. **End-of-hold refresh.** During camera motion every glass is held; the
   bar shows a stale blur and one frame after the hold ends the true
   backdrop appears at once — an abrupt whole-surface transition like the
   recording's 10–11 s olive→dark-gray change. Repeated hold
   engage/release near an edge would look like flicker. Discriminated by
   experiment B with the hold override (below): if the flicker stops only
   with held blurs re-taking too, this is the source.
2. **Cache lifetime / missed re-take.** A condition the attribution misses
   (an event attributed above the effect, a carried blur that should not
   have been) leaves the bar showing stale content that later corrects
   abruptly. Discriminated by plain experiment B.
3. **Output damage history.** A swapchain buffer presents pixels the
   damage ring believes current but a missed region left stale.
   Discriminated by experiment A (a full repaint rebuilds every buffer
   wholly each frame).
4. **Capture correctness at native timing.** A defect only in conditions
   the headless sweep does not reach (real vsync cadence, DRM scanout
   rotation, an interactive grab). If no experiment resolves the flicker,
   the capture itself is suspect and the next batch instruments capture
   geometry and per-frame content identity.
5. **Legitimate optics.** The recordings may show the designed behaviour:
   a window's blurred image sweeping through the bar's backdrop, with the
   surface change misread as a defect. The owner's native comparison
   against a photograph of the same wallpaper unblurred decides this.

### Diagnostic experiments (D3.5d.2)

`REDIWM_D3_EXPERIMENT`, read once per process, disabled by default; the
build is byte-identical in behaviour with it unset. Selection is logged
once (`D3 experiment ... active`), never per frame.

| Value | Output repaint | Backdrop refresh |
|---|---|---|
| unset | normal | normal (control) |
| `A` | full, every frame | normal |
| `B` | normal | forced, every frame; held blurs keep their carry |
| `C` | full, every frame | forced, every frame |

`REDIWM_D3_HOLD_OVERRIDE=1` combines with `B`/`C` to re-take **held** blurs
too. This deliberately overrides hold semantics (a held blur exists to
stay cheap during camera motion); it is separately selectable for that
reason and does nothing without a forced refresh.

A forced refresh goes through the normal decision's damage path, so the
affected surface and its contrast readers are damaged every frame and the
effect-below dependency ordering is preserved (the forcing happens after
the held/carried decision in the same bottom-to-top walk). No
unconditional full repaint or forced refresh exists outside these
variables. Exact commands (nested or native):

```bash
REDIWM_D3_EXPERIMENT=A rediwm            # experiment A
REDIWM_D3_EXPERIMENT=B rediwm            # experiment B
REDIWM_D3_EXPERIMENT=B REDIWM_D3_HOLD_OVERRIDE=1 rediwm   # B + held blurs
REDIWM_D3_EXPERIMENT=C rediwm            # experiment C
REDIWM_D3_EXPERIMENT=C REDIWM_D3_HOLD_OVERRIDE=1 rediwm   # C + held blurs
```

`rediwm-msg perf` shows `glass_reblurs` rising every frame under B/C while
anything shows glass, which confirms the experiment took effect. Cost: A
gives up damage tracking for the frame (a full-output draw per commit), B
re-blurs every effect per frame; both are diagnostics only.

Interpretation, per the batch instructions: A resolving points at output
damage and buffer history; B at backdrop invalidation and cache lifetime;
only C at their interaction; B resolving only with the hold override at
end-of-hold staleness; neither resolving leaves scene reconstruction,
capture geometry, sampling and render state — or legitimate optics.

### Regression test (D3.5d.3)

`tests/taskbar_backdrop.py`, reusing `taskbar_contrast.py`'s sessions,
pixel sampling and verdict machinery. A uniform dark window (and, in
`sweep_framed`, a server-framed one whose shadow and glass titlebar are
below the bar) sweeps through the bar's padded capture region in
controlled increments — clear of it, entering the padded strip, under the
bar, past the output edge and back out — over a light wallpaper. At every
step, both the bar's mid-height strip and the clock's box as damage
tracking left them must equal a full reconstruction of the same scene
(an identical-pixel wallpaper switch) within the tolerance the damage
audit itself uses (2 levels at integral scale, 3 at fractional); the
clock must be one colour and match the reference; the stationary bar
must hold still across frames; a move inside the capture region must
re-take the blur while a move far outside re-takes none; and the reverse
sweep must not leave the window's pixels behind.

Result on this batch's HEAD: **4 passed, 0 failed** (scale 1 and 1.5,
plain and framed; GLES2). The test does not reproduce the native
flicker. That is a finding, not a gap in coverage: with IPC-paced moves
the incremental and fully reconstructed renders agree everywhere, which
rules out a deterministic capture or invalidation defect on the headless
present path and narrows the native search to what it cannot engage —
an interactive grab's hold, camera-motion holds, real vsync cadence and
DRM scanout. Limitations documented for the owner: no interactive
titlebar drag (no grab, so no held glass), single output, no rotation
profile, and headless presentation only.

### Checkpoint

Experiments and test as above, awaiting the owner's native runs on the
RX 6700 XT to discriminate the hypotheses. No production correction is
proposed yet: nothing confirmed is broken, and every candidate fix
(threshold hysteresis, forced refresh, wider damage) either changes
designed behaviour or costs the damage tracking this renderer exists to
keep. Production changes follow the experiments' verdict.

## D3.5 native results (2026-12-12)

The owner ran the experiments natively (GLES2, RX 6700 XT, Debug, the
reproduction window: dark gray content with a thin golden-yellow border).

| Experiment | Result |
|---|---|
| Original reduced-resolution capture | Flicker |
| Window shadows disabled | Flicker |
| A (full repaint every frame) | Flicker |
| B (forced backdrop refresh) | Flicker |
| B + hold override | Flicker |
| C (full repaint + forced refresh) | Flicker |
| C + hold override | Flicker |
| Transparent window border (`windowBorderFill` returning zero alpha) | No flicker |
| Full-resolution capture (factor 1.0), original border | No repeated flicker; one isolated yellow flash at a specific position |

Reading: hypotheses 1–4 (end-of-hold refresh, cache lifetime, output
damage history, native-only capture timing) are all excluded — none of A,
B, C nor the hold override changed anything. The two interventions that
remove the flicker both act on the thin bright border itself: making it
invisible, and capturing it at full resolution. This strongly implicates
**reduced-resolution sampling of thin geometry in the backdrop capture**:
a quarter-size image cannot represent a one-pixel border, and where the
device pixels phase against the capture grid the border appears and
disappears from the blurred image frame to frame. The exact renderer
defect is not yet identified; the isolated yellow flash that remains at
one specific position under full-resolution capture is consistent with a
sampling-phase artefact but is single-frame, not the repeating flicker.

Working tree on handoff: the full-resolution experiment was still applied
uncommitted (`src/scene_output_draw.c`: capture factor `4 * (float)v->scale`
→ `1.0f`, sigma unchanged). It has been **restored to the committed
quarter-size capture**; D3.6 qualifies against that baseline. Re-apply it
for the native capture matrix (below) by making that one change again.

Backdrop capture filtering stays a **separate investigation item** from
foreground contrast: a median decision cannot recover pixels the capture
never sampled, and must not mask capture instability. Candidate renderer
approaches: full-resolution capture followed by area-filtered
downsampling, or a cheaper coverage-preserving filter. Full-resolution
capture is not a production solution without performance evidence and
owner approval. The D3.6 qualification matrix therefore separates the two
improvements:

| Configuration | Capture | Decision |
|---|---|---|
| D3.5 baseline | quarter | mean |
| D3.6a | quarter | median |
| capture experiment | full | mean |
| combined | full | median |

## D3.6: spatially robust adaptive contrast (2026-12-12)

Approved policy: adaptive contrast follows the **dominant local
luminance**, not isolated bright or dark features. The objective is the
spatial median of relative luminance over the relevant background area —
never the median RGB colour. A thin golden line surrounded by dark gray
(window border, text or image content alike) must not turn white
foreground ink black.

The owner also proposed a sentinel sample outside the taskbar on the
incoming-content side of its edge, providing spatial context without
contributing to the ordinary contrast decision. That is batch D3.6c, an
experimental candidate: if robust spatial sampling already solves the
problem, the evidence is documented and the complexity avoided.

Batches: **a** five-point median (decision method only); **b** spatial
coverage (5-point mean vs 5-point median vs 3×3 vs 5×3 grids); **c**
sentinel/spatial continuity; **d** performance qualification; **e**
integration and qualification (`tests/taskbar_contrast.py`,
`tests/taskbar_backdrop.py`, plus thin-geometry regression cases and
prompt-adaptation positive cases). Each batch qualifies before the next
begins; no denser sampling until the five-point median comparison is
qualified.

### D3.6b: spatial coverage (2026-12-12)

Selection candidates, all opt-in for native comparison and all deciding
by the same vote contract (strict majority against 0.179, majority
(count + 1) / 2):

| Strategy | Taps | Production mode | Diagnostic mode | Selection |
|---|---:|---:|---:|---|
| Five-point mean (the D3.5 control) | 5 | 7 | 8 | `REDIWM_D3_CONTRAST_MEAN=1` |
| Five-point median | 5 | 4 | 5 | default |
| Stratified 3×3 median | 9 | 9 | 10 | `REDIWM_D3_CONTRAST_GRID=3x3` |
| Stratified 5×3 median | 15 | 11 | 12 | `REDIWM_D3_CONTRAST_GRID=5x3` |

Grid taps sit at cell centres, ((i + .5) / columns, (j + .5) / rows); the
mean baseline is the control and takes precedence over a grid. Both
variables are read once per process and logged once, like the other
`REDIWM_D3_*` diagnostics; unset, the build behaves as the five-point
median alone. The grids are GLES-only shader branches (Vulkan keeps its
unchanged SPIR-V body minus them); the five-point path is textually
identical to D3.6a's. The grid diagnostic computes its median by
counting (the tap with (count − 1) / 2 others at or below it and as many
above), which ties cannot confuse and no sort network needs to.

**Classification accuracy** (`tools/contrast_coverage.py`, deterministic,
re-runnable): every strategy's taps and a 101×101 dense reference read
the same field, so the comparison isolates sampling geometry. The field
is what the shader really sees — every shape through its exact
Gaussian-smoothed closed form — swept from idealized (σ = 0) to the
reproduction bar's production blur (σ = 24 px ≈ 0.25 of a title box).

| Family (σ = 0) | 5-mean | 5-median | 3×3 | 5×3 |
|---|---:|---:|---:|---:|
| Thin vertical / horizontal / diagonal | 77–85 % | 100 % | 100 % | 100 % |
| Band pair, bordered window | 91–100 % | 100 % | 100 % | 100 % |
| Window edge | 35 % | 89 % | 89 % | 100 % |
| Overall, all blur levels | 86.9 % | 96.5 % | 97.2 % | 98.2 % |

| Family (σ = 0.25, production) | 5-mean | 5-median | 3×3 | 5×3 |
|---|---:|---:|---:|---:|
| Every thin-feature family | 100 % | 100 % | 100 % | 100 % |
| Window edge | 96 % | 100 % | 100 % | 100 % |
| Window corner | 86 % | 93 % | 93 % | 95 % |

Reading: the mean misclassifies thin features exactly as D3.5 found —
but only before the blur. Under the production σ = 0.25 blur a thin
border's peak luminance over dark content is ≈ 0.75 × (2/24) / √2π ≈
0.025, so **no** strategy can flip on it; the native matrix's agreement
(mean and median identical) is reproduced. All three medians then agree
with the dense area median on every thin-feature family; their residual
disagreements are broad-edge and corner phase bands where a strategy's
decision turns at a slightly different edge position than the area
median's — one turn per pass as the edge sweeps, not instability. The
3×3 and 5×3 improve those bands by ≈ 1–2 % of cases overall, at 1.8×
and 3× the tap count.

**Incremental cost**: each mode-4 covered fragment evaluates one
texture tap per sample — 5 → 9 → 15 (1.8×, 3×) on glyph-covered pixels
only. Headless GLES2 (llvmpipe, the contrast harness's own
`drag_across_bar` and `light_dark_swap`, 10 s each): gpu_elapsed p95
0.120–0.138 ms for all three strategies, averages within run-to-run
noise — no measurable increment, consistent with D5, where whole tray
layers moved p95 by ≤ 0.25 ms. Native GPU timing is D3.6d's, on the D5
scene-baseline infrastructure; software-renderer numbers are kept
separate from native ones.

**Sampling-domain investigation**: the sampling rectangle is the draw's
box, and for chip titles that box is the whole chip part
(`renderSplitTitle`: `glyph.setDestSize(key.width, height)`, the chip's
part width and the full band height), not the title ink. The visible
text is `chipTitleRect` (title rect) ⊂ part box; the `.2` and `.8` tap
columns sit over the icon tile and padding on narrow chips, and the
`under` fill, measured over the title rect alone, is composited box-wide.
The same holds for the tray (a glyph raster of the body's box) and the
clock (its part box, where the ink is centred). Denser x-stratification
would put proportionally more taps over the icon region, which argues
against 5 columns without first revisiting the domain. Changing the
sampling rectangle to the title rect is a separate change with its own
re-qualification (device-pixel phase, damage and fallback), deliberately
not part of this batch; D3.6e's regression cases can cover it if the
owner wants it.

**Selection**: retain the five-point median. It resists every thin
feature the study throws at it, matches the dense area median on all
thin families under the production blur, and its only disagreements are
transient flip-position offsets on broad edges where one turn per pass
is the designed behaviour. The 3×3 and 5×3 buy ≈ 1–2 % of cases at 1.8×
and 3× the per-fragment taps, and the 5×3's extra columns land mostly
outside the title ink. The grids stay available for native confirmation.

Qualification (Debug, GLES2, headless): `git diff --check` clean;
`zig build`; `zig build test`; `test-scene-pass` under the default, the
mean baseline, `3x3` and `5x3` (the sampling gate asserts whichever
strategy the process selected, and the vote oracle now covers all three
tap counts — equality, one-ulp strictness, order independence and the
vote/median equivalence); `tests/taskbar_contrast.py` 25/25;
`tests/taskbar_backdrop.py` 4/4. Shader artifacts regenerated with the
pinned glslang and verified.

### D3.6b native comparison

On the native desktop (GLES2, RX 6700 XT), the same build:

```bash
rediwm                              # five-point median (retained)
REDIWM_D3_CONTRAST_GRID=3x3 rediwm   # stratified 3x3 median
REDIWM_D3_CONTRAST_GRID=5x3 rediwm   # stratified 5x3 median
REDIWM_D3_CONTRAST_MEAN=1 rediwm     # the D3.5 mean control
```

Drag the bordered dark window under the bar at several speeds, both
directions, watching a chip title and the clock; then a broad bright
window for prompt adaptation. `REDIWM_D3_GPU=1` adds any strategy's
continuous grayscale around 0.179. D3.6c (sentinel) stays pending these
results.

### D3.6b native results (2026-12-12)

The owner's runs at `9322c86f` (GLES2, RX 6700 XT):

| Strategy | Flicker | Adaptation |
|---|---|---|
| Five-point mean | minor | delayed |
| Five-point median | minor | prompt |
| 3×3 median | minor | prompt |
| 5×3 median | minor | prompt |

Accepted conclusions: denser sampling provides no observable benefit;
the median adapts more promptly than the mean; the five-point median is
**retained** as the production decision. All four strategies keep a
residual minor flicker — consistent with the D3.6a matrix, where capture
resolution, not the decision, dominates — so the residual belongs to the
separate backdrop capture investigation, and the experimental grid
selectors stay available until qualification closes.

### D3.6c: sentinel — closed without implementation

The owner's proposal (a strip of samples outside the bar on the
incoming-content side, spatial context without contributing to the
decision) is closed, on the evidence now in hand:

- The production blur makes the feature a sentinel would detect invisible
  to the decision: a 2 px border at σ = 24 px peaks at ≈ 0.025 luminance
  over dark content, far below the 0.179 any tap compares against
  (`tools/contrast_coverage.py`, σ = 0.25 rows). The native behaviour
  agrees — no foreground flip is attributable to the border under the
  median.
- The residual flicker is capture-side (the D3.6a matrix removes it only
  with full-resolution capture, whatever the decision): a sentinel cannot
  act on pixels the capture never delivered.
- The median already follows the dominant luminance, and the remaining
  decision variance is broad-edge flip positions — one turn per pass,
  the designed behaviour — which a sentinel cannot improve without
  hysteresis (forbidden) or semantic window-border identification (the
  policy rejects it).

This is the D3.6 plan's own escape clause: robust spatial sampling
already solves the problem the sentinel was proposed for, so the
complexity is avoided. No sentinel code, no extra samples, no state.

### D3.6d: performance qualification — suspended (2026-12-12)

Suspended by the owner mid-batch; the compositor is reprioritized onto
coverage-preserving backdrop capture, and no further D3.6 qualification
runs before a revised design plan. What stands:

- **Analytical**: the retained median and the mean control fetch the same
  five taps per covered fragment and differ by a handful of scalar
  compares — no CPU-side work, raster, allocation or damage difference
  exists by construction (the decision is a GPU-side colour choice over
  unchanged glyph rasters). The retained-but-unqualified grids cost 1.8×
  and 3× the fragment taps.
- **Headless (complete before suspension)**: the D5 methodology — one
  build, `REDIWM_D3_CONTRAST_MEAN=1` selecting the control, AB/BA, two
  repeats — over the contrast harness's own workloads. Medians of
  per-run `gpu_elapsed` p95:

  | Workload | median | mean |
  |---|---:|---:|
  | idle (12 s) | 0.053 ms | 0.053 ms |
  | drag across bar | 0.118 ms | 0.120 ms |
  | light/dark swap | 0.137 ms | 0.137 ms |
  | reveal cycles | 0.141 ms | 0.141 ms |

  Deltas ≤ 0.003 ms; `cpu_frame` and `taskbar_cpu` p95 agree to the same
  tolerance; idle commits (5 per 12 s), taskbar paints, raster pixels and
  glass reblurs are equal between configurations (single-run outliers
  trace to workload timing, not the method). Headless numbers are
  behavioural only (software renderer).
- **Not performed**: the scene-baseline whole-frame run and every native
  quantitative timing (the RX 6700 XT commands, when wanted: run the same
  drag for ~20 s under `rediwm` and under
  `REDIWM_D3_CONTRAST_MEAN=1 rediwm`, then `rediwm-msg perf` and compare
  the `gpu_elapsed` and `cpu_frame` p95 windows; `rediwm-msg perf-reset`
  between runs).

Nothing in this batch changed backdrop capture resolution, sampling
geometry or material composition, per instruction. The experimental grid
selectors and the mean baseline are preserved; the residual flicker
stays with the separate backdrop capture investigation, which the owner
has now prioritized: filtered downsampling of a full-resolution capture,
as game engines and desktop compositors use, is the candidate for the
observed spatial aliasing. A revised design plan is awaited before any
renderer modification.

### D3.6a: five-point spatial median (2026-12-12)

The decision method only; sample positions, luminance conversion,
threshold, backdrop mapping, underlay composition and foreground colour
policy are untouched.

- **Shader** (`shaped.frag.glsl`, `contrast_level`): the five taps are taken
  as before, then the decision counts them — black iff at least three
  exceed 0.179, strictly, which for five taps is the median's binary form
  and needs no sort. A tap at exactly the threshold does not vote, and a
  background whose median sits exactly at the threshold stays white, as
  the mean's `>` did. Mode 5's continuous diagnostic now shows the median's
  own value, by the classic nine-exchange network (brute-force checked
  over all 120 arrangements, ties included); the production decision never
  sorts.
- **Mean baseline** (`scene_pass_draw.c`): `REDIWM_D3_CONTRAST_MEAN=1`,
  read once per process and logged once, swaps in the D3.5 arithmetic mean
  as mode 7 (decision) and mode 8 (diagnostic grayscale) for native A/B
  comparison. No uniform or layout change: the modes travel in the
  existing `mode` float, and the mode-6 fallback diagnostic is now
  range-gated so 7/8 take the contrast path. Unset, the build behaves as
  the median alone.
- **Gates** (`scene_pass_test_backdrop.c`): a per-tap-cell gate whose box
  equals its capture region, so each tap sits at the centre of its own
  3×3 cell and per-cell grays set the taps independently (the σ-8 blur's
  discrete kernel is under one percent at the cell borders; the centre
  cell, 5 image px from its edge, loses 2 % — the median-value cell is a
  corner). Cases: uniform dark/bright; 0–5 bright taps (the majority
  transition, at three); a lone bright tap at each position, adjacent and
  opposite pairs, and the inverse dark-among-bright cases (order
  independence and resistance); premultiplied fill composition (30 %
  white lifts dark taps over the threshold, an opaque dark fill decides
  alone); the diagnostic readout at the threshold-adjacent gray and over
  a mixed multiset in two arrangements; and the fallbacks. The gate
  asserts whichever decision the process selected, so
  `REDIWM_D3_CONTRAST_MEAN=1 zig build test-scene-pass` gates the
  baseline with the same cases. A host oracle (IEEE single precision,
  the ramp's `pow()` plays this role for the crossing) checks the vote
  contract exactly: equality at 0.179 never votes, one ulp above does,
  and all 120 arrangements of each multiset vote identically and agree
  with the true median's comparison.
- **Qualification (Debug, GLES2, headless)**: `git diff --check` clean;
  `zig build`, `zig build test` (all suites), `zig build test-scene-pass`
  (mean baseline run too), `REDIWM_TEST_RENDERER=gles2
  tests/taskbar_contrast.py` 25/25 — identical scenario set to the D2
  checkpoint — and `tests/taskbar_backdrop.py` 4/4. The existing mixed
  scenario (3 light taps, 2 dark) decides black under both methods; the
  hover ramp and threshold scenarios are uniform per control, where
  median and mean agree, so no harness assertion needed weakening.

### D3.6a native comparison

On the native desktop (GLES2, RX 6700 XT), the same build twice:

```bash
rediwm                      # the median decision (production)
REDIWM_D3_CONTRAST_MEAN=1 rediwm    # the D3.5 mean baseline
```

Drag the bordered dark window towards and across the bar, both ways, and
watch a title and the clock. For the capture matrix, add the experimental
capture factor (`src/scene_output_draw.c`,
`rediwm_scene_pass_begin_backdrop(pass, c->region, 4 * (float)v->scale)`
→ `1.0f`, sigma unchanged) in a throwaway build of each. The grayscale
diagnostic (`REDIWM_D3_GPU=1`) shows the median's (or, under the baseline,
the mean's) value around 0.179 as mid-gray, ±0.05 to black or white.

### D3.6a native results (2026-12-12)

The owner's native matrix at `772002bc`:

| Capture | Decision | Surface flicker | Foreground flicker |
|---|---|---|---|
| Reduced | Mean | Reduced | Reduced |
| Reduced | Median | Reduced | Reduced |
| Full | Mean | None | None |
| Full | Median | None | None |

Broad bright content still turns the foreground black promptly under the
median. Accepted conclusions: D3.6a passes functional qualification, and
the median preserves responsiveness to broad luminance changes. No
visible advantage of the median over the mean has been demonstrated
natively yet — the reproduction window's thin border spends most of its
time between the five taps, so a single-tap mean flip is rare at the
phases visited. Capture resolution remains the dominant observed factor
in both flickers, so backdrop capture filtering stays a separate renderer
investigation with its own approval gate; the foreground decision method
and the capture path are qualified independently. D3.6b (spatial
coverage) proceeds; the five-point mean stays available as the control.
