# Actual overlay modifier A/B

This opt-in experiment is independent of the primary tiling experiment.
It uses one upright SDR managed private head and the capacity resize
fixture. Both arms retain an explicitly LINEAR XRGB8888 background; only
the actual ARGB8888 promoted window BO changes layout. The production
implicit/linear allocation policy and ordinary clipped-padding renderer
do not change.

The selected modifier must be one exact known non-DCC AMD layout offered by
the selected overlay plane's IN_FORMATS blob and the renderer's regular
(non-external-only) EGL import formats. Every allocated BO must match the
specified format, extent and modifier; AddFB2WithModifiers, DMA-BUF export
and render-target import must succeed. The real overlay entry still uses
atomic TEST_ONLY; every later actual atomic request is validated by KMS.
Cursor and primary planes are unchanged. Actual callback accounting and
separate sampled per-slot FB/source/destination readbacks confirm the
committed 1:1 crop. They cannot prove optical monitor output.

No active overlay BO changes ownership until its normal completion or
demotion receipt. On allocation or capability refusal, allocate explicit
LINEAR instead. On render or atomic refusal, leave the normal demotion
path in charge of retirement; future writable allocations use LINEAR.
Any fallback or mixed layout fails tiled qualification.

Both timed arms use the same native Wayland ARGB fixture, with opaque,
translucent premultiplied and fully transparent patches. For this experiment
both layouts clear all backing pixels to transparent black before drawing
at the unscaled logical crop. Normal capacity has two bounded proof samples;
their GL rendering is classified as proof, not window-pass time.
A separate untimed run samples both alternating slots, rendering a
full exact LINEAR reference and reading the actual full tiled target via
GLES. It compares every cropped ARGB component and checks premultiplication,
nonempty content and zero padding outside the crop, including after shrink.
No tiled GBM CPU map is required.

Run from a spare local VT after ReleaseSafe build and the pinned resize
fixture:

```sh
python3 tests/native_scene/hardware_overlay_modifier.py --head <revision> --prefix "$PWD/zig-out/native-hardware-overlay-tiled" --card /dev/dri/card1
```

Three automatic complex runs each perform 720 real resize requests at
59 Hz (~12.2 seconds active, 45-second hard bound): LINEAR timed, selected
tiled timed, tiled exact ARGB proof. Report complete CPU/GPU pass times,
actual KMS target and presentation counts, both-slot readbacks and proof
coverage; no performance claim until the physical run passes.
Use `--reverse` to reverse timed A/B order or
`--modifier 0x0200000000000901` for the second preflighted layout (initial
candidate `0x0200000000401901`). No compression or default activation.
