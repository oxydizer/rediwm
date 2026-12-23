# Shared widget internals

* **Segmented Underglow** follows one cell: the pointer's cell while over
  the control, otherwise the selected cell when keyboard-focused (the first
  cell for a custom value). The selected outline is painted separately.
  Crossing a cell or leaving clears the old light through retained damage.

The rules every caller follows (callback owners, one look per control, app
text and colors, secrets) are in the root `AGENTS.md` ("Shared UI").

* **Hover/selection outlines** use `widgets/highlight.zig` in Cairo item and
  sidebar rows and Settings navigation. `app_highlight_bevel` opts into straight
  cut corners; zero preserves each caller's rounded radius. Keep sidebar markers
  clipped to that outline and retained repaint damage unchanged. Any widget
  rect can cut its corners with `RectStyle.bevel` (`fillRect` hands it to
  `highlight.fillBeveled`; no relief or `replace`). The power menu uses it
  through `power_menu_bevel`, rounding its glass to stay inside the cut.
  Like `fillRectPlain`, a beveled fill shades only the pixels near an edge:
  each row's interior is one run (stored, blended, or skipped for an outline).

* **List rows** (`widgets/row.zig`): `paint` is the shell row (hover, selected
  with its marker, keyboard focus) for `Renderer` hosts; widget trees reach it
  through `.row`, hand-laid panels such as Transfers call it. `drawItem`,
  `drawSidebarHover` and `drawSidebarSelected` are the Cairo apps' rows, also
  exported by `ui/cairo.zig`.
* **Tooltips** (`widgets/tooltip.zig`) are one card: `look` from the host's
  surface, ink and accent colors (`backed` only when a blur sits behind it),
  `width`/`height` to size it, `paint` or `cairo.drawTooltip` to draw it,
  `wrap` for names and `blurRects` for a client's blur region. The host owns the
  delay and the placement. There is no widget-tree kind: nothing puts one in a
  tree.
* **Menus** over Cairo use `context_menu.zig` (Files, the desktop, the editor,
  RediTerm and the tray): a label that would overrun its row is cut with an
  ellipsis. A menu that pages (the tray) lays each page out once as a `Page`
  and takes its height, row boxes and hit test from it; don't walk the rows
  again. The highlight glides on `start_glide` / `start_glide_fade`
  (`menu_glide.zig`) and is drawn once under the rows. `row` still paints it
  when `selected`, for a caller that has not moved. A disabled row fades the
  highlight out; closing the menu resets it.
* **The scrollbar** (`widgets/scrollbar.zig`, Files' look): a thumb (track-less
  unless painted track tokens or `scrollbar_track_relief` enable one; flat at `scrollbar_glow = 0`)
  centered in a `gutter(scrollbar_width)` strip, thin at rest, widening and
  tinting to the accent on hover/drag, holding a faint tint after a scroll.
  `Geometry.compute` gives the thumb for any axis and unit (pixels, or items
  for a strip that scrolls by item), `press` the grab-or-page decision, `Drag`
  the pointer-to-offset map, `look` + `paint` (Renderer) /
  `cairo.drawScrollbar` (Cairo) the pixels, and `Appearance.step` the
  feedback. It is edge-triggered on what is drawn: the app's loop sleeps until
  `deadline` and runs frames only while `active` (`barTimeout` in PDF/Editor,
  `animationTimeout` in Images, `pollTimeout` in Files). Paint-only popups pass
  `.{}` for the rest look. The gutter belongs to the bar: layouts keep content
  out of it and a press in it never reaches content. Never change
  `Appearance.width` per call site: it is every bar's width.
  Hover fades in a pale reflection of `border_glow` along the thumb's edge;
  dragging and the scroll hold brighten it. `Appearance.illumination` shares
  the existing frame/deadline scheduling (no idle animation). Cairo uses the
  shared raster for the lit thumb, preserving its fractional device position.
  `scrollbar_track` and `scrollbar_track_stripe` optionally paint a stationary
  hatched channel (both transparent by default). `scrollbar.hasTrack` also
  controls Cairo's layer bounds: include the whole channel even without relief.
  Stripe period, width and slope also come from the theme through `Look`;
  period/width zero hides the stripes, and slope zero draws transverse bands.
  App clients paint the channel on every scroll frame: keep its loop free of
  soft-float calls (`@mod`, `@floor`, `@round` on a baseline x86_64 target).
* **Text fields with child accessories** reserve text/caret room with
  `field.trailing = .accessory`. Place a shared button in the field's children
  (Settings search uses a ghost clear button), so normal pointer and keyboard
  dispatch handles it inside the field frame.
* **Scroll containers** (`.scroll_container`) give widget trees all of the
  above: hosts call `scroll_container.stepBars` beside `stepGlides` and carry
  `ScrollState.bar` across rebuilds. It scrolls along its `direction`, which
  defaults to `.row` (sideways, bar along the bottom edge), so set it
  explicitly. Rebuilt trees carry the offset over themselves (the wallpaper
  strip copies it from its old widget). Appearance's wallpaper strip owns a
  `wallpaper_strip.Strip` (decode worker + eventfd) that outlives rebuilds and
  restarts only when the image list changes; thumbnail slices stay valid until
  then.
* **Sliders reuse the scrollbar's feedback** (`SliderData.feel` is a
  `scrollbar.Appearance`): hover and drag tint and thicken the track, a change
  holds the faint tint. `stepBars` steps sliders too (`slider.stepFeedback`);
  `Dispatcher.setHovered`/`pointerLeave` keep `hovered` in step. A value
  readout is `slider.valuePill` (a `.text` with `pill`), found from its slider
  by `findPill` (first pill under the slider's parent) and lit by drag only.
  Saving a theme slider rebuilds Settings the moment the button is released,
  so `panel.rebuildTree` carries named sliders' state across on the same page
  (`slider.capture`/`restore` + `input.adoptHover`); an unnamed slider starts
  fresh.
* **Switches slide** (`widgets/toggle.zig`): `ToggleData.knob` eases the
  knob (and the track's off/on color) over `slide_ms`, and `paint` takes the
  position (`Options.position`; null rests at `on`, which hand-laid panels such
  as the network popup still use). `scroll_container.stepBars` calls
  `toggle.step`, which retargets when `on` changed, repaints only on a changed
  position and snaps when animations are off or reduced; a switch no frame has
  seen starts at rest. A page rebuild that follows a click happens before the
  first frame moves the knob, so `ControlCenter.rebuildTree` carries named
  switches' knobs across with `toggle.capture`/`restore` (by name hash: arena
  names don't outlive the rebuild). A host that builds `.toggle` widgets must
  call `stepBars` or its switches never leave their first position.
* **Dropdowns survive unrelated page updates.** On a rebuild of the same page,
  use `select.capture`/`restore` and restore input focus to the returned widget.
  The saved state owns its bounded name copy: the old tree's arena can be freed.
  Changed options, disabled choices, owner/id, or backend selection invalidate
  the saved menu; restoration never replaces the new backend value. Settings
  does this beside its slider and switch capture, so a live Services update
  cannot discard an in-progress Notify choice. Restoring snaps the highlight
  to full opacity, so the rebuild does not replay its fade. Closing resets it.
* **The color picker** (`widgets/color_picker.zig`): the host owns the
  `Picker` (HSV + opacity, the "before" color, drag and key focus), lays it
  out with `Layout.of`, routes `press`/`drag`/`release`/`key` and paints it
  with `paint` (Cairo, popup card colors). `Layout.hex` is the box for a hex
  field: the host puts a shared `text_input` there (never a hand-drawn one),
  shows `formatHex`, and feeds typed text through `parseHex` and `set`. There is no
  widget-tree kind; the theme editor hosts it as a popup.
* **The battery badge** (`widgets/battery.zig`: frame, glyph, percentage,
  charging bolt) is the taskbar's artwork. `sample` is the pixel math (per
  device pixel, badge-local units); the taskbar's per-pixel raster calls it and
  `paint` draws it into any `Renderer`, so the two cannot drift. The caller
  owns the data (hide it when there is no battery) and the connection
  shimmer's clock (`Spec.shimmer`).
* **Relief on hand-shaded controls.** A control drawn through `fillRect` opts in
  with `RectStyle.relief` and a theme key. One that lights its own pixels (the
  shaded toggle and slider) paints first, then calls `Renderer.paintShapeRelief`
  with `ReliefLimits`: a groove passes `.outside` (the knob), a knob passes
  `.within` (its track or the control's box), so shadows never cross the thumb
  or leave the damage bounds. `Renderer.reliefActive` tells it whether to drop
  the hand-made rim or cast shadow the relief replaces; flat keys must leave
  its pixels byte-identical.
* Hand-laid dialog buttons keep one `ui.button_interaction.Control` per
  button. Before painting, step them with `Frame` on the host's existing
  animation clock. Supply panel-local boxes and the visible clip, pass null
  for a hidden button, and use the returned window-space damage and active
  flag. Layout and theme changes still invalidate the host. The button
  painter owns the variant policy: secondary buttons can lift, focus,
  selection and press keep their treatments, and primary, ghost and chrome
  controls can glow without animated relief. Popup menu entries retain their
  menu highlight. Files toolbar relief follows distance and taskbar chips
  use their existing hover curve.
* **Dialog footers** (`widgets/dialog_footer.zig`): every confirmation footer
  declares its actions once by the host's own id and a semantic `Role`
  (`primary`, `secondary`, `cancel`, `dismiss`; `destructive` is separate) and
  takes its geometry from `Footer(Id).layout(actions, dialog_footer.preferred,
  …)`. Paint, hit testing, `button_interaction.Control` slots (indexed by
  `Slot.declared`), Tab order (`Layout.next`), damage and projection read those
  slots; nothing dispatches by visual index. Enter is the declared default
  (`enterAction`), Escape the cancel/dismiss role (`escapeAction`); neither
  follows position. A press held across events is a `Press`, which refuses a
  release after the order changed. Hosts that act on press hit test the order
  they last painted. Plan: `docs/plans/dialog-button-order.md`.
* **Pointer effects in Cairo app clients repaint only what they change.**
  `cairo.drawProximityGlow` returns before allocating a layer when the glow is
  off, unlit, or outside the context's clip, and sizes its layer to the visible
  part; paint-only components use `Layer.beginVisible`. Images and PDF record
  glow and hover changes as rects in `pointer_damage` (`repaint.Region`) and
  repaint them clipped, paced by the frame callback, with each shm buffer's
  `stale` region catching up what it missed; never answer a glow change with
  `dirty` (a full, unpaced repaint at pointer rate). Hand-drawn content must
  stay inside the rects a damage helper adds for it.
* **Multi-line fields** (`text_area.zig`, `text_area_paint.zig`): wrapping,
  caret lines, vertical moves, hit testing and the Cairo painter, over text
  and byte offsets the host stores (Files' `Editor` with `multiline`). Width
  comes from a `Measure`, so wrapping matches the painter; the frame is the
  caller's `field.paintFrame`. Built for Files' commit dialog and the editor.
  `zig test src/ui/text_area.zig` runs its tests alone.
* **The titlebar tab strip** (`widgets/title_tabs.zig`): model (`Tab`, `Strip`),
  `geometry`, `hit`, the damage `hash`/`layoutHash` and `Drag` (press, motion,
  release and the preview rectangle for a reorder). No painting: the compositor
  paints it in `chrome_tabs.zig`. Tab ids are non-zero (0 means none in
  `Strip.hover` and `Drag.id`). `Drag` reorders nothing itself; `release` returns
  the final index for the owner to apply. Plan: `docs/plans/titlebar-tabs.md`.
* **Client tabs:** `ui.client_tabs.handlerFor` maps the strip's actions to
  plain functions. The fallback `ui.tab_strip` has the compositor strip's
  geometry, hit testing and painter (`widgets/title_tabs*.zig`).

## Client cursors

`client_cursor.zig` prefers the compositor's cursor-shape protocol. A
fallback surface uses the same `window_buffer.Pool` as the app kit. Drive
`step` before flushing Wayland so a buffer release can unblock a pending
frame. Only an animated cursor needs a deadline. Reset on pointer leave,
and call `clearPointer` before releasing a seat's pointer. PDF preloads
its shapes on the restricted Wayland connection before entering its filesystem
sandbox. `xcursor.zig` checks every size for both clients and the isolated
theme pack helper. Exercise both paths with `tests/client_cursor.py` and
the malformed files in `tests/theme_packs.py`.

## Text entry

* **Line breaks:** wrap with `measure.TextLines` or `text_area`, both on
  `line_break.zig`. Never split at spaces yourself: Chinese and Japanese have
  none, and a line may not start with their closing punctuation.
* **Composition:** `Dispatcher.preedit` holds what an input method is
  composing in the focused `.text_input`. `composition.Composed` is what the
  field then shows, in place of the selection; paint and hit-test through it,
  and map a hit back with `valueOffset`. `value` and the selection change only
  on commit. A press ends the composition (`Preedit.interrupt`) without
  starting a drag, and composing ends a drag.

For any code that turns key presses into text, here or in an app client.

* **Dead keys:** `xkb_state_key_get_utf8` returns nothing for them, so any
  code turning xkb presses into text feeds `ui.compose.Compose` first (shared
  lazy table from the user's language: ´+c is ç in `pt_BR`, ć elsewhere):
  `Keyboard.composeShell` for compositor fields, `deliverKey` in app clients.
  Reset on focus loss or Ctrl/Alt, no repeat for a consumed key
  (`willConsume`/`consumed`), `compose.preload` before a sandbox closes the
  filesystem (PDF). `tests/dead_keys.py`.
* **text-input-v3 (IMEs):** an app-side text-input client must send
  `disable` + `commit` in its `leave` handler. The `enable` belongs to the
  surface from `enter`; left enabled, the compositor sees no change when the
  surface is entered again, no enable event reaches `input/text_input.zig`,
  and the input method is never activated again — composition silently stops
  after a window switch. `tests/editor.py`. A second `enable` is not a reset:
  a new field or tab disables + commits first. app_kit's
  `window_text_input.zig` does all of this for an App with `composition`
  (RediTerm, `tests/terminal_ime.py`).

* **Underglow** is a separate, default-off Appearance preference. Shared
  buttons and dropdown triggers apply the local palette on hover or keyboard
  focus (buttons also show it while pressed). Dropdown menu rows keep their
  own highlight. Tight Cairo layers show the inner rim; full canvases also
  show the exterior band. Paint bounds include the band's reach without
  expanding hit areas. No style requests animation frames.
