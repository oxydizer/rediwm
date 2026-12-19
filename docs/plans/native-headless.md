# Native compositor migration

The production session still uses wlroots. The independent executables share
RediWM's node tree, projected scene items, input geometry and shader code.
A separate nested target also runs the desktop App and filesystem worker.
The desktop can also be built with an experimental Linux KMS output.
There is no production backend selector. Keep the default session on
wlroots until physical parity and rollback have been signed off.

## Run headless

Build from the repository root with `make -C src/native`. This invokes Zig
0.17 for the entry point and shared platform clock, a C11 compiler, pkg-config
and wayland-scanner. Stock wayland-protocols supplies stable xdg-shell,
viewporter and presentation-time XML plus staging single-pixel-buffer, xdg-dialog, security-context,
ext-foreign-toplevel-list, ext-session-lock, ext-image-capture-source,
ext-image-copy-capture and alpha-modifier XML.
Stock libwayland-server supplies transport, resource dispatch and SHM. Pixman
composites the output. No desktop configuration, wlroots headers, libraries
or source checkout are needed. Only clients and the opt-in nested executable
need libwayland-client. The nested build also uses staging cursor-shape,
xdg-activation and pointer-warp XML, unstable text-input-v3, pointer
constraints and relative-pointer XML, and stable tablet-v2 XML.
The tablet XML supplies cursor-shape protocol types.
No tablet devices are advertised.

Use a fresh private directory and an explicit socket basename starting with
`native-` (ASCII letters, digits, hyphens and underscores, up to 80 characters).
For example, run this in a subshell with wayland-info installed.

```sh
(
  set -eu
  umask 077
  export XDG_RUNTIME_DIR="$(mktemp -d)"
  export XDG_CONFIG_HOME="$XDG_RUNTIME_DIR"
  export WAYLAND_DISPLAY=native-demo
  unset WAYLAND_SOCKET DISPLAY DBUS_SESSION_BUS_ADDRESS
  zig-out/native-scene/rediwm-native-headless "$WAYLAND_DISPLAY" &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" || true; rmdir "$XDG_RUNTIME_DIR"' EXIT
  while [ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; do
    kill -0 "$pid"
    sleep 0.1
  done
  wayland-info
)
```

The server prints `ready NAME` after the initial repaint. It runs until
SIGINT or SIGTERM, including between clients. While running, open
`$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY.argb` afresh for each snapshot. Each
atomic replacement contains 320 × 240 native-endian 0xAARRGGBB words,
top row first, opaque black background. This file exposes all clients'
pixels. Use only trusted test clients in a disposable runtime directory.
There is no resource quota or production login integration. The desktop variants
support security-context listeners. This does not isolate clients that
can open the main socket directly.

## Run nested

Build with `make -C src/native nested`. In a **disposable private runtime**
with an isolated parent already listening on `wayland-1`, run

```sh
env -u WAYLAND_SOCKET -u WAYLAND_DISPLAY \
  zig-out/native-scene/rediwm-native-nested wayland-1 native-inner
```

Use the actual parent socket basename as the first argument. Both sockets
must be distinct and in the same private `XDG_RUNTIME_DIR`. The child follows
the headless naming rules. The executable ignores `WAYLAND_DISPLAY` and
rejects an inherited `WAYLAND_SOCKET`. After `ready native-inner`, run trusted
clients with `WAYLAND_DISPLAY=native-inner` and `WAYLAND_SOCKET` unset.
The same trust limits apply as above. Nested output writes no snapshot file.

An empty initial commit requests parent configuration. The first acknowledged
configure and framebuffer submission precede readiness. The window starts
at 320 × 240 unless the parent chooses dimensions. Zero retains the current
dimension. A size above 4096 on either axis ends the prototype with an error.
With fractional-scale and viewporter support the child follows the parent
surface's preferred density. A viewport preserves logical size and input
coordinates. The backing image uses at least 1× and at most 4096 pixels
per side. A parent without either protocol gets 1×. During a
nested dispatch every applied commit updates geometry, input and membership,
then one idle callback renders the final scene. The output compares its
pixels to the previous parent submission. A resize replaces the whole
image. Partial changes damage their enclosing rectangle, and reuse of a
different SHM slot still copies all pixels. Neither slot is overwritten
while busy. Internal composition still renders the whole framebuffer. Parent events and blocked
writes share the child event loop. Window close, SIGINT and SIGTERM exit
cleanly. Loss of the parent connection exits with an error.

## Run the nested desktop

From the root, `zig build -Dnative-desktop=pixman` builds
`zig-out/bin/rediwm-native-desktop`. Select `-Dnative-desktop=gles` for the
GLES variant. Both use the production Zig modules, fonts, shell icons,
theme and wallpaper codec. These are host builds and require the desktop
graphics development libraries and the native build tools above. On
FreeBSD install GNU Make as `gmake`. The Zig build selects it on that host.
For a Linux-to-FreeBSD compile check, see the
[FreeBSD cross-check](../../tools/freebsd-cross/README.md). The build
returns before creating the wlroots module or probing it for Vulkan.

Pass the same explicit parent and child names as the nested executable.
Use a disposable HOME, XDG_RUNTIME_DIR, XDG_CONFIG_HOME, XDG_DATA_HOME,
XDG_STATE_HOME and XDG_CACHE_HOME. Keep the parent inside this private
runtime and remove any inherited host display or bus variables. The real
desktop worker watches and writes user state, including icon positions.
The scene draws the production desktop below client trees. Background
clicks move focus to the desktop. App-kit XKB handling provides modifiers,
Compose and key repeat. The worker launches clients on the child socket,
and the event loop handles scope placement and child exit. A window with
a newer map ID and matching PID or app ID ends launch feedback.

The independent taskbar has a separate retained scene buffer. It shares
strip layout, window chip painting, clock formatting and theme tokens with
the default compositor. Click an active window chip to minimize it and
click again to restore it. Alt+Tab and Alt+Shift+Tab cycle through windows
in taskbar order, including minimized windows, when the parent passes
those keys through. Maximization reserves the strip and fullscreen hides
it. The desktop and bar each repaint their own buffer when dirty.
Start uses the desktop worker's application catalog and the production
search model. Type to filter, use arrows to select, press Enter or click
a result to launch, and press Escape to return to the focused window.
Launch rechecks the desktop file. Only a new window owned by the launched
process can take focus automatically. Matching the app ID alone ends the
busy indication. This compact menu currently lacks live catalog refresh,
history, settings results and the production window cards. The settings
host, notification area, built-in authentication and login integration are outstanding.

## Build the standalone applications

`-Dnative-apps=true` adds the existing desktop applications, their localized
launchers, media and terminal helpers, theme packs, wallpapers and related
licenses. A private build that will run directly from its output directory
needs matching runtime and staging prefixes.

```sh
umask 077
prefix="$PWD/zig-out/native-suite"
zig build -Dnative-desktop=pixman -Dnative-apps=true \
  -Dinstall-prefix="$prefix" --prefix "$prefix"
```

With the private parent running in the same isolated environment,
`zig build run` also accepts those options. For example, in that environment
run the staged desktop with the parent and child socket names after `--`.

```sh
zig build run -Dnative-desktop=pixman -Dnative-apps=true \
  -Dinstall-prefix="$prefix" --prefix "$prefix" -- native-parent native-inner
```

The `programs` file lists the executables in the prefix. Keep the prefix
separate from the normal build to avoid leftover programs from other
options. Never pass this experimental tree to the session installer.

The native desktop and app builds return before the production compositor
and its wlroots module are created. This bundle requires the normal app
dependencies, including FFmpeg, libva, libarchive, Poppler GLib, Pango,
readline, patch and the Zig dependencies. Transfers is off by default.
The bundle omits the production session, display manager, portal settings
and service configuration. A native launch should use private user data
and a private parent as described above. Keep the normal install prefix
and session selection unchanged.

## Isolated Arch preview archive

From an Arch checkout with the Zig dependencies already present, run
`(cd packaging/arch/native && makepkg --clean)`. This local recipe builds
the current tree. It stages ReleaseSafe GLES, the applications, nested
supervisor, PAM support, KMS and optional Xwayland support under
`/usr/lib/rediwm-native`. It owns no production binary, system login file,
portal configuration or display manager. It does not provide a replacement
for the production package. Use a fresh output directory for each revision.

Run the archive check from the repository root, substituting the exact
local filename if the directory contains multiple versions.

```sh
python3 tests/native_scene/clean_build.py --archive packaging/arch/native/rediwm-native-preview-*.pkg.tar.zst
```

The check uses the local pacman database to inspect the required package
closure, then mounts the extracted private prefix read-only in a disposable
namespace. It validates launcher paths, the executable manifest, and each
ELF dependency closure. It runs the packaged Calculator and Editor under
the packaged desktop with a native headless parent, both directly and
through the packaged session supervisor. Another run drives the desktop
through simulated DRM, libseat and libinput, including
a save and close in the packaged Editor. The host receives no installation.

## Rootless Xwayland

`-Dnative-xwayland=true` adds libxcb, XCB Composite, XFixes and libXau.
Xwayland remains off at runtime unless explicitly requested. Use
`rediwm-native-desktop --xwayland PARENT native-NAME` or, with
`-Dnative-session=true`, `rediwm-native-session --xwayland PARENT`.
Keep both inside the disposable environment described above.

The native desktop launches Xwayland on private Wayland and WM sockets,
disables TCP and waits for its allocated display number. The `--xwayland`
option uses SHM with GLX disabled. Use `--xwayland-gl` in either command
to request Glamor and direct GLX. Indirect GLX remains disabled. Hardware
acceleration requires usable DMA-BUF feedback and compatible drivers.
Xwayland can fall back to software, so check the renderer in the client. The launcher writes a mode-0600 authority file in the private
runtime and scopes it to that local display before passing DISPLAY and
XAUTHORITY to applications. Normal shutdown removes the file. A failed
startup must not signal readiness. If Xwayland later disconnects,
subsequent app launches use Wayland alone. Automatic X server restart
remains open.

An external supervisor can instead prepend `--xwayland-fds WAYLAND WM READY` to the
normal desktop arguments. Pass three distinct inherited descriptors above
standard error. WAYLAND and WM are the compositor ends of private stream
socketpairs. READY reads Xwayland's display-number pipe. The supervisor
passes the other ends as Xwayland's WAYLAND_SOCKET, `-wm` and `-displayfd`,
provides its X listener and manages process lifetime. The compositor marks
all three close-on-exec before starting workers.

Only the dedicated client sees xwayland_shell_v1. Match a committed
64-bit serial against WL_SURFACE_SERIAL in either arrival order. The shared
scene, taskbar, input, capture and window list then follow the mapping.
The clipboard checks use scale one, a disposable X listener and SHM. XFixes tracks text ownership for CLIPBOARD and PRIMARY separately.
An X11 owner must hold Xwayland focus at copy time. The focused Wayland
recipient can paste later. X11 requests for Wayland text require Xwayland
focus at read time. These are limits between the two display systems.
Applications on one X server share its trust boundary.

The bridge transfers UTF-8 with nonblocking descriptors, accepts incremental
X11 replies, and limits each selection to one pending conversion, five
seconds and the smaller of the app-kit clipboard limit and X server request
capacity. It does not persist content. Arbitrary
MIME types and cross-protocol drags, transient and override-redirect policy,
high DPI and broader driver coverage remain open.

The accelerated check selected the Intel render node both alone and
with a second NVIDIA render node visible, without physical display access. Both supervised and direct launches started a GLX application
from Start. The application confirmed direct hardware rendering. The parent
sampled red pixels before keyboard input and green after the next swap.
DMA-BUF feedback named the requested node and the GLX renderer matched
its PCI vendor and device. Sustained workloads and NVIDIA GLX remain open.

## Opt-in EGL/GLES rendering

`make -C src/native gles` builds both executables in
`zig-out/native-gles/`. Use the same private socket arguments as above.
This variant adds EGL, GLESv2, libdrm, the stable linux-dmabuf XML,
staging linux-drm-syncobj XML and Python 3 for the shared shader generator.
It defaults to a private surfaceless EGL display and logs the GL renderer.
On a multi-GPU system set `REDIWM_RENDER_DRM_DEVICE` to the desired
render node, for example `/dev/dri/renderD128`. The native compositor
selects the matching EGL device directly. This keeps the rendering context,
DMA-BUF feedback and timeline device together. A missing or unsupported
requested device falls back to Pixman. A driver override like DRI_PRIME
alone can leave EGL reporting a different device from the renderer.
A software GL driver is possible. An unsupported display or upload format,
shader failure or failed frame switches the process to Pixman. The ordinary
`native-scene` targets have no GL dependency.

The native GL path uses RediWM's shaped shader, compiler and uniform cache.
It uploads each owned SHM image once, draws the committed stack with the
same crop and sampling transform as Pixman, and reads back an ARGB frame
for the snapshot, parent SHM buffer or KMS scanout buffer. It requires little-endian BGRA
texture uploads. Output still goes through readback and a copy. Physical
presentation still requires hardware qualification.

When EGL reports a DRM render node and sampling modifiers, the GLES
executables expose linux-dmabuf v4. Default and surface feedback identify
that device. Supported layouts are the driver's 2D texture modifiers for
ARGB8888, XRGB8888, ABGR8888 and XBGR8888. A DMA-BUF is imported as an
EGLImage and retained as a texture. Unlike copied SHM buffers, it is
released only after the applied and cached surface states stop using it.
The last output readback completes sampling before reuse. The renderer
makes no direct scanout claim.

With DRM timeline and eventfd support on the same render node, the server
also advertises wp_linux_drm_syncobj_manager_v1. Each explicit attachment
holds references to its acquire and release points. The Wayland loop waits
for acquire via an eventfd and applies queued updates in window tree order.
Other windows keep running. On last use the compositor signals the release
point. Without explicit points the client uses implicit synchronization
and wl_buffer.release. SHM and single-pixel buffers use implicit mode only.

## Opt-in Vulkan rendering

`zig build -Dnative-desktop=vulkan` adds Vulkan 1.1 to the native desktop.
For the standalone executables use `make -C src/native renderer=vulkan all nested`.
This path requires Vulkan development files and the loader. It uses the
committed scene shader modules and the same graphics pipeline construction
as the production pass. It does not create a host Vulkan window or swapchain.

Every visible scene leaf uses the source crop and transformed coordinates
shared with GLES. The renderer keeps device textures for unchanged snapshots,
updates geometry and opacity per draw and composites into a BGRA8 image.
It waits for the transfer back to host-visible memory before publication.
If setup or a frame fails it falls back to Pixman. The native Vulkan path
currently handles SHM, with synchronous readback. DMA-BUF import and
explicit sync remain on the GLES variant. This does not qualify direct
scanout or HDR modesetting.

## Client color on SDR outputs

The native servers expose wp_color_manager_v1 version 2. The default and
preferred descriptions are SDR with sRGB primaries and gamma 2.2. Clients
can create named parametric descriptions for sRGB or BT.2020 primaries
with gamma 2.2, compound power 2.4, extended linear or ST 2084 PQ transfer.
Changes take effect at commit, including synchronized subsurface state.
Destroying an image description does not invalidate the pending copy.

GLES and Vulkan use the production client color shader. Pixman and
window capture use a CPU conversion with the same BT.2020 matrix and
SDR highlight mapping. PQ uses the 203 nit reference white. All outputs
remain eight-bit SDR. The native backend does not yet drive HDR output
metadata, load ICC profiles or accept custom primaries and luminances.

## Experimental Linux KMS output

Build with `zig build -Dnative-desktop=pixman -Dnative-kms=true`, or
select `gles` with the same option. Both renderers require libdrm, libseat, libinput and libudev for KMS.
The default desktop build still accepts only a nested parent. The
KMS-enabled executable also accepts `--drm-fd FD native-NAME`, where FD is
an inherited, dedicated DRM descriptor supplied by a seat or lease owner.
The caller is responsible for obtaining and revoking access. The compositor
sets close-on-exec before starting the desktop worker.

The alternative `--seat-card PATH native-NAME` acquires the specified
card through libseat. It relinquishes its scanout buffers and card before
acknowledging disable. On enable it reopens the device and presents the
current desktop and child state before resuming callbacks. A device or
seat failure exits with an error. Neither entry point is a login session.

The managed path discovers devices on the selected seat with libinput.
Only libseat opens and closes their device files. It applies the initial
XKB configuration, key repeat, cursor theme, pointer speed, handedness,
natural scrolling and tap settings. Physical keyboard, motion, button,
wheel and touch events use the same seat dispatch as nested input.
The cursor is composited into the free scanout buffer. The inherited
descriptor mode provides output only.

Run `make -C tests/native_scene kms` for a simulated device. Reserve real
modesets for a dedicated test seat with an independent recovery session.
The backend requires inactive CRTCs. It assigns a distinct compatible
controller to each connected monitor, preferring the panel's advertised
mode. A flexible connector can move to a different controller to leave a
required one free. Named `[[outputs]]` entries can disable a connector,
select a primary, pin its logical `x` and `y` coordinates, and request
a resolution and refresh in millihertz. A missing coordinate on a pinned
output defaults to zero. Unpinned heads line up to the right of the
rightmost pinned head, or start at the origin. The desktop can span
negative coordinates. Physical scanout images stay packed side by side.
The logical desktop including gaps has the same pixel budget as scanout. Apply disabled flags
before matching controllers and move the primary to the front afterward.
An explicit rate must match an advertised timing. Without a rate choose
the fastest mode at the requested size. Unavailable requests fall back
to the preferred mode. Custom timings and rotations
remain open. Scale settings override the production EDID density policy.
Standalone headless output stays at scale 1. Nested output follows the parent.
Each monitor has a wl_output, two XRGB8888 scanout buffers with the
kernel's row pitch, a flip sequence and a refresh interval. The desktop
uses one shared scene and the primary monitor hosts the taskbar. Fullscreen
requests can select an output. The largest visible intersection determines
the default output and presentation feedback. The layout has at most 16
heads, up to 4096 pixels per side per head and 33,554,432 pixels total.

A scene leaf spanning two heads contributes one clipped draw per head.
The GPU and software paths consume the same source rectangles and rounded
physical edges. High-density client buffers can therefore retain their
individual pixels. Pointer picking, UI and popup geometry use logical
coordinates. The cursor maps to each scanout independently. Monitor capture
uses physical pixels and individual window capture uses logical geometry.
Desktop and taskbar rasters still originate at logical resolution.

Each controller has two scanout buffers and at most one outstanding flip.
A busy controller skips intermediate updates and checks the latest scene
on completion. Each head retains a cursor-free copy in CPU memory (four
bytes per physical pixel). Compare against it to avoid reading mapped
device memory. Repair the changed rectangle, the update missed by the
reused slot and its previous cursor footprint before painting the cursor.
Unchanged heads skip submission unless callbacks, presentation, capture,
FIFO or lock coverage require a flip. Composition still renders the entire
shared scene. Frame callbacks
follow the surface's primary output and travel with its submission. A
callback-only commit requests a flip on that output. Presentation feedback
uses the controller's timestamp and sequence. Lock coverage requires the
same lock epoch on every head. Shutdown disables each active CRTC before
releasing its scanout buffers.

The managed path listens for DRM hotplug events on the specified card
node. It debounces notifications, skips unchanged layouts and reopens
the card on topology changes. This currently resets input and modesets
the entire group. The display socket and client scene survive removal of
the last monitor. Reconnecting restores scanout. Use a canonical card
path, since matching uses the udev device node.

Physical seat qualification, live monitor configuration,
per-device preferences, atomic planes and forced revocation recovery
remain outstanding. The simulated driver cannot establish physical parity.

## Layer-shell panels

The independent server generates zwlr_layer_shell_v1 version 5 from the
repository's protocol XML. This wire interface needs no wlroots headers
or library. The production adapter and native server share
`src/layer_layout.zig` for anchor, margin, stretch and reservation geometry.
State is applied with the surface commit. An initial empty commit requests
configuration. Only a mapped panel can reserve space. A null attachment
resets its state and the next map needs a fresh configure and acknowledgment.

Each output starts with its own usable box. The primary also accounts for
the native taskbar. Reserve positive zones from overlay through background,
then place ordinary panels. Zone -1 uses the full output. Changes refit
maximized windows on that output while fullscreen retains the full box.
Unplugging a named output closes its panel. A lock excludes all panel
trees. Sandboxed clients require the existing `layer_shell` global grant.

The shell's own menu and taskbar retain priority over third-party layers.
Check more panel popup and on-demand focus interactions before desktop
sign-off. The current tests cover exclusive keyboard handoff and restore.

## Native desktop client visibility

The desktop advertises wp_security_context_manager_v1 and
ext_foreign_toplevel_list_v1. A committed context accepts Unix socket
connections until its close descriptor signals hangup. Client labels
come from the context creator, independently of the toplevel app ID.
The global filter uses the production privilege table and the startup
`[[sandbox_allow]]` configuration. Sandboxed clients cannot create another
context. The `windows` group grants the read-only list. The native
desktop does not yet reload these rules or expose production IPC.

A foreign handle tracks a single mapping. All observers receive the same
identifier, and remapping the same surface creates a new identifier.
A broker's exit does not change the privileges of clients it admitted.

## Native capture

The desktop implements ext-image-copy-capture-v1 for SHM.
An output source reads that monitor's region of the composed image. A
window source composites the selected mapping and its subsurfaces into
a transparent buffer. Occluding windows, unrelated shell UI, and separate
popup trees stay out of it. Feedback follows the actual presented frame.
The compositor stages pixels privately until confirmation, then checks
the lock and source again before writing to the client's SHM.

Only trusted clients or contexts granted the capture group see the
managers. Foreign-window capture additionally requires the windows group.
Click Stop sharing on the taskbar to terminate current sessions. Lock,
seat suspension and loss of a source also retire sessions.

KMS supports the paint-cursors option. The same painter handles scanout
and capture, using physical output pixels or logical window coordinates.
Window capture includes the cursor only if the selected mapping or one of
its subsurfaces owns pointer focus. A nested parent may supply cursor
shapes without their pixels, so nested cursor-inclusive requests stop.
Separate cursor sessions and DMA-BUF destinations remain unsupported.
There is no portal consent UI on this experimental target. Use a private
runtime with trusted clients.

## Supervised nested sessions

Build `zig build -Dnative-desktop=pixman -Dnative-session=true -Dnative-auth=true
--prefix zig-out/native-session` and use
`zig-out/native-session/bin/rediwm-native-session PARENT` in the private
environment described above. The executable starts its sibling native
desktop. It reuses the production supervisor, signal handling, child
cleanup, crash limits, lock replay and readiness handshake. It skips
login verification and global activation publication. It cannot launch
a physical output. The default session still selects the production
compositor.

Each generation uses a distinct `native-session-PID` socket. The child
reports readiness after its initial output submission. The acknowledged
socket name appears in the private state's `rediwm-native/session.log`.
After a crash the old socket inode may remain until the disposable
runtime is removed. The new generation never unlinks another socket.
The parent name and supervisor descriptor stay out of the application
launch environment.

## Native client lock

On the desktop, ext-session-lock-v1 requires presentation feedback. The
native lock reports its state on the existing session channel, retires
input grabs and activation grants, disconnects input-method focus and
excludes normal scene leaves from both renderers. A nested lock waits
for confirmation from the parent compositor. A KMS lock waits for every
active controller to complete a covered flip. An old submission cannot
confirm a newer lock.

Client loss leaves an opaque guard. Only an abandoned client lock accepts
another lock client. A queued supervisor lock request starts behind the
guard before the first frame and cannot be taken over by a client.

`-Dnative-auth=true` adds the production PAM worker, the shared event-driven
authentication path and a keyboard-only local prompt. It honors the configured
lock shortcut. A key after client death activates local recovery, consumes that
key and closes the replacement window for other lock clients. The primary
shows the masked field and other heads remain opaque. The local field and
key scratch live on locked pages and are wiped on focus loss. Authentication
and account checks must both succeed before the supervisor receives the
unlock report. Without this option a supervisor-restored guard stays covered
for the life of the process.

On an authentication-enabled managed seat, the native host uses the
production login-manager connection and signal-owner generation checks.
Only the session identified by REDIWM_LOGIN_SESSION is eligible for Lock
and LockedHint. The compositor ignores Unlock. With lock_on_suspend enabled,
PrepareForSleep keeps the delay descriptor until all active controllers
confirm the guard or the shared two-second deadline expires. Resume
reacquires the delay. Direct descriptor and nested backends do not claim
system sleep inhibitors.

The private qualification uses a noninstalled fake PAM implementation.
Never enter login credentials in a nested desktop. The parent can see
the keyboard stream. A dedicated physical seat is required to validate
system PAM, seat switching, suspend and the production supervisor before
login can be offered. Keep production login on the default backend.

## Child protocol boundary

* wl_compositor v4, wl_surface v4 and wl_region v1. Creation order stacks
  newer surfaces above older ones at the origin. Attach offsets move the
  content. Integer buffer scales and all eight buffer transforms apply
  at commit, including commits without a new buffer. Drawing and picking
  use logical surface dimensions. Full repaint ignores damage and opaque
  hints. Mapped clients share one frame request. Headless uses an
  on-demand 60 Hz timer. Nested waits for a parent frame callback and
  holds callbacks while both output buffers are busy with a newer frame
  waiting. Callback-only commits leave the output image alone. Frame
  callbacks do not prove presentation.
* wl_subcompositor v1 supports nested surface trees. Position and stacking
  take effect on parent commit. A synchronized child commit is captured by
  its parent's next commit, including its frame callbacks and any earlier
  dependent commits. Desynchronized branches update independently unless
  synchronization is inherited. Drawing and picking use the same applied
  stack. Pointer coordinates belong to the picked surface and keyboard
  focus belongs to its toplevel.
* wp_viewporter v1 supports fractional source rectangles and integer
  destinations. Cropping follows buffer transformation and scaling. A
  viewport change or removal takes effect on the next surface commit.
* wl_output v4 publishes the physical mode and integer scale. The nested
  output is NATIVE-1 at the negotiated scale. zxdg_output_manager_v1 v3 supplies logical
  origins and sizes. wp_fractional_scale_manager_v1 v1 reports the highest
  intersected density in 120ths. Enter and leave follow logical overlap.
* ext_idle_notifier_v1 v2 and zwp_idle_inhibit_manager_v1 v1 use
  seat-local deadlines. Input-only subscriptions ignore inhibitors.
  Ordinary subscriptions honor mapped window and layer inhibitors on
  visible outputs. Minimize, unmap or unplug removes their effect. The
  desktop filters idle notifications through the sandbox idle group.
  This protocol support does not itself suspend or power off a display.
* wl_seat v9 in nested and KMS builds. One parent seat or the managed
  libinput context supplies pointer, touch and keyboard capabilities. Without a seat the parent can still display frames. Picking
  follows committed input regions in reverse paint order. A pressed button
  holds pointer focus through release. Keyboard focus starts on the topmost
  mapped child, moves on click and falls back on unmap. Parent keyboard
  leave suspends delivery. Reentry restores the selection if it is still
  mapped. Clients receive child serials, parent XKB keymaps, repeat
  settings, held keys and modifiers. Wheel and touchpad frames relay
  source, both axes, stops and direction when the peer supports them.
  High-resolution wheel deltas accumulate into detents for older clients.
  Touch contacts retain the surface picked on down. Per-client frames and
  cancel events follow device removal, parent cancellation or target loss.
  Over shell controls and clients without a wl_touch resource, the first
  contact emulates a primary-button drag. A physical pointer event ends
  emulation.
* Nested sessions advertise the parent's relative-pointer, pointer-warp
  and pointer-constraints protocols. The managed KMS seat implements
  those requests locally. A lock or confinement requires both pointer and
  keyboard focus. Locks stop absolute motion but preserve relative deltas.
  The client enter serial authorizes warps in the focused surface tree.
  Regions and position hints follow the applied surface commit.
* When the parent provides text-input-v3, a focused child field connects
  to the parent's input method. The relay buffers field changes until
  commit, translates the caret rectangle to parent coordinates and
  disables the old parent proxy on focus loss. Only the text input
  endpoint is exposed to children. Legacy text-input-v1 and hosting a
  separate native input method remain outstanding.
* The nested seat forwards wl_pointer cursor images and hidden cursors.
  A focused client uses its child enter serial. The parent receives its
  own enter serial and a separate ARGB buffer with the committed hotspot.
  Cursor-only changes stay outside the output scene. When the parent
  provides wp_cursor_shape_manager_v1, child clients can request named
  shapes through v1 and the parent restores the default on focus changes.
  Without that protocol the parent has no explicit default-shape reset.
* Native seats provide the regular wl_data_device_manager v3 clipboard and
  zwp_primary_selection_device_manager_v1. Only the keyboard-focused client
  can publish using a recent input serial. Qt can set both selections in
  one dispatch. They consume the serial independently. Replacing the
  primary source with that same serial requires the same live owner,
  uninterrupted focus and a serial still in the input history. Offers
  expire on focus or selection changes. The sender
  writes directly to the receiver's descriptor. There is no parent
  clipboard bridge, history or persistence after the source exits.
  Pointer drags require the press on the origin surface. The seat picks
  targets through the scene, skipping the icon, and negotiates actions
  and MIME types on a per-target offer. Release hands the offer to the
  destination until finish. Escape and parent focus loss cancel the grab.
  Direct touch drags and drops on shell controls remain outstanding.
* xdg-activation-v1 in the nested session authorizes a focus transfer
  from a focused surface with a child input serial. The seat keeps at
  most 32 grants. Each lasts ten seconds, works once and must target a
  mapped toplevel. Returning to an existing window raises its group and
  restores its owners. The desktop also reports xdg_toplevel activation
  changes alongside outstanding size and state requests.
* The local libwayland advertises wl_shm v2 here. Clients can bind v1.
  XRGB8888 and premultiplied ARGB8888 up to 4096 pixels per side are copied
  at commit, then released. Replaced or destroyed pending buffers are
  discarded. Buffer release follows copying and is independent of frame pacing.
* wp_single_pixel_buffer_manager_v1 supplies premultiplied RGBA buffers.
  Pixman uses eight bits per channel. wp_alpha_modifier_v1 applies an
  additional opacity multiplier to both single-pixel and SHM surfaces on
  commit. The multiplier also follows synchronized child commits.
* wp_presentation v2 reports the shared monotonic clock at atomic
  headless publication, with no scanout counter or refresh prediction.
  Nested advertises the protocol only if the parent supplies a presentation
  clock. One child update can appear in several parent submissions.
  The first displayed sample supplies timing and the child output identity.
  Replacement by a desktop-only repaint preserves outstanding feedback
  while another submission still carries the same client update.
  Both output paths clear the zero-copy flag.
* wp_fifo_v1 barriers follow the primary output's presentation. A single
  deadline timer releases waits on hidden content at 20 Hz and on stalled
  displays after two refresh periods. Headless snapshots use a 60 Hz
  deadline. Synchronized subsurfaces ignore FIFO waits. With a monotonic
  presentation clock, wp_commit_timing_v1 deadlines hold a complete
  transaction, including synchronized children. Destroying the timer
  does not cancel the pending or committed timestamp.
* Stable xdg_wm_base v6 with an xdg_toplevel subset. Empty initial commit,
  client-chosen size, configure acknowledgment, null-buffer unmap and fresh
  configure on remap. Move and resize require a current pointer press
  on the requesting window tree. Escape cancels a grab. The shared
  `resize.zig` model constrains dimensions. Placement follows the
  acknowledged commit, including when a fence delays it. Maximize and
  fullscreen follow the virtual output and preserve the floating box.
  The initial configure advertises the usable bounds, maximize and
  fullscreen. The desktop also advertises and implements minimization.
  Transient windows initially center over the owner, stack above it and
  share one taskbar entry. Minimizing an owner hides its descendants.
  Restoring the group returns focus to its last active member. The
  xdg-dialog-v1 modal hint directs keyboard focus to the active dialog.
  Alt+F4 in the desktop sends close to the focused toplevel if the
  containing session passes the shortcut through.
* xdg_positioner and xdg_popup v6 use the parent window geometry for
  placement. The positioner applies flip, slide and resize constraints
  against the work area. Child scene trees can extend beyond the owner.
  Explicit popup grabs use the active seat and a recent child input
  serial. An outside click dismisses the grabbed chain. Submenus detach
  before their parent, and pointer and keyboard leave precede popup_done.
  Reposition tokens precede the new configure. Reactive popups follow
  changes in constraints. The parent configure serial and size hints can
  identify an outstanding parent resize before its buffer arrives.

## Exit gates

1. **Standalone headless.** Build independently. Compare
   complete SHM output for overlapping independent clients, callback and
   release counts, unmap, disconnect and reuse. Audit dependencies. See
   [testing](../../TESTING.md). The production adapter and native output
   share surface layout and texture coordinate mapping.
2. **Nested output and seat.** Check parent pixels, buffer reuse,
   resize, close and disconnect with independent clients. Exercise input through the
   isolated parent. Calculator covers app kit startup, editing and exit.
   Video covers software decode, seeking and playback timing with a separate video
   subsurface. Test more apps and device changes before claiming parity.
   Internal incremental rendering remains future work.
3. **Native rendering and DMA-BUF.** Share the production scene pass.
   Compare SHM and GPU pixels, formats, modifiers, synchronization,
   delayed releases, failed frames and software fallback under load.
4. **DRM and hotplug.** On dedicated hardware validate modesets, page flips,
   session pause/resume, unplug/replug, multi-output and rollback. Keep
   device ownership separate from rendering.
5. **Launch-time A/B.** Add explicit opt-in selection with wlroots as default
   and fallback. Compare identical workloads, screenshots, event traces,
   frame timing and idle behavior. Prove startup failure releases resources
   before fallback and preserves lock state. No live backend swap.
6. **Practical parity before retirement.** Qualify capture permissions and
   pixels, lock/crash recovery, Xwayland focus and lifecycle, HDR and SDR
   output, FreeBSD builds and behavior, install, upgrade and packaging.
   Require independent native builds without wlroots and a reviewed rollback
   plan before considering a default change.

## Qualification record, 2026-12-20

The original comparison table covers the opt-in executables through `f7d080bb`.
Device numbers describe this run only. Resolve them from EGL and DRM
feedback again after boot. Commands and prerequisites are in
[TESTING.md](../../TESTING.md).

| Path | Observed result | Remaining evidence |
| --- | --- | --- |
| Clean build | Pixman and GLES variants built in a disposable Bubblewrap root containing the compiler toolchain, selected system libraries and protocol data, without wlroots or the desktop build. Both smoke modes passed. The driverless GLES build fell back to Pixman. The loader checked 36 ELF files, including KMS, Xwayland, PAM and the nested supervisor and the application bundle. No direct or transitive wlroots dependency was found. The bundled Editor saved keyboard input on both simulated KMS variants. | Repeat with a hardware vendor driver installed in a wlroots-free distribution image. The isolated Arch preview also passed 17 ELF checks and a 272-package required dependency closure on the build machine. |
| Scene sharing | The production GLES2, HDR and Vulkan scene gates passed on renderD128 before and after extracting shader setup. The texture comparison covered 128 cases with maximum difference zero. | The production comparison failed before these changes on renderD129 when the reference renderer could not create an EGLImage framebuffer. Investigate that device separately. |
| Native EGL | Explicit EGL selection reported Intel renderD128 with 20 RGB layouts and NVIDIA renderD129 with 48. On both devices an EGL client imported three buffers and reused them over six checked swaps. The delayed timeline case held two updates while a second client received a frame. | Exercise other drivers, imported multi-plane video, context loss with live imports and long-running release pressure. The advertised pairs were not all individually exercised. |
| Teardown | AddressSanitizer and UndefinedBehaviorSanitizer passed with system D-Bus isolated. A minimal EGL-only program reproduced the same 1,401-byte libdbus leak seen with the host system bus reachable. | Recheck with other EGL stacks. The isolated run does not resolve the external leak. |

### Client pacing

The production protocol fixture passed ordered timestamps, empty barriers,
synchronized and desynchronized subsurfaces, timer destruction and invalid
request cases. An Intel Vulkan client running on the nested GLES desktop
submitted about 60 frames per second when visible, 20 while minimized and
61 after restoration. This measures Wayland submissions on a virtual
output. Check actual refresh and latency separately on physical displays.

### Shared desktop and window checks

The independent desktop builds also ran inside a clean filesystem with
selected development packages, the project sources and the Zig package
cache. No wlroots headers, libraries or pkg-config metadata were present.
Both variants displayed the test wallpaper, added and removed a real file
icon, composed a client above it, restored the wallpaper on unmap and
stopped republishing at idle. EGL vendor drivers were absent in that
filesystem, so hardware rendering was tested separately on the host.

With the isolated production parent, Debug and ReleaseSafe builds of both
desktop renderers passed a background focus change, Ctrl+A and F2 rename with
a composed character,
a desktop entry launch of Calculator, keyboard editing and Ctrl+Q. The
native test client exercised move, cancellation, a constrained top-left
resize and maximize/restore. Video exercised fullscreen and restore during
the software playback check. The parent inspected native taskbar bounds,
minimized and restored a window by its chip, repeated restoration with
Alt+Tab and checked Start filtering and dismissal. A private catalog
launched Calculator by keyboard over a focused client and by pointer
from the desktop. A client that answers close with a transient verified
centering, group minimization, restoration, dialog close and focus return.
Files handed a document to the running Editor, and the parent input method
committed text before and after restoring the Editor. The GTK 3 and Qt 6
fixtures exchanged clipboard text, and a GTK 4 dialog accepted keyboard
input. These tests cover a single virtual output.

The simulated KMS test ran the actual desktop entry point with Pixman
and GLES. It checked inactive-controller selection, a padded scanout
stride, delayed flips, coalescing, presentation timestamps, callback
pacing and idle behavior. It also exercised allocation, modeset and flip
failures. A simulated libseat broker disabled the seat with a flip
pending, checked resource release and then enabled it with a fresh file
descriptor. Simulated libinput events also verified cursor pixels,
keyboard modifiers, clicks, high-resolution wheel conversion and loss
of a held modifier across pause. Two simulated outputs at 60 and 75 Hz
checked cross-output pixels, entry and leave, reverse-order flip completion
and fullscreen presentation timing on the second output. With a flip
held on one controller, the other completed four more updates with its
own timestamps. The unchanged primary needed no catch-up flip. Repeating
a presentation on the secondary preserved both primary buffers. The client
survived removal of the fullscreen monitor, loss of the last output and
reconnection of both. The mixed-scale case used 1× and 1.6×. It compared
every physical pixel in a fullscreen checkerboard with the client input,
matched the logical pointer position to a physical cursor pixel and
checked scale recovery on unplug. A second mixed-scale layout placed
the denser display above the primary at negative coordinates. It checked
both output protocols, seam pixels, absolute pointer and touch input,
panel margins and reconnection. No physical modesetting device was used.

### Arch package and FreeBSD compile checks

The ReleaseSafe Arch preview at `3502cb7c` passed the private-prefix
checks above. Both entry points displayed the packaged Calculator and
Editor without wlroots. With the isolated production parent, the extracted
supervisor survived a locked crash and restored coverage on a new socket.
The extracted desktop also passed accelerated GLX, Vulkan client pacing
and render-node selection on this machine. The package was never installed.
Keep its local Zig cache private to makepkg. Mixing the package builder's
GCC LTO objects with Zig's LLD caused an earlier fresh link to fail.

FreeBSD 15 cross-checks reached the stub link for the native desktop,
applications and supervisor. They do not verify actual library linkage,
device access, PAM, packaging or a running FreeBSD session.

### Next integration work

The shared scene core now handles native image ownership, tree order and
projection geometry. The production output and client adapters still use
wlroots. Continue with physical login qualification, NVIDIA GLX and
incremental scene composition. Compare desktop workloads in isolated
sessions before enabling physical session launch. Keep the default and
fallback in place until physical sign-off.

### Physical checks still required

The active desktop cannot be used for qualification. Resume on a dedicated
seat with inactive CRTCs and an independent recovery session. Start with
the managed `--seat-card` entry point in the experimental KMS section.
No physical display was taken over for the nested checks above.

1. Record the GPU, driver, connectors, modes and active session. Verify the
   native backend can acquire the seat, test a modeset, submit a page flip
   and return the seat on startup failure. Compare the restored state with
   the recorded one.
2. With two outputs of different scales and refresh rates, compare pointer
   coordinates, window placement, scanout and compositor presentation
   timestamps. Unplug each output during playback, reconnect it, switch
   sessions and suspend/resume. Check pending buffers and fences drain.
3. Verify lock coverage and crash recovery before permitting real login.
   Check capture policy, Xwayland, HDR and SDR transitions, GPU fallback
   and cold restart. Qualify FreeBSD separately. Preserve the production
   session until the hardware and packaging gates have explicit sign-off.
