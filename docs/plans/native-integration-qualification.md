# Native desktop integration qualification

The opt-in native compositor and its owned rendering backends use the
production desktop App, widget toolkit, and shared service presentation.
The integration stack preserves the normal wlroots session. It is not a
change to the default backend and is not an instruction to replace the
installed package or display-manager entry.

Qualify an exact clean commit from the integration branch. A build or test
of a different revision is not evidence for the pinned commit.

## 1. Automated qualification

From the integration checkout, substitute the exact 40-character commit
provided for qualification:

```sh
python3 tests/native_scene/qualification_batch.py --head COMMIT
```

The runner builds the GLES, managed KMS, Xwayland, native PAM-support,
native application and supervisor variants in `zig-out/native-hardware`.
It does not install anything into the running system. It runs the shell,
service, input, workspace, screenshot, recording, supervisor, translation
and independent protocol/device/renderer/X11 replay lanes. The real
recorder fixture uses a private connection and the built recorder; the
direct ELF dependency check is not a claim about transitive dependencies.

Each lane reports its own exit status. The full output and a
`summary.tsv` are in the printed directory under
`~/rediwm-native-qualification-logs/`. The batch continues independent
lanes after a failure. A PASS means that lane exited zero; individual
tests can still report skips in their log. Share the summary and the
relevant failed log, rather than pasting a large build transcript.

Use `--jobs 2` on a memory-constrained laptop. Use `--list` to see the lane
names; `--only LANE` can be repeated for targeted retests. The optional
`--live` also builds a checkout-local ordinary compositor and runs the
existing isolated nested fixtures, including Xwayland, fake-PAM lock
recovery, and capture. That is a separate qualification lane from the
mock replays and it requires the normal nested-test dependencies. No
actual DRM hardware is opened by the default batch.

### Desktop icon Properties

The native host reuses the shared Desktop Properties dialog and Files
metadata/permission executor for an ordinary selected file or folder icon.
The first request starts a bounded worker and registers its eventfd with the
native event loop. Directory totals use the existing size pool; only an open
dialog with unfinished totals asks the shell for a 100 ms deadline.
Closing the dialog invalidates its generation; a stale reply cannot schedule
a new paint. Shutdown removes event sources before retiring the helpers and
joins them only after the display event loop has stopped.

The deterministic `desktop-properties` lane opens the real App dialog using
a disposable file and folder, changes a fixture permission, observes the
Wayland completion event, checks directory totals, rejects late replies and
retires a held worker. No private file or DRM device is accessed. Run it in
Debug and ReleaseSafe with the pinned qualification batch:

```sh
python3 tests/native_scene/qualification_batch.py --head COMMIT --only desktop-properties
python3 tests/native_scene/qualification_batch.py --head COMMIT --optimize ReleaseSafe --only desktop-properties
```

A visual follow-up may use Properties on a disposable Desktop icon in the
private smoke session. Ordinary file, folder, and mixed-selection behavior
comes from the shared App; Trash and mounted-volume Properties keep their
existing separate paths. This increment does not change Settings ownership,
the native compositor's opt-in status, or the wlroots host.

## 2. First physical test: direct desktop

Record the VT number of your regular graphical login before leaving it:

```sh
loginctl show-session "$XDG_SESSION_ID" -p VTNr
```

Switch to a different local text VT. Log in as your regular user. Do not
use sudo or stop the running display manager. Select the card that
drives your display. For example, use `/dev/dri/card1` if that is still
the connected card, or its stable `/dev/dri/by-path/...-card` name.

Run the time-limited smoke test from the same pinned checkout:

```sh
python3 tests/native_scene/hardware_smoke.py --head COMMIT --card /dev/dri/card1 --duration 120
```

It requires the successful build stamp from step 1 and refuses a
graphical-terminal, remote, root, invalid-card or mismatched-revision
launch. It creates new private Home/runtime/config/data/state/cache
directories. Activation publication is explicitly disabled, even if the
supervisor were to recognize a login. The smoke environment is not a
filesystem sandbox: use the private folders for file and capture tests.
It exits automatically after the selected duration. If the output stays
black, wait for the timeout, then return to your original VT. Do not
reboot or kill the regular session. The helper prints the actual process
exit, readiness status, and location of the retained logs. Readiness is
not a substitute for visual verification.

For a longer interactive test, use `--duration 300` after the first
short test succeeds.

### Visual checklist for the direct desktop

1. Confirm the intended display lights up. Look for the expected GLES
   renderer and no unexpected Pixman fallback in the log.
2. Move the pointer, open Start and launch Files, Clock, Editor or
   Terminal. Check keyboard focus, native window movement, resize,
   minimize/restore and taskbar selection.
3. Switch numbered workspaces. Move a window between them. Select
   Classic and Tiling, try half/quarter snap and float a window. Do
   not assume Canvas/Scrolling behavior is implemented.
4. Open Settings → Input. Change a supported default such as pointer
   speed, then restore it. Confirm the new value settles after the
   checked save and the pointer remains responsive. Existing per-device
   overrides take precedence. The private configuration can be discarded.
5. Try the native emoji picker, Start search, and notification deck.
   Use a native screenshot notification for a local event. Check
   fullscreen/region/window screenshots, the remembered clipboard-only
   versus disk option, folder reveal, dismissal and tooltips. If testing
   recording, use a short disposable clip and inspect its published
   file in the private Home directory.

The isolated test does not establish access to the real login's D-Bus
session, NetworkManager authorization, power actions, keyring, or
external portal services. Do not trigger poweroff, suspend, or real
locking in this first test.

## 3. Second physical test: supervisor and Xwayland

After the direct smoke test succeeds, repeat from the spare text VT:

```sh
python3 tests/native_scene/hardware_smoke.py --head COMMIT --card /dev/dri/card1 --supervised --xwayland --duration 180
```

This adds the native login supervisor's private child/readiness channel
and private rootless Xwayland. It still does not publish global
activation; the real graphical login path is a later qualification.
If an X11 test application is installed, verify mapping and focus,
fullscreen/maximize/restore and manual snap together with native
Wayland windows in Classic and Tiling. Accelerated Xwayland
(`--xwayland-gl`) is a separate follow-up on appropriate hardware.

## 4. Measure physical frame pacing

Use the same qualified pin for each workload. Build ReleaseSafe to a
private prefix with the qualification runner, including the new
`kms-timing` test lane. From a spare local VT:

```sh
python3 tests/native_scene/hardware_smoke.py --head COMMIT --card /dev/dri/card1 --profile-kms --duration 60
```

No additional timers or per-frame logging are enabled. On clean exit
the compositor prints one counter row and one latency row per active
controller (again if it was reconfigured). The runner fails if no
summary is observed. Keep the complete log. Use separate runs of the
same duration, refresh mode, renderer and build for:

- Idle after startup; do not move the mouse.
- Repeated Start-to-Settings navigation and pointer motion.
- Fixed-size direct-rendered X11 workload with `--supervised --xwayland-gl`
  (same GLX swap interval, size and workload in each run).
- The same GLX workload with a recording started and stopped during
  the run; verify its published MP4.

Interpret the rows:

- `publishes`, `requests`, `attempts`, `kept`, and `coalesced` describe KMS
  work, not all process wakeups. A kept frame may still update a hardware
  cursor. `queued`, `completed`, and `abandoned` distinguish accepted,
  presented and interrupted flips. Initial synchronous modesets are separate.
- `sequence_gaps` includes ordinary idle gaps. Never fail an idle test on
  that number. `early_attempt_gaps` and `early_queue_gaps` estimate missed
  nominal refreshes when the attempt or accepted DRM request began at
  least 1 ms before the next expected vblank. `long_queue_waits` counts
  accepted requests whose kernel timestamp arrived more than one nominal
  period plus 1 ms after the pre-ioctl time. These are diagnostic estimates,
  not strict physical missed-vblank assertions under VRR or mode changes.
- `submit` is wall time for all controller submit attempts; `primary` is
  the subset that queued a primary-plane flip. Neither is GPU execution
  time nor includes shell painting before submit. `queue` measures
  pre-ioctl to kernel vblank; `dispatch` measures kernel vblank to the
  event callback. The p95 is the upper bound of a one-millisecond
  histogram bin (or the observed maximum for the overflow bin).
- Inspect `invalid_clock` and the separate missing/before/after timestamp
  counters before interpreting measurements. The two intervals are validated
  independently and the largest clock discrepancies are reported in microseconds.
  Inspect any one-time `native KMS GPU` diagnostic for silent software fallback,
  and account for abandoned flips on seat loss or shutdown. Do not interpret a missing
  summary as a passing result.
- The separate `clint-kms-deadlines` row reports coverage. Compare
  `deadline_pairs` with `sequence_pairs`; sequences without trustworthy
  timestamps remain visible in `unclassified_pairs` and `unclassified_gaps`.
  Compare `early_attempt_gaps` and `early_queue_gaps` with their respective
  early-pair denominators. A zero gap count without eligible pairs is not
  evidence of a deadline pass. With fixed-refresh nominal estimates only,
  a callback up to 1 ms before the kernel's reported vblank can contribute
  to `near_future_pairs`; the cutoff still retains a full 1 ms guard.
  Larger discrepancies or reordered timestamps exclude that pair. The
  early callback is never treated as a positive or zero dispatch delay:
  `dispatch_ahead_samples`, mean and maximum report its magnitude, while
  the regular dispatch metric contains nonnegative samples only.
  The actual physical scanout instant is not established by this guard.

Physical Renoir qualification exposed GBM's implicit/unknown modifier
(`DRM_FORMAT_MOD_INVALID`) on a SCANOUT | RENDERING allocation. Clint
now releases that allocation and requests an explicit LINEAR buffer.
It still validates the returned modifier, framebuffer and renderer
import. The software path remains the fallback if any step fails.
The KMS replay covers both target slots, an explicit driver-preferred
layout, a refused or incorrect modifier, and partial-allocation cleanup.
A physical rerun must report GPU-ready and nonzero GPU primary flips;
GPU-ready alone is not proof of successful scanout.

For a steady **fixed-refresh SDR** session, add `--profile-kms-target` to the
private hardware runner. This enables an additional read-only
`drmCrtcGetSequence` query immediately before each ordinary legacy page
flip. No request flags, rendering decisions or scheduling policy change.
The predicted target is the queried sequence plus one, modulo the
32-bit event sequence. A prediction is eligible only if the query has a
usable timestamp and the successful page-flip ioctl **returns** at least
1 ms before the nominal next vblank. Missing, stale or near-deadline
queries and HDR atomic flips remain unclassified. The extra ioctl only
runs when explicitly requested; the query wall time is also reported.

The `clint-kms-target` row records eligible/unclassified accepted flips,
matched/earlier/later events and interrupted targets, plus the maximum
late sequence distance. A total with no eligible/delivered targets is
not a pass. This is a kernel-sequence comparison under a fixed-refresh
assumption, not a claim about the optical scanout instant or VRR. First
obtain repeatable steady GLX runs with and without the probe; assess
coverage and overhead before enforcing a strict gate.

The target mode also retains the first 16 outliers (nonmatching queried
targets or long queue waits) per controller, without logging while a frame
is in flight. `clint-kms-outliers` counts all outliers, retained/omitted
records and capture/offscreen subsets of completed eligible targets.
Each `clint-kms-outlier` records the captured submission's context,
including the latest scene publication (offscreen render wall time and age,
not GPU execution time), prequeue work, GPU frame call wall time, ioctl
wall time, synchronous capture staging, full submit, nominal margin,
queue time and signed callback discrepancy. The capture flags identify
a requested or staged image-copy frame, not the lifetime of a recording.
A publication can be coalesced; its age and cost describe only the latest
publication consumed by a submission. Missing stage times print zero
with the relevant availability/target flags. This trace diagnoses
correlations, not causation; the actual rendering path and scheduler
are unchanged.

### Capture staging isolation

Full-output recording previously allocated and cleared a compositor-private
Pixman image on every submission, then copied the output into it. Keep at
most one completed output staging allocation per session and overwrite it
with the next in-bounds output's full SRC composite. Release the allocation
on stop, resize, or a failed frame. Window composition continues to use a
fresh transparent image. Never write to client SHM before presentation;
source lifetime checks, capture epoch and the lock guard remain unchanged.
The copy still runs synchronously after the page flip ioctl. This reduces
CPU allocation and memory traffic, not necessarily GPU execution time.

For controlled physical comparison, run the same pinned ReleaseSafe binary
and workload twice with `hardware_smoke.py --profile-kms-target`: first
with `--fresh-capture-staging`, then without it. The private hardware log
records the selected path. `clint-kms-outliers` now includes wall-time
sample count, mean, p95 upper bound and maximum for all staged captures,
not just outliers. Compare these and the capture late/target ratio. Keep
recording correctness and presentation isolation as hard gates.

### Physical scanout write-fence probe

`hardware_smoke.py --profile-kms-fence` implies target-sequence profiling.
After an accepted owned, single-plane SDR GPU flip, export a READ sync-file
snapshot of that BO's reservation. This samples writers, not the display's
read fence. Never wait or change the DRM request. Read the sync-file status
and bounded (at most 16) component fence timestamps at the flip callback.
Close the diagnostic descriptors on completion, stop, or release. The
normal path and target-only profiling do not acquire these descriptors.

`clint-kms-fence` counts exports, failures, untimed, stale and valid
observations. An empty or old reservation fence is not proof of current
render completion. For a valid timestamp, compare it with the predicted
nominal vblank using a 1 ms guard on either side. Report how many early,
near-boundary and after-deadline fences had a late delivered target. This
is the latest observed writer completion, not GPU execution time or proof
of an optical presentation deadline. Report export/query wall overhead;
compare matched workloads with target-only probing to assess perturbation.
For a retained outlier, a separate row identifies the fence status and
raw timestamps. HDR, direct scanout and software targets are unprobed.

### Repeatable physical workload

`hardware_smoke.py --benchmark --supervised --xwayland-gl --duration 90`
uses a connected, inherited SOCK_SEQPACKET instead of a public automation
socket. The native shell accepts the channel only on an isolated supervised
managed-seat GLX launch with global activation disabled and validates the
harness peer and descriptor. It returns only the private X11 endpoint and
accepts only the sole floating GLX window geometry/move and managed recording
start/stop/status commands. It never enables
generic keyboard or pointer injection. Lock, exit and disconnect retire the
channel and stop only its own recording.

The driver launches one 320x240 glxgears window on that private Xwayland,
uses compositor-level IPC to move it around a fixed integer-coordinate rectangular path
at 60 requests per second, and checks the final compositor geometry of each phase.
The phases are 8 seconds without recording, 32 seconds with fullscreen
managed recording and 8 seconds after stopping. The driver waits for the
recording state and final publication receipt, logs each phase's request
count, elapsed time and worst command lateness, and fails on missing state
or schedule drift above 250 ms. `workload.log` and `glxgears.log` remain in
the private run directory. Do not interact with the desktop during the run.
The existing hardware smoke retains its fixed session timeout; current KMS
summaries still cover the entire session including startup/idle, not only
these phases. Compare several runs and normalize by eligible target count.

### Compare with the default wlroots build

Build the two private prefixes at the same exact commit in ReleaseSafe.
`qualification_batch.py --only wlroots-build --prefix ...` builds normal
RediWM with `-Dframe-trace=true -Dtransfers=false`; it writes a separate
wlroots qualification marker. Normal tests do not implicitly select this
lane. `hardware_smoke.py --wlroots --benchmark --supervised --xwayland-gl
--duration 90` uses that prefix and the existing normal compositor IPC,
not the native benchmark socket. The harness fixes one connected output
at scale 1, SDR, adaptive sync off, classic floating mode and accelerated
GLES2/Xwayland, for both backends. It refuses multi-output for this first
comparison. The normal backend receives the explicit DRM device path.

Mapped X11 clients cannot reposition themselves in the normal compositor.
Both variants therefore use a compositor-level positioning request, with
fixed coordinates and geometry validation; do not compare ignored X11
configure requests or silently accept a failed move. The existing managed
normal recording picker and Stop control are driven via IPC. Both must
publish their real recording. At workload boundaries record whole-process
CPU seconds, PSS, threads and descriptor count, where accessible; normalize
CPU against elapsed wall time. The normal compositor also reports its
existing frame-work metrics and actual `P` presentation trace events in
each active phase. Its sequence gaps are not the native predicted-target
miss metric; reporting per-frame trace can perturb scheduling. Record
which instrumentation was enabled and avoid claims of equivalent GPU
execution measures. Compare the same workload and repeat both sides.

## 5. Before enabling this backend for a regular login

The integration branch is an experimental, testable candidate, not a
claim of full desktop parity. Remaining or separately qualified areas:

- Canvas/scrolling/panning and the complete production Settings and
  compositor automation/IPC surface.
- Advanced X11 interactive move/resize, resize increments, aspect hints,
  application-specific behavior and real GLX/game coverage.
- Actual graphical login-manager verification, activation publication,
  application autostart, secret service/portal integration and real
  lock/PAM recovery.
- Physical multi-output/hotplug, suspend/resume, HDR, monitor changes,
  GPU performance and long-running stability.
- Real session-bus services, locale/font/IME and accessibility behavior
  across devices and applications.

Use the actual hardware and real login tests for these qualification
steps. No default change should be made solely because a headless,
mocked-driver, nested or private-VT test passes.

### Opt-in GPU-resident recording

The first DMA-BUF capture lane is restricted to the managed recorder's private
Wayland connection, a single upright SDR KMS head and the GLES renderer.
The recorder negotiates a linear XRGB8888 destination and VAAPI imports it.
SHM remains available for screenshots, window capture, public clients and
unsupported devices. The experimental path is off by default.

The capture ticket borrows the owned scanout slot until that exact flip
completes. It retains a small snapshot of the hardware cursor, if any. Only
after presentation and the current capture epoch/lock checks does the GPU
copy the full scanout into the recorder's destination. It publishes a writer
fence before ready (or drains GL when fence export fails). The recorder
owns its pool; no scanout descriptors are given to it. The scanout slot is
reused only under same-context GL ordering. The normal CPU atlas is not
required for a DMA-BUF-only request.

Compare two runs from the same qualified native prefix, using the fixed
90-second `hardware_smoke.py --benchmark --supervised --xwayland-gl
--profile-kms-fence` workload. Add `--gpu-capture` for the second run. It
fails qualification unless the compositor reports GPU deliveries, the
recorder reports DMA-BUF encoding, the recording receipt succeeds and no
SHM fallback is reported. Check the saved recording visually, including
cursor, colors, orientation and moving GLX content. Compare compositor CPU
seconds, timing and actual deadline misses; the capture staging time in
KMS telemetry no longer includes the GPU copy at presentation. The GPU
path is not qualified merely because a recording was saved.

### Physical settled-idle gate

Run `hardware_smoke.py --supervised --xwayland-gl --idle-benchmark
--duration 140` with the pinned native ReleaseSafe prefix and card.
No GLX client or recording is started. A private IPC capability reads
cumulative KMS and shell counters, opens the Calendar with the existing
shell action, and dismisses it. There is no polling or tracing inside
the three 12-second measured windows: desktop, Calendar open, Calendar
closed. Startup settles first; the windows avoid wall-clock minute
boundaries without hiding the clock. Each Calendar transition must
complete a real primary flip, so a dead compositor cannot pass.

For each quiet window require zero repaint calls, render passes, damage
renders, changed shell steps, shell timer wakes, short timer arms, KMS
publications, requests, submit attempts, kept/queued/completed flips,
modesets and failures; no pending work at either sample boundary.
Reject a changed process, layout, menu or wall clock. Report external
worker/idle dispatches separately, together with aggregate compositor CPU
seconds and main-task voluntary/involuntary context switch deltas.
Scheduler counters are a proxy for wakeups, not a hardware-power measure;
legitimate service notifications may still wake the process. The gate
does not suppress service events or count the idle span's DRM sequence
gaps as missed frames. If a real service visual update interrupts a
window, diagnose it rather than declaring zero idle work.

### Physical IPC movement latency baseline

Use the same pinned, single-head SDR ReleaseSafe EGL/GLES desktop and
fixed 8 + 32 + 8-second GLX movement workload with
`--benchmark --gpu-capture --profile-move-latency --profile-kms-fence
--supervised --xwayland-gl --duration 90`. Do not touch the pointer or
keyboard. Repeat on the same display and power state. The optional private
movement command records the harness monotonic timestamp immediately before
the IPC send and the compositor monotonic timestamp just before the window
geometry mutation. The initial placement is excluded. The latest changed
geometry is tagged at scene publication; only a successful damaged
GPU-composed primary flip can consume that tag. An already queued flip
retains its own tag even if a newer move arrives. Report separately:
no-op requests, changes superseded before submission, retired outstanding
requests, invalid clocks or submissions, and actual matched presentations.
No sample is imputed for an unpresented move.

For each of two buckets (recorder capture session active or inactive at
mutation), report the mean and bounded p50/p95/p99/max IPC request-to-kernel
page-flip timestamp, mutation-to-flip latency, and mutation-to-publication
time. Histogram bins are 250 microseconds; overflow returns an upper bound
from the maximum. The qualification script requires complete accounting
of all 2880 scripted requests in the two buckets, no unaccounted or
invalid/abandoned updates, and samples in both. Coalescing is reported,
not assumed to be zero. A PASS qualifies measurement integrity, not a
latency target. The reported latency remains a software-to-scanout proxy;
it excludes device sampling, client input processing, GPU work for an
application's response, scanout position and pixel response. No claim
about gaming click-to-photon latency or superiority over wlroots follows
from this test alone. A matched real input-to-presentation experiment
and a fair wlroots baseline are subsequent work.

### Phase sweep and scheduling policy

IPC at exactly 60 requests/s on a 60.001 Hz monitor aliases the arrival
phase. The first test measured a 33.27 ms recording-active mean, with all
2,906 classified flips on target. That is evidence of queue age, not a
general latency distribution across the refresh interval. Repeat using
`--phase-sweep` (59 requests/s, same path, durations, GPU recording and
output). Account for 2,832 requests. Each recording bucket must have at
least ten changed requests in each of eight equal nominal-refresh phase
bins. Bin 8 is unknown; refuse excessive unknowns. Estimate phase using
the last actual KMS flip timestamp over at most four periods. Count arrivals
with an in-flight flip, matched presentations, and mean IPC-to-queue and
queue-to-presentation time in each bin. The queue boundary is immediately
before the successful DRM ioctl, not GPU completion.

Useful precedents: Sway's documented output and per-window render-time
budget (<https://github.com/swaywm/sway/blob/master/sway/sway-output.5.scd>),
Niri's presentation-time animation clock and idle rendering discipline
(<https://github.com/niri-wm/niri/wiki/Development%3A-Animation-Timing>),
and Gamescope's direct scanout and asynchronous GPU composition
(<https://github.com/ValveSoftware/gamescope>). These are engineering
precedents, not comparative benchmark claims. Clint should first test a
bounded late-submission policy on a fixed-refresh single SDR head:
one scheduled deadline for dirty work; no timer when idle; immediate
fallback for uncertain timing, startup/modesets, lock transitions,
or an unsuitable output. Do not use a third queued frame to hide timing
misses. Measure both modes with the same build and phase-sweep workload,
watch actual target eligibility, GPU fence lead time, idle gate,
coalescence, latency tail and visible correctness. Use an adaptive
safety margin only after the fixed bounded policy is qualified. Direct
scanout, real input/client response and VRR need independent tests.

### Half-refresh scheduling A/B (private experiment only)

The qualified phase sweep produced ~25 ms mean IPC-to-primary-flip
latency in both recording buckets; ~8.5 ms elapsed before the queue ioctl
and ~16.6 ms after it. 2,813 of 2,831 changed requests arrived behind an
in-flight flip. Test whether delaying the next GPU submission improves
freshness without adding a queued buffer. Use the same ReleaseSafe prefix
and phase-sweep command first with immediate submission, then with
`--late-schedule`. This experimental flag requires private measured
movements: a movement must have occurred within the last 100 ms.
It does not change the normal session's scheduling.

The backend keeps one dirty bit, preserves pending/front buffer ownership,
and arms at most one one-shot timer per dirty interval. Its deadline is
half a nominal refresh after the last successful KMS presentation; round
the timer delay down to whole milliseconds to protect the render margin.
If the deadline passed, the timestamp is stale/unknown, the session is
locked, the output is not a single upright SDR GPU-composed head, CPU
capture is required, or the timer fails, submit without the artificial
hold. Never extend a held deadline after new damage. If a scene render
is already scheduled, that publication owns the next submit; the timer
does not submit an older layout. Cancel/remove the timer on output teardown.
There is no periodic polling, forced repaint, extra GPU buffer, tearing
or new clock source. Direct scanout and other output modes are not qualified
by this test.

In each phase-sweep run compare the same move, phase and fence summaries.
Require balanced request/timer accounting, adequate phase coverage,
continued recording receipt and actual GPU capture. Report coalescing
rather than hiding it. A valid measurement is not an automatic performance
win: require improved distribution with no material deadline, correctness
or CPU regression before reducing the safety margin. Run the standalone
idle gate again with `--late-schedule --idle-benchmark`; it must have
zero scheduling arms/fires/errors as well as the original quiet-window
requirements. Further qualification is needed before a production
scheduler can be enabled or the margin adapted to the workload.

### GPU recorder cadence under late scheduling

The first half-refresh A/B cut recording-active movement latency from
25.108 to 16.943 ms (32.5%), with all 2,900 classified flips on time and
all capture tickets delivered. Captured frames nevertheless decreased
from 958 to 900 in 32 seconds. The recorder originally resets its next
33 ms request target to the dispatch time. Delayed dispatch shifts its
entire future grid. Quantization by the display refresh can amplify
this drift. Do not infer that the GPU copy lost frames: capture targets
and deliveries matched in both runs.

Keep default relative cadence unchanged. For a private GPU benchmark
add request/ready/pool pressure, request lateness, skipped slot and actual
presentation gap counters. Run identical half-refresh workloads with
and without `--capture-grid`. The opt-in grid advances from the previous
nominal 33 ms deadline, retires elapsed slots and permits only one actual
capture request in flight. It does not manufacture duplicate frames or
perform catch-up loops; encoding retains actual presentation timestamps.
The grid can shorten some adjacent request intervals after delays, so
report short (<25 ms) and long (>40 ms) presentation gaps, not just
average delivery count. Require balanced request/delivery accounting,
valid capture timestamps, saved recording receipt, and actual DMA-BUF
transport. Compare movement latency, KMS target/fence counts, CPU and
recording cadence in both modes. Delay changes and this recorder experiment
remain opt-in until their respective physical qualification.

### Fixed 5 ms reserve and fail-safe experiment

The half-refresh experiment passed physical idle and movement gates;
the opt-in recorder grid restored approximately 30 fps. Next compare
half-refresh to `--late-margin-ms 5` on the same binary using
`--capture-grid --late-schedule --phase-sweep --profile-kms-fence`.
At 60 Hz, the smaller reserve moves the deadline about 3.3 ms closer to
vblank. Keep the original one-shot timer, earlier integer rounding and
all eligibility restrictions. Never set a fixed reserve larger than or
equal to the period; submit immediately instead. The first genuine
probe sample after movement establishes the risk-counter baseline,
ignoring startup. Newly observed near/late fences, failed or stale
fence observations, failed or unclassified target queries, or an
incorrect target cause a sticky backoff to the previously qualified
half-refresh reserve. Report backoff as an unsuccessful fixed-reserve
qualification; do not average the two budgets and claim a 5 ms win.

Pila's [late rendering notes](https://github.com/igalmarino/pila/blob/main/docs/HOW-PILA-IS-MADE.md#late-rendering)
describe why device workloads such as a new window, animations or switching
to battery can invalidate a measured short reserve. They keep a half-period
floor and release work immediately when scene stability changes. Vela's
[late-latching design](https://github.com/vela-desktop/vela/blob/main/docs/renderer.md)
uses actual GPU completion and a learned per-output margin, increasing it
quickly on misses and decreasing it slowly after stability. The fixed
5 ms reserve is deliberately more aggressive than Pila's floor, not
a production change. A later adaptive policy must learn the frame
cost from actual fence completion, include timer wake lateness and
a safety allowance, retire the learned state on output or scene changes,
and retain conservative behavior for startup, transition, lock, fullscreen,
mixed-refresh or battery contention. Qualify those cases separately.

### Physical hardware cursor position qualification

Do not equate IPC window movement with actual pointer latency. First
compare the same native binary with `hardware_smoke.py --cursor-probe frame`
and `--cursor-probe immediate`. Both are supervised, single-output manual
tests. Move the pointer over an unchanged background, then drag a window
while GLX renders. Compare normal motion and active compositor grabs
separately. The input event timestamp is from libinput; the dispatch and
post-seat timestamps use CLOCK_MONOTONIC. The final timestamp is the
successful cursor ioctl return, not display scanout or photon timing.
Report events, exclusions, unchanged/coalesced/abandoned positions, accepted
moves, attempted immediate failures, and p95/p99 including the seat delay.

The immediate experiment moves an existing cursor buffer only. Require
an upright SDR GPU output, hardware cursor on both visible and pending
primary buffers, the same cursor revision and dimensions, no lock,
and no pending capture ticket or capture request. Keep the normal
repaint and seat logic. Do not allocate a cursor buffer, hide it, mutate
a primary buffer, warp the pointer, or bypass protocol constraints.
If the cursor move fails, use the regular frame path. Keep the original
capture snapshot and software fallback behavior. The primary path
still renders dragged geometry from the authoritative seat position.
Default behavior stays unchanged when the experiment is disabled.

This measures the remaining main-thread delay, not independent input
dispatch: the physical libinput callback still runs on the compositor
event loop. A later increment can isolate input/KMS ownership with
immutable position snapshots and proper lifetime barriers if physical
measurements show main-thread contention. Qualify the cursor plane
under primary flip load, real grabs, cursor changes, lock, output
handoff, capture, and eventually VRR before enabling any new default.

### Hardware overlay motion experiment

Craptop's AMD Renoir DRM inventory reports three idle overlay planes
(76, 85 and 94 in that boot), compatible with the active eDP CRTC.
They expose XRGB8888, ARGB8888 and plane alpha. The cursor plane is
256 × 256. Do not hard-code those object IDs.

Before promoting an application window, qualify a single immutable
320 × 240 XRGB8888 dumb buffer on an idle overlay above the active
primary. The supervised `hardware_smoke.py --overlay-probe` run uses
the seat-owned DRM descriptor at startup. It requires a single upright
SDR GPU output with no outstanding primary flip, hides the legacy
cursor before enabling the overlay, and checks that this is the only
other active plane on the CRTC. It tests the plane configuration with
ATOMIC_TEST_ONLY, without ALLOW_MODESET. It then enables the overlay
and performs 180 blocking position-only atomic updates. It reads
back the final coordinates and checks that the primary framebuffer
is unchanged. It detaches the overlay before restoring ordinary
cursor/desktop operation. Any failure aborts the isolated session.
Normal startup does not execute this path.

Report the duration of the position update (including constructing the
two-property request), vblank sequence deltas observed at ioctl return,
and the optional async **TEST_ONLY** result. A successful TEST_ONLY is
not a guarantee of asynchronous presentation. The synchronous run does
not measure input-to-photon latency or concurrent primary work. No
asynchronous actual commit is issued in this increment.

The next experiment requires real application-buffer ownership,
correct clipping, stacking, decorations, fallback on incompatible
scene state, and capture/lock/seat transition handling. On AMD, avoid
mixing legacy cursor ioctls with active multiplane overlay commits;
see [AMD MPO documentation](https://docs.kernel.org/gpu/amdgpu/display/mpo-overview.html).

### Paired hardware cursor and overlay target

The first physical overlay probe passed 180/180 consecutive vblank
updates on the Renoir laptop with unchanged primary framebuffer.
Blocking movement averaged 16.663 ms. Async position TEST_ONLY was
refused. Next use `--overlay-pointer-probe` in an isolated supervised
startup, without Xwayland or a benchmark workload. A high-contrast
bullseye replaces the checkerboard. The real cursor image is copied
once into an ARGB8888 buffer sized for the hardware cursor plane.
Test and enable both cursor and overlay in one atomic transaction.
Do not use a legacy cursor ioctl while either test plane is attached.

For eight seconds, poll the existing libinput context and process
normal seat notifications. Abort and unwind before acknowledging a seat disable. Use ordinary seat input processing; keep the primary
frame fixed until normal startup resumes. Each input batch uses its
latest authoritative pointer position. The bullseye center is the
pointer hotspot; request both plane coordinates together, with the
original cursor hotspot offset. No fake cursor glyph or pointer warp.
Keep the pointer in the central area and do not click; samples at
unqualified screen edges or with a changed cursor image are excluded.
Both framebuffers remain immutable. Only synchronous position commits
are tested; this is not the production event-driven scheduler.

Report real motion events, coalesced, excluded and unchanged samples,
accepted paired updates, event-to-blocking-ioctl-return latency, final
coordinate readback and unchanged primary. A zero readback alignment
error is not proof of optical or scanline synchronization. The visual
gate is whether the real cursor tip remains centered on the bullseye
throughout movement. Disable both planes together before resuming
legacy cursor updates; verify both detach and the primary is unchanged.
A failure aborts the private session. No default behavior changes.

### Real application window overlay preflight

The physical paired bullseye passed visual alignment (zero observed
drift) with 440 accepted moves and unchanged primary. A real application
window introduces more constraints. In particular `cull_covered()`
removes lower draws that are entirely hidden by an opaque window. Merely
removing a grabbed draw from an already culled list cannot reveal those
pixels correctly. Reconstruct the underlying scene before actual
promotion, and restore ordinary composition and cursor ownership in
the same atomic demotion transaction.

As a prerequisite, `--overlay-window-probe` runs within the normal
private supervised session and observes a real move grab (not resize).
Once per observed grab, require an upright single scale-1 SDR GPU
output, an unoccluded fully visible window and no capture or lock.
Use `compose_window()` to copy actual committed application content
and its subsurfaces into a private ARGB8888 dumb buffer. Count opaque,
translucent and transparent pixels. Select a free compatible overlay
above the current primary, allow the existing cursor plane to remain
unchanged, and issue only an atomic TEST_ONLY request at the actual
window geometry. Report snapshot and test time, verify the primary
FB is unchanged and the overlay remains idle, and release the private
buffer. Do not change either physical plane or transmit window pixels.
A rejected candidate leaves the normal desktop path active.
This is a costly one-time snapshot preflight, not a fast window drag
or a direct DMA-BUF import. It establishes the actual window content
and geometry accepted by the driver before changing scanout ownership.

### GPU-resident window overlay preflight

The CPU preflight passed six actual window sizes/positions, including
translucent titlebars and a 1813 × 1037 window. CPU materialization cost
43–213 ms, far too slow for promotion. Compare the same preflight
with `--overlay-window-probe --overlay-window-gpu`. Use an explicit
linear ARGB8888 GBM scanout/render allocation imported as a writable
GLES target. Render only the actual window group from the unculled
scene stack using the existing GLES mapping and blend path, offset
to its logical bounds and cleared to transparent black. Do not
copy an already composed primary (which would bake in the background)
and do not call glReadPixels or software materialization. The GPU
test does wait for GLES completion so that the reported ready time
is useful and the private test storage can safely retire. A live
promotion must publish/consume the writer fence instead of waiting.
The hardware state remains TEST_ONLY, with unchanged primary and
idle overlay checked after the test. Alpha is retained in the ARGB
target but deliberately not read back; actual visual validation is
still needed. Report allocation, render-ready and complete preparation
time separately from the atomic test. Direct import of eligible
application DMA-BUFs remains a subsequent zero-copy optimization.

### Live atomic window handoff (visual qualification)

`--overlay-live` is a separate private supervised experiment. The first
increment deliberately redraws the background and the lifted group in
alternate GPU slots for every submitted frame. The background pass uses
the original unculled stack, not the culled scene draws. It leaves scene
ownership, visibility and input geometry unchanged. It paints lower views
that an opaque lifted window previously hid. The lifted group retains
its premultiplied alpha and publishes a GPU writer fence (with the normal
blocking fallback when fence publication is unavailable).

Restrict promotion to a single upright SDR scale-one managed output,
a fully contained move grab with an unoccluded group, and a visible
compatible cursor. Refuse capture, lock, popups, transfer, and incompatible
geometry. A single nonblocking atomic commit replaces the primary and
installs the window and cursor planes. The normal page flip callback
retires all three together. No legacy cursor ioctl while the pair is
active. On release or eligibility loss, render the complete primary
with the cursor and detach both auxiliary planes in the same commit.
Return to the ordinary hardware cursor on the following frame.

Manually drag Files and Editor over patterned desktop and other windows,
including translucent titlebars. Release each grab before exiting.
Confirm no duplicate or missing pixels, no cursor drift, no jump on
release, and correct fallback at output edges. The harness requires a
completed promotion/movement/demotion cycle and reconciles accepted and
completed flip counts. No position-only reuse or performance claim yet:
that requires a stable-background/content gate and separate measurement.

### Position-only paired scanout reuse

Add `--overlay-reuse` to `--overlay-live` for the opt-in A/B run.
The reuse proof records at most 128 visible leaves from the unculled
stack in order. Compare the output, window identity and size, relative
window rectangles, absolute background rectangles, image generations,
source geometry and color state. A pixel-identical owned replacement
may use the immediate predecessor's generation; unknown generations,
changed content, new layers and overflow require a full redraw.
Do not retain pointers to client surfaces in the evidence.

Only after a completed promotion may the same three framebuffers
remain active. Submit only overlay and cursor coordinates in one
atomic page-flip request and keep the current GPU slot on completion.
A failed position-only request falls back to the complete redraw.
The first reuse after each complete redraw verifies the three active
framebuffer IDs in DRM readback; a mismatch fails qualification.
Capture or grab loss still requires full atomic demotion.

Repeat the visual qualification with Files and Editor, then overlap
other windows, change content, and release the grab. The summary must
show nonzero `reused`, `reused_completed == reused`, `repainted + reused
== frames`, nonzero `readbacks` and zero `readback_failed`; the earlier
handoff and restoration checks must still pass. This establishes
position-only transactions, not an input-to-photon latency result.

### Cursor edge placement during paired drag

The cursor framebuffer has the hardware-required dimensions, including
transparent padding. A 32×32 visible sprite in a 256×256 buffer should
not exclude a window drag hundreds of pixels before an output edge.
Add `--overlay-edge-cursor` to the paired live/reuse run to try signed
CRTC coordinates. The sprite itself must intersect the output. Keep
the original source rectangle, framebuffer and hotspot; do not clamp
the cursor or warp input. The driver may reject signed or clipped
placement: use the existing complete redraw/atomic demotion fallback.

Drag a small window by its far-right/far-bottom titlebar or handle while
keeping the window group inside the output. Return to the center and
release. Also test near the upper-left edge. Confirm that the cursor
does not jump, vanish, or separate from the window. Require nonzero
`edge_accepted`, `edge_completed == edge_accepted`, and
`edge_attempted == edge_accepted + edge_rejected`, along with all existing
live and reuse accounting. This isolates cursor clipping from future
partial-window overlay clipping; the promoted window must still be
fully contained.

### Adaptive render reserve

The separate fixed-refresh movement and GPU-recording workload can use
`--late-schedule --adaptive-reserve --phase-sweep --profile-kms-fence`.
Compare against the qualified fixed 5 ms reserve with the same capture
grid, GPU transport, phase sweep, mode, and output. Start at half-refresh
(or 3 ms if greater). Only a newly completed, matched, early writer
fence supplies a valid sample. The cost is the greater of actual writer
readiness and elapsed CPU submission work. Require 120 consecutive
healthy samples before reducing the reserve by at most 0.5 ms, bounded
by 3 ms and the worst sample plus a 2 ms guard. Missing data, deadline
risk, or expensive work widens immediately by at least the guard,
capped at one refresh (immediate submit). Never extend an armed timer.

Report actual measured samples, healthy samples, risk events, widened
and tightened budgets, output epochs, and reserve range. Check the
KMS target/fence and movement accounting independently; adaptation is
not evidence of faster input or zero misses by itself. Run the idle
workload with `--late-schedule --adaptive-reserve --idle-benchmark`
and no fence probe. No timer or reserve training may occur while idle.

### Matched scripted overlay drags

Use `--overlay-drag-benchmark legacy|full|reuse --supervised
--xwayland-gl --duration 90` on the same pinned build, output and
power state. The inherited connected IPC capability selects only the
single disposable 320×240 X11 fixture with the exact
`clint-overlay-benchmark` title. It starts a compositor-owned move
grab with a fixed 16×16 anchor and runs the ordinary grab/motion code.
It neither manufactures a client input serial nor injects host input.
The host owns the grab token and retires it on end or disconnect.
Do not touch the physical pointer/device while the script runs.

Each mode follows the same 240×120 path at 59 Hz: twelve seconds of
static content, twelve seconds with a color update every six moves,
then twelve seconds static again. Each phase begins with the fixture
at the same position and ends with a released grab and settled frame.
Measure compositor CPU per phase and in total, the complete IPC request
counts, and request-to-KMS-presentation distribution. A paired atomic
queue now records its actual queue timestamp for base timing; do not
enable the legacy target or writer-fence probes for this experiment.
The measured position-only and full redraw paths must pass their
existing frame, handoff and framebuffer reconciliation. Report
coalesced requests explicitly, never assign them to a newer frame.

This tests the actual compositor move grab with controlled synthetic
logical motion, not input hardware, Xwayland client latency, cursor
photons, or a general input automation endpoint. A real-pointer visual
qualification remains mandatory. Physical measurements are pending.

### Partially off-screen window overlay

The separate `--overlay-window-clip` opt-in permits a partly visible
window group while keeping the complete rendered ARGB source and
unmodified cursor anchor. A bounded union reconstructs full group
geometry; intersection with the physical output is only for visibility
and above-window occlusion checks. The atomic overlay uses signed CRTC
coordinates with unchanged source size. The kernel must accept this
plane configuration; rejection falls back through the already qualified
atomic demotion. A wholly off-screen or oversized group is never
promoted. This is still limited to one upright SDR scale-one output.

Use `--overlay-live --overlay-reuse --overlay-edge-cursor
--overlay-window-clip`. Drag a window partly beyond the left, right,
top or bottom edge while its pointer is visible. Bring it back, release,
and leave the last ten seconds idle. Verify no cursor shift, cut-off
artifact, duplicate content or jump at fallback/handoff. The run must
show nonzero `window_clip_accepted`, matching `window_clip_completed`
and balanced attempted/accepted/rejected counters plus the existing
frame, reuse, readback and restoration checks. The test does not
authorize scaled/resized window content yet.

### Scripted drag follow-up: coverage, cursor ownership and shutdown

Physical Renoir at 1920×1200/60.001 Hz on `478008e9`:
manual overlay accepted and completed 124 cursor-edge and 455 clipped-window
flips, with no edge or window-clip rejects. All 707 promoted frames and 19
promotion/demotion cycles completed. Adaptive scheduling matched 2903/2903
next-vblank targets; its reserve moved from 8.333 to 4.333 ms, including two
protective increases. All three 12-second idle phases had no rendering,
submission or adaptive scheduling activity.

The scripted drag comparison was **not qualified**: 2124 movement requests
per mode, but both overlay modes completed only two promotion frames and
rejected 2136 candidates. The legacy run also received some manual touchpad
input. Do not compare those CPU or latency results as overlay performance.

The synthetic grab has no physical button serial. It must retain compositor
pointer focus during the grab, as a physical interactive grab does. The
follow-up keeps the no-button grab from reentering the client on scene sync.
It also reports exactly one bounded rejection-reason summary per output,
covering each failed promotion. No eligibility or DRM safety check is removed.
The scripted modes require at least 90% aggregate promotion coverage relative
to the request count and candidate attempts, and the reuse variant must
complete at least 25% position-only frames. These are coverage gates, not
per-request presentation attribution or photon latency claims.

The scripted worker still executes all of its original phases. Once it exits
successfully, the runner gives pending presentations two seconds to drain
and forwards TERM through the existing deadline wrapper. The normal supervisor
exit must emit the same complete summaries. The original timeouts remain
safety ceilings, not mandatory waits; manual runs still use the entire
requested duration. Compare new runs only after all coverage, lifecycle and
accounting gates pass.

The corrected comparison on `faaed94b` (same Renoir output, all three runs
on AC power) completed 2121 of 2124 moves per mode; three were no-ops.
Legacy/full/reuse used 0.470/0.590/0.170 CPU seconds per 36 seconds.
Full and reuse completed 2140/2141 promoted flips respectively, with no
rejections. Reuse completed 2015 position-only flips, 121 readbacks and no
readback failures. Mean movement-to-presentation was 15.585/15.328/14.333
ms; p95 ceilings were 30/30.5/30.5 ms. This is a single controlled workload,
not a claim of general compositor or input-to-photon latency.

### Live Wayland resize (first opt-in qualification)

`--overlay-live --overlay-resize` makes real Wayland resize grabs candidates.
The normal xdg resize configure, acknowledgement, buffer commit, damage and
window placement are unchanged. Require committed RESIZING state, positive
actual bounds and the original fixed opposite edges. Invalid geometry and
unsupported output/plane/occlusion states use the normal primary composition
path. Never enlarge or scale a stale client image to the requested size.
An outstanding configure can leave committed geometry behind the pointer;
measure that as pending-client geometry, not compositor presentation latency.

A size change uses the inactive slot at its actual dimensions and an atomic
TEST_ONLY check before queueing the paired primary/window/cursor commit.
Position-only reuse, if separately enabled, still requires identical geometry
and scene evidence. Read back overlay FB and both source and destination sizes
after the first changed-size completion and every sixteenth thereafter. No
buffer currently displayed or awaiting presentation is reallocated. Release
or fallback uses the existing atomic demotion and software cursor handoff.

Manual physical gate: use an ordinary native Wayland application such as
Files or Editor. Resize continuously from right/bottom and left/top corners;
pause briefly at final sizes while still holding the grab; release. Repeat
with a changing native app. Keep the final seconds idle before the deadline.
Observe unchanged opposite edges, no duplicated content, no stretch, and no
cursor gap on release. The run must complete at least ten committed size
changes; require one caught-up frame, balanced resize and ordinary overlay
accounting, matching readbacks and no readback errors. The maximum requested
versus committed edge difference is evidence of client lag, not a photon
measurement. This is a feasibility gate before automated resize A/B and
allocation optimization. It does not qualify scaling, X11, multi-output,
capture, fullscreen, HDR, or default activation.

The first physical manual run on `7f7d063e` completed 672/672 resize flips
and 541 distinct committed size changes. All 34 plane-size readbacks and all
eight handoffs succeeded. Of 683 resize candidates, one deferred and ten
rejected for cursor bounds; no geometry, allocation or atomic commit rejects.
427 completed frames had caught up, 245 were waiting for client geometry,
and the largest requested/committed gap was 45 px. Petar reported no visual
issue. This qualifies actual-size feasibility on Renoir, not comparative
resize latency.

### Deterministic native Wayland resize comparison

Build `make -C tests/native_scene resize-fixture` at the same pinned clean
revision and qualify the private prefix. Run `--overlay-resize-benchmark
legacy` then `--overlay-resize-benchmark overlay`, both supervised on the
same single upright scale-one fixed-refresh SDR output, same power supply.
The private benchmark channel requires accelerated Xwayland at startup;
it remains idle in both runs. No X11 client or host input is used. The
private socket exposes only the
uniquely identified native fixture and bounded logical lower-right resize
grab. The opposite corner stays at (128,128). The client allocates actual
committed SHM buffers (320x240 through 560x360), never a scaled viewport,
acknowledges xdg configures and logs its receive and submit times.

The worker issues exactly 720 requests at 59 Hz along three identical
triangular cycles, returning to 320x240. It measures compositor CPU and
committed geometry returned by IPC. Each changed configure is matched to
an unconsumed prior requested geometry within 200 ms; ambiguous repeated
sizes, missing and out-of-window requests are not attributed. Require at
least 80% matched client samples, a caught-up final size, a clean release,
and a comparable request schedule. Configure receipt and submit use the
shared monotonic clock; they are **not** input-to-presentation timestamps.
Retain the request TSV and client log for analysis. The overlay additionally
requires at least 70% of the request count in completed changed-size
presentations, balanced lifecycle/coverage counters, sampled plane readbacks
and a caught-up frame. The existing timed move probe is enabled only as a
guard for the private logical grab, not used to claim resize latency.
The worker ends the session as soon as it has completed and drained; a
45-second ceiling is ample for the approximately 12-second workload.

On `7ab1537b` both variants matched 720/720 changed client commits, with
12.203 s active work. Legacy/full overlay CPU was 0.410/0.800 s, and
request-to-client-submit p95 0.914/0.929 ms. Full overlay completed all
720 distinct committed size changes (738/738 flips, 45 plane readbacks),
zero rejects and one correct restoration. Full repaint is *not* a CPU
improvement during resizing. Profile the extra work rather than infer
a client bottleneck from cursor motion.

### Independently reuse an unchanged primary background

Compare `--overlay-resize-benchmark overlay` (full) and `cached` with
identical physical conditions. Cached mode changes only background
ownership: the unculled stack with the lifted group omitted must match
all non-group leaves in order, exactly matching pixel lineage, relative
output geometry, image size, format, color and content properties.
Group size and contents may change freely. Invalid or changed evidence
renders a fresh background in the inactive primary slot.

The currently scanned-out primary remains immutable while the new
window/cursor framebuffer pair advances its independent auxiliary slot.
Only change the primary slot on a new background or normal atomic
demotion. The auxiliary and primary buffers have separate completed
front ownership, so either can advance without making an on-screen
buffer writable. Position-only move reuse still retains both.
The existing sampled resize size readback also checks the primary
framebuffer identity on cached frames.

Report elapsed CPU-side stage times and counts for allocation (including
release), window rendering, background rendering, TEST_ONLY and commit.
These are wall durations of calls, not GPU execution or photon latency.
Baseline must not hold the primary; cached must complete at least 75%
of its full resize flips with primary retained and a successful sampled
primary readback. Keep existing resize, client and restoration gates.
Framebuffer dimensions are still exact and never scaled; defer allocation
capacity changes until the cost measurements justify them.

### Remove duplicate atomic validation during active resize

Compare `--overlay-resize-benchmark cached` and `fast` on the same
revision and power source. The fast variant retains the same background
cache and exact-size framebuffer path, but issues TEST_ONLY only on
promotion entry. Every real atomic commit still receives kernel validation.
If an active resize commit fails, preserve completed and pending ownership
and use the existing complete-primary demotion path. A later promotion
must pass entry validation again. No change to ordinary move policy.

The baseline must test at least as many times as the observed distinct
size changes. The fast workload must report exactly one TEST_ONLY per
successful promotion entry. Keep all existing client, completed-size,
background identity and restoration gates. Compare measured CPU and
stage costs; this is not an assertion of an improvement before hardware
qualification. The new mode remains opt-in.

### Reuse bounded overlay allocation capacity during resize

On the same pinned build, compare `--overlay-resize-benchmark fast` and
`capacity`. Both retain entry-only TEST_ONLY and proven unchanged primary
background. The new variant rounds each new writable auxiliary allocation
up to 128 px buckets, at most MAX_SIDE, and retains it while the current
committed group fits. Do not change the client configure, scale the client
buffer, or enlarge the source or destination plane rectangle. Exact-size
mode, ordinary movement, and the default session are unchanged.

The GLES pass uses a viewport of the actual group size at (0,0). The
shared shader maps logical row zero to GL row zero; for a larger FBO,
keep a scissor of the actual extent active during both transparent clear
and all group draws. The signed destination remains the group position;
DRM SRC_X/Y are zero and SRC_W/H and CRTC_W/H are the actual size.
Verify these properties after sampled completed flips. An allocation,
render or atomic validation refusal on cropped capacity disables the
experiment for that output; the existing complete-primary demotion
restores the scene. Only the writable slot is modified. Release the
capacity pair after the atomic detach completes, not when it is queued.

Two bounded diagnostic proofs compare the actual linear GBM memory
rows against a separately rendered exact-size reference: the first
cropped allocation and a shrink into a previously used allocation.
The renders wait before mapping and the comparison tests all displayed
ARGB bytes, ignoring stride padding and requiring nonempty alpha.
Neither reference is ever queued. A mismatch or mapping refusal fails
qualification, disables capacity and falls back safely. Report proof
wall time separately (compositor CPU includes these two proofs, so the
comparison is conservative). These two temporary reference allocations
are additional to the recorded retained-slot allocations.

The fixed 320x240–560x360 fixture must complete at least 75% cropped
frames, show completed cropped-plane readbacks, pass both pixel proofs,
and use no more than 10% as many retained-slot allocations as completed
frames. Peak retained capacity must not exceed two 640x384 ARGB buffers
(1,966,080 bytes of nominal pixels, excluding driver stride/metadata;
the temporary comparison buffer is separate). Require no capacity
refusals and preserve every previous client, background, KMS and
restoration gate. Treat the test as performance evidence only once
the physical A/B passes.

### Matched complex desktop resize

The simple fixture has little background work. Do not infer that the
overlay path is faster on all desktops from the allocation optimization.
Measure legacy primary composition and the capacity overlay on a more
expensive, static scene, at the same pinned revision and AC power state.

The test client creates twelve independent premultiplied ARGB bottom-layer
panels with deterministic dimensions, placement, colors and overlapping
content. Each panel is noninteractive and must receive physical VSYNC
presentation feedback before the target resize client maps. No panel
animates or submits a new buffer. A discarded receipt, changed geometry,
closed panel or missing receipt fails the workload. Measure the original
720-request, 59 Hz resize trajectory; enforce the same capacity and
restoration checks. At 1920x1200 the scene has 6,220,800 nominal translucent
source pixels across its panels, not a measurement of actual GPU fragments
or bandwidth. The shell and real Wayland clients still run normally.

Build the pinned prefix and resize fixture. From a spare local VT, run
both sessions automatically with:

```sh
python3 tests/native_scene/hardware_resize_compare.py --head "$HEAD" \
  --prefix "$PREFIX" --card /dev/dri/card1
```

Each session has a 45-second hard ceiling and ends early after the
workload. Do not touch the mouse or keyboard during either session.
The runner prints both workloads, KMS/overlay telemetry, log directories,
and the CPU comparison if both qualify, all 720 real client configure
events match in each run, and the output and scene agree. Session flip
counts include scene setup/teardown; do not interpret them as the measured
resize phase or as input-to-photon latency. Use `--reverse` to check order
effects if the difference is small. A comparison PASS is coverage, not
a requirement that either rendering path wins.

### GPU elapsed time during the matched resize

Run the complex scene comparison with `--gpu-timing` to measure render
work in the owned EGL context. The private resize grab starts the
optional probe just before its first request and stops it immediately
before release. Thus the GPU interval includes the fixed warm-up and
final catch-up, whereas the CPU interval covers the scheduled 720
requests. The normal renderer, overlay policy and idle wakeups are
unchanged with the probe disabled.

Use a bounded ring of 32 `GL_EXT_disjoint_timer_query` elapsed queries
in the owned GLES context, one per non-nested primary, live window,
background or synchronous pixel-proof pass. End the query before the
existing writer-fence export or finish. Read only available results;
never wait for a query or add a GL flush solely for measurement. The
existing teardown finish drains remaining commands. Disjoint, missing,
dropped or unsupported measurements invalidate the A/B GPU result.
Report counts, total, mean, p95 upper bound and maximum per pass kind.
The duplicated exact-size reference renders remain visible as a separate
proof cost, and are included in the total.

GPU elapsed time measures the interval of submitted GL work on that
context, including execution stalls. It does not measure GPU occupancy,
scanout bandwidth, hardware plane blending, power, or input-to-photon
latency. Profile both modes on the same output and power state; require
the existing client/presentation/crop gates and complete query coverage
before computing the change in summed GPU time. The earlier unprofiled
CPU runs are the better CPU comparison; timer polling has its own cost.

```sh
python3 tests/native_scene/hardware_resize_compare.py --head "$HEAD" \
  --prefix "$PREFIX" --card /dev/dri/card1 --gpu-timing
```

### Opt-in physical KMS primary damage repair

The GLES primary can retain a repair rectangle independently for each of
its two scanout targets. Each submitted scene extends both rectangles;
a successful render clears only the target it wrote. Software cursor
damage includes the cursor previously drawn in that target and its new
bounds. A clean valid target needs no GPU draw. Direct scanout, overlay
promotion/demotion, a failed render, and creation of a new controller
invalidate the repair history. HDR, rotated output, and non-GLES
renderers continue to use full primary rendering. The default path is
unchanged unless REDIWM_NATIVE_KMS_DAMAGE_REPAIR=1 is present.

The device-free KMS replay asserts the alternating repairs and no-draw
case. A separate pixel model compares both repaired targets to a full
redraw at every step, including clipped software cursor transitions
and invalidation. These checks are not physical pixel qualification.

Compare the original full primary, repaired primary, and capacity overlay
in one automated batch. Use the same AC power state and output. All
three runs have the same fixture, real client work, timing and background
gates. The repair run must report at least 90% partial primary frames
relative to request count, at least two full initializations, and fewer
repaired pixels than full target area. The area count is a bounding
rectangle measure, not actual GPU fragment count or memory bandwidth.
Compare actual elapsed GPU queries too. Repeat in reverse order before
drawing a performance conclusion when the results are close. Driver
clocks can affect measured elapsed time.

```sh
python3 tests/native_scene/hardware_resize_compare.py --head "$HEAD" \
  --prefix "$PREFIX" --card /dev/dri/card1 --gpu-timing --damage-repair
```

Keep the repair path opt-in pending physical correctness and performance
qualification. In particular, do not claim the software pixel replay
proves a physical GPU's retained attachment contents.

### Live Wayland window rules (Clint desktop parity, #799)

The native host resolves the existing `[[window_rules]]` records and built-in
Firefox Picture-in-Picture identity for the live `always_on_top` and
`floating` properties. Metadata and owner changes re-resolve the rules.
A manual native floating override still takes priority, and explicit rule
values take priority over the older `floating_apps` glob. The owner chain
inherits stacking, never keyboard or input authority. Partition only managed
windows on map, raise, and owner/rule changes; no per-frame rule evaluation.
Lock filtering, layer/shell stacking, and workspace membership still apply.

Run both Debug and ReleaseSafe for the native scene fixture and host policy:

```sh
make -C src/native renderer=pixman test-transactions test-protocols ZIG_FLAGS="-O Debug"
make -C src/native renderer=pixman test-transactions test-protocols ZIG_FLAGS="-O ReleaseSafe"
zig build -Dnative-desktop=pixman -Doptimize=Debug test-native-window-rules
zig build -Dnative-desktop=pixman -Doptimize=ReleaseSafe test-native-window-rules
```

Manual: with the native desktop, open Firefox's Wayland Picture-in-Picture
window, focus ordinary windows, fullscreen and unfullscreen a normal window,
and switch workspace away/back. Verify that pinned windows and their
descendants retain their ordering, but never escape the workspace or the
lock. Add a user rule setting `always_on_top = false` and restart the
native desktop; repeat the same sequence.

Scope: native Wayland app ID/title/dialog rules only. The native XWM
currently does not retain the separate instance identity needed by classic
X11 rules; pinned Wayland windows still stack above managed ordinary X11
windows. Manual pin menu/client protocol, tag-based identity, automatic
focus suppression, hot config reload, and other window-rule properties
remain separate parity work. No physical visual or latency evidence is implied.

### Manual fixed-window drag-to-restore (Clint desktop parity, #799)

A physical, serial-authorized move of a committed maximized or manually
half/quarter-tiled XDG window waits for the same 12 logical-pixel travel
threshold as the classic compositor. Native client-side decorations supply
no compositor titlebar extent: keep the fractional horizontal grab and
the vertical offset (clamped to the restored client size). Request the
remembered floating size without moving the old buffer; the tagged client
configure acknowledgement places the actual committed size under the
latest pointer. Release before acknowledgement retains the final position.
Escape or seat cancellation re-requests the original layout on the original
output if it still exists. Duplicate or superseded tagged replies cannot
reset the window position. No additional timers or overlay promotion while
this new restore grab is active.

Run `test-seat` and `test-protocols` from `src/native` in both Debug and
ReleaseSafe, as for the existing native fixture qualification. Manual:
drag a maximized and then a snapped Wayland window across the desktop and
across outputs; release before and after the client resizes, and press
Escape before and after the restore commit. Check that a click without the
threshold leaves the placement unchanged, fullscreen remains fixed, and
the pointer stays within the restored window. Automatic split tiling,
Xwayland, missing restore data, and pointer edge-snap/drop-preview remain
separate work.

### Shared pointer edge-target policy (Clint desktop parity, #799)

Classic edge snapping and its drop-preview geometry now call the shared pure
snap model. The model retains the 2 logical-pixel edge threshold, quarter
corner length (one sixth of the shorter output side, clamped to 16–96 logical
pixels), taskbar-aware corner zones, top maximize and bottom-corner-only
rules. The host still chooses the containing output and supplies its own
live-output lookup: on a partial seam, only the touching segment is closed.

The native protocol fixture uses the real output containment, usable area and
logical-to-physical scaling functions with a negative-origin mixed-scale
three-output layout. It checks partial right and top seams, disappearance of
neighbors, bottom behavior and the tile preview rectangle. Run
`zig test src/snap_model.zig -O Debug` and `-O ReleaseSafe`, and the native
`test-protocols` target in both modes. This increment does not activate snap
on a Clint pointer grab. Native scene preview, its damage and overlay
promotion interactions, honoring the configuration, and applying the drop
through the existing configure/ack transaction remain a distinct increment.
No extra timers, rendering or changes to the tested drag-restore path.

### Native pointer edge-preview and drop (Clint desktop parity, #799)

On an actual serial-authorized move of a floating Wayland toplevel, the
compositor evaluates the shared Classic edge-target model in logical output
coordinates. A click without travel, an experimental/benchmark grab, a
transient, fullscreen or automatic placement, a lock, an incompatible client
size limit, a client placement transaction still awaiting acknowledgement,
a root blocked at its sample/acquire gate, or `snap_to_edges = false` cannot
activate a target. A fixed-window drag
becomes eligible only after its tagged floating configure has committed.

The preview is a noninteractive 1x1 repeated premultiplied pixel in the
ordinary scene tree. It uses the shared view clipping and per-buffer frame
damage code; moving within the same zone does not change its geometry,
image or damage. It has no timer. Lock, seat loss, cancel, unmap or loss of
the target output removes the preview. Position-only/live overlay promotion
and overlay preflight are not eligible while the preview is in the scene.
The image is retired before graphics teardown.

Only release with a valid current target identical to the scene's preview
requests a fixed placement. The chosen live connector identity and exact
logical rectangle remain authoritative across configure/ack and subsequent
reconfigure before the client moves; a removed target refuses a stale
release. After an accepted drop, a disconnected connector may fall back to a
remaining output. If all outputs disconnect temporarily, keep the accepted
connector anchor and issue no replacement geometry until a live output exists.
Cancel restores the original fixed layout and its connector pin. The normal
floating restore box is preserved, and old tagged restore acknowledgements
cannot displace the new snap. Xwayland, automatic strip snapping, compositor
window decoration/menu parity and outputs without a stable identity remain
separate work. Physical KMS provides connector identities; the current nested
single-output backend reports identity 0, so this feature is conservatively
disabled there. It is not a claim of nested physical parity.

Qualify `test-protocols`, `test-seat`, `test-server` and `test-transactions`
from `src/native`, plus actual native Pixman headless/nested builds, in Debug
and ReleaseSafe. The transaction fixture runs the production scene stack,
view clipping, damage history and software compositing at 1.25x; it checks
exact repaired pixels, old/new target damage, no stationary damage, one
backing pixel, input pass-through, config/lock/seat/output retirement. The
view functions were moved without algorithm changes; the original server
golden replay must remain identical. A supervised physical KMS visual
qualification is still required: drag an ordinary and previously fixed
Wayland window to left/right/top/corner edges, a shared output seam and
outside an edge, then release, Escape, unplug the preview output, or disable
snap. Check preview and actual configure placement, cursor quality and
overlay demotion/recovery. Do not infer physical latency from the fixture.
