# VA-API and NVENC hardware encoding for screen recording (Batch B)

Status: Batch B1/B2 ready, 2026-12-11. Branch `feat/recording-vaapi-encoding`,
based on the physically qualified `fix/recording-hdr-compatibility` (`90249a5d`).
Batch C (GPU-resident capture, DMA-BUF end-to-end) stays out of scope; this
batch removes the *encoding* from the CPU only — capture readback and the
RGB→YUV conversion remain on the CPU, as the assignment's target
architecture stages them.

Backend selection order is **VA-API, then NVENC, then software**: the first
backend whose probe fully opens encodes the recording, each probe names its
failing step in the log, and every failure leaves the software path
byte-identical (libx264 ultrafast/zerolatency, MPEG-4 fallback). On AMD the
VA-API probe succeeds first, so NVENC is never reached; on NVIDIA the
VA-API encode probe fails (the nvidia-vaapi-driver offers no encode
entrypoint) and NVENC takes over; machines without either record in
software. NVENC needs no recorder-owned device or frame pool — FFmpeg's
nvenc uploads converted system-memory YUV frames through its own CUDA
context — so the plain frame path serves it unchanged. Its settings mirror
the other backends: CQP qp 23 (`rc` constqp), GOP 60, no B-frames, forced
IDR, `delay` 0 so every frame is returned as it is encoded, and the same
BT.709 limited-range tags and timestamps.

## Capability investigation (B1, verified on the RX 6700 XT)

| Question | Finding |
| --- | --- |
| FFmpeg hwdevice/hwframe APIs | `c_av` already translates everything needed: `av_hwdevice_ctx_create` (`AV_HWDEVICE_TYPE_VAAPI`), `AVHWFramesContext`, `av_hwframe_ctx_alloc/init`, `av_hwframe_get_buffer`, `av_hwframe_transfer_data`, `AVCodecContext.hw_frames_ctx`. No new link libraries: the recorder already links `libavutil`, which owns the VAAPI hwcontext and pulls `libva` transitively. |
| Existing code to reuse | `src/video/hw.zig` (`Device.open`) already opens a VAAPI device on a render-node path through FFmpeg; the recorder imports it rather than forking those lines. Its player-specific surface-export code is not referenced and does not become part of the recorder. |
| Render node selection | Enumerate `/dev/dri/renderD*` (no hardcoded node) and *probe* each: open a VAAPI device, allocate an NV12 hwframes context at the recording dimensions, and open the `h264_vaapi` encoder. The first node where the whole chain opens is the encoder node — this is the same "never the first node found" rule the player follows (`src/video/AGENTS.md`), tested through FFmpeg itself so no VA API constants are needed. For SHM capture the encoder node need not be the compositor's GPU (frames arrive in CPU memory); Batch C will revisit affinity when buffers stay on the GPU. |
| VA-API H.264 profiles | ConstrainedBaseline, Main and High all expose `VAEntrypointEncSlice` (Mesa radeonsi 26.3.2). The probe leaves the profile unset so any supported one works. |
| NVENC | FFmpeg's `h264_nvenc` takes system-memory `yuv420p` (internal CUDA upload), `rc` constqp with `qp`, `delay` 0 and forced IDR; the open is the probe. No NVIDIA driver is present on this machine, so only its failure path (fall through to the next backend) is qualified headlessly; the success path needs NVIDIA hardware. |
| Surface formats and dimensions | NV12 verified end-to-end (CLI: `x2bgr10le → nv12 → hwupload → h264_vaapi`, valid MP4 out). The recorder aligns codec dimensions to even numbers as before. |
| Software fallback | Selection happens once at `Encoder.init`, before the first frame. Any failure — no render nodes, FFmpeg without `h264_vaapi`, no VAAPI driver, profile or surface refusal — falls back to the existing software path unchanged (libx264 ultrafast/zerolatency, MPEG-4 fallback). |

## Implementation (B2)

`Encoder.init` gains a backend selection step:

1. Scan `/dev/dri` for `renderD*` nodes; probe each in ascending order.
2. On the first node whose device + NV12 frames context + `h264_vaapi` open
   all succeed: hardware backend. `gop_size` 60, `max_b_frames` 0, CQP with
   qp 23 (`rc_mode`/`qp` options), BT.709/limited tags exactly like the
   software path, `AV_CODEC_FLAG_GLOBAL_HEADER` for MP4. The frames pool
   holds 8 surfaces (async depth plus in-flight; cheap NV12).
3. If no VA-API encoder opens, try NVENC with system-memory YUV420P
   frames, then the existing software backend.

`add` converts through `sws` as before; the hardware path targets **NV12**
software frames, then uploads each with `av_hwframe_get_buffer` +
`av_hwframe_transfer_data`, copying the same pts/duration/colour fields,
and sends the hardware frame through the unchanged
encode/drain/timestamps machinery. MP4 finalization, atomic publication
(temporary + fsync + `renameNoReplace`) and failure cleanup are untouched.

The selected backend is logged (`recording with VAAPI H.264 on
/dev/dri/renderD…` / `recording with software H.264`), appearing beside the
capture-format lines in the compositor log.

A mid-stream encoder error keeps today's contract: no publish, the
temporary file is unlinked, and the recorder exits non-zero with a named
error. Initialization never loses recorded data because selection completes
before the first frame exists.

## Regression and qualification (B3)

- The existing suites stay backend-agnostic and must pass on either
  backend: `tests/recording.py` and `tests/recording.py --hdr-capture`
  verify playable, correctly coloured MP4s — on this machine they exercise
  VAAPI (the HDR test asserts the VAAPI backend line when the machine
  offers it); on machines without it they exercise the unchanged
  software path.
- `tests/recording.py --software-fallback` uses a noninstalled fixture to
  reject every VAAPI device and the NVENC encoder in the recorder. It
  must still record and publish through software, and say so in the log.
- New `tests/recording.py --failpoints`: deterministic backend-selection
  and partial-initialization cleanup, driven by failure injection
  (`tests/recorder_failpoints.c`, noninstalled) rather than by whatever
  hardware is present. A failing VAAPI frame pool or encoder open must
  fall through to the next backend and still record, with the failing
  step named in the log; a failure after the encoder is fully
  initialized (`avformat_write_header`) must exit non-zero leaving no
  temporary and no published file. On this machine the fallthrough ends
  in software; on NVIDIA hardware it would end in NVENC — a backend's
  *success* path can only be qualified on real hardware, so successful
  NVENC initialization and encoding stays an explicit release gate for
  an NVIDIA machine, alongside the owner's AMD physical checks.
- Manual comparison on this machine (RX 6700 XT, 12 s per backend, both
  driven by the same ~29 Hz cursor-motion frame load, 348-350 frames):
  VAAPI 0.64 s user + 0.04 s system (1.9 ms/frame), 81 MB peak RSS,
  286 KB output; software 1.52 s user + 0.09 s system (4.6 ms/frame),
  63 MB peak RSS, 613 KB output. Durations identical (12.20 s both) and
  both recordings match the screen's picture. The remaining CPU is the
  SHM capture copy and the RGB-to-NV12 conversion, which Batch C, not
  this batch, moves to the GPU.
- Headless qualification covers negotiation, encode, colorimetry and
  failure paths; final sign-off is the owner's physical recording (same
  steps as Batch A's qualification, plus a check that the log names the
  VAAPI backend on the AMD display).

## Preservation

Recording selection UI, compositor-controlled capture authorization, the
managed private Wayland connection, lifecycle, taskbar indicator,
lock-triggered termination, atomic publication and the software fallback
are untouched. Capture authorization is not weakened; the recorder still
receives exactly the frames the compositor chose to send it.
