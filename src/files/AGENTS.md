# Files

Text, color and theme rules shared with Images and PDF are in the root
`AGENTS.md` ("Shared UI"). Every test that launches Files sets
`REDIWM_FILES_DEVICES=0` and scratch `XDG_STATE_HOME`/`XDG_DATA_HOME`
(`TESTING.md`, "Common knobs").

## Where `App` lives

`app.zig` holds the `App` fields, `init`/`deinit` and one `pub const name =
app_x.name;` alias per method, so `self.name()` works everywhere. The bodies
are free functions taking `self: *App` in `app_*.zig`, grouped by concern:
`app_hover`, `app_listing` (navigation, sync, sorting), `app_dialogs`,
`app_fileops`, `app_chooser`, `app_layout` (geometry), `app_folder_size`,
`app_places` (sidebar rows, pins, devices), `app_sidebar_paint`,
`app_git_sidebar`, `app_scroll`, `app_opening`, `app_pointer`,
`app_buttons` (presses and releases: dialog, menu, chrome, file view), `app_keyboard`, `app_menu`, `app_paint`, `app_items`, `app_trash`,
`app_service` and `app_requests` (the window's side of the I/O service:
deletion jobs, and requests whose replies finish an action later),
`app_transfers` (copies and moves), `app_archives` (extracting, opening a
member, exporting members; the window holds handed-over staging as a service
resource and gives it back through `StagingLease`). Shared enums and
records are in `app_model.zig`, drawing helpers in `app_draw.zig`, tests in
`app_tests.zig` (with `app_*_tests.zig` by area). A new method goes in its
group file plus an alias line in `App`; a file that calls a sibling's
non-method helper imports it directly.

The window is `Client.zig` (Wayland globals, seat, buffers), re-exported by
`main.zig`, with its handlers in `client_window`, `client_input`,
`client_dnd`, `client_clipboard` and `client_render.zig`. A chooser imports
the portal's `wayland:` parent handle (xdg-foreign v2) and marks itself its
modal dialog (xdg-dialog, portal `modal`) before the first commit
(`attachToParent`); the imported object must live as long as the window.

The process can hold several windows (`main.zig` `open_windows`, at most
`max_windows`) on one Wayland connection, so the compositor sees one client and
a folder tab can move between them. `client_lifecycle.zig` makes, steps, polls
and destroys a window: each has its own `Client`, `App` and listing worker and
shares the display, the process's I/O service and its reaper. A closing window
never joins a thread: its listing worker, folder-size pool and Trash count
are stopped and handed to `reaper.zig`, which joins them in order on
its own thread (the listing worker goes last; the Trash count writes its wake
fd). A new per-window helper thread gets a non-waiting `requestStop` and goes
through `reaper.retire` too. Anything that
touches a user path (stat, realpath, mkdir, rename, chmod, restore, delete) goes
to the service as a job or a request; the window never waits for it. The seat reports every surface of the
connection, so pointer, keyboard, text-input and drag events are filtered by
surface (keys by `focused`). `app_tabs.zig` `take` and `adopt` move a tab, with
its history, between windows; tear-off and drop requests reach the event loop as
`App.tear_tab` and the strip's `drop_on`; "New Window" is `App.new_window`.

## One process per display (S6)

`io_endpoint.zig` (wire format in `io_endpoint_wire.zig`) makes Files single
instance per Wayland display. `run` first `claim`s
`$XDG_RUNTIME_DIR/files-io-<hash of WAYLAND_DISPLAY>.sock` under its `.lock`
file: if a process answers, the launch is sent as an NDJSON `OpenWindow`
(folder, file to select, `--torrent`, `XDG_ACTIVATION_TOKEN`)
and this process exits; else it binds the socket and serves it on the endpoint
thread. A chooser never claims: it answers on its own stdout. The endpoint thread never touches the Service, a window or the
display; accepted launches go to the UI thread through a single-producer ring
and a wake fd (`takeOpen`, `openRequested` in `main.zig`). With no window
left, the process stays while the coordinator has work (`Service.isWorkIdle`,
cleared by every queued command and set by the coordinator each pass), so a
launch opens a window that shows the running jobs; when idle it stops serving
first, opens what was accepted before that, then ends.

The same socket serves the shell's Transfers panel (S6b):
* `Subscribe` makes the connection an external consumer of the job table
  (`io_endpoint_subscribers.zig`, `Service.registerExternal`, at most
  `max_external_consumers`). It gets a `snapshot` event (live jobs, each with
  its 1 Hz speed history), then `jobs` events with each changed record by
  cursor (`removed` marks a retirement). The endpoint polls
  `Service.externalWakeFd`, which every table write signals.
* A subscriber that stops reading stops its own cursor: nothing is fetched
  past 64 KiB unsent. A resync from the table becomes a fresh snapshot. More
  than 1 MiB unsent, or 30 s without taking any, disconnects it.
* `PauseJob`, `ResumeJob` and `CancelJob` (`job_id`) go through
  `Service.sendControl` into a small external control queue, taken before the
  windows' queues, routed with window id 0. They answer `JOB_NOT_FOUND` or
  `INVALID_STATE` (ended) at once; otherwise the record shows the outcome.
* Other RediWM components submit jobs here (contract:
  `docs/plans/files-io-api.md` §3). `Hello` lists the operations, conflict
  policies and limits. `SubmitJob` (copy, move, duplicate, trash, delete;
  at most 1024 sources, lines up to 256 KiB in a buffer that grows on
  demand) is checked in `io_endpoint_wire.zig` without touching the
  filesystem and answered with the job id, which the Service assigns at
  admission (`Service.takeJobId`, for windows' submits too). A connection
  takes one external consumer slot on its first `Subscribe` or `SubmitJob`;
  its id is the origin of the jobs it submits, never a window, so any
  window may answer their conflicts. `Subscribe` with `scope: own` follows
  only those jobs. Sandboxed peers may not submit (`platform.peer.sandboxed`,
  fail closed).
* RediFlow uses `SubmitMountedCopy` for a confirmed USB backup. This
  requires a mount ID, copy and rename-on-conflict. The planner and workers
  check the opened destination against that ID. Never fall back to a plain
  `SubmitJob` when the receiving Files service lacks this command.
* A submitted transfer may carry a conflict policy (`skip`, `rename`,
  `cancel`; windows always `ask`). The coordinator answers those conflicts
  itself (`io_coordinator_policy.zig`); a rename asks a worker for a free
  name with a `unique_name` request addressed to `policy_window_id`. Such a
  conflict is never shown to a window and never canceled for want of one.
* The final record of a transfer a connection submitted carries `results`
  (each source: done, skipped, failed or cancelled, and where it landed),
  built by the coordinator when the job ends (`io_coordinator_results.zig`)
  and kept by the Service (`io_job_results.Store`) until that connection
  sends the record, once.
* `rediwm-files --service` serves the endpoint with no window: it exits at
  once if a process already serves (sending nothing), stays 10 s for a
  first submitter, then while a connection that submitted is open or work
  remains (`Endpoint.holdsSubmitters`). Submitters close when their jobs end.
* An endpoint client's `ask` conflict is never canceled for want of a
  window: with none open, the process opens a window that shows only the
  conflict dialog (`App.conflict_host`, `app_conflict_host.zig`,
  `Service.conflictHostWanted`). It adopts the conflict like any window,
  closes once nothing waits, and closing it answers Cancel. Draining still
  cancels. It is raised with the newest `activation_token` a client
  submitted with (`Service.takeHostActivation`).
* The endpoint thread reaches only the Service: never the Manager, a window
  or the display.

## Client inspection (test transport)

`rediwm_client_inspection_v1` lets integration tests resolve Files' own
controls semantically (`get_client_tree` IPC query, automation-gated;
#338). `client_inspection.zig` answers on the Client's surface;
`app_snapshot.zig` builds the description from the same geometry painting
and hit-testing call (`crumbLayout`, `placeRect`, `itemAt`'s arithmetic,
`controlRect`, `menuRowRect`, `chooserRect`, the row overlay's
`buttonRect`): never add a second layout rule there, and building a
snapshot must change no state. Wire types and
bounds live once in `ui/client_inspection.zig` — payloads are chunked
because libwayland refuses messages over 4096 bytes. Menu row identity is
`app_menu.menuActionId`, kept beside `runMenu`'s dispatch: move the two
together when a kind gains or reorders rows. `tests/files_client_inspection.py`
qualifies the transport; `app_snapshot_tests.zig` keeps it honest against
the real hit functions across layouts.

## Listing storage

Worker snapshots and the window's row arrays and arenas use
`listing_memory.zig`. Allocations of at least 256 KiB use page mappings
that are released with the listing. When adding rows, use
`App.listingAllocator()` for the row array and the view's arena for row data.
Navigation clears both before the new scan starts. A refresh keeps the old
rows available until selection and focus have been transferred.

## Folder views

Grid or list, the sort and folders-first belong to the folder, not the window
or tab (`folder_views.zig`, `app_folder_views.zig`). Entering a folder
(`applyHistoryNav`) applies its remembered view; changing one of the three
calls `recordFolderView`, which keeps only what differs from the defaults
(grid/list and sort from `preferences.zig`, folders-first from the compositor
config's `files_folders_first`, set in Control Center). One store per process
is shared by every window; a window shows another's change in `sync`. The
store's own thread writes `$XDG_STATE_HOME/rediwm/files-folder-views`; the
UI never waits for it.

Automatic folder sizes use the global `files_auto_folder_sizes` setting
from Settings and the Files application menu. It defaults to on. Turning it
off withdraws each window's automatic viewport demand. Explicit size requests
and Properties keep their own demand. One process-wide notification listener
blocks on the watch descriptor and a control wake, then schedules rescans.
Idle scan workers wait on their condition variable; only actual retry
deadlines use timed waits. A coalesced update descriptor wakes the Files
process for idle changes and final results, with the existing bounded UI
progress cadence retained for active scans.

## Terminal drawer

`app_terminal.zig` owns the per-window controller; `terminal/` owns libvterm,
the PTY, shell integration and cells. `ime.zig` is the text-input-v3 client for
both the drawer and the app's single-line fields (search, location bar, dialog
fields, chooser name); `app_terminal.zig` only owns the drawer's preedit.
Support and limits are in `docs/files-terminal.md`;
`zig build test-files-terminal` runs isolated PTY and headless fixtures. The
pinned library is compiled only into Files, RediTerm and tests.

RediTerm (`src/rediterm/`, `rediwm-terminal`) is the same engine in its own
window: `paint.zig` (cells, cursor, palette, metrics, selection text) serves
both, and `engine.c`/`child.c` changes reach both. It starts the shell without
the Bash plugin (no following) or runs `-e` argv through `ft_start_rediterm`.
Its Bash and zsh load `data/shell-integration/` (installed under
`share/rediwm/shell-integration`, found from the executable's prefix): Bash
through `--rcfile` (the script reads `~/.bashrc` first), zsh through a
`ZDOTDIR` whose `.zshenv` restores the user's own before reading their files.
They send OSC 133 A/B/C/D and OSC 7; fish does both itself.
`REDITERM_SHELL_INTEGRATION=0` opts out. The scripts keep `$?` for the user's
hooks and re-wrap a `PS1` that themes rebuild each prompt
(`tests/terminal_shell_integration.py`).
Both set `KITTY_WINDOW_ID=0` for Kitty graphics detection and keep
`TERM=xterm-256color`. RediTerm shows the OSC 0/2 title (`ft_title`), which
Files ignores. `tests/terminal.py`.
The RediTerm titlebar's Color Scheme menu saves System, Light, or Dark in
`terminal-color-scheme` in the app state directory. System keeps the desktop
terminal tokens; the forced palettes apply to the grid, not the titlebar or
Files drawer. The shared choice repaints every window on the connection,
and a new process reads the saved choice before it starts its first PTY.
New RediTerm tabs use the active tab's OSC 7 local directory, falling back to
the foreground PTY process group's directory via `system_monitor/proc.zig`.
OSC 52 forwards raw fragments only to an explicitly installed receiver.
RediTerm's `--osc52-copy` decodes bounded UTF-8 writes from the focused active
tab and publishes the clipboard. The Files drawer installs no receiver.
RediTerm repaints only what changed (`App.frameDamage`): rows from
`ft_take_damage` (libvterm damage merged per row; the whole view while
scrolled back), the caret's old and new boxes (so a glide repaints two
cells) and selection changes. Anything else it draws differently must set
`App.damage`. Files still repaints on `ft_changed`. Partial repaints are
checked against a forced full repaint by screenshot, at 1, 1.6 and 2.
While a command runs, RediTerm's caret becomes a fill sweep
(`rediterm/busy.zig`: foreground job, echoing line mode, normal screen, and a
cursor at a line start or fresh output). It wakes at 15 fps only while
sweeping; call `busy.input` from any new path that sends input.
The lantern cursor (`terminal/lantern.zig`, driven by `rediterm/lantern.zig`,
Options menu, off by default, saved in `terminal-lantern-cursor`) tints the ink
near a moving cursor and adds a halo and embers in the cursor's color (the
accent if that is a gray). It steps on frame callbacks, adds its own old and
new bounds to `frameDamage`, and asks for no frames about a second after the
last move. Emoji keep their colors. A cursor that jumps again within 30 ms (a
program redrawing) does not light it.
RediTerm opts in to DEC mode 2026. The app kit retains the last surface
buffer while the active tab holds a batch. PTY parsing and replies continue.
The first unpresented batch starts a 200 ms deadline, even when later batches
arrive before the host presents.
BEL is recorded separately from screen damage. RediTerm consumes that
signal and asks the compositor to ring its themed system bell.
OSC 133 A marks the next glyph on the normal screen (`ScreenPen.prompt` in
`screen.patch`), so marks follow reflow and scrollback; C or D cancels a
start that drew nothing. Ctrl+Shift+Up/Down (`ft_scroll_to_prompt`) put
the previous or next mark on the top row and, past the last, return to the
live screen. Without a mark, or on the alternate screen, the keys go to the
program (`ft_prompt_jumps`). The fallbacks for sequences libvterm leaves to
us (color queries, OSC 7/8/9/52/133, APC, `CSI t`) are in
`engine_sequences.c`. A new engine C file goes in both `build/support.zig`
and `tests/files_terminal.py`, which compiles the engine itself.
RediTerm's tab keys (Alt+1–9, Ctrl+(Shift+)Tab, Ctrl+(Shift+)Page Up/Down)
belong to the tabs only with two or more; a single tab passes them to its
program, and Ctrl+Tab is reserved from the compositor's window switcher
(`client_tabs.reserveCycleShortcut`) only then.
RediTerm speaks the kitty keyboard protocol (`engine_keys.c`); Files does
not (`ft_keyboard_protocol_enable` is per session, and without it `CSI ? u`
goes unanswered, so programs keep the legacy keys). Each screen has its own
flag stack; `state.patch` hands `CSI < u` and `CSI = u` to the CSI fallback
and clears the stacks on RIS. The app kit's optional `App.keyEvent` hook
gives keycodes, releases and repeats; `rediterm/kitty_keys.zig` builds the
event from XKB (unshifted and Shift levels, the US layout's key for
alternate keys) and sends a release only for a press that reached that tab.
Expected bytes in `keys_tests.zig` are kitty 0.51's own encoder output
(`kitty +runpy` on `kitty.fast_data_types.encode_key_for_tty`). On purpose
unlike kitty: an Escape release under event types alone is `CSI 27;1:3u`,
not a bare ESC, and legacy Ctrl+digit presses keep libvterm's form.
Ctrl+Shift+O (`rediterm/hints.zig`) labels the links on screen
(`links.startingAt`), newest first; a label opens its link as Ctrl+click
does, with Shift copies it.

* The PTY, integration socket and pidfd have their own poll slots
  (`slot.terminal_*` in `client_lifecycle.zig`). Parsing/writes have a
  64 KiB budget per loop; POLLOUT is enabled only with queued work. Hidden
  sessions drain without terminal damage or blink timers.
* Following is a Bash Readline editing safepoint, never text sent through the
  PTY. Keep its inherited socket private/CLOEXEC, check kernel credentials,
  bound packets and coalesce requests/status under backpressure. A prompt,
  title, foreground PID or quiet output alone never authorizes a directory
  change. Unsupported and nested shells keep pending following suspended.
* Spawn the fresh helper with `posix_spawn`, so PTY setup and scope placement
  never run in a forked multithreaded Files child. Close asks only when
  `ft_active` finds a foreground job or another session member (an idle shell
  is just hung up); bound asynchronous cleanup and retain the session leader until
  session members have been signaled through pidfds and it can be reaped.
* Cell metrics use the exact shared mono advance at the UI text size. RediTerm
  adds a window zoom in points on that size (Ctrl+= / Ctrl+- / Ctrl+0, one
  point per step, held with key repeat, reset by Ctrl+0). New windows restore
  the saved delta from the RediWM state directory's `terminal-font` file. A theme
  text-size change keeps the delta. The Files drawer does not zoom. Ctrl+Shift+F searches
  RediTerm's scrollback from a bar over the grid (Enter the next match,
  Shift+Enter the previous); the Files drawer has no find bar, and the bar
  does not resize the grid. Paint non-ASCII/wide cells
  separately so fallback shaping cannot move later cells. Preserve the
  caller's Cairo damage clip; `paintCells` skips rows and runs outside it
  (`ClipRects`) and snaps cell fills and clips to device pixels
  (`pixelRect`), which keeps the clip a pixel region (a fractional one is a
  slow mask). The test encoder drain exists only with FT_TEST.
* Box drawing, block elements, shades, braille and Powerline separators
  (U+2500–259F, U+2800–28FF, U+E0B0–E0BF) are shapes from `glyphs.zig`, not
  font glyphs, in both terminals and under the block cursor. They work on
  the cell's snapped device edges; line thickness comes from the unrounded
  cell width, which every cell shares, so lines join without jogs at
  fractional scales (`glyphs_tests.zig`).
* Underlines: libvterm keeps single, double and curly styles. `pen.patch`
  adds dotted and dashed (SGR 4:4 and 4:5) and underline color (58/59),
  stored in `FT.underline` and saved by DECSC. Putglyph copies these into
  the patched `ScreenPen`, and `ft_cell` reports the style and optional
  color. Neovim sends undercurl and 58 only after DECRQSS `m` answers
  `4:3`. `paintUnderline` draws in device pixels and anchors each pattern
  to the grid so split runs and partial repaints keep the same phase.
* Kitty graphics (`graphics.c`) are the same store in Files and RediTerm.
  Direct `a=T`/`a=p` placements anchor to an absolute line and move the cursor
  unless `C=1`. Native placements use device pixels. Fitted placements use
  one transform across the cell rectangle to preserve aspect ratio.
  `U=1` virtual placements draw where the cell is `U+10EEEE`;
  omitted diacritics inherit from the cell to the left. Pixels stay while any
  placement, including one in the scrollback, still references them. The byte
  budget counts the in-progress payload and the decompression buffer together
  with the decoded pixels. For `o=z`, `graphics_inflate.zig` writes directly
  into a bounded buffer, checks the zlib header and verifies the Adler-32
  trailer before passing ownership to `graphics_decode.c`. The shared
  `model.zig` imports the export and `tests/files_terminal.py` links it into
  its standalone engine. File, shared-memory and animation transfers are
  refused. Cell size for `TIOCSWINSZ` comes from `ft_cell_pixels`.

## Text input

`ime.zig` is the text-input-v3 client for the terminal drawer and every
single-line field (`activeEditor`: search, location bar, dialog fields, chooser
name). It enables only while one is focused, advertises the text around the
selection and the caret rectangle, applies delete + commit to the active
`Editor`, and leaves preedit in `App.preedit`/`preedit_editor` for
`renderEditor` to draw in place of the selection. Only committed text replaces
the selection (`ui.composition.Batch`, shared with the editor): composing,
canceling and losing focus never edit the field. A press during a composition
hit-tests the text shown and asks for `ime_reset_requested`. Re-enable and drop preedit when the target field
changes; a `done` applies only when its serial and the advertised field
(cursor, anchor, text revision) still match. Terminal commits go to the PTY
through `ft_key`, never through paste. The `enable` belongs to the surface
from `enter`: `leave` sends `disable` + `commit` before clearing the local
state, or the compositor keeps the input enabled, sees no change when the
surface is entered again, and the input method is never re-activated — IME
composition silently stops after a window switch.

## File types and associations

* **Types come from `src/mime_db.zig`, not GIO.** It reads shared-mime-info
  (`globs2`, `aliases`, `subclasses`, `icons`, `generic-icons`, the per-type XML
  comments) from `$XDG_DATA_HOME` and `$XDG_DATA_DIRS`, by file name only.
  Files, Properties, the chooser filters, Recent and the Editor share it. It
  was checked against `g_content_type_*` over every glob of the installed
  database: literal names beat suffix globs, which beat wildcard patterns
  regardless of weight, and a `cs` glob repeated without the flag stays
  case sensitive. Re-run that comparison before changing the matching order.
  Listing association icons use the native MIME catalog, loaded lazily once
  per worker scan and freed before publishing its snapshot. The specific MIME
  icon precedes the selected application icon, then generic MIME fallbacks.
  Returned MIME database strings live for the process (a changed `globs2` is picked up at
  most every 5 s by swapping in a new copy; the old one is retired, not freed).
* **Application discovery and default resolution** use the shared native MIME
  catalog for both Desktop and Files. Open With owns desktop IDs and display
  data; Files and Desktop re-resolve the selected ID before native activation
  or process launch. Each host owns child tracking, environment and terminal
  preferences. An ambiguous activation timeout never spawns a second copy.
  The native default writer saves remembered defaults and aliases without
  clearing the independent file:// handler. External MIME consumers read the
  same freedesktop files. Use [key_file](../../docs/key-file.md) for parsing
  explicit user choices and rewriting AppImage launchers.
* **Bundled apps first.** Enter opens text (`editor/formats.opensByDefault`)
  in the bundled editor and plays audio in the bundled player unless the
  user's own `mimeapps.list` names another app for the type
  (`hasExplicitDefault`: the implicit system default alone is whatever was installed first,
  not a choice). PDFs use the bundled viewer unless the native default is another
  app (`hasAlternativeDefault`). A failed launch reports the native error
  (`associations.Why`) in the status bar and the log.

* **AppImages:** `appimage.zig` reads type-2 metadata through bounded,
  timed `unsquashfs` calls on the directory worker; never run AppRun or the
  AppImage to inspect it. Publish only the rewritten launcher and icon in
  XDG data, preserving existing MIME defaults. Validate the serialized Exec
  with the shared native desktop-entry parser before making the image
  executable. Native mime_handlers.registerIn writes only the user
  mimeapps.list, preserving explicit and implicit existing handlers and
  claiming only otherwise unhandled URL schemes. Registration keeps the image
  in place, uses its canonical absolute path and drops bundled TryExec,
  working-directory, desktop-action and D-Bus activation references.

## Trash

* **Moving in is `trash_put.zig`**, for every program here that trashes
  (Files, Images, the desktop, the dock, `rediwm-keys`): std and `platform`
  only. It renames and never copies. An item on another filesystem goes to that
  volume's own Trash, with the checks a volume from anywhere needs; system
  mounts and Btrfs subvolumes that are not mounted have none. It was compared
  with `gio trash` case by case: only names too long for `.trashinfo` differ
  (cut here, refused there). Call it from a worker thread.
* On Linux, Empty Trash uses the native home-Trash backend: it removes
  payloads and their matching metadata and preserves unrelated metadata.
  Other platforms delete entry by entry, followed by
  `trash.sweepOrphans`. These, Delete and permanent deletion from the Trash
  view are I/O service jobs (`io_deletion.zig` on its workers,
  `app_service.zig` in the window). Tests use scratch Trash directories.
* **Home trash only.** Per-volume trashes (`$topdir/.Trash-$uid`) are not
  listed, restored or emptied, though items from other drives go there.
  Per-volume `Path=` is relative to the volume and arrives
  from removable media, so support needs containment checks (reject `..`,
  check `.Trash` sticky bits).
* **Restore never overwrites.** The destination name comes from `Path=`, not
  from the name in `files/` (collisions are renamed there). A taken name
  (a dangling symlink counts) gets `generateUniqueName`, missing parents are
  recreated and removed again if the move fails, and the move is
  `renameat2(RENAME_NOREPLACE)` through `ops.moveItem`. The item moves first,
  its metadata goes after; delete does the same, so a crash leaves orphan
  metadata (`sweepOrphans`), never an unrestorable item.
* **`trashRelation()`** (`app_trash.zig`) is the one test for "in Trash": `root`
  lists the trashed entries, `inside` is a trashed folder (no metadata of its
  own: open, copy and properties only). The view is read-only: no new,
  rename, cut, paste or drop (`executeTransfer` refuses), and drags out offer
  copy only, because a move would leave the `.trashinfo` behind.
* **Restore is faded, not hidden,** when no selected entry has usable
  metadata (`trash_restorable`, worked out when the menu opens, not per paint;
  `context_menu.Row.disabled`). Delete inside the Trash uses the shared delete
  dialog with `in_trash`: permanent, no checkbox.
* **Trash Properties** (sidebar row, and the desktop's Trash icon) is
  `trash_properties.zig`, one window for both hosts: `properties_card.zig`
  (the identity row and fields shared with file Properties, so they cannot
  drift) minus permissions, with the icon looked up like the sidebar's (a pack's
  `user-trash`, else the `trash_can` glyph). Items are the top-level entries of
  `Trash/files`, the size every payload byte under them (`trash_totals.zig`:
  links never followed, metadata excluded); the count is a thread per open
  window that writes the host's wake fd, and `partial` reads "At least".
* Tests: `trash_tests.zig`, `app_trash_tests.zig`, `trash_totals_tests.zig`,
  `trash_properties_tests.zig`, `tests/files_trash.py`
  (keyboard driven, filesystem as ground truth).

## Git

On by default; `-Dgit-integration=false` builds Files without it
(`install_paths.git_integration`: `git.detect` returns `none`, and the toolbar
has no split button).
Git View is a Details mode, chosen from the View menu on the Details split
button's chevron (`header.chevronHit`, `MenuKind.details`): `repository()` is
the repository only in list view with `git_view` on; `foundRepository()` is it
in any view and drives the Git sidebar card and New Branch in the New menu.
The grid never shows Git. The card's rows (repository, then branches) share
one rect for painting, light and hits (`gitRowRect`, `gitRowAt`). `detect`
tells a folder outside any repository (`none`) from one inside a repository
Files will not query (`unavailable`); only a `none` folder found writable
and on a local disk (`GitResult.writable_local`) is offered "Initialize Git
repository".

Git is scanned apart from the listing (`worker_git.zig`): the listing worker
publishes a folder at once and hands its Git scan to a thread of the window's
own, one job slot, latest wins. A scan asks between Git processes whether it
is still wanted and has one time budget for all of them (`git.Limits`); one
that is canceled or runs out never reads as `none`. Results reach the window
as a `GitResult` (`Worker.takeGit`), merged by name in `rebuildView`: badges
from `Repository.status`, deleted files as rows unless the listing has the
name, the flat changed list. Entering a folder in a repository publishes a
provisional `loading` result with the listing (the root found by `.git`, no
branches or changes), so the Git layout holds until the scan answers; a
rescan of the same folder keeps the window's result until the next arrives.
The thread only asks for watches (`git_watch_request`); the listing worker
owns the watcher. Ordinary folders get their `none` with the listing and no
Git process runs.

Operations (`git_ops.zig`: init, create and switch branches, commit selected
files) are `io_requests` `.git` requests run on service workers; `app_git.zig`
sends them, finishes them from the reply and owns Git View's context menu
(commit first; no cut, copy, paste, rename or trash), the branch-switch
question (`git_switch`, when tracked files would come along) and the commit
dialog (`git_commit_dialog.zig` model and geometry, its message an `Editor`
with `multiline` laid out by `ui.text_area`). Committing builds the commit
in a temporary index from HEAD plus the selected paths' working-tree state,
uses `commit-tree --no-gpg-sign` and a compare-and-swap `update-ref`, then
resets only those paths in the real index: other staged work stays staged.
No hooks run. One operation at a time per repository (`git_ops.Claim`); the
root must be the top level; a commit names the branch its dialog showed and
is refused if HEAD has gone elsewhere, or while another Git holds
`index.lock`. Selected paths go through `--pathspec-from-file`, never argv,
and may not lead through a symlinked folder, a submodule or a nested
repository. A commit sweeps `rediwm-files-commit-*` folders over an hour
old. Common Git failures (a lock, permissions, another owner) are reworded
(`Output.failure`). "View changes" (`app_git.viewChanges`, one selected file) asks
`git_ops.oldVersion` for the committed
text (`cat-file blob`, no filters; binary and over 8 MiB refused), which
writes it to a private `rediwm-files-compare-*` file under
`$XDG_RUNTIME_DIR`, and opens the editor with `--compare` on it. The editor
removes the file once read; the commit sweep removes any left over an hour.
Tests: `git_ops_tests.zig` (real repositories),
`app_git_tests.zig` (through the window, requests inline).

`git.zig` never runs a repository's own programs: a folder's `.git` arrives
with archives and USB sticks. Every command uses `safe_options` and `cleanEnv`
(no fsmonitor, hooks, pager, transports or lazy fetches); `trustedRepository`
refuses repositories whose own (local, worktree or included) configuration
names filter or Git LFS commands, and `status` ignores submodules (their
configuration is not checked).

## Thumbnails

* **Originals decode in the isolated worker** (`images/decode.zig`,
  `loadWith` with a box; the viewer's `loader.zig` shares it), one process per
  image: opening a folder must not feed foreign files to a C library inside
  Files. The worker reads JPEG and PNG through `thumb_codec.c`, which decodes
  JPEG at 1/2–1/8 inside libjpeg's DCT and streams PNG rows into an
  area-averaging downscaler, so no full raster exists. Files itself calls that
  codec only for the shared cache, the video helper's output, and originals on
  FreeBSD, which has no worker. Re-measure before changing this.
* **One thumbnail service per process** (`thumbs.zig`): two nice'd workers
  and a single eventfd. The UI gathers current viewport requests from all
  windows, queues visible rows before nearby prefetch, and reserves at most
  12 MiB for retained pixels. It releases rasters when no viewport wants
  them. Keys use path, mtime and size from the listing. Late results for
  old viewports are discarded and stale file states wait for a rescan.
  Workers never touch Cairo or Wayland, and idle needs no timers.
* **App side:** `stepThumbs` updates demand when the visible rows, listing
  or raster size change. The main loop drains results once and
  `damageThumbs` damages the changed icons in each window via
  `itemIconRect`. Images use a 64 px raster at 1× and 128 px at higher
  scales. The same file can share one raster across both scales while
  it is visible in both windows.
* **Shared freedesktop cache** (`$XDG_CACHE_HOME/thumbnails/normal|large`):
  the name is the MD5 of the GLib-escaped `file://` URI, validated by
  `Thumb::MTime` (and `Thumb::Size` when present) against the *target's* stat.
  Entries are written after the UI has its pixels, via tmp file + rename, mode
  0600, only when the original is bigger than 128 px. Tests set a scratch
  `XDG_CACHE_HOME`. `REDIWM_FILES_THUMBNAILS=0` turns thumbnails off.

## Devices

* **Transport vs policy.** The worker in `src/storage/volume_bus.zig` runs
  `src/dbus` on its own Wayland event loop. It tracks UDisks2 objects by
  provider and incarnation. Only manual calls allow interactive authorization.
  What to list,
  the label and the stick/drive icon are `src/storage/volumes.zig`'s `shown`/`kindOf`.
  `HintIgnore` hides EFI partitions; `HintSystem` volumes mounted outside
  `/run/media`, `/media` and `/mnt` (`/`, `/home`, `/boot`) are hidden by the
  mount rule, because UDisks2 does not ignore them. Loop devices are
  `HintSystem` too, so only that rule decides them.
* **Lifetime.** The thread is never joined: `vol_stop` posts a quit and the
  thread frees its own state, so shutdown cannot block on a bus that does not
  answer. Don't use the monitor or its wake fd after `stop`. Publishing is
  coalesced (one 40 ms one-shot per burst of signals) and happens only on a
  real change.
* **Ejecting is unmounting.** A device stays listed, dimmed, while attached;
  power-off would make SSDs vanish. Eject first leaves the volume if the view
  is inside it, and is refused while a file operation runs. One mount/eject at
  a time (`device_op`); a mount opens the volume only if `navigation_count` is
  unchanged.
* **Trying it for real** without touching disks:
  `truncate -s 64M x.img && mkfs.ext4 -L X x.img && udisksctl loop-setup -f x.img`
  (polkit allows it for an active session), then `udisksctl loop-delete -b`.
  Never click an unmounted internal partition in a real session: mounting it
  raises an admin prompt.

## Sidebar rows

Rows are indexed in drawn order, which the hover glide relies on: built-ins
`0..pin_base` (`places`; Recent hides when unavailable, and those from
`places_start` on can be unpinned through `unpinned_places`), then pins, then
devices from `deviceBase()`. Go through `rowKind`; never use `places.len` as a
row index. Hover keys: 300+i built-in, 800+j pin, 600+k device, 700+k eject.
`pinRowY` positions pins and the drop line; `placeY` for devices,
`deviceBlock()` and `gitCard` follow the pin and device counts: change them
together.

## Pins

* **Pins are PLACES rows the user drops in.** `pins.zig` owns the list
  (`$XDG_STATE_HOME/rediwm/files-places`, one absolute path per line). The
  file is the truth: `pinDropped`/`removePin` re-read it before changing (a
  second window must not overwrite the first's pins) and the keyboard `enter`
  event calls `refreshPins`.
* **Pins are not built-ins:** a visible built-in place's path is refused
  ("Already in Places"), a hidden built-in can be dropped back as a pin, a
  missing target stays listed dimmed, and a file pin opens like a double click
  (a chooser browses its folder).

## Send to Device

`app_menu_file.zig` supplies the file actions and dispatch, and
`app_menu_geometry.zig` sizes and describes menu rows. `app_opening.canShare`
accepts materialized local regular files. Keep its check on dispatch too.
`terminal/external.spawn` launches RediDrop with separate path arguments
after `--`. RediDrop validates the open descriptors and handles the transfer.
It uses the same scoped helper to open its inbox in Files.

## Drops

`main.zig` `dragOver`/`dragDropped` accept `text/uri-list`: PLACES pins with
*copy* only; the content area transfers to the hovered folder or, on empty
space, the displayed directory. The live terminal body accepts *copy* only
and inserts shell-quoted absolute paths without Enter. Snapshot its editor
revision so a delayed receive cannot type after focus/session changes;
control bytes are refused because terminal paste would alter them.

* Files sources advertise `application/x-rediwm-file-transfer`: the receiving
  job owns moves and the source never deletes on `dnd_finished`. Files offers
  both copy and move; the compositor chooses from the current Ctrl state at
  drag start and on modifier changes. Pins, terminal drops and sources without
  the Files transfer marker use copy only.
* After `drop` the offer leaves `drag_offer` (a `leave` would destroy it) and
  is read through a nonblocking pipe (`drop_receiving`, `slot.drop_receive`).
  Snapshot the destination before reading.
* Drops use the normal conflict/progress jobs without touching cut-clipboard
  state; reject a folder dropped into itself or a descendant, including
  through symlinks. Pins take their gap from `pin_drop`.
* Ctrl-click deselection waits for release so Ctrl-drag keeps the selection.
* The sidebar's Trash row (`trashDropAt`, `trash_drop` outline) takes
  *move* only, like the dock's Trash: `trashDropped` starts a `trash` job
  with no dialog and skips what is in the Trash already. Copy-only sources
  (Files' Trash view, most browsers) are refused. `tests/files_drag.py --trash`.

## BitTorrent transfers

`app_torrents.zig` owns the helper connection and adding a torrent or magnet
(`enabled` turns torrents on or off as a whole); downloads show in the shell's
Transfers panel, not in Files;
`app_torrent_rows.zig` owns folder-row matching, controls and hover details; `torrents.zig` is a bounded,
nonblocking SOCK_SEQPACKET subscriber (`slot.torrents`). `torrent/helper.zig`
owns the engine and persistent resume data, and has no tray icon of its own.
`bridge.cpp` is the only file that includes libtorrent: no policy and no file
handling of ours goes there.
The helper survives Files closing; no torrent state belongs to a window.
See `docs/files-torrents.md` for dependencies, storage and lifecycle.

* **Downloads are jobs.** `io_torrent_bridge.zig` is the process's own
  connection to the helper, on the UI thread (`main.zig`, the poll slot after
  the endpoint's), mirroring each torrent into the job table as a `download`
  with ids from `torrent_job_base`. Fetching the list is `planning`, file
  selection is `queued` with `choose_files`, and publication is `finalizing`.
  A finished download that shares is `seeding`. A stopped one completes
  and retires. Windows' job models skip
  downloads (they list torrents from their own connection); the endpoint's
  subscribers, the shell's panel, see them. Pause, resume and cancel
  (`remove`, keeping payload) of a download go to `Service.torrent_controls`
  instead of the coordinator. It never starts the helper: it connects at
  start and once a window has. With no window, the process stays headless
  while the helper downloads, publishes, seeds or waits for a retry
  (`Bridge.active`). Failed downloads carry `download_error` and `retryable`
  to the shell. Resume keeps their job id. The helper's `can_resume` rules
  exclude deletion and pending transfers with no file selection.

* **A torrent is a folder.** `app_torrent_browse.zig` shows a torrent's
  files as rows: the location is the `.torrent` path (a magnet's: its
  destination folder plus the transfer id) with the folder inside after it,
  and `History.torrent` marks that prefix the way `archive_len` marks an
  archive's, so archive guards (no file operations, drags, folder sizes)
  hold. Nothing is scanned: `inspect` lists a torrent file without adding
  it, `files` a download's files with `wanted` and `done`, both replies to
  the asking connection only (`torrents.Client.reply`). The tree logic is
  `torrent_tree.zig`. A tick sends `select` (or `add` with `files`, the first
  time); replies to `files` requests sent before a tick carry the old ticks
  and are skipped for them (`Browse.stale`). Progress updates rows in place;
  only a changed file list rebuilds them.
* The socket is `files-transfers.sock`, deliberately outside `rediwm-*.sock`
  compositor discovery. Both ends check peer credentials; runtime/state are
  private. Use the system C++ compiler to match libtorrent's distro ABI.
* Folder accessories match full source/storage/published paths, never basenames.
  Destination entries for unpublished payload have `transfer_stub` and `missing`:
  activate transfer details, exclude them from filesystem operations and chooser
  results. Rebuild their rows only for structural changes; progress/rate updates
  repaint without resetting selection or scrolling. ETA uses remaining selected
  bytes and payload rate; no estimate while paused or stalled.
* File priorities apply asynchronously: keep payload paused/upload-only until
  `file_prio_alert` confirms the requested priorities, then save and resume.
  On a disk error the requested priorities survive as `retry_files` in the
  transfer's `.ini` until they can be applied successfully.
  Treat duplicate v1/v2 aliases as errors in libtorrent too, not just by UI ID.
* Payload starts in a private staging directory. Metadata alone never starts
  payload downloading. Pause before publication, rename the whole directory
  with RENAME_NOREPLACE, then update the engine's storage path. Never use
  libtorrent's racy `fail_if_exist` move mode or delete payload on removal.
* Idle releases the engine after pending resume writes drain. UI subscribers
  can remain attached without torrent worker timers. Last subscriber leaving
  exits a stopped helper; active downloads/seeding keep it alive.
* `zig build test-files-torrents` (the helper, then `tests/files_torrent_browse.py`
  driving Files in a headless session) uses a private bus, temporary state and a
  noninstalled loopback network shim. Never fetch public torrents in tests.

## Audio toolbar

`app_audio_bar.zig` lays out the player section at the sidebar's bottom
edge: expanded (a header row with the playlist toggle and expand chevron,
the title, the seek slider, the time, then Previous/Play/Next/Repeat/Stop
on one row), or collapsed to a 26 px header band beside the status bar
that keeps playlist, play/pause and the chevron around the title.
Playback never moves the file viewport (`contentTop` is unchanged; the
layout consolidation's Batch B). It appears for playing and paused
tracks, independently of the current folder; stopped/ended playback and
file choosers have no section, and while the sidebar itself is hidden the
status bar carries the playlist access (`statusMediaRect`). Controls are
shared circular buttons (Previous, Play/Pause, Next, Repeat, Stop,
Playlist), the Settings slider through `ui.paint.paintSlider` (never the
shaded variant directly) and MPRIS through `player_link`.
Previous/Next are the player's MPRIS `Previous`/`Next`, enabled from its
`CanGoPrevious`/`CanGoNext`: Files never decides navigation itself, so it
agrees with the volume popup, media keys and `playerctl`. Repeat cycles the
player's `LoopStatus` (off, all, one) and is lit while on. Playing progress
and slider feedback schedule repaint deadlines. Hover keys 920–926 damage
the section. `tests/files_audio.py` covers section seeking, Previous/Next,
Repeat, folder navigation, wide and narrow layouts, the hidden-sidebar
status-bar access, pause/resume and Stop — every interaction resolved
semantically (#338).

`app_audio_playlist.zig` owns the playlist popover (click, keyboard and
scrolling). Its rows are the player's queue, read by the link thread from the
MPRIS TrackList (`Tracks`, then `GetTracksMetadata`, again on
`TrackListReplaced`); the player keeps it in step with the playing track's
folder. Immutable reference-counted lists cross the link mutex and are
released by `stopAudio`; UI code never scans folders. A row plays through
TrackList `GoTo`; audio opened from the listing goes through `OpenUri`, which
moves the queue to that file's folder.
