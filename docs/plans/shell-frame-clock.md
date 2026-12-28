# Output timing for shell animation

This slice uses wlroots next at a78f36e6. Native references describe the
separate 7ff4ff2 diagnostic tree. The latter is absent from this base.

## Contract

* Input, service changes and due semantic deadlines update state immediately
  and invalidate affected content. They never wait for an animation timer.
  Use actual monotonic time for these events, wall time for calendar text.
* At render preparation, after deferral, take one local sample for each
  participating output. Use its intended monotonic presentation timestamp
  when still current, otherwise frame start. Never predict another refresh after
  a miss. Clamp regressions locally for consecutive live samples, including
  a transition to VRR. Pinned test time bypasses the live history.
* A visible finite transition can request the next frame on that output.
  Frame.transition samples the existing analytical curve once, accumulating
  demand separately from quantized damage. Skipped intervals need no replay.
  Render the exact endpoint once. Never submit a buffer just to satisfy
  demand. Keep callback pacing, backoff and commit accounting in the backend.
* Decoration reads only the sample time inside an already damaged region,
  or stays at rest. Never start a timer, expand damage or keep the stream
  alive for it. Prefer rest when an incomplete sweep could freeze in view.
  Do not advance a shared mutable curve once per head. Give each head its
  own raster history or select one owner for a shared surface.
* Keep source, intended target, fence and presentation timestamps separate.
  The animation sample is no substitute for any measurement.

## Wake and damage inventory

In output/frame.zig runFrame brackets sampling with anim.beginFrame/endFrame.
The existing late renderer supplies a Plan when available. Other paths
(including unplanned, tearing and variable refresh frames) need no invented
period. The output ORs tick results into keep_going. Unchanged scenes can
skip a commit and defer callbacks through the existing vblank timer.
Only tray hover and press use the planned sample for demand, glyph keys
and rasterization. Chip FLIP, layout, hit testing and drag slots keep the
host clock. A hover reversal before presentation continues from the
previous visual sample at the input timestamp. No global override changes.

| Owner | Keep as events or deadlines | Animation work |
| --- | --- | --- |
| Taskbar, preview, reveal, dock | clock boundary, power/audio worker, recording seconds and save result, hover open/close, auto-hide delay | reveal, chip FLIP, press, hover and completion collapse are finite. Existing battery sweep still requests frames here and needs separate treatment. |
| Start, control center, power, tray and popup menus, calendar, Wi-Fi, transfers, volume | input, key repeat, service and media updates, scroll hold, caret blink edges | glide, knob, thumb and caret motion stop at rest. Outline phase, highlights and progress artwork should reuse paint. |
| Notifications, OSD, tips | quiet hours, toast expiry, preview hold, show and hide deadlines | deck, fold and fades request frames only while moving. |
| Desktop, chrome, switcher, panorama, cube, ribbons, minimize, reveal, grid, mini-map, strip, wallpaper, laser | pointer, gesture, edge pan, client updates | bound transitions to their visible outputs. Audit sustained gestures separately from paint-only water, spinner and material phases before changing cadence. |
| Lock, authentication and editor fields | focus, authentication, IME and visible blink boundaries | caret glide and finite feedback. Preserve idle solid caret. |
| Separate client widgets | Wayland frame callbacks, input and real timeouts | scrollbar Appearance.active differs from deadline. Keep client clocks local. No Settings IPC changes. |

Native native_shell.zig combines panel, desktop, OSD and tooltip delays
into one event-loop timer. Worker and idle dispatch also run the step.
native_desktop.zig uses 16 ms while desktop tick is active, otherwise its
next deadline, with property, catalog and repeat wakeups. Split the visual
return from semantic delay before moving sampling to each head's scheduled
render preparation. Preserve worker priority and original repaint origins.

| Native site | Migration |
| --- | --- |
| taskbar/native.zig | Move recording completion's 16 ms loop to finite demand. Preserve recording updates and panel clock. Isolate the 16 ms plug sweep from real battery changes in the separate battery patch. |
| native_start | Replace 180 ms of 16 ms activity and moving-caret ticks with actual transition demand. Retain configured blink half-period edges. |
| notifications/native_manager and native_notifications | Preserve quiet wake, real expiry and five-second preview hold. Replace folding and center/deck 16 ms steps with frame sampling. |
| native_volume and native_settings | pending() includes a stationary hold. Sleep to its deadline and use active for motion. Keep volume's 250 ms media progress separate. |
| native_emoji | Replace moving caret's 16 ms step with demand and 250 ms blink checks with actual edges. Hover responds to pointer changes. |
| native_osd and native_tooltip | Keep OSD hold and tooltip due time. Sample OSD fade from frames. Tooltip currently changes visibility directly. |

## Qualification and rollout

Run zig build, zig build -Doptimize=ReleaseSafe, zig build test and
python3 tests/animations.py in the isolated tree. Focused tests run with
`zig test --dep platform -Mroot=src/ui/frame_clock.zig -Mplatform=src/platform/mod.zig -lc`.
Repeat with -OReleaseSafe. These check raster buckets, not screenshots.

Compare the same session entry and theme on baseline and candidate.
First repeat baseline to establish stable captures. Identify a tray item
from the live widget tree and hover, press, release and leave at 1x and
1.5x. Compare resting images and damage outside its bounds. Check reduced
motion, interrupted transitions, a stalled frame, two different refresh
rates and VRR toggling. Verify no extra commits or animation re-arms for
30 seconds after settling, excluding named real events. Check unplug,
plug, recording stop and notification expiry independently.

After native integration, repeat on an isolated opt-in session with
matched hardware, no background builds and unchanged diagnostic flags.
Compare idle first, then identical drags with and without concurrent
transitions. Inspect shell_deadline reasons, no_move, original target
misses and fence completion separately. Probes stay off by default.
These data cannot establish photon latency. Migrate one host per change
after verifying idle, timing and pixel parity. This slice alone does
not establish desktop-wide quiescence.

## Native first adapter: OSD fade

The primary-output native OSD can observe accepted KMS page flips via the
optional host visual-frame callback. The callback wakes the existing shell
idle only while the OSD is visible and its finite fade has begun. The shared
Clock samples actual preparation time (no reliable planned target is exposed
on the default KMS path). It does not predict a refresh, change the KMS
scheduler, add a timer, or require an empty commit. Nested sessions retain the
existing timer fallback.

Confirmed brightness/audio/profile updates start the real monotonic hold.
Visual alpha keeps the existing linear 180ms curve. A changed sample follows
normal damage and publication; while waiting for a presentation, only the
real retirement deadline remains armed. A sample with unchanged alpha does
not repaint; the existing shell timer wakes at the next possible alpha
change instead. Expiry, disconnect, lock and replacement must not hold a
stale visual state. The focused test covers the initial unchanged sample,
semantic updates during a pending frame, actual presentation-triggered
sampling, expiry with a stalled frame and a replaced hold.

This slice is not a migration of every widget. Verify the OSD on an actual
KMS display at different refresh rates, including a stall or VT switch, and
check that ordinary idle repaint/timing counters remain quiet after the OSD
retires. Continue with recording completion, menu transitions and other
finite visual work only after the first adapter is qualified.
