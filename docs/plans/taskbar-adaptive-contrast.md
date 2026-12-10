# Taskbar adaptive contrast: remaining foreground controls

Status: plan for owner review (2026-12-10). No implementation yet.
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
- a transfers attention or failure state, if you choose option (b) under
  question 2.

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
| D1 tray | Glyph layers for wifi, wired, volume, power, desktop mode, input source; transfers per question 2; alert suspension; `under` from the hover pill | Two-layer vs single-raster pixel equality at scales 1, 1.25, 1.5 and 2; alert names no glass; hover changes `under` without a backdrop repaint; policy unit tests |
| D2 start button | Logo layer (tinted logo or "R" glyph); custom untinted icon excluded; indicator dot stays in the body | Equality; exclusion; open/hover `under` |
| D3 chip titles | A title node per chip; the title-only repaint path moves onto it; `under` = chip surface for its state; horizontal bars only (vertical and icons-only have no titles) | Equality incl. title-only repaints; clipping under scroll, flip and reveal; per-chip independent decisions in `test-glass` (two chips over light and dark glass sample separately) |
| D4 battery (optional) | Border and bolt into a glyph layer; level fill and shimmer stay | Equality; level colours unchanged |
| D5 measurement and qualification | GPU time per frame (`scene_baseline.py` GPU timing) with all layers adaptive versus clock only; scene item counts; raster memory; idle frames; threshold consistency between neighbours | Native visual matrix: the remaining clock items, plus hover, alert, chip scroll and title changes |

Order: D0 → D1 → D5 measurement checkpoint → D2 → D3 → D4. The checkpoint
after D1 gives the performance measurement asked for before more controls.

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

## Questions for review

1. **`under` compositing (recommended) or suspension while a fill shows?**
2. **Transfers item:**
   - (a) the arc and dots stay in the body layer. The 22 % track, now in the
     glyph layer, draws over the arc and tints it slightly.
   - (b) adaptive only while idle (plain arrow), theme colour while
     transferring.
3. **Chip titles over opaque themed bodies:** adapt to body over glass
   (`under`), which can override a theme's designed label colour. Or adapt
   only when the body's alpha is below a threshold such as 0.5, and otherwise
   keep the theme colour.
4. **Battery:** include the border and bolt (D4), or keep the badge as it is?
5. **Neighbours near the threshold:** accept independent decisions (a
   mid-gray backdrop can leave the clock white and a tray icon black). Or add
   a small shared hysteresis band, evaluated in the shader from a per-node
   "last decision" bit. That needs node state updated from the CPU, so it is
   not recommended without measurement.
6. **App tray symbolic icons:** excluded here. Confirm that they stay
   excluded until StatusNotifier items can be identified as symbolic.
