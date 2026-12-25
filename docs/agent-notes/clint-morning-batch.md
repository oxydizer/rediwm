# Clint morning integration qualification

One private executable build, one sequential hardware batch. This is an
opt-in qualification branch, not a change to the installed session or the
stable 0.4.3 package. The new policies and buffer modes are experiments,
not automatically enabled production defaults.

## Provenance

* `4d91f01f4c4cafc6ec0e61517f09d519ff8844a6` (#772) is the cumulative
  #769 implementation and physical causal trace. All six #769 physical gates
  passed on the same revision, including the strict idle-only rerun.
* `4d625efdf4624b6424e368557bae1e515684b34d` (#770) is explicit primary
  scanout; actual tiled presentation and both-slot linear reference passed.
* `e5d1328ee555b67fbeddfa329a2b07339c5ebcef` (#771) measured actual immutable
  GPU-copy partial upload and exact source/destination pixels. CPU upload
  decreased, but timed GPU and CPU work was neutral. Retain its opt-in switch.
* `03d4881783377cc0891b27a936ce9c04b8c9c4d8` (#773) adds the conservative
  independent writer reserve floor. It does not accelerate ambiguous
  predictions or change target sequence accounting. Physical policy A/B is
  not yet qualified.
* `eac3af3cccc32ffd2926681c2b7e2f41c2f2cac3` (#774) adds the actual
  ARGB overlay modifier experiment with an explicitly linear background.
  It compares complete premultiplied ARGB and zero padding against linear
  storage, including actual translucent and transparent fixture pixels.
* `c6edc8b7737b672c0edade1e29c9a84cb749dd40` (#775) adds bounded, context-owned
  retired texture storage with a zero-timeout completion fence and exact
  recent damage ancestry; fallback remains full upload. The small fixture
  changes one 16×16 patch per revision and alternate patches require a
  larger bounding union for two-revision-old storage.
* `fa3cc04b1caffd385cac92856e651b39fcbd40cd` (#776) brings the native
  desktop icon Properties executor into Clint. Its focused qualification
  runs through the actual native desktop Properties build target.

Merge conflicts retained both existing padded-plane and new modifier proofs,
separate fallback/accounting flags, and the shared fixture's independent
alpha and SHM modes. Both exports for full transparent padding use the same
renderer implementation; no tiled BO is mapped as assumed linear storage.
The old `gles_window_overlay_padded` ABI remains intact. No Settings process
implementation is included; Claude owns that separate workstream.

## Running the batch

Fetch and detach at the exact 40-character morning branch SHA from its draft
PR. Build the fixture and private ReleaseSafe prefix before switching to a
spare local VT; the active graphical login remains undisturbed. Use one
prefix to avoid retaining multiple large build outputs.

```sh
make -C tests/native_scene resize-fixture
python3 tests/native_scene/qualification_batch.py --head "$HEAD" \
  --optimize ReleaseSafe --prefix "$PWD/zig-out/native-hardware-move-latency" \
  --only build --only desktop-properties
```

Run the desktop parity qualification separately at build time, before any
physical benchmark. On the spare VT, after the build and fixture succeed:

```sh
python3 tests/native_scene/hardware_clint_morning.py --head "$HEAD" \
  --prefix "$PWD/zig-out/native-hardware-move-latency" --card /dev/dri/card1
```

The runner checks the private build stamp and HEAD, runs each child serially,
prints each child exit status, retains the existing private session logs, and
writes each child transcript plus a timestamped `summary.tsv`. A nonzero child exit remains a nonzero
batch result even when later tests pass. Repeat `--only idle`, `--only
schedule`, `--only primary`, `--only overlay`, `--only shm`, `--only padded`,
`--only combined`, `--only layers`, or `--only record` to rerun individual
lanes. `--driver-trace` opts into the existing tracefs lane; the default
padded comparison labels ioctl timings as ioctl-only, not driver evidence.

Use the strict quiet test unchanged. Writer-floor compares three identical
request sweeps and retains the zero classified late/early/abandoned goal.
Primary and overlay modifier A/Bs use independent untimed pixel proofs.
SHM retirement compares small/full baselines, optimized modes and the older
texture proof; one separate small GPU-copy receipt tests the prior route.
The combined proof enables tiled ARGB capacity plus qualified ordinary and
independent layer repair; it keeps the background primary explicitly linear.
The new primary and overlay experiments intentionally do not run with both
explicit modifiers in one session. The retirement fixture is deliberately
isolated from resize/overlay timing. These guards are not relaxed merely to
show a simultaneous all-on result. The two old layer comparison controls were
already measured; rerun optimized coverage and dynamic-background pixel proof
on the cumulative executable instead. The capture run checks DMA-BUF/grid
cadence with the existing motion and fence accounting.

Compare GPU elapsed-pass times, compositor CPU time, and upload/copy byte
counters independently. Do not infer power, GPU utilization, or gaming
input-to-photon latency from these results. A diagnostic `PASS` is not a
performance gain; physical proof and all new timing results remain pending
until the exact combined revision has run on hardware.
