#!/usr/bin/env python3
"""Record real Wayland frames from the desktop picker and verify the saved MP4s."""
import json
import os
import re
import socket
import sys
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops, ImageStat

from capture import wait_for_capture_sessions
from capture_fixture import build_client
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from screenshot_tool import click_picker_button, screenshot_shortcut, wait_for
from ui_driver import UIDriver


def probe(path, minimum_duration=0):
    data = subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-show_format",
        "-of", "json", str(path),
    ])
    movie = json.loads(data)
    video, = movie["streams"]
    assert video["codec_type"] == "video", video
    assert float(movie["format"]["duration"]) > minimum_duration, movie["format"]
    assert path.stat().st_mode & 0o777 == 0o600
    return video["width"], video["height"]


# Recording-YYYY-MM-DD_HH-MM-SS.mp4, with the collision suffix before the
# extension when an existing file took the name.
RECORDING_NAME = re.compile(r"^Recording-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(-\d{3})?\.mp4$")


def published(shots):
    """Published recordings only: staging files use .part-* names and
    final .mp4 files appear only after atomic publication."""
    return [p for p in shots.glob("*.mp4") if p.stat().st_size > 0]


def recording_shortcut(ipc):
    ipc.key(29, True)
    ipc.key(42, True)
    ipc.key_down_up(19)
    ipc.key(42, False)
    ipc.key(29, False)


# The packed 10-bit wl_shm formats an HDR output's swapchain can negotiate.
DEEP_FORMATS = ("xrgb2101010", "argb2101010", "xbgr2101010", "abgr2101010")


def expected_backend(size, *, vaapi=True):
    """Check a real encode. Decode-only drivers also advertise render nodes."""
    width, height = size

    def encodes(device, options):
        return subprocess.run([
            "ffmpeg", "-nostdin", "-v", "error", *device, "-f", "lavfi",
            "-i", f"color=size={width}x{height}:rate=30", "-frames:v", "1",
            *options, "-qp", "23", "-f", "null", "-",
        ], capture_output=True, timeout=15).returncode == 0

    if vaapi:
        for node in sorted(Path("/dev/dri").glob("renderD*")):
            if encodes(["-vaapi_device", str(node)],
                       ["-vf", "format=nv12,hwupload", "-c:v", "h264_vaapi", "-rc_mode", "CQP"]):
                return "VAAPI H.264 on " + str(node)
    if encodes([], ["-c:v", "h264_nvenc", "-rc", "constqp", "-delay", "0"]):
        return "NVENC H.264"
    return "software"


def build_failpoints(tmp):
    hook = tmp / "recorder-failpoints.so"
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec", "libavutil",
                                     "libva", "gbm", "wayland-client"],
                                    text=True).split()
    subprocess.run(["cc", "-shared", "-fPIC", str(Path(__file__).with_name("recorder_failpoints.c")),
                    "-o", str(hook), *flags, "-ldl"], check=True)
    return hook


def run_hdr():
    """A 10-bit HDR output negotiates a packed format the recorder must accept.

    `tests/hdr_capture_format.c` (as in `hdr_linear.py --ten-bit-capture`)
    makes the headless output take a real 10-bit swapchain, so wlroots
    advertises exactly what a physical HDR display would. The saved video
    must be the compositor's tone-mapped SDR picture, not PQ, and must
    finalize and publish atomically on stop.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-hdr-") as directory:
        tmp = Path(directory)
        hook = tmp / "hdr-capture-format.so"
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "wlroots-0.20", "libdrm"],
                                        text=True).split()
        subprocess.run(["cc", "-shared", "-fPIC", str(Path(__file__).with_name("hdr_capture_format.c")),
                        "-o", str(hook), *flags, "-ldl"], check=True)
        config = ('[compositor]\nxwayland = false\n[animations]\nenabled = false\n'
                  '[[outputs]]\nname = "HEADLESS-1"\nhdr = "on"\n')
        process, log = spawn_compositor(
            tmp, scale="1", config_content=config,
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                       "LD_PRELOAD": str(hook)},
        )
        other = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.require_renderer()
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                assert next(o for o in ipc.get_outputs() if o["name"] == "HEADLESS-1")["hdr_linear"], \
                    "the output did not blend in linear light"
                clean_path = tmp / "sdr.png"
                ipc.screenshot(path=str(clean_path), output="HEADLESS-1")
                clean = Image.open(clean_path).convert("RGB")

                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                movie = tmp / "hdr.mp4"
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.connect(str(tmp / display))
                    other = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", "HEADLESS-1", str(movie)],
                        stdin=connection, stdout=log, stderr=log,
                    )
                wait_for_capture_sessions(ipc, 1, "HDR capture did not start")
                wait_for(lambda: next(tmp.glob("hdr.mp4.part-*"), None), "HDR recorder received no frames")
                assert not movie.exists(), "unfinished file was published"
                time.sleep(1.05)
                other.terminate()
                assert other.wait(timeout=10) == 0, "HDR recorder did not finalize"
                assert not list(tmp.glob("hdr.mp4.part-*")), "recorder left a temporary file behind"
                assert probe(movie, minimum_duration=0.95) == clean.size, "HDR recording has the wrong dimensions"
                png = tmp / "frame.png"
                subprocess.run(["ffmpeg", "-v", "error", "-i", str(movie),
                                "-frames:v", "1", "-threads", "1", str(png)], check=True, timeout=8)
                frame = Image.open(png).convert("RGB")
                assert max(ImageStat.Stat(ImageChops.difference(frame, clean)).mean) < 7, \
                    "the HDR recording is not the screen's SDR picture"
                wait_for_capture_sessions(ipc, 0, "HDR capture did not stop")

                # An output change mid-recording ends the clip cleanly instead
                # of corrupting or abandoning it: here a transform change,
                # whose first frame carries the new transform event and the
                # recorder finalizes what it has. A re-negotiated format or
                # size change takes the same stop path; its signal-side
                # source (the HDR10 transition) is DRM-only, so it is left
                # to physical-display qualification.
                switched = tmp / "hdr-switch.mp4"
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.connect(str(tmp / display))
                    other = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", "HEADLESS-1", str(switched)],
                        stdin=connection, stdout=log, stderr=log,
                    )
                wait_for_capture_sessions(ipc, 1, "second HDR capture did not start")
                wait_for(lambda: next(tmp.glob("hdr-switch.mp4.part-*"), None), "second HDR recorder received no frames")
                time.sleep(0.5)
                ipc.request(query="set_output_config", params={"output": "HEADLESS-1", "transform": "90"})
                assert other.wait(timeout=15) == 0, "a mid-recording output change did not finalize the clip"
                assert not list(tmp.glob("hdr-switch.mp4.part-*")), "recorder left a temporary file behind"
                assert probe(switched) == clean.size, "the finalized clip has the wrong dimensions"
                wait_for_capture_sessions(ipc, 0, "second HDR capture did not stop")

                # The recorder must have taken the negotiated 10-bit format,
                # not fallen back to some 8-bit path the hook did not cover.
                log.flush()
                text = Path(log.name).read_text()
                offered = [name for name in DEEP_FORMATS if f"capture offers {name}" in text]
                assert offered, "the recorder never logged a 10-bit capture offer:\n" + text[-2000:]
                assert any(f"recording from {name}" in text for name in DEEP_FORMATS), \
                    "the recorder did not select the 10-bit format:\n" + text[-2000:]
                backends = [line for line in text.splitlines() if "recording with" in line]
                expected = expected_backend(clean.size)
                assert len(backends) == 2 and all(f"recording with {expected}" in line for line in backends), \
                    f"expected both recordings to use {expected}: {backends}"
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if other is not None and other.poll() is None:
                stop_process(other)
            stop_process(process)
            log.close()
    print("screen recording: HDR output records its tone-mapped SDR picture passed")


def run_software_fallback():
    """Disable both hardware backends and verify the software recording."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-sw-") as directory:
        tmp = Path(directory)
        hook = build_failpoints(tmp)
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache")},
        )
        other = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                baseline = tmp / "screen.png"
                ipc.screenshot(path=str(baseline), output=output)
                clean = Image.open(baseline).convert("RGB")

                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                movie = tmp / "software.mp4"
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.connect(str(tmp / display))
                    other = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(movie)],
                        stdin=connection, stdout=log, stderr=log,
                        env=dict(os.environ, LD_PRELOAD=str(hook), REDIWM_TEST_FAILPOINT="hardware"),
                    )
                wait_for_capture_sessions(ipc, 1, "fallback capture did not start")
                wait_for(lambda: next(tmp.glob("software.mp4.part-*"), None), "fallback recorder received no frames")
                time.sleep(1.05)
                other.terminate()
                assert other.wait(timeout=10) == 0, "the software fallback did not finalize"
                assert not list(tmp.glob("software.mp4.part-*")), "recorder left a temporary file behind"
                assert probe(movie, minimum_duration=0.95) == clean.size, "fallback recording has the wrong dimensions"
                png = tmp / "frame.png"
                subprocess.run(["ffmpeg", "-v", "error", "-i", str(movie),
                                "-frames:v", "1", "-threads", "1", str(png)], check=True, timeout=8)
                frame = Image.open(png).convert("RGB")
                assert max(ImageStat.Stat(ImageChops.difference(frame, clean)).mean) < 7, \
                    "the software fallback is not the screen's picture"
                wait_for_capture_sessions(ipc, 0, "fallback capture did not stop")

                log.flush()
                text = Path(log.name).read_text()
                assert "recording with software H.264" in text, \
                    "the recorder did not report its software fallback:\n" + text[-2000:]
                assert "recording with VAAPI" not in text and "recording with NVENC" not in text, \
                    "the recorder used hardware despite the failing device open:\n" + text[-2000:]
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if other is not None and other.poll() is None:
                stop_process(other)
            stop_process(process)
            log.close()
    print("screen recording: software fallback after a failed hardware open passed")


def run_failpoints():
    """Deterministic backend-selection and partial-initialization cleanup.

    `tests/recorder_failpoints.c` fails one named FFmpeg call inside the
    recorder alone, so every selection and cleanup path is driven by the
    test. A VAAPI failure must fall through to NVENC when available and
    software otherwise. An MP4 header failure must exit non-zero and
    leave no temporary or published file.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-fail-") as directory:
        tmp = Path(directory)
        hook = build_failpoints(tmp)
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache")},
        )
        recorder = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                baseline = tmp / "screen.png"
                ipc.screenshot(path=str(baseline), output=output)
                clean = Image.open(baseline).convert("RGB")
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))

                fallback = expected_backend(clean.size, vaapi=False)

                def launch(movie, failpoint):
                    env = dict(os.environ, LD_PRELOAD=str(hook), REDIWM_TEST_FAILPOINT=failpoint)
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                        connection.connect(str(tmp / display))
                        return subprocess.Popen(
                            [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(movie)],
                            stdin=connection, stdout=log, stderr=log, env=env,
                        )

                def fallthrough_case(failpoint, reason):
                    """A failing VAAPI step must fall through and still record."""
                    nonlocal recorder
                    start = log.tell()
                    movie = tmp / f"fallthrough-{failpoint}.mp4"
                    recorder = launch(movie, failpoint)
                    wait_for_capture_sessions(ipc, 1, f"{failpoint}: capture did not start")
                    wait_for(lambda: next(tmp.glob(movie.name + ".part-*"), None),
                             f"{failpoint}: recorder received no frames")
                    time.sleep(1.05)
                    recorder.terminate()
                    assert recorder.wait(timeout=10) == 0, f"{failpoint}: the fallback did not finalize"
                    assert not list(tmp.glob(movie.name + ".part-*")), f"{failpoint}: temporary file left behind"
                    assert probe(movie, minimum_duration=0.95) == clean.size, f"{failpoint}: wrong dimensions"
                    wait_for_capture_sessions(ipc, 0, f"{failpoint}: capture did not stop")
                    text = Path(log.name).read_bytes()[start:].decode()
                    assert f"recording with {fallback}" in text, f"{failpoint}: expected {fallback}:\n" + text[-2000:]
                    if reason:
                        assert f"VAAPI: {reason}" in text, f"{failpoint}: missing VAAPI failure reason:\n" + text[-2000:]

                # The device failure exercises fallback even on a host without VAAPI.
                fallthrough_case("av_hwdevice_ctx_create", None)
                if expected_backend(clean.size).startswith("VAAPI"):
                    fallthrough_case("av_hwframe_ctx_init", "the NV12 frame pool did not initialize")
                    fallthrough_case("avcodec_open2", "the h264_vaapi encoder did not open")
                else:
                    print("SKIP: deeper VAAPI failures need a working VAAPI encoder")

                # A failure after the encoder fully initialized must leave
                # nothing behind: no temporary file, no published recording.
                movie = tmp / "aborted.mp4"
                recorder = launch(movie, "avformat_write_header")
                assert recorder.wait(timeout=15) != 0, "the recorder survived an unwritable MP4 header"
                assert not list(tmp.glob("aborted.mp4.part-*")), "a failed recording left its temporary file"
                assert not movie.exists(), "a failed recording published a file"
                log.flush()
                text = Path(log.name).read_text()
                assert "recording failed: CannotWriteMp4" in text, \
                    "the failure was not named in the log:\n" + text[-2000:]
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if recorder is not None and recorder.poll() is None:
                stop_process(recorder)
            stop_process(process)
            log.close()
    print("screen recording: deterministic backend selection and init-failure cleanup passed")


def build_timings(tmp):
    """Both C1 timing fixtures; see docs/plans/recording-gpu-resident-capture.md."""
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec",
                                     "libavutil", "libswscale", "libva", "wayland-client"], text=True).split()
    recorder_hook = tmp / "recorder-timings.so"
    subprocess.run(["cc", "-shared", "-fPIC", str(Path(__file__).with_name("recorder_timings.c")),
                    "-o", str(recorder_hook), *flags, "-ldl"], check=True)
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "wlroots-0.20", "libdrm"],
                                    text=True).split()
    compositor_hook = tmp / "capture-copy-timings.so"
    subprocess.run(["cc", "-shared", "-fPIC", str(Path(__file__).with_name("capture_copy_timings.c")),
                    "-o", str(compositor_hook), *flags, "-ldl"], check=True)
    return recorder_hook, compositor_hook


def timing_stats(samples):
    """count, median, 95th and 99th percentile of a per-frame cost list, in microseconds."""
    if not samples:
        return 0, 0, 0, 0
    ordered = sorted(samples)
    count = len(ordered)
    p = lambda percentile: ordered[min(count - 1, (count * percentile + 99) // 100)]
    return count, ordered[count // 2], p(95), p(99)


def build_frame_costs(tmp):
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec",
                                     "libavutil", "libswscale"], text=True).split()
    probe = tmp / "recorder-frame-costs"
    subprocess.run(["cc", "-O2", str(Path(__file__).with_name("recorder_frame_costs.c")),
                    "-o", str(probe), *flags], check=True)
    return probe


def run_frame_costs():
    """Isolated per-stage costs: copy, conversion and upload separately.

    `tests/recorder_frame_costs.c` needs no compositor or Wayland client:
    deterministic content, fixed iteration count, warmup excluded. The
    numbers go with the in-situ `--timings` baseline into
    docs/plans/recording-gpu-resident-capture.md.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-costs-") as directory:
        tmp = Path(directory)
        probe = build_frame_costs(tmp)
        cases = [
            ("1280", "720", "bgra"),    # the SDR negotiation and harness size
            ("1920", "1080", "bgra"),   # a common physical mode
            ("2560", "1440", "bgra"),   # scaling beyond the harness
            ("1280", "720", "x2rgb10"), # the HDR output's packed format
            ("1280", "720", "rgb24"),   # the NVIDIA GLES packed 24-bit format
        ]
        for width, height, pixel_format in cases:
            result = subprocess.run([str(probe), width, height, pixel_format, "300"],
                                    capture_output=True, text=True, timeout=120)
            assert result.returncode == 0, f"the cost probe failed:\n{result.stderr}"
            print(result.stdout.strip())
    print("screen recording: isolated per-frame cost decomposition passed")


def run_dmabuf_vaapi(*, size=(1280, 720), node=None):
    """C1 feasibility: the Batch C AMD pipeline without the compositor.

    `tests/recorder_dmabuf_vaapi.c` imports a GBM DMA-BUF into VAAPI,
    converts RGB to NV12 on the GPU through the video processor, encodes
    h264_vaapi from the same surfaces and verifies the color. A node
    whose VAAPI driver cannot do this skips; a converted color that is
    not the source's is a failure on any machine. See
    docs/plans/recording-gpu-resident-capture.md.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-dmabuf-") as directory:
        tmp = Path(directory)
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec",
                                        "libavutil", "libva", "libva-drm", "gbm", "libdrm"],
                                       text=True).split()
        probe = tmp / "recorder-dmabuf-vaapi"
        subprocess.run(["cc", "-O2", str(Path(__file__).with_name("recorder_dmabuf_vaapi.c")),
                        "-o", str(probe), *flags], check=True)
        nodes = [node] if node is not None else sorted(Path("/dev/dri").glob("renderD*"))
        assert nodes, "no DRM render nodes under /dev/dri"
        for node in nodes:
            results = []
            for pixel_format in ("xrgb8888", "x2rgb10"):
                movie = tmp / f"dmabuf-vaapi-{node.name}-{pixel_format}.h264"
                result = subprocess.run([str(probe), str(node), str(size[0]), str(size[1]), "120", str(movie), pixel_format],
                                        capture_output=True, text=True, timeout=120)
                if result.returncode == 4:
                    raise AssertionError(f"a converted color was wrong on {node}:\n{result.stdout}{result.stderr}")
                if result.returncode != 0:
                    print(f"dmabuf-vaapi: {node.name} refused the {pixel_format} import "
                          f"({result.stderr.strip().splitlines()[-1] if result.stderr.strip() else result.returncode})")
                    break
                encoded = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_name",
                                          "-of", "csv=p=0", str(movie)], capture_output=True, text=True)
                assert "h264" in encoded.stdout, "the zero-copy encode did not produce H.264"
                results.append((pixel_format, result.stdout.strip()))
            if len(results) == 2:
                medians = {}
                for pixel_format, output_text in results:
                    print(output_text)
                    print(f"screen recording: {pixel_format} GBM DMA-BUF to VAAPI zero-copy pipeline passed on {node}")
                    total = next(line for line in output_text.splitlines() if line.startswith("dmabuf-vaapi stage vpp-total "))
                    medians[pixel_format] = int(total.split(" median ")[1].split()[0])
                return medians
    print("SKIP: no render node imports DMA-BUFs into VAAPI on this machine")
    return {}


def check_nvenc_probe_colors(rgb, frames):
    if len(rgb) != 3 * frames:
        raise AssertionError(f"decoded {len(rgb) // 3} frames, expected {frames}")
    for i in range(frames):
        pixel = tuple(rgb[3 * i:3 * i + 3])
        channel = i % 3
        if pixel[channel] < 160 or max(c for j, c in enumerate(pixel) if j != channel) > 80:
            raise AssertionError(f"frame {i}: expected dominant channel {channel}, got {pixel}")


def run_dmabuf_nvenc(node):
    """Qualify the NVIDIA import route, without using the live recorder."""
    frames = 120
    with tempfile.TemporaryDirectory(prefix="rediwm-dmabuf-nvenc-") as directory:
        tmp = Path(directory)
        flags = subprocess.check_output([
            "pkg-config", "--cflags", "--libs", "egl", "glesv2", "gbm",
            "libdrm", "libavcodec", "libavutil",
        ], text=True).split()
        probe = tmp / "recorder-dmabuf-nvenc"
        subprocess.run([
            "cc", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
            str(Path(__file__).with_name("recorder_dmabuf_nvenc.c")),
            "-o", str(probe), *flags, "-ldl",
        ], check=True, timeout=60)
        movie = tmp / "probe.h264"
        with movie.open("xb") as output:
            result = subprocess.run([
                str(probe), node, f"--frames={frames}", "--emit-h264",
            ], stdout=output, timeout=60)
        if result.returncode != 0:
            return result.returncode
        rgb = subprocess.check_output([
            "ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-i", str(movie),
            "-vf", "scale=1:1:flags=area,format=rgb24",
            "-fps_mode", "passthrough", "-threads", "1", "-f", "rawvideo", "-",
        ], timeout=30)
        check_nvenc_probe_colors(rgb, frames)
        print(f"PASS: decoded all {frames} test colors in order")
    return 0


def run_dmabuf_sync():
    """C1 synchronization qualification: implicit dma_resv, both directions.

    `tests/recorder_dmabuf_sync.c` runs an unrelated, exec'd EGL writer
    (the compositor's mechanism) against this process's VAAPI reader (the
    recorder's consume step) over a shared two-buffer DMA-BUF ring, with
    no fences anywhere in phase 2. Torn frames on a capable node are a
    failure; a node without the capability skips. See
    docs/plans/recording-gpu-resident-capture.md.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-sync-") as directory:
        tmp = Path(directory)
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libva", "libva-drm",
                                        "gbm", "libdrm", "egl", "glesv2"], text=True).split()
        probe = tmp / "recorder-dmabuf-sync"
        subprocess.run(["cc", "-O2", str(Path(__file__).with_name("recorder_dmabuf_sync.c")),
                        "-o", str(probe), *flags], check=True)
        device = os.environ.get("WLR_RENDER_DRM_DEVICE")
        nodes = [Path(device).resolve()] if device else sorted(Path("/dev/dri").glob("renderD*"))
        assert nodes, "no DRM render nodes under /dev/dri"
        for node in nodes:
            result = subprocess.run([str(probe), str(node), "1280", "720", "400"],
                                     capture_output=True, text=True, timeout=180)
            print(result.stdout.strip())
            if result.returncode == 4:
                raise AssertionError(f"implicit DMA-BUF synchronization tore frames on {node}:\n"
                                     f"{result.stdout}{result.stderr}")
            if result.returncode == 0:
                print(f"screen recording: implicit DMA-BUF synchronization held on {node}")
                return
            reason = result.stderr.strip().splitlines()[-1] if result.stderr.strip() else str(result.returncode)
            print(f"dmabuf-sync: {node.name} could not run the probe ({reason})")
    print("SKIP: no render node can run the synchronization probe on this machine")


def run_dmabuf_blit():
    """C1: the compositor's DMA-BUF capture blit under the --timings workload.

    The same headless harness and renderer as `--timings` (1280x720), with
    `tests/capture_copy_timings.c` in the compositor and the existing
    capture fixture driving repeated ext-image-copy-capture DMA-BUF
    captures. The blit cost lines up beside the SHM readback copy's
    occupancy in docs/plans/recording-gpu-resident-capture.md, and the
    readback stage must stay empty: a DMA-BUF destination never reads
    pixels back to the CPU.
    """
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-blit-") as directory:
        tmp = Path(directory)
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "wlroots-0.20", "libdrm"],
                                        text=True).split()
        shim = tmp / "capture-copy-timings.so"
        subprocess.run(["cc", "-shared", "-fPIC", str(Path(__file__).with_name("capture_copy_timings.c")),
                        "-o", str(shim), *flags, "-ldl"], check=True)
        client = build_client(tmp) or tmp / "client"
        timing_log = tmp / "compositor-timing.log"
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                       "LD_PRELOAD": str(shim), "REDIWM_TIMING_LOG": str(timing_log)},
        )
        fixture = None
        try:
            wait_for(lambda: next(tmp.glob("wayland-*"), None) is not None,
                     "the compositor did not create its Wayland socket")
            display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
            client_log = tmp / "client.log"
            with client_log.open("w") as output:
                fixture = subprocess.Popen(
                    [str(client)], stdin=subprocess.PIPE, stdout=output, stderr=output, text=True,
                    env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display),
                )
            wait_for(lambda: "presented\n" in client_log.read_text(), "fixture window did not present")
            marks = client_log.read_text().splitlines()

            def send(command):
                fixture.stdin.write(command + "\n")
                fixture.stdin.flush()

            def wait_line(prefix):
                def find():
                    text = client_log.read_text().splitlines()
                    for line in text[len(marks):]:
                        if line.startswith(prefix):
                            return line
                    return None
                reply = wait_for(find, f"no reply to a command expecting {prefix!r}")
                marks.extend(client_log.read_text().splitlines()[len(marks):])
                return reply

            copies = 20
            for _ in range(copies):
                send("capture_dmabuf")
                wait_line("ready ")
            send("quit")
            assert fixture.wait(timeout=15) == 0, "the capture fixture did not exit cleanly"
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if fixture is not None and fixture.poll() is None:
                stop_process(fixture)
            stop_process(process)
            log.close()

        lines = timing_log.read_text().splitlines()
        blits = [int(line.split()[2]) for line in lines
                 if line.startswith("compositor-timing capture-copy ") and line.endswith("1280x720")]
        readbacks = [line for line in lines if line.startswith("compositor-timing readback ")]
        assert not readbacks, "the DMA-BUF captures read pixels back to the CPU:\n" + "\n".join(readbacks)
        count, median, p95, p99 = timing_stats(blits)
        assert count >= copies - 2, f"too few blit samples: {count}\n" + timing_log.read_text()
        print(f"timings compositor dmabuf-blit count {count} median {median} p95 {p95} p99 {p99} (us/copy at 1280x720)")
    print("screen recording: compositor DMA-BUF blit measured with no CPU readback passed")


def run_custom_dirs():
    """user-dirs.dirs names the recording destination: XDG_VIDEOS_DIR is
    honored, localized and spaced names included, and the default Videos
    tree is never created beside it."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-xdg-") as directory:
        tmp = Path(directory)
        config = tmp / ".config"
        config.mkdir()
        (config / "user-dirs.dirs").write_text('XDG_VIDEOS_DIR="$HOME/My Films"\n')
        data = tmp / "data"
        apps = data / "applications"
        apps.mkdir(parents=True)
        opener = tmp / "open-folder"
        marker = tmp / "opened-recordings"
        opener.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$HOME/opened-recordings"\n')
        opener.chmod(0o755)
        (apps / "recording-test-files.desktop").write_text(
            f"[Desktop Entry]\nName=Recording Test Files\nType=Application\nExec={opener} %U\nMimeType=inode/directory;\n")
        process, log = spawn_compositor(
            tmp, scale="1", config_content='[compositor]\nxwayland = false\ndefault_file_manager = "recording-test-files.desktop"\n',
            env_extra={"HOME": str(tmp), "XDG_DATA_HOME": str(data), "WLR_RENDERER_ALLOW_SOFTWARE": "1"},
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                clean_path = tmp / "screen.png"
                ipc.screenshot(path=str(clean_path), output=output)
                clean = Image.open(clean_path).convert("RGB")
                shots = tmp / "My Films" / "Recordings"
                recording_shortcut(ipc)
                click_picker_button(ipc, "monitor")
                wait_for_capture_sessions(ipc, 1, "recording session did not start")
                wait_for(lambda: next(shots.glob("*.part-*"), None), "recorder received no frames")
                assert not (tmp / "Videos").exists(), "the default destination was created beside the configured one"
                # Duration is not a stop target: it is a separate read-only label.
                ui = UIDriver(ipc)
                duration = ui.panel_target("taskbar", "capture_duration")
                stop = ui.panel_target("taskbar", "capture_indicator")
                assert duration["role"] == "text" and stop["role"] == "button", (duration, stop)
                assert duration["global_box"]["x"] < stop["global_box"]["x"], (duration, stop)
                ui.panel_click("taskbar", "capture_duration")
                wait_for_capture_sessions(ipc, 1, "elapsed-time label stopped the recorder")
                ui.panel_hover("taskbar", "capture_indicator")
                wait_for(lambda: any(w.get("semantic_id") == "capture_tooltip" and w.get("label") == "Stop recording" and w.get("visible") for w in ui.widgets("taskbar")), "Stop tooltip missing")
                # The symbolic Stop button publishes its staged bytes.
                ui.panel_click("taskbar", "capture_indicator")
                region = wait_for(lambda: next(iter(published(shots)), None), "recording did not save")
                assert RECORDING_NAME.match(region.name), region.name
                assert probe(region) == clean.size, "configured-destination recording has the wrong dimensions"
                wait_for_capture_sessions(ipc, 0, "recording did not stop")
                ui = UIDriver(ipc)
                wait_for(lambda: any(w.get("semantic_id") == "capture_folder" and w.get("visible") for w in ui.widgets("taskbar")), "completed recording controls not visible")
                assert not any(w.get("semantic_id") == "capture_duration" and w.get("visible") for w in ui.widgets("taskbar")), "elapsed time survived completion"
                assert not marker.exists(), "recording completion launched Files without a click"
                ui.panel_click("taskbar", "capture_folder")
                wait_for(marker.exists, "Open recordings folder did not launch the configured file manager")
                assert marker.read_text().strip() == shots.as_uri(), marker.read_text()
                ui.panel_click("taskbar", "capture_dismiss")
                wait_for(lambda: not any(w.get("semantic_id") in ("capture_folder", "capture_dismiss") and w.get("visible") for w in ui.widgets("taskbar")), "dismissed controls still visible")
                assert region.exists(), "dismiss removed the published recording"
                assert process.poll() is None
                print("screen recording: configured XDG destination and completion controls passed")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            stop_process(process)
            log.close()


def run_intervening_writer():
    """A file that appears at the intended destination during a recording is
    never overwritten: the recording publishes past it with a numeric suffix,
    the intervening file keeps its exact bytes — empty ones included — and
    the completion notification reports the actual, suffixed path."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-writer-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "WLR_RENDERER_ALLOW_SOFTWARE": "1"},
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                clean_path = tmp / "screen.png"
                ipc.screenshot(path=str(clean_path), output=output)
                clean = Image.open(clean_path).convert("RGB")
                shots = tmp / "Videos" / "Recordings"

                for intervening, note in ((b"meanwhile, an unrelated file", "content"),
                                           (b"", "empty")):
                    # A fresh timestamped name per pass.
                    time.sleep(2)
                    before = set(shots.glob("*.mp4"))
                    recording_shortcut(ipc)
                    click_picker_button(ipc, "monitor")
                    wait_for(lambda: next(shots.glob("*.part-*"), None), "recorder received no frames")
                    # The staging file's own name reveals the intended
                    # destination; take it over as an unrelated writer.
                    staging = next(shots.glob("*.part-*"))
                    intended = staging.with_name(staging.name.split(".part-")[0])
                    intended.write_bytes(intervening)
                    recording_shortcut(ipc)
                    actual = wait_for(lambda: next((p for p in published(shots) if p not in before and p != intended), None),
                                      f"{note}: recording did not save")
                    assert actual != intended and "-001" in actual.name, \
                        f"{note}: the recording did not suffix past the intervening file"
                    assert RECORDING_NAME.match(actual.name), actual.name
                    assert probe(actual) == clean.size, f"{note}: suffixed recording has the wrong dimensions"
                    # The intervening file is untouched, byte for byte.
                    assert intended.exists() and intended.read_bytes() == intervening, \
                        f"{note}: the intervening file was modified"
                    # The notification names the file that exists, not the
                    # frozen base; it is posted after the child reports.
                    wait_for(lambda: str(actual) in json.dumps(ipc.get_notifications()),
                             f"{note}: the notification did not report the actual path")
                    assert process.poll() is None
                print("screen recording: intervening writers are suffixed past, never overwritten")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            stop_process(process)
            log.close()


def run_concurrent_recordings():
    """Two recorders competing for one timestamp publish distinct files:
    one takes the name, the other suffixes, both report their own actual
    path on stdout, and neither overwrites the other."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-race-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "WLR_RENDERER_ALLOW_SOFTWARE": "1"},
        )
        racers = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                clean_path = tmp / "screen.png"
                ipc.screenshot(path=str(clean_path), output=output)
                clean = Image.open(clean_path).convert("RGB")
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                base = tmp / "race.mp4"
                for _ in range(2):
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                        connection.connect(str(tmp / display))
                        racers.append(subprocess.Popen(
                            [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(base),
                             "--auto-destination"],
                            stdin=connection, stdout=subprocess.PIPE, stderr=log,
                        ))
                wait_for_capture_sessions(ipc, 2, "both racers did not start")
                wait_for(lambda: len(list(tmp.glob("race.mp4.part-*"))) == 2, "both racers received no frames")
                time.sleep(1.05)
                reports = []
                for racer in racers:
                    racer.terminate()
                    line, _ = racer.communicate(timeout=15)
                    assert racer.returncode == 0, "a racing recorder did not finalize"
                    published_path = Path(line.decode().strip())
                    assert published_path.exists() and published_path.stat().st_size > 0, \
                        "a racing recorder reported a path it did not publish"
                    reports.append(published_path)
                # The same base yielded two distinct names: the base and its
                # -001 suffix, whoever won them.
                assert sorted(str(p) for p in reports) == sorted([str(base), str(tmp / "race-001.mp4")]), reports
                for report in reports:
                    assert probe(report) == clean.size
                wait_for_capture_sessions(ipc, 0, "the racers kept their capture sessions")
                assert process.poll() is None
                print("screen recording: concurrent recordings on one timestamp publish distinct names")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            for racer in racers:
                if racer.poll() is None:
                    stop_process(racer)
            stop_process(process)
            log.close()


def run_failed_cleanup():
    """A recorder that fails mid-capture leaves nothing behind, and removes
    nothing it does not own: files already at the destination names — content
    or empty — survive byte for byte, and no staging file leaks."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-fail-") as directory:
        tmp = Path(directory)
        hook = build_failpoints(tmp)
        process, log = spawn_compositor(
            tmp, scale="1", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "LD_PRELOAD": str(hook),
                       "REDIWM_TEST_FAILPOINT": "avformat_write_header"},
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                shots = tmp / "Videos" / "Recordings"
                # Unrelated files squatting on the destination names the
                # recording might take — this second's and the next's. An
                # empty one is exactly the file a naive cleanup would delete.
                now = time.localtime()
                squatters = {}
                for seconds_ahead in (0, 1):
                    name = time.strftime("Recording-%Y-%m-%d_%H-%M-%S.mp4", time.localtime(time.mktime(now) + seconds_ahead))
                    shots.mkdir(parents=True, exist_ok=True)
                    (shots / name).write_bytes(b"someone else's bytes" if seconds_ahead else b"")
                    squatters[shots / name] = b"someone else's bytes" if seconds_ahead else b""
                recording_shortcut(ipc)
                click_picker_button(ipc, "monitor")
                wait_for(lambda: "The screen recorder did not save a video" in json.dumps(ipc.get_notifications()),
                         "the failed recording was not reported")
                wait_for_capture_sessions(ipc, 0, "the failed recorder kept its capture session")
                assert not list(shots.glob("*.part-*")), "a failed recording left its temporary file"
                # Exactly the squatters remain: no new file, nothing removed.
                assert set(shots.glob("*.mp4")) == set(squatters), \
                    "a failed recording created or removed a destination file"
                for squatter, content in squatters.items():
                    assert squatter.exists() and squatter.read_bytes() == content, \
                        f"a failed recording removed or modified {squatter.name}"
                assert not (tmp / "Pictures").exists(), "a failed recording created the screenshot destination"
                assert process.poll() is None
                print("screen recording: failed-capture cleanup touches nothing it does not own")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            stop_process(process)
            log.close()


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(
            tmp, scale="1.5", config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                       "WLR_RENDERER_ALLOW_SOFTWARE": "1"},
        )
        other = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                output = ipc.get_outputs()[0]["name"]
                shots = tmp / "Videos" / "Recordings"
                baseline = tmp / "baseline.png"
                ipc.screenshot(path=str(baseline), output=output)
                clean = Image.open(baseline).convert("RGB")

                # An independent Wayland capture must outlive the taskbar stop
                # button for the RediWM-owned recording.
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                other_path = tmp / "independent.mp4"
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                    connection.connect(str(tmp / display))
                    other = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-recorder"), "--managed", output, str(other_path)],
                        stdin=connection, stdout=log, stderr=log,
                    )
                wait_for_capture_sessions(ipc, 1, "independent capture did not start")

                recording_shortcut(ipc)
                ipc.key_press("Escape")
                assert not shots.exists(), "cancel opened a recording"
                screenshot_shortcut(ipc)
                click_picker_button(ipc, "video")
                assert not shots.exists(), "selecting Video started a recording"
                ipc.move_cursor(120, 180, output=output)
                ipc.pointer_button(272, True)
                ipc.move_cursor(360, 340, output=output)
                ipc.wait_for_frame()
                ipc.pointer_button(272, False)
                wait_for_capture_sessions(ipc, 2, "recording session did not start")
                wait_for(lambda: next(shots.glob("*.part-*"), None), "recorder received no frames")
                # Pure atomic publication: nothing exists at a final name
                # while the .part staging file holds the bytes.
                assert not list(shots.glob("*.mp4")), "unfinished file was published"

                # Make sure the static scene stays on the movie timeline.
                time.sleep(1.05)
                UIDriver(ipc).panel_click("taskbar", "capture_indicator")
                region = wait_for(lambda: next(iter(published(shots)), None), "recording did not save")
                assert RECORDING_NAME.match(region.name), region.name
                assert probe(region, minimum_duration=0.95) == (360, 240), "fractional-scale region has the wrong dimensions"
                png = tmp / "first.png"
                subprocess.run(["ffmpeg", "-v", "error", "-i", str(region),
                                "-frames:v", "1", "-threads", "1", str(png)], check=True, timeout=8)
                first = Image.open(png).convert("RGB")
                expected = clean.crop((180, 270, 540, 510))
                # Lossy compression and the cursor can change a few pixels.
                assert max(ImageStat.Stat(ImageChops.difference(first, expected)).mean) < 7, \
                    "the selected region or picker overlay leaked into the video"
                wait_for_capture_sessions(ipc, 1, "Stop recording interrupted another capture")
                assert other.poll() is None
                other.terminate()
                assert other.wait(timeout=10) == 0
                assert probe(other_path) == clean.size
                wait_for_capture_sessions(ipc, 0, "independent capture did not stop")

                # Lock while full-monitor recording. The compositor must stay
                # responsive, and the encoder should finalize the existing clip.
                recording_shortcut(ipc)
                click_picker_button(ipc, "monitor")
                wait_for_capture_sessions(ipc, 1, "full-monitor recording did not start")
                wait_for(lambda: next(shots.glob("*.part-*"), None), "full-monitor recorder received no frames")
                ipc.key(29, True)
                ipc.key(56, True)
                ipc.key(38, True)
                full = wait_for(lambda: next((p for p in published(shots) if p != region), None),
                                "locking did not finalize the recording")
                assert RECORDING_NAME.match(full.name), full.name
                assert probe(full) == clean.size
                assert not list(shots.glob("*.part-*"))
                assert process.poll() is None
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            if other is not None and other.poll() is None:
                stop_process(other)
            stop_process(process)
            log.close()
    print("screen recording: picker, fractional crop, targeted stop, and lock passed")


def run_window():
    """Qualify exact native window capture rather than screen-region cropping."""
    with tempfile.TemporaryDirectory(prefix="rediwm-window-recording-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        client = tmp / "client"
        process, log = spawn_compositor(
            tmp, scale="1.5", outputs="1", renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
            config_content="[compositor]\nxwayland = false\n[animations]\nenabled = false\n",
            env_extra={"HOME": str(tmp), "XDG_CACHE_HOME": str(tmp / "cache"), "WLR_RENDERER_ALLOW_SOFTWARE": "1"})
        children = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                windows = []
                for app_id, green in (("rediwm.window-video-bottom", False), ("rediwm.window-video-top", True)):
                    child_env = dict(env, CAPTURE_APP_ID=app_id)
                    if green:
                        child_env["CAPTURE_GREEN"] = "1"
                    with (tmp / (app_id + ".log")).open("w") as out:
                        child = subprocess.Popen([str(client)], stdin=subprocess.PIPE, stdout=out,
                                                 stderr=out, text=True, env=child_env)
                    children.append(child)
                    win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == app_id), None),
                                   "window did not map")
                    wait_for(lambda: "presented\n" in (tmp / (app_id + ".log")).read_text(), "window not presented")
                    windows.append(win)
                bottom, top = windows
                assert 0 < top["x"] - bottom["x"] < 200 and 0 < top["y"] - bottom["y"] < 150, windows
                box = ipc.get_window_debug(bottom["id"])["client_box"]
                output = ipc.get_outputs()[0]
                x, y = box["x"] + 10 - output["x"], box["y"] + 10 - output["y"]
                shots = tmp / "Videos" / "Recordings"

                def open_picker():
                    ipc.move_cursor(x, y, output=output["name"])
                    recording_shortcut(ipc)
                    click_picker_button(ipc, "window")

                open_picker()
                ipc.key_press("Escape")
                ipc.wait_for_frame()
                assert not shots.exists()
                open_picker()
                ipc.move_cursor(x, y, output=output["name"])
                ipc.wait_for_frame()
                ipc.pointer_button(272, True)
                ipc.pointer_button(272, False)
                state = wait_for_capture_sessions(ipc, 1, "window recording failed")
                assert state["sessions"] == [{"output": None, "window_id": bottom["id"]}], state
                wait_for(lambda: next(shots.glob("*.part-*"), None), "window has no frames")
                time.sleep(1.1)
                # Selected window closure must finalize without another source.
                children[0].stdin.write("quit\n")
                children[0].stdin.flush()
                movie = wait_for(lambda: next(iter(published(shots)), None), "closing window did not finalize recording")
                assert probe(movie, minimum_duration=.9) == (200, 150), "window raster must be 1x logical client content"
                png = tmp / "first.png"
                subprocess.run(["ffmpeg", "-v", "error", "-i", str(movie), "-frames:v", "1",
                                "-threads", "1", str(png)], check=True, timeout=8)
                with Image.open(png) as image:
                    r, g, b = image.convert("RGB").getpixel((50, 50))
                    assert r > 220 and g < 40 and b < 40, (r, g, b)
                wait_for_capture_sessions(ipc, 0, "window close left capture session")
                assert process.poll() is None
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            for child in children:
                if child.poll() is None:
                    stop_process(child)
            stop_process(process)
            log.close()
    print("window recording: cancel, exact source, occlusion, 1x raster and close finalization passed")


if __name__ == "__main__":
    from recorder_gpu import run_gpu_capture, run_gpu_performance, run_gpu_profile, run_timings

    if "--window" in sys.argv:
        run_window()
    elif "--hdr-capture" in sys.argv:
        run_hdr()
    elif "--software-fallback" in sys.argv:
        run_software_fallback()
    elif "--failpoints" in sys.argv:
        run_failpoints()
    elif "--gpu-capture" in sys.argv:
        run_gpu_capture()
    elif "--gpu-performance" in sys.argv:
        run_gpu_performance()
    elif "--gpu-profile" in sys.argv:
        run_gpu_profile(Path(sys.argv[sys.argv.index("--gpu-profile") + 1]))
    elif "--gpu-endurance" in sys.argv:
        run_timings(qualify=True, gpu=True, duration=120, stress=True)
    elif "--timings" in sys.argv:
        run_timings()
    elif "--frame-costs" in sys.argv:
        run_frame_costs()
    elif "--dmabuf-vaapi" in sys.argv:
        run_dmabuf_vaapi()
    elif "--dmabuf-nvenc" in sys.argv:
        if len(sys.argv) != 3 or sys.argv[1] != "--dmabuf-nvenc":
            sys.exit("usage: tests/recording.py --dmabuf-nvenc /dev/dri/renderDNNN")
        sys.exit(run_dmabuf_nvenc(sys.argv[2]))
    elif "--dmabuf-sync" in sys.argv:
        run_dmabuf_sync()
    elif "--dmabuf-blit" in sys.argv:
        run_dmabuf_blit()
    elif "--xdg-dirs" in sys.argv:
        run_custom_dirs()
        run_failed_cleanup()
    elif "--collision" in sys.argv:
        run_intervening_writer()
        run_concurrent_recordings()
    else:
        run()
        run_custom_dirs()
        run_intervening_writer()
        run_concurrent_recordings()
        run_failed_cleanup()
