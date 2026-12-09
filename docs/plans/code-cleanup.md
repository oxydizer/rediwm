# Code cleanup plan

**Status:** steps A to H done, and the three `c.zig` forwarders removed. The
tables below describe `master` at `90348233` (2026-12-04), before any step.

## Goals

1. Remove duplicated code.
2. Use names that say what a thing is.
3. No files that only hold a line or two.
4. One library of UI widgets, used everywhere.

Behaviour should not change, except where a step says it will.

This replaces the ordering in an earlier maintainability audit, which ranked
findings by how costly the code is to misunderstand. Its findings that serve
these goals are folded in below.

## Where things stand

| Goal | State | Size of the job |
| --- | --- | --- |
| Duplication | About 4% of non-test source sits in a repeated block | Large, mostly the standalone apps |
| Names | About 10% of local declarations have an unexplained 1–2 letter name | Medium, file by file |
| Near-empty files | About 7 files can go | Small |
| Widget library | It exists and the basic controls mostly use it | Medium: a few missing widgets |

## 1. Duplication

About 12,700 of 300,000 non-test lines are part of a repeated run of roughly
6–9 lines or more. 55 groups of functions have identical bodies, and 16 more
differ only in names.

**Standalone apps (the biggest part).** `app_kit.window.run` is the shared
Wayland window host, but only Calculator and RediTerm use it. Images, System
Monitor, the share picker, Editor, PDF, Files and Video each have their own.
`images/main.zig` and `system_monitor/client.zig` share about 590 lines.

| Copied function | Copies |
| --- | --- |
| `edgeAt` (which resize edge the pointer is on) | 6 |
| `setCursor` | 6 |
| `cursorNameForEdge`, `removeEnteredOutput` | 5 each |
| `seatEvent`, `acquireBuffer`, `xdgSurfaceEvent` | 4 each |

**Small helpers.**

| What | Where |
| --- | --- |
| "Monotonic time now" (ms, µs or ns) | about 30 private functions |
| Rounded-rectangle Cairo path | `desktop/app_draw`, `files/app_draw`, `images/app`, `ui/cairo`, `ui/context_menu`, `editor/client_render`, `system_monitor/app_table` |
| Little-endian integer read and write | `files/io_copy`, `io_finalize`, `io_operation_executor` |
| `completion`, `syncDescriptor` | three each in `files/io_*` |
| `findOutputByName`, `findToplevelById` | `Server.zig` and `ipc/handlers_data.zig` |
| `next`/`prev`/number layout argument | twice in `ipc/protocol_params`, twice in `msg/msg_parse` |
| `lerpArgb`, `unpack` | `ImageBuffer.zig` and `icon_cache.zig` |
| Two near-identical caches | within `pdf/cache.zig` |

## 2. Names

About 6,200 of 63,000 local declarations and captures use a one or two letter
name, not counting the usual loop, coordinate and colour names.

Worst files: `msg/msg_reply.zig` (153), `ipc/protocol_params.zig` (94),
`msg/msg_request.zig` (86), `ipc/protocol_stringify.zig` (75),
`ipc/wait_conditions.zig` (50).

Some of the commonest look like deliberate project conventions: `a` for an
allocator, `cc` for the control center, `sn` for the scene node module, `wl`,
`ev`. Renaming those would be a lot of churn for little gain, so agree the
allowed list first (decision 1).

Also in this goal, from the audit:

* Positional test names (`a`–`d`, `p`–`t`, `a1`) in
  `world/overview_layout_tests.zig` and `files/io_manager_tests.zig`.
* `battery_consumed` and `tray_consumed` in keyboard handling also cover the
  Wi-Fi, Transfers and window-menu popups.
* Unnamed numbers: the Files poll slots (`files/client_lifecycle.zig`) and the
  renderer's program bits (`scene_pass*.c`).

## 3. Near-empty files

Only 17 files have five lines of code or fewer, and most are needed: C header
roots in `src/c/`, build roots, test roots, wlroots bindings and the miniaudio
implementation unit.

These can go:

| File | Why it can go |
| --- | --- |
| `taskbar/c_time.zig` | only re-exports `@import("c")` |
| `printing/native.zig` | the same |
| `desktop/dotdesktop.zig` | only re-exports the start menu's parser |
| `start_menu/mod.zig` | nothing imports it |
| `files/c.zig`, `desktop/c.zig`, `share_picker/c.zig` | only re-export `c_gfx`, left over from `@cImport` (decision 3) |

Related dead code: 30 unused constants and imports at the top of
`start_menu/panel.zig`, and the two unused wake-FD accessors in
`files/io_runtime.zig`.

## 4. Widget library

The library is `src/ui/widgets/` (24 modules: button, field, checkbox, toggle,
slider, select, dialog, scrollbar and so on), plus `ui/context_menu.zig`,
`ui/tab_strip.zig` and `ui/text_area.zig`. Most screens that look hand-painted
are thin wrappers over these. The job is finishing it, not starting it.

Still drawn separately by each owner:

| Missing or unused | Drawn by |
| --- | --- |
| List or table row (only the hover outline is shared) | Files sidebar and item views, System Monitor table, Transfers popup |
| Tooltip | dock, Files |
| Menu | the tray draws its own instead of the shared context menu |

Each new widget follows the rule already used: a model, a painter with no
state, and a widget-tree adapter, so both the compositor's panels and the Cairo
apps can use it.

## Order of work

Each step is a separate change that can be reviewed and reverted alone.

| Step | Work | Risk | Check with |
| --- | --- | --- | --- |
| A | Delete the forwarders and dead code (goal 3; the `c.zig` files came after H) | Low | builds, unit tests |
| B | One clock helper in `src/platform/`; one rounded-rect path in `ui/cairo` | Low | unit tests, screenshots for the path |
| C | IPC and Files I/O helper copies | Low | `tests/msg.py`, `ipc_automation.py`, `input_sources.py`, `test-files` |
| D | Test names, keyboard flag names, poll slot names, program bit names | Low | unit tests, `shell_key_repeat.py`, `test-scene-pass` |
| E | Share the app window pieces: `edgeAt`, `cursorNameForEdge`, `setCursor`, output tracking | Medium | `tests/client_cursor.py`, `decorations.py` |
| F | Move System Monitor onto `app_kit.window.run`, then Images, then the share picker | Medium | each app's suite, screenshots at scale 1 and 1.5 |
| G | Clearer names, one file at a time, worst first | Low per file | builds, the file's suites |
| H | Row widget, tooltip widget, tray menu | Medium: visible | screenshots before and after |

Not in any step yet: the two near-identical caches in `pdf/cache.zig`. Step C
also left test helpers, which the duplication figure does not count, and the two
identical test-only worker gates in `files/io_*`.

Step E put the cursor and resize edges in `ui/client_cursor.zig` and made the
host's output tracker public as `app_kit.Outputs`. Video uses the shared cursor
too.

Step F moved System Monitor, Images and the share picker onto the host. It
gained optional hooks (`onLoop`, `pointerLeave`, touchpad source and stop,
`repaintPending`, return focus) and `Options.server_decorations`, listed in
`app_kit/window.zig`. Its buffers are reused, so a translucent background must
replace pixels rather than blend over them.

Editor and PDF can follow; they already take their frame buffers from
`app_kit.window_buffer.Pool`. Files and Video have much more of their own window
handling; look again after that. `images_viewer.py`, `editor.py` and
`screencast.py` stop early on `master`, so compare those apps' requests and
screenshots side by side, or fix the suites first.

F also fixed an older bug: apps whose `render` starts with `cairo_paint`
(Images, System Monitor, Calculator) painted over their own titlebar, leaving
it invisible where the compositor does not decorate. The host now clips
`render` to the content below it.

Step G renamed about 6,800 declarations and captures in 794 Zig files, all at
once rather than file by file. Only identifiers changed (plus two comments that
quoted an old name), and the code and data sections of all 22 ReleaseSafe
binaries are byte-identical to before, so no suite could behave differently.
Left alone: tests, third-party code, `ui/fold_data.zig`, `src/wlr/` and the C
sources. The files `zig fmt` would already rewrite on `master` were not
reformatted.

Step H added `ui/widgets/row.zig` and `ui/widgets/tooltip.zig` and moved the
tray menu onto `ui/context_menu.zig`. What changed on screen:

* The tray menu looks like the desktop and Files context menus. It is 216 to
  360 px wide (it was 280), cuts long labels with an ellipsis, and a separator
  is a line between rows rather than a row of its own.
* A selected or open row in Transfers looks like one in Settings: accent border
  and marker.
* Files' two tooltips look like the dock's: same corners and accent border, and
  the permission one is 30 px tall (it was 26).

The dock tooltip and Settings are pixel-identical. Files and System Monitor
already shared their item highlight, which only moved into the row module.
Neither widget needed a new widget-tree adapter: rows already have one, and no
tree holds a tooltip. The torrent hover card is a dialog frame, not a tooltip,
and stays.

Every code step: Debug and ReleaseSafe builds, `zig build test`, and the listed
suites, with failures compared against a clean build of the same commit.

After H, ImageBuffer's copy of `lerpArgb`/`unpack` went with `createScaled`,
which nothing called, leaving the one in `icon_cache.zig`.

## From the audit, set aside

These are worth doing but serve none of the four goals:

* Files discovery batch ownership (finding 1, high risk).
* Splitting the keyboard routing function (finding 2, high risk). Only its
  flag rename is kept, in step D.
* A current Files architecture reference (finding 3).
* Settings page metadata (finding 5).

## Decisions

1. **Short names to keep** (decided 2026-12-04): `i j k x y w h`, colour
   channels, `a` (allocator), `c` (C), `cr` (cairo), `cc`, `sn`, `wl`, `ev`.
   Rename the rest. Step G also kept, as already clear:
   * whole words and common units: `id fd ok ui io os ip up at on to by in ms
     us ns px dx dy`;
   * coordinate and size names (`sx`/`sy`, `bw`/`bh`, `x0`, `py`) and colour
     pairs (`sr`, `da`, `a8`);
   * type parameters and aliases (`T`, `V`, `C`), `v4`/`v6`, `db` (database),
     and `b` for `*std.Build` in the build scripts.
2. **Visible change in step F** (accepted 2026-12-04): Images and the share
   picker draw into a whole-number-scale buffer that the compositor shrinks.
   `app_kit` draws at the real scale, so at 1.5, say, their text and lines will
   change (most likely sharper).
3. **The three `c.zig` files** (removed 2026-12-04): 201 imports in 193 files now
   name `c_gfx` directly. `pdf/c.zig` and `wlr/c.zig` declare bindings and stay.

## How this was measured

Throwaway scripts over tracked files, skipping tests, `third_party`, generated
tables and the wlroots bindings. They are heuristics: use the numbers for size
and priority, and check each case before changing it. A repeated block is not
always a mistake.
