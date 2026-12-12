# Files layout consolidation

Status: design checkpoint; implementation not started.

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

Keep the native tab strip and window controls unchanged. No branding tag before tabs. Use one navigation row: Back, Forward, Up, location/search field with search options, compact view controls, Sort, Filter and New. Keep Git View accessible through the existing Details split menu where enabled. Retain Empty Trash in the appropriate Trash context. Remove the visible Refresh button but retain its command. Cut, Copy, Paste and Trash remain accessible through existing context menus and shortcuts. Audit menu coverage and enablement before removing buttons; add missing access through existing command dispatch if necessary. Keep existing search semantics and filters; do not import invented prototype options. Preserve all view modes. Use compact icons and overflow for narrow widths rather than restoring an action toolbar (provisional placement; verify minimum width and owner preference).

The sidebar has a scrollable upper content region and a bottom-anchored player section. Normal mode shows existing Places, Drives, bookmarks and Git content. Playlist mode replaces that upper region with the existing queue. It does not overlay files or change the file viewport. Preserve normal sidebar scroll and expansion state across mode changes. Player expansion changes only sidebar available height. Use existing theme, widgets, hover and animation conventions.

Expanded player: header and playlist toggle, title, seek slider, elapsed/total time, previous/play-pause/next/repeat/stop. Collapsed player: header, proposed play/pause and playlist toggle; playback continues. Do not add a volume control or other playback features as part of this work. Fit controls to actual sidebar width, including minimum width, without overlap. Existing chooser restrictions remain. Preserve existing playback visibility policy unless owner approves a change. When the sidebar is hidden, expose playback access in the existing bottom status bar as specified below.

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

Provisional: collapsed play/pause, narrow overflow, and hiding Git alongside Places and Drives in playlist mode. Hidden-sidebar playback access is resolved by the owner-approved status bar design. Exact minimum-width arrangement and preference persistence require audit and owner confirmation. The initial source inspection was targeted, not a full dependency audit. No implementation or tests are included in this design checkpoint. Keep work on feat/files-layout-consolidation; do not merge master without owner approval.
