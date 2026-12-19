# Plan: border window controls and the window grid (from the Lattice WM prototype)

Status: built and owner-tested in nested sessions (2026-12-15). Stage 1 is
PR #300 (`refactor/chrome-hit-and-commands`); Stages 2–5 are one commit on
`feat/border-controls` on top of it, rebased onto master after its window
rails and titlebar visibility (`838d3ef`, `7365ed8`). Written from a read of
master `911e9f1` and the Gemini handoff "Lattice WM — Interaction &
Engineering Handoff" (a React/TypeScript browser prototype); the "As built"
notes in each section record what changed from the plan. All owner
decisions are settled; see "Decisions" at the end.

**With rails and titlebar visibility (after the rebase).** The frame border
is still global (`chrome.frameBorder()`, which adds the band), so every
window's `borderWidth()`, `horizontalFrame()` and the rail's own width
follow it. The band is the frame's outer ring on every side, the rail side
included: `chromeHitAt` checks it before the rail's own press handling, and
the title is `onTitle()` (rail and header included). With vertical chrome
the rail's close, maximize and minimize are hidden in border mode
(`title_rail.Layout.controls`) and collapse moves to the first row. With a
hidden titlebar the top segments sit at the frame's real top edge. The
Settings rows moved to Appearance > Window Chrome.

## Goal

A second, optional way to manage windows, beside the classic minimize, maximize
and close buttons at the top right of the titlebar:

1. **Control band.** A thin band all round every server-decorated window is
   split into eight segments. A click on a segment tiles, maximizes or
   minimizes the window, or restores it when it is already in that state. A
   press that travels moves the window. Resizing stays on the outside of the
   frame, as now.
2. **Window grid.** Super+click on a window opens a 3×3 grid at the pointer.
   Its cells are the same eight commands plus close / float-toggle in the
   center.

`[compositor] window_controls = "buttons"` (default) keeps everything as it is
today, byte for byte. `"border"` turns the band on and hides the three titlebar
buttons. The grid is separate (`window_grid`), so it can be used with either
style.

## 1. Audit of the Gemini handoff

The prototype is a good interaction study. As an engineering handoff it is
generic: it describes a browser SPA and knows nothing of rediwm. What carries
over, what does not, and why:

| Lattice | rediwm today | Verdict |
|---|---|---|
| Titlebar-less windows | SSD titlebar carries the app icon (window menu, #213), titlebar tabs (`rediwm_titlebar_tabs_v1`, Editor and Files), title, drag and double-click maximize | **Keep the titlebar** (decided). Removing it breaks titlebar tabs and the window menu. A titlebar-less option is a later stage (§9) for windows without published tabs. |
| Outer ring = 8-way resize, hit band −14…−6 px outside | `resize_grab` node, `reach_outside` 10 px, 16 px corners, plus `reach_inside` 4 px into the titlebar top | Keep rediwm's resize grab. In border mode it is outside the frame only (no `reach_inside`). |
| Middle ring outside the window (−6…+2 px) | — | **Put the band inside the frame** (decided), as a thicker frame border. Outside, two 14 px halos need ≥28 px between tiles; rediwm's gap is configurable (8 in tiled modes, 0 in classic), and maximized or edge-tiled windows have no room outside. Inside, the band works everywhere with no gap rule. Cost: the client is `2 × band` px narrower and `band` px shorter. |
| 8 segments: 25 % L-corners + 50 % edge bars | — | Port exactly. Same mapping as the grid. |
| Click < 5 px = command, drag ≥ 5 px = move; maximized tears off proportionally | `startMove`, `unsnap_px` 12, `floatGrabbed` keeps the x fraction | Port. Add a press-pending state; reuse the move grab and tear-off. Tear-off from a side or bottom segment also needs a y fraction (§4.4). |
| Restore from maximize returns to the pre-maximize tile | `setMaximizedOn` stores `floatingGeometry()` and calls `dropTile()`: un-maximize returns to the floating rect, never the tile | **Decided:** remember the tile, everywhere (also Super+Up/Down and double-click). |
| Win **or Alt** + click opens the grid; "Win Lock" toggle | Super+drag moves and Super+right-drag resizes in tiled modes; Alt+drag moves in classic/canvas and the press still reaches the client; Super(+Alt)+drag pans the canvas | **Decided:** Super+**click** (release without travel) opens the grid; travel keeps today's move/pan. No Alt (consuming Alt+click breaks GIMP, Blender, Inkscape, browsers). No Win Lock: the browser workaround is not needed in a compositor; a keybinding `open_window_grid` replaces it. |
| Grid press-drag-release gesture | Super+press-drag is already move | Drop the press-drag-release form. Keep click-then-choose, with optional "leaving the center chooses" (Lattice's flick). |
| Center cell: left click closes | — | Keep, with a guard: a press within `snap.double_click_ms` of the opening click is ignored, so a double Super+click cannot close a window. Close is `sendClose` (the app may ask to save), never a force close. |
| Center cell: right click toggles floating ↔ last tile | Super+V (`toggle_floating`) on tiled workspaces | Tiled/scrolling workspace: same as Super+V. Stacking: floating ↔ the window's last manual layout (new `Toplevel.last_layout`). |
| "Hover Light" / "Neumorphism" variant toggle | Themes own looks: `border_glow_*` (cursor-following edge light, drawn in the shape pass), `relief_*` and per-component `Relief` tokens, `window_border_hover`, corner accents for resize | **No variant switch.** Add band and grid tokens to the theme; relief themes get sculpted segments, the rest flat segments plus the existing glow. |
| Tile gap 24 px, padding 18 px | `compositor.windowGap()` | Use rediwm's gap. Nothing new. |
| Hover micro-labels | Dock tooltip | Optional hint after a short rest (§4.5). |
| Keyboard access | — | Add: digits 1–9 in the grid, `open_window_grid` action. |
| `localStorage` persistence, React apps, `rAF` throttling | Session restore, frame clock | Not applicable. |
| CSD windows | Not considered | Phase 1 is server-decorated windows only; a CSD halo is §9. |

Two rediwm problems surface on the way and are fixed first (Stage 1):

* **The chrome hit rules are written three times.** `input/motion.zig`
  (`passthroughMotion`, `.chrome`), `input/buttons.zig` (`.chrome`) and
  `toplevel/info.zig` (`chromeAcceptsInput`) each rebuild `has_control` and
  call `resize.detectResizeEdges` with the same eight arguments. The band would
  make that four copies of a longer rule. The repo rule is "lay out once".
* **Keyboard tiling's runner is private.** `config_runtime/actions.zig
  tileFocused` holds the undo record, the scrolling-strip snap and the layout
  step. The band, the grid and IPC need the same runner with a target layout
  instead of a direction.

## 2. Geometry

All values are logical px of the frame (layout units at zoom 1).

```
             outside resize grab (reach_outside, unchanged)
   ┌──────────────────────────────────────────────────────┐
   │┌──────────┬──────────────────────────────┬──────────┐│ ← top band: rows [0, band)
   ││ TL       │  TOP: maximize / restore      │       TR ││   of the titlebar
   ││   ┌──────┴──────────────────────────────┴──────┐   ││
   ││   │ [icon] Title / tabs …        (no buttons)  │   ││ ← titlebar (unchanged)
   │├───┤────────────────────────────────────────────├───┤│
   ││ L │                                            │ R ││
   ││ ½ │              client                        │ ½ ││ ← side bands = frame border
   ││   │                                            │   ││
   ││   └────────────────────────────────────────────┘   ││
   ││ BL       │  BOTTOM: minimize            │       BR ││ ← bottom band = footer
   │└──────────┴──────────────────────────────┴──────────┘│
   └──────────────────────────────────────────────────────┘
```

* `band = round(theme.window_band_width)`, clamped 4…12, default 6.
* **Frame border.** In border mode the compositor's frame border is
  `outer + inner + band`. Change `src/chrome.zig`:
  `pub const frameBorder = window_chrome.frameBorder;` becomes a function that
  adds `controlBand()` (0 in buttons mode). All 25 compositor call sites
  (`toplevel/layout.zig`, `placement.zig`, `motion.zig`, `open_close.zig`,
  `chrome_metrics.zig`, `create.zig`, `chrome_sync.zig`, `info.zig`,
  `input/motion.zig`, `input/buttons.zig`, `ipc/handlers_state.zig`) follow
  without edits; `ui/window_chrome.frameBorder` stays as it is, so app dialogs
  (which share those metrics) do not grow. Maximize, tiles, the resize snapshot
  and IPC geometry pick up the new border automatically.
* **Top band** overlays rows `[0, band)` of the existing titlebar. The
  titlebar height does not change: the icon, title, tabs and leading button
  keep their rectangles. (If 6 px makes a short titlebar look crowded, a theme
  can raise `chrome_height`.)
* **Segments**, as one pure function in `ui/window_chrome.zig` beside
  `controlRectFor`, used by hit testing and painting alike:

  ```zig
  pub const Slot = enum { top_left, top, top_right, left, center, right, bottom_left, bottom, bottom_right };
  /// The band segment under (x, y) in frame coordinates, or null off the band.
  pub fn bandSlotAt(width: i32, height: i32, band: i32, x: f64, y: f64) ?Slot
  /// The rectangles making up `slot` (an L corner is two), for painting.
  pub fn bandSlotRects(width: i32, height: i32, band: i32, slot: Slot) [2]?Rect
  ```

  A point is on the band when it is inside the frame and within `band` of an
  edge. Corners: `x < 0.25·w and y < 0.25·h` is `top_left`, and so on. Else the
  strip decides: top → `top`, bottom → `bottom`, left → `left`, right →
  `right`. `center` is never returned by the band (it is the grid's center).
  Below a 64 px side the quarter corners would be under 16 px; the 25 % rule
  stays, nothing special.
* **Polygon outlines** (`window_shape`, e.g. chamfer themes): segments are
  computed on the bounding rectangle; painting clips to `shapePolygon` the way
  `inner_border.zig` does. A press outside the outline but inside the rectangle
  misses (use `insideFrame`).
* **Canvas zoom.** Frame units scale with the world. At low canvas zoom a 6 px
  band is a sliver; that matches today's titlebar and resize grab, which also
  scale. No special case in phase 1.

## 3. Commands (`src/window_commands.zig`)

**Stage 1 shipped the runner only:** `window_commands.setLayout(server, top,
target)` is the old `tileFocused` body with the target passed in, and
keyboard tiling calls it. `Command`, `forSlot` and `label` arrive in Stage 3
with their first callers (no code without callers).

```zig
pub const Command = union(enum) { layout: snap.Layout, minimize, close, toggle_floating };

/// What `slot` does to `top` now: the slot's layout, or `.floating` when the
/// window is already there (Restore). `.bottom` is always minimize.
pub fn forSlot(top: *const Toplevel, slot: Slot, secondary: bool) ?Command
/// Runs it with undo, the scrolling-strip snap and workspace transactions.
pub fn run(server: *Server, top: *Toplevel, command: Command) void
/// Label for hints and the grid ("Tile top left", "Restore", …).
pub fn label(command: Command, slot: Slot) []const u8
```

Slot → command:

| Slot | Command | When already there |
|---|---|---|
| `top_left`, `top_right`, `bottom_left`, `bottom_right` | `layout = .{ .tiled = quarter }` | `.floating` (Restore) |
| `left`, `right` | `layout = .{ .tiled = half }` | `.floating` |
| `top` | `layout = .maximized` | `.floating`, or the remembered tile (see below) |
| `bottom` | `minimize` | — |
| `center` | primary: `close`; secondary: `toggle_floating` | — |

* `run(.layout)` is today's `tileFocused` body with `target` passed in instead
  of `snap.step(before, dir)`. `tileFocused` becomes
  `run(server, focused, .{ .layout = snap.step(focused.layout(), dir) })`. No
  behavior change for keyboard tiling.
* "Already there" compares `top.layout()`. On a tiled workspace a window in
  the tree is `.automatic`, so a half-left click takes it out of the tree as
  Super+Left does today; a scrolling strip uses `snapsIntoStrip`, as today.
* Windows that cannot tile (`auto_tiling.canToggleFloating` false: dialogs,
  fixed-size): tile and maximize slots return null (inert, drawn dimmed);
  minimize and close still work.
* Fullscreen: `run` leaves fullscreen first, then applies the layout
  (`applyLayout` refuses while fullscreen today).
* `toggle_floating`: tiled workspace → `auto_tiling.execute(.toggle_floating)`.
  Stacking → if `layout() != .floating`, record it in `top.last_layout` and
  restore; else apply `last_layout`, and do nothing when there is none.
* **Restore to the tile after maximize (decided).** Add
  `Toplevel.maximize_from: ?snap.Layout`, set in `setMaximizedOn` when the
  window was tiled; un-maximize reapplies that tile instead of
  `maximize_restore`. Applied everywhere (button, Super+Up, double-click,
  band, grid), since two rules for one state would confuse. Undo already
  records `layout`, so undo is unaffected.

## 4. Control band input (Stage 3)

**As built (Stage 3):** `ui.window_chrome.Slot` and `bandSlotAt` (unit
tested); `ChromeHit.band` after resize; `detectResizeEdges(..., outside_only)`;
`Input.band_press` with release → `window_commands.forSlot`/`run`, travel →
`Input.startMoveFrom` (grab and unsnap measured from the press);
`MoveSnap.keep_y_fraction` for side and bottom presses. Both left and right
press act as primary. The resize grab stays enabled for maximized windows in
border mode (it carries the band's sides and bottom) and `chromeHitAt` keeps
them from resizing; `chromeAcceptsInput` accepts band pixels. Not done here:
Escape canceling a band press (a release still decides), and the hint,
which moves to Stage 4 with the painting it needs.

### 4.1 One chrome hit test (Stage 1 refactor)

**Done in Stage 1.** `Toplevel.chromeHitAt(sx, sy)` in
`toplevel/chrome_actions.zig`, beside `controlAt` and `iconAt`, in frame
coordinates (the `.chrome` hit's `sx, sy` already are frame-local, so one pair
of coordinates serves all three callers):

```zig
pub const ChromeHit = union(enum) {
    control: chrome.ControlKind, tab, icon, resize: resize.Edges,
    title,   // titlebar space that is none of the above
    frame,   // sides and footer, or outside the resize reach
};
```

Order: control / tab / icon (titlebar items win), then resize, then title,
then frame. `passthroughMotion`, the `.chrome` press in `buttons.zig` and
`chromeAcceptsInput` all switch on it, and `detectResizeEdges` lost its
`has_control_at_point` argument (the rule lives in `chromeHitAt` now).
Stage 3 adds `band: Slot` between resize and title.

### 4.2 Resize in border mode

`detectResizeEdges` gains `inside: f64` (today `reach_inside`, 4) in Stage 3,
when border mode first needs it. Border mode
passes 0: resize lives only in `reach_outside`, the band owns the frame's own
pixels. Buttons mode passes 4 and is unchanged. Corner zones stay 16 px along
each edge, outside only.

### 4.3 Press, click, drag

New `Input.band_press: ?BandPress { window_id: u64, slot: Slot, x: f64, y: f64, button: u32 }`
(window by id, like `taskbar_drag`, so a window closing under a press is safe).

* **Press** (left or right) on `.band`: focus the window (the `.chrome` branch
  already does), store `band_press`, clear pointer focus, cursor `grab`.
  Middle press: nothing.
* **Motion** with a press: once travel ≥ `snap.click_slop_px` (new, 5),
  clear `band_press` and call `startMove` with the grab offset computed from
  the **press** point, so the window does not jump by 5 px. `unsnap_from` is
  also the press point, so the 12 px unsnap counts from the press.
* **Release** within the slop on the same window: if the slot under the pointer
  is still the pressed slot, `run(forSlot(top, slot, button == right))`.
  Left/right both act as primary on the band in phase 1 (right reserved).
* Escape during a press clears it (`Input.cancelDrag` path).
* Double-click on the band: nothing extra. Two clicks on `top` maximize then
  restore, which is what the user asked for twice.

### 4.4 Tear-off from any side

`grabs.floatGrabbed` keeps the x fraction and clamps `grab_y` into the
titlebar. For a press on `left`, `right` or `bottom*` of a maximized or tiled
window, keep the y fraction too (`grab_y = fraction_y · new_h`), so the band
under the pointer stays under the pointer. Top segments keep today's
behavior.

### 4.5 Hover and hint

* `Toplevel.band_hover: ?Slot` and `band_pressed: ?Slot`, set from
  `passthroughMotion` via `setHover`; changes repaint only the affected
  strips (§5) and schedule frames.
* Cursor on the band: `grab` (pressed: `grabbing`). Use `ui/client_cursor.zig`
  names so Hyprcursor themes resolve them.
* Optional hint (`window_control_hints`, default on): after 600 ms at rest on a
  segment, a small label near the pointer, e.g. "Tile top left · drag to move",
  "Restore · drag to move", "Minimize · drag to move". One deadline timer, no
  idle wakeups; it hides on motion off the segment, a press, or a window
  change. Reuse the dock tooltip painter if it can anchor to a layout box;
  otherwise a `PanelBuffer` overlay as `taskbar/window_menu.zig` does.

### 4.6 What stays the same

Titlebar drag, titlebar double-click, icon → window menu, tabs and their
drags, Super/Alt+drag move and resize, drag-to-edge snapping
(`snap.targetAt`) and keyboard tiling.

## 5. Control band painting (Stage 4)

**As built (Stage 4):** `toplevel/control_band.zig` paints the band between
the inner border and the client in four strips, each with its own memo of
the segment states it shows, so a hover change repaints one strip. The hit
area is the whole frame border (ring included), matching what is drawn.
Revised after the owner compared it with the prototype: the band is one
continuous beveled ring at rest (no ticks, no visible segments), a pixel
clear of the outer ring so the two read as concentric rings; only the
hovered or pressed segment shows, as an accent-tinted groove. The bevel
is shaded from the outline's normal and `relief_light_angle`, so it
follows any radius or polygon outline and works on light and dark themes.
Tokens: `window_band_fill`, `window_band_hover` (optional; unset: the ring
in `window_fg` at 6 %, hover `accent` at 40 %), `window_band_active_alpha`
(accent on the segment that would restore; default 0, as it breaks the
ring), `window_band_relief` / `window_band_hover_relief` (`raised` /
`inset` in the twelve themes with `relief_depth > 0`). Dimmed inert segments and the grid tokens
are not added; the hint is left for after the owner sees the band.

`toplevel/control_band.zig`, modeled on `toplevel/inner_border.zig`: four
strip nodes (top, bottom, left, right) in `frame_tree`, `PanelBuffer` rasters
proportional to the perimeter, no full-window buffer, no idle repaint.

* Memo: width, height, scale, radius, `shapeKey`, band, hover slot, pressed
  slot, active slot (the slot whose command is Restore: e.g. `top` when
  maximized, `left` when half-left), inert slots, opacity, theme colors.
  Repaint only strips whose memo slice changed (hover moves within a strip
  repaint one strip).
* Stacking: above `frame_fills` and the titlebar node (the top strip lies on
  the titlebar's top rows), below corner accents and the shape pass ring.
* Each segment is painted with `ui.relief` using the band tokens: a raised
  bar at rest, `window_band_hover_relief` (inset groove on relief themes) on
  hover, pressed = inset deeper, active = tinted. Segment boundaries get a
  short divider tick so the eight zones are readable.
* The cursor-following light uses the existing `border_glow` shape pass.
  The visible band under the pointer owns the light, independent of which
  window has keyboard focus. Off the band, the usual focus glow still applies.
* Disabled when: buttons mode, no server decorations, fullscreen, minimized,
  closing, `chrome.shapes` false (fallback: flat fill via `frame_fills`).
* Titlebar buttons: in border mode `chrome_actions.controlAt` returns null and
  the titlebar raster skips them (`chrome.zig` around the `controlRectFor`
  calls at L402, L431, L472); the title gets the freed width. Add
  `controls_hidden` to `ChromeState` and `TitlebarMemo`.

### Theme tokens (`ui/theme.zig`, `theme_file.zig`, presets)

| Token | Default | Meaning |
|---|---|---|
| `window_band_width` | 6 | logical px |
| `window_band_fill` | `window_bg` | rest color |
| `window_band_hover` | `window_border_hover` | hovered segment |
| `window_band_active` | accent at 35 % | segment whose command is Restore |
| `window_band_divider` | `window_divider` | ticks between segments |
| `window_band_relief` / `window_band_hover_relief` | `.flat` / `.flat` | sculpting |
| `window_grid_cell` | 56 | grid cell, logical px |
| `window_grid_bg`, `window_grid_divider`, `window_grid_hover`, `window_grid_danger` | from window tokens | grid colors |
| `window_grid_relief`, `window_grid_cell_relief` | `.flat` | sculpting |

Themes with `relief_depth > 0` (amber-dawn, amber-dusk, arctic-blue,
candy-arcade, classic-95, graphite-amber, graphite-scarlet, gruvbox-ember,
lime-dusk, paper-slate, rose-dusk, teal-dusk) set band `raised` / hover
`inset` and grid `raised` / cells `inset`: that is the Lattice neumorphic
look. Others stay flat and rely on the glow: the Lattice "hover light" look.

## 6. Window grid (Stage 5)

**As built (Stage 5):** `src/window_grid.zig` (state, input, painting; pure
`cellAt`, `exitSlot`, `slotForKey` unit tested). Super+press on a window or
its titlebar arms `Input.grid_press`: release without travel opens the grid
with its center under the pointer, travel starts a move (now in every
desktop mode, where classic and canvas used to pass Super+drag to the
client). `window_commands.Command` gains `close` and `toggle_floating`
(Super+V on tiling workspaces; elsewhere floating ↔ `Toplevel.last_layout`).
Config `window_grid` (`?bool`, unset follows border controls) and
`window_grid_flick`; theme `window_grid_cell`; Settings toggle "Super+click
opens the window grid" under Window controls (flick stays config-only);
`open_window_grid` action bound to Super+G. Cells use the theme's
`surface_hover`, accent and `window_band_hover_relief`; no separate grid
color tokens.

**Revised with the owner (2026-12-15): two grids, no action in a center.**
The first grid's center is "More": it opens a second grid of window
actions, whose center ("Back") returns. Second grid: 7 Always on top,
8 Fullscreen, 9 Close (where a close button sits), 4 / 6 previous / next
workspace, 1 Float / Tile, 2 Always float (or tile) this app, 3 Undo (the
`undo` action: reverts the last layout change; it cannot reopen a closed
window). Every cell flicks, Close included: no click guard, fewest clicks.
Right-click dismisses either grid without running a command. Window menu
and Force close stay on the taskbar chip. Super+G and the Menu key open the grid at the pointer over a
window and behave as Super+click, flicks included (Super+click itself is
taken by a host session when nested).

**Revised with the owner (2026-12-15): leave through a cell, with a landing
preview.** Choosing by angle as soon as the pointer left the center ran 2,
4, 6 or 8 whenever a diagonal stroke grazed them. Now the cell under the
pointer only highlights and previews; the cell runs when the pointer leaves
the grid through it: where its path crosses the outer edge of the cells
(`exitSlot`, offsets from the center), so a stroke that clipped 2 on its way
out of 3 runs 3, and a fast flick that skips cells is judged by where its
path crosses. The margin beyond the cells counts as outside, so a grid
clamped against a screen edge can still be left there. Back to the center or
Escape cancels; a click still runs a cell at once. A 400 ms dwell was
considered and rejected: a pause on every action, and a resting pointer
misfires. The preview is the drag's snap outline (`snap.Preview`, now with a
danger tone) at the box `window_commands.landing` reads from the same state
and rectangles the move uses (tile rect, maximize area, strip snap via
`auto_tiling.stripSnapPreview`, shared with the drag preview, restore
geometry); Fullscreen shows the output, Close outlines the window in the
danger color, Float/Tile its landing; minimize, workspace moves, On top,
Always float and Undo show none.

**Disabled cells and segments (2026-12-15).** `forSlot` also returns null
for a strip snap that does not land on the tile's side of the viewport
(`auto_tiling.stripSnapFits`, `snap.landsIn`): a lone window's right half
becomes the first column, on the left, and its quarters a full column. The grid dims those cells; the band shows a
hovered or pressed one as a faint neutral tint, never the accent groove.
A window explicitly set to Float is the exception: its quarter control uses
the screen quadrant without entering the strip, and a second click on that
corner restores the original floating frame. Half, keyboard, and drag snaps
keep their existing routes.

**Neighbor swaps.** The grid, live window border and Start/Launcher
preview rims share `window_commands.forSlot` and
`window_command_swaps.zig`. In a horizontal scrolling strip, a middle
side cell (4 or 6) swaps the source column with the immediate adjacent
column, even off-screen. A corner exchanges the chosen member of a split
neighbor or forms a split with a lone neighbor. Covered columns block the
operation; it never skips a column or wraps. Hover does not scroll.
A completed command reveals its result as needed without taking keyboard
focus. One Undo restores the whole exchange. At a strip end, a side
without a neighbor keeps the ordinary half-snap rules.

**Client-drawn titlebars.** With Border controls and Other applications set
to Always, a forced frame around a client-drawn window keeps only the rim.
Clients that request a server frame, explicitly framed window rules, and
compositor titlebar tabs keep their usual titlebar. Buttons mode is unchanged.

**Grid look (2026-12-15).** Cells are the shared button background
(`ui.widgets.button.paintBackground`): raised on relief themes, the
selected treatment (pressed relief, accent) while hovered, the theme's
disabled look, Close destructive, and the pointer edge glow through
`interaction_surface` glow entries. The grid's surface follows the popup
material setting, as the window menu. `snap.Preview` recolors on every
showing, so outlines follow theme changes.

`src/window_grid.zig` (state, layout, gesture), `window_grid_paint.zig`
(raster), pure geometry tested in `window_grid_tests.zig`.

### Opening

* **Super+click on a window** (`window_grid`; decided: on by default only
  with `window_controls = "border"`, off with buttons; the user can turn it on
  either way). No Alt+click. In `buttons.zig`,
  a Super+left press on `.surface` or `.chrome` arms `grid_press` instead of
  starting the move at once. Travel ≥ `click_slop_px` → today's path
  (`startMove`, or the canvas pan when `pan_modifier = super`). Release within
  the slop → open the grid with cell 5 centered on the release point.
  The press is consumed in every mode (today classic/canvas pass a Super+press
  to the client; Super+click in apps is rare).
* **`open_window_grid` action** (catalog entry, default `super+g`, which is
  free at `911e9f1`): opens over the window under the pointer, else centered on
  the focused window, in keyboard mode.
* Clamp the grid into the output's usable box; the cell-5 center may then not
  be under the pointer, which is fine: direction is measured from it.

### Choosing

* Left-click a cell to run its command (`window_commands.forSlot`).
  Right-click dismisses either grid.
* **Leave the center** (`window_grid_flick`, default on, Lattice behavior):
  once the pointer is more than half a cell from cell 5's center, the
  direction picks the cell, by angle: 8 sectors with corner sectors 50° and
  side sectors 40° (diagonal protection), not by which cell the pointer
  crossed. Pure function `sectorAt(dx, dy, cell) ?Slot`.
* Cell 5 primary = close, guarded: ignored within `snap.double_click_ms` of
  the opening click. Secondary = toggle floating.
* Keys: main-row digits and keypad keys use the displayed keypad order
  (7 = top left and 1 = bottom left). Arrows move a highlight. Return/Space
  activate. Escape, right-click, a click outside, a workspace switch or the
  target closing cancels.
* The grid owns the pointer while open, like the switcher and window menu:
  add it to the early "open popup" checks in `buttons.zig` and to
  `motionReachesClient`/`pointer_constraints.candidate` so a constrained
  client does not see the motion.

### Look

Cells show an icon of the result (the tile shape inside a small screen
outline, as in the prototype), a short label, and the state: "Restore" where
the window already is. Inert cells dimmed. Cell 5 shows ✕ / float glyph with
"Close" and "Float"/"Tile". Header line: window title, "Click 5 to close".
Grid tokens as in §5. Open/close uses the menu animation curve and honors
reduced motion.

## 7. Settings and config (Stage 2)

`window_grid` is `?bool` (null = follow `window_controls`); Settings writes
an explicit value once the toggle is touched.

Config (`[compositor]`, `.enumeration`/`.boolean` in `loader_fields.zig`,
documented in `default.zig`, saved with `setting_save.saveCompositor`, applied
live in `config_runtime/apply.zig`, following `switcher_style` and
`dialog_button_order`):

```toml
window_controls      = "buttons"  # buttons | border: titlebar buttons, or the control band round each window
# window_grid        = true       # Super+click on a window opens the 3×3 window grid;
#                                  # unset: on with border controls, off with buttons
window_grid_flick    = true       # in the grid, leaving through a cell runs it
window_control_hints = true       # name a band segment after a short rest on it
```

A live switch of `window_controls` changes `frameBorder()`, so every
decorated window refits: call the same path a theme change takes
(`Toplevel.refreshTheme` for all windows, then the tiling reflow).

Control Center, Appearance → **Windows** group (`appearance.zig` `groups`,
next to `chrome_height`):

* "Window controls": segmented **Buttons | Border** (`window_controls`), with a
  one-line description under it: "Border: click an edge to tile, maximize or
  minimize; drag it to move. Resize from just outside the edge."
* "Super+click opens the window grid": toggle (`window_grid`).
* In the Windows advanced disclosure: "Control band width" px slider
  (`window_band_width`, 4–12, live preview via `slider_live`), "Choose by
  moving out of the center" (`window_grid_flick`), "Name edge segments on
  hover" (`window_control_hints`).
* `search_index.zig`: entries for each (keywords: "border edge band tile
  quarter half maximize minimize buttons titlebar", "grid super click tic tac
  toe"). Shortcuts page: `open_window_grid` in the window group of
  `shortcut_catalog.zig` with the same availability as `toggle_maximize`.
* Optional later: offer the style in the welcome chooser.

## 8. Stages and PRs

Each stage builds and passes `zig build` and `zig build test`; integration
tests only where named. Owner does strict QC on the real machine.

| Stage | Branch / PR | Content | Behavior change |
|---|---|---|---|
| 1 | `refactor/chrome-hit-and-commands` | `chromeHitAt` (§4.1), `window_commands.setLayout` (§3) under `tileFocused` | none |
| 1b | same PR, separate commit | restore-to-tile after maximize (`Toplevel.maximize_from`) | un-maximize of a tiled window |
| 2 | `feat/border-controls` | config keys, theme tokens, `chrome.frameBorder` + `controlBand`, titlebar buttons hidden in border mode, settings rows, search, docs | only in border mode |
| 3 | same branch | band hit, press/click/drag, tear-off y fraction, hover, hint | border mode |
| 4 | same branch | `control_band.zig` painting, preset updates | border mode |
| 5 | `feat/window-grid` | grid overlay, Super+click arming, `open_window_grid`, keys | Super+click on windows |
| 6 | later | §9 | — |

## 9. Later (not in this plan's PRs)

* **Titlebar-less windows** (`window_titlebar = "full" | "none"`, border mode
  only). Windows with published tabs or a leading button keep their titlebar;
  others show only the band, title in the taskbar and window menu from the
  taskbar chip. Needs `titlebarHeight` = band, and a place for the icon menu.
* **CSD halo**: a band outside client-decorated windows (GTK4, Firefox) so the
  controls work everywhere. Needs the band outside the geometry, so the gap
  rule from the prototype comes back; inert when maximized or edge-tiled.
* **Per-window rule** `[[window_rules]] controls = "buttons" | "border"`:
  needs `borderWidth()` per toplevel instead of the global `frameBorder()`.
* Screen-size band at low canvas zoom.

## 10. Tests

* Unit (`zig build test`):
  * `bandSlotAt`: each segment, the 25 % boundaries, polygon miss via
    `insideFrame`, band 4 and 12.
  * `forSlot` table: each slot × {floating, each tile, maximized, automatic,
    dialog}, Restore cases, inert cases.
  * `detectResizeEdges` with `inside = 0`: no hits inside the frame.
  * `exitSlot`: inside → null, straight and diagonal exits, a grazed side
    cell, fast flicks judged where their path crosses the edge.
  * keypad/digit mapping.
* Integration, one Python file `tests/border_controls.py` (pointer via IPC,
  `wait_for("window_geometry_settled")` before each step):
  click `left` → half-left; click `left` again → floating at the old rect;
  click `top` on a tiled window → maximized; click `top` → back to the tile
  ; press `right` and drag 40 px → moved and floating; click `bottom` →
  minimized; Super+click → grid open; key `9` → top-right; Super+click, click
  5 at once → not closed (guard).
* `tests/window_snapping.py` and `tests/appearance_chrome.py` must pass
  unchanged in buttons mode.
* Expose `control_band_px` and the grid state in the window/inspect JSON so
  the test can find segments without duplicating the rule.

## Decisions

Settled by the owner on 2026-12-14 (all as recommended):

1. Border mode keeps the titlebar; only the three buttons go. Titlebar-less
   windows stay in §9.
2. The control band sits inside the frame (a thicker frame border), not
   outside like the prototype.
3. Un-maximize returns a previously tiled window to its tile, everywhere
   (Stage 1b).
4. The grid opens on Super+click only; no Alt+click, no Win Lock.
5. `window_grid` defaults on only with border controls.
