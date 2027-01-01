# Source map

Where things live, to find code without reading whole directories. Rules are
in the root [AGENTS.md](../../AGENTS.md) and the `AGENTS.md` beside the code;
tests are in [TESTING.md](../../TESTING.md).

## Finding a function

A type split across files keeps its fields, `init`/`deinit` and one alias
line per method (`pub const paint = dock_paint.paint;`). When `self.paint()`
leads to such a line, the body is in the file that alias names, imported a few
lines above it. Group files are `host_*.zig` beside the host (`files/app_*.zig`)
or a lowercase directory named after a TitleCase host (`Dock.zig` → `dock/`).
`rg 'fn name\('` finds any body directly.

The scene pass lives in `src/scene_pass*.c`, its Vulkan device and frame
management in `src/vk/`, and shared shader programs in `src/shaders/`.
Renderer selection happens in `src/server/renderer.zig`. The opt-in
implementations live in `src/gles/` and `src/vk/`. Both share render-node
selection and DMA-BUF allocation in `src/render_device.c`. IPC traversal of
shared widget state lives in `src/ipc/widget_tree.zig`.

## Split files

The rules for splitting are in the root [AGENTS.md](../../AGENTS.md).

The native desktop host in `native_desktop.zig` owns the application, services
and lifecycle. Its callback groups are in `native_desktop_*.zig`.
Native KMS overlay probes (`native_kms_overlay_probe.zig`) and live overlay
state (`native_kms_overlay.zig`) share plane operations in `native_kms_plane.zig`.
`native_kms_promotion.zig` prepares and submits live overlay frames.
KMS timing state and submission events live in `native_kms_timing.zig`.
`native_kms_presentation.zig` accounts for page flips and scheduling evidence.
`native_kms_report.zig` formats the measurements.
The native taskbar host in `taskbar/native.zig` keeps the model and frame step.
Layout, painting, input and inspection live in `taskbar/native_bar_*.zig`,
with the integration tests in `taskbar/native_tests.zig`.
rediwm-settings talks to the native desktop through `ipc/native_server.zig`
(the socket) and `native_settings.zig` (state and actions, types shared with
wlroots). `native_config_reload.zig` follows the config file, and
`native_output_change.zig` tries, saves and rolls back display changes.

Large types are spread over sibling files by concern. A TitleCase host keeps
its methods in a lowercase directory: `Toplevel.zig` (`toplevel/`),
`Input.zig` (`input/`), `Taskbar.zig` (`taskbar/`), `Server.zig` (`server/`),
`Output.zig` (`output/`), `World.zig` (`world/`), `Dock.zig` (`dock/`),
`Keyboard.zig` (`keyboard/`). Other hosts keep them beside them under a
prefix: `files/app.zig`, `pdf/app.zig`, `desktop/app.zig`, `images/app.zig`,
`editor/app.zig`, `theme_editor/app.zig` (`app_*.zig`); `files/Client.zig` and the `Client` in
`editor/main.zig` and `pdf/main.zig` (`client_*.zig`); the `Desktop` in
`desktop/embedded.zig` (`embedded_tiles.zig`, `embedded_wallpaper.zig`,
`embedded_properties.zig`, `embedded_notes.zig`), its worker
(`desktop/watcher.zig` and `desktop/watcher_commands.zig`);
`control_center/ControlCenter.zig` (`tree`, `keys`, `relayout`, `paint.zig`);
`start_menu/StartMenu.zig` (`menu_*.zig`); `dm/daemon.zig` (`daemon_workers.zig`);
`session/lock.zig`, `power.zig`
(`lock_*`, `power_*.zig`); `systemd.zig` (`systemd/`); `network/manager.zig`,
`dbus/connection.zig`, `ipc/wait.zig`, `ui/input.zig` (`<name>_*.zig`).
`ipc/protocol_*.zig`, `ipc/handlers_*.zig`,
`config/loader_*.zig`, `control_center/sections/appearance_*.zig`,
`display_*.zig`, `printers_*.zig` and `msg/msg_*.zig`, `ui/paint_*.zig`, `ui/text_*.zig`,
`ui/theme_*.zig`, `ui/anim_*.zig`, `chrome_paint.zig` re-export their public
declarations from the original file. `handleRequest`/`handleAction` dispatch
groups of tags to `handlers_*.zig`, each a `switch` with `else => unreachable`.
`build.zig` keeps the options and shared modules; programs, data, session
binaries and test steps are in `build/` and run in the order `build()` calls
them.

C splits keep the public header and the file's lifecycle in the original
(`projection.c`, `scene_output.c`, `scene_pass.c`), with the parts
(`projection_*.c`, …) sharing a private `*_internal.h`: the structs, and small
per-item helpers as `static inline` (no LTO, so a file boundary must not cost
them inlining); other shared functions lose `static` and take the file's
prefix. `build/support.zig` lists the parts, and fixtures that `#include` a .c
include every part (`projection_test.c`); their cases are `*_test_*.c` files
included into the same unit. The transfers helper is
`torrent_helper_main.zig` with `files/torrent/*.zig` around `helper.zig`; it
reaches libtorrent only through `files/torrent/bridge.h`.

## Programs

| Binary | Root | Code |
|---|---|---|
| `rediwm` | `src/main.zig` | the compositor; everything below unless listed |
| `rediwm-msg` | `src/msg/main.zig` | `msg_parse` (arguments), `msg_request` (request line), `msg_reply` (output) |
| `rediwm-files` | `src/files_main.zig` | `files/`: `App` in `app.zig` + `app_*.zig`, its window in `Client.zig` + `client_*.zig`; `files/terminal/` (PTY drawer, `rediwm-files-terminal`, `files-bash.so`; the engine and `paint.zig` are shared with RediTerm), `torrent_helper_main.zig` + `files/torrent/` (`rediwm-transfers`) |
| `rediwm-fonts` | `src/fonts_main.zig` | `fonts/app.zig` owns both specimens, `fonts/catalog.zig` enumerates and installs faces, and `fonts/preview.c` shapes and draws a specific face. |
| `rediwm-images` | `src/images_main.zig` | `images/` (`app.zig` + `app_*.zig`) |
| `rediwm-editor` | `src/editor_main.zig` | `editor/` (`app.zig` + `app_*.zig`, window in `main.zig` + `client_*.zig`) |
| `rediwm-pdf` | `src/pdf_main.zig` | `pdf/` (sandboxed; window in `main.zig` + `client_*.zig`) |
| `rediwm-player` | `src/player_native_main.zig` | `player/`: Zig runtime, controller, queue, directory watcher and native MPRIS; narrow miniaudio C adapter in `engine.c`; Files uses `files/player_link.zig` and `files/app_audio.zig` |
| `rediwm-video` | `src/video_main.zig` | `video/`: video player on FFmpeg (`c_av`, `src/c/av.h`); workers `pipeline.zig` and `decode.zig`, audio `audio.zig` and `audio_out.c`, VAAPI export `hw.zig`, presentation `player.zig`, `buffers.zig` and `software.zig`; build in `build/video.zig` |
| `rediwm-settings` | `src/settings_main.zig` | Settings and the first-run welcome: `control_center/` (`AGENTS.md` there) in the app kit's window |
| `rediwm-monitor` | `src/system_monitor_main.zig` | `system_monitor/` |
| `rediwm-logs` | `src/logs_main.zig` | `logs/` (app-kit form in `utility.zig`) |
| `rediwm-calculator` | `src/calculator_main.zig` | `calculator/` (window from `app_kit/window.zig`) |
| `rediwm-widget-factory` | `src/widget_factory_main.zig` | `widget_factory/` (every control in every state; `gallery.zig` + `pages.zig` reusable by a theme editor) |
| `rediwm-theme-editor` | `src/theme_editor_main.zig` | `theme_editor/` (theme packs: `draft`, `material`, `items`, `panel`, `toml_view` depend only on `ui`; `packs` and `preview_session` add `config`/`platform`) |
| `rediwm-drop` | `src/drop_main.zig` | `drop/app.zig` and `drop/view.zig` use `utility.zig` on the app kit. Discovery and queue state live in `drop/transport.zig`, the native transfer and phone endpoints in `drop/` and the Files chooser client in `files/chooser_client.zig`. |
| `rediwm-clock` | `src/clock_main.zig` | `clock/` (app kit window, `world.zig`, `timezone.zig`, `stopwatch.zig` and the session alarm and timer owner in `alert_service.zig`) |
| `rediwm-flow` | `src/flow_main.zig` | `flow/` with `editor.zig` and `library.zig` for views, `draft.zig`, `rules.zig`, `conditions.zig`, `watch.zig` for events, `schedule.zig` for deadlines, `actions.zig` for execution and `history.zig` for run records |
| `rediwm-terminal` | `src/rediterm_main.zig` | RediTerm: `rediterm/` (`app.zig`, `input.zig`) in the app kit's window, on the Files terminal engine (`files/terminal/`: `engine.c`, `paint.zig`) and its `rediwm-files-terminal` helper |
| `rediwm-share-picker` | `src/share_picker_main.zig` | `share_picker/` |
| `rediwm-session` | `src/session_main.zig` | login supervisor (`session/supervisor.zig`, `publication.zig`) |
| `rediwm-dm` | `src/dm/main.zig` | display manager, runs as root (`dm/AGENTS.md`) |
| `rediwm-accounts-helper` | `src/accounts_helper/main.zig` | root account helper (`accounts_helper/AGENTS.md`) |
| `rediwm-firewall-helper` | `src/firewall_main.zig` | root firewall helper (`firewall_helper/`, `firewall/AGENTS.md`); Settings uses `control_center/sections/firewall_client.zig` |
| `rediwm-theme` | `src/theme_main.zig` | theme archive helper (`theme_helper/`) |
| `rediwm-keys` | `src/keys_main.zig` | unprivileged SSH metadata and operations (`keys/`, `keys_helper.zig`); Settings uses `keys/client.zig` |
| `rediwm-cups` | `src/cups_main.zig` | the only libcups user: unprivileged CUPS administration when cups-pk-helper is absent (`printing/direct.c`, protocol in `printing/direct_protocol.zig`, client `printing/direct.zig`; `build/printing.zig`) |

`build.zig` holds the options, the shared modules, the compositor and
`rediwm-msg`; `build/` the rest: `apps.zig` (the programs above), `data.zig`
(installed data), `session.zig`, `tests.zig` (every `test*` step),
`protocols.zig` (generated Wayland bindings), `support.zig` (helpers) and
`context.zig` (what they share).

## Shared modules

The public [key_file module](../key-file.md) in `src/key_file/` handles INI
edits, desktop entries, localized fields, escaped lists and MIME associations.

No compositor imports (`build.zig` enforces the direction): `ui` (`src/ui/`:
widgets, layout, text, theme, animation), `config` (`src/config/`: parsing and
saving `config.toml`), `dbus`, `i18n`, `memory` and `protocol`
(`src/ipc/protocol.zig`, the IPC wire format shared with `rediwm-msg`). Also
`keys` (`src/keys/mod.zig`: public identity model, bounded key metadata parsers,
inventory and operation protocol; parsers run in `rediwm-keys`), `firewall`
(`src/firewall/mod.zig`: the firewall model, helper protocol, validation, and
the parsers and renderers for ufw, firewalld, nftables and pf) and
`platform` (`src/platform/`, std only): child-process handles, directory
watching, the program's own path, system helper lookup (`tool.zig`) and
syscall filters (`seccomp.zig`), the
seam for other operating systems. `src/diff/` (std only, `zig build
test-diff`) is the text diff engine for Files' Git View and the editor:
`lines.zig` (line hunks), `myers.zig` (the core), `slide.zig` (Git's hunk
placement), `words.zig` (changed words in a line), `unified.zig` (context
groups and the unified format).

## Compositor

| Host | Methods | What |
|---|---|---|
| `Server.zig` | `server/` | startup and teardown, outputs, frames, wakeups, wallpaper |
| `World.zig` | `world/` | window list, focus, the camera, zoom, pan and pinch; `overview.zig` owns the temporary spread, `overview_cards.zig` its live presentation, `desktop_model/overview.zig` its grid and magnification |
| `Toplevel.zig` | `toplevel/` | a window; `xdg.zig`, `xwayland_surface.zig` adapt the protocols |
| `Output.zig` | `output/` | one monitor: frames, layout, modes, panels, wallpaper |
| `Input.zig` | `input/` | seat, pointer, gestures, drags (`input/AGENTS.md`) |
| `Keyboard.zig` | `keyboard/` | `process.zig`: the key pipeline (lock, switcher, panels, bindings, clients); `shell.zig`: keys for compositor panels |
| `Taskbar.zig` | `taskbar/` | the taskbar; value types in `taskbar/types.zig` |
| `Dock.zig` | `dock/` | the dock ([dock notes](dock.md)) |

Also in `src/`: `Shell.zig` (xdg-shell and decorations), `TitlebarTabs.zig` (client-published
titlebar tabs, `protocol/rediwm-titlebar-tabs-v1.xml`), `Popup.zig`,
`LayerSurface.zig`, `Xwayland.zig` (+ `xwayland_*.zig`), `Switcher.zig`
(Alt+Tab), `workspaces.zig`, `snap.zig`, `auto_tiling.zig` (workspace reflow),
`scroll_layout.zig` and `scroll_layout_geometry.zig` (strip geometry),
`scroll_tiling.zig` (focus and placement),
`scroll_motion.zig` (swipes, two-finger and drag-edge scrolling of a strip),
`window_visibility.zig` (whether a window or its owner is shown),
`app_key.zig` and `app_float.zig` (per-app floating choices stored as
keyed hashes of app IDs),
`fifo.zig` (wp_fifo_v1 barriers, `docs/plans/fifo.md`).

**Rendering** (read [rendering details](rendering.md) first): own scene nodes
`node.zig`/`node.c`, client surfaces `node_surface.c` (+ `node_subsurface_tree.c`,
`node_xdg_shell.c`); `projection.zig`/`.c` (geometry and damage; parts
`projection_props`, `_resolve`, `_present`, `_pass`, `_pick.c`);
`scene_output.zig`/`.c` (+ `_collect`, `_effects`, `_draw.c`), `scene_pass.c`
(+ `_draw`, `_backdrop.c`), `scene_damage.c`, `scene_outputs.zig`/`.c` (the
output pass); `glass.zig`/`.c`; `chrome.zig`
(+ `chrome_paint.zig`, `chrome_tabs.zig`) for window frames; `panel_buffer`,
`panel_paint` and `panel_present.zig` for compositor-drawn panels;
`camera.zig`, `geometry.zig`, `color.zig`. Optional movement effects use
`effects/ribbon.zig` (shared effect mesh), `effects/border.zig` (frame halo),
`effects/window_move.zig` (move glow and movement/resize lifecycle), `effects/laser.zig` and `effects/laser_scene.zig` (laser projection of
popups, Start and taskbar previews; previews in `taskbar/preview.zig`),
`effects/popup_material.zig` and `effects/material_scene.zig` (shader
backgrounds behind popup and Start controls),
`effects/window_resize.zig`
and `effects/resize_mesh.zig` (filled resize membranes), `effects/resize_outline.zig`
(elastic perimeter), `effects/resize_follow.zig`
(bounded size lag), `effects/window_minimize.zig`
and `effects/minimize_mesh.zig` (minimize snapshots and deformation),
`scene_output_snapshot.c` (shaped window capture), `ribbon.c` (scene nodes), `scene_pass_ribbon.c` and
`scene_output_ribbon.c` (drawing), and `config/effects.zig` (presets).

## Compositor-drawn UI

* **Start menu** (`start_menu/`): `panel.zig` re-exports `StartMenu`
  (`StartMenu.zig` + `menu_*.zig`); the app catalog is `applications.zig`
  with `key_file/desktop.zig` and `scan.zig`; `launch.zig`, `search.zig`.
  The start menu and the centered launcher (`Mode.launcher`: wider, 6 tile
  columns, All two by two) are one tree, built by `menu_view.zig`, which
  knows nothing of the compositor and is painted off screen by
  `menu_view_tests.zig` (`zig build test-start-menu-view`,
  `REDIWM_START_MENU_PREVIEW=<dir>` keeps the pictures). `menu_start.zig`
  feeds it pins, recents (`history.zig`) and open windows; `menu_list.zig`
  the list, whose rows are apps, windows found by title and WM commands
  (`menu_commands.zig`, the Shortcuts catalog; `>` lists only them).
  Opening a running app shows its windows and actions
  (`menu_view_windows.zig`, fed by `menu_windows.zig`); `refreshTaskbars`
  tells the open menu when windows change.
* **Clipboard history** is opt-in and uses the centered menu host in clipboard mode.
  `clipboard_history.zig` watches seat selections with `clipboard.zig`'s
  asynchronous reader and builds PNG previews off-thread.
  `start_menu/menu_clipboard.zig` owns input and `clipboard_view.zig` the
  shared widget tree. Keep queries outside the launcher model and exclude
  this tree from IPC inspection.
* **Settings** (`control_center/`, `AGENTS.md` there) is a separate program. The
  compositor opens it with `session/settings_app.zig` and answers it in
  `ipc/settings_state.zig` (types in `ipc/protocol_settings.zig`). Its window is
  `ControlCenter.zig` (+ `tree`, `keys`, `relayout`, `paint.zig`); `panel.zig`
  has shared helpers; one `sections/*.zig` per page, the big ones split into
  `appearance_*.zig`, `display_*.zig`, `printers_*.zig` and `network_*.zig` (the Firewall card
  and sub-view are `firewall*.zig`, shown from the Network page).
* **Session** (`session/`, `AGENTS.md` there): `lock.zig` (+ `lock_account`,
  `lock_events`, `lock_input`, `lock_view.zig`), `greeter.zig`, `idle.zig`,
  `power.zig` (+ `power_*.zig`), `login_manager.zig` (`login_manager/`: service
  logind/ConsoleKit2 protocol shared with the supervisor and polkit), portals (`settings_portal.zig`,
  `file_chooser.zig`), services.
* The desktop (`desktop/`, hosted by `embedded.zig`) draws icons on tiles and sticky
  notes in retained buffers (`notes.zig`, `note_input.zig`, `note_card.zig`,
  `embedded_notes.zig`). Its worker saves the cards through `note_store.zig`.
* Other panels include `power_menu.zig`, `osd.zig`,
  `calendar.zig`, `battery_popup.zig`, `network/popup.zig`, `mini_map.zig`,
  `notifications/`, `tray.zig`, `polkit/` (authentication agent).

## Services and system clients

* **IPC** (`ipc/`): `server.zig` (socket and admission), `protocol*.zig`
  (wire format), `handlers.zig` (checks and dispatch) with
  `handlers_state`/`inspect` (queries) and `handlers_input`/`windows`/`frames`
  (actions), `wait.zig` (+ `wait_conditions.zig`, `wait_replies.zig`),
  `commands.zig` (the command table). The IPC is also the test harness.
* **D-Bus** (`dbus/`): `connection.zig` (+ `connection_calls.zig`,
  `connection_io.zig`), `wire.zig`.
* `network/manager.zig` (+ `manager_*.zig`, NetworkManager), `bluetooth.zig`,
  `audio/` (event sounds: `sound_catalog.zig` lookup, `sound_policy.zig` when,
  `event_sounds.zig` playback, `sounds.zig` and `native_sounds.zig` hosts),
  `printing/` (CUPS, `AGENTS.md` there), `systemd.zig`
  (+ `systemd/`), `brightness.zig`, `power_profiles.zig`.
* **Configuration**: `config/` reads and writes it (`loader.zig` +
  `loader_parse`/`fields`/`edit`/`compare.zig`); `config_runtime/` applies it
  to a running compositor.

## Tests

`zig build test` builds one test binary per root: `src/ui_tests.zig` (the
compositor's code), `ipc_tests.zig`, `files_tests.zig`, `editor_tests.zig`,
`images_tests.zig`, `pdf_tests.zig` and the shared modules. Other
`*_tests.zig` files sit beside their code and are reached through
`test { _ = @import(...); }` blocks; C fixtures are `src/*_test.c` (cases in
`*_test_*.c`); integration suites are `tests/*.py`. Splitting tools are in
`tools/split/`.

Power preferences: `config/power.zig` parses source profiles;
`session/power_policy.zig` owns shared battery state and source actions;
`control_center/sections/power.zig` owns Settings controls.
`platform/power_supply.zig` receives uevents, `platform/charge_limit.zig` handles
optional firmware thresholds. Server construction/destruction are in
`server/setup.zig` and `server/teardown.zig`.
