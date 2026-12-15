# Window, focus and Xwayland notes

Read when changing window lifecycle, focus, tiling, workspaces, dialogs,
output placement, drags or Xwayland. General rules remain in
[AGENTS.md](../../AGENTS.md); input is in `src/input/AGENTS.md`, the dock in
[dock notes](dock.md) (also for dock and start-menu drags).

## Windows and focus

* **Unmapped ≠ destroyed.** `frame_tree` stays disabled until `handleMapped`;
  `focusSurface`/`minimize`/`restore` need `in_world`; `destroyNow` asserts
  `backend_gone` (or a compositor-owned backend).
* **Dock geometry:** reserve space only without auto-hide; use
  `dockAreaBox` for the dock and taskbar popups, `usableBox` for windows.
  Read [dock details](dock.md) before changing the dock,
  its painting, layout/reservation, OSD clearance, hover or auto-hide.
* **Outputs without a saved position** are placed by `output/auto_place.zig`
  in session order, never `addAuto`: a monitor that drops out (a wake from
  sleep) comes back to its old place, and windows ride along with outputs
  that move (`auto_place.Carry`). Windows moved off a lost output keep their
  first home until moved (`rememberOutputDisconnect`); `tests/output_reconnect.py`.
* **Tiles are compositor-owned geometry** like maximize (`snap.zig`,
  `forcedGeometry()`). `Toplevel.layout()` reads the `maximized` field, not
  `isMaximized()` (xdg acks later). Leaving a layout without moving goes
  through `leaveLayout()`.
* **Tiles glide and workspaces slide.** `setAutoTile(rect, animate)` eases
  like snapping (`auto_tiling.Manager.quiet` for non-user reflows). A switch
  keeps the leaving workspace's frames shown but inert
  (`rediwm_projection_set_tree_inert`) until `tickSwitch` settles; anything
  that stops showing a window mid-slide calls `finishSwitch`. Input follows
  what is drawn and `chrome_box` sizes are animated: tests
  `wait_for("window_geometry_settled")` before pointer input or geometry
  snapshots.
* **Floating is decided in `auto_tiling.isFloating`**, strongest first:
  welcome chooser, the window's own override, dialogs and fixed-size
  windows, `[[window_rules]]`, the app's saved choice (`app_float.zig`),
  `floating_apps` globs. The saved choice is cached on the window
  (`app_float_generation`); reset it where the app ID can change. Only an
  explicit user choice writes `app_float`, and nothing stores an app ID in
  readable form there: hash it with `app_key.zig`. Settings lists no apps.
* **`Backend.shell` windows** (Settings) paint into `scene_tree` and present
  with `presentOwned`. No wl_surface: focused = first in `world.toplevels`,
  activated, no seat focus (`hasKeyboardFocus`). Never close one from a
  widget callback; details in `src/control_center/AGENTS.md`.
* **Modal dialogs hold their owner** (`Toplevel.isModal`: xdg-dialog-v1 or
  `_NET_WM_STATE_MODAL`, only with an owner). `focusSurface` passes focus to
  `World.modalHolder` and raises the owners right beneath it; minimizing the
  dialog minimizes the owner. A minimized owner's dialogs are hidden, not
  minimized (`window_visibility.visible`): anything picking a window to focus must
  check that, since focusing a hidden dialog restores its owner.
* **Desktop keyboard focus is shell focus:** taking it clears seat focus; a
  surface gaining seat focus, or a `.shell` window, takes it back.
* **Input** details are in `src/input/AGENTS.md`. Cross-cutting: every client
  motion path calls `clientMotion` then `sync`; Escape cancels drags through
  `Input.cancelDrag` (wlroots doesn't); compositor drop targets
  (`desktop_drop.Target`) end the grab before negotiating;
  `wlr_data_source_send` closes its fd.

## Vertical titlebars

* `ui/widgets/title_rail.zig` supplies frame-local control and tab geometry
  to the shared tab model, painter, input and IPC. The frame includes
  `horizontalFrame()` beyond the client width. Position the client using
  `clientLeft()` and `clientTop()`. The temporary header slides the content
  down while the stable vertical frame inset stays at `titlebarHeight()`.
  The header and rails use the titlebar's premultiplied `chrome.fillColor()`.
  Only the top edge and upper rail reveal the header. Leaving starts a
  one-shot 2.5 s timer. Tab hover keeps its own flyout and hides the header.
  The flyout's panel glass belongs immediately below the flyout and above
  the client. Without glass, the label uses a near-opaque theme tint.
* `verticalChrome()` describes window controls, `sideTabs()` the published
  strip. Only side tabs enable the width toggle. When the axes differ,
  `rail.secondaryBand` puts the tabs in a second buffer. Keep its geometry
  in frame coordinates until painting. Publication of the first or last
  tab can change frame insets and must refit tiled and maximized windows.
* `toplevel/rail.zig` holds a window's outer width during expansion and
  coalesces changes behind the client configure acknowledgement. Parking
  keeps the window mapped. Its offset is visual, and focus restores it.
  The second control toggles maximize and restore. The third uses normal
  taskbar minimization. Parking is a separate fourth control.
  `Theme.stackLeft()` determines the stack edge and collapse direction.
  Parked compact rails reserve the first row for the app icon.
  Exercise both sides and horizontal fallback with `tests/files_chrome.py`.

## Xwayland

* X11 renders at N = `ceil(max output scale)`. `Xwayland.create` runs before
  outputs exist; `refreshScale` recomputes N after `Output.create`. Reproduce
  ordering bugs with per-output config scale, not `REDIWM_SCALE`. Scale
  changes wait for a restart once X11 surfaces exist.
* Units: `clientSurfaceGeometry()` X units; `clientGeometry()`,
  `requestSize()`, `commitPosition()` world units (`ceil(surface/N)`);
  `applySizeClip()` surface units; `surfaceScale()` = N.
  Content trees use `rediwm_projection_set_tree_scale(1/N)`; X11 chrome
  density is 0.75.
* Clamp stale off-screen geometry of new X11 windows in
  `handleRequestConfigure` (except `open_rules`/`forcedGeometry()`).
* Keep `scene.restack_xwayland_surfaces = false`; `Toplevel.raise` syncs scene
  and X11 stacking and never raises an owner above its transients. Compositor
  hit tests can't prove X11 routing.
* xwm maps an Xwayland surface only from the commit listener it adds when the
  surface is associated. The Wayland commit often runs before `WL_SURFACE_SERIAL`,
  so that listener misses the buffer. `attachSurface` maps a surface that
  already has one. Association's property reads also pull later X events into
  libxcb while the Wayland socket is the one being dispatched, and the X
  handler then never wakes. `input_fence.kick` flushes a marker so those
  queued events are polled. Without both, the window never reaches the IPC list.
