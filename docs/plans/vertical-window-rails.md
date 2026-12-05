# Vertical window rails

Design and implementation proposal for a RediWM theme. The settings and sizes
below are proposed starting points for the prototype.

## Window chrome

- **Side rail.** Put close, maximize/restore, and minimize at the top of an
  always-visible rail. Stack tabs below the controls. The rail can sit on the
  left or right of the window and reserves space on that edge.
- **Two widths.** Start at roughly 44 logical pixels compact and 200 expanded.
  A dedicated toggle expands the rail toward the app. Keep the window controls
  aligned to the outer edge. Compact tabs show their full title on hover.
  Expanded tabs are horizontal rows stacked vertically, with room for titles,
  status indicators, and close buttons. Scroll when the available height runs
  out. Remember the width state per window through minimize and restore.
- **Hover title.** A thin target at the window's top edge reveals a strip with
  the app icon and title. The strip slides down and pushes the app surface down
  with it. The rail stays put throughout. The strip doubles as a window drag
  handle and stays open while hovered or while that drag is active.
- **Parked windows.** Minimize hides the app surface and parks a compact version
  of its rail at the configured screen edge. The app icon and tabs stay
  available. Clicking the icon restores the window. Clicking a tab restores
  directly to that tab. Restore brings back the prior rail width and the
  window's placement or layout state. Stack parked rails down the edge and let
  the stack scroll when it fills the available height.

## Settings

```toml
[theme]
chrome_control_layout = "rail" # "horizontal" or "rail"
chrome_rail_side = "left"      # "left" or "right"

[compositor]
dock_position = "left"      # existing setting
minimize_style = "park"       # proposed setting
parked_window_side = "right"  # "left" or "right"
```

The theme can ship a left-side dock and right-side parking as its defaults.
The rail side on open windows and the parking side are independent. When the
dock and parking share an edge, put the dock outermost and the parked rails just
inside it. Keep the horizontal decoration layout available to existing themes.

## Implementation

### 1. Resolve frame geometry and move the controls

- Resolve separate left and right decoration insets, title strip bounds, rail
  bounds, and individual control rectangles. Feed those into frame sizing,
  client positioning, painting, and input. The current frame assumes the same
  border width on both sides, and clicks and hover assume all controls fit
  inside the titlebar. Update those paths together. Start with
  [shared chrome geometry](../../src/ui/window_chrome.zig),
  [toplevel layout](../../src/toplevel/layout.zig),
  [chrome presentation](../../src/toplevel/chrome_sync.zig), and
  [control actions](../../src/toplevel/chrome_actions.zig).
- Resolve each width against the available space and the client's minimum width.
  Keep the outer frame stable when toggling the rail. Request the final client
  width once per toggle and animate the chrome in the compositor. Use the
  client's committed size when completing the transition.
- Wire the appearance options through theme parsing, serialization, and reload.
  Theme packs already support `dock_position` in `[layout]`. If the pack also
  supplies parking defaults, explicitly allow those fields and keep user
  overrides authoritative. The rail applies to RediWM's server-side
  decorations. Apps with their own decorations retain their own chrome.
  See [theme parsing](../../src/ui/theme_file.zig) and
  [theme packs](../../src/config/theme_pack.zig).

### 2. Give the shared tab strip a vertical layout

- Extend the existing tab strip with vertical geometry and compact and expanded
  presentations. Share that geometry across drawing, hit testing, scrolling,
  drag reorder, and drop targets. Keep the existing tab model, app publishing
  protocol, and actions for both app tabs and compositor window groups. Position
  the leading app button and new-tab affordance within the rail where present.
  See the [shared strip](../../src/ui/widgets/title_tabs.zig),
  [compositor tab actions](../../src/toplevel/tabs.zig), and
  [tab protocol](../../protocol/rediwm-titlebar-tabs-v1.xml).
- Derive menu anchors from the actual client origin and open menus inward from
  either rail edge. Files and Editor currently use only the anchor's X
  coordinate. Pass the full rectangle through those menu handlers and update
  the protocol documentation for side placements.
  See the [Files](../../src/files/client_tabs.zig) and
  [Editor](../../src/editor/client_tabs.zig) handlers.

### 3. Reveal the title independently

- Animate the title strip and the client subtree's vertical offset together.
  Keep the client's buffer dimensions steady throughout the reveal. Use the
  presented offset for picking and keep client popups aligned with their parent.
  Use a stationary top-edge target so the pointer can reveal and enter the strip
  without immediately hiding it. Defer dismissal during a pointer press or grab
  so the app does not slide under an active interaction.
- Let floating frames grow downward when there's room. In tiled, maximized,
  and other height-constrained cases, reserve the reveal travel within the
  assigned bounds. While hidden, that space is at the bottom. Keep the tab rail
  outside this vertical animation.

### 4. Represent minimized windows at the screen edge

- Reuse existing minimize and restore transitions, including focus handoff,
  modal ownership, and Wayland suspension or XWayland minimized state. Draw the
  parked rail as a compositor-owned representation of the minimized window.
  Reuse rail tab geometry and look up the window and tab by stable IDs on
  activation. Restore the window's previous state and dispatch selection via the
  existing tab path. See [minimize and restore](../../src/toplevel/chrome_actions.zig)
  and [window groups](../../src/window_tabs.zig).
- Lay out the stack per output, accounting for the dock and panel reservations.
  Update entries when a window restores, closes, changes workspace, or moves
  between outputs. Reconcile the stack on output removal. Prototype a stable
  parking lane so minimizing the first window leaves neighboring tiles in place.
  Check the cost of reserving it on narrow displays. See
  [dock geometry](../agent-notes/dock.md) and
  [output layout](../../src/output/layout.zig).

## Verification for implementation

- Exercise left and right rails, both widths, narrow windows, overflow, tab
  reorder, and popup placement. Verify the horizontal mode as well. Start with
  [Files chrome](../../tests/files_chrome.py), [terminal tabs](../../tests/terminal_tabs.py),
  [window tabs](../../tests/window_tabs.py), and [theme packs](../../tests/theme_packs.py).
- Check hover entry and exit, title dragging, client clicks and popups during
  the slide, and steady client dimensions. Cover floating, tiled, maximized,
  and fullscreen transitions with native Wayland and XWayland clients at integer
  and fractional output scales.
- Check parking with either dock edge, overflowing stacks, restore to a chosen
  tab, dialogs, workspace switches, and output reconnect. Reuse the
  [dock](../../tests/dock.py), [workspaces](../../tests/workspaces.py), and
  [output reconnect](../../tests/output_reconnect.py) suites where applicable.
  Follow the repository's [build and test instructions](../../TESTING.md).
