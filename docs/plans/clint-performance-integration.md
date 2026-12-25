# Clint experimental performance integration

This is an opt-in combination, not a replacement for the wlroots default.
The merge has two unchanged performance-history parents:

- #765, `98e85a915a0df1eecd625b033e8082fb381e14db`: padded resize.
  Its ancestors include #761 (AMD validation), #760 (window/cursor retention),
  #759 (background retention), #757 (2 ms adaptive-aware guard by default),
  #752 and #750 (ordinary primary damage and RGB proof), #749 (actual sampled
  source lifetime), and the preceding physical native compositor stack,
  including GPU recording, cadence, idle and presentation diagnostics.
- #767, `9b722412a0ae22dc31c8a9e3298007ca39ad75a2`: independent background
  damage repair, based on #760.

The four overlap resolutions retain both experimental paths. Both background
and window histories are independent of ordinary primary repair. The padded
window uses a separate alpha-preserving target and the background proof uses
an off-screen primary slot. Retention never makes the current front writable.
Demotion replaces the complete primary and invalidates the background
histories. No tiled or SHM upload optimization is part of this merge.

The build source pin from merged #756
(`e804d415f6f7e7ac99d185c561cc512f82196087`, two files) is applied unchanged:
the official wlroots 0.20.2 release file and SHA256 replace a nondeterministic
GitLab generated archive. This is not a wlroots version upgrade.

## Qualification

Use the exact revision, build and fixture receipt:

```sh
make -C tests/native_scene resize-fixture
python3 tests/native_scene/qualification_batch.py --head "$(git rev-parse HEAD)" --optimize ReleaseSafe --prefix "$PWD/zig-out/native-hardware-move-latency" --only build
```

From a spare VT, as the normal user, with an explicitly selected display card:

```sh
python3 tests/native_scene/hardware_clint_matrix.py --head "$(git rev-parse HEAD)" --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1
```

The matrix runs all named lanes, preserving the original child-run exit
criteria. Repeat `--only` for selected lanes: idle, resize, padded, layers,
drag, record. Use `--driver-trace` only to collect exact AMD check timings;
otherwise the padded comparison labels elapsed ioctl measurements separately.
The integration drag comparison uses a matched ordinary primary, immediate
overlay, and adaptive-aware overlay with ordinary repair and layer reuse.
This measures the whole combined profile, not the isolated benefit of each
flag. The padded A/B enables the combined repair flags on both variants.
Separate background and ordinary-primary proofs compare RGB against complete
redraws outside timed GPU measurements. No manual dragging is required.

Earlier physical results are evidence only for their original pinned
commits, not for this merge. Do not infer zero display-to-photon latency or
zero missed targets from raw sequence gaps. Physical output, capture and GPU
results remain hardware-specific. The new cumulative revision requires full
build, matrix and CI results; general compositor parity, explicit-sync
physical stress, multi-output, HDR, Vulkan and production activation remain
separate gates.
