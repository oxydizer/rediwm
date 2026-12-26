# Clint optional touchpad physics: post-Settings integration contract

This document and the companion executable acceptance oracle specify a
future experiment. They do not integrate libtouchpadphysics, change
Settings, add a runtime dependency or alter input delivery. Normal Clint
and wlroots continue to use libinput. See the independent measured probe
in #831.

## Decision at the current upstream pin

Upstream `canadaduane/libtouchpadphysics` is pinned at
`256e33c099b09b02492f8145ae86fb73e493220c`. The public
`include/touchpadphysics.h` exposes raw contact batches, physical buttons,
typing/modifier/focus notifications, reset and display tick. There is
no public axis-input or momentum-only interface; no public API to accept
classified libinput finger-axis deltas and return only their kinetic tail.
`tpp_push_contacts` returns tick demand, not an immediate pointer batch.
`tpp_push_button` may flush buffered motion/scroll before the button.
Do not use a fabricated button, fabricated contacts or arbitrary counts/mm
conversion to feed it. Doing so changes click, gesture and palm behavior.

#831 measured virtual first-motion onset for the external library of
39.583 ms median at 60 Hz and 23.303 ms at 165 Hz, not physical libinput
or KMS latency. A raw replacement delays the path Clint deliberately
dispatches immediately. Do not replace that path or read the same raw
evdev stream alongside libinput. A second independent evdev classifier
does not reliably select the same two-finger sessions or distinguish
palm/typing suppression and click/drag. A duplicate fd is not a safe
second reader, and bypassing libseat restrictions is not an option.

The Meson metadata says MIT, and the author stated MIT permission;
the pinned repository still has no complete LICENSE/notice file.
No upstream source/header/object/binary is redistributed or installed.
A future external ABI must have a complete license and notices before
packaging/distribution. Until then, use an exact clean user-provided
external checkout only in a disposable noninstalled test.

## Smallest useful API to discuss with upstream

The narrow experiment is **classified finger-scroll momentum only**,
not pointer resampling. The following are interface requirements, not
names or signatures claimed to exist in upstream:

- Create an axis-only context independent of raw contact classification.
  The host supplies monotonic timestamp, both logical-axis deltas
  already direction-adjusted, explicit per-axis end, cancellation and
  an immutable gesture token. Host admits samples only after libinput
  DWT/palm classification and Clint's strict DWT forwarding.
- Active scroll remains immediate. The context observes each admitted
  delta exactly once but cannot emit active echoes, pointer motion,
  buttons, gestures or change natural-scroll semantics. It emits only
  finite bounded kinetic deltas/stop/demand for the same gesture token.
  It needs independent horizontal/vertical termination, explicit
  reset/cancel and a bounded lifetime/idle contract.
- Separate a true end-of-gesture from per-axis zero values in the
  adapter ABI. The host converts native libinput stop semantics to
  explicit marks. Zero data on its own is not an end. A stopped
  horizontal axis does not end ongoing vertical contact. Each active
  axis has one terminal stop or explicit cancellation, never a
  duplicate end. A natural kinetic end can terminate each axis
  independently; demand ceases after the final end. The host must
  enforce an independent monotonic deadline even if the backend stops
  returning events. On known exclusive kinetic targets the host controls
  when the logical stop is delivered; ordinary clients retain
  original libinput stop timing.
- Use a versioned ABI with explicit size/feature negotiation and
  stable result semantics. A missing/unsupported library leaves
  libinput active. Do not try multiple guessed struct layouts.
- Cancel immediately on focus, device, lock, seat or configuration
  loss; no delayed output from a stale token. No autonomous callbacks
  or threads in the initial experiment. The host owns timer lifetime,
  dispatch and resource destruction. Invalid or overflowing batches
  fail closed; no partial replay or fallback until a fresh gesture.

A raw-contact alternative would need a new immediate pointer API,
qualified exclusive raw device ownership under libseat, tested
acceleration/raw-relative semantics, companion-device identity, tap and
button/gesture/DWT equivalence, SYN_DROPPED resynchronization and full
suspend lifecycle. It has substantially larger scope.

## Clint and Settings seams

Audited against `next` at `02d6be7d015938a7754b6ff9071879196151a915`,
which contains #826.

- `src/native_direct_input.zig`: `Input.pointer` admits strict
  physical DWT via `pad.axis` before `scroll`. The sole candidate
  seam is `LIBINPUT_EVENT_POINTER_SCROLL_FINGER` for verified physical
  touchpad; wheel, continuous scroll, touchscreen, all buttons,
  relative motion/absolute position and gestures retain original
  routes. In particular, `pointer_relative` publishes separate
  accelerated and unaccelerated values and immediate seat motion,
  cursor probes and repaint origin. Do not introduce a VSync wait there.
- `src/native_scroll.zig`: source/axis/axis_stop/frame delivery follows
  current hovered client. A later kinetic callback cannot simply call
  those functions with a saved timestamp; capture device, seat and
  focus generations and verify again immediately before dispatch.
  Deliver stops to the old target before changing focus if it is still
  valid; otherwise discard retired work without targeting a new
  surface. Cancel on lock/unmap, modifier Ctrl/Alt/Super, seat pause,
  suspend, device removal, hotplug identity change, config/reset and
  backend loss. Avoid the ordinary pointer/touch interrupt/idle path
  for synthetic momentum.
- `Input.removePhysical` already closes forwarded buttons and stops.
  Preserve those exact owners. For an adapter-owned stream, cancel
  once and drain remaining source gesture without emitting its tail
  as a new libinput gesture. No pointer/button/gesture ownership
  transfers in this proposal. Ownership latches on the first
  admitted nonzero sample, including ordinary libinput gestures:
  a newly eligible target or preference cannot steal their partial
  tail. Loss of DWT admission retires the adapter gesture; subsequent
  accepted partial data cannot restore it before explicit source end.
  Device removal prevents all admission until explicit replacement
  with a new generation. Seat pause/deactivation retires all pending
  generation handles and blocks new admission until resume; no replay
  on resume.
- `src/ipc/protocol_settings.zig`: current PointerValues are nullable
  device values; `pointer` and `pointer_restore` transact live values
  from `src/native_settings.zig` through libinput setters and the
  control-center Input page saves/restores config. A compositor
  momentum implementation is not a libinput property. Use a distinct
  backend capability/requested/effective state in a later transaction,
  with stable physical-device identity, supported touchpad only,
  safe idle change and rollback. Existing reset resolves libinput as
  default. Unsupported classic/native configurations remain usable
  and must not expose a selectable unimplemented mode.
- Proposed UI text only after qualification: **Touchpad scrolling
  engine**, choices **Libinput (default)** and **Touchpad physics
  (experimental)**. Reflect effective state from the compositor,
  not simply config. The option must remain unavailable until a
  qualified external adapter exists; this patch adds no widget.

## Kinetic ownership and idle

Ordinary Wayland pointer finger scroll exposes source/axis/stop/frame,
not the upstream momentum phase as a universal negotiated capability.
GTK, Qt and Firefox may animate their own kinetic tail. Do not
synthesize a second fling on generic clients. First qualify only a
compositor-owned list/popup or other target with explicit exclusive
kinetic ownership. No client capability inference from app IDs.

Timer/tick demand is not a request for KMS repaint. Schedule only
actual pending adapter work, coalesce admitted events without losing
axis stops, and avoid fake activity or cursor updates. Timebase,
generation and target validation must be explicit. Idle and held
stationary contact must not make continuous repaint/primary commits.

## Qualification ladder

```sh
python3 -B tests/native_scene/touchpadphysics_route_contract.py
```

The companion standard-library Python oracle is **only the acceptance
model**. Its fake delta input is already-admitted libinput input; it
does not implement libinput, physical classification, the upstream
algorithm or Wayland dispatch. It checks default/unsupported routing,
non-axis preservation, DWT admission, active single delivery,
independent axis stops, old focus and stale callback retirement,
modifiers, lock/unmap/reset, device/seat replacement, backend or target
capability loss, source eligibility before/after seat resume and device
replacement, ordinary ownership across configuration changes, active DWT
retirement, rejected invalid deltas, independent natural kinetic ends
and hard expiry without a backend callback. The model uses a test-only
10-second deadline, not recommended upstream decay tuning. It is run
without a local library or devices; the model is not a production
adapter and does not prove the proposed API exists.

When upstream has the axis-only API, qualify the actual external
function calls with synthetic traces (no installed library or real
devices), then add the real adapter to the simulated direct-input lane
and real Settings IPC fixture from #826. Verify unavailable/default
and reset, backend selection/rollback, libinput immediate pointer
trace parity including raw relative deltas, one source per event
family, no stale focus tail, seat pause/hotplug, DWT, axis signs,
independent stops and zero idle work. Run normal six CI lanes and
focused native input/Settings checks, not every unrelated benchmark.
A subsequent physical A/B should compare like-for-like 60/165 Hz
active scrolling and momentum on both backends, cursor latency,
client/toolkit double kinetics, precise stops, stationary contacts,
DWT/palm rejection and seat/suspend recovery. Do not claim that
model or synthetic results qualify physical behavior.
