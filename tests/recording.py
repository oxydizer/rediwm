#!/usr/bin/env python3
"""Record real Wayland frames from the desktop picker and verify the saved MP4s."""
import json
import socket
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


def recording_shortcut(ipc):
    ipc.key(29, True)
    ipc.key(42, True)
    ipc.key_down_up(19)
    ipc.key(42, False)
    ipc.key(29, False)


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
                shots = tmp / "Videos"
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
                assert not list(shots.glob("*.mp4")), "unfinished file was published"

                # Make sure the static scene stays on the movie timeline.
                time.sleep(1.05)
                box = get_capture_state(ipc)["indicator"]["box"]
                ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                region = wait_for(lambda: next(shots.glob("*.mp4"), None), "recording did not save")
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
                full = wait_for(lambda: next((p for p in shots.glob("*.mp4") if p != region), None),
                                "locking did not finalize the recording")
                assert probe(full) == clean.size
                assert not list(shots.glob("*.part-*"))
                assert process.poll() is None
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-10000:])
            raise
        finally:
            if other is not None and other.poll() is None:
                stop_process(other)
            stop_process(process)
            log.close()
    print("screen recording: picker, fractional crop, targeted stop, and lock passed")


if __name__ == "__main__":
    run()
