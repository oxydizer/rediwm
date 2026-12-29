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
* **Modal dialogs hold their owner** (`Toplevel.isModal`: xdg-dialog-v1 or
  `_NET_WM_STATE_MODAL`, only with an owner). `focusSurface` passes focus to
  `World.modalHolder` and raises the owners right beneath it; minimizing the
  dialog minimizes the owner. A minimized owner's dialogs are hidden, not
  minimized (`window_visibility.visible`): anything picking a window to focus must
  check that, since focusing a hidden dialog restores its owner.
* **Tab groups** (`TabGroup.zig`, docs/plans/heterogeneous-tabs.md): a
  member behind the front is minimized and `TabGroup.hidden`, which makes
  `workspaces.visible` false, so it is in no window list and never focused.
  `restore` on it brings it to the front instead. A window that unmaps
  leaves its group first (`handleUnmapped`). Test fixtures that build a
  `Toplevel` from `undefined` must set `tab_group = null` if they reach
  `workspaces.visible`.
* **Desktop keyboard focus is shell focus:** taking it clears seat focus; a
  surface gaining seat focus takes it back.
* **Input** details are in `src/input/AGENTS.md`. Cross-cutting: every client
  motion path calls `clientMotion` then `sync`; Escape cancels drags through
  `Input.cancelDrag` (wlroots doesn't); compositor drop targets
  (`desktop_drop.Target`) end the grab before negotiating;
  `wlr_data_source_send` closes its fd.

## Application decorations

* Appearance → Window Chrome → Other applications saves
  `[compositor] other_app_chrome`. With `"automatic"`, only an explicit
  Wayland server-decoration request gets a frame. Managed X11 windows
  follow their decoration hints. `"always"` and `"never"` override those
  preferences except for RediWM clients (Wayland app IDs starting with
  `rediwm-`). An explicit `[[window_rules]]` decoration mode takes priority.
  Fullscreen and workspace chrome visibility still apply.
* Border window controls put `"always"` in effect
  (`CompositorConfig.otherAppChrome`) and leave the saved value alone.
  Settings then shows Always, disabled; Buttons bring the saved value back.
* Clint (`src/native_decoration.zig`) gives a window its rim and titlebar by
  the same rules, from the commit that acknowledges the mode (KDE: the next
  one). `src/native_titlebar.zig` paints Classic's shared raster. Every
  client is told to keep its own header while titlebars are at the side. An explicit
  `server` rule is passed on as it is. The app icon opens the taskbar's
  window menu under the lease of `xdg_toplevel.show_window_menu`
  (`native_seat_windows.showIconMenu`).
* Clint's tab groups (`src/native_tab_group.zig`) keep Classic's rules
  through `desktop_model.tab_group` and `tab_landing`. A hidden member is
  `minimized` and `tab_hidden`; showing it takes the front's place
  (`window_take_place`) and its leaf in the automatic layout (`tile_key`),
  so nothing else may depend on a hidden member's own geometry or
  workspace. Scene code reaches groups only through `server.tab_host`,
  so the replay fixtures link without them. `tests/native_scene/tab_groups.py`
  runs Classic's scenarios on Clint.
* `src/taskbar/window_menu_model.zig` holds the window menu's rows, order,
  labels, size and row painting for Classic and Clint. Clint's
  seat takes window actions only with no button held, so its rows act on the
  release. Both save an app's floating choice through `app_float_jobs.zig`,
  which changes the policy only after the file is written.
* `Toplevel.decorationPolicy` chooses what to offer. XDG and KDE change
  frame geometry on the client commit. With neither protocol, `"always"`
  adds a frame immediately, even if the client draws its own titlebar.
  Check `tests/decorations.py`, `tests/kde_decorations.py` and
  `tests/appearance_chrome.py`.

* Border mode keeps one Close button on RediWM headers, to the right of
  a horizontal tab strip. When RediWM only adds a rim around a client
  header, leave its buttons to the client. The painted Close box supplies
  hit testing and the window widget tree; it uses the same close request
  as Buttons mode, including for tab groups.
* GTK apps that use the session's window button preference get Close
  only in Border mode. Only a native seat session writes the setting;
  the app settings worker owns the write. Buttons mode and normal logout
  restore the prior GSettings override, if the setting still holds our
  value. Apps that set their own layout are unchanged.

## Vertical titlebars

* `ui/widgets/title_rail.zig` supplies frame-local control and tab geometry
  to the shared tab model, painter, input and IPC. The frame includes
  `horizontalFrame()` beyond the client width. Position the client using
  `clientLeft()` and `titlebarHeight()`. The temporary header slides over
  the stationary client. Its visible rows set its input and blur bounds.
  Blur behind the overlay samples the client, while a pinned header samples
  the backdrop below the shadow.
  The header and rails use the titlebar's premultiplied `chrome.fillColor()`.
  With side controls, `[compositor] titlebar_visibility` selects the extra
  top bar. The default `on_hover` reveals it at the top edge and upper rail,
  unless the app did not request a frame (for example, Brave with forced
  chrome). Leaving starts a one-shot 450 ms timer. Tab hover keeps its own
  flyout and hides the temporary header. `always_visible` reserves the
  header height in the frame. `hidden` suppresses the header. Neither
  changes a published top tab strip or horizontal window controls.
  The flyout's panel glass belongs immediately below the flyout and above
  the client. Without glass, the label uses a near-opaque theme tint.
* `verticalChrome()` describes window controls, `sideTabs()` the published
  strip. Only side tabs enable the width toggle. When the axes differ,
  `rail.secondaryBand` puts the tabs in a second buffer. Keep its geometry
  in frame coordinates until painting. Publication of the first or last
  tab can change frame insets and must refit tiled and maximized windows.
* `toplevel/rail.zig` holds a window's outer width during expansion and
  coalesces changes behind the client configure acknowledgment. Keep
  `pending_extra` separate from the displayed `extra` until the matching
  commit so the divider and client buffer move together. Parking
  keeps the window mapped. Its offset is visual, and focus restores it.
  The second control toggles maximize and restore. The third uses normal
  taskbar minimization. Parking is a separate fourth control.
  `Theme.stackLeft()` determines the stack edge and collapse direction.
  Parked compact rails reserve the first row for the app icon.
  The expanded rail uses the Files splitter on its client-facing edge.
  Dragging previews locally. Release saves `[compositor] title_rail_width`
  in logical pixels and updates all expanded rails. Apply client limits
  per window without writing a constrained width back on toggle or reload.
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
