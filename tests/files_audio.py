#!/usr/bin/env python3
"""Files plays audio in rediwm-player: the sidebar player section and the
queue popover, the play button on rows, double click, collapse and Stop.

Runs a headless compositor, Files and the player on a private session bus.
The player is the fixture build (zig build test-files-audio passes it as the
first argument): the same code with miniaudio's null device, paced like
hardware, so nothing reaches host audio. Files starts it as its sibling
`rediwm-player`, as installed. Pass --keep-shots DIR to keep screenshots.
"""
import shutil
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import wave

from files_browser import wait_for

ROOT = Path(__file__).resolve().parents[1]


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(b"".join(struct.pack("<hh", 800, 800) for _ in range(22050 * seconds)))


SONG_X, SONG_Y = 503, 98
LIST_NAME_X, LIST_SONG_Y = 287, 140  # song.wav's name in list view


def run():
    fixture = next(a for a in sys.argv[1:] if not a.startswith("--") and Path(a).is_file())
    keep = sys.argv[sys.argv.index("--keep-shots") + 1] if "--keep-shots" in sys.argv else None
    with tempfile.TemporaryDirectory(prefix="rediwm-files-audio-") as directory:
        tmp = Path(directory)
        os.chmod(directory, 0o700)
        home = tmp / "Home"
        music = home / "Music"
        music.mkdir(parents=True)
        write_tone(music / "song.wav", 30)
        write_tone(music / "z-second.wav", 30)
        for i in range(10):
            shutil.copyfile(music / "song.wav", music / f"zz-{i:02}.wav")
        (music / "notes.txt").write_text("not audio")
        (music / "track.ogg").write_bytes(b"OggS")
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        shutil.copy(ROOT / "zig-out/bin/rediwm-files", bin_dir / "rediwm-files")
        shutil.copy(fixture, bin_dir / "rediwm-player")
        config = tmp / "config.toml"
        config.write_text("")
        config_home = tmp / "config"
        config_home.mkdir()
        data = tmp / "data"
        data.mkdir()
        env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=directory, XDG_DATA_HOME=str(data),
                   XDG_CONFIG_HOME=str(config_home), REDIWM_CONFIG=str(config), WLR_BACKENDS="headless",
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
                p = subprocess.Popen([str(exe), *args],
                                     env=dict(env, **extra), stdout=log, stderr=log)
            processes.append(p)
            return p

        def mpris(prop):
            out = subprocess.run(["busctl", "--user", "get-property", "org.mpris.MediaPlayer2.rediwm",
                                  "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", prop],
                                 env=env, capture_output=True, text=True)
            return out.stdout.strip()

        def status():
            return mpris("PlaybackStatus")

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
                files = start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                win = wait_for(lambda: next(iter(windows()), None), "file manager did not map")
                action("focus_window", {"id": win["id"]})
                time.sleep(.5)

                def box():
                    return request({"version": 1, "command": "get_window_debug", "params": {"id": win["id"]}})["WindowDebug"]["client_box"]

                def move(x, y):
                    b = box()
                    action("move_cursor", {"x": b["x"] + x, "y": b["y"] + y})
                    time.sleep(.2)

                def click(x, y, times=1):
                    move(x, y)
                    for _ in range(times):
                        for pressed in (True, False):
                            action("pointer_button", {"button": 272, "pressed": pressed})
                        time.sleep(.08)
                    time.sleep(.3)

                shots = []

                def shot(name):
                    path = tmp / (name + ".png")
                    action("screenshot", {"path": str(path)})
                    wait_for(path.exists, "no screenshot")
                    time.sleep(.2)
                    if keep:
                        Path(keep).mkdir(parents=True, exist_ok=True)
                        (Path(keep) / (name + ".png")).write_bytes(path.read_bytes())
                    shots.append(path)

                # Grid view by name: notes.txt, song.wav, track.ogg, z-second.wav.
                # song.wav's icon centre, in window-local pixels.
                b = box()
                shot("grid-idle")
                from ipc_client import IPCClient
                with IPCClient(tmp) as ipc:
                    def cursor():
                        return ipc.get_input_state()["cursor_name"]

                    # The player section sits at the sidebar's bottom edge.
                    # At the 960x540 default (208 px sidebar) its rows are the
                    # header 382-414 (playlist toggle left, expand chevron
                    # right), the title, the seek slider, the time, then
                    # Previous/Play/Next/Repeat/Stop on 508-540.
                    found = (SONG_X, SONG_Y)
                    move(*found)
                    assert cursor() == "pointer", "no clickable play overlay over song.wav: " + cursor()
                    shot("grid-hover")
                    # The hit is on the play overlay of one of the audio icons.
                    click(*found)
                    wait_for(lambda: status() == 's "Playing"', "click on the play button did not start playback")
                    assert "song.wav" in mpris("Metadata"), mpris("Metadata")
                    shot("grid-playing")
                    click(*found)
                    wait_for(lambda: status() == 's "Paused"', "second click did not pause")
                    click(*found)
                    wait_for(lambda: status() == 's "Playing"', "third click did not resume")
                    # The sidebar section follows playback and stays usable
                    # while paused.
                    click(73, 524)
                    wait_for(lambda: status() == 's "Paused"', "player section did not pause")
                    # The seek slider spans the sidebar's width under the
                    # title (x 10-198, row 448-478).
                    click(104, 463)
                    wait_for(lambda: int(mpris("Position").split()[1]) > 10_000_000,
                             "slider seek did not move position")
                    # The slider thumb also supports dragging outside its
                    # gutter, without resuming a paused track.
                    move(104, 460)
                    action("pointer_button", {"button": 272, "pressed": True})
                    move(40, 460)
                    action("pointer_button", {"button": 272, "pressed": False})
                    wait_for(lambda: int(mpris("Position").split()[1]) < 10_000_000,
                             "slider drag did not seek backwards")
                    assert status() == 's "Paused"'
                    click(104, 463)
                    wait_for(lambda: int(mpris("Position").split()[1]) > 10_000_000,
                             "slider click did not seek forwards")
                    shot("player-paused")
                    # Previous is the player's (MPRIS CanGoPrevious): the first
                    # track has nothing before it, however long it has played.
                    move(42, 524)
                    assert cursor() != "pointer", "Previous is enabled on the first track"
                    position = int(mpris("Position").split()[1])
                    click(42, 524)
                    time.sleep(.3)
                    assert int(mpris("Position").split()[1]) >= position, "Previous on the first track seeked"
                    assert "song.wav" in mpris("Metadata"), mpris("Metadata")
                    # Navigation must not hide the controls for the current track.
                    click(92, 28)  # Up to Home
                    shot("player-other-folder")
                    assert status() == 's "Paused"'
                    click(24, 398)
                    shot("playlist-region")
                    # The queue wears the sidebar's own card and heading; its
                    # close button sits in the Places lock slot. The source
                    # folder rides the status bar with a note icon while the
                    # queue shows, and hovering it lifts the full path.
                    shot("playlist-card")
                    move(300, 527)
                    time.sleep(.4)
                    assert cursor() == "default", "the source segment is not a click target: " + cursor()
                    shot("playlist-tooltip")
                    move(500, 300)
                    # The close button is the header band's rightmost pointer
                    # target; find it and press it: the normal sidebar returns
                    # without touching playback.
                    close_x = None
                    for x in range(200, 150, -2):
                        move(x, 58)
                        if cursor() == "pointer":
                            close_x = x
                            break
                    assert close_x is not None, "the queue card's close button is not hit-testable"
                    click(close_x, 58)
                    time.sleep(.3)
                    assert status() == 's "Paused"', "closing the queue interrupted playback"
                    click(24, 398)  # the section's toggle brings the queue back
                    time.sleep(.3)
                    # Only supported audio appears: song.wav then z-second.wav.
                    # The queue replaced the sidebar's upper region and keeps
                    # Music even though Files now shows Home (the card's
                    # rows start at y 74, 32 px apart, no cap but the space).
                    click(100, 122)
                    wait_for(lambda: "z-second.wav" in mpris("Metadata"),
                             "playlist did not play the second audio file from Music")
                    # Keyboard navigation reaches tracks below the visible rows.
                    for pressed in (True, False):
                        action("key", {"keycode": 107, "pressed": pressed})  # End
                    shot("playlist-scrolled")
                    for pressed in (True, False):
                        action("key", {"keycode": 28, "pressed": pressed})
                    wait_for(lambda: "zz-09.wav" in mpris("Metadata"),
                             "playlist keyboard navigation did not reach last track")
                    # Escape closes the queue under its own focus and
                    # restores the keyboard focus it took.
                    for pressed in (True, False):
                        action("key", {"keycode": 1, "pressed": pressed})
                    time.sleep(.3)
                    # The last track has no Next; Previous goes back one, and
                    # Next returns.
                    move(104, 524)
                    assert cursor() != "pointer", "Next is enabled on the last track"
                    click(42, 524)
                    wait_for(lambda: "zz-08.wav" in mpris("Metadata"), "Previous did not go back a track")
                    click(104, 524)
                    wait_for(lambda: "zz-09.wav" in mpris("Metadata"), "Next did not advance a track")
                    # Repeat cycles the player's LoopStatus: off, all, one, off.
                    # Repeat all gives the last track a Next.
                    click(135, 524)
                    wait_for(lambda: mpris("LoopStatus") == 's "Playlist"', "Repeat did not turn on repeat all")
                    wait_for(lambda: (move(104, 524), cursor())[1] == "pointer", "Next stayed disabled with repeat all")
                    shot("player-repeat-all")
                    click(135, 524)
                    wait_for(lambda: mpris("LoopStatus") == 's "Track"', "Repeat did not turn on repeat one")
                    shot("player-repeat-one")
                    click(135, 524)
                    wait_for(lambda: mpris("LoopStatus") == 's "None"', "Repeat did not turn off")
                    # The wheel routes by region: over the queue it scrolls
                    # the queue and leaves the file view alone. The queue
                    # still shows, scrolled to the last track.
                    click(24, 398)
                    time.sleep(.4)
                    move(100, 200)
                    action("scroll", {"dx": 0, "dy": -600})
                    time.sleep(.4)
                    click(100, 90)
                    wait_for(lambda: "song.wav" in mpris("Metadata"),
                             "wheel scrolling did not reach the queue")
                    click(73, 524)
                    wait_for(lambda: status() == 's "Paused"', "playlist track did not pause")
                    # A wide window keeps the section in place at the sidebar's
                    # bottom edge.
                    action("set_window_size", {"id": win["id"], "width": 1200, "height": 540})
                    wait_for(lambda: box()["width"] == 1200, "Files did not resize")
                    time.sleep(.5)
                    shot("player-wide")
                    # A narrow window keeps the sidebar (160 px) and the
                    # section: controls centre on y 484, the header on 358.
                    action("set_window_size", {"id": win["id"], "width": 560, "height": 500})
                    wait_for(lambda: box()["width"] == 560, "Files did not resize")
                    time.sleep(.5)
                    shot("player-narrow")
                    # Collapsing keeps playback running and keeps play/pause
                    # in the collapsed header.
                    click(140, 358)
                    time.sleep(.4)
                    assert status() == 's "Paused"', "collapsing the player stopped playback"
                    shot("player-collapsed")
                    click(52, 484)
                    wait_for(lambda: status() == 's "Playing"', "collapsed header did not resume")
                    click(52, 484)
                    wait_for(lambda: status() == 's "Paused"', "collapsed header did not pause")
                    click(140, 484)  # expand again
                    time.sleep(.4)
                    click(49, 484)
                    wait_for(lambda: status() == 's "Playing"', "narrow section did not resume")
                    # Hidden-sidebar playback: below 500 px the pane hides and
                    # the status bar carries the playlist access. The icon
                    # shows the track's file name (no artist metadata exists)
                    # and the filesystem status keeps its space.
                    action("set_window_size", {"id": win["id"], "width": 460, "height": 500})
                    wait_for(lambda: box()["width"] == 460, "Files did not shrink past the sidebar")
                    time.sleep(.5)
                    shot("player-statusbar")
                    move(13, 487)
                    assert cursor() == "pointer", "status-bar playlist icon is not hit-testable: " + cursor()
                    # One click reveals the sidebar (160 px), opens the queue
                    # and expands the player.
                    click(13, 487)
                    time.sleep(.6)
                    shot("player-statusbar-open")
                    # The queue fills the sidebar's region above the section:
                    # eight rows fit at this size. The playing track (song.wav,
                    # after the wheel step) is the first row, so the fourth
                    # visible row is zz-01.
                    click(76, 186)
                    wait_for(lambda: "zz-01.wav" in mpris("Metadata"),
                             "the status bar's playlist did not open the queue")
                    assert status() == 's "Playing"', "opening the queue interrupted playback"
                    click(24, 358)  # the section's playlist toggle dismisses the queue
                    time.sleep(.3)
                    click(142, 484)
                    wait_for(lambda: status() == "", "section Stop did not exit player")
                    shot("player-stopped")
                    action("set_window_size", {"id": win["id"], "width": 960, "height": 540})
                    wait_for(lambda: box()["width"] == 960, "Files did not resize back")
                    time.sleep(.5)
                    click(28, 28)  # Back to Music
                    click(*found)
                    wait_for(lambda: status() == 's "Playing"', "play did not restart")
                    click(73, 524)
                    wait_for(lambda: status() == 's "Paused"', "player section did not pause restarted track")
                    click(73, 524)
                    wait_for(lambda: status() == 's "Playing"', "player section did not resume")
                    click(924, 20)  # list view: the Details toggle
                    time.sleep(.6)
                    shot("list-playing")
                    # Double click plays in the built-in player: z-second.wav is
                    # the fourth row (rows are 32 px, starting at y 132).
                    click(LIST_NAME_X, LIST_SONG_Y + 64, times=2)
                    wait_for(lambda: "z-second.wav" in mpris("Metadata"),
                             "double click did not play another audio file")
                    # Closing Files leaves the player running.
                    action("close_window", {"id": win["id"]})
                    wait_for(lambda: not windows(), "Files did not close")
                    time.sleep(.5)
                    assert status() == 's "Playing"', "playback stopped with Files"
                    subprocess.run(["busctl", "--user", "call", "org.mpris.MediaPlayer2.rediwm",
                                    "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Stop"],
                                   env=env, check=True, capture_output=True)
                    wait_for(lambda: status() == "", "the player did not exit on Stop")

                    # A relaunch maps its window again and renders the
                    # remembered view. Input to a window relaunched after the
                    # previous Files window closed is a pre-existing defect —
                    # https://github.com/oxydizer/rediwm/issues/287 (motion
                    # and painting work; button presses and keys do nothing;
                    # it reproduces at the fe204ce0 baseline) — so activation
                    # coverage runs above, in the first window, and the
                    # original relaunch scenario lives on in the separately
                    # tracked tests/files_relaunch_input.py. The same defect
                    # blocks the explicit-default scenario here: GIO only
                    # reads a default written before the process starts, and
                    # a relaunch is input-dead. The defaults machinery itself
                    # stays covered by tests/files_associations.py.

                    trace_relaunch = "--trace-relaunch-input" in sys.argv

                    def open_files():
                        launch_env = {"WAYLAND_DISPLAY": display}
                        if trace_relaunch:
                            launch_env["WAYLAND_DEBUG"] = "client"
                        start("rediwm-files", str(music), **launch_env)
                        new = wait_for(lambda: next(iter(windows()), None), "file manager did not map")
                        action("focus_window", {"id": new["id"]})
                        time.sleep(.5)
                        return new

                    win = open_files()
                    time.sleep(.5)
                    shot("relaunched")
                    if "--check-relaunch-input" in sys.argv:
                        print(f"Original Files process exit status: {files.poll()}", flush=True)
                        if trace_relaunch:
                            print("Before click:", request({"version": 1, "command": "get_input_state"}), flush=True)
                        click(LIST_NAME_X, LIST_SONG_Y, times=2)
                        if trace_relaunch:
                            # A harmless navigation key distinguishes a lost
                            # wl_keyboard event from a hit-target-only issue.
                            for pressed in (True, False):
                                action("key", {"keycode": 106, "pressed": pressed})
                            print("After click and Right:", request({"version": 1, "command": "get_input_state"}), flush=True)
                        try:
                            wait_for(lambda: status() == 's "Playing"',
                                     "relaunched Files did not start playback")
                        except TimeoutError:
                            if trace_relaunch:
                                shot("relaunched-after-click")
                                title_before = next(iter(windows()))["title"]
                                print("Relaunch title before keyboard navigation:", title_before, flush=True)
                                # Alt+Up navigates independently of the
                                # file-row hit target and audio player.
                                action("key", {"keycode": 56, "pressed": True})
                                for pressed in (True, False):
                                    action("key", {"keycode": 103, "pressed": pressed})
                                action("key", {"keycode": 56, "pressed": False})
                                try:
                                    wait_for(lambda: next(iter(windows()), {}).get("title") != title_before,
                                             "Alt+Up did not navigate", timeout=3)
                                    print("Relaunch keyboard navigation PASS:",
                                          next(iter(windows()))["title"], flush=True)
                                except TimeoutError:
                                    print("Relaunch keyboard navigation FAIL", flush=True)
                                shot("relaunched-after-key")
                                print("Relaunch MPRIS status:", status(), flush=True)
                            raise
                        assert "song.wav" in mpris("Metadata"), mpris("Metadata")
                        print("PASS: relaunched Files accepts content button input", flush=True)
        finally:
            for p in reversed(processes):
                p.terminate()
            for p in processes:
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
            for log in sorted(tmp.glob("*.log")):
                text = log.read_text()
                if "--trace-relaunch-input" in sys.argv and log.name == "rediwm-files.log":
                    incoming = ("wl_pointer#", "wl_keyboard#")
                    events = [
                        line for line in text.splitlines()
                        if any(name in line and any(
                            event in line for event in (".enter(", ".leave(", ".motion(", ".button(", ".key(", ".keymap("))
                            for name in incoming)
                    ]
                    print("== Relaunched Files Wayland input events:", len(events), flush=True)
                    for line in events[-70:]:
                        print(line[:400], flush=True)
                if "--verbose" in sys.argv or sys.exc_info()[0] is not None:
                    print("==", log.name, "\n", text[-2000:])
    print("ok")


if __name__ == "__main__":
    run()
