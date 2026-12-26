# Actual primary modifier A/B

This experiment is opt-in and uses only the managed single-head private
SDR, untransformed hardware resize fixture. Production defaults and overlay
allocations do not change. The explicit LINEAR control uses the same damage
repair, scene and workload as the tiled run.

Both sessions first use explicit LINEAR. The tiled session finds the active
primary, checks the exact DRM format/modifier and non-external-only EGL
intersection, allocates two exact tiled BOs, exports/imports them, registers
framebuffers and reads back the GPU-written known RGB pattern on both.
Each framebuffer must pass atomic TEST_ONLY. It renders the normal scene
into the new front and makes a synchronous primary-only atomic commit
without ALLOW_MODESET. The cursor and other planes remain in place. The
old linear pair stays resident until scanout stops. If preparation or the
actual commit fails, the linear control remains active and the experiment
reports failure. A later failed GPU render or flip can retry using the old
linear pair while retaining the still-active tiled pair until shutdown.
The harness refuses to qualify a fallback as tiled.

The actual frame completion counters account for both owned slots and sample
their current CRTC framebuffer IDs. Matching framebuffer ID binds that
presentation to the previously registered exact GBM layout. This is not
an optical proof of monitor output. A separate proof run samples each
partial tiled slot and compares its RGB pixels against a full redraw into
the corresponding private LINEAR slot. Proof readbacks and extra rendering
are deliberately excluded from the timed A/B.

Run from a spare local VT after building the pinned ReleaseSafe revision
and its resize fixture:

```sh
python3 tests/native_scene/hardware_primary_modifier.py --head <revision> --prefix "$PWD/zig-out/native-hardware-tiled-actual" --card /dev/dri/card1
```

This runs three isolated 720-request (12.2 s active) sessions: LINEAR timed,
one explicitly selected tiled modifier timed, and tiled RGB proof. The
45-second hard deadline is only a safety bound. Use `--reverse` for the
reverse timing order and `--modifier 0x0200000000000901` to try the other
physically preflighted AMD layout. The first modifier is
`0x0200000000401901`. A timing comparison requires complete GPU elapsed
query accounting and identical geometry and matched client work.
Report the KMS target outcomes, unclassified events, primary GPU times,
CPU seconds and repair area. No latency or performance win is assumed.

The tiled experiment retains two additional linear BOs for safe fallback
and the independent pixel reference. No compression, overlay tiling,
HDR, output rotation, multi-output or default activation is qualified.
