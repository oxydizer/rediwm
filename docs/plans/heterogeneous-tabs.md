# Plan: heterogeneous tabs (one window, several apps)

Status: phase 1 built; phase 2 step 4 built (see "As built"), 2026-12-15. Written from a read of master
(`51cf8e2`); file references are from reading, not from a build.

Goal: windows of different `rediwm-*` apps share one frame and one titlebar
strip, for example Files, Editor and Terminal tabs side by side. Tear-off keeps
working, and a tab can move between apps' windows.

Builds on [titlebar tabs](titlebar-tabs.md) (`rediwm_titlebar_tabs_v1`, now
version 5) and [editor multi-window](editor-multiwindow.md).

## Decisions

* **Chosen: one flat strip.** The window shows one row of tabs, made of one
  *segment* per member window, in group order:
  `[Files: src · Downloads] [Editor: main.zig · notes.md] [Terminal: zsh]`.
  There is no app-level row.
* **Chosen: a cross-app drop snaps to the nearest segment boundary.** A tab
  can't land inside another client's segment. See "Drop placement".
* **Chosen: whole-window grouping first** (phase 1, compositor only, no
  protocol change), then single tabs moving between apps (phase 2).
* **Apps don't learn about each other.** Each member keeps publishing its own
  strip exactly as today. The compositor combines the strips, decides which
  member is in front, and sends the existing events (`select`, `move`,
  `tear_off`, `drop_on`) to the client that owns the tab.
* **No new protocol requests.** An earlier sketch needed a `step_out` request
  for Ctrl+Tab at a segment's edge. It isn't needed: the compositor already
  knows each strip's order and selected tab, and it already sees Ctrl+Tab
  (`keyboard/process.zig`, `clientWantsTabCycle`). See "Keyboard".
* **Only windows with a published strip can join** (`titlebar_tabs.active()`).
  Third-party windows are out of scope. This is not the old `window_tabs`
  grouping that PR #212 removed: nothing is per app, nothing is listed in
  Control Center, and nothing about a group is saved to disk.
* **Name: `TabGroup`, not "stack".** `window_stacking.zig` already means
  z-order.

## What the code says

* `Toplevel.titlebar_tabs` (`Toplevel.zig:166`) is a strip's only source.
  `toplevel/tabs.zig` builds the strip (`tabStrip`, `fillTabs`), hit-tests it
  (`tabAt`), and drives the press, reorder and drag-out
  (`tabPress`/`tabMotion`/`tabRelease`/`tabDetach`). `stepTab` calls
  `TitlebarTabs.step` (wraps within one strip).
* `input/tab_drop.zig` `target` refuses any strip of another client ("Never
  another application's strip"). That is the gate phase 2 opens.
* `TitlebarTabs.Manager.tear_off` remembers `{client, x, y, deadline}` for
  2 s. `lifecycle.zig:171` (`takePlacement`) opens that client's next toplevel
  under the pointer. Phase 2 adds a *join* variant of this hint.
* `chrome_tabs.Tab.id` is `u64`, protocol ids are `u32`, so a combined strip
  can pack the owner into the high bits without changing the toolkit type.
* `title_tabs.dropIndex` gives the index under the pointer, unaware of
  segments.
* Hidden-but-alive windows exist already: minimize keeps a client mapped and
  sends `suspended` (`chrome_actions.zig`, `setXdgSuspended`, xdg-shell v6+).
  Anything that picks a window to focus checks `window_visibility.visible`
  (root `AGENTS.md`).
* `set_cycle_shortcut` (v4) lets an app take Ctrl+Tab instead of the window
  switcher. Files, Editor and rediterm all handle it.
* rediterm already publishes its tabs and handles `tear_off`
  (`rediterm/controls.zig`), so all three target apps are ready app-side.
* Side tabs (`sideTabs`, the rail) are the vertical variant of the same strip.
  Segments must work there too.

## Model: `src/TabGroup.zig`

* `TabGroup { members: ArrayList(*Toplevel), front: usize }`. A member list
  in strip order. `Toplevel.tab_group: ?*TabGroup`. A group with one member
  dissolves.
* **The group owns window state** and the front member carries it: position,
  size, workspace, output, floating/tiled slot, maximized/fullscreen,
  Always on Top. Switching the front member copies that state to the new
  front, and only then hides the old one (one frame, no gap). A joining
  window takes the group's state. A leaving window keeps the state it had
  when it left the group.
* **Hidden members** are a new visibility reason next to minimized: alive,
  mapped, `suspended`, no frame callbacks, scene nodes off. They are skipped by
  layout (auto-tiling, scrolling columns), the taskbar, the switcher and
  focus picking, via `window_visibility.visible`. They are *not* shown as
  minimized.
* **Size:** every member is configured to the group's size when it changes,
  so switching shows no resize. Minimum size is the largest member minimum,
  maximum the smallest member maximum.
* **Dialogs:** a dialog of a hidden member brings that member to the front
  first, so a modal never hides behind another app.
* **Leaving:** a member that closes or unmaps leaves. If it was in front, the
  neighbour on the right comes forward, otherwise the one on the left.

## Strip

* `toplevel/tabs.zig` `fillTabs` fills from every member in order when the
  window is in a group. Each `Tab.id` becomes `(member slot << 32) | client id`.
  `active` is true only for the front member's selected tab.
* `Strip` gains `segments: []const Segment` (`{ start, len, icon }`), part of
  `layoutHash`. The painter (`ui/widgets/title_tabs_paint.zig`) draws a
  separator between segments and the owner's app icon at the start of each
  segment, only when the group mixes clients. Icons come from `app_id` via
  `icon_service`, never from the client, so one app can't pass its tabs off as
  another's.
* The leading slot (menu button) belongs to the front member. Middle click,
  close button, progress and attention work per tab, sent to the owner.
* Scrolling (`tab_first`) keeps the selected tab in view across the whole
  strip.

## Switching

* Clicking a tab of another member: bring that member to the front, then
  `sendSelect` to its client if the tab isn't already its selected one.
* Wheel on the strip (`input/axis.zig`) and `stepTab` walk the combined strip:
  inside a segment as today, across a boundary by bringing the next member
  forward and selecting its first (or last) tab. Wraps at the ends.

## Keyboard

The front app has reserved Ctrl+Tab (`cycle_shortcut`) and handles it itself.
In a group, `clientWantsTabCycle` checks first whether the front member's
selected tab is at the edge of its segment in the pressed direction. If it is,
the compositor takes the key and steps across the boundary as the wheel does.
Otherwise the key goes to the app as today. The compositor's idea of "selected"
can be one commit behind the app's. At worst one keypress lands a tab early,
which is acceptable.

## Gestures

### Phase 1: whole windows

* Dragging the **only tab** of a strip out of its window and releasing over
  another window's strip (any client, both strips active) joins the dragged
  window into that window's group at the snapped index. The compositor does
  this alone: no event is sent. Today `tabDetach` sends nothing for a last
  tab, so this adds a new path instead of changing one.
* Dragging a member's only tab out and releasing **anywhere else** takes it
  out of the group as a window of its own, placed under the pointer.
* The tab ghost (`tab_ghost.zig`) and the drop marker (`Strip.drop_index`)
  work as they do for tear-off.
* Later: dropping a window with several tabs onto a strip through a titlebar
  move-grab. It needs strip hit-testing during a move, which phase 1 doesn't.

### Phase 2: single tabs between apps

* `input/tab_drop.zig` `target` accepts strips of other clients when both are
  detachable. The marker index is snapped (below).
* On release over another client's strip: `sendTearOff`, with the hint
  extended from `{client, x, y}` to `{client, x, y, join: {group id, index}}`.
  `takePlacement` returns either a position or a join. In `lifecycle.zig` a
  join adds the new toplevel to the group *before* the first map, so it never
  shows as a separate window. If the group has gone by then, it falls back to
  the pointer position.
* Same client, in any segment of any group: `drop_on` at the exact index, as
  today.
* Inside your own segment: `move`, as today.
* The last tab of a strip moves the whole window (phase 1 path), because
  `tear_off` is never sent for a last tab.

### Drop placement

A pure function in `ui/widgets/title_tabs.zig`, with tests:
`snapToBoundary(index, segments, own_client) -> usize`. An index inside a
segment of another client goes to that segment's nearer edge, and an exact
middle goes to the end. The marker jumps there while the pointer moves, so
the result is visible before release. An index inside a segment of the
dragged tab's own client is not snapped.

Example, a Terminal tab over `[Files: A · B · C · D] [Editor: x · y]`: over A
or B the marker sits before A, over C or D it sits after D, between Files and
Editor.

## Window actions

* **Close button:** asks every member to close, front member first, one at a
  time, so the Editor's unsaved-work prompt and the Terminal's
  running-process prompt still run. Ctrl+W stays per tab in the app. A segment
  whose last tab closes leaves the group.
* **Taskbar, switcher, cover flow, laser previews:** one entry per group,
  showing the front member (title, icon, preview).
* **Window grid, border controls, window menu:** act on the group.
* **Foreign toplevel list:** keep every member listed. Hidden ones are not
  `activated`.
* **Window capture of a hidden member:** keeps its last frame while
  suspended. Acceptable for v1; note it in the capture notes.
* **Layout autosave / workspace restore:** groups are not saved. After a
  restart, members come back as separate windows.

## IPC and tests

* `ipc/handlers_widgets.zig`: add `tab_group` (group id) and `front` to each
  window node, so tests can check membership without screenshots. Drive the
  gestures with synthetic pointer input (`[ipc] automation`). No test-only
  hooks.
* Unit tests: `snapToBoundary`, combined-id packing, segment-aware
  `layoutHash`.
* Integration, kept small: join a one-tab Terminal into a Files window, switch
  by click and by Ctrl+Tab across the boundary, drag it back out. Phase 2:
  move an Editor tab into a Files window and back.

## Phases and gates

1. **Group model and hidden members**: `TabGroup.zig`, visibility reason,
   layout/taskbar/switcher/focus skip, state copy on switch, dialogs bring the
   owner forward. Gate: windows can be grouped and switched through an IPC
   test command. No strip changes yet.
2. **Combined strip**: segments, packed ids, painter separators and segment
   icons, click/wheel/Ctrl+Tab across segments, side tabs. Gate: the existing
   tab raster test in `chrome_tests.zig` still passes unchanged for
   single-client strips.
3. **Whole-window gestures**: last-tab drag joins and leaves, close-all,
   taskbar and switcher show one entry per group. End of phase 1 of the
   feature.
4. **Single tabs between apps**: cross-client targets, `snapToBoundary`, join
   hint in `takePlacement`/`lifecycle.zig`.
5. **Polish**: a drag hovering a tab of another segment brings that member
   forward (spring-loaded, like drag-taskbar-reveal: drag a file from Files
   onto the Editor tab and drop it into the document), an app icon on the
   ghost tab, and a titlebar move-grab that drops whole multi-tab windows.

Before finishing each phase: `zig build`, `zig build test`, and the
integration suites for what changed.

## Risks and open questions

* **Join timing:** the 2 s hint can match the wrong window if the app opens
  another one first (a dialog, a second New Window). Accept only a toplevel
  that has a strip with one tab, and attach it when it maps.
* **Focus when switching:** keyboard focus moves between clients. Check
  text-input-v3 `leave` and `enter` with the Editor's find bar and the
  Terminal's IME open.
* **Decided:** the close button closes the whole group (step 3b).
* **Decided:** a group whose members are all one client has no segment icons
  (step 3c).
* **Decided:** Always on Top and floating are the group's (steps 3d, 3e).

## As built

* Toolkit groundwork (`ui/widgets/title_tabs.zig`): `Segment` and
  `Strip.segments`, hashed only when present; `memberTabId` / `memberSlot` /
  `clientTabId` (slot 0 is the client's id unchanged, so existing strips keep
  their ids and hashes); `snapToBoundary`; the painter draws a hairline
  (`taskbar_border`) between segments. Nothing in the compositor fills
  `segments` yet: the group model (phase 1) is the first caller.
* Phase 1, step 1 (group model): `src/TabGroup.zig` with `join`, `leave`,
  `detach`, `bringToFront`; `Toplevel.tab_group`. Hidden members are
  minimized (no minimize animation) and `workspaces.visible` is false for
  them, which keeps them out of the taskbar, dock, switcher, start menu and
  focus fallback; the overview skips them too. `restore` of a hidden member
  calls `bringToFront`. The new front takes the old one's workspace,
  maximized/fullscreen state, or position and client size. IPC:
  `tab_group_join {id, into, index?}`, `tab_group_leave {id}`, and
  `tab_group_front`/`tab_group_index` on window data.
  `tests/tab_groups.py` covers join, switching by restore, leave and close;
  the test client publishes a one-tab strip on `publish TITLE`.
* Phase 1, step 2 (combined strip): `fillGroup` in `toplevel/tabs.zig` fills
  every member's tabs (`TitlebarTabs.fillMember`, packed ids) and the
  segments (`TabGroup.segments`). Every consumer routes through `tabOwner`
  (strip id → member window, its strip and the client's id) and
  `selectTab` (brings the owner to the front, then sends `select`): clicks,
  middle-click and close, the wheel and `stepTab` (which cross segments and
  wrap), side-rail reveal, drag-hover switching (`drag_tab_hover.zig`), and
  drag-out (`tab_drop.zig`, which for now refuses a group as a drop target).
  A reorder that ends outside its own segment snaps back. Ctrl+Tab past
  either end of the front's own tabs is taken by the compositor
  (`groupTabCycle` in `keyboard/process.zig`) and steps into the next
  member. A hidden member's commit repaints the front.
* Phase 1, step 3a (last-tab drag): a tab that is its window's only one
  (`draggedWholeWindow`: the owner's strip has one tab) goes out of the
  window like a detachable tab, whether or not the client set
  `set_detachable`, since the compositor alone moves the window. Over any
  other window's strip (`tab_drop.target`, `TabGroup.canJoin`) the marker
  snaps to the nearer edge of the segment under the pointer, whatever its
  client (`title_tabs.snapToEdge`; a window not in a group is one segment),
  and `windowDropAt` maps that edge to a member index through
  `TabGroup.segment_slots`. On release the window joins there and comes to
  the front. Released anywhere else, a member leaves its group under the
  pointer (`TabGroup.detachAt`: the group's size, not maximized or
  fullscreen, grabbed 100 px into its titlebar like a torn-off tab, focused);
  a window of its own stays where it was. `tests/tab_groups.py` drags a
  one-tab window into another's strip and back out.
* Phase 1, step 3b (close-all): `Toplevel.closeWindow` closes the window as
  the user sees it, every member of a group (`TabGroup.close`), and is what
  the close button, border controls, Alt+F4/`close_window`, the taskbar
  chip's close, the window menu, the window grid and the start menu's window
  list call. A tab's own close, a foreign-toplevel client's close and IPC
  `close_window` stay per window. The front is asked first; when the asked
  member unmaps (`TabGroup.gone`, from `handleUnmapped`) the window now in
  the group's place is asked, so each app's prompt shows in front, one at a
  time. The chain goes on only while nobody answers: a key press for the
  focused window or a pointer press on a window (`TabGroup.noteInput`,
  `noteKey`), when that window or the one it is a dialog of was asked,
  stops it, whatever the answer was (cancel or confirm), and the rest stay
  open. So do switching the front and the asked member leaving by drag or
  IPC. Closing again starts over from the front. Input costs nothing while
  no group is closing (`closing_groups`).
* `protocol/rediwm-titlebar-tabs-v1.xml` lists `commit` (v1) after
  `set_detachable` (v2) and `leading_activated` (v1) after `drop_on` (v2),
  which `wayland-scanner` warns about. Reordering would renumber opcodes and
  break clients built against the XML, so the order stays, a comment in the
  XML says so, and the test helper (`tests/always_on_top_protocol.py`)
  hides only that warning. A clean order needs a new interface name
  (`rediwm_titlebar_tabs_v2`, proposed in #308); do it only together with another change that
  breaks the protocol anyway.
* Phase 1, step 3c (segment icons): when a group's strip mixes clients,
  `Strip.segment_icons` holds one `SegmentIcon` per segment, looked up from
  the member's app id at the titlebar icon's size (`segmentIcons` in
  `toplevel/tabs.zig`, sharing that cache entry). The painter draws it
  inside the segment's first tab, before the title, and in the first tab
  shown when the strip is scrolled into a segment, so tab geometry, hit
  testing and the drag arithmetic are unchanged. A missing icon draws the
  generic glyph; one still loading draws nothing until the icon service's
  wake repaints the chrome (icon ids are in the layout hash). A group of one
  client's windows has no icons and looks like a single window.
* Phase 1, step 3d (tiled groups): a new front takes the old front's layout
  (`TabGroup.handOver`, on switching and when the front leaves or closes).
  A snapped tile is set on it; an automatic tile, a tree leaf or a
  scrolling column, is keyed by `workspace_order`, so the two swap orders
  and the new front takes the old one's leaf, the way a launch placeholder
  hands its leaf on. The old front's float choice (`auto_float`,
  `auto_float_override`) goes with it, so the group floats or tiles as one,
  and the leaving window keeps it. A window that leaves gets a tile of its
  own; one that leaves by drag on a tiling desktop is placed under the
  pointer and then tiled. `tests/tab_groups.py` runs a second session on a
  tiling desktop.
* Phase 1, step 3e (Always on Top per group): `window_stacking.set` on a
  member gives every member the same choice and tells each member's menu
  (`publish`); `handOver` gives a new front the old front's effective state
  and the order is reconciled after the switch. A window that leaves keeps
  the state it had. `tests/tab_groups.py` sets it from the front's menu,
  switches, and clears it from the new front's.
* Phase 1, step 3f (one entry per group, audited): the taskbar and its
  previews, the window menu, the switcher (linear, circular, cover flow),
  the start menu's window list, the overview, the mini map and game
  detection all filter with `workspaces.visible`, which is false for a
  member behind the front, so each shows the group once, as its front. An
  activation request (an app raising its window) or a dock click on a
  hidden member restores it, which brings it to the front. The foreign
  toplevel list keeps every member, hidden ones as minimized. Layout saving
  (`workspace_persistence.zig`) stores a hidden member as not minimized, so
  after a restart members come back as windows of their own, all shown.
* Phase 1, step 3g (undo): a layout undo snapshot records which windows
  were hidden group members (`group_hidden`). On apply (`layout_undo.find`)
  those restore nothing, and an entry whose window is now hidden applies to
  the group's current front, which holds the group's tile key after
  `handOver`; the tree keys are renamed by window identity, so without this
  the group's tile went to the hidden member. Undo has one slot and a tab
  switch records a focus entry, so Super+Z right after a switch undoes the
  focus: it now restores a hidden member (switching back) instead of
  focusing a window that is not shown (`executeUndo`).
* Phase 1 is complete.
* Phase 2, step 4 (single tabs between apps): `tab_drop.target` accepts any
  window's strip whose own client is detachable, a tab group's too, when
  the dragged tab's client is (`tabs.tabDropAt`). The marker snaps out of
  other clients' segments (`title_tabs.snapToBoundary`; a window not in a
  group is one segment of its client). Where it lands on a segment of the
  tab's own client, edges included, the drop is `drop_on` to that member's
  strip at the index within its segment (`.tab`, `into`, `tab_index`),
  whether the window is in a group or not. Otherwise it is a join
  (`.join`): `sendTearOff` records `TitlebarTabs.Join {into, index}` (the
  hovered window's id and the member index of the edge, as for a whole
  window) in the tear-off hint, and the event the client gets is the same
  as for any tear-off, so no protocol change was needed (#308 stays
  separate). `takePlacement` returns a `Placement {x, y, join}`; a joining
  hint is taken only by a window of that client with no parent and a strip
  of exactly one tab, so a dialog or another new window opened first leaves
  it for the right one. `handleMapped` places the window under the pointer
  as before and, at its end, `joinTornTab` joins it to the target's group
  (by id; a target that has gone or is full leaves it where it is) and
  brings it to the front, in the same dispatch as the map, so no frame
  shows it alone. `TabGroup.canTake` checks the target before the drop. A
  window's only tab still moves the whole window (phase 1 path). The
  strip must be committed before the window's first buffer, as Files,
  Editor and rediterm do (`client_tabs.sync` runs before rendering); a
  window whose strip comes later opens where the platform puts it and does
  not join. `tests/titlebar_tabs_client.c` now acts like an app with tabs
  in several windows (`tabs T1 T2 ...`; `select`, `tear_off` opening a
  window titled `APP_ID #N`, and `drop_on`), and `tests/tab_groups.py`
  `between_apps` moves a tab into another client's window (joining at the
  end), drops a second tab of the same client on that segment inside the
  group, moves it back out to its first window, and joins a tab of the
  other client at the start of a third strip.
* Phase 2, reorder across segments: a reorder inside a group's strip that
  ends outside the tab's own segment no longer snaps back (phase 1 did, so
  a one-tab member could not be moved in the strip at all). Its index,
  counted in the strip without the dragged tab, goes where a drop from
  outside would (`reorderAcross` in `toplevel/tabs.zig`): a window's only
  tab moves its whole window to the nearer segment edge (`TabGroup.move`,
  also used by `join` within a group) and brings it to the front; another
  tab touching a segment of its own client is moved there (`move`, or
  `drop_on` for another window of that client), and otherwise its client
  tears it off into a window that joins the group at the nearer edge. 
  `between_apps` reorders a one-tab member past another client's
  tabs, and a tab of a two-tab member past another client's tab.
* Phase 3 (polish), snapped reorder preview: `title_tabs.Drag.snapped`, set
  by the owner as the pointer moves, overrides the slot under the pointer
  (`rawTarget`) for the preview and `release`. In a group's strip
  `snapReorder` (from `tabMotion`) sets it from `landing`, the one function
  that both previews and carries out a reorder (`reorderAcross`, now also
  used for reorders inside the tab's own segment), so a tab never shows
  among another application's tabs and lands where it shows. A landing
  that cannot happen (a full group, a strip that is not detachable) shows
  the tab back in its place.
* Phase 3, drag-hover switching was already in place since phase 1 step 2
  (`drag_tab_hover.zig` goes through `selectTab`): a drag resting on
  another member's tab brings that member forward.
* Phase 3, app icon on the ghost tab (`tab_ghost.zig`): the tile shows the
  icon of the window that owns the dragged tab (`tabOwner`, so in a group
  the member's, not the front's), looked up from its app id at the
  titlebar icon's size like the segment icons, before the title. It is
  drawn once when the tab leaves the strip; an icon not loaded by then
  shows the generic glyph for that drag. Every ghost has it, not only in
  groups.
* Phase 3, whole windows by a move grab (`input/window_drop.zig`): a
  window with a strip moved by a move grab (its titlebar, or Super+drag)
  and released over another window's strip joins that window's group at
  the nearer segment edge, in front (`TabGroup.joinWindow`); a group moved
  this way joins with every member, in order, and dissolves
  (`TabGroup.canTakeWindow` checks every member and the room). The moved
  window is under the pointer, so `stripUnder` walks `World.tree`'s frames
  top down, skipping it, and stops at the first window at the pointer:
  only its strip counts. `processMove` keeps the marker on that strip
  (`input.tab_drop_target`, shared with tab drags, which never run at the
  same time) and fades the moved window to 45 % (`strip_drop_fade` in
  `applyOpacity`) so the marker under it shows. `endMove` asks
  `window_drop.finish` first: a join drops the move's undo entry and skips
  placing and snapping; a cancel only clears the marker and the fade.
  Tiled windows moved by the tiling grab are not covered. `between_apps`
  moves a two-member group by its titlebar onto a three-member group's
  strip.
* Phase 3 is complete.


### Showing a maximized tab at its final size

For explicit tab selection in a settled, maximized XDG group, keep the
old member visible and focused while the chosen hidden client configures.
Reveal the new front only after the current configure and matching client
size have committed. Cancel an unready selection on timeout, superseding
selection, or member removal. This first gate does not change the handoff
for drag/drop, external activation, fullscreen, or strip covers.
