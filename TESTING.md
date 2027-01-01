# Testing

```sh
umask 077
zig build
zig build -Doptimize=ReleaseSafe --prefix zig-out/release-safe
zig build test
python3 tests/<name>.py
```

Run `zig build test-logs` for RediLogs filtering, parsing and redaction.
`python3 tests/redilogs.py` needs Pillow and wl-clipboard. It checks both
layouts with two theme colors, saved filters, the process menu, clipboard,
export, live session updates, pause and boot switching.

Run `zig build -Dnative-desktop=pixman test-native-suite` to compile the
native desktop test groups together. The focused steps, such as
`test-native-workspaces`, still build just their own tests. Session launch,
clipboard pipes and D-Bus authentication have separate test roots. The
real recorder test needs an installed recorder and its private connection.

Run `python3 tests/desktop_properties_lifecycle.py` to build and run the
noninstalled headless compositor fixture. Use `zig build
test-desktop-properties-lifecycle -Doptimize=ReleaseSafe` to exercise the
same worker teardown and cancellation paths in an optimized build.

Run `python3 tests/start_menu.py` with Pillow and wl-clipboard installed to
check Super+V, private history, PNG and file offers, and paste into Editor.
Before opting in, the test pastes an unmarked one-shot offer with Ctrl+V.
After opting in, it checks that marked sensitive offers remain available.

For compositor panels, `UIDriver.panel_target`, `panel_click`, and
`panel_hover` accept an exact widget path or semantic ID within a named
panel. They resolve the live tree before each action and reject ambiguous,
hidden, disabled, or clipped targets instead of guessing a coordinate.
Run `python3 tests/ui_panel_targets.py` for the resolver checks, then
`python3 tests/ui_panel_targets.py --live` after a Debug build to verify
Start clicks and typing with a bottom taskbar at 1× and a left taskbar at 1.5×.

For Start and Launcher window cards, identify the target with its IPC window
ID: `drill_window_<id>`, `drill_window_<id>_float`, or
`drill_window_<id>_close`. The app row uses its desktop file ID, and the
drill-down actions use IDs such as `drill_action_close_all`. Read the live
tree before each click; rim tests still take points from the identified
card's bounds because rim geometry is under test. Run the two suites with
`python3 tests/start_menu.py --window-band-only` and
`python3 tests/start_menu.py --launcher-window-cards-only`.

Run `zig build test-system-info` for native device detection, report and
privacy tests. After `zig build`, run `python3 tests/system_information.py`
with wl-clipboard for helper requests, Settings navigation, clipboard copy
and export in an isolated home. The suite never runs benchmarks. Only the
test driver needs Python at runtime.

Run `python3 tests/settings_layout.py` for Settings card reflow, independent
sidebar scrolling, search in collapsed sections, editable slider values and
keyboard input at scales 1 and 1.5.

Use `capture_picker/screenshot`, `capture_picker/video`, `capture_picker/monitor`,
and `capture_picker/cancel` for the capture toolbar. Tests resolve the
controls by identity and click through the normal pointer route.
`taskbar/capture` is the recording-stop target. Region drags still use
output-local coordinates because the selected area and saved pixels are under
test. Run `python3 tests/screenshot_tool.py` for PNG, clipboard, fractional
scale and second-output checks.

Run `python3 tests/recording.py` to verify the recorder's picker, fractional-scale
crop, per-recording stop and lock behavior. It uses FFmpeg and ffprobe to
inspect the MP4s produced by a private headless session, saving under the
XDG videos directory with collision-suffixed local-time names; it also
checks a configured `user-dirs.dirs` destination, that a file appearing at
the intended destination mid-recording is suffixed past and never
overwritten (with the notification naming the actual path), that two
recorders racing for one timestamp publish distinct names, and that a
failed capture removes only its staging file. Run
`python3 tests/recording.py --hdr-capture` to record from a forced 10-bit
HDR swapchain: the recorder must accept the packed format such an output
negotiates and save its tone-mapped SDR picture (it needs the wlroots
headers, like `tests/hdr_linear.py --ten-bit-capture`). Run
`tests/recording.py --software-fallback` to disable both hardware backends
in the recorder. Run `tests/recording.py --failpoints` to check VAAPI
fallback to NVENC or software and cleanup after a failed MP4 header.
The tests probe H.264 encoding with FFmpeg at the capture size. The
frame pool and codec failure cases need a working VAAPI encoder.

On hybrid machines, select the capture GPU with `WLR_RENDER_DRM_DEVICE`.
SHM recordings probe VAAPI on all render nodes independently of that
selection. Opt-in DMA-BUF capture imports on the compositor's advertised
device. To exercise NVENC with Intel VAAPI also present, set
`LIBVA_DRIVERS_PATH` to an empty directory for the test process. Run
the default recording test on NVIDIA GLES to check packed BGR888 crops
and compare the recorder PID with `nvidia-smi encodersessions` during
a recording. Use a node offering 10-bit SHM for `--hdr-capture`.

Measurement modes for the GPU-resident capture plan
(`docs/plans/recording-gpu-resident-capture.md`): `--timings` loads
timing fixtures into the recorder and the compositor and prints the
per-frame cost decomposition of a real recording (conversion, upload,
capture copy, delivery rate, compositor occupancy); `--frame-costs`
runs the isolated copy/conversion/upload sweep; `--dmabuf-vaapi` runs
the zero-copy GBM→VAAPI import, VPP and encode feasibility prototype per
render node, skipping nodes without the capability and failing a wrong
converted color; `--dmabuf-sync` verifies the implicit DMA-BUF
synchronization contract in both directions with an exec'd EGL writer
and a VAAPI reader over a shared ring. All four are evidence
procedures, not release gates; they need FFmpeg, `--dmabuf-vaapi` needs
a VAAPI driver with video post-processing, and `--dmabuf-sync` also
needs EGL with `EGL_EXT_image_dma_buf_import`.

### NVIDIA DMA-BUF feasibility (C2b)

This test does not start a compositor, change the recorder, or publish a
recording. Run it on a physical NVIDIA system. Use the render node RediWM
uses, especially on hybrid systems. The test needs EGL/GLES2, GBM, libdrm,
FFmpeg development files and a CUDA driver. FFmpeg must list `cuarray` for
`h264_nvenc`.

```sh
ls -l /dev/dri/by-path
ffmpeg -hide_banner -h encoder=h264_nvenc
python3 tests/recording.py --dmabuf-nvenc /dev/dri/renderD128
```

Replace `renderD128` with the NVIDIA render node if it differs. The probe
tries ARGB8888 and XRGB8888 with explicit LINEAR, then with the GBM linear
usage flag. If both fail, it asks GBM for a renderable layout and uses the
reported non-linear modifier to allocate all four buffers explicitly.
Each buffer must match the requested format and modifier and have one
plane. EGL imports the same modifier, including its vendor bits.

GLES writes alternating red, green and blue frames into the buffers.
NVENC encodes the registered CUDA arrays. The probe checks packet order,
reuse of every slot, released frame references and all 120 decoded colors.
It deletes the temporary stream on exit. Keep stderr for the actual layout
and any allocation or import failures. Exit status 77 means the probe
skipped because CUDA or CUARRAY was unavailable. Status 1 indicates failure.

A pass qualifies this isolated path only. The recorder still needs the
Wayland integration, protection against reusing a buffer while the encoder
holds it, and explicit capture synchronization and fallback tests.

### VAAPI recording qualification (C2a)

For C2a qualification on a native DRM render node with VAAPI video
processing and H.264 encoding, use these commands from the recording
checkout:

```sh
zig build -Doptimize=ReleaseSafe
python3 tests/recording.py --gpu-capture
python3 tests/recording.py --gpu-performance
python3 tests/recording.py --gpu-endurance
REDIWM_RECORDER_GPU_CAPTURE=1 python3 tests/recording.py
REDIWM_RECORDER_GPU_CAPTURE=1 python3 tests/recording.py --hdr-capture
python3 tests/capture.py
python3 tests/screencast.py
```

`--gpu-capture` checks the negotiated transport, color, exact presentation
timestamps under stalled delivery, independent fallback, and pool cleanup
when constraints change. Its injected Wayland failure is delivered to the
recorder as a recoverable protocol event. `--gpu-performance` compares
12-second SHM and DMA-BUF runs at 1920×1080. `--gpu-endurance` holds the
same GPU load for two minutes, samples recorder memory and open FDs, and
runs the bidirectional synchronization probe concurrently. Run the
performance comparison without the endurance or other GPU tests active.

For a five-trial 1080p profile, use a new JSON Lines path. The command
retains raw compositor and recorder timings for each of the 15 sessions,
and exits with an error after saving them if a GPU run exceeds 250 µs p95:

```sh
python3 tests/recording.py --gpu-profile /tmp/rediwm-1080p-profile.jsonl
```

### Intel VAAPI qualification for Alex

Use the published `feat/recording-gpu-resident-capture` branch, which
includes checkpoint `b98049d1` and the profiling and resource-accounting
fixtures. Set `node` to the Intel render node listed under
`/dev/dri/by-path`. On an Intel Media Driver system,
`vainfo` should show `VAEntrypointVideoProc` and a usable H.264 encode
entrypoint on that node. Use the installed Intel VAAPI driver for the GPU.

```sh
git rev-parse HEAD
git status --short
ls -l /dev/dri/by-path
node=/dev/dri/renderD128
export WLR_RENDER_DRM_DEVICE="$node" REDIWM_TEST_RENDERER=gles2
vainfo --display drm --device "$node"
zig build -Doptimize=ReleaseSafe
python3 tests/recording.py --gpu-capture
REDIWM_RECORDER_GPU_CAPTURE=1 python3 tests/recording.py
REDIWM_RECORDER_GPU_CAPTURE=1 python3 tests/recording.py --hdr-capture
python3 tests/recording.py --gpu-performance
python3 tests/recording.py --gpu-profile /tmp/rediwm-intel-1080p-profile.jsonl
python3 tests/recording.py --gpu-endurance
```

Run these consecutively. Record the Intel device, VAAPI driver, kernel
and Mesa versions, and retain the profile and terminal output. Verify
that the recorder and concurrent synchronization probe both name the
selected Intel node. The color, lifetime, fallback, zero-readback and
250 µs copy checks use the same limits as AMD.

**Standalone native headless compositor.** See the [launch example,
dependencies, limits and migration gates](docs/plans/native-headless.md).
From the root, run `make -C src/native` to build just the executable.
Run `make -C tests/native_scene smoke` with Python 3 and libwayland-client
to exercise that executable on a temporary private socket. Installed
`wayland-info` also checks registry discovery when available.

The damage fixture checks the actual repaint bounds for movement,
restacking, removal, appearance changes, output reset and idle dispatch.
It includes single-pixel, identical and coalesced image replacements.
The nested client changes and restores a single sample in a padded buffer
and checks both parent damage events against complete snapshots.
Two independent client processes overlap padded XRGB and translucent ARGB
surfaces. The test checks full output snapshots, shared layout clipping,
configure acknowledgments, replacement attachments, releases, multiple
frame callbacks, unmap/remap, disconnect while mapped, a later client
and clean shutdown. To audit the server separately on Linux, run

```sh
trace=$(mktemp)
strace -f -e trace=%file -o "$trace" make -B -C src/native
grep -Ei 'wlroots|/wlr/' "$trace"  # expect no matches
readelf -d zig-out/native-scene/rediwm-native-headless | grep NEEDED
ldd zig-out/native-scene/rediwm-native-headless
```

The Nix check `nix build .#checks.x86_64-linux.native-compositor` builds
standalone, nested and KMS-capable desktop executables for Pixman, GLES
and Vulkan in a separate closure without wlroots. The Pixman lane runs
pixel and pacing checks, Debug and ReleaseSafe desktop smoke checks,
and the two simulated mixed-scale KMS layouts. It also checks the native
pointer preference adapter and simulated input lane, and runs the real
`rediwm-settings` against the simulated displays and pointers. The GLES and Vulkan
lanes compile and link without driving a render node. The check inspects
all executable dependency closures; it is not physical-session qualification.

**Settings on the native desktop.** Build only the desktop and Settings,
then drive the Settings window with injected pointer and key events:

```sh
zig build -Dnative-desktop=pixman -Dnative-kms=true -Dnative-apps=true \
  --prefix zig-out/native-settings native-settings-app
python3 tests/native_scene/kms.py --settings-only \
  zig-out/native-settings/bin/rediwm-native-desktop
```

It needs no GPU, input device or session bus, and refuses to run as root.
`tests/native_scene/settings_app.py` covers display mode, scale and
arrangement, a mode the driver refuses, a save that fails, pointer changes
and their rollback, workspaces, config edits from outside, previews, the
lock, malformed requests, and that nothing wakes the compositor afterwards.

On Arch Linux with the native development packages, Bubblewrap, enabled
user namespaces and the Zig dependencies already in `zig-pkg`, run
`make -C tests/native_scene clean-build`. This test reads local package
manifests with `pacman -Qlq`. It builds twenty independent variants and
exercises the base variants in an empty filesystem with fresh build
caches and no wlroots
headers, libraries or pkg-config files. The ELF interpreter checks the
runtime dependency closure of each artifact, including every ELF file in
the standalone application bundle. It checks the program manifest and every
desktop entry. Calculator and Editor must paint and disconnect under the
native desktop. Under the simulated managed seat, the bundled Editor
must save text entered through libinput. No graphics driver or
desktop session is exposed. GLES and Vulkan fall back to Pixman here, so run the
hardware GLES tests separately.

To check a locally built Arch preview archive, run
`python3 tests/native_scene/clean_build.py --archive PATH` with bsdtar
and pactree installed. The [native build notes](docs/plans/native-headless.md)
describe the private prefix and package checks. This runs all graphical
desktop entries through the packaged supervisor. It uses the PDF viewer
fixture, Python Cairo, a private Fontconfig cache and glibc conversion
modules. The PDF sandbox stays enabled. The background audio player has
no window and is outside the graphical launch check.

Run `make -C tests/native_scene readback` on Linux with both GPU APIs
and their development headers. A noninstalled library measures readback
rectangles in the private headless process only. Require one full readback
and two one-pixel updates. A second run fails the first one-pixel transfer
and checks software recovery against every pixel of each subsequent frame.

**Opt-in native nested output.** Run `make -C tests/native_scene nested`
to repeat the pixel checks through a separate native headless parent.
The suite pauses the parent to hold both buffers, queues disjoint changes
including a subsurface overhang, checks recovery and explicit socket
selection and verifies teardown on parent loss. Six chained frame callbacks
must be paced without replacing the snapshot. With the parent stopped,
roundtrips and releases continue while frame callbacks wait. Audit the nested build
with the same commands above using `make -B -C src/native nested` and
`zig-out/native-scene/rediwm-native-nested`.

After `zig build`, run `make -C tests/native_scene outer` for an additional
RediWM headless GLES2 parent (requires a render node). It uses a disposable
HOME and runtime, samples an independent client's pixels through parent IPC
before and after maximize, then asks the parent to close the nested window.
Two clients also check picking through a region hole, pointer grabs, axis
delivery, keymap and repeat events, child serials, Shift, held keys and focus
recovery after parent focus loss or a focused client disconnect. They verify
the initial output mode, surface entry and the resized mode against the
parent client box.
Input comes from the isolated parent IPC. The outer test needs grim and
Pillow to verify the cursor hotspot using screencopy on that same private
display. The IPC screenshot path substitutes a generic cursor. The test
also requests a text shape and checks parent cursor state.
The same test starts the built RediWM Calculator on the child socket, checks
the display pixels after a digit and Escape, and exits with Ctrl+Q. Only
this additional test uses the desktop build. Both native smoke modes also
check the full frame at buffer scale 2 across all eight transforms and
verify fractional viewport cropping, scaling and reset on the retained buffer.
A three-level SHM tree checks synchronized callback delivery, inherited
synchronization, child updates after parent commit, negative offsets,
restacking, switching to desynchronized updates and teardown. The outer test
also delivers a click to a subsurface extending beyond its parent's bounds.

Run `make -C tests/native_scene interop` with the outer prerequisites,
Pillow, FFmpeg with libx264 and the production single-pixel fixture's
protocol XML. This runs the same fixture against the native socket and
checks colors after switching buffer types, changing opacity and resizing.
It also drives RediWM Video with a silent generated clip and compares paused
frames before and after seeking with FFmpeg's reference pixels. It times
two seconds of playback and checks that the frame stays put after pause.
The pointer fixture requests relative motion, warps, a persistent lock,
a committed position hint and a one-shot confinement. It also runs against
the simulated libinput seat as part of the KMS test. The desktop transfer fixture drags a URI list onto a raw Wayland receiver.
It checks Escape, drag icon pixels, offer negotiation, pipe contents and
completion. The production presentation-time probe compares paired feedback, discarded
submissions, clock and output identity and manager lifetime. It covers native
headless, native nested under that headless parent, and nested under RediWM.

On Linux with Bubblewrap, readelf, ldd and user namespaces available, run
`make -C tests/native_scene isolated` to repeat the outer test with the
nested executable in an empty filesystem. The test rejects missing libraries
and wlroots in the dependency tree. It mounts the executable, ELF loader,
linked libraries and disposable runtime and supplies a private /dev. The
headless production parent and test clients run outside this namespace.
Keep the independent build trace check above for build-time dependencies.

Run `make -C tests/native_scene gles` with the interop prerequisites, EGL
and GLESv2. It repeats the pixel comparisons, timing probes and real app
workload and fails on software fallback. Check the logged GL renderer to
distinguish a hardware context from a software GL implementation.
`make -C tests/native_scene gles-fallback` also runs the nested GLES
executable without vendor drivers in the isolated filesystem, then checks
for a successful Pixman fallback with the same app workload.

With EGL DMA-BUF import and a Wayland EGL client driver on the same device,
run `make -C tests/native_scene dmabuf`. The production EGL probe draws a
two-color split. Check both sides through parent IPC after six swaps, require
presentation feedback, and trace the buffer IDs through creation, attachment,
release and reuse. A driver falling back to SHM fails this check.

Run `make -C tests/native_scene pacing` with GBM and libdrm development
headers to exercise the production FIFO and commit timing client on the
nested output and the two native desktops. Cover the client with an
opaque XRGB window, require discarded feedback and hidden pacing for
six updates, then require presented feedback again after uncovering it.
The idle suite checks that a covered inhibitor stops suppressing idle.
The protocol error cases print
expected disconnects. With a Mesa Vulkan driver and vkcube, also run
`make -C tests/native_scene vulkan-fifo render=/dev/dri/renderD128 driver=/usr/share/vulkan/icd.d/intel_icd.json`
using the matching node and manifest. This checks real FIFO submission
rates before and after minimizing through the native taskbar.

For each timeline-capable GPU, run
`make -C tests/native_scene render-node render=/dev/dri/renderD128`
with its own render node. The desktop must advertise the selected device,
pass the DMA-BUF and timeline probes and handle a missing device with
software rendering. The GBM probe exports every plane of a compressed
RGB buffer, including auxiliary metadata.

Run `make -C tests/native_scene timelines` with the DMA-BUF prerequisites,
wayland-info, GBM, libdrm and a timeline-capable render node. The FIFO
fixture's `--sync-only` mode queues two buffers behind an unsignaled point,
destroys the protocol proxies and verifies the release timeline before and
after teardown. A separate client gets a frame while the first is waiting.
This mode uses the device reported by compositor feedback.

Run `make -C tests/native_scene desktop` with Pillow and the shared UI
dependencies to build and run the optional nested desktop in both renderer
modes. Its parent is the independent headless executable. Disposable
desktop files exercise the production worker, wallpaper decoding, icon
addition and removal, stacking, unmap and idle snapshot stability.

Run `make -C tests/native_scene desktop-input` after a normal Debug build
with the desktop, interop and timeline prerequisites. This also runs both
native desktops inside the isolated production parent. A separate run
lets the test parent change scale from 1× to 1.5×, 1.25× and back to 1×.
It checks the live client's physical mode and preferred density, logical
size, a sampled pixel and pointer delivery after each change. The other
runs use a fixed 1× parent. The suite checks focus
transfer to exposed desktop space, a dead-key rename, launch of Calculator
from a temporary trusted entry, and application input and shutdown.
The parent also inspects the native taskbar and Start menu, restores a
minimized window by pointer and keyboard, launches Calculator from a
private catalog, and verifies a multi-buffer UTF-8 clipboard transfer by
saving the pasted document in a second Editor process. Files opens a
document in an existing Editor window. The test checks the activation
handoff, focus and saved typing. The input-method fixture on the private
parent composes text into the nested Editor, verifies surrounding deletion
and UTF-8 commits, and checks that editing resumes after minimize/restore. The raw SHM client checks move, Escape, fixed-edge resize, size constraints
and maximize/restore. It also opens a grabbed popup from a pointer event
and dismisses it on the exposed output. The zoom fixture checks popup
overhang, nested picking, slide constraints and parent unmap.
Video also enters fullscreen and restores its
original size before timed playback.

Compare a ReleaseSafe wlroots compositor and native desktops under the
same isolated headless parent. Run from the checkout root on Linux with
Pillow and the frame latency probe dependencies. Pass one or more native
binaries after `--native` to compare GLES, Vulkan and Pixman. Supply
`--vk-driver /usr/share/vulkan/icd.d/intel_icd.json` or the corresponding
ICD manifest for your GPU when testing Vulkan with isolated data directories.

```sh
zig build -Doptimize=ReleaseSafe --prefix zig-out/normal
zig build -Dnative-desktop=gles -Doptimize=ReleaseSafe --prefix zig-out/drag-gles
python3 tests/native_scene/drag_perf.py --normal zig-out/normal/bin/rediwm \
    --native zig-out/drag-gles/bin/rediwm-native-desktop --presentation
```

The default sweep moves a static 640×400 surface at 60, 120, 240 and
1000 motions per second on 1080p and 4K outputs. Add `--warmup 8` to report the first
eight seconds of motion separately from the timed sample. This helps
distinguish delayed driver compilation from recurring CPU cost. The
default includes first-use work. Use `--rates 120` and
`--sizes 1280x720` for a short run. CPU percentages count one core as
100%. Check elapsed time against the requested duration plus 80 ms of
drain time and compare parent commits alongside CPU. For GLES or Vulkan with a
compatible parent, add `--require-direct` to verify that DMA-BUF output
starts and the drag causes no GPU readback. A second drag with a paced
client checks callback progress and reports discarded commits and p95 commit-to-presentation time
with `--presentation`. Headless timings measure the nested pipeline only.
Repeat runs on an otherwise idle system before comparing results.

Run `make -C tests/native_scene security` with the desktop and
`wlr_protocols.py` fixture prerequisites. It compares registry visibility
on the main socket and two security-context listeners. It also checks
that an authorized window list survives broker exit and that observers
agree on window identity through unmap and remap. A private session socket
checks the initial locked and unlocked reports, application input isolation,
competing lock clients, fallback after client death and a queued lock at
startup. Two overlapping clients compare captured output and isolated
window pixels. The taskbar control is checked under contrasting themes.
The simulated seat compares the themed cursor pixel in scanout and
monitor and window captures, repeats both with cursor painting off, and
checks that a covering window's cursor stays out of window capture.
A held capture flip verifies lock revocation before client publication.
The KMS fixture holds one controller's flip and checks that
`locked` waits for it, then checks every pixel after the lock client exits.

Run `make -C tests/native_scene supervised` on Linux after a Debug build.
It runs the actual nested supervisor, waits for readiness, locks the
desktop and delivers SIGABRT through a pidfd for that isolated child.
It checks the restarted desktop with an application behind the guard,
then closes the window normally. No credentials are submitted.

Run `make -C tests/native_scene color` with the Vulkan and GLES
prerequisites. The standard HDR client switches the same SHM image among
gamma, sRGB, extended linear, PQ with BT.2020 primaries and an unset
description. Every renderer must match the ten SDR reference bars within
three channel levels, including a tagged synchronized subsurface.
This exercises SDR output conversion only.

Run `make -C tests/native_scene vulkan` with Vulkan headers, loader and a
working driver. The positive checks reject Pixman fallback. The negative
check hides the driver and requires the fallback. The tests cover the
native desktop under a private headless parent, app input, lock, capture,
layer surfaces, SHM pixels and simulated KMS. Pass `driver=/path/to/icd.json`
to select a driver for the desktop interoperability and security runs.
The private app catalog exposes Vulkan manifests separately from launchers.

Run `make -C tests/native_scene gpu-output render=/dev/dri/renderD128`
on a machine with a GBM render node supporting linear XR24 and XR30.
The fixture uses a private socketpair for KMS. It reads real GPU targets
after their fences signal, holds a page flip and checks client buffer
lifetimes, cursor-plane motion and fullscreen EGL zero-copy feedback.
A simulated CTA HDR10 connector verifies test-only and committed atomic
state, tagged color bars, SDR capture, rejected HDR modesets, recovery
after a failed active HDR flip and cleanup.
The connector and cursor plane are simulated. No physical display changes.

For the Vulkan import and timeline checks, run
`make -C tests/native_scene vulkan-dma render=/dev/dri/renderD128 driver=/usr/share/vulkan/icd.d/intel_icd.json`
with the matching render node and ICD on your system. These checks need
the production desktop and EGL client prerequisites from `timelines`.

Run `make -C tests/native_scene auth` with PAM development headers and
`nm` for local recovery on both renderers. The test checks that the
noninstalled executable defines each fake PAM function before sending any
fixture keys. It verifies rejection, expired account, successful unlock,
a configured shortcut, client death, competing client refusal, two lock
backgrounds, supervisor reports and isolation of application input. It
does not authenticate against the machine's PAM configuration.

The outer input tests reuse `tests/layer_client.c` to check version 4
and 5 panel reservations against a maximized native window, swap the
reserved edge, unmap, remap, take exclusive keyboard focus and restore it.
The simulated two-output KMS test binds a panel by output name, verifies
the configured margin in that head's scanout and requires a close on
unplug. For the production adapter run `python3 tests/layer_lifecycle.py`
at scales 1 and 1.5 using `REDIWM_TEST_SCALE`.

Run `make -C tests/native_scene apps` after a normal Debug build. The
target builds the standalone application bundle into its own prefix,
starts it through `zig build run` and uses the generated Calculator entry from both the desktop and
Start, and exercises its Files, Editor and Video executables. Only the
outer comparison compositor comes from the production build. Use
`make -C tests/native_scene apps-build` for the independent build alone.

Run `make -C tests/native_scene xwayland` with Xwayland, Bubblewrap,
user namespaces, GTK 3 with PyGObject and libxcb including Composite and XFixes, plus libXau. A private X listener,
Wayland connection and WM socket connect the nested executable to a
rootless Xwayland with no host X sockets or graphics devices. Both renderers
must show the XCB client's pixels, deliver clicks and keys, update the
window title, remap with a new identity and close via Alt+F4. A real
GTK dialog checks modal focus during keyboard cycling, changing modality
and ownership while mapped, grouped minimization and restoration, focus after close
and independent use after the owner exits. The same XID is remapped
with override-redirect both on and off. The XCB client must receive clicks
on its unmanaged window and popup while the popup stays out of the
taskbar and toplevel list. F10 and Escape exercise GTK menu keyboard
grabs twice. The ordinary Wayland observer must never see the private Xwayland shell. GTK clients
on the two protocols must transfer the clipboard and primary selection
in both directions. The test also checks 200 KB transfers and refuses
unfocused X11 clipboard reads. It also starts Xwayland through the
desktop and supervisor entry points in a private network and filesystem
namespace, launches an XCB app from Start and verifies authority cleanup.
This suite uses SHM with GLX disabled.

For direct GLX, run `make -C tests/native_scene glx render=/dev/dri/renderD128`
with the appropriate Mesa render node, Xlib and GL development headers.
To expose a second render node in the isolated namespace, add
`peer=/dev/dri/renderD129` with the other GPU's path. The selected
node must match the compositor's DMA-BUF feedback. The GLX client
checks its Mesa renderer's PCI vendor and device against that node.
Both the native desktop and supervisor launch Xwayland with `--xwayland-gl`. Start opens a GLX client
that requires direct rendering and a positive Mesa acceleration query.
The parent samples its red frame and verifies a keypress turns it green,
then closes the client with Alt+F4. No physical display is used.

Run `make -C tests/native_scene toolkits` with the desktop-input prerequisites,
GTK 3 with PyGObject, Qt 6 with PySide6 and the Qt Wayland plugin, and
GTK 4 Zenity. The private parent switches between native GTK and Qt clients
for two-way clipboard and primary transfers. It checks that replacing the
primary selection preserves the clipboard, then types into a real Zenity dialog.

Run `make -C tests/native_scene power` with the KMS prerequisites,
dbus-daemon and PyGObject. Its private bus and mock login manager verify
the sleep inhibitor on a two-head managed seat, delivery of LockedHint,
the matching login's Lock signal and refusal of Unlock. The test holds
one flip to ensure the other cannot release the inhibitor. It never
requests an actual suspend.

Run `make -C tests/native_scene idle` with a Debug parent to exercise
ordinary and input-only notifications, zero timeout, resumption, watch
destruction and inhibitors across taskbar minimize and restore. Use
`python3 tests/idle.py` for the production display policy.

Run `make -C tests/native_scene touch` after a Debug build with the
`touch_mapping.py` prerequisites. Only the private production headless
parent loads the simulated input device. The standalone nested compositor
and both desktop variants deliver two contacts to the fullscreen Wayland
peer, then exercise cancellation and hotplug recovery. A second peer
without wl_touch checks primary-button emulation and release on unplug.
The two desktops also open and close Start by tapping its live button.

Run `make -C tests/native_scene input-preferences` for a device-independent
test of the actual pointer adapter: matched overrides, default mouse and
touchpad settings, unsupported capabilities, ambiguous keys and reconnect.
The simulated input lane checks that the native desktop applies non-default
touchpad speed, scroll direction, handedness, tap, tap-drag and
disable-while-typing overrides for an exact persisted USB identity, at
discovery and on seat resume. The same lane drives a known linear Bezier
profile, checks adjusted and raw relative deltas, confirms absolute
coordinates and verifies that a locked pointer does not move.
`make -C tests/native_scene motion-precision` tests the physical pointer's
fixed-point carry, warp and constraint reset without a display.
`make -C tests/native_scene touch-mapping` checks native touchscreen
assignment precedence, logical coordinate bounds, unavailable targets,
ambiguity and reconnect. The mixed-scale KMS fixture maps a simulated
touchscreen to the secondary connector despite its reported primary,
then confirms suspension after unplugging the assigned connector.

Run `make -C tests/native_scene kms` on Linux with libdrm, libseat,
libinput and libudev development files and the native desktop prerequisites. Both KMS-enabled desktop
executables receive a private socketpair and file-backed scanout storage
from the noninstalled fixture. It simulates a display controller, holds a
page flip while two clients commit, checks feedback and idle behavior,
and verifies resource cleanup on early failure and shutdown. Its mock
libseat broker checks pause and resume while a flip is outstanding.
The private libinput fixture checks real Wayland events and the scanout
cursor, including hotplug and a held modifier across a seat change.
For each of the eight output transforms, a known client rectangle and
two points verify the production device-box mapping. Check the original
mode size, upright logical size, pointer delivery and removal of stale
cursor pixels after device removal.
Two simulated controllers with different modes and restricted routing
check seam pixels, output membership, fullscreen targeting, independent
presentation timing and callback ordering. Hold one flip while the other
head services callback-only commits and paints. Verify that the unchanged
head skips a catch-up flip, a subsequent feedback-only commit still gets
a timestamp on its own head and both primary scanout buffers stay intact.
Move the pointer repeatedly across a solid test surface to check for stale
cursor pixels on reuse. A second head at 1.6× checks
physical and logical sizes, preferred scale while straddling outputs,
a full-resolution checkerboard, cursor coordinates and scaled panel
margins. The stacked case puts the denser display above a primary with
a nonzero origin. Verify negative coordinates on both output protocols,
pixels on each side of the horizontal seam and absolute pointer and
touch locations after translating from desktop to output coordinates.
A three-connector case with only two controllers checks disabled
output filtering, primary order, selection of 90 Hz over a preferred 60 Hz
mode and fallback from an unavailable resolution. Simulated DRM events remove the
fullscreen monitor, disconnect all outputs and reconnect the pair with
the original client still mapped. Expected
failure cases print startup and presentation errors. No display connector
or seat is opened by this test.

Production keeps its wlroots output and buffer adapter.
Run `zig build`, `zig build test` and `python3 tests/single_pixel.py`
(headless GLES2 with a render node) for production coverage.

For a scene pass change, pin `WLR_RENDER_DRM_DEVICE` to the same render node
and run `zig build --cache-poison=poisoned test-scene-pass test-hdr test-vulkan`.
Reconfigure when switching nodes or private wlroots builds. Zig 0.17 can
reuse an earlier test environment from its configuration cache. Vulkan tests verify
the active backend, render into buffers with negotiated explicit modifiers,
and read pixels back. The Vulkan target is available when the selected
wlroots and development libraries support it. Run `scripts/shaders.sh check`
after editing shader code or layouts. [Renderer qualification](docs/plans/rendering-backend.md)

`python3 tests/taskbar_contrast.py` qualifies adaptive taskbar contrast
(Clear Air): pixel checks on deterministic light, dark and mixed backgrounds,
moving windows, partial against full redraws, auto-hide and reveal, scale 1.5,
a rotated output, two outputs, material switching, no glass, and idle frames
against an equivalent baseline. Verdicts are PASS, FAIL or SKIP, with
screenshots and crops under `zig-out/test-artifacts/` on failure. `--list`
shows scenarios and profiles. It runs headless: it checks behavior only, not
performance ([plan](docs/plans/taskbar-adaptive-contrast.md)). The `tray_alert`
scenario starts a private PipeWire (`pipewire`, `pipewire-pulse`, `pactl`,
`pw-metadata`) like `tests/hardware_keys.py`, and skips where those are
absent. The harness fails hard if its private configuration is rejected
(`get_config_status`), so an invalid setting can never masquerade as
defaults.

`python3 tests/taskbar_backdrop.py` checks taskbar backdrop integrity
(D3.5d): a uniform window sweeps through the bar's padded capture region in
controlled increments, plain and server-framed, at scales 1 and 1.5, and
every step must equal a full reconstruction of the same scene; it also
asserts stationary stability, capture-region re-blur attribution and
adaptive reader damage. It reuses the contrast harness's sessions. The
`REDIWM_D3_EXPERIMENT` and `REDIWM_D3_HOLD_OVERRIDE` diagnostic variables
(docs/plans/taskbar-adaptive-contrast.md, D3.5d) select full-repaint and
forced-backdrop-refresh experiments on any build; both are off by default.

`python3 tests/arctic_wallpaper.py` checks Arctic Blue's taskbar logo tint,
default wallpaper, ambient fog, the wake from a window drag, reduced motion
and wallpaper overrides. Repeat with `REDIWM_TEST_RENDERER=vulkan REDIWM_TEST_SCALE=1.5`.

`python3 tests/rendering_backend.py` checks config precedence and fallback.
Its noninstalled fixture rejects the initial modeset, fails a frame once or
persistently, and accepts a submission without ever presenting it. It also
checks recovery with a disabled second monitor and continued operation with
a healthy second monitor. `zig build test-rediwm-session` checks that the
first-frame timeout preserves the lock when the supervisor retries on GLES2.
Use `--gles-only --binary /path/to/rediwm` for a `-Dvulkan=false` build.
Use `REDIWM_TEST_RENDERER=vulkan` with `tests/panorama.py`,
`tests/switcher.py`, `tests/scrolling.py cover-flow`, `tests/hdr_linear.py`
and `tests/hdr_content.py`. Run `tests/hdr_linear.py --ten-bit-capture` on
a render node with 10-bit capture support. `tests/rediwm_session.py` covers
crash and device-loss recovery, including a locked session.

### RediWM Vulkan renderer

`WLR_RENDERER=owned-vulkan` selects the experimental RediWM renderer and
allocator for this process. `WLR_RENDERER=vulkan` selects the wlroots device
and importer with the same RediWM drawing pass. Both use wlroots output
commits. Builds enable both when wlroots has Vulkan and the Vulkan development
files are available. `-Dvulkan=false` omits both.

The owned renderer needs a Vulkan 1.2 graphics device matching the DRM render
node, explicit DMA-BUF modifiers and sync-file import and export. An explicit
request fails at initialization if the renderer cannot be created. The
greeter and supervised GLES recovery still use wlroots GLES2.

From a built checkout inside a Wayland session, run

```sh
WLR_BACKENDS=wayland WLR_RENDERER=owned-vulkan REDIWM_SCALE=1 ./zig-out/bin/rediwm
```

Check `rediwm-msg runtime` from a terminal in the nested session. Its
`renderer` field must read `owned-vulkan`. To test on a specific GPU, set
`WLR_RENDER_DRM_DEVICE` to the same render node for the reference and the
candidate. The following checks use private headless or nested outputs.

```sh
umask 077
export WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128
zig build --cache-poison=poisoned test-owned-vulkan test-owned-vulkan-lifetime test-vulkan
python3 tests/rendering_backend.py
python3 tests/owned_gles.py --renderer owned-vulkan
python3 tests/vulkan_drm.py --renderer owned-vulkan --headless
python3 tests/vulkan_lifetime.py --renderer owned-vulkan --cycles 12
REDIWM_TEST_SCALE=1.5 python3 tests/vulkan_lifetime.py --renderer owned-vulkan --cycles 12
export REDIWM_TEST_RENDERER=owned-vulkan
for suite in capture explicit_sync idle wlr_protocols screenshot_tool screenshot_regressions screencast recording panel_damage; do
    python3 "tests/$suite.py" || exit 1
done
python3 tests/hdr_linear.py --ten-bit-capture
python3 tests/recording.py --hdr-capture
python3 tests/hdr_content.py --mpv
zig build --cache-poison=poisoned test-video-integration
```

The lifetime target cycles 50 independent devices, reads a texture after
scene teardown and creates another pass. Set `REDIWM_TEST_LSAN` to the
LeakSanitizer library to check retained allocations. The scene fixture
checks padded and interrupted shm uploads, independent plane locks, video
colour conversion, cropped readback, fences and buffer lifetime. Check
the reported skips on each driver. To include synchronization validation
with the Khronos layer installed, set `VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation`
and `VK_LAYER_VALIDATE_SYNC=1`.

For an exact comparison, follow the [GLES pixel procedure](#rediwm-gles-renderer)
with `--renderer vulkan` on the clean reference and its repeat, then
`--renderer owned-vulkan` for the candidate. Keep both runs on the same GPU.
Reserve physical modesets, direct scanout, hotplug and monitor power checks
for the [dedicated VT procedure](#vulkan-buffer-lifetime-and-physical-outputs).

### RediWM GLES renderer

`WLR_RENDERER=owned-gles2` selects the experimental renderer and allocator
for a normal compositor launch. Check the renderer field of `rediwm-msg runtime`
inside that session. A failed opt-in reports an initialization error. Automatic,
saved GLES2, Vulkan recovery and the greeter retain their usual choices.

From a built tree, choose a DRM render node and use the same one for both
sides of each comparison. The nested test starts its own private Wayland parent
and samples the pixels received by that parent after resizing clients.

```sh
umask 077
export WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128
zig build --cache-poison=poisoned test-owned-gles test-scene-pass test-hdr test-vulkan
python3 tests/owned_gles.py
python3 tests/owned_gles.py --binary zig-out/release-safe/bin/rediwm
REDIWM_TEST_RENDERER=owned-gles2 python3 tests/screencast.py
REDIWM_TEST_RENDERER=owned-gles2 zig build --cache-poison=poisoned test-video-integration
python3 tests/vulkan_lifetime.py --renderer owned-gles2
REDIWM_TEST_SCALE=1.5 python3 tests/vulkan_lifetime.py --renderer owned-gles2
python3 tests/vulkan_drm.py --renderer owned-gles2 --headless
for suite in explicit_sync capture hdr_content hdr_linear recording screenshot_tool screenshot_regressions wlr_protocols; do
    REDIWM_TEST_RENDERER=owned-gles2 python3 "tests/$suite.py" || exit 1
done
REDIWM_TEST_RENDERER=owned-gles2 python3 tests/hdr_linear.py --ten-bit-capture
REDIWM_TEST_RENDERER=owned-gles2 python3 tests/recording.py --hdr-capture
```

Omit `test-vulkan` on builds without Vulkan. The ten-bit fixture prefers XB30
on NVIDIA for GBM capture compatibility and tries XR30 first elsewhere. The lifetime test also needs Wayland EGL.
It verifies both halves of 24 distinct frames through the open output share
and requires reuse of the EGL client's buffer IDs. Its default renderer
remains Vulkan.

`zig build test-scene-completion` verifies the GLES completion policy without a
GPU: failed draws, fence export/import failure, ordering, and retirement of
retained reads. The physical-device `test-owned-gles` fixture also injects a
failed draw after an earlier texture draw, native fence export failure, and
EGLImage binding failures. It checks that a failed pass does not publish a
success timeline point, buffer locks retire, cached image siblings survive,
and a subsequent pass succeeds. CI compiles the device fixture but does not
claim to run it on hardware.

`zig build test-owned-gles-lifetime` creates, draws, reads back and destroys
50 independent renderers on the selected device. It excludes the reference
renderer and video fixtures so their separate driver allocations do not
affect leak checks. On Linux with LeakSanitizer installed, run

```sh
REDIWM_TEST_LSAN="$(cc -print-file-name=liblsan.so)" \
  zig build --cache-poison=poisoned test-owned-gles-lifetime
```

`python3 tests/portal_screencast.py --renderer owned-gles2` requires a
working ScreenCast stack. It starts a private compositor, D-Bus session,
permission store, xdg-desktop-portal and xdg-desktop-portal-wlr, PipeWire
and policy-only WirePlumber. A native consumer uses the file descriptor
from `OpenPipeWireRemote` and checks four two-color patterns in a monitor
stream and in both alpha and opaque window streams, including session release.
It needs PyGObject with Gio, dbus-daemon, pw-metadata, the PipeWire development
headers and the Wayland EGL fixture dependencies. `tests/screencast.py` runs
this case automatically when available and reports missing dependencies.

Add `--gstreamer` to `tests/portal_screencast.py` to check a second consumer
with GStreamer's PipeWire, video conversion and appsink plugins, plus Gst
and GstVideo introspection. The sink reads pixels immediately without
scheduling them for playback. This client can briefly pause the stream
during negotiation. With xdg-desktop-portal-wlr 0.8.4 we saw a duplicate
frame request on that transition even on clean HEAD. The same workload
passed with [0.9.0](https://github.com/emersion/xdg-desktop-portal-wlr/releases/tag/v0.9.0).
To test a private build, prepend its binary directory to `PATH` for the
test command. The fixture prints the selected backend path.

For a pixel comparison set `BASE` to a clean baseline compositor binary.
Make fresh captures on each GPU. First check the baseline against itself.
The harness masks the changing taskbar and covers scale 1, 1.5 and mixed outputs.

```sh
golden=$(mktemp -d)
scene_pixels() {
    python3 tests/scene_baseline.py --configs scale1,scale1.5,mixed --modes clean \
        --no-perf --seconds 1 --tolerance 0 "$@"
}
scene_pixels --binary "$BASE" --capture "$golden"
scene_pixels --binary "$BASE" --compare "$golden"
scene_pixels --renderer owned-gles2 --compare "$golden"
```

Headless blanking, scanout and nested buffer commits leave physical KMS,
hardware cursor behavior, connector changes and monitor sleep/wake unqualified.
Reserve those checks for the dedicated VT procedure below, adding
`--renderer owned-gles2` to the display probe.

### Vulkan buffer lifetime and physical outputs

Run `REDIWM_TEST_RENDERER=vulkan python3 tests/idle.py` on a render node to
check repeated client and wallpaper uploads while every display is off. It
measures GPU allocation where DRM exposes totals and exercises failed wake
commits on one and two outputs. `zig build test-vulkan` also checks that
a saturated renderer admits another pass when a fence completes.

Run `python3 tests/vulkan_lifetime.py` on a Vulkan-capable render node with
`vkcube` and the capture fixture dependencies. It keeps an output capture open
while a real explicit-sync Vulkan client repeatedly resizes behind taskbar
glass and disconnects. It checks that the client keeps reusing buffers, the
recording shows changing frames, a known marker retains its pixel color, and
the recorder still captures after each disconnect. The same fixture opens and
closes 96 window shares while the target stays mapped, checks GPU memory and
file descriptors after warm-up, and retries a failed capture on the same session. Repeat at
`REDIWM_TEST_SCALE=1.5` and use `WLR_RENDER_DRM_DEVICE` to select the compositor's
render node on multi-GPU hosts. `--cycles` sets the number of client lifetimes.
The two-output case delays a release fence for a client spanning both
outputs and checks that the client waits for the last GPU read.

`python3 tests/vulkan_drm.py --headless` exercises fullscreen DMA-BUF
scanout, pixel capture and blank/wake without taking over a display. The
Wayland EGL client needs wayland-egl, EGL and GLES2 development files. The
probe uses scale 1 so client and output pixels match. Headless uses implicit
sync because the backend has no KMS release timeline. The physical probe
keeps normal sync negotiation.

For virtual KMS, use a dedicated text VT inside a virgl guest. Choose the
guest connector and the guest render node. For example, run

```sh
python3 -u tests/vulkan_drm.py --renderer owned-gles2 --output Virtual-1 --virtio
```

The guest must use virtio_gpu. It can report a zero refresh counter and
RediWM draws its software cursor, which the probe client hides to allow
scanout. The test still checks advancing hardware timestamps, zero-copy
feedback, capture, blanking and wake. Add `--reconnect` when the virtual
display can disconnect. A VM cannot qualify a physical cursor plane, cable
or monitor power transition.

For physical qualification, first run `python3 tests/vulkan_drm.py --list-connectors`
from your desktop. It only reads sysfs. On a hybrid system, match
`WLR_RENDER_DRM_DEVICE` to the connector's render node. Then start the
probe as a regular user from a dedicated text VT. The test starts a
private compositor on the seat. F12 exits it. Replace the example node
and connector with the pair from your machine.

```sh
WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 python3 -u tests/vulkan_drm.py \
  --renderer owned-gles2 --output DP-1 --reconnect > /tmp/rediwm-owned-drm.log 2>&1
```

Use `--renderer vulkan` or `--renderer owned-vulkan` for the Vulkan pass.

Follow the log over SSH so the test VT stays active. Unplug and reconnect
the selected monitor when prompted. Omit `--reconnect` for a fixed panel.
The probe repeats fullscreen scanout and capture after wake and reconnect.
It requires hardware-timed vsync presentation on the selected output
before and after fullscreen, blank/wake and reconnect, plus forward progress
without failed output commits. It verifies zero-copy presentation on the
fullscreen client, checks both halves of the green and blue image through
IPC capture, requires scanout again and then checks the return to windowed
composition. Record the Vulkan device and driver identifiers printed at
startup with the connector and results. A cross-GPU copy cannot qualify as
zero-copy. Verify the monitor goes dark and the cursor is visible, correctly colored,
and moves after wake and reconnect. `--observe-seconds` extends the pauses for
those visual checks. The automatic wake uses synthetic input and exercises
display power, without suspending the machine.

`zig build test-video-integration` runs the video suite with generated FFmpeg
clips and a paced null audio device. It checks VAAPI and shm pixels, software
fallback, frame steps, keyframe scrubbing, volume and mute, playback rate
and idle threads. It checks external SRT selection, multiline captions and
cue changes between video frames. It drives the real Files chooser and a Wayland
URI-list source, checks the fullscreen cursor and inspects the player’s idle inhibitor.
Use `WLR_RENDER_DRM_DEVICE` to select each GPU on a hybrid system.
`python3 tests/video.py` runs the silent subset with the installed player.

`python3 tests/fifo.py` checks commit-timing-v1 deadlines against presentation
feedback, ordered timed and untimed commits, timer destruction, and synchronized
subsurfaces. The video integration suite also compares the player's requested and
actual presentation times. Headless runs exercise the deadline fallback. Testing
the fixed-refresh prediction requires a physical DRM output with hardware vblank
timestamps.

The long-running Files archive benchmark is skipped by default. Run it with:

```sh
REDIWM_RUN_BENCHMARKS=1 zig build bench-files-archive
```

The Files I/O responsiveness measurement (S5) is opt-in the same way. It runs
the production I/O service under heavy copies and an extraction and reports the
UI thread's cost and each job's progress; its settings are at the top of
`src/files/io_bench_tests.zig`:

```sh
REDIWM_RUN_BENCHMARKS=1 REDIWM_IO_BENCH_DIR=/path/on/target/fs zig build bench-files-io
```

`zig build test-wlroots` checks the complete exported wlroots API against the
installed headers and tests embedded input-device lifecycles; it is included
in `zig build test`.

`zig build test-platform` runs the OS-specific parts (`src/platform/`: child
handles, file watching, own executable path) against real processes and
temporary directories.

`zig build test-login-manager` tests ConsoleKit2 session ownership, identity
rejection and private user-bus startup against independent private-bus peers.

`tools/freebsd-cross/check.sh [-Doptimize=ReleaseSafe | test]` cross-builds the
tree for FreeBSD on this host (Arch, `bwrap`); run it after touching OS
interfaces, C headers or `src/platform/`. It proves compilation only.

Run affected integration suites after building. Find suites and flags in
[tests/](tests/) and build targets in [build/tests.zig](build/tests.zig).
Compare failures with a clean HEAD worktree before calling them regressions.

`python3 tests/scrolling.py` exercises keyboard scrolling, layer
order, modal dialogs, and layout memory across a Canvas round trip and a
restart. Repeat with `REDIWM_TEST_SCALE=1.5` for fractional-scale geometry.
The `outputs` case uses two adjacent mixed-density displays to check that a
column and its popups draw and receive input on their own output. It also
checks surface enter and preferred scale, window transfers and monitor hotplug.
The `direction` case puts a portrait display beside a landscape one: rows
stacked down the portrait strip, arrow keys along and across it, the
`scroll_direction` setting from IPC and Settings, and a strip that moves to the
landscape display and back.
The `gestures` case swipes and two-finger scrolls a strip (1:1 motion, the
release snap and fling, the rubber band), steps columns with the wheel, resizes
columns and windows by dragging, and drops windows between and into columns,
including edge scrolling while dragging. `tests/scrolling_perf.py` adds the
same swipe to its reveal/pan comparison. The `polish` case checks the strip
overview (Super+A, Escape, picking a culled column), the position bar while
the strip moves, and neighbors gliding when a column opens or closes.
Run `python3 tests/scrolling.py x11` with GTK3 and Xwayland to check the first
click and its client-local coordinates on each side of the monitor edge. The
fixture also pauses its private Xwayland process to check queued clicks and
windows disappearing during a handoff.
Use `python3 tests/scrolling_perf.py` after a ReleaseSafe build to compare a
keyboard reveal and a canvas pan over the same windows and distance, and to
measure idle callbacks for culled and hidden windows.

Integration dependencies: Python 3 + Pillow, C compiler, `wayland-scanner`,
wayland-protocols and GLES2; D-Bus suites also need PyGObject,
`dbus-run-session` and `busctl`. Check each suite for extra dependencies.

Run `python3 tests/single_pixel.py` at scales 1 and 1.5 for client alpha and
background blur. Repeat with `REDIWM_NO_GLASS=1` to check the capability event
and rendering with blur disabled. `python3 tests/night_light.py` uses wlsunset
or gammastep when installed to test gamma ownership, rejection and restoration
against simulated per-output gamma tables.

For RediFlow, run `zig build files-test-fixture test-flow` after a normal
build. Run `python3 tests/flow.py` for editing, history, retries, shortcuts,
background actions and a real timer (up to a minute). The optional arguments
`flow`, `boundaries`, `ordinary` and `schedule` select individual groups.
The boundary fixture holds an IPC reply while closing the editor or locking
between steps. Use
`REDIWM_TEST_LIGHT=1 REDIWM_TEST_SCALE=1.5 python3 tests/flow.py flow`
for a contrasting theme and fractional scale. The tests use Python Pillow
with WebP support and a private session bus.

Run `python3 tests/flow_devices.py` for private audio, Wi-Fi and MPRIS,
power profiles and a simulated USB drive with an actual Files backup.
The Linux fixture uses `cc` to supply a matching mount table. The Files
endpoint test pauses an admitted copy and swaps filesystems before writing.
It uses the null-output player fixture, PyGObject, PipeWire with PulseAudio
support, WirePlumber, `pactl`, `pw-metadata` and `busctl`. The suite runs
in a temporary home without mounting devices or changing host settings.

Run `zig build test-clock` for time zone conversion, alarm recurrence, saved
places, countdowns and lap timing. Run `python3 tests/clock.py` and repeat
with `REDIWM_TEST_SCALE=1.5` for keyboard and pointer interaction, resizing,
theme reload, helper recovery and notification actions with the window closed.
Set `REDIWM_CLOCK_SHOTS` to a directory to keep the IPC screenshots.

App checks include [calculator](tests/calculator.py), [RediTerm](tests/terminal.py)
(its Bash and zsh integration alone, no compositor:
[shell integration](tests/terminal_shell_integration.py)),
[editor](tests/editor.py),
[editor visuals](tests/editor_visuals.py) and
[Files input methods](tests/files_ime.py). Input methods in the shell's own
fields: [shell IME](tests/shell_ime.py). Run `python3 tests/text_input_v1.py`

Run `python3 tests/files_client_inspection.py` to qualify the client
inspection transport (#338): a window's application answers the
automation-gated `get_client_tree` IPC query with a read-only snapshot of
its actionable regions, and the suite drives Files entirely through
semantically resolved targets — toolbar controls, sidebar rows, file
entries by name and path, the play overlay on audio rows, menu rows by
action, dialog footer buttons — verifying observable behavior after each
interaction. It covers window scoping across two windows, close and
relaunch, bounded entry windows in a 2000-entry folder, malformed
requests, and the automation gate. Pass the
`rediwm-player-test` fixture (built by `zig build test-files-audio`) as
the first argument to also qualify the player section controls and
playlist rows through the paced null-device player; without it those
sections are skipped.

Run `python3 tests/ui_semantic_helpers.py` to qualify UIDriver's strict
`client_*` helpers over the same transport: identity resolution inside a
named window, fresh geometry before every interaction, and explicit
refusals for missing, ambiguous, disabled, clipped and obscured targets
with actionable diagnostics. The suite also proves bounded state waits
(no sleeps), wheel scroll-reveal of off-screen entries with direction
learning, semantic drags, transport failures (an application that
publishes nothing, a frozen client timing out), window destruction during
interaction, and that the legacy shell-panel helpers keep working beside
the new ones.

Run `zig build test-files-audio` for [Files audio](tests/files_audio.py):
the sidebar player section and the queue popover, the play overlay on
rows, double click, seeking, Previous/Next/Repeat, wide, narrow and
hidden-sidebar layouts, collapse and Stop — every pointer interaction
resolved by identity through the strict helpers, playback observed
through the player's MPRIS interface on a private session bus. Run
`python3 tests/files_relaunch_input.py <fixture>` (the same
`rediwm-player-test` fixture) for the relaunch regression (#287): the
original process must exit after its last window closes, a fresh process
must map a new window, and mouse selection, keyboard navigation and
audio activation must all act in it; pass `--width`/`--height` to
qualify another layout configuration.
for legacy fields, v3 coexistence, IME reconnect and lock isolation.

Application colors: `python3 tests/app_colors.py` checks snapshot exports and
opt-in following with a private bus, scratch HOME/XDG directories, and real
GTK3/GTK4/Qt5/Qt6 palette probes when installed. Qt probes require the
matching `qt5ct` or `qt6ct` platform plugin as well as Qt development files.
Use `REDIWM_TEST_REQUIRE_QT6=1 python3 tests/app_colors.py --manual-only` to
check snapshot exports and fail if the Qt6 probe cannot run. The full suite
keeps clients open across theme changes, closes Settings, checks portal
publication and compositor restart, and verifies that disabling following stops exports. Qt probes that preload a
stand-in `libqt<N>_shim.so` check the Chromium colors, also after Dark mode is
switched in Settings. Repeat with
`REDIWM_TEST_SCALE=1.5`. Browser chrome still needs a visual check with isolated
profiles in GTK/Qt/System/Linux theme mode; never use the host browser profile.
For Brave, check the tab strip against the active tab, a context menu's
shortcuts and disabled items, and the print preview (Ctrl+P) with a dropdown
open, with Dark mode both off and on, under a real xdg-desktop-portal with the
rediwm and gtk backends. Brave's Qt mode reads Qt colors only at startup.

SSH keys: `zig build test-keys` and
`dbus-run-session -- python3 tests/keys_settings.py` (repeat with
`REDIWM_TEST_SCALE=1.5`). Fixtures generate OpenSSH and legacy RSA keys in a
scratch home, compare fingerprints with OpenSSH, verify passphrase changes,
and exercise the real Settings fields. They never use the host's keys or
agent. Requires OpenSSH and OpenSSL; the Trash is the fixture's own. `--helper-only` skips the compositor; `--bin-dir` selects
the helper and compositor builds together.

Firewall: `zig build test-firewall` (parsers, validation, nftables/pf
rendering), `python3 tests/firewall_helper.py` (the real helper as namespace
root in `unshare -rmn`, against real nftables in an empty network namespace;
config and run directories on tmpfs, nmcli/systemctl/ufw/firewall-cmd
hidden) and `python3 tests/firewall_settings.py` (Settings with a fake pkexec
and helper in a private mount namespace; needs a `/etc/subuid` range; repeat
with `REDIWM_TEST_SCALE=1.5`, `FIREWALL_TEST_SHOTS=<dir>` keeps screenshots).
Neither touches the host firewall. pf output is checked on FreeBSD with
`pfctl -nf`.

Keyboard layouts and input methods: `python3 tests/input_sources.py` starts
its own `dbus-run-session` with a fake Fcitx5 controller; it never reaches the
host's Fcitx. Layout labels need libxkbregistry.

## RediFonts

After `zig build`, run the following with Pillow, dbus-run-session and
DejaVu Sans. The renderer fixture uses `cc`, `pkg-config` and `fc-match` to
check Arabic and Latin glyph order across wraps and the lifetime of twelve
8 MiB staged specimens while the Cairo context stays alive.
Install Python fontTools to include the collection and web-font checks.

```sh
python3 tests/redifonts.py
REDIWM_TEST_LIGHT=1 REDIWM_TEST_SCALE=1.5 python3 tests/redifonts.py
```

The test uses a private desktop and a temporary user font directory. It
checks filtering, specimen selection, wrapping, live edits, the preview
required for installation, and the installed bytes after a source changes.
It also checks name conflicts, invalid files and collections, symbolic links,
a FIFO and the size limit. Use `REDIWM_TEST_BIN_DIR` to select another build.

## RediDrop

After a Debug build, run these checks with Python 3.11 or newer.

```sh
python3 tests/redidrop.py
python3 tests/redidrop_ui.py
REDIWM_TEST_LIGHT=1 REDIWM_TEST_SCALE=1.5 python3 tests/redidrop_ui.py
```

The transport checks run over loopback, including two simultaneous
listeners with the same certificate. A standalone C fixture uses barriers
to change a source file or revoke an invitation during a read and to
revoke an upload just before publication. It uses `cc` and `pkg-config`
with the app’s development libraries.
The checks cover discovery, pairing, transfer contents, changed files, revocation,
interrupted uploads and conflicting inbox names. Add `--browser` for the
mobile page with Playwright and Chromium, or `--expiry` to wait for the
real ten-minute invitation deadline.

The UI test needs Pillow with WebP, wl-clipboard, ZXingReader and
dbus-run-session. It launches a private compositor, sends from Files,
checks direct drops and queue selection, pastes images and text, scans the
actual invitation and verifies revocation. Set `REDIWM_TEST_BIN_DIR` to
test another build.

## Isolation and harness

- Use a private headless compositor, temporary home/XDG directories and private
  D-Bus services (`DBUS_SYSTEM_BUS_ADDRESS` points to the fixture bus). Never
  touch host displays, buses, audio, power, printers or real credentials.
- Keep runtime directories private (`umask 077`); isolate `XDG_STATE_HOME`
  (layout autosave), `XDG_DATA_HOME` (recent files) and `XDG_CACHE_HOME`.
  Files suites set `REDIWM_FILES_DEVICES=0` to avoid host disks.
- Reuse [ipc_client.py](tests/ipc_client.py): `IPCClient`, `spawn_compositor`,
  `stop_process`. Custom launch environments need `REDIWM_IPC_AUTOMATION=1`.
  Prefer IPC state/events and `wait_for_frame` over pixels or sleeps; wait for
  `window_geometry_settled` before pointer input or geometry checks.
- Select `WLR_RENDER_DRM_DEVICE` on multi-GPU machines; without hardware use
  Mesa llvmpipe (`WLR_RENDERER_ALLOW_SOFTWARE=1`). Use output screenshots for
  pixels: GLES2 can release CPU buffers after upload.
- Repeat UI checks at `REDIWM_TEST_SCALE=1.5`; supporting suites also accept
  `REDIWM_TEST_OUTPUTS=2`. Check script-specific arguments. Fractional GLES2
  pixels may differ by one level.
- `zig build -Ddamage-audit=true` checks missed damage and stale resolve groups;
  keep logs with `REDIWM_TEST_LOG_DIR`. It disrupts timing-sensitive tests.
- Update IPC expectations explicitly in `src/ipc_serializers.jsonl` and
  `tests/msg_v1.json`; never derive expected results from the implementation.

## Languages and locale correctness

Run `zig build i18n-check`, `zig build i18n-lint`, `zig build test-i18n` and
`python3 tests/i18n.py`. Follow [translation review](po/README.md); generate
private locales with `localedef` + `LOCPATH`, never change host locales.

## Further checks

Measure performance with ReleaseSafe and identical renderer/scale/input settings;
see [scene_baseline.py](tests/scene_baseline.py), [motion_perf.py](tests/motion_perf.py)
and [startup_perf.py](tests/startup_perf.py). Stats requests enable timers and
add overhead; keep CPU comparisons free of them. `frame_time_ms` is the commit
interval; CPU and GPU work overlap, so do not add their timings.

Measure frame scheduling (frame event, render start, commit, presentation, age
of the content shown) with a `-Dframe-trace=true` build and
[frame_latency.py](tests/frame_latency.py), which runs an isolated session or
analyzes a traced compositor's log. The option compiles the trace in; normal
builds contain none of it. Headless presents synchronously, so only the cost
columns mean anything there; presentation latency needs DRM (a spare VT) and
the `present flags` line showing vsync with a hardware clock.

For Linux scheduling comparisons, run the same workload throughout the
measurement window. On an unprivileged account without direct RT or nice
rights, compare these private headless runs.

```sh
zig build -Dframe-trace=true -Doptimize=ReleaseSafe --prefix zig-out/frame-trace-late
DBUS_SYSTEM_BUS_ADDRESS=unix:path=/nonexistent-rediwm-bus python3 tests/frame_latency.py --late off --scenario event
prlimit --rttime=0:0 python3 tests/frame_latency.py --late off --scenario event
python3 tests/frame_latency.py --late off --scenario event
```

The first disables the system bus for the test process tree. The second
makes the RT guard ineligible, exercising the nice fallback. The last
uses automatic scheduling. Check the printed policy, priority, nice and
any demotion for every run. A refused request can leave multiple runs
under the same policy. The pointer IPC time includes Python, socket
transport, compositor dispatch and the reply. Only one request is in
flight, so long stalls reduce the sample count. See the
[scheduling investigation](docs/agent-notes/scheduling.md) for limitations.

Audit memory retention with [memory_retention.py](tests/memory_retention.py):

```sh
python3 tests/memory_retention.py --app files --cycles 50 --out /tmp/files-retention.json
python3 tests/memory_retention.py --app control-center --cycles 50 --out /tmp/settings-retention.json
```

The default binary is `zig-out/release-safe/bin/rediwm`; apps come from the same
directory. Each run uses one private compositor, five warm-up cycles, then
repeatedly opens and closes the same app. It waits for client exit, close
animation teardown and frame barriers before recording PSS, private clean +
dirty memory, swap, scene-node counts, FDs and DRM fdinfo counters. JSON includes
every cycle, growth and slope, baseline/final smaps, binary hash and shutdown
logs. `--scale 1.5`, `--close-mode kill`, `--no-animations` and `--no-glass`
exercise other paths; `--settle` controls the post-close delay (default 1 s).
Scene counts must return to the warmed baseline. Optional
`--max-private-growth-kib` (last five samples' median minus baseline) and
`--max-pss-slope-kib` set machine-specific memory gates. Compare identical builds,
renderer, scale and workload settings: allocator/driver caches can retain a
bounded high-water mark, and PSS varies with other processes sharing pages.
DRM counters are per client (duplicate FDs removed); shared objects can still
appear in multiple clients, and PSS alone cannot establish GPU retention.
Restarting an app measures retention in the compositor, not leaks within a
long-lived app process. Use Debug separately to check shutdown leak reports.

Hardware, login, browser/OBS sharing and toolkit IME checks remain manual. See
[rendering](docs/agent-notes/rendering.md), [tiling qualification](docs/plans/optional-tiling-qualification.md)
and [printer qualification](docs/plans/printers-qualification.md).

Pointer settings: `python3 tests/input_persistence.py` drives the real Settings,
reload, hotplug and restart paths with a noninstalled libinput fixture. Repeat
with `REDIWM_TEST_SCALE=1.5`; set `WLR_RENDER_DRM_DEVICE` on multi-GPU hosts as
above. No host input devices are configured. For manual hardware qualification,
select a touchpad and external mouse in Settings, give them opposite natural
scrolling and different speeds, and verify both in a client. Check tapping,
tap-drag and disable-while-typing on supported hardware. Unplug the selected
mouse with the selector open, reconnect, reload configuration and restart the
compositor; verify each device's values and behavior again. A device identified
by physical path follows its port; see [configuration](README.md#configuration)
for identity limitations.
Check the type icon and friendly name (including a trackball, if available).
An edited control should switch from Default to Custom. Reset one device and
verify that it returns to Default immediately while the others remain unchanged;
then change a global default and check that the reset device inherits it after
reload, reconnection and restart.

Settings is the separate program `rediwm-settings`: `python3 tests/settings_process.py`
kills it, freezes it and sends its requests with nonsense; the session must not
notice.

Power policy: `python3 tests/power_settings.py` uses private PowerProfiles and
logind services, redirected sysfs backlights and power events, and a fake
brightnessctl. It checks device selection, startup writes, repeated keys,
readback, denial, lost replies and the helper fallback. Repeat with
`REDIWM_TEST_SCALE=1.5`. Also run `tests/idle.py`, `tests/power.py`,
`tests/power_profiles.py`, `tests/battery_popup.py`, `tests/control_center.py`,
`tests/hardware_keys.py`, `tests/keyboard_backlight.py` (Linux),
`tests/greeter.py`, and `tests/i18n.py`. On hardware,
qualify lid close/open, external-monitor removal with the lid closed, suspend
and resume after unplugging, keyboard lighting and firmware charging-limit
readback. Keep real power actions out of automated tests.

Run `python3 tests/event_sounds.py` for event sounds: theme inheritance, the
system bell, IPC, notifications, power edges, Settings' switches and previews,
with empty sound files and a stand-in for `paplay`. It runs on Clint too,
where it also plugs simulated devices in and out. The volume keys need
PipeWire, WirePlumber and `pactl`, and use a private server. `zig build test-event-sounds` covers
the lookup rules and the playback limits. Clint's login, logout, console
switches and audible playback need a physical seat.

Run `python3 tests/audio_mute_fade.py` to check the bass and treble filter
with a private PipeWire server and WirePlumber. It checks mute fades, daemon
reconnection and uninterrupted playback across a shell restart. On Linux it
also checks that the compositor keeps its early `RLIMIT_RTTIME` warning
while the filter is active, before and after the restart.

Run `python3 tests/desktop_notes.py` for sticky note input, text clipboard,
movement between differently scaled monitors, save and restore on restart,
failed-save recovery without further edits, and deletion. It uses
isolated data directories and headless IPC screenshots.

Run `python3 tests/desktop_canvas.py` for Canvas fit zoom, edge panning,
arrow pixels, drag suppression, Settings persistence and live reload. Repeat with
`REDIWM_TEST_OUTPUTS=2 REDIWM_TEST_SCALE=1.5` to check shared monitor edges.

Canvas overview: `python3 tests/overview.py` checks the rendered 2×2 and
2+3 grids, live minimized previews, restoration, pointer and keyboard selection,
hover and wheel magnification of a preview,
consumed input, client teardown, config reload and reduced motion in a private headless session. Repeat with
`REDIWM_TEST_SCALE=1.5 REDIWM_TEST_OUTPUTS=2`. Also run `focus_zoom.py`,
`desktop_zoom.py`, `keyboard_shortcuts.py`, `shortcuts_inhibit.py`,
`pointer_constraints.py` and `switcher_ime.py` after changing its input routing.

The cover-flow switcher draws its cards through the pane shader
(`scene_output_cover_flow.c`): after changing either, run `zig build
test-scene-pass` (its `card_edges` case checks antialiased card edges and the
reflection, `pane_strokes` the panes), `python3 tests/switcher.py` (cover-flow
thumbnails) and `python3 tests/scrolling.py cover-flow` (the row follows the
taskbar order on a scrolling desktop).

Run `python3 tests/hybrid_zones.py` for split and merge through Settings,
header clicks over an enabled desktop, both divider orientations, scaled
window-edge drags, independent zoom, the per-zone wallpaper chooser and reset,
popup boundaries, fullscreen, Canvas
panning and restoring the zones across a restart. Repeat with
`REDIWM_TEST_SCALE=1.5` for fractional scale. The `--x11` case checks GTK's
first button event and client coordinates in each zone. The `--outputs` case
checks that both zones follow their monitor through unplug and reconnect.

Run `python3 tests/panorama.py` to check live side panes, pointer-driven perspective, projected input,
client input and focus without switching workspaces, pane-filling drops and undo
in all four Desktop modes, and saved Desktop preferences. Repeat with
`REDIWM_TEST_SCALE=1.5`. With GTK3 and Xwayland, add `--x11` to verify that
overlapping X11 clients receive clicks at the displayed coordinates.

## Video player DRM benchmark

`tests/video_bench.py --live-output` briefly opens fullscreen windows on the
named physical output in a running RediWM session. The default four paired
rounds take about 4½ minutes. Use a quiet machine on AC. The harness holds
RediWM's temporary screensaver inhibitor during the run and releases it on
exit, including on interruption. It requires Linux, FFmpeg, mpv with
`dmabuf-wayland`, Python with PyGObject, a readable Intel package-0 RAPL
counter, and the selected GPU's per-client DRM video-engine counters.

```sh
zig build -Doptimize=ReleaseSafe --prefix zig-out/release-safe
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi \
  -i testsrc2=size=1920x1080:rate=60:duration=40 -vf scale=out_color_matrix=bt709 \
  -an -c:v libx264 -threads 6 -preset veryfast -crf 20 -g 120 -bf 3 \
  -pix_fmt yuv420p -color_range tv -colorspace bt709 -color_primaries bt709 \
  -color_trc bt709 /tmp/phase2-1080p60.mp4
python3 tests/video_bench.py --live-output eDP-1 --render-node /dev/dri/renderD128 \
  --clip /tmp/phase2-1080p60.mp4 --json /tmp/video-drm.json
```

Use the actual connector and render node. Each player gets the same clip,
window geometry and settling period. The sampler reads process CPU, per-thread
paused context switches, decode-engine time and package energy at the edges
of each interval. It checks fullscreen ownership, output state, VAAPI and
media progress. Native progress uses packet DTS at the demuxer's read head.
mpv exposes its media clock. `--state paused` repeats just the idle samples.
`--headless` in place of `--live-output NAME` exercises the harness in a
private compositor. Physical measurements and raw samples are in the
[player plan](docs/plans/video-player.md#phase-2-measurements).

## HDR qualification

Run `zig build test-hdr` with a GLES2 render node. Select it with
`WLR_RENDER_DRM_DEVICE` on a multi-GPU machine. The fixture checks linear
composition, absolute PQ values at several desktop white levels, the SDR
capture shoulder and 10-bit targets where available. On drivers that import
linear NV12 or P010 it also checks BT.601, BT.709 and BT.2020 in both ranges.
Record any skipped formats with the driver and device.

Run `python3 tests/hdr_content.py` and `python3 tests/hdr_linear.py` at
`REDIWM_TEST_SCALE=1` and `1.5`. The former attaches a pattern of grays,
saturated primaries and white once, changes its Wayland description on
successive commits, and compares the raw and SDR IPC samples with independent
transfer functions and gamut matrices.
Add `--mpv` to the content test for a real gpu-next Wayland Vulkan client
with a lossless HDR pattern (requires FFmpeg and mpv). The raw IPC reply
reports the signal code in eight bits per channel. The linear test checks
retained damage, capture protocols and a mixed-output desktop. Run
`python3 tests/hdr_linear.py --ten-bit-capture` on a GPU that offers 10-bit
shm readback to exercise the recorder protocols with a 10-bit swapchain.
On a headless or nested output the final signal is SDR.

For idle cost, use identical ReleaseSafe builds, one render node, and a quiet
machine on AC. Run `python3 tests/hdr_idle.py --baseline /path/to/phase5/rediwm`.
It alternates the baseline and candidate in fresh 1280×720 sessions and reports
CPU as a percentage of one core, thread switches per second, process
memory and DRM memory by client. The default is three 15-second samples per
build and setting. GPU buffers can also be mapped into the process, so compare
DRM residency and PSS separately.

The 2026-11-24 reference run used Intel i915 and one headless GLES2
output at scale 1. Each row shows the median of three 15-second idle runs
with no recorder or video playing. Phase 5 is commit `bc268ec`.

| Build | HDR setting | CPU, % of one core | Thread switches/s | PSS, MiB | Private, MiB | i915 resident, MiB |
|---|---|---:|---:|---:|---:|---:|
| Phase 5 | off | 0.039 | 2.00 | 64.87 | 55.33 | 20.66 |
| Phase 5 | on | 0.027 | 0.87 | 70.38 | 60.51 | 30.21 |
| Phases 4 + 6 | off | 0.031 | 0.80 | 65.59 | 55.28 | 20.66 |
| Phases 4 + 6 | on | 0.046 | 1.07 | 71.02 | 60.15 | 30.21 |

### On a physical HDR10 display

Use a dedicated DRM session with IPC automation enabled for the probes. Record
GPU, driver, kernel, connector, mode, refresh, EDID luminance and monitor
picture mode alongside the results.

1. Record the EDID with `edid-decode` and the connector properties and plane
   formats with `drm_info`. Enable HDR in Settings. Confirm `hdr_supported`
   and `hdr_active` in `rediwm-msg outputs`, 10-bit output, PQ metadata,
   BT.2020 signaling and the monitor's HDR indicator. Toggle off and on,
   change mode, and check the SDR return and any `hdr_refused` log.
2. With a normal output transform, neutral night light and the pointer clear
   of the bars, run `python3 tests/hdr_content.py --live-output DP-1` using
   the actual connector name. The probe opens a temporary fullscreen client.
   Run it with HDR off and on. If the display caps white, supply the logged
   value with `--effective-white NITS`. Repeat at another SDR white level.
   The PQ bars keep their absolute codes while SDR white follows the setting.
   The raw checks read the compositor's buffer before KMS and the monitor.
   If those pass and the physical pattern still shifts hue, record the
   connector's `Colorspace`, `HDR_OUTPUT_METADATA`, `max bpc` and picture mode.
   Compare the monitor with a known HDR reference still or a colorimeter.
3. Play HDR10 video in mpv, enable HDR in a Proton game using its Wayland
   driver, and play HDR video in a browser. Check dark detail, saturated
   colors, highlights and SDR UI. Move each client across an HDR/SDR pair,
   including a window straddling the seam. Change HDR while it stays mapped.
   Compare fullscreen direct scanout with a composited frame and repeat
   with night light on. Check the software cursor and gamma-client refusal.
   For a game with washed-out colors, record its Proton version and the
   window's `id` and `backend` from `rediwm-msg --json windows`. With the
   game's HDR mode enabled, run `rediwm-msg --json window-debug <id>` and
   inspect `surface_colors` for the game-sized buffer, including subsurfaces.
   HDR10 reports `st2084_pq` and `bt2020`. Null values identify an untagged
   surface that RediWM treats as SDR. Record `rediwm-msg --json outputs`
   alongside this to distinguish the game submission from the monitor signal.
4. Check a screenshot, grim, window and monitor portal shares, and a recording
   in OBS or wf-recorder. Compare SDR highlights and skin tones on an SDR
   display. Lock and unlock during a share, then unplug and reconnect the
   HDR monitor. Check capture denial while locked, correct preferred colors
   after reconnect, and the greeter's signal as in step 5.
5. Login transition (rediwm-dm). Leave the greeter at its defaults. In
   Settings, select a nonpreferred refresh rate and fractional scale on an
   SDR output, then log out. Check the `rediwm-hdr 3` snapshot at
   `/var/lib/rediwm-appearance/<uid>/hdr`. Each row contains the connector,
   monitor hash, width, height, refresh in mHz, SDR white, HDR flag and scale.
   Check the greeter’s first output log for that mode and scale. Log in twice,
   including a quick login after logout. Check the journal for `the quiet
   frame is on screen` before the DM brings the session VT forward. Check
   that the session inherits the frame without a black flash. Change
   only the scale, then only the refresh rate, and repeat.
   With HDR enabled, verify `HDR10 on` on the first greeter frame and no
   signal change at login. Turning HDR off or a driver refusal should leave
   the mode listed with `off`. Idle blanking must preserve the last lit state.
   Cycle between accounts with different settings and an account without a
   snapshot. Try an unavailable refresh, a different monitor on the same
   connector, and a malformed file. Check the fallback to `greeter.toml` or
   the preferred mode and ensure that every account can still sign in.

### Native notification delivery

Run `zig build test-notification-client --summary failures` for the bounded
queue, copied message fields, and delivery to a fake external daemon on a
private D-Bus session. The fixture replaces the daemon and checks that the
client does not replay a timed-out call, and that shutdown does not wait for
a missing reply.

Run `REDIWM_TEST_RENDERER=gles2 zig build test-notification-client-builtin
--summary failures` for one native Files-style notice to the compositor's
built-in daemon on a separate private bus. Check that it appears once in
notification history, with the original app name, title, and body.

Files uses the configured session bus; Desktop uses that client only for
an external daemon and keeps its in-process path for the built-in one.
A queue admission is not a delivery confirmation. The worker logs
saturation, unavailable connections and unconfirmed delivery. It never
replays a call already accepted by the transport. Files gives queued
notices a short best-effort drain at process exit, after its coordinator
has ended. RediTerm is outside #283's migration.
