#!/usr/bin/env python3
"""Visual qualification of the consolidated Files layout.

Captures and pixel-checks the views the layout consolidation plan
requires: the navigation row at its 960 px default and at the 360 px
minimum (nav trio, one wide field whose border wraps the embedded Search
control and its scope chevron, the connected Grid/Details group, one
overflow chevron), the 160 px sidebar player section (expanded and
collapsed, wearing the sidebar card) and the hidden-sidebar status bar
with its media segment. Probes are self-calibrating: each compares
against background sampled from an empty region of the same screenshot,
so they do not depend on the theme.

Needs the audio player fixture (the same one tests/files_audio.py uses,
built by `zig build test-files-audio`) as the first argument, because two
of the views need a playback session. Screenshots land in --shots DIR.
"""
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

from PIL import Image

from files_browser import wait_for

ROOT = Path(__file__).resolve().parents[1]


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(b"".join(struct.pack("<hh", 800, 800) for _ in range(22050 * seconds)))


def probe(image, box, background):
    """Distinct-from-background pixels and their count inside `box`."""
    x0, y0, x1, y1 = box
    lit = 0
    for y in range(y0, y1):
        for x in range(x0, x1):
            pixel = image.getpixel((x, y))
            if sum(abs(a - b) for a, b in zip(pixel, background)) > 45:
                lit += 1
    return lit


def run():
    fixture = next((a for a in sys.argv[1:] if not a.startswith("--") and Path(a).is_file()), None)
    if fixture is None:
        sys.exit("pass the rediwm-player-test fixture path (zig build test-files-audio builds it)")
    shots = None
    if "--shots" in sys.argv:
        shots = Path(sys.argv[sys.argv.index("--shots") + 1])
        shots.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="rediwm-files-visual-") as directory:
        tmp = Path(directory)
        os.chmod(directory, 0o700)
        home = tmp / "Home"
        music = home / "Music"
        music.mkdir(parents=True)
        write_tone(music / "song.wav", 60)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        shutil.copy(ROOT / "zig-out/bin/rediwm-files", bin_dir / "rediwm-files")
        shutil.copy(fixture, bin_dir / "rediwm-player")
        (tmp / "config.toml").write_text("")
        env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=directory, XDG_DATA_HOME=str(tmp / "data"),
                   XDG_CONFIG_HOME=str(tmp / "config"), REDIWM_CONFIG=str(tmp / "config.toml"),
                   WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="1",
                   WLR_RENDERER=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                   REDIWM_SCALE="1", XDG_STATE_HOME=str(tmp / "state"), REDIWM_IPC_AUTOMATION="1")
        # Like tests/files_audio.py: REDIWM_FILES_DEVICES=0 would disable the
        # player link with the devices thread, and this suite needs playback.
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("REDIWM_SOCKET", None)
        env.pop("REDIWM_FILES_DEVICES", None)
        processes = []
        bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                               stdout=subprocess.PIPE, text=True)
        processes.append(bus)
        env["DBUS_SESSION_BUS_ADDRESS"] = bus.stdout.readline().strip()
        env["DBUS_SYSTEM_BUS_ADDRESS"] = env["DBUS_SESSION_BUS_ADDRESS"]

        def start(binary, *args, **extra):
            with (tmp / (binary + ".log")).open("a") as log:
                exe = bin_dir / binary if (bin_dir / binary).exists() else ROOT / "zig-out/bin" / binary
                p = subprocess.Popen([str(exe), *args], env=dict(env, **extra), stdout=log, stderr=log)
            processes.append(p)
            return p

        def status():
            out = subprocess.run(["busctl", "--user", "get-property", "org.mpris.MediaPlayer2.rediwm",
                                  "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "PlaybackStatus"],
                                 env=env, capture_output=True, text=True)
            return out.stdout.strip()

        try:
            start("rediwm")
            paths = wait_for(lambda: list(tmp.glob("rediwm-*.sock")), "IPC unavailable")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(10)
                sock.connect(str(paths[0]))
                reader = sock.makefile("r")

                def request(value):
                    sock.sendall((json.dumps(value) + "\n").encode())
                    result = json.loads(reader.readline())
                    assert "Ok" in result, result
                    return result["Ok"]

                def action(name, params):
                    return request({"version": 1, "command": name, "params": params})

                def windows():
                    return [w for w in request({"version": 1, "command": "windows"}).get("Windows", [])
                            if w["app_id"] == "rediwm-files"]

                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                win = wait_for(lambda: next(iter(windows()), None), "file manager did not map")
                action("focus_window", {"id": win["id"]})
                time.sleep(.5)

                def box():
                    return request({"version": 1, "command": "get_window_debug",
                                    "params": {"id": win["id"]}})["WindowDebug"]["client_box"]

                def move(x, y):
                    b = box()
                    action("move_cursor", {"x": b["x"] + x, "y": b["y"] + y})
                    time.sleep(.15)

                def click(x, y):
                    move(x, y)
                    for pressed in (True, False):
                        action("pointer_button", {"button": 272, "pressed": pressed})
                        time.sleep(.08)
                    time.sleep(.3)

                def resize(width, height):
                    action("set_window_size", {"id": win["id"], "width": width, "height": height})
                    wait_for(lambda: box()["width"] == width, f"Files did not resize to {width}x{height}")
                    time.sleep(.5)

                def shot(name):
                    path = tmp / (name + ".png")
                    action("screenshot", {"path": str(path)})
                    wait_for(path.exists, f"no screenshot {name}")
                    if shots:
                        shutil.copyfile(path, shots / (name + ".png"))
                    return Image.open(path).convert("RGB")

                def window_image(image):
                    b = box()
                    return image.crop((b["x"], b["y"], b["x"] + b["width"], b["y"] + b["height"]))

                # Start playback so the player section and the media segment
                # exist: one click on the card's play overlay, resolved by
                # the entry's identity from the window's snapshot. (The
                # coordinate probes below are this suite's subject: they are
                # the layout spec, kept explicit on purpose.)
                tree = request({"version": 1, "id": 1, "command": "get_client_tree",
                                "params": {"id": win["id"]}})["ClientTree"]["snapshot"]
                overlay = next(b for b in tree["audio_buttons"] if b["name"] == "song.wav")
                r = overlay["rect"]
                click(round(r["x"] + r["w"] / 2), round(r["y"] + r["h"] / 2))
                wait_for(lambda: status() == 's "Playing"', "playback did not start")

                # 0. The default-width navigation row: New, Sort and the
                #    connected Grid/Details group follow the field, whose
                #    border wraps the embedded Search control.
                resize(960, 500)
                image = window_image(shot("nav-960"))
                toolbar_bg = image.getpixel((60, 2))
                field_ink = probe(image, (110, 8, 600, 34), toolbar_bg)
                search_ink = probe(image, (746, 8, 788, 34), toolbar_bg)
                field_edge = probe(image, (780, 8, 792, 34), toolbar_bg)
                group_ink = probe(image, (872, 8, 898, 34), toolbar_bg)
                details_ink = probe(image, (900, 8, 948, 34), toolbar_bg)
                assert field_ink > 60, f"960 px field frame missing ({field_ink} px)"
                assert search_ink > 4, f"embedded Search missing at 960 px ({search_ink} px)"
                assert field_edge > 2, f"field border does not wrap the Search control ({field_edge} px)"
                assert group_ink > 4, f"Grid half of the view group missing ({group_ink} px)"
                assert details_ink > 8, f"Details half of the view group missing ({details_ink} px)"

                # 1. The 360 px navigation row: the field keeps its minimum
                #    with the Search control inside the border, and one
                #    overflow chevron folds the rest.
                resize(360, 500)
                image = window_image(shot("nav-360"))
                toolbar_bg = image.getpixel((160, 2))
                field_ink = probe(image, (110, 8, 280, 34), toolbar_bg)
                search_ink = probe(image, (270, 8, 306, 34), toolbar_bg)
                field_edge = probe(image, (305, 8, 312, 34), toolbar_bg)
                overflow_ink = probe(image, (322, 8, 346, 34), toolbar_bg)
                gap_ink = probe(image, (314, 8, 319, 34), toolbar_bg)
                assert field_ink > 60, f"360 px field frame missing ({field_ink} px)"
                assert search_ink > 4, f"embedded Search missing at 360 px ({search_ink} px)"
                assert field_edge > 2, f"field border does not wrap the Search control at 360 px ({field_edge} px)"
                assert overflow_ink > 4, f"overflow chevron missing ({overflow_ink} px)"
                assert gap_ink <= 2, f"unexpected ink between field and overflow at 360 px ({gap_ink} px)"

                # 2. The 160 px sidebar player: expanded, then collapsed,
                #    with playback continuing. The section wears the same
                #    quiet card as the Drives and Git sections.
                resize(560, 500)
                image = window_image(shot("player-160"))

                def sidebar_background(img):
                    # The sidebar's leftmost margin never holds text or icons.
                    counts = {}
                    for y in range(60, 340):
                        pixel = img.getpixel((2, y))
                        counts[pixel] = counts.get(pixel, 0) + 1
                    return max(counts, key=counts.get)

                sidebar_bg = sidebar_background(image)
                section_ink = probe(image, (10, 346, 150, 498), sidebar_bg)
                assert section_ink > 150, f"expanded player section missing at 160 px ({section_ink} px)"
                # Both states keep the playlist toggle at the left end and
                # the expand chevron at the right.
                header_left = probe(image, (10, 346, 42, 374), sidebar_bg)
                header_right = probe(image, (118, 346, 154, 374), sidebar_bg)
                assert header_left > 4, f"playlist toggle missing at the expanded header's left end ({header_left} px)"
                assert header_right > 3, f"expand chevron missing at the expanded header's right end ({header_right} px)"
                assert status() == 's "Playing"', "playback stopped while qualifying the section"
                click(140, 358)  # collapse (the expand chevron, at the right end)
                time.sleep(.4)
                image = window_image(shot("player-160-collapsed"))
                sidebar_bg = sidebar_background(image)
                header_ink = probe(image, (8, 476, 152, 498), sidebar_bg)
                # Collapsed, the section is its 26 px card at the window's
                # bottom edge, level with the status bar beside it; the rows
                # above it are the restored sidebar.
                bar_bg = image.getpixel((300, 489))
                bar_divider = probe(image, (200, 471, 320, 477), bar_bg)
                header_left = probe(image, (10, 476, 66, 498), sidebar_bg)
                header_right = probe(image, (118, 476, 154, 498), sidebar_bg)
                assert header_ink > 30, f"collapsed header missing ({header_ink} px)"
                assert bar_divider > 40, f"collapsed band is not level with the status bar ({bar_divider} px)"
                assert header_left > 5, f"collapsed header's left controls missing ({header_left} px)"
                assert header_right > 3, f"collapsed expand chevron missing at the right end ({header_right} px)"
                assert status() == 's "Playing"', "collapsing stopped playback"
                click(140, 484)  # expand again (still the right end)
                time.sleep(.4)

                # 3. The hidden-sidebar status bar: the media segment at the
                #    left end, the terminal icon at the right, one click
                #    reveals the pane and the queue without interrupting.
                resize(460, 500)
                time.sleep(.5)
                image = window_image(shot("statusbar-460"))
                bar_bg = image.getpixel((300, 487))
                icon_ink = probe(image, (5, 477, 21, 497), bar_bg)
                label_ink = probe(image, (26, 477, 140, 497), bar_bg)
                terminal_ink = probe(image, (image.width - 30, 477, image.width - 6, 497), bar_bg)
                assert icon_ink > 4, f"media segment icon missing ({icon_ink} px)"
                assert label_ink > 10, f"media label missing ({label_ink} px)"
                assert terminal_ink > 4, f"terminal icon missing ({terminal_ink} px)"
                assert status() == 's "Playing"', "the hidden sidebar interrupted playback"
                click(13, 487)
                time.sleep(.6)
                image = window_image(shot("statusbar-460-revealed"))
                sidebar_bg = image.getpixel((80, 100))
                # The queue is the sidebar's card now: the uppercase heading,
                # the close button in the Places lock slot, and the row
                # margins all sit inside the region.
                queue_ink = probe(image, (8, 44, 152, 300), sidebar_bg)
                assert queue_ink > 100, f"the reveal did not open the queue card ({queue_ink} px)"
                # While the queue shows, its source folder rides the status
                # bar: a note icon and the basename after the statistics.
                bar_bg = image.getpixel((image.width - 56, 490))
                source_ink = probe(image, (208, 477, 300, 497), bar_bg)
                assert source_ink > 4, f"the playlist source segment is missing ({source_ink} px)"
                assert status() == 's "Playing"', "the reveal interrupted playback"
            print("visual qualification passed")
        finally:
            for p in reversed(processes):
                p.terminate()
            for p in processes:
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
            if "--verbose" in sys.argv or sys.exc_info()[0] is not None:
                for log in sorted(tmp.glob("*.log")):
                    print("==", log.name, "\n", log.read_text()[-1500:])


if __name__ == "__main__":
    run()
