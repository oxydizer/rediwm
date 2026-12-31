# Clint desktop IPC v1

The canonical command table and parameter schemas live in
`src/ipc/commands.zig`. The two sockets use `protocol_parse.zig` and
`protocol_stringify.zig` for newline-delimited JSON. A request such as
`{"version":1,"id":"q","command":"windows"}` gets
`{"id":"q","Ok":{"Windows":[]}}` on a desktop without mapped toplevels.
Integer and string IDs are echoed. A recognized unsupported request gets
`Err: Unsupported` after authorization. Malformed envelopes can lack an ID.

Run `python3 tools/ipc_coverage.py` for the command-by-file index or append
wire names to select rows. Of 307 top-level Python modules at the base,
202 mention ipc_client. The following counts use static calls, wrapper
expansion and literal request dictionaries. They overlap and include some
helpers. They cannot establish which suites pass.

| Request (empty params) | Ok payload | Files |
| --- | --- | ---: |
| version | Version, Classic IPC version string 0.1.0 | 5 |
| windows | Windows, WindowData list | 157 |
| focused_window | FocusedWindow, WindowData or null | 27 |
| outputs | Outputs, OutputData list | 99 |
| workspaces | Workspaces, WorkspaceData list | 14 |
| get_state | State, GetStateResult | 7 |

Both hosts fill the same wire records synchronously on the compositor
thread. Clint uses live map IDs, includes dialogs and inactive workspaces,
and excludes unmanaged menus. App IDs and titles are client claims.
Wayland PID comes from peer credentials. Xwayland's bridge PID is omitted.
Output zero owns the bar. Workspaces switch together and use the primary
head name. Without that head no slot reports focus or visibility. The
fixed view has zero camera range. Classic-only fields such as tiling
trees and scanout diagnostics keep schema defaults in the initial fixed-view implementation.
The native Scrolling strip below now supplies live column and viewport readback.
The session ID lasts for one IPC server. Use window waits for completion
and subscribe to events for changes. A snapshot alone cannot confirm that a
client has acknowledged a new size.

## Reconciled command discovery

The combined implementation uses the shared command registry. The two
forms of event subscription count as one wire command. Ask the running
desktop for `capabilities` or `describe_ipc` to see which routes the current
peer and build can use. The static index in `tools/clint_ipc_contracts.json`
also includes private fixtures and partially implemented commands.
Run `python3 tools/ipc_coverage.py --matrix` from the checkout root
to see which Classic tests depend on missing commands or wait predicates.

All 125 v1 names have a dispatch route. This includes the 16 session,
display, gesture and service commands added after the initial #941
reconciliation. The request and action switches are exhaustive. The
coverage matrix distinguishes partial implementations and test-only
commands from ordinary commands. A complete name inventory does not
establish that every option or Classic test works.

- Ordinary clients can observe and manage windows, subscribe to filtered
  changes, open Start or the launcher, and update supported preferences.
  A completed `reload_config` returns Handled. Read `get_config_status`
  or subscribe to `config_loaded` for the result of the read.
- Synthetic input, captured pixels and frame receipts require an authorized
  private test build. Read-only simulated-seat inspection can also run
  with automation disabled on a verified fixture card.
- The socket remains private to the session user. Lock and sandbox checks
  apply before publishing or draining queued window snapshots.

## Qualification

Run `zig build -Dnative-desktop=pixman test-native-ipc-read` in Debug and
with `-Doptimize=ReleaseSafe`. The native suite also runs the real socket
test. On a socket-capable runner use the native Settings fixture in
`nix/native-check.nix` (`tests/native_scene/kms.py --settings-only` with
the native desktop and Settings installed together). It shares the empty
desktop contract with Classic's `tests/ipc_automation.py`, then checks
Settings identity, simultaneous connections, lock, disconnect and unmap.

## Window waits

The four ordinary window predicates now work with automation disabled.
Only a qualification build with `-Dnative-test-waits=true` and
`[ipc] automation = true` at startup admits private presentation waits.
The existing session socket admits same-UID peers in the private runtime
directory. Sandboxed callers cannot use the observer, even with an IPC
grant. Turning automation off revokes private pending presentation waits;
enabling it after a disabled start requires a restart.

The v1 `wait_for` subset uses the Classic parser, result and timeout text.

* `window_mapped` includes hidden workspaces. An explicit map ID takes
  precedence over app ID and title. Otherwise both supplied strings must
  match exactly. These are client claims.
* `window_closed` requires the map ID to disappear. Losing visibility alone
  never satisfies it.
* `window_focused` follows the seat's keyboard focus to its mapped root
  on a visible workspace. Without an ID it requires cleared keyboard focus.

A client owns at most 16 pending waits, each with one monotonic deadline
and owned correlation ID and filters. A window or workspace change queues
at most one idle read after dispatch. There is no frame request or periodic
check. Timeout wins at the deadline. Disconnect removes timers. A lock,
lost seat, suspension, changed capture epoch or missing output fails closed.
There is no v1 workspace-change predicate. Geometry and wallpaper waits
still require independent settlement and presentation evidence.

In the 307 top-level Python files, 31 use these three literal predicates
directly (24 mapped, 21 closed, 7 focused, overlapping). This does not
make whole suites portable. For example, animations.py also needs catalog,
wallpaper, input and frame support. Run `test-native-ipc-read` for the
socket-free Wayland event-loop and linked scene tests. The release-safe
Settings fixture in `nix/native-check.nix` enables the flag only on its
private binary and sets `REDIWM_TEST_WINDOW_WAITS=1` for the Python driver.
That environment variable alone cannot enable the observer.

### Private presentation barriers

The same private qualification option implements `wait_for_frame` and
`wait_for(output_frame)`. Both now wait for actual presentation of a
transaction submitted after the request, on the named or any active
output. They share the same peer limit, timeout, permission and
revocation rules as the window waits. Unknown names fail immediately.
A layout replacement invalidates pending frame waits and queued replies.
The result uses the existing v1 envelope, including the output name,
monotonic elapsed milliseconds and a session sequence for `wait_for_frame`.

* KMS: a ticket is attached only to an accepted asynchronous page-flip
  submission. The matching controller flip consumes it; modesets,
  retained frames, cursor-only updates and abandoned submissions do not
  qualify. Check layout revision, connector identity and capture epoch
  before reporting presentation.
* Nested: request a separate `wp_presentation_feedback` at the actual
  buffer commit, including GPU-ready commits, not before attaching a
  potentially cancelled GPU buffer. Ignore parent frame ticks and
  discarded feedback. At most 16 observer-only feedback objects may
  be outstanding. Missing presentation protocol support fails closed.
  Observer allocation failure does not fail rendering.

Unlike Classic's wait, Clint does not request an extra frame. Tests
must arrange an actual state-changing workload while the wait is pending.
An idle desktop times out; a callback without presentation is not a
successful receipt. No periodic polling, wake or frame obligations are
added to either backend. The default binary has no observer callbacks;
a qualification-enabled binary still needs startup/runtime automation
and an unsandboxed peer.

The socket-free IPC regression matches two overlapping waits and rejects
unknown outputs, stale tickets, wrong outputs, layout changes and
discard/timeout. The actual nested model test proves that parent ticks
and discarded or replaced submissions cannot complete an observer; the
existing disabled-observer replay retains its original hash. Physical
KMS and real nested Wayland-socket tests remain separate qualification.

## Native shell details

`get_shell_state` reads Clint's existing taskbar geometry; no layout or
paint is requested. The returned rectangles use global logical coordinates
(the primary output origin plus the painted bar and control positions).
An empty or hidden bar has no taskbar entry; an overflowed or hidden chip
has no entry. A configured status item can have a null box when there is no
live control; an unimplemented desktop-mode control is not advertised.

Clint currently owns one bar on head zero. Selecting a secondary output
still returns the primary taskbar but no primary-only Start, Power, or
embedded Settings panel, as Classic's output filter does. An unknown
output reports the named error. The regular external Settings application
is a normal window, not the legacy embedded control-center panel. The
Start search string remains private. No absent polkit panel, urgency state,
or desktop-mode feature is fabricated. Aggregate get_state shares the
panel summary without allocating the chip and tray lists.

The focused fixture checks a negative output origin, global start and
chip rectangles, the live clock status item, an omitted overflow chip,
selection of another output, settled state, and hidden-bar handling.

## Private simulated-seat motion

`move_cursor` and `move_cursor_relative` are available only in a
qualification build that explicitly enables `-Dnative-test-input=true`,
with `[ipc] automation = true`, an admitted unsandboxed same-user peer,
an active seat and the existing simulated KMS fixture. A verified login
can never activate this port. The configuration is checked again at each
request. Neither the default binary nor the ordinary nested or physical
session grants synthetic input.

Classic and Clint use the same pure wire-coordinate conversion.
The absolute request uses the named output's *logical* coordinates and
rejects out-of-bounds or unknown outputs, matching Classic. Relative warp
uses the current seat position, then the existing output clamp and seat
motion path. Motion passes through normal pointer constraints, focus,
grab and repaint dispatch. It does not produce relative-pointer deltas
or impersonate a physical hardware sample. No key, button, text, pixel
or new device authority is included. The real simulated Settings fixture
uses these two requests for its first scale-selection click (the existing
fixture still supplies the physical button), and checks the actual saved
scale. This test needs a socket-capable runner.

Button actions still need held-input ownership and cancellation. Do not
synthesize releases into a newly focused window or lock screen after the
request owner has disappeared.

### Private fixture keyboard
The `key` route uses the same direct-seat key handler and XKB state as the
simulated keyboard. It is available only with the private input build option,
the managed simulated KMS fixture, active unlocked automation and an
unsandboxed peer. No production input authority is added. A single connection
owns a chord; a second cannot press or release its keys. Duplicate and unmatched
transitions are errors. Keymap updates wait for all the private keys, including
consumed shortcuts. Real fixture keyboard events cancel the private chord
before handling the real event. External focus transitions, layout relocation,
lock/reset, device removal and disconnect retire it. Cancellation never accepts
a switcher or runs the shortcut release handler. A focus transition directly
caused by an authorized key event follows ordinary seat semantics. No polling
or presentation scheduling changes. `key_press` and `type_text` also use the private seat.

### Private fixture navigation

With `-Dnative-test-input=true`, the managed simulated KMS fixture accepts
`swipe`, `pinch` and `hold` over IPC v1. Automation must be enabled at startup and
remain enabled. The seat must be active and unlocked. Even a sandbox with
an IPC grant cannot use these commands. Swipe and pinch exercise native desktop navigation.
A hold begins or ends a Wayland gesture on the pointer's client. Changing
the window or crossing the lock boundary cancels delivery. A disconnected
caller cannot leave the gesture active. Hold has no update phase.

Use one socket for `begin`, any `update` requests and `end`. Only one gesture
can run on the seat. Supply `fingers` at begin (the Classic default is two).
Later phases can omit it or repeat the original count. Only end accepts
`"cancelled": true`.

* `swipe` requires three fingers. In Canvas it pans at the configured
  speed, including over ordinary windows. In Scrolling it moves the strip
  on the starting output along its configured axis. Supply a nonzero
  movement on update only, with each of `dx` and `dy` within ±4096. The
  native viewport can clamp movement at its limits.
* `pinch` requires at least two fingers and empty space on a supported
  single-output Canvas. Update with a positive, finite `scale` relative
  to begin. The pointer anchors continuous zoom. End snaps to a configured
  step. Rotation and translation are unsupported. Both gestures respect
  native input preferences, grabs and panel ownership.

Cancellation or owner disconnect restores the starting view while the
lease is valid. A real input event takes precedence. Lock, seat reset,
output or layout changes, workspace switches, reloads and semantic camera
commands retire stale navigation. An old end cannot undo a newer view.
`get_input_state.has_active_sequence` includes native navigation.

An absent route returns `Unsupported`, as do nonzero pinch translation or
rotation. A locked session returns `SessionLocked` and a sandboxed caller
on an enabled route gets `PermissionDenied`. Conflicting input or a foreign
owner returns `Busy`. A missing sequence returns `NoActiveGesture`.
Invalid phase data or finger counts return `InvalidRequest`, and excessive
swipe deltas return `InvalidCoordinates`. A refused native begin or expired
seat authority returns `Unavailable`.

Run `REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman python3 tests/native_scene/ipc_gestures.py`
with the private binary in `zig-out/bin` or set `REDIWM_TEST_CLINT_BINARY`.
The test checks camera values, real XDG window positions on two strips,
peer isolation, input conflicts, lock, disconnect, reload and hotplug.

### Private fixture screenshot (first tranche)
`-Dnative-test-capture=true` and the private wait option are both required,
with the same managed simulated KMS seat, active automation and unsandboxed
peer checks. The output-only `screenshot` contract accepts a named head or
the first active head. Cursor, crop, window and isolated modes are refused
until implemented. Uses the existing one-shot capture slot and selected
head's actual presented ticket, never the latest unpresented framebuffer.
The shared PNG worker handles encoding and no-replace publication of an
explicit absolute destination. Inline data is capped by the existing IPC
reply budget; larger captures require a path. No notifications, clipboard,
history, or recurring timer are added. Peer disconnect cancels acquisition;
lock, layout or epoch loss revoke replies. As with the existing screenshot
worker, an explicit save of pixels already acquired before revocation may
finish on disk; no new pixels are taken from a locked or revoked session.

### Running existing Python integration tests against Clint

The first shared launcher uses the real native desktop with the noninstalled
DRM, libseat and libinput fixture. It never opens a physical display or input
device. The original Classic launcher remains the default.

```sh
REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman \
  REDIWM_TEST_CLINT_BINARY="$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop" \
  python3 tests/native_scene/ipc_suite_smoke.py
```

Build the private native fixture with `-Dnative-kms=true`,
`-Dnative-test-waits=true`, `-Dnative-test-input=true` and
`-Dnative-test-capture=true`. The smoke test uses the existing
`spawn_compositor`, IPC client and socket discovery helpers and checks
one and two 1280x720 outputs, an actual accepted wallpaper scanout and
captured pixels. It does not assert feature parity for unrelated tests.

Use these same environment variables with a Classic integration script that
uses the common launcher. Tests that launch their own compositor or require
different display geometry, renderer or protocol semantics still need an
explicit adapter. Output names are the real names (`NATIVE-1` and
`NATIVE-2`), not Classic aliases. Pixman is the default adapter;
GLES2 and Vulkan require explicit isolated software or offscreen-device
qualification, as described below, otherwise the request fails explicitly. The default session bus points
to an unavailable private endpoint, unless a test supplies its own bus.
The launcher preserves the Classic test-only automation override in the
isolated config; it does not add synthetic input to installed builds.

`tools/ipc_coverage.py --matrix` is a static prioritization report. A
candidate without known missing literal IPC calls is **not** an
end-to-end pass. The shared test must actually run on Clint and satisfy
its behavioral assertions.

### Private scene hit-test subset

The private qualification observer also accepts the Classic `hit_test`
query. It uses an explicit output or the pointer's output (primary fallback),
then applies its logical origin before inspecting
the existing stack. Pointer routing and inspection share one applied
scene picker with client input-region and workspace checks. Read-only
inspection changes neither hover nor layout and requests no repaint.
It reports managed windows, layer / IME / unmanaged surfaces, the
desktop background, basic taskbar targets and basic visible panel roles.
Unknown compositor-owned leaves, unsupported panel roles and a stale
panel model fail explicitly; no window behind a blocking leaf is leaked.
Popup child widgets and notification IDs, chrome, preview widgets and
Classic-only surface roles are not covered by the initial subset.

This requires the qualification build, a verified simulated seat and an
unsandboxed peer. The ordinary production socket refuses this query.
The simulated seat can inspect a hit without generating input. The
automation-enabled observer additionally fences the applied layout.
The real one- and two-output shared IPC launcher checks the
background and a focused mapped client's center using live geometry.

## Private external Settings launch

The simulated KMS test adapter accepts `open_control_center` (optional page)
and `close_panel` for control_center only, with the same explicit test
input permission and active-seat checks as the earlier private input routes.
It launches the actual installed rediwm-settings via the existing worker,
or raises the existing mapped window and forwards an explicit page. Close
sends the real XDG close request, not destruction or an IPC-only transition.
The opened/closed wait observes the mapped XDG Settings/welcome identity;
the existing window-change notifier completes pending waits and no frame is
requested by a wait. The Python helper continues waiting for the actual
Settings inspection socket to settle and reads the actual page from it.

The tested base uses client-side AppKit decoration, so the shell state
reports the committed Settings content box excluding the configured AppKit
titlebar height. The titlebar's physical pixels are not used to scale
widget positions. When Clint negotiates server-side decoration this path
must use the actual negotiated mode; no independent titlebar geometry may
be introduced. The smoke fixture opens, reads, uses real widget input,
switches pages, checks one mapping and process, and closes.

## Semantic window and workspace actions

The session-user IPC socket routes `focus_window`, `close_window`,
`maximize_window`, `minimize_window`, `restore_window`,
`fullscreen_window`, `switch_workspace` and `move_to_workspace` to
the actual native seat and window operations. These are ordinary semantic
requests, not synthesized input. The session lock and IPC sandbox grant
remain required; unavailable seats, active grabs, switchers and menus refuse
the action. Private simulated input, key/button leases, screenshots and
presentation waits are not enabled by these commands. In a private fixture
the preexisting focus adapter retains its tighter admission checks.

Window IDs are live map IDs. An unmapped or removed ID cannot operate on a
replacement. Close sends the real protocol close rather than destroying a
client; a separate wait observes eventual unmapping. Maximize is idempotent
and restore exits minimize, maximize or fullscreen. Fullscreen toggles;
explicit output selection is still unsupported rather than silently ignored.
Clint's numbered workspaces switch together across outputs. IPC moves
follow the named window to its destination as in Classic; owned dialogs travel
with their root. The native keyboard move retains its separate stay-on-source
behavior and destination focus memory. These are native fixed-view semantics, not a claim of Classic's
per-output or canvas geometry parity.

The capabilities query reports only implemented routes, including private
fixture routes solely when configured. The event stream is partial: clients
receive an initial state snapshot and coalesced window lifecycle, focus and
geometry changes (optionally filtered by window ID). Settings-only subscribers
retain their existing behavior. A filter can also request config outcomes.
Other event families and output filters are
explicitly unsupported; desktop streams disconnect on lock and must reconnect.

The coordinate move route supports settled, visible floating XDG owner groups
and named live outputs. It refuses busy, fixed-layout and Xwayland windows;
no late configure can silently override an acknowledged move. Unreachable
positions are fitted to the current work area. Temporary Classic/split mode
and per-workspace floating/default/split layout changes use the native layout
engine. Temporary gaps, floating and workspace toggles, and supported split
rotation/swap/resize operations use the same native policy. Persistent mode
and gap edits now use the serialized native configuration lane. Bounded
per-output Scrolling and bounded single-output Pixman/offscreen GLES and Vulkan Canvas support are qualified below.

The compatibility index records the newly routed commands, but remains a
static dependency index: neither a recognized request name nor a successful
acknowledgment proves all Classic integration tests pass.

### Native controls and discovery

Window sizing sends a real XDG configure and reports the subsequently committed
geometry. Per-window Always on Top uses the native scene stacking policy; a
runtime pin override survives title/app-ID rule refresh and is cleared at
unmap. Fixed-layout and Xwayland resize remain outside this contract.
Display configuration reuses the native Settings output transaction,
including save/readback and rollback on failure. Keyboard-layout and source
queries enumerate the actual native model, and selection uses the native
seat's admission policy. The fixed camera query returns the non-pannable,
100-percent viewport. Runtime and discovery report Clint, the active renderer,
and the implemented command schemas rather than claiming wlroots or all of
Classic's commands.

### Floating XDG pairs, geometry undo and window zoom

These four v1 actions use the ordinary session IPC grant. The lock, live
sandbox allowance, active seat and grab checks apply with automation off.
The private test build adds pixel and pointer evidence. All four commands
remain partial in `tools/clint_ipc_contracts.json`.

* In Classic mode on one output, `tab_group_join` takes two settled, visible,
  independent floating XDG windows on the same workspace with the same
  committed client size and pin state. Resize and wait for
  `window_geometry_settled` first if their sizes differ. The `into` window
  keeps its place and stays in front. Both map IDs remain in `windows` with
  `tab_group_front` and zero-based `tab_group_index`. A repeated join can
  change the order. A third member returns `TabGroupFull`.
* Each client retains its own taskbar entry and decorations. Use either
  entry, `focus_window` or `restore_window` to switch. Only the front can
  receive input or appear on the output. Moving the front carries its peer,
  including to another workspace. `tab_group_leave` separates either member
  in place. Closing addresses one client. The pair dissolves on unmap,
  incompatible client size or placement, or a change to an automatic or
  Canvas layout. There is no combined titlebar, client tab publication,
  drag between strips or group resize.
* `undo` consumes one successful floating XDG move or resize in Classic or
  Canvas, including a move to a named output. Only independent, unzoomed
  windows qualify. It preserves focus. A pending configure returns `Busy`.
  Wait for settled geometry after a resize and after undoing one. A lost
  mapping, changed workspace, output layout, lock or seat epoch, or a
  different committed box invalidates the saved operation. Empty history
  returns `NothingToUndo`. Focus, zoom, camera, grouped and tiled edits
  have no undo history.
* `set_window_zoom` accepts the configured subset of v1's 55%, 70% and 85%
  steps and a 100% reset on a single unit-scale, unrotated SDR Pixman
  Canvas output. The cursor anchors the change within world bounds.
  Window rows and debug data retain unscaled logical sizes and report
  `zoom_percent`. The root and subsurfaces share the window transform
  followed by the camera transform. Input inverts those same projected
  edges. Leaving Canvas or losing compatible scene state clears the scale.
  Reset before interactive resize or isolated window capture. Output
  capture uses the composed image.

The private `ipc_windows.py` fixture uses three XDG client implementations,
a Wayland session lock and the simulated libseat disable/enable path.
`ipc_suite_smoke.py` checks named-output undo with automation disabled.
These checks exercise simulated KMS only. To reproduce the Pixman checks
from `nix/native-check.nix` with Zig 0.17.0, run

```sh
export TMPDIR="$HOME/.cache/rediwm-window-tests"
mkdir -p "$TMPDIR"
zig build -j1 -Dnative-desktop=pixman -Dnative-kms=true -Dnative-apps=true \
  -Dnative-test-waits=true -Dnative-test-input=true -Dnative-test-capture=true \
  -Doptimize=ReleaseSafe -Dcpu=baseline --prefix zig-out/native-settings-ci \
  test-native-ipc-read test-native-suite native-settings-app
export PYTHONPATH="$PWD/tests" REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman
export REDIWM_TEST_CLINT_BINARY="$PWD/zig-out/native-settings-ci/bin/rediwm-native-desktop"
for suite in ipc_suite_smoke ipc_dump_buffer ipc_windows ipc_canvas ipc_scrolling; do
  REDIWM_CANVAS_TEST_CAPTURE=1 python3 "tests/native_scene/$suite.py" || exit 1
done
```

## Ordinary window observation waits

The normal process now admits the four window observation predicates
(mapped, closed, focused and geometry settled) without the automation
setting or private test flags. These observe live window/seat state with the
same generation and queued-response lock fencing, deadlines and disconnect
cleanup; they do not create a frame or send input. Wallpaper/presentation
waits and screenshots retain their private qualification gate and recheck it
on delivery. Sandboxed callers still cannot subscribe to a wait lease.

## Native inspection and scoped fixture commands

The verified simulated seat exposes `hit_test`, `get_widget_tree`,
`list_panels` and `get_input_state`. Hit tests follow the selected output
and use the same scene picker as real input. The widget tree describes
applied taskbar controls, workspace choices and supported retained menus.
A pending paint can return Busy. Read the new tree after a layout change.
The input adapter reports the caller's own held keys and buttons when
synthetic input is enabled. The read-only simulated seat can instead
observe the fixture keyboard with automation off.

`get_scene_tree` reports node type, enabled state, relative coordinates
and child counts. The traversal stops at 4,096 nodes or 64 levels of depth.
`get_layer_surfaces` reports the committed role and geometry and omits
retired surfaces.

The new mutation commands never use a production input device. All are
bound only to the existing simulated-KMS private test fixture with automation
enabled, existing sandbox exclusion, session/seat/lock checks, and lease
cancellation. `key_press` resolves an XKB name using the active keymap;
`type_text` preflights a bounded printable ASCII string and resolves each
key and optional Shift from that keymap. Unicode/IME, composing or concurrent
physical/leased chords are explicitly unsupported. Widget hover/click
resolves the actual visible taskbar node, verifies topmost hit and live
native panel hover after warp, and refuses open-menu/occluded/stale/held
input states. Clicks use primary button, or secondary on chips and middle on
volume. Scrolling supports continuous and finger input. Drag sequences
hold a caller-owned button lease across event-loop steps and retire it
on cancellation or disconnect.

Arbitrary panel controls, crop/window/cursor
screenshot variants and production synthetic input remain
unsupported. `sample_pixels` and `dump_buffer` are private-fixture routes
described below, not production commands. The device-free socket proof is
`REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=pixman python tests/native_scene/ipc_inspection_parity.py`
against the actual native desktop binary built with private test options.

### Client UI inspection in the simulated fixture

`get_client_tree` asks the application for a fresh read-only snapshot.
Clint creates the `rediwm_client_inspection_v1` global only at startup with
the private capture and wait options, a managed simulated KMS seat,
no verified login and `[ipc] automation = true`. Ordinary builds and
automation-disabled starts omit both the global and the IPC capability.
Only unsandboxed IPC peers can query it. Turning automation off at runtime
revokes pending queries and hides the capability. Existing Wayland objects
can remain bound but receive no new requests while disabled.

Pass a live `window_id` (or `id`). The exact XDG toplevel surface must
own an inspection object. An absent map returns `UnknownWindow` and a
mapped window without a publisher returns `ClientInspectionUnavailable`.
Only the requested object and serial can answer. The shared snapshot parser
checks the assembled JSON before IPC serialization. Coordinates are logical
pixels local to the client. The default range describes visible entries.
Use `entry_offset` and `entry_count` for a page of up to 256 entries.

Each peer can hold eight requests, each window four. One deadline per
request defaults to 2,000 ms (`timeout_ms` accepts 1 through 10,000).
Chunks are limited to 3,072 bytes and a complete snapshot to 65,536 bytes.
Disconnect cancels a peer's requests. Unmapping or losing the publisher
ends pending queries with `ClientInspectionClosed`. Lock, seat loss and
capture epoch or layout changes invalidate pending and queued snapshots.

Run the device-free test with Files, wayland-info and the private desktop.

```sh
zig build -j1 -Dnative-desktop=pixman -Dnative-kms=true -Dnative-apps=true \
  -Dnative-test-waits=true -Dnative-test-capture=true files native-settings-app
REDIWM_TEST_BACKEND=clint python3 tests/native_scene/ipc_client_tree.py
```

The test uses real Files windows and a nonpublishing client claiming the
same app ID. To check a simulated KMS build without the private options,
set `REDIWM_TEST_CLINT_BINARY` to that desktop and pass `--unqualified`.

### Desktop services

The session IPC socket now reads the real native asynchronous audio manager,
and controls master volume/mute and playback stream volume/mute using its
existing operations. Replies acknowledge submission; the audio state and
sound-server readback report the actual subsequent state. A disconnected
manager, missing default device (for master mutations), invalid volume, or
missing playback stream refuses the request. The native notification manager
supplies its owned history and single preview, rather than a fabricated list
of Classic toasts. Dismissal and action invocation validate live records
and action keys; DND and clear follow the native history/presentation
policy. External notification daemons are not controlled by these routes.
Both service families remain partial parity: no Classic notification event
subscription, no full Classic toast presentation fields, and no new audio
server connection policy.

Theme discovery enumerates the actual live widget palette and the standard
theme-pack catalog. Touchscreen discovery uses the same device enumeration,
persistent IDs and output mapping as native Settings; devices absent from
that backend are not fabricated. These service reads and mutations are
session-lock and IPC sandbox-grant gated; queued read snapshots also retain
the transport's existing authorization fence. System service controls and
night-light are not implied by these command routes.

The device-free service IPC smoke test runs the actual native compositor
with the existing simulated KMS seat, private PipeWire/Pulse server and
private D-Bus notification bus. It verifies master and stream volume/mute
via server readback, notification action emission, history closure, DND
and clearing, and the real theme/touchscreen query wire formats. It does
not touch physical audio, input devices or the login's notification bus.

Wallpaper readback now tracks the configured selection and worker-resolved
source, the actual successfully decoded image's source path/dimensions, and
whether the requested source failed and the default was selected instead.
The source travels with the immutable worker snapshot and is copied with
the installed image metadata. Even equal image pixels can have different
source paths. The query does not resolve files on the compositor thread.
Reloaded configuration is distinguished from the last loaded image; a
successful image readback is not a physical scanout/presentation receipt.
The private IPC fixture separately checks valid image provenance, a new
name with identical pixels, invalid-image fallback, and recovery.

### Persistent appearance transactions

`theme.apply` selects an installed or embedded pack while retaining personal
overrides. `set_wallpaper` with persistence enabled edits the wallpaper
preference on the same serialized config lane as native Settings. Both
build a complete candidate config and prepare the effective palette before
the checked atomic replacement. An invalid pack or image, mismatched
readback, or conflicting config writer leaves the prior file and effective
appearance untouched; neither route writes the external `REDIWM_THEME`
overlay. Wallpaper validation uses the existing isolated file decoder and
does not silently save a bad image. The reply acknowledges the validated
preference and applied config; the desktop worker decodes and paints the
image separately. `get_wallpaper` reports that actual later state and any
fallback, including when an external file changes after validation.
`persist=false` wallpaper remains explicitly unsupported rather than making
an unrequested permanent edit. Theme installation/removal and temporary
appearance overrides are not included.

Sound event discovery (`get_sounds`) uses the extracted shared Classic
sound-theme resolver: the user's theme roots, bounded inheritance, the
freedesktop fallback, authoritative disabled markers, and the configured
event/overall enable preferences. `play_sound` uses that same catalog
and queues the exact paplay arguments through the actual native tracked
child worker (no shell). It refuses playback if the native audio manager
was not admitted, the sound server is disconnected, or a default sink is
not known. A queued response has a null PID: it acknowledges the request
rather than inventing a running process or confirming audible output.
Unknown, unavailable and disabled events are refused. The private service
fixture runs a policy-only WirePlumber instance with no hardware monitors,
observes the real silent paplay stream and its event role routed to its
own null sink, and observes the stream drain. The no-audio touch fixture
also verifies playback is rejected when the manager is not admitted.

Persistent `set_accent_color` shares the checked appearance transaction:
the requested color is serialized by the same writer as Classic, both the
candidate config and effective palette are validated, and only then does
the atomic replacement occur. A higher-precedence external REDIWM_THEME
accent is refused as `AccentOverridden` rather than saving a setting that
could not become effective; the overlay is never rewritten. Temporary
accent-only changes remain explicitly unsupported.

`set_touch_mapping` accepts exactly one connected touchscreen with a
stable persistent identity. It prepares a checked config candidate through
the shared input-device patcher, preserves unrelated records, and applies
the normal native input reload. Explicit absent connector names suspend
the touchscreen instead of guessing another display, and `auto` removes
only its output assignment. The reply acknowledges the validated config;
the existing seat refresh applies its real mapping, which
`get_touchscreens` reports separately. Unknown/unplugged or ambiguous
identities and invalid connector names are refused. The private KMS
fixture adds a synthetic touchscreen to the actual libinput interposer,
assigns it across the two simulated displays, observes absent-output
suspension and auto recovery, and verifies competing-save failure and
unplug rejection.

`set_cursor_theme` changes the live Xcursor theme and size through the same
loader and seat refresh config reload uses. It does not write the config
file. `get_input_state` reports that live name and size. `get_settings_state`
keeps the saved selection. A name the loader cannot turn into a default
cursor, a name that cannot fit the Classic theme buffer, or a size outside
1..256 is refused and the previous theme stays installed. The seat must be
able to refresh immediately; a held key returns Busy and does not swap.
Hyprcursor ids are refused rather than recorded, so picker and reload
fallback for a native cursor are not available. An unchanged selection does
not reload unless `force` is set. New clients inherit the resolved theme
through the existing child environment update. This is partial: no Hyprcursor
raster, no config write, and no `[ipc] automation` gate.

The isolated fixture is `tests/native_scene/ipc_cursor_theme_smoke.py`. It
runs the native desktop with a private cursor path. After the seat refresh
the compositor logs the installed image size, hotspot and first pixel; the
fixture checks that record, the live input state and the untouched config.
A broken or missing theme is refused even when the system default is installed;
explicit inheritance remains supported. An unusable name, an out-of-range size,
a held key and a Hyprcursor id leave the file and the live theme unchanged.
A changed saved selection supersedes the live request.

The private wallpaper IPC fixture applies a disposable theme, verifies
personal accent and external theme overlay preservation, updates and
resets wallpaper, and proves invalid paths, malformed image files,
unknown pack IDs, unsupported temporary edits and an occupied config save
reservation leave disk and live appearance unchanged.

`wait_for(notification_count)` uses the native manager's live retained
notifications (non-closed records with a live lifetime), with Classic's
exact case-sensitive app-name/summary filters and count equality; omitting
count waits for at least one. This is deliberately partial parity: Classic
counts active toasts, while Clint presents at most one toast preview and
keeps multiple live notifications in its retained deck, including during
DND. Closed history is not counted, and external notification daemons are
not observed. The native manager's change callback wakes the ordinary IPC
observation mechanism, without polling or injecting fake notifications.
The isolated private D-Bus fixture covers a pending filtered wait, immediate
matches, exact-case mismatch timeout, dismissal, DND with two live quiet
records and clearing to zero.

## Presented sample pixels, rule/capture readback and real menu counters

`sample_pixels` reads the already presented SDR software scanout from
the verified simulated display. The request uses physical output-relative
coordinates and accepts at most 32,768 pixels. Raw and converted requests
return the same ARGB bytes. A pending flip can return CaptureUnavailable.
The request needs the private capture and wait options and automation.
A stale or revoked response cannot drain queued pixel bytes.

`dump_buffer` is fixture-only metadata on that same private simulated-KMS
port (capture and wait options, automation, unlocked session, no sandbox).
It reports the committed Pixman image of the visible native taskbar, or of
the shared menu buffer while the Start menu or power menu is the active
painted menu: width, height, stride, `argb8888`, output scale, premultiplied
true, and `data: null`. The taskbar and Start rasters use physical output
edges at fractional scales. Power uses logical dimensions. No pixels are copied. A hidden or uncovered
panel, a menu that is not the one painted, a missing image, a non-primary
output, and an unknown output are refused (`NoTaskbar`, `StartMenuNotOpen`,
`PowerMenuNotOpen`, `BufferNotAttached`, or `NoOutput`). There is no native
server-side decoration buffer, so `titlebar` is `WindowHasNoServerDecorations`
for a live window and does not invent chrome. Other targets are
`UnknownTarget`. The command is absent unless the private port is installed.

`match_window_rules` is the same pure configuration resolver and projection
as Classic, including hypothetical XDG/Xwayland identities and open-only
properties. It does not claim those properties are implemented by Clint.
`get_window_rules` recomputes the matching configured indices from the exact
native XDG identity and reports the actual FLOAT/TILE/PIN rule flags and
runtime pin override. Open rules and opacity/decorations/skip-taskbar remain
null because the native rule application does not implement them. The
Classic open-phase-before-app-id flag is false because no such phase exists
in this backend. Unknown windows and unsupported Xwayland mappings are
refused.

`get_capture_state` reports real active, still-valid ext-image-copy capture
sessions from the native session ledger, including window token or named
output, plus the actual painted taskbar capture indicator. It does not count
the one-shot screenshot/fixture sample, invent a pending recorder session,
expose pixels, or claim a last-failure field that native capture does not
currently maintain globally.

`stop_all_capture` uses the native capture authority, not synthetic clicks.
It stops the shell-managed recorder (including pending preparation), retires
a pending shell screenshot, stops existing image-copy roles and invalidates
old source descriptors and staged presentation tickets through the capture
epoch. Native clients receive the protocol stopped event and retain their
unrelated windows, unlike Classic's disconnect fallback. A fresh authorized
source can capture again; this does not disable future capture or revoke
already saved files. A pre-stop image already handed to the disk worker may
finish saving. Unsupported backends, locked sessions, and ungranted sandbox
peers are refused. The real simulated output and window capture fixture checks
two concurrent sessions, both stopped events, indicator retirement, an
unchanged mapped window, and fresh post-stop capture with automation off and on.

`get_panel_stats` counts successful native compositor menu paint callbacks,
their measured monotonic duration and actual Pixman allocation bytes (stride
times height); it does not count taskbar, client Settings windows, desktop,
lock prompt, tooltip or unrelated rendering work. The native menu currently
allocates a fresh buffer on each repaint, so reused bytes remain zero rather
than fabricated. Reset clears these counters only, without requesting a
frame. This is scoped native panel instrumentation, not full Classic
performance reporting.

### Native performance telemetry (partial)

`get_performance_stats` uses the existing `PerformanceStats` envelope with
`scope: "clint-native"`. Classic's serialization is unchanged. Native
counters report actual repaint requests, executed render dispatches, damaged
dispatches, the bounding rectangle's pixel area (not the exact damaged pixel
count), and monotonic wall duration of render dispatch including composition
and publication work (not GPU execution, CPU usage or frame latency).
Taskbar and menu counts/time cover successful raster callbacks; taskbar raster
area counts all pixels handed to that painter. Menu allocated/reused bytes
and paints share the `get_panel_stats` instrumentation.

Managed KMS additionally reports accepted queued flip submissions
(`output_submissions`), completed flip callbacks (`output_commits`),
synchronous real-content modesets (`output_modesets`), attempts returning
failure (`output_failed_submissions`, not a raw DRM error count), and kept
frames (`output_skipped_commits`). These fields are absent on nested
backends, whose presentation transactions differ. Counts aggregate heads;
no estimated FPS/deadline misses from sparse, event-driven submissions.
Reset clears these live IPC counters without repainting or resetting the
physical benchmark trace. In-flight submissions may complete after reset,
so submissions and completions count their independent observed events.

Unmeasured Classic titlebar/footer/edge, application/icon/effect/animation,
GPU timing, and per-stage percentile metrics are absent, not zero-filled.
Both routes use existing authenticated IPC and lock guards; these aggregate
counters do not require fixture automation or expose client pixels/text.
`rediwm-msg perf` labels the measured subset and absent fields explicitly.
The private simulated-KMS proof extends
`tests/native_scene/ipc_inspection_readback.py` to check actual render,
damage, paint, flip completion, counter reset, both routes refused by an
actual ext-session-lock client, and automation-off access.
This is a partial contract, not evidence of physical performance parity.

`tests/native_scene/ipc_inspection_readback.py` drives the actual private
simulated KMS compositor, checking rendered wallpaper ARGB on two outputs
and a real green Wayland client pixel, invalid coordinate/raw/automation-off
refusals, configured rule preview versus live applied flags, timed menu
raster/allocation counters and reset, and genuine output/window
ext-image-copy-capture sessions before and after disconnect on a single
output, including visible indicator checks. Ordinary metadata/counter routes
also work with automation disabled; the existing lock and IPC sandbox grant
checks remain in force.

## Per-output native Scrolling

Clint uses Classic's shared scrolling strip geometry, configured horizontal or
vertical direction, centering, gaps, width presets and actual XDG configure/ack
geometry. The taskbar selector, native Settings, keyboard shortcuts and semantic
IPC select the same layout. Focus reveals offscreen columns, and the existing
tiling actions can swap, resize, consume, expel and toggle floating windows.
Workspace strips retain their own state; a persistent mode edit replaces the
previous temporary layout. IPC reports actual columns and strip view, not a
fabricated Canvas camera.

The private simulated-KMS fixture `tests/native_scene/ipc_scrolling.py` exercises
four actual clients in both directions, stable workspace-menu widget identity,
real interposed keyboard focus, width changes, stack membership, workspace
isolation, Classic/Tiling transitions and persisted TOML. With multiple
outputs, each numbered workspace owns an independent shared strip per
connector identity. Offscreen tiles and their transient groups are clipped to
their owner's output for rendering, Wayland membership and hit testing.
Workspace switching stays synchronized across outputs. The legacy primary
strip fields remain intact; multi-output workspace readback additionally
includes `output_strips` (output name, columns, view, direction). A semantic
`move_window_to` with only `id` and `output` transfers an ordinary settled XDG
tile, and keyboard directional focus can move to the most recent eligible
window on the adjacent head at a strip boundary.

The same fixture now exercises two displays with differing scales and
orthogonal directions, independent views, tile transfer, offscreen exclusion,
keyboard focus across displays, synchronized workspace switching and private
DRM monitor unplug/reconnect. Both output page-flip queues must advance after
transfer. Independent active workspaces, drag-to-monitor, mixed workspace
layouts, momentum/animations, two-finger scrolling and physical/Xwayland
qualification remain outstanding.

Three-finger swipe navigation uses actual libinput touchpad events. The starting
connector identity and layout revision scope the swipe, and its logical-axis
delta uses the configured pan speed. Cancel restores the initial view; an
ended swipe retains the manually selected view until the user explicitly
focuses a tile on that strip. A pointer on another head cannot redirect the
gesture. Lock, grabs, shortcut inhibition, active menus, cover windows, device
removal and layout changes retire or refuse the lease. The fixture drives
horizontal and vertical gestures independently, cancels, moves the pointer
across heads during a swipe, and checks stale events after monitor removal.

## Bounded single-output native Canvas

Canvas qualifies ordinary XDG windows on one managed Pixman output, or one
managed scale-one, upright SDR GLES/Vulkan output with CPU scanout. A shared
Camera projects live scene leaves while shell and layers remain screen-fixed.
The scene projection and inverse hit coordinates agree for root and child
surfaces. Normal IPC exposes get/set/reset camera and pointer-anchored zoom only
when the native backend supports this projection. Selecting Canvas through the
native taskbar and saving the mode uses the same layout and config path.

The private fixture `tests/native_scene/ipc_canvas.py` covers panning a real
client off and back onscreen, 70% zoom, actual Wayland pointer and click
coordinates, fixed taskbar, maximization safety reset, return to Classic,
persistence, and presented RGB samples from clipped root and child surfaces.
Incompatible states reset or refuse the transform. GPU direct/overlay scanout,
multi-output projection, fractional/rotated/HDR GPU outputs, imported
DMA-BUF clients, complex popups/cover/constraints/IME, momentum,
animations and transformed isolated window capture remain unqualified.
Configured Canvas pan, camera zoom and camera reset shortcuts use the ordinary
native keyboard route. A three-finger libinput swipe pans from the starting
view while preserving world geometry, honors the configured pan speed and
`canvas_three_finger_pan` opt-out, supports cancellation, and uses the same
camera guard as IPC. The fixture checks actual keyboard and swipe navigation,
real inverse Wayland coordinates after a swipe, two-finger rejection and
disabled swipe behavior.

A physical libinput pinch of two or more fingers beginning on empty Canvas
uses the same shared Camera.placeZoom geometry as Classic. Its fixed starting
pointer/world anchor stays consistent with live client and child-surface
projection; the reported scale is continuous during the gesture, relative to
its beginning, bounded by the configured zoom floor and 100%. A normal release
snaps immediately to the nearest configured zoom step; cancellation restores
the starting camera. Panning with three fingers and pinching have separate
configuration switches: `[input] canvas_pinch_zoom = false` disables
empty-Canvas pinch (also honored by Classic's ordinary Canvas pinch).
Client-surface pinches are not taken by the compositor; client gesture
protocol forwarding is not implemented by this native increment. The lease
is retired by conflicting camera requests, keys, mode/configuration changes,
device/output removal or seat reset. No momentum or spring animation is
claimed.

The Pixman-via-simulated-KMS fixture checks in-flight RGB root/subsurface
pixels, inverse child pointer position, absolute scale updates, discrete
settling, exact cancel, zoom floor, client and one-finger refusal, opt-out,
physical touchpad removal, complete output unplug/reconnect with stale-event
exclusion, and semantic zoom retirement. It retains the
existing keyboard and three-finger regression checks. Pixman availability
is unchanged.

### Real composed GLES Canvas qualification

GLES shares the native projected scene and cropped source/target geometry;
its existing texture mapping samples the resulting clipped source rectangle.
There is no second layout or input hit-test. The managed KMS backend proves
that its live single output has *no* GPU scanout controller; merely having
DMA-BUF import formats is not sufficient to qualify direct/overlay scanout.
Even a disabled direct GPU controller is excluded. Nonidentity Canvas also
rejects imported client textures. If a later offscreen frame fails, the
existing Pixman fallback remains valid for this composition; runtime IPC
now identifies the actual fallback rather than reporting GLES as active.

The extended real private fixture tests root and child RGB pixels at 70%
zoom and with both upper and left clipping (including the still-visible
child sliver), actual Wayland inverse pointer entry/motion and button
events, stationary taskbar, safe camera reset, persistence, and rejection
of two outputs and scale 1.25 for GLES. The original #941 branch passed on two GLES renderers.
Mesa surfaceless EGL/llvmpipe, and **NVIDIA GeForce RTX 3070 Ti Laptop GPU**
selected by the exact render node **/dev/dri/renderD129**. Both render into
the private offscreen framebuffer and read it back into the CPU scanout
image of the simulated KMS fixture. The NVIDIA driver advertised 48
RGB DMA-BUF layouts, but the simulated DRM intentionally reports no
framebuffer modifier support and never opens a physical KMS card or input
device. Compositor runtime and renderer logs confirm GLES was active with
no Pixman fallback. This is real hardware GPU offscreen composition, not
a physical scanout or hardware overlay qualification.

Reproduce from the checkout with the pinned Zig and home-backed scratch:

```sh
export PATH="$HOME/.local/opt/zig-0.17.0:$PATH"
export TMPDIR="$HOME/.cache/rediwm-canvas-gpu-tmp"
mkdir -p "$TMPDIR"
zig build -j1 -Dnative-desktop=gles -Dnative-kms=true -Dnative-xwayland=true \
  -Dnative-apps=true -Dnative-test-waits=true -Dnative-test-input=true \
  -Dnative-test-capture=true test-native-ipc-read native-settings-app
export PYTHONPATH="$PWD/tests" REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=gles2
export REDIWM_CANVAS_TEST_CAPTURE=1
REDIWM_TEST_CLINT_SOFTWARE_GLES=1 python tests/native_scene/ipc_canvas.py
# Explicit optional hardware offscreen run on this development machine.
REDIWM_TEST_CLINT_EGL_DEVICE=/dev/dri/renderD129 \
  REDIWM_TEST_CLINT_EGL_EXPECT="NVIDIA GeForce RTX 3070 Ti Laptop GPU" \
  python tests/native_scene/ipc_canvas.py
```

Software qualification pins the locally installed Mesa EGL vendor manifest
to prevent GLVND from choosing a hardware vendor. The hardware path only
accepts an explicit character render node, never a card node, and asserts
the named renderer/device and refusal of direct KMS graphics. It must be
opted into separately from the software fixture.


### Real composed Vulkan Canvas qualification

Native Vulkan uses the same projected scene, clipped source/destination
mapping and inverse input as the Pixman and GLES paths. Its actual SPIR-V
pipeline samples the projected UVs from `native_texture_mapping.map`, records
the render pass in `native_vulkan_draw.compose`, copies the damaged pixels
from its private Vulkan target to the CPU scanout image, and presents through
the existing simulated KMS fixture. No shader or secondary geometry model
is introduced. The same live managed-KMS capability excludes any direct GPU
controller (even a disabled one), rotated/fractional-scale/HDR targets, and
nonidentity camera projection of imported DMA-BUF client textures. A
disabled Vulkan renderer is reported as Pixman fallback, not as Vulkan.

On the original #941 branch the complete Canvas socket fixture passed on two Vulkan implementations.
Mesa lavapipe (device reports llvmpipe) and **NVIDIA GeForce RTX 3070 Ti
Laptop GPU**, selected with `/usr/share/vulkan/icd.d/nvidia_icd.json` and
the exact character render node **/dev/dri/renderD129**. On both, 70% zoom,
both-axis clipping, root red/blue and child green pixels, real inverse
Wayland pointer/motion and button delivery, fixed taskbar, safe reset and
mode persistence pass. Multihead and scale 1.25 remain rejected. Both
runs assert the actual Vulkan device, no Pixman fallback, and absence of
a direct KMS GPU controller. In the NVIDIA case, the real renderer announces
the exact DMA-BUF render node and simulated DRM refuses framebuffer
modifiers; no real KMS card or input device is opened. This is hardware
GPU offscreen composition, not a physical display/scanout qualification.

```sh
export PATH="$HOME/.local/opt/zig-0.17.0:$PATH"
export TMPDIR="$HOME/.cache/rediwm-canvas-vulkan-tmp"
mkdir -p "$TMPDIR"
zig build -j1 -Dnative-desktop=vulkan -Dnative-kms=true -Dnative-xwayland=true \
  -Dnative-apps=true -Dnative-test-waits=true -Dnative-test-input=true \
  -Dnative-test-capture=true test-native-ipc-read native-settings-app
export PYTHONPATH="$PWD/tests" REDIWM_TEST_BACKEND=clint REDIWM_TEST_RENDERER=vulkan
export REDIWM_CANVAS_TEST_CAPTURE=1
REDIWM_TEST_CLINT_SOFTWARE_VULKAN=1 python tests/native_scene/ipc_canvas.py
# Optional exact hardware render node, isolated from KMS/display and input.
REDIWM_TEST_CLINT_VK_DEVICE=/dev/dri/renderD129 \
  REDIWM_TEST_CLINT_VK_ICD=/usr/share/vulkan/icd.d/nvidia_icd.json \
  REDIWM_TEST_CLINT_VK_EXPECT="NVIDIA GeForce RTX 3070 Ti Laptop GPU" \
  python tests/native_scene/ipc_canvas.py
```

The launcher pins the installed lavapipe ICD, or one explicit hardware ICD
and character render node matching the Vulkan device's DRM properties.
It discards ambient Vulkan loader/device-selection overrides; the existing
KMS interposer owns the mock card and input and receives no GBM scanout
render node.

### What physical/direct-scanout qualification still requires

Do not lift the composed-only gate solely because the same shader produces
correct offscreen pixels. First extend the existing device-free
`make -C tests/native_scene gpu-output render=...` and
`vulkan-dma render=... driver=...` real-GPU fixtures to exercise a
Canvas transform on actually allocated modifier-compatible GPU KMS targets.
Confirm the target's *own* pixels after its writer fence and presented flip
(not a screenshot that can trigger CPU composition), clipped root/child
source sampling, correct inverse pointer and cursor, and no stale
or early buffer release. Direct client-bypass and live overlay promotion
assume different geometry today; prove they cannot bypass the composed
camera, including pending-flip/overlay-demotion transitions, and ensure
both normal and failure paths retain valid damage/dependencies. Prove reset
on topology/scale/rotation/HDR changes and pause/resume or device loss before
admitting that backend.

An attended, separately approved physical run is then needed on a known
single upright SDR display at scale one: record actual connector/CRTC,
renderer/device, modifier/format, completion/fence and page-flip evidence,
show the real transformed scene and pointer interaction on the monitor and
verify the same pixel assertions through the presented GPU target. Preserve
the known-good boot/session and stop on mode-set or ownership failure.
No physical display modes, DRM-master acquisition or input-device changes
were attempted in this tranche.

### Direct native text-input observation

`get_text_input` reads the native text-input-v3/input-method-v2 relay's
real committed metadata, selected focused input, IME connection/activation,
keyboard grab and registered candidate popup geometry. Focused window IDs and
cursor rectangle reflect actual live objects; the shell endpoint name is
only reported when its real composition token is active, without invoking
the mutating field-selection path. No text contents or pending composition
are serialized. Sensitive fields also redact the surrounding byte count,
and a previous field is never substituted for a newly focused one.
Availability is partial: the nested relay only proxies the parent protocol
and cannot know the actual upstream input method, so that backend refuses
the query rather than fabricating a connected/active status. Queued
metadata replies retain the standard lock and IPC sandbox authority checks.

The private direct KMS fixture uses actual Wayland text and method clients
to prove committed caret and surrounding-length metadata, active method and
keyboard-grab state, rendered candidate geometry, independent password,
hidden-text, sensitive-data and PIN suppression, explicit disable/reenable,
start-menu composition token, focus change, and method disconnect. It never touches the
login session's IME or input devices.

### Session, time and display policy

`get_animations` samples the current native menu slide with the shared
animation serializer. The site identifies the menu, including
`start_menu.slide` and `power_menu.slide`. Classic-only animations have
no native samples. `set_anim_time` sets the private fixture's animation
clock in milliseconds. Pass null to return to the presentation clock.

`get_idle_state` reads seat activity, visible Wayland inhibitors, session
bus inhibitors and ongoing captures. The managed session resolves the
current power profile before applying temporary `set_idle_config` overrides.
Zero disables a deadline. Blanking waits for submitted flips, and the
first input wakes the displays. Automatic suspend requires verified
login authority and a positive power capability. `advance_idle_time`
is private to the simulated seat. A simulated suspend records a request
without asking the test machine to sleep.

`get_night_light` reports the schedule and the status of each display's
color table on a managed seat. `set_night_light` serializes live changes
and persistent writes through the config worker. Display updates follow
the hardware path. An atomic table can travel with a frame. A legacy
table may remain pending until a mode change. The HDR path keeps its
own color conversion. `set_night_light_clock` freezes the schedule at a
Unix timestamp in the fixture. Null restores system time.

All three clock overrides require an authorized, unsandboxed simulated
KMS fixture with test input and automation enabled. They are absent from
normal capabilities.

### Services and lifecycle

- `get_services` leases the shared systemd client. `set_service_mode`
  uses the same startup policy validation and asynchronous systemd
  action as Settings. An accepted request can still fail at systemd.
- `storage.mount` and `storage.unmount` submit a manual operation to
  the UDisks monitor. The response preserves the peer's request ID and
  reports the actual result. A concurrent request returns StorageBusy.
- `theme.install` runs the sibling rediwm-theme helper on the disk worker.
  It accepts directories and ZIP files. Replacing the active theme
  triggers the normal theme reload.
- `stop_xwayland` signals only Clint's owned Xwayland child. A compositor
  with no owned, published server returns XwaylandNotRunning.
- `restart_shell` disconnects applications, tears down the desktop and
  re-executes the compositor with its original arguments. Inherited DRM
  or Xwayland descriptors and benchmark sessions cannot be relaunched.
  A supervised session waits for its initial readiness acknowledgment.

Build the Wayland gesture observer with `make -C tests/native_scene smoke`
before running `ipc_gestures.py`. Run `ipc_session.py`, `services_ipc.py`
and `state_queries_ipc.py` in
`tests/native_scene` using the Pixman fixture environment above.
`ipc_lifecycle.py` needs the ordinary Classic build and a nested native
desktop built with `-Dnative-xwayland=true`. The test stops its own
Xwayland process and restarts only the disposable child compositor.

### Native window process samples (partial)

`get_processes` collects real mapped XDG window peer credentials and the
corresponding window IDs, grouped by PID, then uses the same bounded 200ms
process sampler as Classic. Xwayland bridge PIDs and processes without an
admitted desktop window are not reported. The worker samples process start
ticks, CPU delta and RSS, and never reads live Wayland or compositor
objects. Unknown, exited or reused PIDs cannot produce a running sample.
The result retains the Classic window_apps scope and 100%-per-logical-CPU
convention. No process signaling or modification authority is introduced.

One job per IPC peer and at most four simultaneous samples are allowed.
Disconnect cancels the peer's job; a lock, even a lock/unlock during the
sample, revokes the result. Sandbox IPC permissions are checked again
before publication and draining of queued metadata. No periodic process
monitoring or event-loop sleeping is introduced.
