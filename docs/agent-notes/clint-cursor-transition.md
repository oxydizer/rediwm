# Clint cursor transitions after a titlebar click

The fractional sprite geometry correction fixes position-only upload churn.
A remaining physical report on the morning #878 candidate describes three
rapid cursor flashes on clicking the Clock titlebar at 125%.

The local KMS path does not advertise the cursor-shape protocol; RediWM
clients use their own fallback cursor surface. A CSD titlebar click can
start a compositor move grab, leave the client pointer focus, use the
compositor arrow, then restore client focus and receive a cursor request and
image commit. These are real ownership and revision transitions, not the
previous fractional geometry defect. The existing KMS path can also move
an unchanged cursor stamp unless its separate skip-unchanged experiment is
enabled. Source review does not establish which transition causes a physical
flash, or whether one corresponds to a driver issue.

This diagnostic does not alter cursor policy. It adds no timers, repaint
requests, synchronization, or display calls. The option is off by default.
The receipt starts with a left press and includes up to 80 events per click
and 1024 per process. The next left press opens a fresh bounded interval.
No cursor pixels, pointer position, application title, or typed keys are
recorded. It is an event-order and ioctl-result receipt, not photon timing.

## Reproduce

Set `REDIWM_NATIVE_CURSOR_TRACE=1` and
`REDIWM_NATIVE_CURSOR_DIAGNOSTICS=1` in the environment that starts the native
session, not afterward in its terminal. Use the same output, cursor theme,
and 125% scale as the report. Leave `REDIWM_NATIVE_CURSOR_SKIP_UNCHANGED`
unset for this first receipt. For an isolated run, the existing private
hardware harness strips inherited RediWM variables; use its explicit
`--cursor-transition-trace` option instead.

With the exact built private prefix, on a spare local text VT as your
normal user:

```sh
python3 tests/native_scene/hardware_smoke.py --head "$(git rev-parse HEAD)" \
  --prefix "$PWD/zig-out/native-hardware" --supervised --xwayland-gl \
  --card /dev/dri/card1 --duration 120 --cursor-transition-trace
```

Use the actual display card and the already-qualified prefix. In that
private desktop, select 125% scale (restore the original afterward if
using an installed session), launch Clock, move the cursor to the titlebar
away from its controls and resize edge, and let it settle. Click without
moving. Note whether a flash occurs at press, release, or both. Wait a
second, then repeat twice. A separate control on the desktop or the window
body is useful. Do not lock or suspend the test session. The test exits
automatically.

Extract the receipt from the test's retained private session.log, or from
the installed session's log for a regular login:

```sh
grep -E '^clint-cursor-(trace|diagnostics|frames)' \
  "${XDG_STATE_HOME:-$HOME/.local/state}/rediwm-native/session.log"
```

The sequence orders button, grab begin/end, focus, cursor set/shape/commit,
actual sampled image dimensions and hotspot, GPU
set/move/hide success or failure, primary submit and flip. A high-bit
revision is the compositor arrow; ordinary nonzero revisions identify a
client cursor surface. A null client image is not equivalent to hidden:
`image_ready`, `hidden`, and the output `image` field distinguish the
cases. The GPU `uploaded` field means the SetCursor upload succeeded even
if the subsequent move failed. The GPU BO fields report the owned buffer, not confirmed photons.
The output records front-buffer and request
hardware state separately. `moved_unchanged` identifies a redundant legacy
MoveCursor operation; it alone does not prove flicker. If the receipt
isolates such operations, a later matched run with the existing
`REDIWM_NATIVE_CURSOR_SKIP_UNCHANGED=1` experiment can establish whether
they cause the observed effect. Do not combine the first receipt with new
cursor policy changes.
