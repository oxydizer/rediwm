# Files layout consolidation

Status: complete. Batches A–G implemented, qualified and recorded at the
pushed checkpoint; pre-existing defects tracked as #287 and #290.

## Objective and scope

Keep RediWM Files and its native Zig architecture. Move the existing audio player to a collapsible section at the bottom of the left sidebar. Let the playlist replace the normal sidebar content. Remove the dedicated action toolbar and redistribute its actions. The external prototype is a layout reference only, not an implementation or branding reference.

Preserve existing tabs, themes, icons, fonts, resizable sidebar, file views, properties, terminal, thumbnails, search, Git integration, transfers, torrents, filesystem services, authorization and keyboard shortcuts. Do not introduce a new inspector, preview engine, mock filesystem, media engine, shell, branding or toolkit. Do not remove existing view modes.

## Existing implementation and migration boundaries

- header.zig: navigation and action geometry; narrow layout currently adds a second action row below 600 px. Preserve action semantics and split Search and Details menus (the latter conditional on Git integration).
- app_layout.zig: contentTop currently includes app_audio_bar.extraHeight; remove playback-dependent viewport geometry. Audit sidebar breakpoints, footer, scroll clamping, grid and list geometry.
- app_audio_bar.zig: existing player state, previous/play/next/stop/repeat/seek/playlist controls, title, elapsed and total time, slider animation and drag. Replace horizontal arrangement, not playback logic.
- app_audio.zig and player_link.zig: retain existing playback connection, state, commands and ownership.
- app_audio_playlist.zig: retain queue data, track activation, current track, selection and scrollbar. Current popup caps rows at eight and captures input globally; replace popup geometry and modal routing.
- app_sidebar_paint.zig, app_places.zig, app_model.zig, app_git_sidebar.zig: retain Places, bookmarks and lock, devices, Git card and section expansion state.
- app_buttons.zig, app_pointer.zig, app_keyboard.zig, app_scroll.zig, app_hover.zig, app_paint.zig, app_draw.zig: audit all input, paint, damage, focus and animation consumers.
- app_menu.zig, app_search.zig, app_folder_views.zig, preferences.zig: reuse existing commands, search and view preferences.

## Target layout

Keep the native tab strip and window controls unchanged. No branding tag before tabs. Use one navigation row: Back, Forward, Up, the location field with the Search control and its scope chevron embedded inside the field's border, then New, Sort, the connected Grid/Details toggle group, with the contextual Empty Trash control and the overflow chevron at the right edge. Keep Git View accessible through the existing Details split chevron where enabled. Retain Empty Trash in the appropriate Trash context. Remove the visible Refresh button but retain its command. Cut, Copy, Paste and Trash remain accessible through existing context menus and shortcuts. Audit menu coverage and enablement before removing buttons; add missing access through existing command dispatch if necessary. Keep existing search semantics and filters — the retired Filter button's rows live in the Sort menu — and do not import invented prototype options. Preserve all view modes. Use compact icons and overflow for narrow widths rather than restoring an action toolbar (provisional placement; verify minimum width and owner preference).

The sidebar has a scrollable upper content region and a bottom-anchored player section. Normal mode shows existing Places, Drives, bookmarks and Git content. Playlist mode replaces that upper region with the existing queue, wearing the sidebar's own card: the uppercase heading, a Close button in the Places lock slot, and Places-style rows; the queue's source folder rides the status bar (a note icon and the basename after the statistics, the full path in a hover tooltip). It does not overlay files or change the file viewport. Preserve normal sidebar scroll and expansion state across mode changes. Player expansion changes only sidebar available height. Use existing theme, widgets, hover and animation conventions.

Expanded player: header and playlist toggle, title, seek slider, elapsed/total time, previous/play-pause/next/repeat/stop. Collapsed player: header, proposed play/pause and playlist toggle; playback continues. Both player states keep the playlist toggle at the left end and the expand chevron at the right, and both wear the sidebar's existing card styling. The collapsed section matches the status bar's height. Do not add a volume control or other playback features as part of this work. Fit controls to actual sidebar width, including minimum width, without overlap. Existing chooser restrictions remain. Preserve existing playback visibility policy unless owner approves a change. When the sidebar is hidden, expose playback access in the existing bottom status bar as specified below.

## Hidden-sidebar playback access

When the sidebar is hidden and a playback session exists (including paused playback), use the existing bottom status bar:

`[Playlist icon] · Artist - Song · [existing filesystem status]                         [Terminal icon]`

The playlist icon opens the sidebar directly in playlist mode and expands the player. Use the existing playback state for artist and song; omit unavailable artist metadata and its separator. Truncate long media labels with an ellipsis, giving priority to existing filesystem status, selection statistics and transfer information. Keep the terminal control anchored at the right. Do not increase status bar height. When the sidebar is visible or no playback session exists, omit the media segment and its separators. Showing or hiding the sidebar must not interrupt playback. Reuse native icons, hover effects, hit testing and damage handling. Audit metadata availability and existing footer geometry before implementation.

## Input and state contract

Use a shared geometry source for paint, hit tests, clipping, hover, damage and scroll. Playlist opening and closing must not navigate, change file selection or scroll, or resize file viewport. Keep queue selection separate from file selection. Outside clicks must not dismiss playlist. Route wheel by region and keyboard by explicit focus; do not consume file shortcuts globally. Modal dialogs and menus retain priority. Only active drag ownership may capture events outside its region; terminate captures safely on release, cancellation, hide, resize or mode change. Prevent hidden Places, device, bookmark and Git targets from receiving hover, clicks, context menus or DnD. Preserve file viewport DnD and selection behavior. Clamp scroll and queue selection after resize or replacement; handle empty queue and zero available height safely. Preserve normal sidebar state when returning from playlist. Use bounded damage and existing animation deadlines; no new polling loop.

## Batches

A — Dependency audit and geometry foundation. Pin baseline commit, read applicable AGENTS.md, enumerate every header, sidebar, playlist and audio geometry/input consumer. Record current behavior and test coverage. Establish shared region geometry and remove playback-dependent content height when replacement layout is ready. Audit the approved hidden-sidebar status bar design and resolve narrow layout decisions with owner. Avoid intermediate broken layouts.

B — Sidebar player. Reuse player link and existing control dispatch. Implement expanded/collapsed geometry, clipping, seek capture, time updates and damage. Preserve all seven interactive controls. Implement hidden-sidebar status bar access and metadata presentation. Verify playback start/stop and collapse do not change file viewport geometry.

C — Persistent playlist. Replace modal popup with upper sidebar region, remove eight-row cap, preserve queue and current-track behavior. Implement focus and pointer routing, independent scroll, mode restoration and hidden-target exclusion. Verify file interaction while queue is open.

D — Navigation consolidation. Remove action row, integrate location/search, retain search and Details chevrons, compact New/Sort/Filter, Trash context action and narrow overflow. Verify every removed control has an equivalent accessible command with unchanged enablement. Preserve native tabs and existing views.

E — Qualification. Add focused geometry, input routing, focus, scroll, capture, queue replacement and sidebar restoration regressions. Exercise minimum and wide windows, sidebar resizing/hiding, empty and long playlists, playback start/stop, repeat, seek, menu/dialog precedence, chooser mode, search scope, Git-enabled and Git-disabled layouts, file selection, DnD, clipboard and Trash. Run Debug build and existing Files tests; inspect relevant integration tests and run them with the headless GLES2 renderer where supported. Perform visual qualification with the native theme. Record exact tested HEAD, commands, results and limitations. Do not claim qualification before evidence.

## Batch A audit (baseline `fe204ce0`, recorded 2026-12-13)

Read-only audit of every geometry, input, damage, focus, metadata, coverage
and test consumer. No code changed. Baseline evidence: `zig build` (Debug)
OK; `zig build test-files` — 1025 passed, 6 skipped, 0 failed.

### Geometry inventory and hazards

Window partition today: nav row 42 px (Back/Forward/Up, integrated
location/search field with a split Search button, Refresh far right), action
row 40 px (New 92, Cut/Copy/Paste/Trash, right-aligned Grid/Details-split/
Sort 104/Filter 78), second action row under 600 px (122 px total header);
list column header 30 px; file viewport; sidebar 160..w/2 (default 208,
hidden under 500 px window width); footer 26 px, sidebar reaching the bottom
edge beside it (`sidebarFooter` 0 unless chooser). Window minimums 360 ×
(214 + footer), chooser 600; `App.resize` clamps 360 × 240. Breakpoints to
respect: 600 (header), 520 (audio stacked), 374 (audio inline), 700/500/160
(sidebar), 800 (chooser footer), 632/592 + audio extra (sidebar row pitch),
96 (terminal), 80 (compact list).

- `extraHeight` is read by exactly two functions plus one transitive:
  `contentTop` (app_layout.zig:127), `placeTargetStep` (:195, flips sidebar
  row pitch with playback on short windows) and `terminalToggle`'s seed
  height through `contentTop` (app_terminal.zig:166). Playback state changes
  call full `invalidate()` (app_audio.zig:59), so starting/stopping playback
  resizes the file viewport today — all three must be decoupled in Batch B.
- The audio bar's inline width derives from `header.rect(w, .grid).x`
  (app_audio_bar.zig:41) and its row from `header.nav_height/action_height`;
  the playlist anchors on `bar.rect()` and computes its row budget from the
  window height with an 8-row cap. All of this is replaced, not moved.
- Duplicated geometry to consolidate before adding regions:
  `renderStatusBar` hardcodes 26 (app_paint.zig:540,546) against
  `footerHeight()`; `terminalControl(0)` hardcodes `h-25`, 28×24
  (app_terminal.zig:65); the sidebar viewport rect is written inline 4×
  (app_places.zig:294, app_trash.zig:79, app_hover.zig:646,
  app_sidebar_paint.zig:388); the sidebar scroll maximum 4× (app_layout.zig:231,
  app_scroll.zig:77/148, app_menu.zig:714); the 30-px column header strip 5×.
  A media segment must not add a third copy of the footer geometry.
- Reusable contracts: the sidebar already has a card model
  (`SidebarLayout`, header 32, gap 8) whose bottom-anchored placement the
  player section can reuse; hover keys 920–926 already damage the audio bar
  via `hoverBounds`, and can survive the move by re-pointing bounds only.

### Input routing

The playlist is a four-way global grab: buttons (app_buttons.zig:37), motion
(app_pointer.zig:249), keys (app_keyboard.zig:105) and wheel
(app_scroll.zig:81) each check `active()` first and return true
unconditionally; a press outside `box()` closes it. `handleScroll`
(finger/pixel path) lacks the branch, so touchpads already fall through —
the redesign must route both paths by region. Dialogs and menus win only
because `active()` requires both null; that ordering stays.

- Focus today is the `App.focus` enum (terminal, file_view, location_bar,
  search, filename, chooser states) plus implicit gating. Playlist keyboard
  ownership becomes a new `Focus` value; `activeEditor()` then returns null
  (IME stays off) and `keyRepeats` needs a terminal-like branch.
- Hover identity is `hoverKey`: 200+action toolbar, 300+i/800+j/600+k/700+k
  sidebar rows, 940+i section headers, 920–926 audio bar, 900+i terminal,
  1000+i items. The playlist is not in `hoverKey` (its highlight lives in
  `playlist_selected`, glided by the shared `stepMenu` menu/playlist
  highlight). Hidden sidebar targets are excluded by gating
  `updateSidebarSurface`, `placeAt`, `gitRowAt`, sidebar header hits, the
  sidebar wheel branch and the sidebar secondary-click path on playlist
  mode — state (`pins`, `sidebar_expanded`, `git_result`) is preserved
  because those systems are suppressed, not cleared.
- Drag-and-drop bypasses the App input chain (client_dnd.zig): `dragOver`
  priority trash > pin > terminal > folder, and no DnD path checks
  `playlist_open`. Batch C must region-gate `trashDropAt`, `pinSlotAt` and
  `dropDirectoryAt` so hidden sidebar rows cannot accept drops; an active
  file drag keeps capture outside its region until release or cancellation,
  and captures terminate on hide, resize and mode change.
- The footer has exactly one hit target (terminal icon, hover key 900 with
  whole-window damage bounds). The media segment adds the first
  footer-local hover/damage path; its bounds must be footer-local.

### Playback metadata

`player_link` reads only `mpris:trackid`, `xesam:url` (→ file path) and
`mpris:length`; the bundled player publishes `xesam:title` as the filename
without extension (player/queue.c:42-45) and no artist anywhere. Resolved:
the hidden-sidebar media segment shows `basename(audio_state.file())` only;
the artist and its separator are omitted permanently, not conditionally. No
new metadata subsystem, no player or link changes.

### Toolbar action coverage

Safe to remove as buttons (verified equivalents, unchanged enablement):
Cut/Copy/Paste (Ctrl+X/C/V plus file, background and paste-into menus),
Trash (Delete, Shift+Delete, file menu; Trash view keeps Delete
Permanently), Refresh (F5 plus every background-menu variant), Back/
Forward/Up (Alt+arrows and side buttons, enablement from history). All are
already hidden or no-op in choosers except navigation and Refresh.

Toolbar-only accesses that must keep compact controls in the navigation row
(no menu entry, no shortcut exists): Grid/Details toggle; the Details
chevron menu (File View, Git View, Initialize repository — unreachable with
`git-integration=false` by design and the replacement must preserve that);
Sort menu (Reset Folder View is menu-only; the grid has no column headers);
Filter menu (Folders only, changed files, full paths are menu-only); the
search-scope chevron; the New menu (New Torrent… and New Branch… exist only
there, never in choosers). Empty Trash stays reachable through the sidebar
Trash row and the Trash background menu, plus the context-sensitive
navigation-row button. `runHeader` remains the dispatcher and its
enablement re-checks are reused verbatim.

### Baseline test coverage and pins

`tests/files_audio.py` (via `zig build test-files-audio`, real player code
on a null audio device over a private session bus) is the only audio/playlist
coverage; every hardcoded bar/playlist coordinate in it is rewritten with
the move. Geometry pins that move with the batches: `contentTop() == 82/122`
(app_tests.zig), the `placeAt`/`GIT_HEADER`/`header.rect(960, .grid/.list)`
pin block (app_sidebar_tests.zig:746-789, kept in lockstep with
`files_controls.py`'s `GRID_X/LIST_X` and `y=62` clicks),
`check_toolbar_relief` in `files_chrome.py` (retire or re-point at the
navigation row), `files_fixes.py:212`, `files_terminal.py:597`,
`files_torrent_browse.py:169`. `app_hover_tests.zig` enumerates
`header.Action` and adapts as the action set shrinks; `app_trash_tests` and
`app_archives_tests` exercise `toolbarButtonEnabled` logic and survive if
the API stays. No Zig unit tests exist for the audio bar or playlist — the
sidebar player and playlist region get net-new `*_tests.zig`. Chooser-mode
audio is fully off (`startAudio` refuses, `visible()` false), so the media
segment is automatically absent in choosers.

### Resolved and provisional decisions

Resolved by this audit: metadata (basename only, above); keyboard routing
(explicit `Focus` value replacing the global grab); finger-scroll routing
(both wheel paths region-checked); DnD gating (client-side target checks in
Batch C); footer geometry (one shared source, no third copy).

Owner-approved 2026-12-13 (formerly provisional):

- Collapsed player: keep play/pause in the collapsed header, beside the
  title, expand chevron and playlist toggle. Playback continues while
  collapsed.
- Narrow arrangement: at the 360 px minimum the single row keeps Back/
  Forward/Up, a ≥170 px field with the search chevron, the view toggle and
  one overflow chevron; labelled Sort/Filter/New fold into the overflow
  menu below roughly 520 px. Confirm the exact threshold visually in
  Batch D qualification.
- Git card in playlist mode: suppressed exactly like Places and Drives
  (input excluded, state preserved), no special case.
- Persistence: player expansion is persisted as a `preferences.zig` v7
  byte with backward-compatible migration (older layouts load with the
  expanded default); playlist mode stays ephemeral per window.

Standing requirements from the owner: migrate preferences to v7 without
breaking older files; retain the basename fallback without introducing a
metadata subsystem; preserve playback ownership and command semantics
(`player_link` untouched); keep DnD region gating inside Batch C; keep
commits focused with restartable checkpoints; do not merge master.

### Implementation sequence

**Batch E qualification (2026-12-14, complete at the pushed checkpoint).**
Commands and results on the final Debug build:

- `zig build` (Debug) and `zig build -Doptimize=ReleaseSafe --prefix
  zig-out/release-safe`: both green.
- `zig build test-files`: 1040 passed, 6 skipped, 0 failed (Git build).
- `zig build -Dgit-integration=false test-files`: 1033 passed, 13
  skipped, 0 failed (the Git suites skip without integration; the header
  bands adapt to the 28 px Details button and its pins do too).
- `zig build test-files-audio`: green end to end — player section seeks
  and drag-seek, Previous/Next enablement from the player, repeat modes,
  wide and narrow windows, collapse and expand while playing, the queue
  region (activation, keyboard navigation on another folder, Escape
  dismissal, wheel-region scrolling), the hidden-sidebar reveal with
  playback uninterrupted, and Stop.
- `zig build test-files-terminal`: green end to end — the terminal suite's
  drawer-seed mirror and drop coordinates updated with the row, and the
  preferences byte pin moved to v7.
- `python3 tests/files_layout_visual.py` (new): visual qualification
  passed for the three required views with self-calibrating pixel probes —
  the 360 px navigation row (wide field, plain Search toggle, overflow
  chevron, nothing folded left behind), the 160 px sidebar player
  (expanded controls, collapsed header with its divider at the bottom
  edge, playback continuing both ways) and the hidden-sidebar status bar
  (media icon and label at the left, terminal icon at the right, one click
  revealing the pane and the queue). Screenshots are reproduced by the
  script with `--shots`.
- `python3 tests/files_chrome.py`, `files_drag.py` (default and
  `--trash`), `files_recent_history.py`, `files_ime.py`,
  `files_thumbnails.py`, `files_associations.py`: all pass; the drag,
  association-icon and padlock coordinates moved with the row, and the
  trash-row drop (Batch C's gated `placeAt`) works at the new geometry.

Known and distinguished:
- oxydizer/rediwm#287 (pre-existing): a relaunched window ignores button
  and key input. `tests/files_relaunch_input.py` preserves the original
  scenario and fails while the issue is open; the audio suite's relaunch
  step asserts mapping and rendering only.
- oxydizer/rediwm#290 (pre-existing, all reproduced identically at the
  `fe204ce0` baseline with its own code and coordinates): `files_browser`
  (permanent deletion), `files_controls` (Empty Trash), `files_fixes`
  (cancelled move remainder), `files_trash` (e.txt removal) and
  `files_folder_sizes` (the auto-sizes setting) — all keyboard-driven
  I/O-service flows, none involving header or sidebar geometry.
- Not run (out of this work's surface, no layout dependency): the
  torrents suite (`test-files-torrents`, needs the libtorrent helper and
  network shim) and the video integration suite's chooser drive. Chooser
  restrictions are covered at unit level (no audio link in choosers, the
  overflow's New row keeps the direct folder dialog).

**Batch D progress (2026-12-14, complete):** the dedicated action row is
gone; one navigation row (42 px) carries Back, Forward, Up, the
location/search field with its split Search button, then the compact
controls right-aligned: Grid, the Details split toggle, Sort, Filter, New
and — in the Trash root — Empty Trash. The header's geometry is a pure
function of width and the Trash context; controls fold right-to-left into
an overflow chevron (`MenuKind.overflow`) whose rows re-host the folded
actions, and every band is derived from the approved 170 px field minimum:
full controls at 540 px, the toggle band at 432, the split Search at 376,
and below that the Search button shrinks to a plain toggle with the scope
menu in the overflow (174 px field at the 360 px minimum). A folded Trash
control costs the row its overflow chevron, which the band accounts for.
Refresh keeps its F5 command and its background-menu row; Cut, Copy,
Paste and selection Trash keep their shortcuts and menus (their
enablement rules moved to the menu level and the tests now assert the
menu content — trash/archives/sidebar tests reworked, not deleted). The
labelled relief buttons and their machinery are gone with the row they
lived in; the toolbar's hover and proximity visuals keep their pixel
repair coverage. `contentTop` is 42 at every width; `placeTargetStep`
dropped its narrow-header adjustment. The git card's body clip now takes
the scrollbar gutter only while the scrollbar exists (rows painted
without it had unhit-testable edges — a latent mismatch the taller
viewport exposed). Evidence: `zig build test-files` 1040/6/0 with the
rewritten header overlap test (both split variants, both Trash states,
field minimum at every band); `zig build test-files-audio` green with
the new coordinates (view toggles at y=20, queue rows at the taller
region, the 460 px reveal); `files_chrome`, `files_drag` and the
`files_fixes` path-bar step pass at the new geometry.

**More pre-existing baseline failures (found during Batch D
qualification, all reproducing identically at `fe204ce0`, none caused by
this work; tracked as
https://github.com/oxydizer/rediwm/issues/290):**
`tests/files_browser.py` stops at its permanent-deletion step
("Permanent folder deletion failed"); `tests/files_controls.py` at
"Empty Trash did not invoke gio trash --empty"; `tests/files_fixes.py`
at "cancelled move lost cut remainder". All three are keyboard-driven
I/O-service flows (deletion jobs, the Empty Trash dialog, a cancelled
conflicting move) — the same area as the audio suite's stale coordinates
and #287, and none involves header geometry. Like #287 they are not
fixed on this branch; the qualification notes distinguish them from
anything the layout work could regress.

**Batch C progress (2026-12-14, complete):** the queue is now the sidebar's
persistent upper region. `playlist_open` means the mode, not a popup: the
queue paints inside the sidebar viewport (through `renderSidebar`'s clip,
above the player section), sized by the region with no cap but the space,
with its own scrollbar and the shared menu-glide highlight. Input routes
by region: presses and motion inside the region consume (taking the new
`Focus.playlist`, restored on close — by toggle, Escape or playback end),
outside they fall through to the window; the wheel and the finger path
route through the existing sidebar branch, so the file view keeps its
own scroll; only an active queue-scrollbar drag captures outside the
region, and `cancelDrag`, the resize clamp and the mode toggle all end
it. Hidden targets are excluded at the source: `placeAt` answers nothing
(and its guard now ends at the viewport, so the player section no longer
matches scrolled-out rows), and pin slots, the Trash row, bookmark rows
and the bookmark drop highlight are gated in playlist mode while the
file view keeps its drops. Outside clicks do not close the queue;
dialogs and menus keep priority. Normal sidebar state (scroll,
expansion, pins) is preserved underneath and restored on close; queue
selection never touches file selection. Evidence: `zig build test-files`
1040 passed/6 skipped/0 failed (eight new Batch C tests: region rows,
focus take/restore, key fall-through, region presses, hidden-target
inertness including DnD, clamp on resize, state round trip, selection
independence); `zig build test-files-audio` green, covering queue
activation, keyboard navigation with the window on another folder,
Escape dismissal, wheel-region scrolling, the hidden-sidebar reveal and
Stop.

**Batch B progress (2026-12-14, complete):** the player section moved to the
sidebar bottom (expanded 158 px: header with expand chevron and playlist
toggle, title, seek slider, time, Previous/Play/Next/Repeat/Stop on one
row; collapsed 32 px header with play/pause, title, playlist toggle).
`contentTop` and `placeTargetStep` no longer read playback state
(`extraHeight` is gone); the sidebar viewport and scroll maximum yield the
section's height through the shared getters; the playlist popover anchors
upward inside the sidebar until Batch C replaces it. Player expansion
persists via `preferences.zig` v7 (older layouts load with the expanded
default). The hidden-sidebar status-bar segment is in: with a playback
session and the pane hidden, the bar shows the playlist icon and the
track's file name before the filesystem status (status keeps priority and
its color; the label ellipsizes first; no artist metadata exists, so the
artist and its separator are omitted for good). The icon (hover key 950,
footer-local bounds, dialogs and menus keep priority) reveals the sidebar
below the auto-hide width (`sidebar_media_reveal`, released when playback
ends or the window widens past 500 px), opens the queue and expands the
player. Evidence: `zig build test-files` 1032 passed/6 skipped/0 failed;
`zig build test-files-audio` green with the rewritten suite, including
seek, drag-seek, Previous/Next enablement, repeat, wide and narrow
windows, collapse/expand while playing, the hidden-sidebar reveal and
Stop.

**Pre-existing defect found while qualifying (not caused by this work):**
`tests/files_audio.py` did not pass at the `fe204ce0` baseline on the
default Git-integration build — its old toolbar coordinates were 2 px off
(the playlist toggle at x=660 hit nothing; "Repeat" at x=592 hit Stop), so
it never ran past the popover. With those corrected at baseline, the suite
still fails later, at its reopen step: **a Files window relaunched after
the previous Files window closed receives pointer motion and paints, but
button presses and key events produce no effect** (a fresh process, no
Files log output, compositor reports both pointer and keyboard focus; a
second window opened by socket handover in the living process takes input
normally; the nav row can answer while content clicks are dead). This
reproduces at `fe204ce0`. Tracked as
https://github.com/oxydizer/rediwm/issues/287 (filed with the baseline
reproduction and diagnostic evidence); it is not fixed on this branch.
Until it closes, this is a qualification limitation: the audio suite
covers double-click activation in the first window and asserts only
mapping/rendering on relaunch, and the original relaunch-input scenario
is preserved in the separately tracked `tests/files_relaunch_input.py`,
which fails loudly while the issue is open. The explicit-default scenario
is temporarily dropped from the audio suite (GIO reads defaults only at
launch, and a relaunch is input-dead; the defaults machinery stays
covered by `tests/files_associations.py`). Fixing the relaunch input
defect belongs to the window lifecycle/seat path, outside this layout
work.

**Batch F progress (2026-12-14, complete): the owner's visual
refinements.** Seven changes on the qualified Batch E layout, each
reusing existing widgets, geometry and styling (no new visual
infrastructure):

1. The collapsed player section is 26 px — the status bar's height
   (`footerHeight` for a non-chooser window, the only window that can
   play) — so the two bands sit level along the bottom edge. Its controls
   are one size smaller (24 px) to fit the slimmer band; expanded keeps
   the 28 px row.
2. Search and its scope chevron are inside the location field's border:
   one frame wraps the text area and the embedded control, using the
   trailing-accessory reserve `editor_field` had already been withholding
   for the split button, so the text stops 4 px short of the control at
   every band. The control is 48 px with its chevron at every width the
   window can reach (360 px minimum included), which retires the
   plain-toggle band and the overflow's search-scope row — `Band` is now
   `full`, `toggle`, `split`.
3. Grid and Details are a connected toggle group again: two adjacent
   quiet secondary pills a button pitch (2 px) apart, the active half
   accent-tinted, Details keeping its split chevron with Git integration
   — the arrangement the pre-consolidation toolbar had.
4. The player section wears the sidebar's own card (`drawSidebarCard`,
   now exported from `app_sidebar_paint.zig`): the same rounded quiet
   fill and hairline stroke as Drives and Git, flush with the window's
   bottom edge; the old divider is gone.
5. The playlist toggle sits at the left end and the expand chevron at the
   right, consistently in both player states (Batch E had expand left).
6. The Filter button and its overflow entry are removed. The menu's rows
   — Folders only, Show hidden files, and in a repository Show changed
   files / Show full paths — moved into the Sort menu under a separator,
   keeping their check marks, dispatch, repository conditions and
   keyboard reachability at every width (the overflow's Sort… row
   rehosts them when the Sort button folds). A regression test drives
   the moved rows; `MenuKind.filter` and the `.filter` header action are
   gone with their button.
7. The row order after the field is New, Sort, Grid, Details, with the
   contextual Empty Trash control and the overflow chevron at the right
   edge. Bands shift with the integrated field and the retired button:
   full controls at 448 px (484 with folded Empty Trash), the Details
   toggle at 382, below that only the overflow beside the embedded
   Search. The field keeps its approved 170 px minimum at every width —
   204 px of bordered field at the 360 px window, of which 142 px is text
   (Batch E gave the text 112 px there).

Every geometry consumer moved together: header rects (paint, hit tests,
hover chip and proximity glow, menu anchors, overflow enablement), the
field's frame and text arrangement (crumbs, editors, caret and IME all
derive from the one field rect), the sidebar viewport/scroll/damage
getters behind the section height, the player control boxes, hover keys
920–926, the sidebar test's row pins and the Python suites' coordinates
(`files_audio.py`'s player clicks, `files_controls.py`'s view/sort/filter
steps behind `sort_menu_row`, `files_chrome.py`'s list/sort anchors and
its retired `--baseline` flag, `files_relaunch_input.py`'s list-toggle
click).

Evidence, all on the final Debug build: `zig build` (Debug) and
`zig build -Doptimize=ReleaseSafe --prefix zig-out/release-safe` green;
`zig build test-files` 1041/6/0 (Git) and 1034/13/0
(`-Dgit-integration=false`), the +1 a new regression for the filter rows
in the Sort menu; `zig build test-files-audio` green end to end at the
new player geometry; `zig build test-files-terminal` green;
`python3 tests/files_layout_visual.py` passes with regenerated evidence
(`nav-960`, `nav-360`, `player-160`, `player-160-collapsed`,
`statusbar-460`, `statusbar-460-revealed` via `--shots`) — the probes now
assert the embedded Search inside the border at both widths, the
connected group's two halves, the collapsed band level with the status
bar, and the playlist/expand ends in both states; `files_chrome`,
`files_drag` (default and `--trash`), `files_recent_history`,
`files_ime`, `files_thumbnails`, `files_associations` green; the
`files_fixes` path-bar step passes at the wider field before the suite
stops at its pre-existing #290 step. `files_controls` stops at the same
pre-existing #290 Empty Trash step; its git-section coordinates were
moved to the new geometry but stay unexecuted behind that failure, as at
Batch E. #287 is unchanged: `tests/files_relaunch_input.py` keeps failing
loudly with its list-toggle click at the new Details position.

**Batch G progress (2026-12-14, complete): three further owner
refinements.** Each reuses existing styling, icons, tooltip
infrastructure and geometry helpers:

1. The queue is the sidebar's own card: `drawSidebarCard` and the shared
   `drawSidebarHeader` (now exported) give it the PLACES look — the quiet
   border and corner radius, the uppercase "PLAYLIST" heading in the
   section header's band and margins, and rows laid out like the Places
   rows (icons at 21, labels at 54, 32 px pitch, the playing track in
   the shared `drawSidebarSelected` pill, the menu-glide hover kept).
   The heading band drops from 44 px (title plus the source path) to the
   32 px section header height, so one more row fits at every window
   height.
2. The card's header carries a Close (X) button in the slot where the
   PLACES header keeps its bookmark lock (`closeRect`, ghost button with
   the native `close` icon). One click restores the normal sidebar
   content — the queue's own toggle path, which never touches playback.
   The hover cursor answers over it and its band repaints from motion
   inside the region, bounded to the button.
3. The source path left the sidebar header. While playlist mode is
   active the status bar carries the queue's actual source folder — the
   first track's directory, not the browsed folder — as a native musical
   note icon and the folder's basename after the filesystem statistics
   (`9 items · ♫ Music`): the statistics keep priority, the basename
   ellipsizes first and the segment hides when a stub no longer fits;
   the terminal control stays anchored right and the bar keeps its
   height. Hovering the segment (hover key 951, the stored
   `playlist_status_rect`) lifts the full source path in the same
   window-drawn tooltip card as the permission tip, following the
   pointer like the sidebar transfer tooltips. The segment and the
   hidden-sidebar media segment are mutually exclusive by construction.

Evidence, all on the final Debug build: `zig build` and
`-Doptimize=ReleaseSafe` green; `zig build test-files` 1044/6/0 (Git)
and 1037/13/0 (`-Dgit-integration=false`) — three new regressions: the
close button's slot and click (sidebar restored, playback untouched),
the row budget under the 32 px header band, and the status segment's
yield-to-statistics geometry; `zig build test-files-audio` green end to
end, now closing the queue through the card's Close button (found by its
hover cursor, since the sidebar scrollbar shifts the lock slot) before
reopening it, and hovering the status segment for the path tooltip;
`zig build test-files-terminal` green; `files_layout_visual` passes
with regenerated evidence and now probes the revealed queue card
(heading, lock-slot button, row margins) and the status bar's note
segment; `files_chrome`, `files_drag` (default and `--trash`),
`files_recent_history`, `files_ime`, `files_thumbnails` and
`files_associations` green. The audio suite's `--keep-shots` adds
`playlist-card` and `playlist-tooltip` evidence next to the Batch F
views. #287 and #290 are unchanged; `files_controls`' unexecuted tail
remains behind #290 as before.

Foundation (reviewable, no behavior change): add the shared region getters
to `app_layout.zig` — footer rect from `footerHeight()` (adopted by
`renderStatusBar` and `terminalControl`), one sidebar viewport rect, one
sidebar scroll maximum — each initially returning today's values; then
 batches change values behind them. `contentTop` loses `extraHeight` only
when the sidebar player exists (Batch B), never before.

Batch B order: player section geometry in the sidebar (expanded/collapsed,
fitting the 160 px minimum width — three 32-px controls per row fit);
re-point `app_audio_bar` rect/hover/damage/paint and the playlist anchor;
decouple `contentTop` and `placeTargetStep` from playback and verify the
viewport no longer resizes (update the `contentTop` pins); then the
hidden-sidebar status-bar segment (paint, footer-local hover, hit-test,
open-sidebar-and-playlist action). Batch C order: playlist as the sidebar
upper region (drop the 8-row cap, independent scrollbar, region-checked
button/motion/wheel/finger/key routing, new `Focus` value, DnD target
gating, hidden-target exclusion, capture termination on hide/resize/mode
change, state restoration). Batch D order: single navigation row in
`header.zig` keeping the split-button chevrons and the compact controls
listed above, overflow below the confirmed threshold, `runHeader` dispatch
and enablement reused; update every pin listed above in the same commit as
the geometry change. Batch E: the qualification list below plus the new
sidebar-player and playlist-region unit tests.

## Acceptance

- No dedicated action toolbar, including narrow windows.
- All existing actions and playback controls remain accessible.
- Hidden-sidebar status bar provides playlist access and track metadata without losing filesystem status or increasing footer height.
- Playback and playlist state changes do not resize the file viewport.
- Playlist replaces sidebar content without modal capture or file obstruction.
- Normal sidebar state returns intact; hidden targets cannot receive input.
- No overlapping or inaccessible controls at supported sizes.
- No regressions in file operations, search, views, Git, tabs, selection or DnD.
- No new branding, toolkit, theme or filesystem architecture.

## Decisions and limitations

Batch A resolved the hidden-sidebar media label (track basename; no artist
metadata exists end to end, so the artist and separator are omitted, and no
new metadata subsystem is introduced) and the input-routing approach
(explicit focus, region-checked routing, gated DnD targets). The owner
approved the four former provisional decisions on 2026-12-13 (collapsed
play/pause kept; narrow overflow split; Git card suppressed like Places and
Drives in playlist mode; player expansion persisted via a backward-compatible
preferences v7 byte, playlist mode ephemeral). The audit section above is
the record of what was inspected at `fe204ce0`.

Batches B, C and D are implemented, qualified and recorded above; Batch E's
qualification, Batch F's owner refinements and Batch G's three further
refinements complete the plan. Remaining
limitations are the pre-existing defects tracked as
oxydizer/rediwm#287 (relaunched windows ignore input; its regression
scenario stays in `tests/files_relaunch_input.py`, failing while open) and
oxydizer/rediwm#290 (five Files suites fail at their I/O-service steps,
identically at the baseline). Neither is caused by or fixed on this branch;
nothing in this work regresses them. Batches F and G ride on #290 only
through `files_controls.py`'s unexecuted git-section tail: the Empty Trash
failure still precedes those steps. Keep work on
feat/files-layout-consolidation; do not merge master without owner
approval.
