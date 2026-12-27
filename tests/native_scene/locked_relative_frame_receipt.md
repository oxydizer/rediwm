# Locked relative-pointer frame regression: real clients

The test uses a private in-process Wayland server and two client connections
on socketpairs. The actual native pointer and constraint implementation is
linked. Unrelated compositor services are minimal fixtures. There is no
hardware input, live compositor session, renderer, Wine process, game or
credential. The fixture sends 70 synthetic relative samples of known values
through the managed seat, observes actual relative and frame events, and
models the 64-entry Win32u raw coalescer solely to illustrate the delivery
consequence. It does not claim a Wine or Warframe runtime result.

Run:

```sh
make -C src/native -j1 test-locked-relative-frame ZIG_FLAGS=-ODebug
make -C src/native -j1 test-locked-relative-frame ZIG_FLAGS=-OReleaseSafe
make -C src/native -j1 test-pointer ZIG_FLAGS=-ODebug
make -C src/native -j1 test-pointer ZIG_FLAGS=-OReleaseSafe
```

For a red-before-green receipt, copy only the new C fixture and this
Makefile target into an isolated checkout of the original implementation.
The linked pointer regression can also be copied independently.

## Source evidence

Classic uses wlroots' per-libinput-event pointer frame even when the
constraint rejects absolute motion. The focus-scoped default pointer grab
in wlroots 0.20.0 sends version-checked frames to the focused client's
pointer resources. The original Clint direct path sent the relative event
but returned before absolute motion and its associated frame on a lock.

Wine 11.23's Wayland pointer frame callback flushes its accumulated Win32
mouse motion. The relative callback supplies raw and accelerated deltas;
Win32u accumulates them until a frame or another flush condition. The fixed
raw array has capacity 64. This provides a concrete explanation for
discrete motion bursts without oversized individual relative deltas.

Relevant source:
- [wlroots libinput pointer](https://gitlab.freedesktop.org/wlroots/wlroots/-/blob/0.20.0/backend/libinput/pointer.c)
- [wlroots seat pointer frame](https://gitlab.freedesktop.org/wlroots/wlroots/-/blob/0.20.0/types/seat/wlr_seat_pointer.c)
- [Wine Wayland pointer](https://github.com/wine-mirror/wine/blob/wine-11.23/dlls/winewayland.drv/wayland_pointer.c)
- [Wine Win32u motion accumulation](https://github.com/wine-mirror/wine/blob/wine-11.23/dlls/win32u/input.c)
- [Wine raw mouse structure](https://github.com/wine-mirror/wine/blob/wine-11.23/include/ntuser.h)

## Recorded isolated receipt

Original fifth source:
`236f988a57df291784f610218fd53ecd7f80d628`.

Qualified implementation and linked regression:
`0e6fb8d201d7b17136de5e50bfdcd16701a1e203`
(tree `5c38257e1e4fd1634f30675e68132a93bd3c8bd6`).

SDK: Zig 0.17.0, Wayland headers/scanner 1.23.1, Pixman headers 0.44.0,
wayland-protocols `18c75ca1ac8eb1aaa5f9ef0bb0ceaf01bf4fec95`.

Original source, Debug native pointer object, same fixture, exit 2:

```text
locked relative=70 frame=0 absolute=0 max_batch=64 pending=6 flushes=1 foreign=0
RED relative stream lacks wl_pointer.frame; Wine-style batching reaches 64
```

Candidate source, ReleaseSafe native pointer object, same fixture, exit 0:

```text
locked relative=70 frame=70 absolute=0 max_batch=1 pending=0 flushes=70 foreign=0
PASS locked relative/frame pairs, unchanged deltas, no absolute motion, foreign client untouched, no extra frame on unlock
```

The linked pointer suite on the original source plus the expanded regression
failed only at the expected event-count assertion (line 331). Candidate
Debug and ReleaseSafe passed 4/4 each, including the existing recorded
nested/local replay, exact full timestamp and 24.8 wire values, recipient
version/identity and release scope. A real Wine/Warframe acceptance check on
the user's patched session remains necessary. The unit and protocol
evidence do not assert a physical input latency measurement.
