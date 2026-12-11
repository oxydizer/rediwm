# Screen recording on HDR outputs

Status: Batch A (HDR compatibility and diagnostics) ready to implement,
2026-12-10. Branch `fix/recording-hdr-compatibility`. Batch B (VA-API
hardware encoding) and Batch C (GPU-resident capture) stay on separate
branches and are out of scope here; this document records the Batch A root
cause so the later batches can build on it.

The deliverable is SDR video recorded from an HDR desktop, with the
existing SDR recording behaviour preserved.

## Root cause (established)

Recording on a physical HDR output fails before the first frame:

1. An output with HDR enabled blends in linear light and commits a 10-bit
   render format: `hdr.prepare` test-commits XRGB2101010, then XBGR2101010
   (`src/output/hdr.zig`), so the output's swapchain is 10-bit.
2. wlroots 0.20.2 derives an output capture source's SHM constraints from
   that swapchain: `wlr_ext_image_capture_source_v1_set_constraints_from_swapchain`
   (`types/ext_image_capture_source_v1/base.c`) advertises **exactly one**
   SHM format per source — the swapchain buffer's
   `wlr_texture_preferred_read_format`, a packed 10-bit RGB format on such
   an output. (DMA-BUF constraints do get explicit ARGB8888/XRGB8888
   fallbacks "for simple clients"; the SHM list gets none.)
3. The recorder accepts only XRGB8888/ARGB8888/XBGR8888/ABGR8888
   (`pixelFormat` in `src/recorder/capture.zig`). The single advertised
   10-bit format maps to `null`, so the session's `done` event sets
   `error.NoSupportedCaptureFormat` and the process exits before creating
   a buffer.

The same negotiation on an SDR output advertises XRGB8888, which the
recorder takes: this is why recording works with HDR disabled and fails
with HDR enabled. Compositor-side capture is unaffected — screenshots,
`grim` and the IPC pixel sampler on HDR outputs already come from the
compositor's SDR encode of the linear image
(`tests/hdr_linear.py`, including `--ten-bit-capture`).

The failure is *not* in SDR buffer production or frame copying: no frame
is ever requested.

## Fix: accept the negotiated 10-bit format

The compositor already serves captures of a linear-light output from a
tone-mapped sRGB encode of its FP16 image, produced once per frame at the
output's native depth (`src/capture_sdr.c`, `sdr_for(output, deep)`):
10-bit SHM requests get a buffer in the output's render format whose
values are SDR (tone-mapped), never PQ. `tests/hdr_linear.py
--ten-bit-capture` verifies both capture protocols and screencopy against
the compositor's own read on a forced 10-bit headless swapchain
(`tests/hdr_capture_format.c` LD_PRELOAD hook) that negotiates exactly as
a 10-bit DRM output does.

The smallest correct fix is recorder-side:

* Accept `xrgb2101010`/`argb2101010`/`xbgr2101010`/`abgr2101010` in
  `pixelFormat`, mapping them to FFmpeg's matching packed formats
  (`AV_PIX_FMT_X2RGB10LE`/`AV_PIX_FMT_X2BGR10LE` and the big-endian
  variants; swscale converts both to YUV420P — verified against the
  installed FFmpeg). The 10-bit buffer is 4 bytes per pixel, so buffer
  allocation, the crop/transform view and the encoder input path are
  unchanged.
* Prefer 8-bit XRGB8888 when it is offered, so SDR outputs keep today's
  exact behaviour.

Rejected alternative: advertising an extra 8-bit SHM format from the
compositor. That would require the `capture_sdr.c` wrapper to replace
wlroots' `source->shm_formats` array (a deeper reach into wlroots-owned
memory, with new free/restore bookkeeping, for a format wlroots never
negotiates itself) and would add a second GPU readback conversion where
the deep SDR encode already exists at the native swapchain format. No
second tone-mapping implementation is introduced — the recorder consumes
the existing encode and must not interpret PQ-encoded values as SDR.

## Diagnostics

The recorder currently reports failures without enough context to tell
negotiation, frame and encoder problems apart. Targeted additions, all on
the recorder's stderr (inherited by the compositor's log):

* one log line per offered SHM format, marked supported or not;
* the selected format once negotiation completes;
* a warning with the reason when a frame `failed` event arrives
  (currently discarded) and a failure mapped from its
  `failure_reason` instead of a bare "no frames" exit;
* a log line for capture/encoder errors at the `rediwm-recorder` entry
  point, so an exit status always has a cause next to it;
* the compositor's recording controller logs an abnormal recorder exit
  status before showing the generic failure notification.

## Regression test

`tests/recording.py --hdr-capture` mirrors `tests/hdr_linear.py
--ten-bit-capture`: spawn the compositor with the 10-bit swapchain hook
and `[[outputs]] hdr = "on"`, launch `rediwm-recorder --managed` over a
private connection, assert the capture session starts and frames flow,
stop with SIGTERM, then probe the published MP4 (codec, duration,
dimensions) and compare a decoded frame against the compositor's SDR
screenshot within the same tolerance the SDR test already uses for lossy
compression. A second recorder is ended by a mid-recording transform
change: the recorder must finalize and publish the clip it has rather
than corrupt or abandon it, keeping its recorded orientation. (The
HDR10 signal transition that re-negotiates the format is DRM-only, so a
headless harness cannot drive it; physical-display qualification covers
it.) On unfixed code this test fails with the owner-reported
`NoSupportedCaptureFormat` failure; the default test run keeps covering
SDR recording, the picker, fractional crops, lock finalization and atomic
publication.

Headless evidence qualifies the negotiation and encode path; final
sign-off requires recording on a physical HDR display (SDR video from an
HDR desktop, tone mapping visually correct, `ffprobe` clean, indicator
and lock behaviour unchanged).

### Qualification record (2026-12-11, headless, Debug and ReleaseSafe)

| Check | Result |
| --- | --- |
| `zig build` (Debug), `zig build -Doptimize=ReleaseSafe` | PASS |
| `zig build test` | 802 passed, 2 skipped, 0 failed |
| `tests/recording.py` (SDR baseline: picker, fractional crop, stop, lock) | PASS |
| `tests/recording.py --hdr-capture` (new) | PASS, including the mid-recording transform change |
| the new test on the unfixed recorder | FAIL: `NoSupportedCaptureFormat`, the owner-reported failure |
| `tests/capture.py` | 22/22 PASS |
| `tests/hdr_linear.py --ten-bit-capture` (compositor deep-capture path) | PASS |
| `tests/hdr_linear.py` default mode | FAILS identically on clean HEAD `e9980f7d` in this environment (verified in a separate `git worktree`): "damage-only linear frames differ from a full redraw". Pre-existing, unrelated to this change, which touches no linear-pass code. |

### Physical HDR qualification (2026-12-11, owner's machine)

The owner verified steps 1–7 on the physical HDR display (RX 6700 XT):
no errors, HDR video recorded; full-monitor and region recordings saved and
played back with correct tone-mapped SDR colour; the mid-recording HDR-off
toggle finalized and published the clip; the rotated-output and SDR
baselines behaved unchanged. Reported by the owner; not independently
rerun. Batch A is qualified headless and physical.

## Out of scope

* VA-API H.264 encoding with software fallback (Batch B, separate
  feature branch after this qualifies).
* A GPU-resident DMA-BUF capture pipeline (Batch C).
* Native HDR (PQ/10-bit) video output.
