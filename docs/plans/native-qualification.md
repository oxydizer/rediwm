# Native compositor qualification, 2026-12-20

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

## GPU scanout and HDR10

The opt-in native desktop at `07ee162d` used Intel Iris Xe render-node
allocations with a private simulated KMS controller. GLES and Vulkan
both passed the delayed-flip pixel checks. A client EGL swapchain supplied
fullscreen scanout buffers. Its presentation feedback reported zero-copy
and the fixture rejected framebuffer removal while a flip or the display
still referenced it. The simulated hardware cursor moved without primary
plane flips. These checks used an unrotated 320 × 240 output.

The HDR fixture provided a CTA EDID with an 800 nit peak and 400 nit
frame average. It checked atomic test and commit state, 10 bpc, BT.2020
RGB, type 1 metadata and SDR restoration. Both renderers produced the
expected signal for gamma, sRGB, linear and PQ sources with SDR white at
240 nits. Early and late preferred-description queries agreed. A separate
capture client received tone-mapped SDR pixels while scanout stayed PQ.
A refused initial test and a rejected subsequent flip both recovered to
SDR. No display connector, mode, hardware cursor plane or physical panel
was driven. Mixed HDR and SDR output still needs hardware qualification.

Vulkan imported EGL client buffers on the Intel and NVIDIA render nodes,
including delayed timeline acquires and final releases. On NVIDIA, a
nested app test exposed stale pixels when the parent received a buffer
before the completion fence signaled. The nested adapter now stages the
transaction and commits it on the event loop's fence notification.

## Nested GPU comparison after fence changes

ReleaseSafe binaries on an NVIDIA GeForce RTX 3070 Ti Laptop GPU used
the same 640 × 400 static client, private headless parent and 120 motions
per second. The benchmark reported each child's CPU as a percentage of
one core with `--warmup 8 --seconds 8 --idle 2 --require-direct`. The
first eight seconds and the following eight seconds are separate samples
from one run per renderer and resolution.

| Output | Renderer | Initial CPU | Following CPU | Parent commits in second sample |
| --- | --- | ---: | ---: | ---: |
| 1080p | wlroots GLES | 11.87% | 12.13% | 483 |
| 1080p | Native GLES | 4.37% | 4.08% | 494 |
| 1080p | Native Vulkan | 17.25% | 5.57% | 494 |
| 4K | wlroots GLES | 10.12% | 9.90% | 484 |
| 4K | Native GLES | 4.37% | 4.33% | 493 |
| 4K | Native Vulkan | 18.25% | 7.67% | 494 |

Both native renderers passed the no-readback check. Vulkan's initial
cost varied. In a separate four-second 4K run it reached 51.96% CPU.
A six-second profile recorded a burst of about one second in NVIDIA's
GPU compiler and SPIR-V libraries on a worker thread. The benchmark uses
a fresh home directory on every run. These results do not predict a
particular user's shader cache behavior.

In a separate four-second paced drag at 4K, wlroots, native GLES and
native Vulkan recorded 242, 247 and 247 commits respectively, with no
discarded feedback and p95 latency of 31.95, 30.58 and 30.19 ms.
The headless parent measures nested feedback only. Use the physical
qualification procedure for end-to-end latency.

## Earlier nested window dragging

At `93d18f3d`, the ReleaseSafe native GLES desktop and the wlroots GLES
desktop ran under the same private 60 Hz headless parent on an NVIDIA
GeForce RTX 3070 Ti Laptop GPU. Each row is one paired run of
`tests/native_scene/drag_perf.py` with `--seconds 3 --idle 1 --require-direct`.
The static window measured 640 × 400. CPU is the child process's share
of one core over three seconds plus 80 ms for the last motion. Parent
commits include cursor updates. They measure output activity, not unique
frames seen by a user.

| Output | Motions/s | wlroots CPU | Native CPU | Parent commits with wlroots | Parent commits with native |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1920x1080 | 60 | 12.34% | 7.79% | 183 | 185 |
| 1920x1080 | 120 | 11.69% | 8.76% | 183 | 186 |
| 1920x1080 | 240 | 14.28% | 9.74% | 182 | 187 |
| 1920x1080 | 1000 | 16.88% | 12.66% | 184 | 188 |
| 3840x2160 | 60 | 9.09% | 7.79% | 183 | 185 |
| 3840x2160 | 120 | 10.71% | 9.41% | 182 | 186 |
| 3840x2160 | 240 | 11.36% | 10.39% | 183 | 187 |
| 3840x2160 | 1000 | 16.56% | 12.66% | 183 | 188 |

The readback probe saw the initial GLES readback and no readbacks during
any measured drag. Neither child accumulated a measurable CPU tick in
the one-second idle windows. The short runs do not establish long-term
power use or performance on other drivers.

A separate 1280 × 720 run at 120 motions/s with `--presentation` measured
16.23% CPU for wlroots and 8.12% for native GLES during the static drag.
During the second drag the client committed on frame callbacks. It made
181 commits with zero discarded on wlroots and 184 with one discarded on
native GLES. The p95 commit-to-presentation times were 31.05 ms and
29.77 ms respectively. These are nested feedback times. Physical KMS
scanout and input-to-display latency still need hardware measurements.

## Incremental readback

On the 320 × 240 headless smoke workload, two runs per renderer before
the change each transferred 2,688,000 pixels over 35 readbacks. With
incremental composition and opaque coverage, the same workload transferred
76,969 pixels over 33 readbacks on both GLES (NVIDIA) and Vulkan (Intel).
The first frame accounts for 76,800 pixels. Changing and restoring one
visible pixel accounted for two one-pixel transfers. These figures describe
requested readback sizes for small test surfaces. Frame latency, GPU
memory traffic and desktop power require separate measurements.

The `readback` test also forced a GLES read error and a Vulkan submission
failure on the first one-pixel update. Both paths switched to Pixman and
passed the remaining full-image comparisons.

## Client pacing

The production protocol fixture passed ordered timestamps, empty barriers,
synchronized and desynchronized subsurfaces, timer destruction and invalid
request cases. An Intel Vulkan client running on the nested GLES desktop
submitted about 60 frames per second when visible, 20 while minimized and
61 after restoration. This measures Wayland submissions on a virtual
output. With an opaque cover, six queued updates received discarded
feedback and followed the hidden pacing deadline. Presentation resumed
after uncovering the window. Check actual refresh and latency separately
on physical displays.

## Shared desktop and window checks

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
panel margins and reconnection. All eight output transforms matched the
production device-box reference for a known client rectangle and two
cursor points. Removing the pointer restored the underlying pixels.
No physical modesetting device was used.

## X11 window behavior

The private X server fixture switched a single XID between managed and
override-redirect mappings. It checked pointer events in the client,
keyboard delivery to the owner and exclusion of popups from both the
taskbar and foreign toplevel list. A GTK menu opened and closed twice
from the keyboard. A GTK dialog kept focus while modal, released it
while modeless, and regained focus when made modal again. Both close
orders passed, including an independently usable surviving dialog.
The menu test waits for an X property update after dismissal because
GTK can signal hide before the X ungrab and unmap complete. Nine
consecutive runs passed across the two ReleaseSafe renderers and the
extracted package.

The production comparison intermittently missed modal focus on both the
saved baseline and the current build. In a failing run `xprop` showed
the expected `WM_TRANSIENT_FOR` owner, but only `_NET_WM_STATE_FOCUSED`
in the dialog's state. Waiting for the modal flag did not recover that run.
The cause of the missing flag is unresolved. The production focus assertion
remains in place.

## Nested Xwayland scaling

On a private 1.5× headless output, fresh native Pixman and GLES builds
passed automatic and explicit 1.5× X11 scaling. The X server reported a
640 × 480 root at 192 DPI in automatic mode and 480 × 360 at 144 DPI
with explicit scaling, while the Wayland output stayed 320 × 240 logical.
Window edges, pointer coordinates, popups and the explicit-scale pixel
pattern passed. The same builds passed unscaled rootless and private
Xwayland launch checks; the GLES run used NVIDIA EGL without software
fallback. A fresh wlroots build passed three existing Xwayland scaling
checks for root geometry, per-output policy and managed windows. The
native regression cases run via `make -C tests/native_scene xwayland`.
These are nested tests, not physical display or suspend qualification.

## Arch package and FreeBSD compile checks

The ReleaseSafe Arch preview at `de4714db` passed the private-prefix
checks above. Both entry points displayed the packaged Calculator and
Editor without wlroots. The packaged supervisor also ran all 11 graphical
desktop entries. The PDF case opened a fixture with its sandbox enabled.
The launch check verifies painting and disconnect. It does not verify
every application feature or the background audio service. With the isolated production parent, the extracted
supervisor survived a locked crash and restored coverage on a new socket.
The extracted desktop also passed accelerated GLX, Vulkan client pacing
and render-node selection on this machine. The package was never installed.
Keep its local Zig cache private to makepkg. Mixing the package builder's
GCC LTO objects with Zig's LLD caused an earlier fresh link to fail.

FreeBSD 15 cross-checks reached the stub link for the native desktop,
applications and supervisor. They do not verify actual library linkage,
device access, PAM, packaging or a running FreeBSD session.

See the [migration plan](native-headless.md#physical-checks-still-required) for the physical checks still required.

### Replay qualification after the desktop integration

The replay fixtures hash both driver calls and shader payloads. The upstream
video color-range change (85395aaf) merged by the renderer integration changes
the shared shaped shader bytes and external sampler locations. It does not
change the native Zig renderer implementation. Therefore the C-port replay
hashes from 49a3a2cd must not be treated as unchanged when those shader inputs
are different.

The overnight integration used three independent comparisons:

| Renderer | Original shader inputs, qualified Zig baseline 1e9e7cf2 | Integrated shader inputs, original C 49a3a2cd | Integrated shader inputs, unchanged Zig 1e9e7cf2 and integration head |
| --- | ---: | ---: | ---: |
| GLES | 794632515863214163 | 11152961320864732428 | 11152961320864732428 |
| Vulkan | 2494194432409680261 | 5902868542531136952 | 5902868542531136952 |

For the A/B run, retain the original renderer implementations and fixtures.
In separate reference worktrees, replace only `src/scene_program_build.h`,
`src/scene_pass_uniform.h`, `src/shaders/gles.frag.glsl`,
`src/shaders/shaped.frag.glsl`, the shaped SPIR-V fragments, and their
manifest with the integrated copies. Regenerate the headers with
`tools/scene_shaders.py embed`. First run the unchanged Zig baseline with the
original inputs; it must match the original C record. Then run that same
renderer with the integrated inputs. Compile `gles.c`, `vulkan.c`, and
`vulkan_dma.c` from 49a3a2cd using the integrated shader headers; link the
same fake drivers against those C objects (the 1e9e7cf2 bindings have the same
server and surface ABI). Both independent C and Zig replays must match the
new hash. Do not simply adopt a newly observed hash from the implementation
being tested.

The Vulkan replay no longer records `draw_intersects`, so its expected value is
now 17878586292213602740. The renderer began to ask before it skips an imported
image, which added 8,338 queries and changed nothing else: without them, all
6,547,870 events of ac0051c6 and 424c3123 are equal. The new value comes from
ac0051c6, whose full trace is still the 5902868542531136952 above.

The original recorded hashes are retained in the fixture comments. The
server-only replay has a narrow fake window collaborator; automatic placement
is unreachable there because the replay never enables it. Real placement
remains exercised by the protocol and workspace fixtures. These tests do
not open a physical GPU or establish real-display performance.
