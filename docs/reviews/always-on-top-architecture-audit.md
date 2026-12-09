# Always on Top: architecture audit

Date: 2026-12-09. Branch `feat/always-on-top`, rebased on master `b0612c71`
("Files: Open containing folder from search results (#232)"). Read from
source; nothing here was observed at runtime unless marked so. "Confirmed"
means read in the current source. "Needs runtime evidence" means the source
cannot settle it.

Scope is the reduced one in the owner's handoff: compositor-owned state, a
checked action in the two existing window menus, automatic treatment of
recognized browser PiP windows, and correct stacking above fullscreen
windows. Titlebar gestures, accent glyphs, shortcuts, new public IPC and new
menus are out.

## A01 What exists on master

* Confirmed: no Always on Top state, rule key, menu row or stacking class.
  `grep -rn always_on_top src` finds nothing. The branch held only the two
  design commits (`docs/plans/always-on-top.md`).
* Confirmed: a game in front already keeps keyboard focus when a window maps.
  `toplevel/lifecycle.zig` `mapsBehindGame` uses `output/game.zig`
  `inFront` (keyboard-focused fullscreen or borderless window). Such a window
  maps unfocused, **below** the focused window (`placeBelow`), so today a
  PiP opened during a game is hidden under it.
* Confirmed: window rules have open-time `focus` and live `floating`
  (`config/window_rules.zig`); live rules are re-resolved on identity change
  (`lifecycle.handleIdentityChanged`) and config reload
  (`config_runtime/apply.zig`).

## A02 The two menus

1. **Compositor window menu**, `taskbar/window_menu.zig` (`Input.window_menu`,
   one for all outputs). Opened from a taskbar chip (`input/buttons.zig`,
   `open`), a dock item (`openDock`), the titlebar app icon of a
   server-decorated window without tabs, or a right press on the leading
   button of published tabs (`toplevel/chrome_actions.zig` `windowMenuAt`,
   `openWindow`). Target: `Menu.target: ?*Toplevel`, captured at open.
   Rows are fixed at open (`fillRows`) as `Action` values; `activate` copies
   what it needs, closes the menu, then acts. Stale targets: `Input.zig`
   closes the menu when a window it `references` goes away, and
   `findWindow` checks `in_world`, `backend_gone`, `closing` for picker rows.
   Checked state: painted from live state in `paint` (only `desktop_mode`
   rows today, with `checkmark`).
2. **Native application menu**, the leading (app icon) button of
   `rediwm_titlebar_tabs_v1`. A left press sends `leading_activated`; the
   app opens its own menu: Files `app_menu.zig` (`toggleAppMenu`, rows are
   `AppAction`, indexes = rows, checked rows painted with `checkmark`),
   Editor `app_paint.zig` (`openMenuAt`, rows are `app.Action`/`labels`,
   `wrap`/`line_numbers` checked). Only these two apps publish a strip
   (`ui/client_tabs.zig` users). Target: the strip belongs to one
   `wl_surface`; the compositor maps it to its `Toplevel`
   (`TitlebarTabs.toplevel`, `Manager.attach`). There is no way today for
   the app to read or change compositor window state.

Smallest transport for (2): protocol version 5 of `rediwm_titlebar_tabs_v1`
(private to rediwm and its bundled apps): an `always_on_top` event carrying
the effective state, and a `set_always_on_top` request. The app keeps only a
display mirror of the last reported value; the compositor stays
authoritative. No public IPC command is added.

## A03 Paths that change window stacking

All window frames (`Toplevel.frame_tree`) are children of `World.tree`
(`toplevel/create.zig`), together with `world_desktop_tree` (first child),
zone headers, the canvas grid (lowered), and Xwayland override-redirect
trees (`xwayland_unmanaged.zig`, raised to top on map). Ordering changes:

| Path | Today | With Always on Top |
|---|---|---|
| `toplevel/focus_close.zig` `raise` | `raiseToTop`, or below the scrolling floor (`scroll_tiling.raiseFloor`); then `syncXwaylandStack` | floor = the lower of the scrolling floor and the first pinned frame, for an unpinned window |
| `world/focus.zig` `raiseWithOwners`, `raiseTransientChildren` | call `raise` | unchanged; pinned class follows owners (A04) |
| `xwayland_surface.zig:422` X11 restack request | calls `raise` | unchanged |
| `toplevel/lifecycle.zig` unfocused map | `placeBelow(focused)` | then `settle` lifts a pinned window above unpinned ones |
| `scroll_tiling.zig` `restack`, `raiseFloor` (Layer enum) | layers background < strip < floating < foreground per workspace | new top layer `pinned` |
| `world/overview_hover.zig` `lift`/`restack` | temporary raises, restored newest-first | `stacking.reconcile` after the restore in `overview.finish` |
| `effects/window_move.zig`, `chrome_sync.zig`, `inner_border.zig` | nodes inside a frame | not window order |
| `effects/window_minimize.zig` | flame tree below the taskbar tree | not window order |
| `Xwayland.preferWorkspace`, `syncGeometry`, `workspaces.zig:704` | X11 restack in scene order | follows scene order, unchanged |

Decision: keep one scene parent and enforce the invariant "every pinned
frame follows every unpinned frame among `World.tree`'s toplevel children"
(`window_stacking.zig`). Confirmed reasons: `syncXwaylandStack` and
`preferWorkspace` read sibling order; projection and hit testing read scene
order (`scene_data`, `projection_pick.c`); a second parent would need its own
pane, transform and clipping set-up (`projection.setTreePane`). Ordering is
reconciled on state change only, never per frame.

## A04 Transients, modal dialogs and tabs

* Confirmed: `raiseTransientChildren` raises every visible child after its
  owner; `raiseWithOwners` raises a modal dialog's owners first.
  `Toplevel.raise` must never put an owner above its transients
  (`docs/agent-notes/windows.md`).
* Decision: the stacking class of a window is pinned when it or any owner
  (`Toplevel.owner()`, up to 32 levels) is Always on Top. A dialog of a
  pinned window is pinned with it, so raising the owner cannot cover its
  dialogs. A pinned dialog of an ordinary owner sits above its owner, which
  already holds.
* Effective Always on Top itself stays per window (menu check, IPC).
* Confirmed: compositor tab groups are gone (#212). Published titlebar tabs
  are one window; hidden tabs are the client's business. Nothing to do.
* Visibility: minimized, other-workspace and closing frames are disabled
  (`workspaces.refresh`, `window_visibility`); order does not show them.

## A05 Rules and metadata timing

* Confirmed: `resolveInitialRules` runs on the xdg initial commit
  (`xdg.zig` `handleCommit`) and at X11 map; `open_rules` are fixed then.
  `live_rules` are re-resolved on every title/app ID change and on reload.
* Confirmed (source): rules apply in order and the last matching value wins.
  Built-in defaults go before user rules, so any user rule overrides them.
* Firefox sets the PiP title after its first commit on Wayland (Mozilla bug
  1874766, comment: a KDE rule broke because the title came late). An
  open-time `focus = false` from a title rule can therefore miss. The map
  path asks all rules again for `focus` only, user rules winning (revised
  after the independent audit, AOT-06).
* Browser metadata (from public reports; needs runtime evidence here):
  * Firefox, Wayland: `app_id = "firefox"`, title `Picture-in-Picture`
    (Hyprland window dump, KDE and niri rules). Flatpak `org.mozilla.firefox`,
    Floorp `floorp` (KDE rules). The title is the en-US string and is
    localized.
  * Firefox, X11: WM_CLASS class `firefox`, instance `Toolkit`, from the
    window type `Toolkit:PictureInPicture` (Mozilla bug 1575136, bspwm rule
    `firefox:Toolkit`).
  * Chrome on Wayland: the PiP window has an **empty** app ID while the
    main window has `google-chrome` (KDE bug 509420, Chromium issue
    446124896); title `Picture in picture`.
  * Chromium/Chrome on X11: title `Picture in picture` (i3 report). Class of
    the PiP window not found in a primary source.
  * Brave, Edge, Vivaldi: only title-based user rules found.
* Decision: ship built-in rules for the Firefox family only (identity plus
  title). Chromium-family PiP is not identified by anything but its title, so
  it stays untreated; the README gives a user rule to add after checking
  `rediwm-msg` window data on the owner's machine.

## A06 Fullscreen, scanout and pointer constraints

* Confirmed: `scene_output.c` scans out only when the output pass has one
  entry (`len == 1`) and the rest of `try_scanout` passes. A visible pinned
  window on that output adds an entry, so composition is used; when it
  closes, minimizes or leaves the output, the next frame has one entry again.
  No scanout code change. Needs hardware evidence (T11, T12);
  `tests/direct_scanout.py` covers the log line headless.
* Confirmed: `output/game.zig` decides the game by keyboard focus and
  geometry, not stacking, so tearing, VRR and game mode keep following the
  game. Whether tearing still happens with a composited PiP on top needs
  hardware evidence.
* Confirmed: a pointer constraint is active only while its surface holds
  pointer and keyboard focus (`pointer_constraints.candidate`). A locked
  pointer gets no motion (`clientMotion` returns null), but synthetic
  refreshes (`processCursorMotion(0)`, `refreshPointer`: camera, zoom, drag
  lift, overview exit and more) hit-test again. A PiP raised under the
  hidden, locked cursor would then take pointer focus and release the
  game's lock. Decision: while a pointer **lock** is active and its surface
  still has keyboard focus, a refresh does not move pointer focus. Real
  motion is unchanged; confinement is unchanged.
* Keyboard focus: the PiP maps without activation (built-in `focus = false`,
  and `mapsBehindGame` already holds during a game).

## A07 Lifecycle transitions that reconcile

* map (both focus paths), unmap/destroy (no action: removing a node keeps the
  invariant), effective state change (manual, rule on identity change,
  config reload), overview exit, owner change (`set_parent`: the class can
  change; reconcile there), minimize/restore and workspace moves (frames
  keep their order; restore raises through `focus`).

## A08 Test fixtures

* Unit: `config/window_rules.zig` tests (parse, resolve, precedence);
  `window_stacking.zig` gets tests of the reorder plan on a plain model.
* Integration: `tests/taskbar_peek.py` `context_menu` drives the compositor
  window menu (rows move by one; the test follows); `tests/window_rules.py`
  reads live rules through `get_window_rules`; `tests/scrolling.py`,
  `tests/overview.py`, `tests/direct_scanout.py`,
  `tests/pointer_constraints.py`, `tests/xwayland.py` for regressions.
* No fixture runs a real browser or game; T06-T12 for real PiP need the
  owner's machine.

## Environment limit

This sandbox has Zig 0.17.1 but cannot fetch the zig-wayland and libvterm
packages or wlroots 0.20's dependencies, as in earlier sessions. `zig build`,
`zig build test` and the integration suites could not run here.

## Independent audit follow-up (2026-12-09, reviewed at `7ecbfb2d`)

* AOT-03, AOT-04: the demotion anchor now checks the active window before
  following its modal owners, and both the active window and the resolved
  owner must be mapped, visible, not minimized or closing, ordinary, outside
  the unpinned group, on the same workspace and in the same scene parent
  (`chooseAnchor`, unit-tested). An independently pinned modal dialog no
  longer selects its ordinary owner.
* AOT-06: `window_rules.mapFocus` replaces the built-in-only re-check.
* AOT-05: open; a characterization task (design doc, Qualification).
* AOT-07, AOT-08: integration regressions added (design doc, Qualification).
