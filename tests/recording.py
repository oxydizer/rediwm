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

from capture import get_capture_state, wait_for_capture_sessions
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from screenshot_tool import picker_button_x, screenshot_shortcut, wait_for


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
    """Saved recordings only: a recording in progress reserves its final
    name as an empty file, so a real capture is a non-empty mp4."""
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
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec", "libavutil"],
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
                    fallthrough_case("av_hwframe_ctx_init", "the NV12 frame pool did not initialise")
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


def run_custom_dirs():
    """user-dirs.dirs names the recording destination: XDG_VIDEOS_DIR is
    honored, localized and spaced names included, and the default Videos
    tree is never created beside it."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-xdg-") as directory:
        tmp = Path(directory)
        config = tmp / ".config"
        config.mkdir()
        (config / "user-dirs.dirs").write_text('XDG_VIDEOS_DIR="$HOME/My Films"\n')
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
                shots = tmp / "My Films" / "Recordings"
                recording_shortcut(ipc)
                ipc.click_at(picker_button_x(clean.width, "monitor"), 45)
                wait_for_capture_sessions(ipc, 1, "recording session did not start")
                wait_for(lambda: next(shots.glob("*.part-*"), None), "recorder received no frames")
                assert next(shots.glob("*.mp4"), None) is not None, "recording did not reserve its destination"
                assert not (tmp / "Videos").exists(), "the default destination was created beside the configured one"
                # The shortcut toggles stop; the clip finalizes onto its
                # reservation and names itself.
                recording_shortcut(ipc)
                region = wait_for(lambda: next(iter(published(shots)), None), "recording did not save")
                assert RECORDING_NAME.match(region.name), region.name
                assert probe(region) == clean.size, "configured-destination recording has the wrong dimensions"
                wait_for_capture_sessions(ipc, 0, "recording did not stop")
                assert process.poll() is None
                print("screen recording: configured XDG destination passed")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-10000:])
            raise
        finally:
            stop_process(process)
            log.close()


def run_failed_placeholder():
    """A recorder that fails mid-capture leaves nothing behind: not its
    staged .part file, and not the empty destination reservation."""
    with tempfile.TemporaryDirectory(prefix="rediwm-recording-placeholder-") as directory:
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
                output = ipc.get_outputs()[0]["name"]
                clean_path = tmp / "screen.png"
                ipc.screenshot(path=str(clean_path), output=output)
                width = Image.open(clean_path).width
                shots = tmp / "Videos" / "Recordings"
                recording_shortcut(ipc)
                ipc.click_at(picker_button_x(width, "monitor"), 45)
                wait_for(lambda: "The screen recorder did not save a video" in json.dumps(ipc.get_notifications()),
                         "the failed recording was not reported")
                wait_for_capture_sessions(ipc, 0, "the failed recorder kept its capture session")
                assert not list(shots.glob("*.mp4")), "a failed recording left its reserved destination"
                assert not list(shots.glob("*.part-*")), "a failed recording left its temporary file"
                assert not (tmp / "Pictures").exists(), "a failed recording created the screenshot destination"
                assert process.poll() is None
                print("screen recording: failed-capture placeholder cleanup passed")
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
                logical_width = round(clean.width / 1.5)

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
                ipc.click_at(picker_button_x(logical_width, "video"), 45)
                assert not shots.exists(), "selecting Video started a recording"
                ipc.move_cursor(120, 180, output=output)
                ipc.pointer_button(272, True)
                ipc.move_cursor(360, 340, output=output)
                ipc.wait_for_frame()
                ipc.pointer_button(272, False)
                wait_for_capture_sessions(ipc, 2, "recording session did not start")
                wait_for(lambda: next(shots.glob("*.part-*"), None), "recorder received no frames")
                # The final name is reserved empty for the recording's whole
                # life; only the staged .part file holds bytes until publish.
                placeholder = next(shots.glob("*.mp4"), None)
                assert placeholder is not None and placeholder.stat().st_size == 0, \
                    "recording did not reserve its destination"
                assert RECORDING_NAME.match(placeholder.name), placeholder.name
                assert not published(shots), "unfinished file was published"

                # Make sure the static scene stays on the movie timeline.
                time.sleep(1.05)
                box = get_capture_state(ipc)["indicator"]["box"]
                ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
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
                ipc.click_at(picker_button_x(logical_width, "monitor"), 45)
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


if __name__ == "__main__":
    if "--hdr-capture" in sys.argv:
        run_hdr()
    elif "--software-fallback" in sys.argv:
        run_software_fallback()
    elif "--failpoints" in sys.argv:
        run_failpoints()
    elif "--xdg-dirs" in sys.argv:
        run_custom_dirs()
        run_failed_placeholder()
    else:
        run()
        run_custom_dirs()
        run_failed_placeholder()
