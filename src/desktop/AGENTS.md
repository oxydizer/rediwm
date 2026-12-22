# Desktop icons and sticky notes (`[desktop] enabled`)

Desktop keyboard focus and compositor drop targets are in the
[window notes](../../docs/agent-notes/windows.md).

* `App` (`app.zig`) and its worker (`watcher.zig`) never depend on the
  compositor; the worker is a thread that never calls the host. Tests set
  `REDIWM_DESKTOP_DIR`.
* **Desktop never copies, moves or trashes files itself** for its own drags
  and pastes: they are Files I/O jobs (`transfers.zig`, its own thread owned
  by the worker; starts `rediwm-files --service` if needed; conflicts `ask`).
  Internal releases go through `dnd.dropAction` (`app_transfer.dropDragged`),
  Ctrl read at release; Home/Trash are never in a payload. A folder that is
  part of the drag still receives the other icons, and is left out of that
  move. Created duplicates
  are placed at the drop point from the job's `results`. Inbound client drops
  and pastes (`.drop` in the worker) are jobs too; only a link dropped on
  empty space is made by the worker.
* **A drag that leaves the desktop becomes a Wayland drag**
  (`embedded_drag.zig`): when the pointer of an icon drag reaches anything
  but the desktop, `handOver` snapshots the files (`App.takeDrag`) and starts
  a seat drag with a compositor-owned source (`text/uri-list` + the Files
  transfer marker, copy|move, never deleting: the receiver performs moves).
  `wlr_drag_create` gets `stand_in`, a zeroed `wlr_seat_client` naming only
  the seat: wlroots 0.20 reads nothing else with a source attached; recheck
  on upgrades. The picture is the desktop's stack, in `Input.drag_icon_tree`.
  Released back over the desktop it ends as the desktop's own drop
  (`dropOwn` → `App.dropSnapshot`).
* One retained canvas published as 240-logical-px tiles (`embedded.zig`); only
  damaged tiles get new buffers. Rasterize the selection band once per paint;
  repair clips snap outward to device pixels. Labels/icons are rasterized at
  exact scale. The canvas is calloc'd on the first paint and freed 3 s after the
  last (`canvas_idle_ms`); each tile knows whether the canvas holds it
  (`valid`), and damage reaching a stale tile repaints it whole. A tile with no
  visible pixel keeps its node and texture at opacity 0: not drawn, still the
  desktop for picks, updated in place when it shows something again.
  Selection colors come from `Theme.desktopSelectionColor`,
  `desktopSelectionBorder` and `desktopSelectedColor`: explicit desktop tokens
  win, otherwise they follow the shell accent, including on live reload.
  Call `Desktop.themeChanged` so cache invalidation also schedules its paint;
  an unrelated output frame alone does not pass the desktop's pending gate.
* **The grid fills the output.** Columns count from the right (saved cells
  keep their meaning) and share the whole width: cells are at least 96px and
  stretch by a few pixels so the first and last column sit the same distance
  from the edges whatever the output width (`grid.zig`). Drawing keeps the
  icon and label at their designed size, centered in the cell (`ox` in
  `iconPattern`), so nothing outside `grid.zig` may assume a 96px cell or
  derive x from a column. The column count is deliberately unchanged
  (`reserve`): changing it moves every saved position.
* Home and Trash use typed layout keys. Visibility only changes grid
  membership on the compositor thread. Hidden items retain their placement
  preference and consume worker snapshots. A collision can change the visible
  cell without replacing the saved preference.
* Mounted volume icons use the Files storage monitor and verify its reported
  mount roots against the kernel table on the worker. Their runtime target
  and stable layout key have separate lifetimes. Save merges disconnected
  volume positions. Volume icons can be repositioned, but neither drag
  direction carries file authority. The desktop menu only opens Files;
  UDisks has no unmount method conditional on the captured mount identity.
  Volume Properties is read-only. The worker probes capacity through a directory
  descriptor, verifies its mount ID before/after fstatvfs, and delivers a
  token- and mount-bound result to a window built from Files' shared Properties
  card. The UI never computes directory totals or offers permission edits.
  Closing the dialog, losing focus, disabling volume icons, or replacing the
  mount invalidates results. On platforms without descriptor mount identity,
  capacity is explicitly unavailable rather than queried by pathname.
* A `.desktop` file runs only if `Worker.trustedLauncher` (`watcher.zig`)
  accepts it (installed or linked into the menus, root-owned, executable, or
  an exact copy of the installed entry); otherwise it is an `untrusted` plain
  file whose own Name/Icon are never shown. Allow Launching is `chmod u+x`.
* Launches go through `app_scope.place` like every other user app: the worker
  hands pids over with `Worker.takeStarted`.
* `trash_monitor.zig` observes the home Trash through Files' native presence
  check and `platform.watch`. Its thread owns its path and wake descriptors and
  may outlive Desktop destruction if a filesystem call stalls. Desktop stops
  polling before releasing it. Snapshot acceptance checks both theme and Trash
  state. An unreadable Trash retains its last known artwork.
* The Trash icon's Properties is Files' window, not a desktop popup:
  `files/trash_properties.zig`, held in `App.trash_card` (`edit ==
  .trash_properties`) and routed like the delete dialog (paint, `promptRect`,
  pointer, keys; `closeTrashCard` on every way out). Its count runs on its own
  thread (`files/trash_totals.zig`) and writes the worker's `wake_main`; `tick`
  polls it. Open reuses
  `openSelected`, so the Trash icon must stay selected under the window.

* Ordinary icon Properties uses the shared Files widget
  (`files/properties.zig` and `properties_card.zig`) through
  `app_properties.zig`. Metadata and permission requests run on the bounded
  `properties_executor.zig`; directory totals use `files/dirsize.zig`.
  `embedded.zig` owns the Wayland event source and retires the executor and
  size pool through reserved handoffs to the Server-owned `files/reaper.zig`.
  Remove the event source before retirement. Never join these helpers on the
  compositor thread. Completions are generation-tagged; stale replies are
  destroyed rather than applied to a later dialog. A worker blocked in a
  filesystem syscall can retain resources and delay final process shutdown,
  but must not block Desktop disable/re-enable.

## Sticky notes

* `notes.zig` keeps cards back to front. Only the front card owns an edit,
  menu or grab. A note grab uses the desktop pointer grab and leaves the file
  drag flags alone. The desktop host cancels text paste on blur or teardown.
* Saved bounds are logical pixels from the preferred output's origin. Live
  bounds are relative to the primary origin, including on secondary displays.
  Fitting when a monitor disappears never changes the saved bounds. A
  completed user move or resize does. The wallpaper views supply desktop
  picks outside the primary icon canvas.
* `embedded_notes.zig` presents one cleared buffer per card to the desktop
  scene. Mark card contents dirty for edits and scale changes. A move at the
  same scale needs only a scene position change. Schedule note work even
  when the icon canvas is clean.
* Notes load once. The desktop worker owns the versioned JSON file and
  replaces it atomically. File rescans never reload edits. Queue the last
  owned snapshot before stopping the worker, including on desktop disable.
  Keep test sessions on a private `XDG_DATA_HOME` (`tests/desktop_notes.py`).

## Application associations

The desktop worker reads desktop files and XDG MIME preferences through
`src/mime_handlers.zig`. The shared Open With picker passes an owned desktop
ID and paths to the worker. Revalidate that ID before launch. Reuse the Start
menu's Exec expansion and D-Bus activation payload. Report every spawned PID
through `Worker.adoptStarted` so the main loop can place and reap it. Files
still uses GIO references in its own picker snapshots.
