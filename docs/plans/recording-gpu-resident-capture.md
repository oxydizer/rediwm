# GPU-resident screen recording capture (Batch C)

Status: C1 (measurement, instrumentation and feasibility) complete,
2026-12-12. Branch `feat/recording-gpu-resident-capture`, based on master
`e8e991a8` (PR #255 merged: HDR capture compatibility plus VA-API/NVENC
encoding, physically qualified on AMD, Intel and NVIDIA per
oxydizer/rediwm#255 issuecomment 7640982027). MOD-0047 cleared the
recorder-local C2a.3–C2a.5 implementation and qualification on this
branch. The owner accepted C2a and the reported AMD qualification for
opt-in release, with the [exceptions below](#c2a-owner-release-decision).
C2a activation requires `REDIWM_RECORDER_GPU_CAPTURE=1`. Intel VAAPI
qualification remains outstanding.

C1 changed no production code: the recorder, compositor, player and
wlroots bindings are byte-identical to master. Everything new lives in
noninstalled measurement fixtures under `tests/` and in this document.

## Authorization boundaries (C1)

Authorized: measurement instrumentation, isolated feasibility prototypes,
source-level investigation. Not authorized: production GPU-resident
capture activation; shared player, compositor or wlroots changes without
separate coordination; merge authority. The four-buffer pool limit,
nonblocking backpressure and independent capture/encoder fallback paths
are sponsor-mandated design invariants every C2 batch must preserve.

## Target architecture and motivation

Batch B removed encoding from the CPU; capture stayed SHM: the compositor
reads its swapchain back into the recorder's `wl_shm` buffer, and the
recorder converts RGB to NV12 in software before uploading it to the
encoder's device. The measured cost of that detour (all numbers below,
RX 6700 XT, Mesa 26.3.2, FFmpeg n9.1) is dominated by CPU work that
exists only because the pixels leave the GPU:

| Frame cost at 720p, today | Median | Where it runs |
| --- | --- | --- |
| wlroots SHM copy (readback included) | 520 µs | compositor main loop, synchronous, `glFinish` stall |
| sws RGB→NV12 conversion | 1521 µs | recorder |
| VAAPI upload (`av_hwframe_transfer_data`) | 135 µs | recorder |

The C2 target keeps pixels GPU-resident end to end: the recorder
allocates its capture buffers as DMA-BUFs on the device wlroots names,
the compositor blits into them (GPU→GPU, damage-limited, no readback),
the recorder imports them zero-copy into the encoder's device, converts
RGB→NV12 with the encoder device's video processor, and encodes from the
same surfaces. The C1 prototype measured that path at 226 µs/frame
GPU (38 µs submit + 188 µs sync, 720p) with the colorimetry exactly
matching the software path's BT.709 limited reference.

## Design invariants (C2 must preserve all three)

* **Four-buffer pool limit.** The recorder today holds one SHM buffer
  with one request in flight (`src/recorder/capture.zig`); the C2 capture
  pool — DMA-BUFs allocated by the recorder on the compositor-named
  device — is capped at four buffers, bounding GPU memory and matching
  the sponsor's limit. The encoder's NV12 pool stays as Batch B set it
  (8 surfaces, cheap).
* **Nonblocking backpressure.** The compositor's copy already runs on its
  own commit path and never waits for the recorder; the recorder must
  keep the same contract from its side: it requests a frame only when a
  pool buffer is free (at its 33 ms ceiling, exactly today's shape —
  `request` is skipped when the single buffer is busy), and never blocks
  on the encoder inside capture delivery. A stalled encoder may cost
  frames, never compositor responsiveness.
* **Independent capture/encoder fallback.** Capture transport (DMA-BUF
  vs SHM) and encoder backend (VAAPI vs NVENC vs software) fail and fall
  back independently, each naming its reason in the log:

  | Capture | VAAPI | NVENC | Software |
  | --- | --- | --- | --- |
  | DMA-BUF import ok | zero-copy import + VPP (C2a) | CUARRAY bridge (C2b) | `av_hwframe_transfer_data` download |
  | DMA-BUF import fails | SHM capture + sws + upload (today's B2 path, byte-identical) | SHM capture + CPU frames (today's B2 path) | SHM capture (today's path) |

  A capture falling back to SHM must not demote a working hardware
  encoder, and an encoder falling back to software must not demote a
  working DMA-BUF capture (the software encoder consumes VAAPI surfaces
  through the hwframes download path, which the C1 prototype's device
  wrap already exercises in the opposite direction).

## Reconciliation with current master (`e8e991a8`)

* PR #255 (302fc6ee) merged the Batch A/B work: 10-bit SHM capture
  formats with the compositor's tone-mapped SDR encode, backend
  selection VAAPI → NVENC → software at encoder init with named probe
  failures, CQP 23 / GOP 60 / no B-frames / BT.709 limited tags on every
  backend.
* `a793fdae` added packed 24-bit SHM capture from NVIDIA GLES (`bgr888`/
  `rgb888`): the recorder's format table now covers the 8-bit, packed
  24-bit and packed 10-bit SHM formats a real renderer can negotiate.
  A DMA-BUF negotiation supersedes none of this — SHM stays the
  fallback — but C2's format choice must reproduce the same coverage
  through the `dmabuf_format` lists (see below: wlroots always offers
  XRGB8888/ARGB8888 there).
* `f1071488` made hybrid VA-API/NVENC fallback deterministic and
  per-node logged; C2 keeps that probe structure and adds capture-transport
  probes with the same named-reason discipline.
* `bdfaa946`, `91c2e807`, `caeb49f0` fenced client buffer reads, validated
  Vulkan DMA-BUF backing/sync-file capability and exercised Vulkan
  DMA-BUF scanout and capture in the display probe: the codebase already
  treats DMA-BUF synchronization as a first-class concern on the output
  path; C2 extends the discipline to the capture path, recorder-side.
* `docs/plans/capture-lifecycle.md` owns the compositor's capture
  sources. C2's recorder work is entirely client-side of the
  ext-image-copy-capture protocol and writes no compositor code, so the
  two plans do not overlap in written scope; that plan's "existing
  SHM/DMA-BUF cases" row stays authoritative for the source side.

## C1 instrumentation (all noninstalled, all committed)

| Fixture | Loads into | Measures |
| --- | --- | --- |
| `tests/recorder_timings.c` | recorder (LD_PRELOAD) | per-frame `sws_scale`, `av_hwframe_get_buffer`, `av_hwframe_transfer_data`, `avcodec_send_frame`, `avcodec_receive_packet` |
| `tests/capture_copy_timings.c` | compositor (LD_PRELOAD) | `wlr_ext_image_copy_capture_frame_v1_copy_buffer` and the `wlr_texture_read_pixels` readback inside it |
| `tests/recorder_frame_costs.c` | standalone | isolated copy/conversion/upload costs, deterministic content, any size and negotiated format |
| `tests/recorder_dmabuf_vaapi.c` | standalone | the full C2 VAAPI pipeline: GBM → VAAPI import → VPP → `h264_vaapi`, both negotiated format classes (8-bit `xrgb8888`, packed 10-bit `x2rgb10`), with a colour check |
| `tests/recorder_dmabuf_sync.c` | standalone, two processes | the implicit-synchronization contract: an exec'd EGL writer against this process's VAAPI reader over a shared two-buffer ring |

Drivers, in `tests/recording.py`: `--timings` (in-situ decomposition of a real headless recording at the ~29 Hz constant-damage load, with
delivery rate and compositor occupancy), `--frame-costs` (the isolated sweep at 720p/1080p/1440p and the three negotiated SHM format
classes), `--dmabuf-vaapi` (the feasibility prototype per render node and format; a wrong converted colour fails, a node without the
capability skips), `--dmabuf-sync` (the bidirectional synchronization probe; torn frames on a capable node fail), `--dmabuf-blit` (the
compositor's DMA-BUF blit cost under the same harness, renderer and size as `--timings`).

## Closure report: SHM vs GPU-resident at identical workloads

All numbers 2026-12-12, one machine (RX 6700 XT, Mesa 26.3.2, FFmpeg
n9.1, kernel 7.3.8-zen), ReleaseSafe recorder binaries, committed
procedures. "SHM" is today's recorder; "GPU-resident" is the C2 path
measured with the C1 fixtures at the same resolutions, the same
negotiated format classes and the same frame budget. Every row reports
median / p95 / p99.

In-situ, 1280×720, constant-damage load for 12 s, VAAPI H.264 on
`/dev/dri/renderD128` (345 frames delivered, **28.7 fps** at the 33 ms
request ceiling):

| Stage | Class | Median | p95 | p99 | Process |
| --- | --- | --- | --- | --- | --- |
| capture copy, whole (SHM readback path) | CPU-blocking + GPU drain | 520 µs | 721 µs | 808 µs | compositor main loop |
| — of which GL readback (`glFinish` + `glReadPixels`) | synchronization wait + DMA | 509 µs | 707 µs | 874 µs | compositor main loop |
| capture copy, DMA-BUF destination (`--dmabuf-blit`, same harness/size/renderer) | GPU-async submit | 124 µs | 209 µs | 209 µs | compositor main loop |
| conversion (`sws_scale` BGRA→NV12) | CPU execution | 1521 µs | 2245 µs | 3151 µs | recorder |
| upload (`av_hwframe_transfer_data`) | CPU execution + driver submit | 135 µs | 231 µs | 336 µs | recorder |
| encode handoff (`avcodec_send_frame`) | CPU execution | 62 µs | 126 µs | 548 µs | recorder |

**Compositor main-loop occupancy**: 520 µs median per captured frame
(1.56% of a 33.3 ms frame budget) for SHM, of which the readback is a
full GPU pipeline drain; 124 µs for the DMA-BUF blit, submit-only, with
**zero readback samples** — the blit never touches CPU pixels. **Frame
delivery**: 28.7 fps on the SHM path at the recorder's own ceiling;
the C2 gate (below) requires the GPU-resident path to hold ≥ 95% of
the SHM delivery count under the same load.

Isolated, `tests/recording.py --frame-costs`, SHM stages (300
iterations each, medians / p95 / p99):

| Size | Format | Copy | Conversion | Upload |
| --- | --- | --- | --- | --- |
| 1280×720 | bgra (SDR `xrgb8888`) | 85 / 132 / 293 | 1375 / 1749 / 1919 | 98 / 130 / 267 |
| 1280×720 | x2rgb10 (HDR packed) | 95 / 142 / 179 | 1786 / 1974 / 2609 | 102 / 133 / 153 |
| 1280×720 | rgb24 (NVIDIA GLES `bgr888`) | 66 / 99 / 192 | 1824 / 2169 / 2327 | 99 / 129 / 183 |
| 1920×1080 | bgra | 254 / 483 / 541 | 3082 / 3368 / 3576 | 194 / 234 / 299 |
| 2560×1440 | bgra | 840 / 1285 / 1574 | 5551 / 5825 / 6270 | 335 / 431 / 485 |

(The in-situ conversion runs ~10% above the isolated one — real content
and a live machine; both procedures are committed and repeatable.)

GPU-resident path, `tests/recording.py --dmabuf-vaapi`, same machine,
node and sizes, format classes identical to the SHM rows:

| Step | Class | 720p xrgb8888 | 720p x2rgb10 | 1080p xrgb8888 | 1440p xrgb8888 |
| --- | --- | --- | --- | --- | --- |
| DMA-BUF import (PRIME 2, modifier-aware) | one-time, per pool buffer | 17 µs | 16 µs | 17 µs | 19 µs |
| VPP submit (`vaEndPicture`) | CPU execution, async | 38 / 108 / 4982 | 36 / 62 / 5032 | 38 / 58 | 39 / 67 |
| VPP sync (`vaSyncSurface`) | GPU execution + wait | 188 / 215 / 366 | 189 / 209 / 523 | 349 | 408 |
| Colour check (BT.709 limited red) | exactness | Y 63 / U 102 / V 240 | Y 62 / U 102 / V 239 | Y 63 / U 102 / V 240 | Y 63 / U 102 / V 240 |

Native-modifier (driver-tiled) buffers import alongside linear ones
(5–6 µs), the packed 10-bit format imports through
`VA_FOURCC_X2R10G10B10`, and `h264_vaapi` encoded every case from the
imported surfaces with `ffprobe`-readable output. The submit p99 spikes
are scheduler artifacts of the standalone probe (one submit every ~3 ms
against an otherwise idle queue), not pipeline cost; the medians are the
planning numbers.

**Classification summary.** What C2 removes per frame at 1080p: ~254 µs
CPU copy (isolated; in-situ readback path 520+ µs of blocked compositor
loop including the GPU drain), ~3082 µs CPU conversion, ~194 µs upload —
about 3.5 ms of CPU work — and replaces it with ~38 µs CPU submit plus
~349 µs of asynchronous GPU work that the encoder queue overlaps, plus a
124 µs compositor blit instead of a 520+ µs blocking readback. The
compositor main loop loses the `glFinish` pipeline drain entirely.

### Implicit synchronization, both directions (measured)

`tests/recorder_dmabuf_sync.c` models the C2 contract across processes:
an **exec'd EGL writer** (the compositor's mechanism — `eglCreateImage`
from the DMA-BUF, FBO, `glClear`, no `glFinish`) clears alternating solid
red/blue frames into a shared two-buffer ring and signals readiness as
ordering only; a **VAAPI reader** (the recorder's consume step, separate
process, own `VADisplay`) imports the same DMA-BUFs, converts with
random 0–3 ms consumer lag, and scans every converted frame for torn
content. Phase 1 is the control (writer `glFinish` before signaling).

| Phase | Frames | Torn | Verdict |
| --- | --- | --- | --- |
| control (writer-side completion) | 100 | 0 | probe sane, stream live (both colours seen) |
| implicit (no fences anywhere) | 400 | 0 | **implicit `dma_resv` held in both directions** |

This verifies, on the C2 hardware stack, both hazards the sponsor
named: compositor write completion before encoder consumption, and
consumer completion before the writer reuses the buffer (the free
running writer overwrote both slots while the lagging reader consumed).
`src/platform/dmabuf_sync.h` (`DMA_BUF_SYNC` ioctls) stays the recorded
remedy if a different driver combination ever tears — `--dmabuf-sync`
fails loudly rather than passing silently — and linux-drm-syncobj
remains the coordinated long-term answer.

Two fixture-construction findings worth recording: forking a process
that holds live Mesa state deadlocks the child's first GPU submit (the
writer must be exec'd, as real compositor and recorder processes are),
and Mesa's `eglCreateImage` for `EGL_LINUX_DMA_BUF_EXT` requires a NULL
`buffer` argument (the fd travels in the attrib list) — a plain
`EGL_BAD_PARAMETER` otherwise.

## DMA-BUF investigation (wlroots 0.20.2, source-verified)

All citations are the 0.20.2 tag; wlroots headers are the installed
`/usr/include/wlroots-0.20`.

* **Format negotiation.** An output source's constraints derive from the
  swapchain
  (`wlr_ext_image_capture_source_v1_set_constraints_from_swapchain`,
  `types/ext_image_capture_source_v1/base.c`): exactly one SHM format
  (the swapchain buffer's preferred read format — the Batch A root
  cause), but for DMA-BUF the swapchain's own format *plus* explicit
  `DRM_FORMAT_ARGB8888`/`DRM_FORMAT_XRGB8888` fallbacks ("Not all clients
  support fancy formats", base.c) with their full modifier lists. The
  `dmabuf_device` event names the `dev_t` of the renderer's DRM render
  node. A C2 recorder negotiates exactly like `tests/capture_client.c`
  already does: resolve the device through sysfs, allocate on it, import.
* **Buffer ownership.** The client allocates and owns the capture
  buffers (`wl_shm` or `zwp_linux_dmabuf_v1`); wlroots locks the
  attached resource (`wlr_buffer_try_from_resource`,
  `types/buffer/resource.c`) and copies into it. The recorder-side pool
  therefore never needs compositor cooperation to exist.
* **Copy paths.** SHM destination: texture import + `wlr_texture_read_pixels`
  — on GLES2 a synchronous `glFinish()` + `glReadPixels` full-frame copy
  that ignores damage (wlroots' own TODOs in `copy_shm`), running
  inside the output commit handler on the compositor main loop. DMA-BUF
  destination: `wlr_renderer_begin_buffer_pass` + texture blit,
  damage-limited via the clip, GL command submission only
  (`copy_dmabuf`). This asymmetry — blocking full readback vs a cheap
  damage-limited blit — is the entire performance case for C2.
* **GPU synchronization.** wlroots 0.20.2 attaches **no fences** in the
  capture path in either direction: buffer lock/unlock is pure
  refcounting, the render pass is submitted with no timeline, and the
  protocol's frame events carry no fence objects; `ready` is event
  ordering only. Correct cross-process consumption relies on implicit
  `dma_resv` fencing done by the drivers. **C1 verified that contract in
  both directions on the C2 hardware stack** (the closure-report
  synchronization table: an exec'd EGL writer against a VAAPI reader,
  400 frames, zero torn), so C2a proceeds with implicit sync as the
  default and a re-run of `--dmabuf-sync` per driver combination as a
  qualification step; `src/platform/dmabuf_sync.h` (`DMA_BUF_SYNC`
  ioctl) is the recorded remedy if a combination ever tears — the probe
  fails loudly rather than passing silently — and linux-drm-syncobj is
  the coordinated long-term answer.
* **Damage.** DMA-BUF destination copies are clipped to the union of
  client-declared and source damage; the recorder keeps declaring
  full-buffer damage (it encodes whole frames), so each C2 frame is one
  full blit — still no readback.
* **Failure reasons.** `buffer_constraints` (size mismatch, or no
  DMA-BUF/SHM formats offered), `stopped`, `unknown`; all already mapped
  to named recorder errors since Batch A.
* **HDR outputs need no compositor change for C2.** `src/capture_sdr.c`'s
  wrapped source serves a DMA-BUF destination from the existing 8-bit
  SDR encode (`wrapped_copy_frame` calls `sdr_for(output, deep=false)`
  when the attached buffer is not deep SHM, then
  `wlr_ext_image_copy_capture_frame_v1_copy_buffer` blits that encode
  into the client's DMA-BUF). The C2 recorder accepts the offered
  XRGB8888/ARGB8888 DMA-BUF fallbacks on HDR outputs and records the
  tone-mapped SDR picture, exactly as SHM capture does today.

## Backend-specific import feasibility

| Backend | Verdict | Evidence |
| --- | --- | --- |
| VAAPI (AMD, Intel) | **Viable and prototyped** — `tests/recorder_dmabuf_vaapi.c` runs the whole chain on the RX 6700 XT: import 17–23 µs one-time, VPP colour-exact, `h264_vaapi` encodes from imported surfaces. Intel uses the same PRIME import and VPP entrypoints its qualified Batch B encode uses. | prototype, source |
| NVENC via CUDA | **Viable via a custom EGL bridge (Route C); FFmpeg-only variant as secondary** — see below. | source/symbol level; no NVIDIA driver on this machine |
| Cross-vendor (compositor GPU ≠ encoder GPU) | **Not viable** — NVIDIA's kernel driver refuses foreign DMA-BUFs (open-gpu-kernel-modules issues #175/#1037, Feb 2026), and no cross-vendor kernel import exists elsewhere either. C2 binds capture allocation to the compositor-named device and selects an encoder on that same device; a hybrid machine whose encoder GPU differs falls back to the B2 SHM path. | web-reported, multiple sources |

### CUDA DMA-BUF import for NVENC (Route analysis)

All claims about the installed FFmpeg are symbol/header-verified on this
machine (`nm`/header reads of n9.1); upstream claims are source-verified
against FFmpeg's git; driver claims are web-reported with citations and
remain hardware-gated.

* **Route A — VAAPI→CUDA: dead.** FFmpeg has no VAAPI↔CUDA device
  derivation or frames map (`hwcontext_cuda.c` derives from Vulkan
  only), and `nvidia-vaapi-driver` exposes decode-only entrypoints
  (confirmed again in the wild, niri #2889) — Batch B's assumption
  holds.
* **Route B — FFmpeg Vulkan hwcontext, dmabuf→Vulkan→CUDA: feasible,
  0 CPU / 1 GPU copy.** `vulkan_map_from_drm` imports exactly what a
  linux-dmabuf capture frame carries (fds, strides, offsets, modifier,
  `VK_EXT_image_drm_format_modifier`); FFmpeg 7.1+ ships the
  Vulkan↔CUDA interop (`cuImportExternalMemory`, `cuda@vulkan`
  derivation, present in the installed build's strings), with one
  `cuMemcpy2DAsync` per plane into CUDA frames. Two behaviours cannot
  be verified without NVIDIA hardware: modifier import of compositor
  buffers (RGB/linear reported fine; NV12+tiled partially broken,
  NVIDIA bug #644) and the direct no-blit re-export path. A ~150-line
  pure-FFmpeg probe answers both on the target machine with named
  failures.
* **Route C — EGL bridge, dmabuf→EGLImage→`cuGraphicsEGLRegisterImage`→
  CUarray→`AV_PIX_FMT_CUARRAY`→`h264_nvenc`: the zero-copy candidate
  architecture.** The installed FFmpeg n9.1 accepts CUARRAY frames in
  `h264_nvenc` (encoder help lists `cuarray`; `nvenc.c` registers
  non-pool frames with `hw_frames_ctx` set, ≤64 cached registrations),
  and every step has a shipping precedent: OBS Studio's Wayland capture
  does `cuGraphicsGLRegisterImage`→CUarray→NVENC
  (`plugins/obs-nvenc/nvenc-opengl.c`), Screenray's 2026 Wayland
  capture does dmabuf→EGLImage→CUDA→NVENC, GStreamer accepts GLMemory
  in nvh264enc. Prerequisites: `EGL_EXT_image_dma_buf_import(_modifiers)`
  (advertised and RGB-proven on 620.x drivers), CUDA 13.x (driver
  620.85.02 qualifies). The recorder controls the allocation, so it
  demands the LINEAR modifier and sidesteps the known "CUDA cannot
  register a tiled EGLImage" failure (Screenray blits to linear first
  for the same reason). Costs: a hand-declared EGL + `libcuda` ABI root
  in `src/c/` (dlopen-style, failing cleanly to the next backend with
  a named reason — the `recorder_failpoints.c` discipline), plus the
  fence handshake through `src/platform/dmabuf_sync.h`. This is a
  candidate architecture, **not a demonstrated capability**: before
  any activation, the C2b probe chain must verify on physical NVIDIA
  hardware that (i) the negotiated modifier is importable and
  registrable, (ii) the CUarray ownership stays with the recorder's
  registration while NVENC retains the frame, (iii) encoder retention
  of registered frames behaves as `nvenc.c`'s ≤64 cache promises, and
  (iv) buffer reuse after release never reaches a still-encoding
  CUarray. Every one of those has a named failure in the probe chain.
* **Route D — today's B2 path (system-memory YUV into nvenc): stays the
  fallback.** Already qualified on the RTX 3070 Ti.

No route's NVIDIA success path can be qualified on this machine; the
probe chains fail with named reasons locally (exactly like
`--software-fallback`), and the success paths are explicit hardware
release gates, per the repo's Batch B rule.

## C2 performance acceptance thresholds

Every gate is measured with the committed C1 instrumentation, on the
recording sizes the SHM baseline covers; thresholds are set from the
measured deltas, not aspirations. "Baseline" below is the in-situ SHM
table above; "the same load" is the `--timings` constant-damage driver.

| # | Gate | Procedure | Threshold |
| --- | --- | --- | --- |
| 1 | Compositor copy leaves the readback path | `--timings` capture-copy/readback stages, 1080p | readback stage: **0 samples**; capture-copy p95 ≤ **250 µs** (SHM baseline: 520 µs median at 720p, readback-dominated, scaling ≥ 3× to 1080p; the measured DMA-BUF blit at 720p: 124 µs median, p95 209 µs) |
| 2 | Recorder loses the CPU conversion+upload stages | `--timings` recorder stages, 1080p | conversion and upload stages: **0 samples**; total remaining recorder CPU per frame (VPP submit + encode handoff + dispatch) median ≤ **400 µs** (baseline: 1656 µs conversion+upload at 720p, ~3.3 ms at 1080p) |
| 3 | GPU conversion stays cheap | dmabuf-vaapi VPP statistics, 1080p | submit+sync median ≤ **600 µs** (prototyped: 387 µs) |
| 4 | Frame delivery is not lost | same 12 s constant-damage load, SHM vs DMA-BUF | frame count ≥ **95%** of the SHM run at the same size (SHM delivery measured: 28.7 fps at the 33 ms ceiling) |
| 5 | Colour and quality unchanged | dmabuf-vaapi colour check + decoded frame vs compositor screenshot | BT.709 limited reference within the prototype's tolerances; mean channel difference < **7** (the existing recording suites' tolerance) |
| 6 | Memory bounded | pool accounting | capture pool ≤ **4** DMA-BUFs; recorder peak RSS growth vs SHM baseline ≤ **24 MB** at 1080p |
| 7 | Nonblocking backpressure proven | failpoint-stall one side, `--timings` the other | encoder stalled: compositor capture-copy unchanged, compositor stays responsive (lock test passes during recording); capture stalled: encoder drains and finalizes normally |
| 8 | Independent fallback proven | recorder_failpoints-style injection per path | every cell of the fallback matrix runs, records and publishes, each naming its chosen path in the log; the all-failure cell is byte-identical to today's software+SHM recording |
| 9 | No collateral damage | full suites on both capture paths | `tests/recording.py` (all modes), `tests/capture.py`, `tests/screencast.py` pass unchanged; the PR's diff contains no compositor, player or wlroots changes |

Gates 1–3 re-measure what C1 measured; gates 4–9 protect the invariants.
Physical gates (unchanged from Batch B practice): AMD recording on the
RX 6700 XT desktop, Intel VAAPI, and — for C2b — the NVIDIA machine
(RTX 3070 Ti, driver 620.85.02) with the probe chain's success path.

## Proposed C2 implementation batches

Each batch is a separate branch/PR, keeps the C1 instrumentation
passing, and lands only with owner/MOD authorization (production
activation is explicitly *not* granted by C1).

* **C2a — common DMA-BUF capture ownership, bounded pool,
  synchronization qualification, VA-API adapter.** Recorder-side only:
  capture negotiation takes `dmabuf_device` + `dmabuf_format` when the
  offered formats intersect what the probed VAAPI device imports
  (XRGB8888 linear first, packed 10-bit where offered); a four-buffer
  GBM pool on the named device (the sponsor's limit; today's single
  SHM buffer generalizes to it without changing the request cadence);
  PRIME 2 import once per buffer; VPP RGB→NV12 submit per frame with
  the pool's surfaces feeding `h264_vaapi` unchanged; SHM stays the
  capture fallback with the B2 pipeline byte-identical; software
  encoding consumes VAAPI surfaces through hwframes download.
  Synchronization qualification ships in the batch: `--dmabuf-sync`
  re-run per driver combination, gate 7's stall test, and a torn-frame
  check under concurrent GPU load, with `dmabuf_sync.h` as the
  pre-planned remedy. Adds a minimal `src/c/` libva header root for
  the VPP entrypoint (the prototype's API surface, nothing more).
  Headless qualification in the existing harness (the compositor side
  is already proven by `capture.py`; the recorder side is testable the
  same way), physical AMD + Intel gates. **C2a is independent of C2b**:
  it proceeds, qualifies and can ship on its own schedule; NVIDIA
  adapter feasibility never blocks it.
* **C2b — NVIDIA EGL/CUDA import feasibility and NVENC adapter.** Route C
  is a candidate architecture, not a demonstrated capability: the batch
  *starts* with the eight-step named-reason probe chain (driver → EGL
  device → extensions → linear-modifier allocation → EGLImage import →
  CUDA registration → CUARRAY frames ctx + `h264_nvenc` open →
  one-frame encode, then sustained encode and ring reuse), which on the
  target machine verifies modifier compatibility, CUDA array ownership,
  encoder retention and buffer reuse before any activation is proposed.
  On this machine the chain stops at step one with "no CUDA driver" and
  recording proceeds unchanged — the whole batch stays locally
  qualifiable except its success path, which is the NVIDIA hardware
  gate (RTX 3070 Ti, driver 620.85.02). The `libcuda`/EGL ABI is
  hand-declared and dlopen'd per repo rules. The ~150-line Route B
  (FFmpeg Vulkan interop) probe rides along as the optional secondary,
  run once on the NVIDIA machine to decide whether the smaller
  long-term surface exists.
  Run the isolated Route C fixture with
  [`tests/recording.py --dmabuf-nvenc`](../../TESTING.md#nvidia-dma-buf-feasibility-c2b).
  It writes GPU test patterns into the same type of GBM allocation as the
  recorder, checks whether NVENC releases all four frame leases, and decodes
  the temporary stream to detect stale buffers and channel swaps. It does
  not qualify Wayland capture synchronization, add a runtime backend, or
  change the existing SHM/NVENC route.

* **C2c — cross-device compatibility, independent fallback, resource
  accounting, endurance.** The completion batch: hybrid and
  multi-node matrices (capture device bound to the compositor-named
  node; cross-vendor combinations fall back per the table and never
  zero-copy); the full fallback matrix proven by failure injection
  (gate 8, every cell recording and publishing, the all-failure cell
  byte-identical to today); resource accounting (pool ≤ 4 DMA-BUFs,
  RSS and fd/GEM-handle counts stable across recordings, partial
  initialization clean like B2's); endurance (long recordings at
  1080p60 under constant damage plus concurrent GPU load, memory and
  frame-delivery drift checked against the C1 baselines, lock and
  output-change mid-recording still finalize atomically).

## C1 qualification record (2026-12-12, this machine)

| Check | Result |
| --- | --- |
| `zig build` (Debug), `zig build -Doptimize=ReleaseSafe` | PASS |
| `zig build test` | PASS — 817 passed, 2 skipped, 0 failed |
| `tests/recording.py` (SDR baseline: picker, fractional crop, stop, lock) | PASS |
| `tests/recording.py --hdr-capture` | PASS (10-bit negotiation, SDR picture, transform-change finalize) |
| `tests/recording.py --software-fallback`, `--failpoints` | PASS (unchanged from master; re-run for the record) |
| `tests/recording.py --timings` (new) | PASS — the in-situ SHM baseline above, on ReleaseSafe binaries |
| `tests/recording.py --frame-costs` (new) | PASS — the isolated decomposition above |
| `tests/recording.py --dmabuf-vaapi` (new) | PASS — zero-copy feasibility, both formats, on renderD128 |
| `tests/recording.py --dmabuf-sync` (new) | PASS — implicit synchronization held, both directions, 0 torn of 400 |
| `tests/recording.py --dmabuf-blit` (new) | PASS — compositor blit 124 µs median at 720p, zero readback samples |
| `tests/capture.py` | PASS twice: clean, and with the timing shim interposed into the compositor (22 cases incl. the DMA-BUF monitor session) |
| Production code diff vs master | none — tests and docs only |

The headless machine is the same one that produced Batch B's manual
numbers; every procedure above is committed and re-runnable. The
pre-existing `tests/hdr_linear.py` default-mode failure on clean HEAD
(ALEX-0002) is unrelated to this work and untouched.

## Preservation

Recording selection UI, compositor-controlled capture authorization,
the managed private Wayland connection, lifecycle, taskbar indicator,
lock-triggered termination, atomic publication, the four-buffer pool
limit, nonblocking backpressure and the independent fallback matrix are
untouched by C1 and mandatory for C2. Capture authorization is not
weakened: the recorder still receives exactly the frames the compositor
chose to send, now through the same protocol's DMA-BUF destination.

## C2a implementation

The recorder creates at most four DMA-BUFs using Wayland's asynchronous
import request, which can reject a buffer while leaving the connection
usable for SHM. Each exported plane descriptor is closed after
marshalling. Each capture buffer is imported into VA-API once, and VPP
produces NV12 for the existing encoder pool using BT.709 limited range.
The capture source's implicit fence orders producer writes before VPP
reads. Synchronizing the VPP destination completes the source read
before the recorder returns the capture buffer to the pool.

The recorder keeps the frame's presentation timestamp while requesting
its successor. A change in the GPU session's constraints finalizes the
current clip and retires its pool. When import or conversion fails after
the session has already delivered a DMA-BUF frame, the recorder starts a
fresh SHM session on the same authorized source. This allows a still
screen to produce the first SHM frame immediately. An initialized encoder
stays active through the transport switch. If VPP succeeds but hardware
encoding is unavailable, software can encode a downloaded NV12 frame.

The native test commands are in [TESTING.md](../../TESTING.md).

## C2a native qualification record

ReleaseSafe worktree based on `403c109786522b331f5e450441319f96c1e1f697`,
AMD Radeon RX 6700 XT, Mesa 26.3.2, `/dev/dri/renderD128`. Both Debug
and ReleaseSafe builds passed. `zig build test` reported 817 passed,
2 skipped and 0 failed. The default and opt-in picker and HDR recording
tests passed, as did the software fallback and encoder failure tests
and `tests/capture.py`.

The 1080p measurement used the same 12-second constant-damage workload
for SHM and GPU capture.

| Check | Result |
| --- | --- |
| Compositor readback, recorder RGB conversion and upload | Zero samples on GPU capture |
| Compositor capture-copy p95 | 4,444 µs SHM, 280 µs DMA-BUF in this comparison. DMA-BUF p95 ranged from 70 to 335 µs across three runs. The 250 µs threshold was exceeded. See the owner release decision. |
| Recorder main-thread CPU median | 276 µs per GPU frame, within the 400 µs budget |
| Isolated VPP submit plus sync median | 332 µs for XRGB8888 and 401 µs for XRGB2101010 at 1080p, within the 600 µs budget. The latest in-situ median was 671 µs including the wait for compositor work. |
| Delivery | 307 SHM frames and 351 DMA-BUF frames |
| Recorder peak RSS | 84,924 KiB SHM and 78,928 KiB DMA-BUF |
| Synchronization and endurance | 3,497 frames in 120 seconds. The first and last sampled 15-second windows each delivered 438 frames. Peak 12 open FDs. Sampled RSS ranged from 79,044 to 79,412 KiB. The concurrent implicit sync probe found zero torn frames over 400 frames. |
| Independent fallback and lifetime | `--gpu-capture` passed on AMD. The all-failure and ordinary software SHM cases published byte-identical MP4s with the same fixed one-frame timeline. The pool peaked at four VA imports, with zero live imports and zero exported plane FDs left on exit. A 65 ms injected VPP stall preserved the compositor response, frame timestamps and managed lock finalization. |

`tests/screencast.py` fails the existing child-environment assertion
that expects the nested host-bus diagnostic. This reproduced at
`tests/screencast.py:111` in a clean ReleaseSafe checkout of `403c1097`.
Intel VAAPI qualification remains outstanding.

## C2a five-trial performance investigation

Restartable implementation checkpoint `b98049d1`. ReleaseSafe on the
RX 6700 XT, Mesa 26.3.2, wlroots 0.20.2, GLES2 and renderD128. Each trial
ran three fresh headless sessions at 1920×1080 under the same 12 seconds
of cursor damage. The driver rotated the order of the SHM control and
the two DMA-BUF runs. The inline run emitted the timing line during
capture. The buffered run wrote samples after shutdown. Both used
the same per-phase probes and recorder instrumentation.

| Trial | SHM median / p95 / p99 (µs) | DMA-BUF inline (µs) | DMA-BUF buffered (µs) |
| --- | ---: | ---: | ---: |
| 1 | 1397 / 1643 / 2236 | 81 / 158 / 218 | 131 / 275 / 890 |
| 2 | 1721 / 2598 / 4106 | 138 / 242 / 827 | 143 / 214 / 498 |
| 3 | 1694 / 2685 / 4400 | 117 / 149 / 400 | 124 / 202 / 957 |
| 4 | 1486 / 1767 / 2116 | 92 / 127 / 223 | 91 / 121 / 198 |
| 5 | 1402 / 1698 / 2075 | 86 / 110 / 212 | 85 / 109 / 156 |
| Sample variance of the five run statistics (µs²) | 24,721.5 / 267,298.7 / 1,350,778.8 | 578.7 / 2,599.7 / 69,811.5 | 649.2 / 4,774.7 / 140,643.2 |

All five inline runs cleared 250 µs p95. The first buffered run
reproduced the overrun at 275 µs p95. Its percentile frame had
275.5 µs wall time and 91.4 µs of compositor-thread CPU in the copy.
Render-pass submit accounted for 218.3 µs wall, of which `glFlush()`
accounted for 212.2 µs wall and 33.3 µs CPU. The thread recorded one
voluntary context switch and zero involuntary switches. Across all
inline and buffered GPU frames above 250 µs, 65 of 71 had a voluntary
switch. Median `glFlush()` wall/CPU on those frames was 297/38 µs
inline and 328/38 µs buffered. No GPU copy called `glFinish()` or
read back pixels.

The measured source is wlroots 0.20.2
`types/wlr_ext_image_copy_capture_v1.c:108–132` (`copy_dmabuf`) →
`render/gles2/pass.c:22–75` (`render_pass_submit`), specifically
`glFlush()` on line 60. `types/ext_image_capture_source_v1/output.c:88–91`
sends `ready` after that call returns. The new trace localizes the
reproduced excess to off-CPU time inside compositor-side GL submission.
It does not resolve the Mesa wait below `glFlush()` or retrospectively
attribute the original unprofiled 280 µs result. The data supplies
no recorder-local correction. [wlroots 0.20.2 source archive](https://deb.debian.org/debian/pool/main/w/wlroots/wlroots_0.20.2.orig.tar.bz2)

On the recorder, pooled inline VPP submission took 49 µs median
thread CPU and 104 µs wall. The subsequent `vaSyncSurface()` took
553 µs median wall and 10 µs CPU. This synchronization happens after
capture delivery. Inline compositor logging took 8.8 µs median wall
and 12.2 µs p95, outside the copy's measurement interval. Recorder
logging cost 28 µs median CPU per frame, with 252 µs median total
and 223 µs median after subtracting the timed log writes. The effect
of removing compositor log writes varied by trial, and the overrun
persisted without inline logging. Both capture profiles retain the
same timing calls and context-switch sampling.

The follow-up endurance run passed at 1080p with 3,543 frames in
120 seconds, 442/443 frames in the first/last sampled 15-second
windows, zero torn frames over 400 concurrent probe frames, and 12
peak open FDs. Recorder RSS sampled 78,724–79,112 KiB. Kernel DRM
allocation counters were constant throughout the sampled window.
The main client held 22,872 KiB GTT and 84,640 KiB VRAM. The second
client held 12 KiB VRAM. The prior four-buffer and live-import/FD
exit audits still apply.

## C2a owner release decision

The owner accepted the C2a implementation and the reported AMD
qualification for opt-in release. The original thresholds and all
recorded measurements above remain the qualification record.

| Item | Release disposition |
| --- | --- |
| 1080p compositor-copy p95 ≤ 250 µs | **Threshold exceeded.** Initial measurements included 280 and 335 µs, and a buffered run in the five-trial follow-up measured 275 µs. The owner accepted the observed overruns as an exception for this opt-in release. |
| Endurance and bidirectional synchronization coverage | **Coverage accepted for this release.** The owner accepted the reported 120-second endurance runs, resource accounting, and concurrent 400-frame implicit synchronization probe. Further performance investigation and extended endurance testing are outside this release's qualification. |
| Intel VAAPI | **Outstanding.** The native qualification commands are in [TESTING.md](../../TESTING.md#intel-vaapi-qualification-for-alex). |
| Existing screencast failure | **Baseline failure reproduced.** The nested host-bus diagnostic assertion at `tests/screencast.py:111` reproduced on clean `403c1097`. |

This release uses the existing opt-in environment variable
`REDIWM_RECORDER_GPU_CAPTURE=1`. The release acceptance covers C2a only.
