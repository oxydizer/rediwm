#!/usr/bin/env python3
"""Relaunched Files windows must keep taking button input (audio scenario).

Regression scenario for https://github.com/oxydizer/rediwm/issues/287,
preserved from tests/files_audio.py's original reopen step: after a
first window played audio (so the process owned a player link and a
queue), was switched to list view and closed, and the player was
stopped, a relaunched Files window painted and answered pointer motion
but ignored button presses and keys. This suite keeps that exact
scenario; it fails while the issue is open and turns into the relaunch
regression when the fix lands.

The player fixture is the same one tests/files_audio.py uses; build it
with `zig build test-files-audio` (or pass any rediwm-player-test path as
the first argument). Runs a private headless compositor and session bus;
nothing reaches host audio.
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

from files_browser import wait_for

ROOT = Path(__file__).resolve().parents[1]
ISSUE = "https://github.com/oxydizer/rediwm/issues/287"

GRID_PLAY_X, GRID_PLAY_Y = 503, 98  # audio play overlay in grid view
LIST_NAME_X, LIST_SONG_Y = 287, 140  # song.wav's row in list view


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(b"".join(struct.pack("<hh", 800, 800) for _ in range(22050 * seconds)))


def run():
    fixture = next((a for a in sys.argv[1:] if not a.startswith("--") and Path(a).is_file()), None)
    if fixture is None:
        sys.exit("pass the rediwm-player-test fixture path (zig build test-files-audio builds it)")
    with tempfile.TemporaryDirectory(prefix="rediwm-files-relaunch-") as directory:
        tmp = Path(directory)
        os.chmod(directory, 0o700)
        home = tmp / "Home"
        music = home / "Music"
        music.mkdir(parents=True)
        write_tone(music / "song.wav", 30)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        shutil.copy(ROOT / "zig-out/bin/rediwm-files", bin_dir / "rediwm-files")
        shutil.copy(fixture, bin_dir / "rediwm-player")
        config = tmp / "config.toml"
        config.write_text("")
        data = tmp / "data"
        data.mkdir()
        env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=directory, XDG_DATA_HOME=str(data),
                   XDG_CONFIG_HOME=str(tmp / "config"), REDIWM_CONFIG=str(config), WLR_BACKENDS="headless",
                   WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                   REDIWM_SCALE="1", XDG_STATE_HOME=str(tmp / "state"), REDIWM_IPC_AUTOMATION="1")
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

        def mpris_call(member):
            return subprocess.run(["busctl", "--user", "call", "org.mpris.MediaPlayer2.rediwm",
                                   "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", member],
                                  env=env, check=True, capture_output=True)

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

                def launch():
                    start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                    win = wait_for(lambda: next(iter(windows()), None), "file manager did not map")
                    action("focus_window", {"id": win["id"]})
                    time.sleep(.5)
                    return win

                def box_for(win):
                    return request({"version": 1, "command": "get_window_debug",
                                    "params": {"id": win["id"]}})["WindowDebug"]["client_box"]

                def click_at(box, x, y, times=1):
                    action("move_cursor", {"x": box["x"] + x, "y": box["y"] + y})
                    time.sleep(.2)
                    for _ in range(times):
                        for pressed in (True, False):
                            action("pointer_button", {"button": 272, "pressed": pressed})
                            time.sleep(.08)
                        time.sleep(.3)
                    time.sleep(.3)

                # The first window: play (so the process owns a link and a
                # queue), switch to list view, then close with the player
                # running and stop it — the exact state the defect needs.
                win = launch()
                click_at(box_for(win), GRID_PLAY_X, GRID_PLAY_Y)
                wait_for(lambda: status() == 's "Playing"', "the first window did not start playback")
                click_at(box_for(win), 924, 20)   # list view: the Details toggle
                time.sleep(.4)
                action("close_window", {"id": win["id"]})
                wait_for(lambda: not windows(), "Files did not close")
                assert status() == 's "Playing"', "playback stopped with Files"
                mpris_call("Stop")
                wait_for(lambda: status() == "", "the player did not exit on Stop")

                # The original reopen step: the relaunch must still take
                # content input — a double click on song.wav's row plays it.
                win = launch()
                click_at(box_for(win), LIST_NAME_X, LIST_SONG_Y, times=2)
                try:
                    wait_for(lambda: status() == 's "Playing"', "double click did not play the file", timeout=4)
                    print("PASS: the relaunched window takes content button input")
                except TimeoutError:
                    print(f"FAIL: the relaunched window ignores content button input — regression {ISSUE}")
                    raise SystemExit(1)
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
