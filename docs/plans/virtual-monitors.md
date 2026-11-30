# Plan: virtual monitors (split displays)

Research draft, 2026-11-27. The decisions below were taken the same day.
Stages 0–2 are described below. Work continues on `feat/virtual-displays`
from `feat/virtual-monitors`. Linux and FreeBSD 15.1
([FreeBSD plan](freebsd.md)) are both targets; see FreeBSD below.

## Goal

Split one physical display into several monitors. Each one:

* covers a rectangle of the panel and has its own scale, so its own effective
  resolution;
* has its own taskbar, dock, OSD, start menu, workspaces and layout
  (Scrolling, Tiling, Floating);
* looks like a real monitor to apps (fullscreen fills it, a layer-shell bar can
  sit on it, it can be shared on its own);
* lives in the same compositor instance, so windows drag and move between
  monitors as they do between physical displays.

Typical uses: a 32:9 ultrawide as two 16:9 monitors, or 60:40 with a
scrolling strip on the wide part, and a 4K TV as a 2×2 grid. Another is a
1920×1080 monitor kept on a big panel for testing apps or streaming.

## Decisions (2026-11-27)

1. **Apps see real monitors.** Each virtual monitor is a `wl_output`, which is
   the main point of the feature (design C below).
2. **Equal-scale splits first.** Every monitor on a display shares its scale
   until Stage 3 adds per-monitor scale.
3. **Canvas per monitor is deferred.** It is not part of this plan's delivery
   and does not block it. Until then, Canvas mode spans the whole display.
4. **Geometry:** arbitrary rectangles internally (inside the panel, not
   overlapping, gaps allowed). Settings offers percentage splits at first;
   rectangles are reachable from the config.

## Prior art

* **X11 RandR 1.5 monitors** (`xrandr --setmonitor NAME w/mmxh/mm+x+y OUTPUT`)
  are exactly this. They are logical monitors over part of one CRTC, and
  window managers that read them (i3, awesome, bspwm) give each its own bar and
  workspaces. Support is uneven: KDE ignores them, and some drivers do too.
* **Wayland:** none of the main compositors does this. Sway has an issue open
  since 2018 (swaywm/sway#1666). niri's "virtual outputs" discussion
  (niri-wm/niri#3101) is about extra headless outputs for remote desktop.
  Hyprland's split-monitor-workspaces and hyprsplit plugins split workspace
  *numbering* per monitor, not the monitor itself.
* **Elsewhere:** monitor firmware PBP (picture-by-picture) splits by input
  source. On Windows, DisplayFusion's "Monitor Splitting" and Dell's Easy
  Arrange do it with snap zones: no separate taskbars and no separate scale.

## What RediWM already has

* `Output.create` gives each output its own taskbar, dock, OSD, strip
  indicator, lock view and wallpaper node. Start menu, calendar, battery,
  Wi-Fi and power popups are per output too (`output/panels.zig`).
* Each output shows its own workspace (`Output.workspace_id`), and each
  workspace has its own layout (`Workspace.layout`: floating, split or
  scrolling, `workspaces.zig`). **In Tiling or Scrolling mode, two monitors can
  already use different layouts.** Only Canvas is global (one camera for every
  display).
* Home outputs (`rediwm_projection_set_tree_output`, scrolling Stage 3) confine
  a window's frame tree, popups and surface feedback to its workspace's
  output. Collection, picking and damage all respect it.
* Every draw is clipped by a pixman region turned into scissor boxes
  (`scene_pass_draw`), and an entry's region is its box intersected with the
  output's logical box (`scene_output_collect.c`). Clipping at a virtual edge
  is therefore the same intersection with a smaller box. No shader change is
  needed.
* A surface's preferred and fractional scale comes from the `wlr_output`s it
  is on (`node_surface.c`).
* `auto_place.zig`, `evacuateWindows` / `restoreReconnectedWindows` and
  connector-named workspace displacement already deal with outputs coming and
  going. Splitting or merging a display can reuse that.

## Three ways to build it

| | A. Headless outputs, composited | B. Regions inside one `Output` | **C. Proxy outputs drawn by their display** |
|---|---|---|---|
| How | Each virtual monitor is a wlroots headless output rendering into its own swapchain; the display copies those buffers in | One `Output`; "screens" are compositor-internal rectangles with their own bar and workspace | Each virtual monitor is a `wlr_output` with no buffers of its own; the display draws all of them in one pass |
| Apps see | separate monitors | one monitor | separate monitors |
| Separate scale | yes | no (a client reads one `wl_output.scale`) | yes (Stage 3; see Scale per monitor) |
| Extra render passes | one full pass and a copy per monitor | none | none |
| Extra memory | a swapchain per monitor (≈88 MB more on a 5120×1440 split) | panel rasters per region | panel rasters per monitor; no extra swapchains |
| Frame timing | headless timers are not locked to vblank: judder, or a frame of latency | unchanged | inherited from the display |
| Direct scan-out | lost | lost while split | lost while split (see Cost) |
| Code that changes | the display's pass only | everything that reads `Output` as "a monitor" (~100 files) | the frame path, the render target, capture and input edges |

**C, as decided.** Code that treats an `Output` as a monitor (taskbar, dock,
workspaces, panels, `usableBox`, `atLayout`, layer shell, foreign toplevel,
ext-workspace, xdg-output, fullscreen) keeps working, because a virtual
monitor *is* an `Output` with a real `wlr_output`. Only what touches the
physical device moves.

* Of the code that reads `wlr_output`, 79 files use it for logical things
  (box, scale, name) and stay as they are.
* Commits are confined to 13 files.
* `scheduleFrame()` (48 files) keeps working through forwarding.

## Design

### Head and Output

Split today's `Output` in two:

* **`Head`** is the physical presenter. It holds the `wlr_output` the
  backend made, the frame, present, request_state and destroy listeners,
  `vblank_timer`, late render, `callback_idle`, fifo `latch_seq`,
  `commit_refresh`, tearing, VRR, HDR, colour and gamma, idle, lid and power
  blanking, `committed_cursor`, startup and greeter commit tracking,
  `lock_commit_pending`, and `animation_budget`. `output/frame.zig`, `late.zig`,
  `tearing.zig`, `vrr.zig`, `hdr.zig`, `gamma.zig` and mode setting move to
  `head/`.
* **`Output`** is the logical monitor, with everything else: taskbar, dock,
  panels, workspace, wallpaper node, lock view, box. It gains `head: *Head`.

An unsplit display has one Head and one Output that share the backend's
`wlr_output`, and behaves exactly as now. A split display has one Head whose
`wlr_output` leaves `server.output_layout`, and N Outputs on proxy
`wlr_output`s that join it. wlroots exposes layout members as globals and
withdraws removed ones (`wlr_output_layout.h`), so apps see the panel go and N
monitors arrive, as with a RandR monitor change. On the main socket the Head
then has no global, so no app can name it in a fullscreen or layer-shell
request. Capture tools can still reach it through the capture socket (see
Whole-display capture).

The C side splits the same way. `rediwm_scene_output` becomes a **target**
(swapchain, damage ring, explicit-sync timelines, async-flip state; one per
Head) and a **view** (layout position, `serial`, the `index` bit,
`projection_damage`; one per Output). The 64-bit masks count views.

### Proxy outputs

A small custom backend implementation (`wlr_output_impl` from
`wlr/interfaces/wlr_output.h`, which wlroots 0.20 installs) lives in
`src/virtual_output.c` (fixture `virtual_output_test.c`, `zig build
test-virtual-output`):

* A proxy is born enabled: `wlr_output_init` applies an initial state (custom
  mode, scale, the Head's transform), so no commit and no buffer is needed.
  `wlr_output_init_render` is still called, because `wlr_output_cursor` asserts a
  renderer. Later enable or mode changes go through
  `rediwm_virtual_output_configure`, which hides the renderer for that commit;
  otherwise wlroots attaches an empty buffer from a new swapchain
  (`output_ensure_buffer`).
* `commit` accepts enable, scale, transform, custom mode and empty states,
  and **rejects buffers**, render formats, timelines, colour transforms, image
  descriptions and adaptive sync. `test` agrees. A proxy has no swapchain and
  never allocates. Rejecting buffers also stops anyone attaching the Head's
  frame to a proxy, which would leak the panel to capture (see Screen sharing).
* `needs_frame` on a proxy (from `scheduleFrame()` anywhere) schedules its
  Head. After its first mirrored commit a proxy's `frame_pending` stays set,
  so it never sends frame events of its own.
* `set_cursor` and `move_cursor` forward straight to the Head's
  `wlr_output_impl` (see Input). A Head without a cursor plane gives its
  proxies no cursor hooks, so wlroots draws software cursors on them.
* Name `DP-1.1`, `DP-1.2`, …, not `DP-1-1`, which DRM gives MST connectors.
  The description is the Head's plus "(1 of 2)". Make, model and serial are
  copied. The physical size in mm is in proportion to the rectangle, so apps
  that compute DPI get it right. The mode is the rectangle's pixel size at the
  Head's refresh.
* The owner backend is a minimal private `wlr_backend` (no DRM fd, no
  timelines, every buffer capability). The headless backend would claim
  `features.timeline`, and the Head's own backend would answer DRM questions
  for the proxy. Proxies therefore report false to `wlr_output_is_drm` and
  friends: anything physical (`isDrm`, the scan-out device in dmabuf feedback,
  `virtualGpuDriver`, VRR and HDR capability) must ask the Head.

### Timing: one clock per Head

Proxies have **no frame timers and no frame clock of their own**. All
presentation timing comes from the Head; a proxy only repeats it.

* **Frames:** the Head's frame event builds every view and sends frame
  callbacks to the surfaces of every view, through the same `sendFrameDone`,
  `deferFrameDone` and `frameCallbacksWanted` paths as today. A proxy emits
  no frame events by itself, and idle stays free of wakeups.
* **Commits:** after each Head commit, every proxy gets an empty commit, so it
  has a commit sequence for that frame. wlroots' presentation feedback takes
  the sequence of the first commit of any kind on its output and then waits
  for a present event carrying it (`types/wlr_presentation_time.c`); a buffer
  is not required. `virtual_output.c` does the mirroring itself, from the
  Head's `commit` and `present` signals, with a small map from Head to proxy
  sequence numbers.
* **Present:** the Head's present event is copied to each proxy with
  `wlr_output_send_present`, with the proxy's own commit sequence and the
  Head's timestamp, refresh, MSC and flags. The `vblank_timer` stand-in for
  skipped commits is copied the same way, so presentation feedback,
  fifo-v1 (`latch_seq` lives on the Head) and commit timing behave as on
  the panel.
* **Late render, VRR and tearing** decide per Head. A proxy's `wl_output` mode
  reports the Head's refresh and follows its mode changes.

### One pass, several views

`rediwm_scene_output_build_state` runs per **target**. It loops over the
target's views, each with its own `output_view`: logical box, scale, and a new
**device origin** (where the view starts in the panel buffer). The origin is
added in `device_box`/`device_region` before the output transform, so a
rotated panel still works.

* **Collect** runs per view against that view's logical box. A homed item
  draws only in its home view and is cut at the view's edge by the existing
  intersection. An unhomed item (Canvas windows, a window being dragged)
  appears in every view it overlaps. Its geometry is continuous across the
  edge; for sharpness across views of different scale, see Scale per monitor.
* **Damage:** a view's layout damage is scaled, offset into the target's
  buffer and clipped to the view's rectangle, then added to the target's one
  damage ring. Projection damage events already carry `home_output`, and route
  by view.
* **Background:** what no view covers (a gap) is cleared black.
* **Glass:** the backdrop is the panel buffer. A blur's reads are clamped to
  its view's rectangle, so a blur near an edge never mixes in the neighbour's
  pixels. This is required in Stage 2, not left for later, because a shared
  monitor would otherwise carry blurred hints of its neighbour.
* **Software cursors** (virtual GPUs, `lockSoftwareCursors`):
  `wlr_output_add_software_cursors_to_render_pass` assumes the output's own
  buffer, so the Head draws each proxy's cursor textures at the view's offset
  itself.

### Screen sharing (privacy)

Advertising proxy outputs does not make capture work, and doing capture the
obvious way would leak. Today capture uses wlroots' ext-image-copy-capture
output sources and wlr-screencopy-v1 (`capture/manager.zig`). Both read the
buffer an output commits, and both copy the whole committed buffer:

* A proxy commits no buffers, so without new work, capturing it would never
  produce a frame (a hang, not a leak).
* Attaching the Head's buffer to proxy commits to "make it work" would hand
  out the entire panel, the neighbouring monitors included. Proxies
  reject buffers so that this cannot happen by accident.

What Stage 2 builds instead:

* **A view capture source** (`capture/view_source.zig`), on the custom
  source interface wlroots installs
  (`wlr/interfaces/wlr_ext_image_capture_source_v1.h`), as
  `window_source.zig` already does for windows. After each Head commit it
  copies exactly the view's device rectangle from the Head's buffer into an
  owned buffer of the view's size. It never reads outside that rectangle, and
  waits on the Head's render timeline before reading.
  * The damage it reports is the view's damage, clipped to the view. Activity
    elsewhere on the panel neither wakes the session nor shows in its damage.
  * The cursor is included only while its hotspot is in the view, at
    view-local coordinates.
  * It stops on the same events as an output source (`stopForOutput` for the
    proxy, idle blanking of the Head, split changes).
* **wlr-screencopy-v1 on a proxy is refused in Stage 2**, with the frame's
  `failed` event so tools exit with an error instead of hanging. wlroots'
  implementation copies the output's own committed buffer and has no hook to
  redirect or crop it.
  * This is a compatibility regression on split displays, not a corner
    case. Tools that already speak ext-image-copy-capture use the view source
    and keep working. Tools, and older versions, that only speak
    wlr-screencopy (screenshot tools, recorders, portal backends, OBS
    plugins) cannot capture a virtual monitor.
  * Whole-desktop captures fail too: grim without `-o` captures every output,
    so one refused proxy fails the whole screenshot.
  * RediWM's own screenshot tool and share picker are unaffected (IPC and the
    view source). Stage 2b restores third-party compatibility.
* **The whole panel** is offered only through the capture socket (below),
  and to IPC screenshots.
* **Tests** (`tests/virtual_monitors.py`): fill each view with a distinct
  colour. A capture of one view must contain only its colour, at its size,
  including after moves, resizes, re-splits and a blur against the edge.

#### Whole-display capture

A tool can record the whole panel of a split display (`wf-recorder -o DP-1`),
not only one virtual monitor. Showing the Head's `wl_output` to every client
would break things:

* toolkits and browsers (GTK, Chromium, Firefox) and Xwayland's RandR would
  list an extra monitor overlapping the virtual ones;
* bars would put a surface on it;
* grim without `-o` would capture the panel twice.

So only clients that connect for capture see the Head, through a second
socket.

* **The capture socket.** The compositor listens on
  `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY-capture` (umask 0177, like the IPC socket).
  It creates each client itself with `wl_client_create` and marks it as
  coming from there, the way wlroots creates security-context clients. The
  socket's name goes into the session environment as `REDIWM_CAPTURE_DISPLAY`:
  `WAYLAND_DISPLAY=$REDIWM_CAPTURE_DISPLAY wf-recorder -o DP-1`.
* **What its clients see** (`global_filter.zig`): capture globals only.
  * They see a `wl_output` for every Head and every virtual monitor,
    xdg-output, wl_shm, linux-dmabuf, wlr-screencopy, the ext-image-capture
    sources, ext-image-copy-capture, and the toplevel list (for window
    sharing).
  * They see no wl_compositor, xdg-shell, layer shell or seat. Nothing can
    open a window there, so a Head never needs fullscreen or layer-shell
    rules.
  * The exact list is settled by testing wf-recorder, grim, OBS's wlrobs and
    xdg-desktop-portal-wlr.

  Main-socket clients never see a split Head's `wl_output`.
* **Names:** the Head keeps the connector name (`DP-1`) and its monitors are
  `DP-1.1`, `DP-1.2`. One socket therefore serves "record the panel" and
  "record one monitor". An unsplit display looks the same on both sockets,
  so scripts that always use the capture socket work everywhere.
* **Capturing a Head needs no new capture code.** The Head commits real
  frames, and while it is split they always contain every view, since there is
  no direct scan-out. wlroots' own screencopy and output capture source
  therefore copy the whole panel. The cursor is included: `overlay_cursor`
  makes the Head draw its forwarded cursor. This also gives screencopy-only
  tools a working path, for the whole panel, before Stage 2b.
* **xdg-output for Heads:** wlroots' xdg-output manager follows one
  `wlr_output_layout`, and a split Head has left the main one. The Heads go
  either into a second layout, if wlroots accepts an output in two layouts
  (Stage 0 checks), or under a small xdg-output manager of our own for the
  capture socket. A Head's logical box is the union of its views.
* **Admission** follows the IPC socket's: a connector classified as
  sandboxed, or whose pid cannot be read, is refused (`platform.peer`,
  `detectSandbox`). Flatpak and Snap pass only `$WAYLAND_DISPLAY` into the
  sandbox, so sandboxed apps cannot reach the socket anyway.
  `guardScreencopy`, the lock refusal and the capture indicator apply
  unchanged.
* **On by default:** the socket gives an unsandboxed client nothing it lacks
  on the main socket, where it can capture every virtual monitor and stitch
  them together. `[capture] capture_socket = false` turns it off. The greeter
  never creates it.
* **Portal:** the share picker can offer "Whole display" only if
  xdg-desktop-portal-wlr sees the Head, so the portal must connect through the
  capture socket. A wrapper in its D-Bus service file can do that; this works
  with or without systemd, so on FreeBSD too. Decided in Stage 4.
* **Tests:** with `tests/capture_client.c` (the suite's own client, so no
  dependency on wf-recorder), on a split display:
  * through the capture socket, `DP-1` captures the whole panel with every
    view's colour, and `DP-1.1` only its own colour;
  * through the main socket, `DP-1` does not exist;
  * a client classified as sandboxed is refused;
  * grim and wf-recorder are checked when installed.

### Clients

What apps get, per virtual monitor:

* a `wl_output` and xdg-output with that monitor's box and scale;
* fullscreen of that size;
* layer-shell surfaces (waybar on each half);
* ext-workspace groups;
* foreign-toplevel `output_enter`;
* fractional scale.

Xwayland turns `wl_output`s into RandR outputs, so an X11 game goes fullscreen
on one monitor. Xwayland's N = `ceil(max output scale)`
(`server/xwayland_scale.zig`) counts proxies as it counts any `Output`.

What stays physical:

* **Output management** (`output_management.zig`, kanshi, wdisplays)
  lists Heads, not proxies. A split Head reports its views' common origin as
  its position. A mode change re-derives the views from their rectangles.
* **Output power** and **gamma control** bound on a proxy act on its Head; the
  last writer wins.

### Input

The cursor moves in layout space over the proxies, as now. The Head keeps the
hardware cursor plane: the proxy's `set_cursor`/`move_cursor` forward to the
Head's backend implementation, and only the proxy holding the hotspot drives
it. Each proxy remembers its last image; the proxy that a move finds the hotspot
in takes the plane and sends its image. Positions are offset by the view's
origin in the Head's transformed space, which is what DRM's `move_cursor`
expects. A cursor image straddling an inner edge is one plane on the panel, so
it is drawn whole. The Head, having left the layout, has no `wlr_output_cursor`
of its own. The DRM backend applies the plane on the Head's next commit, so a
forward also marks the Head as needing a frame. The Head's `committed_cursor`
logic is unchanged.

### Geometry

Internally a split is a list of rectangles in **panel fractions**, so a mode
change keeps it. They are snapped to device pixels when applied.

* **Validation:** each rectangle lies inside the panel, none overlap, each
  is at least 640×480 logical, and there are at most 8 per Head. Gaps are
  allowed: they are black, and they are not part of the layout.
* **Layout:** at equal scale, each view's layout box is the Head's origin
  plus its panel position. The views tile the layout exactly where they touch
  on the panel, so the pointer moves straight across. `auto_place` moves a
  split Head as one group, and `Carry` takes its windows along.
* **Re-splitting** at runtime removes and adds proxies. Workspaces of removed
  monitors are displaced as for a disconnected output and come back if the
  same split returns. Windows keep their layout positions where a monitor
  still covers them.

### Scale per monitor (Stage 3)

A monitor's effective resolution is its rectangle in device pixels divided by
its scale. On a 5120×1440 panel split 50:50, the right half at scale 1.25
acts as a 2048×1152 monitor. That needs no resampling *of the monitor*, but
sharpness is not free for every window:

* **One buffer per surface.** A window straddling two monitors has one buffer
  scale. Its preferred scale is the largest of the monitors it is on
  (`node_surface.c`), so the lower-scale side is drawn downsampled. When it
  moves wholly onto the other monitor, it is resampled until the client
  commits a buffer at the new preferred scale, which takes a frame or more,
  and never happens for a client that ignores the event.
* **Client support decides the result.** wp-fractional-scale clients render
  exactly. Integer-only clients render at the ceiling and are downsampled;
  that includes RediWM's own Images, Files and PDF, which bind no
  wp-fractional-scale and render at `ceil(wl_output.scale)`. X11 renders at
  `ceil(max scale)` everywhere, so mixing 1.0 and 1.25 makes X11 windows on the
  1.0 monitor render at 2 and be downsampled.
* **Compositor chrome** keeps one raster while a frame straddles. Bilinear
  chrome and panel buffers are not re-rasterized for device-grid phase
  changes, so the other side is resampled until it settles.
* **Edges snap** to nearby device pixels where the monitors' scale grids
  permit it (a multiple of 5 px at 1.25, of 3 px at 1.5). Shared edges stay
  shared, and the panel perimeter stays fixed. The render pass includes any
  leftover device pixels at a view's edge.
* **Pointer:** 1000 logical px is 1000 device px at 1.0 but 1250 at 1.25, so
  the pointer would jump at an inner edge. When it crosses one, `Input` warps
  it to the same device row, so it moves in a straight line on the panel.
  Physical edges keep the layout behaviour.

The claim, then: native sharpness for fractional-aware clients once a window
is wholly on one monitor. It is the same as across physical displays of
different scale today.

### Layouts per monitor

* **Scrolling, Tiling (split), Floating:** this already works per workspace,
  and each virtual monitor shows its own workspace.
  * Add a per-monitor default ("workspaces first shown here start as
    `scrolling`"). It is written into `Workspace.layout` when the workspace
    is created there, so a workspace keeps its layout when it moves.
  * The taskbar's `desktop_mode` item on each monitor then switches *that
    monitor's* workspace layout, and still offers Canvas as the global mode.
* **Canvas per monitor (deferred).** Canvas mode spans the virtual monitors
  as it spans physical ones. Making Canvas a per-workspace layout would need
  per-tree cameras in the projection (today it has one `world` camera,
  `rediwm_projection_sync`) and per-workspace pan, zoom, bounds, overview and
  mini map. That is a separate plan, and nothing here depends on it.

### Lock and greeter

* Each virtual monitor gets its own lock view, and together they cover the
  panel. ext-session-lock clients get a surface per proxy. The Head still
  waits for one covered commit (`lock_commit_pending`), so "a crash never
  unlocks" is unchanged.
* **The greeter never splits.** The split comes from the user's config, which
  the greeter does not read.

### Config and Settings

The loader only accepts top-level array tables (`loader_parse.parseSection`),
so per-monitor settings take a flat table keyed by output, like
`[[sandbox_allow]]`:

```toml
[[outputs]]
name = "DP-1"
split = "60:40"            # percentage columns; "33:34:33"; "50:50/50:50" a 2×2 grid

[[screens]]                # optional, one per virtual monitor
output = "DP-1"
index = 1
rect = "0% 0% 60% 100%"

[[screens]]
output = "DP-1"
index = 2                  # reading order, from 1
rect = "60% 0% 40% 100%"   # x y width height, as percentages of the panel
scale = 1.25
layout = "scrolling"
taskbar = true
dock = false
```

`split` and `rect` both compile to the same rectangles. A custom split can
stand on its own or override the connector's `split`. It needs at least two
rectangles with consecutive indices starting at 1. The index sets monitor
order. Uncovered areas are allowed. With a percentage split, a `[[screens]]`
entry can set just `output`, `index` and `scale`. Each monitor inherits the
display scale unless it sets its own. `[[outputs]]` keeps the physical settings
(mode, transform, VRR, HDR, night light, gamma). Set `layout` to `floating`,
`tiling` or `scrolling` for workspaces first shown on that monitor. Existing
workspaces keep their layouts. `taskbar` and `dock` control each monitor
independently and inherit the compositor defaults when omitted.

Settings → Displays, at first: a "Split" select (None, Halves, Thirds,
67:33, 2×2) and a draggable divider that sets percentages, shown inside the
display's outline in `display_arrangement.zig`, with a default layout and
taskbar and dock toggles per monitor. The divider adjusts column percentages
within each row. The layout of a "Custom" split is edited in the config.
Settings saves changes immediately. The taskbar's desktop-mode menu changes
the virtual monitor's current workspace layout and still offers global Canvas.

```sh
rediwm-msg split-output DP-1 60:40 --save
rediwm-msg split-output DP-1 --monitor 2 --layout scrolling --taskbar off --dock on --save
rediwm-msg outputs --heads --json
```

Omit `--save` to try a split until the next config reload or restart.
Use `none` to merge the display. Saving a merge removes the virtual monitor
overrides. IPC exposes the same operation as `split_output` and the grouped
listing as `output_heads`.

### FreeBSD

The feature needs no OS calls. Everything it uses is wlroots, libwayland,
pixman, EGL/GLES2 and the compositor's own code, so it comes under the
port's existing rules (`freebsd.md`, "Rules for the port") without adding new
ones.

* **No platform code.** `virtual_output.c`, the view source, the screencopy
  port and the pointer warp use only wlroots, libwayland, pixman and libc,
  and never test the OS. Stage 1 moves code verbatim with its guards:
  `virtualGpuDriver` (a Linux ioctl, skipped on FreeBSD at comptime) moves to
  the Head unchanged.
* **wlroots from ports.** FreeBSD builds against `x11-toolkits/wlroots020`
  (0.20.2, as on Linux). Its package list installs everything the design
  depends on, unconditionally:
  * `wlr/interfaces/wlr_output.h`, for the proxies;
  * `wlr/interfaces/wlr_ext_image_capture_source_v1.h`, for the view
    source;
  * `wlr/backend/headless.h`, for the proxies' owner backend.

  The C files include them directly. Nothing new goes through translate-c:
  Zig reaches the C code through hand-declared `extern fn`s, as
  `projection.zig` does.
* **libdrm** (`drm_fourcc.h`, used by the screencopy port) is already
  included by `capture_sdr.c` and `scene_pass_yuv.c`, which build on FreeBSD.
* **Explicit sync is not assumed.** wlroots uses DRM syncobj timelines only
  where the driver supports them, which drm-kmod and virgl do not promise. The
  view source and the screencopy port wait on the Head's render timeline when
  `in_timeline` exists. Otherwise they rely on the ordering of the
  compositor's one GL context: they copy with the renderer that drew the
  frame. Headless outputs have no timelines, so the integration suites
  exercise the fallback on both OSes; Linux DRM covers the timeline path.
* **Clocks:** mirrored present events copy the Head's timestamp and never
  create or name a clock. Any new timing code names `CLOCK_MONOTONIC`
  (`std.posix.CLOCK.MONOTONIC`). A literal clock id is `CLOCK_VIRTUAL` on
  FreeBSD, a bug the port already hit in `input/virtual.zig`.
* **Capture buffers:** the screencopy port keeps wlroots' wl_shm path whole
  (grim and most tools use it). dmabuf copies stay optional, since they depend
  on the driver.
* **The capture socket** uses AF_UNIX, `wl_client_create` and
  `platform.peer` (`LOCAL_PEERCRED` on FreeBSD; a pid of 0 or below is refused,
  as for IPC). Accept goes through `std.c.accept` with a pointer cast, as the
  root `AGENTS.md` requires for FreeBSD's socket calls. The portal wrapper
  lives in a D-Bus service file, not a systemd unit. FreeBSD has no Flatpak,
  so `detectSandbox` reports "not sandboxed" there, as it does for IPC.
* **Cursors:** headless outputs have no cursor plane, so the integration
  suites exercise the Head-drawn software cursor path on both OSes. The cursor
  forwarded to the Head's plane needs DRM (below).
* **Pixel checks:** the capture-isolation test compares each region's
  dominant colour with a tolerance, never exact pixels. The pixel-exact suites
  already fail on the VM's virgl renderer (`freebsd.md`, "Still failing").

**Where each part can be checked.** On FreeBSD, the integration suites run
headless and nested sessions work (nested in Hyprland on the HyprBSD VM). A
DRM session has not been qualified yet (`freebsd.md` phase 1). So:

* **Headless and nested, on both OSes, every stage:**
  * the split and the output list, taskbars and layouts;
  * damage and clipping;
  * Head-driven timing and presentation feedback;
  * capture isolation through ext-image-copy-capture and through grim's
    screencopy;
  * Xwayland's outputs;
  * the software cursor.
* **DRM only:**
  * the cursor forwarded to the Head's plane;
  * a KMS mode change re-deriving the views;
  * gamma and night light through the Head;
  * the VRR and tearing policy on a split Head.

  These run on Linux DRM, and on FreeBSD once the port's DRM milestone is
  reached. Stage 2 adds them to that milestone's checklist in `freebsd.md`.

### Cost

The goal is no extra full-screen render pass. It is not "no cost":

* **Direct scan-out is lost while split.** A fullscreen game or video on one
  monitor is composited every frame (its view's area, plus the GPU time and
  power that costs) instead of being scanned out. Putting a client buffer on
  a KMS overlay plane inside one view could recover it later; it is out of
  scope here.
* **Tearing and VRR** affect the whole panel. In `auto`, they stay off for a
  split Head until a policy exists (for example, only while the other views
  are idle); `always` is still honoured.
* **CPU per frame:** collection walks the item list once per view. An
  unhomed item spanning two views is drawn twice, with more scissor boxes.
  A shared walk that buckets items by view is the fallback.
* **Memory per monitor:** its own taskbar, dock, OSD and lock-view rasters
  (a few MB at 1440p), workspace state, and glass caches per view. The
  wallpaper stays one texture. There are no extra swapchains.
* **Unchanged:** an unsplit display (no proxies, one view), and idle (no
  timers added).

Measure it with the stage-end cost gate, against an unsplit display with the
same windows and with an explicit tolerance.

## Stages

0. **Spike** (small). **Done 2026-11-27**: `src/virtual_output.c`, checked by
   `src/virtual_output_test.c` against the installed wlroots 0.20.2 and the
   wlroots source:
   * A proxy enables without a buffer (born enabled from its initial state;
     `configure` for later changes). No 1×1 swapchain is needed.
   * Mirrored commits and present events carry the proxy's own sequence, and
     present events reach it once and only for mirrored commits. That is
     what presentation feedback matches on.
   * Commits with a buffer are refused, and wlroots' screencopy and output
     capture source act only on buffer commits. Capturing a proxy therefore
     produces nothing rather than the panel.
   * Frame requests on a proxy reach the Head.
   * The cursor plane is handed between proxies at an inner edge, an image
     straddling the edge stays on one plane, and a Head without a plane gives
     software cursors.
   * The Head's global can be created again after it leaves the main layout,
     and survives later layout changes. One output can sit in two
     `wlr_output_layout`s (one addon per layout). However, leaving *either*
     layout withdraws the shared global, so the capture side must create it
     again after the main layout drops the Head.
   * A Head destroyed before its proxies leaves them inert.

   Moved to Stage 2's nested suite, since they need the Head to draw views:
   clients at the proxy's scale (foot, GTK4, Qt6, Chromium, Xwayland), and
   `wayland-info` listing the monitors and no panel. The real cursor plane
   needs DRM. The fixture still has to be run natively on the HyprBSD VM; the
   FreeBSD cross-build passes.
1. **Head/Output and target/view split, no behaviour change** (large, mostly
   mechanical). Move the frame path to `head/` and split `rediwm_scene_output`.
   Run every frame, lock, reconnect, late-render, VRR/HDR and capture suite,
   plus the cost gate, all at parity. This stage is worth landing on its own.
   * **1a (Zig) done 2026-11-27.** `Head.zig` owns the backend's `wlr_output`
     listeners and every physical field (frames, vblank stand-in, late render,
     fifo latch, commit refresh, tearing, VRR, HDR, colour, blanking, lock
     commit, startup/greeter tracking, committed cursor). `head/` holds
     `frame`, `late`, `tearing`, `vrr`, `hdr`, `gamma`, `frame_trace` and their
     policies. `Server.heads` lists Heads; `Head.outputs` lists the monitors
     each shows (one each, for now). `runFrame` is the Head's. Each of its
     Outputs advances its own part (`output/frame.zig`: `tickBar`,
     `tickPanels`, `tickEffects`, `tickOverlays`, `syncLock`) around the one
     world sync and commit, in the order the single-output frame had.
     NightLight, commit timing and the gamma, idle, power and lid paths work in
     Heads. `user_disabled` moved too: a display is enabled as a whole.
   * **1b (C) done 2026-11-27.** `rediwm_scene_target` (one per Head,
     `Head.scene_target`, an addon on the Head's `wlr_output`) holds the damage
     ring, the damage not yet committed, the colour serial, scan-out and
     asynchronous-flip state and the timelines, and listens to the Head's
     commit, damage and frame requests. `rediwm_scene_output` is the view (one
     per Output): layout position, serial, mask index, projection damage and
     glass hold, plus its `target`. Views damage their target; destroying a
     target destroys its views. The frame loop asks the target whether a frame
     is needed, whether damage is pending and which buffers to use.
     `build_state` still takes the one view and reaches the target through it.
     Looping over several views, and the device origin applied before the
     output transform, belong to Stage 2, where they can be tested.
   * **Stage 1 gate passed 2026-11-27** (ReleaseSafe, headless GLES2, interleaved
     master/branch/branch/master sessions of `tests/scene_baseline.py`). The 16
     golden captures match master exactly. Pooled branch/master ratios:
     instructions/s −2.0 %, CPU +3.1 %, anonymous RSS −0.5 %, `cpu_frame`
     p50 +0.3 %, `scene_commit_cpu` −0.7 %. All are inside the same-binary
     run-to-run spread, which reached ±5 % for CPU and ±10–24 % for the frame
     timers; GPU time varied by ±30–50 % between runs of one binary. The frame,
     lock, reconnect, late-render, HDR, capture, screenshot, greeter and
     switcher suites pass as on master.
   * Left for Stage 2, where a Head first has several Outputs: per-view glass
     holding and scene outputs (`runFrame` still takes the Head's single scene
     output); `commit_timing`'s pacing output, which is a proxy for a surface
     on a virtual monitor; and Outputs keeping `wlr_output.data`, so
     `Output.fromWlr` on a split Head's own `wlr_output` finds nothing.
2. **Proxy outputs, equal scale** (large). Sub-stages, each its own commit:
   2a config model, 2b multi-view pass, 2c Zig integration (proxies, split
   and merge), 2d capture, 2e output management, gamma, power and the
   nested suite.
   * **2a done 2026-11-27.** `config/output_split.zig`: `parse` (`split`
     strings), `parseRect` (`rect`), `validate` (inside, no overlap, at most
     8), `place` (device boxes of the transformed panel; inner edges snap to
     `step(scale)` device pixels, which are whole logical pixels, and a monitor
     under 640×480 logical is refused). `[[outputs]] split` is parsed and
     checked at load. `[[screens]]` (free rectangles and per-monitor
     options) comes once split displays work end to end.
   * **2e done 2026-11-27.** wlr-output-management publishes Heads: a split
     display is one head with its connector name, its modes and the position
     of the display (its first monitor's less that monitor's offset). A
     change applies through the first monitor (`applyAndPersist` acts on the
     Head and converts positions). Gamma control and output power bound on a
     proxy act on its Head (since 1a). Checked nested on the live desktop
     (WL-1 split 50:50): two monitors, each with its wallpaper and taskbar,
     per-monitor captures at their size, commits on the host's frame clock
     with none failed or missed. The suite also checks `wlr-randr` lists only
     the display. FreeBSD cross-build passes.
   * **Stage 2 status:** done headless and nested on Linux. The config also
     accepts explicit rectangles through `[[screens]]`.
     Open: per-monitor options, the DRM-only
     checks (the cursor plane forwarded to the Head, a KMS mode change
     re-deriving the monitors, gamma and night light, VRR and tearing policy),
     and the cost gate for a split display.
   * **FreeBSD 15.1 (HyprBSD VM, virgl GLES2), 2026-11-27:** native Debug and
     ReleaseSafe builds; `zig build test` passes except
     `files.ops_tests` "copy_file_range strategy" (Files, untouched by this
     branch: a FreeBSD difference on master); `test-virtual-output` and the
     projection fixtures pass; `tests/virtual_monitors.py` passes 3/3 headless
     (grim and screencopy included; `wlr-randr` is not installed there, so
     its check is skipped). Run with `CPATH=/usr/local/include
     LIBRARY_PATH=/usr/local/lib` so the test clients compile.
   * **2d done 2026-11-27, differently from the design above** (and it covers
     2b). The view capture source and the screencopy port are not needed:
     wlroots' output capture source and screencopy both copy the buffer an
     output *commits*. So while something captures a proxy (wlroots holds an
     attach-render lock on it), `virtual_output.c` copies the proxy's
     rectangle of each Head frame into a buffer from the proxy's own
     swapchain, with the renderer that drew the frame. It then commits that
     buffer on the proxy, with the Head's damage cut to the rectangle and
     translated. wlroots captures exactly that monitor, through either
     protocol, with its own shm and dmabuf handling, damage and cursor.
     Proxies accept buffers in a *test* (wlroots tests a swapchain before a
     capture source offers formats) but commit only their own crop. The
     privacy property is the one the design asked for: the panel never leaves
     the compositor through a proxy. The cost is one blit per frame per
     captured monitor, and a swapchain allocated on first capture. A capture
     on a proxy keeps the Head from skipping its commit as redundant, and
     `guardScreencopy` (lock or authentication refusal, the indicator) also
     runs for proxy frames. Limitation: on a split HDR display a monitor's
     capture is the raw PQ crop, not an SDR encode (`capture_sdr.c` finds no
     target for a proxy and falls back to wlroots' copy). The suite now also
     runs grim per monitor and over the whole desktop, and wlr-screencopy of
     one monitor.
   * **2c done 2026-11-27** (headless; nested and DRM next). `head/split.zig`:
     `build` makes the monitors when the Head is created (one Output on the
     Head's own `wlr_output`, or a proxy and an Output per placed box, named
     `DP-1.1`, …). A split that cannot be placed stays one monitor with a
     warning, and the greeter never splits. `rebuild` splits or merges when a
     reload changes `split` (before the outputs are re-applied). `sync`
     makes the proxies follow the Head's mode, scale, transform and enabled
     state, and their device origins follow the boxes; it runs from
     `applyConfig`, idle blanking and mode changes. `applyConfig` and
     `applyAndPersist` act on the Head's `wlr_output` for everything physical.
     `auto_place` moves a split Head as one unit (ordered and saved under the
     Head's name, members at their offsets). Tearing is off on a split Head,
     and VRR follows only `always` there. IPC screenshots and `sample_pixels`
     read only the monitor's device rect. Found by the suite: a proxy's
     `needs_frame` latch stayed set after a skipped (redundant) Head commit,
     losing later frame requests. `virtual_output.c` now clears it on every
     forward. `tests/virtual_monitors.py`: the output list to IPC and to a
     client (no panel), a taskbar per monitor, fullscreen filling one monitor,
     per-monitor captures with no neighbour pixels, merge and split at
     runtime.
   * **2b done 2026-11-27.** `rediwm_scene_target_build_state` builds a
     target's frame, every view on it, in one pass. Each view's entries are
     collected (one walk each) and its effects decided before the buffer is
     taken. They are kept in a per-view scratch array swapped into
     `r->entries` while worked on. Each view is drawn into its device rect,
     and black fills what no view covers. `output_view.logical` is the
     *buffer's* anchor (the layout point at its top-left corner), shared by
     all views at equal scale, so every existing layout-to-device mapping is
     unchanged. `area` and `clip` are the view's layout box and device rect.
     A view's `device_x/y` is its origin in the target's transformed space;
     splits must snap edges to whole logical pixels for the anchor to be
     exact. Blur reads clamp to the view (`effect_region`, only when the view
     is part of its buffer, so unsplit blurs are unchanged). A proxy's
     software cursors are drawn at its offset, cut to its view, and its
     damage is moved onto the target. Scan-out needs one view over the whole
     buffer. The veil, linear image, encode and SDR copies are per target;
     glass caches per view. The damage audit covers unsplit outputs only.
     Fixture: `projection_test_split.c`. Unsplit goldens match master
     exactly.
   * The rectangle model with `split`/`rect` config.
   * `virtual_output.c`, the multi-view build and damage routing.
   * Head-driven timing: frames, mirrored commits and present events.
   * Cursor forwarding; output management, gamma and power through the Head.
   * Glass reads clamped to the view; the view capture source, with
     screencopy refused on proxies.
   * Split and merge at runtime through displacement.
   * Taskbars, docks, workspaces and per-workspace layouts come for free.
   * Tests: projection fixtures (two views on one target: clip, damage
     offset, pick, blur clamp), and `tests/virtual_monitors.py` (nested).
     That suite covers a taskbar on each monitor, moving windows across by key
     and by drag, a different layout on each, fullscreen filling a monitor,
     the output list, capture isolation, and merging back.

   **2b. wlr-screencopy on virtual monitors** (medium). Port wlroots 0.20's
   `types/wlr_screencopy_v1.c` (MIT, self-contained) into `capture/`, as the
   scene code was ported. The manager is one global for every output, so the
   port replaces the wlroots manager in `capture/manager.zig` rather than
   sitting beside it.
   * Each frame resolves its source through one function. A normal output
     uses its own committed buffer, so its behaviour is unchanged. A proxy
     uses the Head's committed buffer with a source box: the view's device
     rectangle, intersected with the requested region
     (`capture_output_region`) after translating it into the view.
   * The copy is a renderer blit from that box into the client's shm or dmabuf
     buffer, so it never reads outside the view.
   * `copy_with_damage` reports only the view's damage, translated.
   * `overlay_cursor` draws the cursor only while its hotspot is in the view.
   * `guardScreencopy`, the capture indicator and the sandbox filter apply
     as now.
   * Tests: grim with no arguments and with `-o DP-1.2` on a split display,
     checked against the distinct-colour fill. A damage-driven recording of
     one view must not wake when only its neighbour changes. The existing
     capture suites must pass unchanged on unsplit outputs.

   It can ship after Stage 2 and before Stage 3, or later. Until it lands,
   whole-desktop grim screenshots fail on any split display.

   **2c. Whole-display capture** (small to medium).
   * The capture socket, with clients marked at creation.
   * Its view in `global_filter.zig`, and the Heads' globals and xdg-output.
   * `REDIWM_CAPTURE_DISPLAY` in the session environment, and
     `[capture] capture_socket`.
   * The tests above.

   It needs no capture code of its own, because wlroots captures a Head
   natively. It can land before 2b, which gives screencopy-only tools the
   whole panel while single virtual monitors are still refused to them.
3. **Scale per monitor** (medium). Per-view scale, edge snapping, the device
   row warp at inner edges, `[[screens]] scale`, and cursor size per
   monitor. Tests for resampling while crossing and for the warp.
   * Implemented on `feat/virtual-displays`. Scales reload in place.
     The display retains its current mode if a requested change would make
     the active split smaller than the minimum monitor size. The headless
     integration suite checks scale feedback, capture geometry and pointer
     motion across the seam. Native FreeBSD and physical DRM checks remain
     open.
4. **Settings and taskbar** (medium). The percentage split editor, the
   per-monitor layout item, and taskbar and dock toggles per monitor. Share-
   picker entries per monitor and per whole display, with the portal moved
   onto the capture socket. The IPC and `rediwm-msg` commands; `outputs` also
   prints the capture socket's name.
   * The Displays editor, per-monitor defaults and shell controls, and
     split CLI are implemented on `feat/virtual-displays`. The capture
     socket and portal integration remain open.

Canvas per monitor is deferred to its own plan.

**Validation, every stage, both OSes:**

* **Linux:** the root `AGENTS.md` checks (Debug and ReleaseSafe,
  `zig build test`, the affected suites against a HEAD worktree).
* **Cross-build:** `tools/freebsd-cross/check.sh` from Linux after adding C
  files or headers.
* **FreeBSD:** on the HyprBSD VM, a native Debug and ReleaseSafe build,
  `zig build test`, and `tests/virtual_monitors.py` headless (see
  `docs/freebsd-build.md` for the runner). From Stage 1 on, the suites that
  touch frames, locking, capture and reconnects run on FreeBSD too, compared
  against HEAD there, since some fail on the VM at HEAD.

A stage is done only when both pass.

## Risks

* **Stage 1 touches the most delicate code:** frame pacing, late render,
  fifo, lock commits, idle blanking. It is a pure move, so keep it that way
  and prove parity before Stage 2 adds behaviour.
* **Capture isolation** is the privacy-critical part. Anything that copies
  from the Head's buffer for a proxy goes through the view source's
  rectangle; any new capture path needs the distinct-colour test.
* **The capture socket's admission** must stay as strict as the IPC
  socket's. It is the only new way into the compositor, so security-review
  that code like the IPC server.
* **Third-party capture compatibility:** between Stage 2 and 2b, tools that
  only speak wlr-screencopy fail on split displays. Ship 2b soon after
  Stage 2 if split displays reach users before it.
* **Apps that cache outputs** see a hot-unplug and two hot-plugs when a split
  changes. That is normal Wayland behaviour, but worth testing with
  Chromium/Electron fullscreen and with Xwayland games.
* **FreeBSD DRM is unqualified.** Until the port's DRM milestone, the DRM-only
  parts (cursor plane forwarding, mode changes, gamma, VRR and tearing) are
  verified on Linux alone. A FreeBSD-specific DRM fault there would surface
  late, so check them as soon as that milestone lands.
* **The 64-view mask** limits the number of monitors. A 2×2 split on three
  panels uses 12 of the 64 bits.
* **Holding a blur across views** (`holdingGlass` per Output, glass caches
  per view) needs checking in the damage-audit build.
