#!/usr/bin/env python3
"""Relaunched Files windows must keep taking button input (audio scenario).

Regression guard for https://github.com/oxydizer/rediwm/issues/287,
preserved from tests/files_audio.py's original reopen step: after a first
window played audio (so the process owned a player link and a queue), was
switched to list view and closed, and the player was stopped, a relaunched
Files window painted and answered pointer motion but ignored button presses
and keys. The #287 investigation established that pointer and keyboard
events do reach the relaunched client and Alt+Up navigates; the remaining
question was whether mouse-driven application actions and audio activation
work. Every target here is resolved by identity through the window's
client inspection snapshot (issue #338), so the answer no longer depends
on hardcoded row coordinates: the suite proves, with real input, that the
original process exits, a fresh process maps a new window, mouse-driven
selection and navigation act, keyboard navigation acts, and audio
activation plays.

The player fixture is the same one tests/files_audio.py uses; build it
with `zig build test-files-audio` (or pass any rediwm-player-test path as
the first argument). Runs a private headless compositor and session bus;
nothing reaches host audio. Pass --width/--height to qualify another
supported layout configuration (default 960x540).
"""
from wayland_test_socket import wayland_display_name
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

from files_browser import wait_for
from ipc_client import IPCClient
from ui_driver import UIDriver

ROOT = Path(__file__).resolve().parents[1]
ISSUE = "https://github.com/oxydizer/rediwm/issues/287"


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
    width = int(sys.argv[sys.argv.index("--width") + 1]) if "--width" in sys.argv else 960
    height = int(sys.argv[sys.argv.index("--height") + 1]) if "--height" in sys.argv else 540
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

        def mpris(prop):
            out = subprocess.run(["busctl", "--user", "get-property", "org.mpris.MediaPlayer2.rediwm",
                                  "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", prop],
                                 env=env, capture_output=True, text=True)
            return out.stdout.strip()

        def status():
            return mpris("PlaybackStatus")

        def metadata():
            return mpris("Metadata")

        try:
            start("rediwm")
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)

                def tap(keycode):
                    ipc.key(keycode, True)
                    ipc.key(keycode, False)

                def settle():
                    """The eased sidebar width at rest: two snapshots in a
                    row with the same viewport edge, bounded."""
                    deadline = time.monotonic() + 5
                    last = -1.0
                    while time.monotonic() < deadline:
                        x = ui.client_snapshot(win)["viewport"]["x"]
                        if x == last:
                            return
                        last = x
                        time.sleep(.12)
                    raise TimeoutError("the sidebar width never settled")

                display = wayland_display_name(tmp)

                def launch():
                    """A fresh Files process on Music, its window found by
                    identity, sized to the configuration under test."""
                    proc = start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                    found = ui.client_window(app_id="rediwm-files")
                    ui.client_focus(found)
                    ipc.action("set_window_size", {"id": found["id"], "width": width, "height": height})
                    wait_for(lambda: ipc.get_window_debug(found["id"])["client_box"]["width"] == width,
                             f"Files did not resize to {width}x{height}")
                    ipc.wait_for("window_geometry_settled", window_id=found["id"])
                    return proc, found

                # The first window: play (so the process owns a link and a
                # queue), switch to list view, then close with the player
                # running and stop it — the exact state the defect needed.
                files, win = launch()
                settle()
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="Music to appear")
                ui.client_click(win, {"audio_button": {"name": "song.wav"}})
                wait_for(lambda: status() == 's "Playing"', "the first window did not start playback")
                assert "song.wav" in metadata(), metadata()
                print("PASS: the first window starts playback from the row's play overlay", flush=True)
                ui.client_click(win, "list")
                ui.wait_client(win, lambda s: s["list_view"] is True, what="list view")
                ipc.close_window(win["id"])
                wait_for(lambda: not [w for w in ipc.get_windows()
                                      if w["app_id"] == "rediwm-files"], "Files did not close")
                # The original process itself must be gone, not just its
                # window: a fresh process has to map the next one.
                wait_for(lambda: files.poll() is not None,
                         "the original Files process did not exit after its last window closed", timeout=15)
                assert status() == 's "Playing"', "playback stopped with Files"
                print("PASS: the original process exits; the player outlives it", flush=True)
                mpris_call("Stop")
                wait_for(lambda: status() == "", "the player did not exit on Stop")

                # The original reopen step: a fresh process maps a new
                # window and must still take content input.
                relaunched, win = launch()
                assert relaunched.pid != files.pid, "the relaunched process is the original"
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="the relaunched window's view")
                assert len(ui.client_snapshot(win)["entries"]) > 0, "the relaunched window lists no entries"
                print("PASS: a fresh process maps a new window that answers inspection", flush=True)

                # Mouse-driven selection, through real pointer input with an
                # observable application result (single-click open is Files'
                # default: Ctrl+click selects without opening).
                ipc.key(29, True)
                ui.client_click(win, {"entry": {"name": "song.wav"}})
                ipc.key(29, False)
                ui.wait_client(win, lambda s: any(e["selected"] and e["name"] == "song.wav"
                                                  for e in s["entries"]),
                               what="mouse selection of song.wav")
                # Mouse-driven navigation: the toolbar's Up and the
                # sidebar's Music place row, each observed in the view.
                ui.client_click(win, "up")
                ui.wait_client(win, lambda s: s["folder"] == str(home), what="mouse Up to Home")
                ui.client_click(win, {"sidebar": {"id": str(music)}})
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="the Music place row")
                print("PASS: the relaunched window takes mouse-driven selection and navigation", flush=True)

                # Keyboard navigation, observed in the view: Alt+Up leaves
                # Music, and Down+Enter re-enters it from Home.
                ipc.key(56, True)
                tap(103)
                ipc.key(56, False)
                ui.wait_client(win, lambda s: s["folder"] == str(home), what="Alt+Up to Home")
                tap(103)  # Down: Home's only entry is Music
                tap(28)   # Enter
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="Down+Enter back to Music")
                print("PASS: the relaunched window takes keyboard navigation", flush=True)

                # Audio activation, independently: a double click on
                # song.wav's row plays it in the built-in player.
                ui.client_double_click(win, {"entry": {"name": "song.wav"}})
                wait_for(lambda: status() == 's "Playing"', "double click did not play the file")
                assert "song.wav" in metadata(), metadata()
                print(f"PASS: the relaunched window activates audio playback — regression {ISSUE} "
                      "is not reproducible with identity-resolved targets", flush=True)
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
