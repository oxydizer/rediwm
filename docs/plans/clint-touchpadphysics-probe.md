# Clint touchpad physics feasibility probe

This is a device-free experiment, **not a compositor integration or a feature
enablement**. No runtime inputs, settings, raw devices, privileges, bindings,
packages or default behaviour change. The upstream library remains external.
Its Meson project declares MIT and the author has stated MIT permission, but
the pinned repository has no LICENSE/COPYING or copyright notice file. Do not
vendor, package or redistribute its source/binaries until the complete license
and notices are available.

## Reproduction

Upstream: [canadaduane/libtouchpadphysics](https://github.com/canadaduane/libtouchpadphysics/tree/256e33c099b09b02492f8145ae86fb73e493220c)
commit `256e33c099b09b02492f8145ae86fb73e493220c`. Use an already obtained,
clean external checkout at that commit. No external build is required: remove
any previously generated object files from `src` using upstream's `make clean`
in your separate experiment checkout. The runner does not fetch anything,
use /dev/input, require root, or start a display server.

```sh
python3 tests/native_scene/run_touchpadphysics_probe.py --upstream /path/to/external/checkout
python3 tests/native_scene/run_touchpadphysics_probe.py --upstream /path/to/external/checkout --sanitize undefined
```

Optionally use `--sanitize address,undefined` on a system with working
AddressSanitizer and LeakSanitizer. The runner checks the exact external Git
commit and tracked cleanliness, rejects untracked or ignored extra files under
`include` and `src`, and compiles its C sources and the original probe into a
temporary executable with assertions enabled. Time limits are 15 seconds per
Git command, 120 seconds for compilation and 30 seconds for replay. All synthetic tuples pass through the
public Type-B evdev decoder, then the engine. No system-clock sleep is used;
simulated display ticks occur only while the upstream engine requests them.

## Results at pinned upstream

One and two fingers move in the central region of a synthetic 100 x 60 mm
pad, with 8 ms hardware reports. At each refresh rate the phase of the
first display tick is swept in 500 microsecond steps. Tap and tap-drag are
disabled to isolate motion. The first motion/scroll event is timestamped
at the actual simulated API call that returns it. For pointer and active
scroll, the time origin is the **first nonzero raw motion report**, not
touchdown (which precedes it by 8 ms); for inertial momentum it is lift-off.
The ideal immediate raw-report dispatch baseline has 0 ms of scheduling
delay by definition. It is not a measurement of libinput, KMS presentation,
hardware cursor, or total physical input latency.

| Hz | Phase samples | Pointer onset min / median / max (ms) | Scroll onset min / median / max (ms) | Lift to momentum min / median / max (ms) |
|---:|---:|---:|---:|---:|
| 60 | 34 | 31.333 / 39.583 / 47.500 | 33.333 / 41.583 / 49.500 | 8.833 / 17.083 / 25.000 |
| 120 | 17 | 23.000 / 26.833 / 30.833 | 25.000 / 28.833 / 32.833 | 8.833 / 12.833 / 16.667 |
| 165 | 13 | 20.742 / 23.303 / 26.303 | 22.803 / 25.803 / 28.364 | 8.833 / 11.394 / 14.394 |
| 240 | 9 | 19.000 / 21.000 / 22.667 | 21.000 / 22.667 / 24.667 | 8.833 / 10.500 / 12.500 |

The source defaults are 8.5 ms lookback, 14 ms pointer holdoff, 16 ms scroll
holdoff and 122 ms bezel scroll holdoff. They are state-machine tuning values,
not standalone end-to-end latency amounts. The experiment uses central
strokes; edge/palm-specific onset, acceleration fidelity, and sustained
per-sample pointer latency need additional traces.

Additional contract assertions:
- Default DWT suppresses a fresh contact during the 300 ms quiet window.
  A new stroke at 301 ms resumes (first event 49 ms after that touchdown at
  the sampled 60 Hz phase). This does not qualify a real laptop's palm or
  typing behaviour. Upstream DWT does not interrupt an ongoing drag/scroll.
- Focus change, each of Ctrl/Alt/Super and reset cancel an active fling with
  axis-stop cancellation and no subsequent coast events or scheduled ticks.
- With upstream momentum disabled, the engine emits active scroll and stop,
  but no coast. This proves the knob, **not** the absence of additional
  toolkit/client momentum in a real Wayland session.
- After contacts lift and momentum drains, another virtual second requests
  zero ticks. A stationary held finger still requests 31 ticks in 500 ms
  at 60 Hz despite no motion events.
- Normal external C11 build and the separate UBSan probe passed. Combined ASan/UBSan execution
  hit a LeakSanitizer environment failure; no ASan/LSan pass is claimed.

## Integration decision

At Clint `184dd9656b6c153270e755bc21b4e2ba387c8c7a`,
`src/native_direct_input.zig` handles libinput events immediately: strict
DWT for verified physical keyboards/touchpads, direct relative pointer
motion, constraint handling, seat motion, cursor probe and repaint origin.
Finger scroll goes through existing `seat_pointer_events` source/axis/stop/
frame handlers implemented in `src/native_scroll.zig`. There is no kinetic
animation in those handlers; client/toolkit behaviour is a separate concern.

Upstream `tpp_push_contacts` only buffers and returns a tick requirement:
it cannot emit motion itself. `tpp_tick_vsync` emits pointer and scroll
batches. A physical button can flush contacts, which is not a substitute
for a general immediate-motion API. **Do not send single-finger motion through
this VSync-only input path**. Clint's immediate hardware cursor, relative
pointer/raw game motion and DWT path should stay unchanged.

For a subsequent opt-in two-finger experiment after Settings lands:

1. Choose exactly one owner of each touchpad event family. A raw-event
   replacement cannot also dispatch the same libinput motion/buttons/axis
   events; other devices stay on libinput. A libinput finger-scroll-only
   momentum experiment might avoid raw touchpad replacement, but upstream
   currently accepts raw contacts rather than a public axis-only API.
   Discuss that API with upstream before assuming it can be reused safely.
2. Keep ordinary pointer movement immediate. Do not add a classification
   holdoff to every single-finger motion in order to select a two-finger
   path. Verify finger-count transitions, click/tap/drag, relative motion,
   multi-touch, palm rejection, DWT preference and ownership before enabling.
3. Deliver axis stops to the old focus while still valid, then retire the
   lease before changing focus. Cancel on pointer focus/surface loss,
   modifier press, seat loss/VT/suspend, lock, device removal or reset;
   never coast into a new surface. Preserve matched button releases and
   existing input access restrictions.
4. Only one kinetic owner. Check actual GTK/Qt/Firefox/client scroll behaviour
   for double fling and final axis-stop before claiming compatibility.
   Keep source and direction conventions consistent with native_scroll.
5. Separate any busy input tick from output repaint. Do not create a
   primary submission, rendering or persistent idle loop merely because a
   held contact requests a tick. Use bounded timer/refresh demand only
   while actual pending input/coast work exists, with no fake activity
   extending desktop idle. A stationary-held-finger hardware idle test must
   be explicit before deciding how to adapt this upstream contract.

The harness deliberately supplies no raw-device adapter, compositor router,
Settings toggle, runtime dependency or physical tests. Those remain future
steps, not qualifications provided by this draft.
