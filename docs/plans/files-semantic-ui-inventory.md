# Files semantic UI test inventory and inspection contract

Stage 0 · `test/files-semantic-ui` · audited at
`7668142927f891d8ad9a202565f322fcfa55669f` (Debug build).

The [governing plan](files-semantic-ui-tests.md) defines the stages and gates.
This document is the Stage 0 deliverable: the complete inventory of Files
integration scripts, the classification of every coordinate-dependent
interaction, the map from semantic targets to the geometry Files already
computes, the inspection transport audit and selection, and the baseline
qualification record. No production code changed on this branch.

## 1. Entry points

CI (`nix.yml`) builds and `nix flake check`s only; every Files integration
suite is run by hand or through a zig step as documented in
[TESTING.md](../TESTING.md). Four build steps wrap integration scripts; the
rest are direct `python3 tests/<name>.py` invocations.

| Script | Entry point | Notes |
| --- | --- | --- |
| `files_terminal.py` | `zig build test-files-terminal` | compiles the terminal engine itself (C fixtures) |
| `files_audio.py` | `zig build test-files-audio` | builds the noninstalled `rediwm-player-test` paced-null-device fixture and passes it as argv |
| `files_torrent_browse.py` | `zig build test-files-torrents` | loopback network shim + `LD_PRELOAD` containment |
| `files_torrents.py` | direct; re-execs itself under `dbus-run-session` | helper protocol only, no UI |
| all others | direct `python3 tests/<name>.py` | several accept flags (`files_drag.py --browser/--select/--list/--trash`, `files_controls.py --live-search-only/--single-click-only/--archive-only/--recent-history-only/--no-git`, `files_fixes.py <scale>`) |
| `files_recent_history.py` | wrapper | re-runs `files_controls.py --recent-history-only` |

`zig build test-files` runs the Zig unit suites (`src/files_tests.zig`,
`app_*_tests.zig`); it is not an integration entry but pins some of the
geometry the Python suites click (see §2.5).

Every suite already honours the isolation rules: scratch `HOME`/XDG
directories, private headless compositor, `REDIWM_FILES_DEVICES=0` (the audio
and layout suites pop it because the devices thread is needed), dead or
private D-Bus, fake `gio`/openers on `PATH`, `REDIWM_SCALE=1` unless the
caller overrides.

## 2. Inventory and interaction classification

Classification used throughout:

- **(a) semantic** — keyboard input, IPC/widget-tree geometry, or live
  state; survives layout changes.
- **(b) geometry-specific** — fixed or computed coordinate *justified*:
  hit zones, drag/drop spatial behavior, dividers, proximity, clamping or
  pixel layout is itself the behavior under test.
- **(c) coupled** — coordinate that encodes the current layout for a
  functional purpose. **These are the migration targets.**

Counting conventions differ slightly per script (a drag's interpolated moves
count as one interaction; helper-embedded clicks count at each call site).
The totals are indicative; the per-script coupling detail is what Stage 3–4
work from.

| Script | Interactions | (a) | (b) | (c) | Dominant coupled targets |
| --- | ---:| ---:| ---:| ---:| --- |
| `files_audio.py` | 49 | 3 | 1 | 45 | every player-section control, queue rows, seek slider, toolbar, grid/list rows, status-bar icon |
| `files_relaunch_input.py` | 3 | 0 | 0 | 3 | grid play overlay, Details toggle, list row |
| `files_chrome.py` | 54 | 44 | 5 | 5 | Files toolbar buttons at fixed header offsets (chrome itself is semantic) |
| `files_folder_sizes.py` | 13 | 5 | 0 | 8 | titlebar leading button `+25`, app-menu row `(+90,+152)` |
| `files_browser.py` | ≈66 ×2 runs | all | 0 | 0 | **zero pointer input** — keyboard only |
| `files_controls.py` | ≈284 | ≈196 | 25 | 63 | sidebar `place_y` rows, toolbar `SORT_X/GRID_X/LIST_X`, `(250,130)` first-cell idiom, Git card rows, `width−48/−24` split buttons |
| `files_associations.py` | ≈128 | ≈98 | 6 | 24 | grid cells `260+col·239, 130+row·80` |
| `files_recent_history.py` | 12 (delegated) | 8 | 0 | 4 | sidebar Recent row, first-cell right-click |
| `files_drag.py` | 38 | 6 | 5 | 27 | grid card pitch 252, pin rows `481+32n`, padlock `(165,65)`, `(250,88)` first card, Home row `(70,97)` |
| `files_drag_dodge.py` | 4 | 2 | 1 | 1 | item start `box+(250,128)`; overlap/strip probes are (b) by design |
| `files_trash.py` | 54 | 53 | 0 | 1 | sidebar Trash row right-click `(75,211)` |
| `files_torrents.py` | 0 | — | — | — | helper socket only; no UI, unaffected |
| `files_torrent_browse.py` | 17 | 16 | 0 | 1 | toolbar New at `client+(50,62)` |
| `files_decoration.py` | 3 | 0 | 3 | 0 | CSD/SSD hit zones are the subject; keep coordinates |
| `files_fixes.py` | ≈119 | 84 kb | 24 | 11 | path-field caret/crumbs, Sort button + menu rows, sidebar scroll+row |
| `files_ime.py` | 21 | 21 | 0 | 0 | **zero pointer input** |
| `files_layout_visual.py` | ≈30 probes | 4 | 25+ | 1 | the layout spec itself; the one (c) is the play-overlay prerequisite click |
| `files_terminal.py` | ≈52 | 35 kb | 1 | 16 | focus-routing clicks, terminal body, external-terminal button, link cell pitch, drop-test tile origins |
| `files_thumbnails.py` | 1 | 1 | 1 region | 0 | colour-blob discovery; one fixed viewport region |

Roughly **180 coupled interactions across 13 scripts**. Five scripts
(`files_browser`, `files_ime`, `files_torrents`, `files_thumbnails`,
`files_decoration`) need no semantic targeting; `files_trash` and
`files_torrent_browse` need one target each.

### 2.1 Structural blocker

The compositor's widget tree — `get_widget_tree("window/<id>")`
([handlers_widgets.zig](../../src/ipc/handlers_widgets.zig)) — publishes
**compositor chrome only**: window root, titlebar, tab strip, close/max/min.
Files' own Cairo content (toolbar, sidebar, rows, player section, menus,
chooser) is in **no widget tree**, because it lives in the Files process and
no channel carries it to the compositor. Every (c) interaction above exists
for that reason. The sole semantic pointer interaction in the whole suite
aimed from outside Files is `files_controls.py` L438, and it targets the
*compositor's* control center, not Files.

### 2.2 Where the coupled coordinates cluster

- Sidebar rows: `(70, place_y(row))` idiom (≈20 sites in `files_controls`),
  `place_y = 81 + 32·row`, Git card header `y=410`, `git_row_y` anchored at
  496; pin gaps `481+32n` in `files_drag.py`; Trash row `(75,211)` in
  `files_trash.py`.
- Toolbar right edge at the 960-px default: `SORT_X 848`, `GRID_X 884`,
  `LIST_X 924`, New literal `934`, split chevron `width−24`, Details body
  `width−48/−36/−38/−144`; header row y = 20/21/28.
- First-entry idiom `(250,130)` / `(260,130)` (≈20 sites), grid pitch 239–252.
- Player section and queue (`files_audio.py`): toggle `(24,398)`, slider
  row 448–478, controls `(42|73|104|135, 524)`, queue rows from y 74, 32-px
  pitch, status-bar icon `(13,487)`.
- Client-side app menu: titlebar leading `+25` and menu row `(+90,+152)`.
- Dialog/menu rows clicked as coordinate pairs (`(640,55)` sort rows etc.).

Seven helpers already centralize most of `files_controls.py`'s coupled
clicks — `sort_menu_row`, `open_place_window`, `containing_folder`,
`empty_trash_dialog`, `details_body`, `view_menu`, `reveal_git_card` — so
migrating the helper migrates the call sites.

### 2.3 Driver defects confirmed

[ui_driver.py](../../tests/ui_driver.py) has the four defects the plan
recorded, at these sites:

- swallowed query errors → empty list: `widgets()` L19–21;
- first-match ambiguity and name/label precedence over `semantic_id`:
  `find()` L109–141 (match order path → name → label → semantic_id, first
  hit wins);
- stale-coordinate fallback: `click()`/`hover()` L204–226/L243–261 catch any
  exception, recompute from the widget dict's stale `global_box`/`box` and
  return `{"status": "ok", "fallback_simulated": True}` — a failure
  masquerading as success.

Stage 2's strict helpers must propagate errors, require unique matches, and
have no fallback path. Legacy callers (control-center settings tests) must
keep working unchanged during migration.

### 2.4 Inventory findings worth keeping in view

- **Coordinate drift is already observed**: `song.wav`'s list row is y=140
  in `files_audio.py` but y=180 in `files_relaunch_input.py` on this branch;
  the `fix/files-relaunch-input` branch had to realign both scripts' grid
  targets (`GRID_PLAY 503,98`) after the layout consolidation.
- **`NEW_X` is dead** (`files_controls.py` L158): the New menu is clicked at
  literal `934` (L679/687/1043). Any migration that trusts the constant
  would be misled.
- **Sleep debt**: `files_audio.py` ≈25 fixed sleeps, `files_fixes.py` and
  `files_layout_visual.py` rely on sleeps where
  `wait_for("window_geometry_settled")` / `wait_for_frame` barriers exist and
  are already used by `files_terminal.py` and `files_chrome.py`.
- **Plumbing duplication**: `files_layout_visual.py` and
  `files_thumbnails.py` hand-roll the JSON socket protocol that
  [ipc_client.py](../../tests/ipc_client.py) provides.
- **Keyboard is already a full semantic channel**: `files_browser.py`
  drives navigation, dialogs, context menus, conflict handling and trash
  with zero pointer input; `files_trash.py` is 53/54 keyboard. New strict
  helpers should offer the keyboard path alongside pointer resolution.
- **`files_drag.py --browser` and Brave-dependent variants are not part of
  the automated baseline** (require `REDIWM_TEST_BRAVE`); their coupled
  endpoints are mostly (b) spatial (crossing a page's drop div).

### 2.5 The Zig pin

`src/files/app_sidebar_tests.zig:803-834` ("sidebar rows sit where
files_controls.py clicks them") locks the Python constants to the layout
(`place_y`, `GIT_HEADER`, `git_row_y`, `GRID_X`, `LIST_X`). Stage 4 must
update or retire both sides together: the pin test belongs with the
geometry it pins, not with functional semantics. Geometry-specific tests
(single-click hit zones, dividers, edge clamps) that stay coordinate-based
should share named constants with the pin test rather than re-deriving
magic numbers.

## 3. Geometry ownership map

Files has **no cached layout and no second layout engine**: every geometry
function is a pure function of `App` state (`w`, `h`, `scroll_y`, eased
`sidebar_px`/`place_px`, sidebar counts, `items.len`), and painting,
hit-testing and hover damage call the *same* functions
([app_layout.zig](../../src/files/app_layout.zig),
[app_buttons.zig](../../src/files/app_buttons.zig),
[app_pointer.zig](../../src/files/app_pointer.zig)). A semantic snapshot
that calls these functions derives bounds from the same geometry rendering
uses. Files does **not** hold a retained `ui.layout.Widget` tree — it
builds transient widget view-models only where a shared painter needs one
(e.g. `app_audio_bar.control`), so the snapshot producer is a new, minimal
read-only walk over the existing functions, not a serialization of an
existing tree.

| Region | Geometry | Hit-test | Stable identity |
| --- | --- | --- | --- |
| Toolbar/header | `header.rect/field/band/height` ([header.zig](../../src/files/header.zig)); `App.contentTop` | `header.hit`, `chevronHit`, `searchChevronHit`, `App.breadcrumbs` | `header.Action` enum; hover key `200+action` |
| Sidebar places/pins/devices | `placeY/pinRowY/placeRect/placeStep` ([app_places.zig](../../src/files/app_places.zig), [app_sidebar_paint.zig](../../src/files/app_sidebar_paint.zig)); accordion `sidebarLayout`, `sidebarBodyY` translates sections | `placeAt`, `ejectAt`, `sidebarHeaderAt` | `rowKind` (builtin/pin/device); built-in index, pin *path*, device id; hover keys `300+i/800+j/600+k/700+k` |
| Git card | `gitCard/gitRowRect/gitRowLight` ([app_git_sidebar.zig](../../src/files/app_git_sidebar.zig)) | `gitRowAt` | `GitRow{repository, branch, reason}`, branch by name |
| Content rows | `columns/cellWidth/contentHeight/rowHeight/cardHeight/itemIconRect` ([app_layout.zig](../../src/files/app_layout.zig), [app_items.zig](../../src/files/app_items.zig)) | **`itemAt`** (single grid/list hit fn) | row `name`+`path` (never index alone); selection `selected`, focus `focused_index`; inline `sizeButtonRect`, `permissionHit`, `audioButtonHit`, `inlineTorrentHit` |
| Player section | `rect/sectionHeight/box` and **`controlRect`** "shared by hit tests, painting and tests" ([app_audio_bar.zig](../../src/files/app_audio_bar.zig)) | `hit`, `click`, slider `motion/release` | `Id{play,stop,slider,playlist,previous,next,repeat,expand}`; hover keys 920–926 |
| Playlist queue | `region/rows/rowRect/closeRect` ([app_audio_playlist.zig](../../src/files/app_audio_playlist.zig)) | `rowAt`, `button` | MPRIS track id (`list.id`) and path — never index alone |
| Menus | `menuRowRect/menuWidth/menuHeight` ([app_menu.zig](../../src/files/app_menu.zig)) | `menuHit`; `validatedMenuCount` fences stale rows | `MenuKind` + row action enum (`FileAction`, `PlaceAction`, …) |
| Dialogs | `Footer.init/hit` ([app_dialog_buttons.zig](../../src/files/app_dialog_buttons.zig)), per-host `geometry().hit` (`properties`, `open_with`, `deletion`, `git_commit_dialog`) | same rects | `FooterAction`, host action enums, file row by path |
| Chooser | `chooserRect(index)` ([app_chooser.zig](../../src/files/app_chooser.zig)): 0 field, 1 accept, 2 cancel, 3 filter, 4+i rows | `chooserClick` | `Focus{filename,chooser_accept,...}` + choice value id |
| Terminal drawer | `terminalRect/terminalBody/terminalControl(0–3)` ([app_terminal.zig](../../src/files/app_terminal.zig)) | `terminalHit` | control index 0–3; hover keys 900+i |
| Tabs | published via `ui.client_tabs` (`rediwm_titlebar_tabs_v1`); no in-process geometry | compositor side | `FolderTab.id` per window |

Caveats recorded for the Stage 1 snapshot design: sidebar rows have two
coordinate spaces (legacy per-section vs translated — expose the translated
rect); all geometry is logical px at `scale`; menu row identity must be read
at the same instant as `menuRowRect` (the count is validated against the
open-time snapshot); playlist rows and the queue region are mutually
exclusive; `sizeButtonRect`, `permissionRect` and `playlistStatusGeometry`
have no direct unit coverage (behaviour-only).

Zig unit coverage of the same functions exists in `app_tests.zig`,
`app_pointer_tests.zig`, `app_sidebar_tests.zig`, `app_views_tests.zig`,
`app_hover_tests.zig`, `app_audio_bar_tests.zig`,
`app_audio_playlist_tests.zig`, `app_menu_tests.zig`,
`app_chooser_completion_tests.zig`, `git_commit_dialog.zig` — the snapshot
walk sits beside tests that already trust these functions.

## 4. Inspection transport audit and selection

| Transport | Authorization | Verdict |
| --- | --- | --- |
| Compositor IPC (`handlers_inspect.zig`) | private socket + umask 0177, SO_PEERCRED same-uid, sandbox fail-closed with `[[sandbox_allow]]`, `SessionLocked`, polkit-dialog allowlist; queries are not automation-gated | **selected (consumer side).** Exact response shape exists (`WidgetNodeData`), window scoping by toplevel id, wait-condition machinery, serializer baselines. Cannot see client content by itself — needs a producer. |
| Wayland publication following `rediwm_titlebar_tabs_v1` | Wayland connection; `global_filter.zig` hides globals from security-context clients; data lands compositor-side under IPC authorization | **selected (producer side).** The only existing-pattern channel that moves client-owned state to the compositor per window (`TitlebarTabs.zig` precedent: per-surface, double-buffered, bounded, whole-state). |
| Files io endpoint (`files-io-<hash>.sock`) | same-uid; sandbox check applies to `SubmitJob` only; no SessionLocked/automation model | rejected: endpoint thread may not touch windows or the display (S6), its `WindowId` namespace is the Files-internal Service id, and read-only commands are open to any same-uid peer — weaker than compositor IPC. |
| Env-gated dump in `rediwm-files` | convention: `REDIWM_TEST_*` only in noninstalled fixtures; ReleaseSafe `strings` audit | rejected: forbidden in production binaries; viable only as a unit-test fixture beside `app_*_tests.zig`. |
| Screenshots / `sample_pixels` | `[ipc] automation` | retained as the independent-verification oracle, not as targeting: pixel probes verify observable behavior after interaction; they do not locate controls. |

**Selected mechanism.** Files publishes a bounded read-only semantic
snapshot of the active window's actionable regions, computed from the §3
functions, over a minimal client→compositor Wayland protocol modeled on
`rediwm_titlebar_tabs_v1`; the compositor stores the latest snapshot on the
Toplevel, invalidated on commit/unmap; a window-scoped read-only IPC query
exposes it to tests. Design constraints locked for Stage 1:

1. **Zero production cost.** The compositor requests snapshot publication
   only while an IPC consumer is asking (server-initiated request event, a
   `wl_callback`-style exchange) or the client publishes with signature
   dedup; idle sessions must not wake, publish or grow. The exact request
   shape is a Stage 1 decision within this constraint.
2. **Bounds.** Wire limits in the protocol (titlebar-tabs precedent: 128
   tabs / 256-byte titles → comparable row/name caps), IPC response bounded
   by row windows over visible + requested ranges, never unbounded
   enumeration; large folders handled by generation counters and explicit
   range requests.
3. **Authorization.** Publication is per-`wl_surface` and lands on the right
   Toplevel (titlebar-tabs pattern); the consuming query is proposed to
   require `[ipc] automation` — it exists for tests, exposes listing
   content, and every Files suite already runs with
   `REDIWM_IPC_AUTOMATION=1`. Unrelated Wayland clients never see published
   data; sandboxed IPC peers fail closed without an `ipc` allowance.
4. **No activation.** The query is read-only; all input goes through the
   existing synthetic pointer/keyboard path.
5. Registration follows the existing constraints mechanically: spec in
   `commands.zig` (compile-enforced), bounded params in `protocol_params.zig`,
   two baseline lines in `src/ipc_serializers.jsonl`, optional
   `tests/msg_v1.json` case, Python wrapper, matching `wait_for` conditions.

## 5. Inspection and interaction contract

1. **Identity.** Stable ids independent of labels, language, order and
   geometry: `header.Action` names for toolbar controls; audio `Id` names;
   sidebar built-ins by kind+index, pins and places by *path*, devices by
   volume id, Git rows by branch name; file entries by `name`+`path` scoped
   to the active view and window — **never index alone**; playlist rows by
   MPRIS track id; menu rows by action enum; chooser rows by choice value.
   Names travel as UTF-8 bytes; matching is exact-byte; strict helpers never
   match on labels.
2. **Bounds.** Client-local logical pixels from the §3 functions, with
   visibility and clipping derived from the same viewport clamps painting
   uses (sidebar accordion translation included), enabled state from the
   same gates (`toolbarButtonEnabled`, audio `enabled`, menu row disabled
   flags). A target is reported as absent, hidden, clipped or disabled —
   distinct states, not one false.
3. **Transform.** The consumer resolves client-local bounds to compositor
   coordinates from the window's current placement, scale and decoration
   offsets at interaction time, verifies the intended window still owns the
   point, and rejects obscured or ambiguous targets (`hit_test`
   corroboration). Re-resolution after scroll, resize or navigation; bounded
   retries; **no coordinate fallback** — the `fallback_simulated` path must
   not exist in strict helpers.
4. **Scoping.** Every request names the compositor toplevel id (pid/app_id
   as corroboration); read-only; bounded request and response; malformed or
   unauthorized requests fail closed; snapshots invalidated on commit and
   window teardown; stale generations rejected.
5. **Input.** Clicks, double-clicks, drags, wheel and keys go through
   `move_cursor`/`pointer_button`/`drag`/`scroll`/`key`/`type_text` — the
   real compositor input path the suites already use.
6. **Waits.** New window-scoped `wait_for` conditions (client widget
   present/absent/state) resolved through the same snapshot; barriers before
   pointer input (`window_geometry_settled`, house rule); no fixed sleeps in
   migrated scenarios.
7. **Oracles.** Interaction asserts observable behavior — window titles,
   filesystem ground truth, MPRIS state, config persistence, screenshots
   where pixels are the subject. Inspection never serves as the sole oracle
   of the geometry it reports: geometry-specific suites
   (`files_layout_visual`, `files_decoration`, hit-zone/drag/dodge/divider
   cases listed in §2) keep explicit coordinate or pixel assertions.
8. **Diagnostics.** Missing, ambiguous, disabled, clipped, stale or
   obscured targets fail with the target id, window id, snapshot generation
   and current bounds in the message.

## 6. Baseline qualification

Debug build at the audit commit; headless GLES2, scale 1, one output unless
a suite pins otherwise. These are **baseline** results — failures of the
layout-coupled status quo, recorded separately from any future migration
failure; none is fixed on this branch.

| Script | Entry | Result | Failure point and suspected cause |
| --- | --- | --- | --- |
| `files_audio.py` | `zig build test-files-audio` | PASS | relaunch step intentionally stops at mapping/rendering (issue #287); activation coverage stays in the first window |
| `files_relaunch_input.py` | direct + fixture | **FAIL (expected-open #287 — but not at the defect)** | fails *before* the relaunch: first window never starts playback; the grid play-overlay literal `(263,138)` is stale on this layout. The #287 guard currently cannot reach the defect it protects. |
| `files_chrome.py` | direct | PASS | |
| `files_folder_sizes.py` | direct | **FAIL** | `files_auto_folder_sizes` never persisted after the client-side app-menu toggle; suspected stale app-menu row offset `(+90,+152)` |
| `files_browser.py` | direct | PASS | runs twice (dialog button order) |
| `files_controls.py` | direct | **FAIL** | "Empty Trash did not invoke `gio trash --empty`" in the main flow; suspected stale sidebar `TRASH` row / menu coordinates |
| `files_associations.py` | direct | **FAIL** | picker `drag_title` pixel assertion "dialog titlebar did not move"; suspected stale picker title geometry |
| `files_drag.py` | direct | PASS | default scenario (grid drag to GTK) |
| `files_drag_dodge.py` | direct | PASS | all five scenarios |
| `files_trash.py` | direct | **FAIL** | "Restore did not put `a.txt` back" after the one coupled right-click at the sidebar Trash row `(75,211)` |
| `files_torrents.py` | direct | PASS | 110 s, helper protocol only |
| `files_torrent_browse.py` | direct | not run in the batch | loopback shim needs its `zig build test-files-torrents` entry; keep for Stage 5 |
| `files_decoration.py` | direct | **FAIL (environment)** | `AutomationDisabled`: it spawns its own compositor without `REDIWM_IPC_AUTOMATION=1`; pre-existing harness gap, not a Files failure |
| `files_fixes.py` | direct, scale 1 | **FAIL** | "cancelled move lost cut remainder" in the conflict-cancel scenario (mixed keyboard + coupled path-bar clicks) |
| `files_ime.py` | direct | PASS | |
| `files_terminal.py` | `zig build test-files-terminal` | PASS | |
| `files_thumbnails.py` | direct | PASS | |
| `files_recent_history.py` | direct | PASS | |
| `files_layout_visual.py` | direct + fixture | PASS | full layout pixel qualification at 960/360/560/460 widths |

Seven failures, four of them (`files_relaunch_input`, `files_folder_sizes`,
`files_controls`, `files_trash`) failing at exactly the kind of coupled
coordinates this migration removes, plus one environment gap
(`files_decoration`'s own harness) and one mixed-coordinate conflict
scenario (`files_fixes`). `files_associations` fails at a dialog-drag pixel
assertion whose drag start is a fixed titlebar coordinate. **No failing
suite is removed or weakened by the migration; each failure must be
reconciled (fixed by semantic targeting, or requalified as a product issue)
in its migration batch, and unresolved product-side suspicions are reported
to the owner rather than patched speculatively on this branch.**

## 7. Stage readiness and coordination

### Stage 1 record (implemented)

The selected mechanism landed as designed in §4:

- `protocol/rediwm-client-inspection-v1.xml` — manager and per-surface
  inspector; the compositor asks only while an IPC query waits, so an idle
  session publishes nothing. The reply is chunked (`snapshot_part` at
  3072 bytes, completed by `snapshot`): libwayland rejects any single
  message over 4096 bytes, which the first single-string attempt hit in
  qualification (a 4332-byte payload killed the Files client).
- `src/ClientInspection.zig` — window-scoped, serial-matched pending
  queries on the WaitManager's deferred-response pattern: bounded
  timeouts (default 2 s, request-capped at 10 s), per-client and
  per-window query caps, cancellation on IPC disconnect, window close
  and session lock (`failAll`), and strict re-parse of the client's JSON
  into the shared `ui.client_inspection.Snapshot` types so a client can
  never inject arbitrary JSON into an IPC response.
- `src/ui/client_inspection.zig` — the shared wire types and client
  binding, with round-trip and bounds tests.
- `src/files/app_snapshot.zig` — the snapshot built from `header.rect`,
  `placeRect` (accordion-translated, as `sidebarBodyY` maps pointers),
  `itemAt`'s inverse arithmetic, `controlRect`, `menuRowRect`,
  `chooserRect` and `terminalControl`. Identity: header action names,
  audio `Id` names, builtin place names, pin and device ids, branch
  names, entry name+path (windowed, never unbounded), menu action ids
  (`app_menu.menuActionId`, kept beside `runMenu`'s dispatch), dialog
  `FooterAction`s, chooser choice ids. `app_layout.crumbLayout` was
  factored out of `breadcrumbs` so painting, hit-testing and the
  snapshot share one crumb measurement.
- Qualification: `zig build test` (546 tests, including
  `src/files/app_snapshot_tests.zig`'s hit-agreement suites across grid
  and list layouts, scrolled and bounded); `tests/files_client_inspection.py`
  passes with and without the audio fixture, covering identity,
  clipping, state, transforms, multiple windows, close/relaunch and
  malformed or unauthorized requests; `files_layout_visual.py` (the
  layout's pixel spec) re-verifies the refactored crumb painting; the
  Stage 0 baseline suites were re-run with unchanged results — **all
  seven recorded failures fail at the same points as §6**
  (`files_relaunch_input` at its stale first-window coordinates, never
  reaching the #287 step; `files_folder_sizes` at the app-menu toggle
  that never persists; `files_controls` at the Empty Trash step;
  `files_associations` at the picker titlebar-drag pixel assertion;
  `files_trash` at the coupled sidebar Trash right-click; `files_fixes`
  at the cancelled-move conflict scenario; `files_decoration` at its own
  harness's missing automation flag). An earlier Stage 1 summary counted
  only five because two suites had not been re-run in that batch; the
  later run re-verified both at their baseline points. A transient
  `files_thumbnails` idle-wakeup excursion was shown to be batch-run
  contention by isolated repeats on this branch and a clean base
  worktree.

Known Stage 1 limitations, for the stages that need them: the dialog
section describes the shared small-dialog footers only (Properties,
Open With, Git commit and the archive dialogs have their own geometry and
publish their controls when their tests migrate); the status bar's
playlist-source segment (tooltip region) and the Git sidebar's reason
rows publish rects but not richer state; the chooser section publishes
the fixed controls and choice rows, qualified only through its geometry
functions so far (`file_chooser.py` migration will exercise it
end-to-end); scale qualification beyond 1 follows in Stage 5 with the
rest of the two-configuration gate.

### Stage 2 record (implemented)

The strict helpers live in `tests/ui_driver.py` as a new `client_*`
section; the legacy panel methods and their documented leniency are
untouched (verified by `tests/settings_layout.py` at scales 1 and 1.5).

- Resolution: a target names a region and an identity (`"back"`,
  `{"sidebar": {"id": path}}`, `{"entry": {"name": ...}}`, `{"menu":
  "rename"}`, `{"dialog": "cancel"}`, `{"player": "play"}`, `{"crumb":
  index}`, `{"playlist": {...}}`, `{"chooser"/"status"/"terminal": id}`).
  Zero matches, several matches, a disabled or clipped target are errors
  that list what was present or what matched; window resolution is
  equally strict (`client_window` refuses ambiguity with a bounded
  wait for mapping).
- Freshness: interactions always re-read the snapshot; nothing caches a
  rect across interactions, and there is no coordinate fallback anywhere
  in the new API (the legacy `fallback_simulated` path exists only in the
  untouched legacy methods).
- Obscuring: every resolved point is verified through `hit_test` to
  belong to the intended window before any button goes down; an occluded
  point names the occluder.
- Reveal: an entry outside the described window is located by bounded
  explicit-range queries and scrolled into view with real wheel input;
  the wheel's direction is learned from the listing's motion (never
  assumed — this surface scrolls toward its end on positive dy), a stall
  at a clamped edge flips once, and no progress is an error.
- Waits: `wait_client` is a deadline-bounded poll of fresh snapshots; a
  window that closes or stops answering during the wait fails fast with
  a diagnostic instead of spinning to the deadline.
- Input: every interaction goes through the real compositor paths
  (`move_cursor`, `pointer_button`, `drag`, `scroll`, `key`).
- Qualification: `tests/ui_semantic_helpers.py` — 14 sections covering
  positive interactions, missing/unknown/malformed/ambiguous/disabled/
  not-visible/obscured refusals, scroll-reveal in a 2000-entry folder,
  semantic drags (a dropped file appears as a pin), transport failures
  (a non-publishing application, a frozen client timing out), window
  destruction mid-interaction and mid-wait, bounded-wait timing, and the
  legacy helpers working beside the new ones.

Two qualification findings worth keeping: Files' `single_click_open`
defaults to on (a bare file-row click opens; Ctrl+click selects), and
bookmarks are locked by default (a locked Places silently refuses pin
drops — unlock through the `bookmark_lock` target first). Both were
handled as real application semantics, not test bugs.

### Stage 3 record (implemented)

The audio and relaunch pilots are migrated: `tests/files_audio.py` and
`tests/files_relaunch_input.py` drive every pointer interaction through
UIDriver's strict `client_*` helpers — no fixed window-local coordinates
remain in either script — with playback, navigation and process state
observed through MPRIS, fresh snapshots and the compositor's window list.

Qualifying the pilots exposed and fixed three Stage 1 snapshot defects,
all of the class this migration exists to remove — published bounds that
did not match what input does:

- **Split-button bodies included their chevron zones.** The `list` and
  `search` toolbar rects covered the chevron ends that open the View and
  search-scope menus instead of the body's own action, so a centre click
  on `list` opened the details menu. The bodies now publish without their
  chevrons (`header.chevron_w`), the chevrons stay their own targets, and
  the toolbar hit-agreement test pins the split.
- **A scrolled queue published the wrong rows.** `buildPlaylist`
  described queue entries `0..rows` at the visible row positions while
  `rowAt` resolves a click there to `playlist_first + visible`: a scrolled
  queue's identity and rect were both wrong. Rows now publish
  `playlist_first + visible` at `rowRect(area, visible)`, exactly what
  `rowAt` reads back.
- **The row play overlay was not published at all.** The overlay
  (`app_audio.buttonRect`, the only hit function for it) is the pilot's
  primary activation target, so the snapshot gained an `audio_buttons`
  region: one `{name, path, rect, visible}` per audio row the entry
  window already describes, identity the entry's own. `buttonRect` is
  public (`App.audioButtonRect`) and `app_snapshot_tests.zig` keeps the
  rects honest against `audioButtonHit` in grid and list.

UIDriver gained two regions: `{"audio_button": {"name": ...}}` (the
snapshot's `audio_buttons`) and `{"playlist_close": "close"}` (the queue's
close rect — the cursor-probe search the old script did). The wire change
(`ui/client_inspection.zig`'s `AudioButton`, `Snapshot.audio_buttons`)
flows through the shared strict parse; the two `ClientTree` serializer
baselines in `src/ipc_serializers.jsonl` were updated with it.

Pilot decisions worth keeping:

- The seek slider's release is grab-based (`app_buttons` consults
  `app_audio_bar.release` first), so the old "drag the thumb outside its
  gutter" step is now a semantic drag from `{"player": "slider"}` to
  `{"player": "playlist"}`: the release over the toggle still seeks, which
  is itself the behaviour under test.
- Disabled Previous/Next are asserted from the snapshot's `enabled` gate
  (the same value the hit test consults) plus the strict refusal; the old
  cursor-shape probes are superseded by target resolution. One
  deliberate raw probe remains: a real click at the disabled Previous's
  own resolved rect must not seek — the strict helper refuses disabled
  targets, so the probe bypasses it on purpose.
- The queue's status-bar source segment is a tooltip region, not an
  actionable control; it is deliberately absent from the snapshot, and
  the old hover/cursor assertion over it belongs to the layout pixel
  qualification (no semantic target can express "this region is not
  clickable").
- The eased sidebar width needs a settle barrier after resizes: the
  pilots wait for the client's own geometry (the viewport edge) to stop
  moving, bounded, instead of the old fixed sleeps.

`fix/files-relaunch-input` reconciliation: the coordinate realignments
(`GRID_PLAY 503,98`, the list-row constants) are superseded by identity
resolution; the Alt+Up keyboard probe is promoted to a real assertion
(keyboard navigation with an observed folder change); the
original-process-exit diagnostic became a hard verification
(`files.poll()`); the Wayland tracing and the
`--check/--trace-relaunch-input` flags are dropped now that stronger
behavioural assertions exist. That branch is untouched and its commits
remain for the owner to retire.

#287 disposition, on evidence: with targets resolved by identity the
relaunched window takes mouse-driven selection and navigation (Ctrl+click
selection, toolbar Up, the Music place row), keyboard navigation (Alt+Up,
Down+Enter) and audio activation (double click plays `song.wav`), after
the original process exited and a fresh process mapped a new window. The
"input-dead relaunch" was stale test coordinates, not a compositor
defect; `files_relaunch_input.py` is now the passing regression guard for
exactly that scenario. The issue's closure is the owner's decision — this
branch supplies the evidence.

Stage 3 qualification (Debug build, headless GLES2, scale 1):
`zig build test` 924 passed / 2 skipped / 0 failed (including the new
audio-button and split-body hit-agreement suites and the updated
serializer baselines); `zig build test-files-audio` passes;
`python3 tests/files_relaunch_input.py <fixture>` passes at 960×540 and
at `--width 760 --height 520`, six behavioural PASS lines each;
`tests/files_client_inspection.py` with the fixture and
`tests/ui_semantic_helpers.py` re-verified unchanged. The audio suite
itself spans four layout configurations (960, 1200, 560 and 460 px
widths) in one run. ReleaseSafe qualification stays deferred to Stage 5
with the rest of the final gate.

### Stage 4 record

#### Batch A — trash and folder sizes

- `files_folder_sizes.py`: the client-side app menu opens through the
  compositor widget tree's named `tab_leading` button and its rows are
  chosen by action id (`{"menu": "auto_sizes"}`). This reconciles the
  baseline failure: the old `client+(90,+152)` row offset landed on the
  wrong row, so `files_auto_folder_sizes` never persisted. The suite now
  passes.
- `files_trash.py`: the one coupled interaction (the sidebar Trash row's
  right-click and its place menu) is semantic
  (`{"sidebar": {"kind": "builtin", "id": "Trash"}}` then
  `{"menu": "properties"}`), the delete and Empty Trash confirmations
  are waited on by dialog kind, and the listing-refresh sleeps became
  bounded snapshot waits. Two findings:
  - The suite's `MENU = 127` was a dead keycode (KEY_COMPOSE; the Menu
    key is not in the compositor's keymap) — its context menus never
    opened, which is what the baseline failure at "Restore did not put
    a.txt back" actually was. The keyboard menu is Shift+F10
    (`files_browser.py`'s channel); with it the whole flow passes.
  - **Product finding for the owner (one guard left failing on
    purpose):** Empty Trash is native on Linux since #198
    (`rediwm_trash_empty` removes each item with its pinned metadata
    and the size cache), but the Linux branch skips the
    `trash.sweepOrphans` step the non-Linux gio path runs —
    `sweepOrphans` has exactly one production caller, the non-Linux
    branch of `io_deletion.emptyTrash`. Orphaned metadata (the
    fixture's `ghost.txt.trashinfo`) therefore survives Empty Trash on
    Linux, while the area note and the FreeBSD path say no metadata
    outlives its item. The suite asserts the documented contract at
    exactly that point, with a message naming the divergence, and
    fails there until the owner decides: restore the sweep or bless
    the divergence. Nothing was patched on this branch.

#### Batch B — the small one-target scripts

- `files_torrent_browse.py`: the New toolbar button and its torrent row
  are resolved by identity (`"new"`, then `{"menu": "torrent"}`).
  Qualified through `zig build test-files-torrents` (the full loopback
  helper run, which the Stage 0 baseline had not covered): both the
  helper protocol suite and the browse suite pass.
- `files_drag_dodge.py`: the drag's start point is the first entry's
  snapshot rect (the camera transform, drag path and dodge probes stay
  spatial — they are the suite's subject). All three automated scenarios
  pass (the Brave variant stays outside the automated baseline).
- `files_layout_visual.py`: the one coupled prerequisite (the play
  overlay) resolves through the snapshot's `audio_buttons`; the layout
  probe regions stay coordinate probes by design. Passes with the audio
  fixture (six review shots).
- `files_chrome.py`: the five header-offset clicks became `up`, `back`,
  the `list` body (its chevron is the Git View menu's own target) and
  `sort` hover+click, all by identity; the chrome around them keeps the
  compositor widget tree. Passes.

#### Batch C — files_fixes.py

The path-field caret click resolves against the published
`location_field` rect (a left-end fraction places the caret at the
text's start), the Home crumb by path, the empty space between the last
crumb and the embedded search control from published geometry, the sort
menu rows by action id (`size_asc`, `size`, `type`, `modified_asc`),
the short sidebar's Projects row through bounded scroll-reveal, and the
conflict dialog is waited on by kind instead of sleeps. Three stale
contracts were reconciled:

- **The conflict-cancel remainder guard (the recorded baseline failure)
  is a product finding, left failing on purpose.** The pre-S3b contract
  republished the cut remainder after a cancelled conflict; the
  service-jobs refactor (`2e95b09a`) drops moved sources only from
  completed records (`app_transfers.zig`), so the cancelled move leaves
  the already-moved entry on the cut clipboard — and the second paste is
  then refused wholesale (a stale source), making the suite's Skip step
  unreachable from a cancelled move. The assertion keeps the documented
  contract with a message naming the divergence; the owner decides.
- The conflict accelerator is Alt-only now (`app_tests.zig` pins
  bare-S as dead): the suite's bare `S` became Alt+S.
- The `state/rediwm/files-view` byte assertion predates the
  folder-views store: persistence is now observed through the relaunched
  window applying source's remembered sort on navigation.

Qualification: a local variant with the one guard demoted passes the
whole suite at scale 1 ("Files fixes passed at 1x"); the committed suite
fails only at the recorded guard. The suite's spatial probes (hover/
damage motion sweep, CSD edges) stay coordinate-based by design.

### Coordination and migration notes

- **Stage 3 pilots** (`files_audio`, `files_relaunch_input`) are migrated
  (see the Stage 3 record above). The overlapping investigation branch
  `fix/files-relaunch-input` (4 commits: realigned grid targets,
  `--check-relaunch-input`/`--trace-relaunch-input` diagnostics, relaunch
  row constants) is reconciled and untouched: every one of its assertions
  survives as a stronger semantic equivalent, and the branch itself
  remains for the owner to retire.
- **Stage 4 seams**: the seven `files_controls.py` helpers, the
  `(250,130)` first-entry idiom, the `(70, place_y(row))` sidebar idiom, the
  `files_drag.py` drag origins, `files_terminal.py`'s focus-routing clicks,
  `files_fixes.py`'s sort/menu rows — migrate helper-first, call sites
  follow. `NEW_X` is dead; do not trust it. The Zig pin
  (`app_sidebar_tests.zig:803-834`) moves with the geometry it pins.
- **Stays coordinate-based** (documented exceptions per the plan): all of
  `files_layout_visual.py`'s probe regions and its chevron/segment clicks,
  `files_decoration.py` entirely, `files_drag.py`'s rubber-band/dwell/
  drop-zone/insertion-line cases, `files_drag_dodge.py`'s overlap and strip
  probes, `files_controls.py --single-click-only` hit-zone family, divider
  and column-resize drags, `files_terminal.py`'s divider drag,
  `files_fixes.py`'s hover/damage motion sweep and CSD edge probes.
- **Semantic channel alternatives while Stage 1 lands**: keyboard driving
  (the `files_browser.py` pattern) is already sufficient for several
  scenarios; the migration may prefer it where pointer behavior is not
  itself the target, but pointer-dependent behavior (audio controls,
  drag-and-drop, hover) requires the snapshot.
- **Baseline failures are the reference**: after each migration batch, the
  suite must do at least as much as this table records — no green-by-
  deletion, no weakened assertions.

#### Qualification refresh after #363 and #364

- Pull in master’s native notifications and cut-remainder fix. The
  combined clipboard regression now waits on the actual conflict dialog
  by semantic identity for both Cancel and Skip, and still checks the
  exact GNOME cut MIME, the file that moved, the source that stayed,
  and the unchanged destination. The separate `--cut-remainder-only`
  entry point exercises the same scenario.
- Keep the current per-backend Trash contract explicit. Linux removes
  the matched payload/metadata and invalidates the size cache without
  touching unrelated metadata. The non-Linux GIO path removes orphan
  metadata; its fake GIO deletes only the scratch fixture payload.
  Preserve the Cancel and before-confirmation assertions on both paths.
- The older qualification notes above describe their original
  revisions. The updated head still needs the native GLES2 and Vulkan
  matrix; syntax checks alone do not establish a passing result.
