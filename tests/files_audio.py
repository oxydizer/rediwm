#!/usr/bin/env python3
"""Files plays audio in rediwm-player: the sidebar player section and the
queue popover, the play button on rows, double click, collapse and Stop.

Every pointer interaction resolves its target through the window's client
inspection snapshot (UIDriver's strict `client_*` helpers, issue #338):
toolbar actions, the play overlay on a row, the player section's controls,
queue rows by track path and the status bar's playlist icon are all located
by identity on fresh geometry, so a layout change that keeps the behaviour
keeps this suite green. No fixed window-local coordinates remain.

Runs a headless compositor, Files and the player on a private session bus.
The player is the fixture build (zig build test-files-audio passes it as the
first argument): the same code with miniaudio's null device, paced like
hardware, so nothing reaches host audio. Files starts it as its sibling
`rediwm-player`, as installed. Pass --keep-shots DIR to keep screenshots.
"""
from wayland_test_socket import wayland_display_name
import shutil
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import struct
import wave

from files_browser import wait_for
from ipc_client import IPCClient
from ui_driver import UIDriver, ClientTargetError

ROOT = Path(__file__).resolve().parents[1]


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(b"".join(struct.pack("<hh", 800, 800) for _ in range(22050 * seconds)))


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

        def position_us():
            return int(mpris("Position").split()[1])

        try:
            start("rediwm")
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)

                def shot(name):
                    path = tmp / (name + ".png")
                    ipc.screenshot(path=str(path))
                    wait_for(path.exists, "no screenshot")
                    if keep:
                        Path(keep).mkdir(parents=True, exist_ok=True)
                        (Path(keep) / (name + ".png")).write_bytes(path.read_bytes())

                def tap(keycode):
                    ipc.key(keycode, True)
                    ipc.key(keycode, False)

                def settle():
                    """Wait for the eased sidebar width to stop moving: the
                    client's own geometry (the viewport's left edge) two
                    snapshots in a row, bounded — never a fixed sleep."""
                    deadline = time.monotonic() + 5
                    last = -1.0
                    while time.monotonic() < deadline:
                        x = ui.client_snapshot(win)["viewport"]["x"]
                        if x == last:
                            return
                        last = x
                        time.sleep(.12)
                    raise TimeoutError("the sidebar width never settled")

                def resize(width, height):
                    ipc.action("set_window_size", {"id": win["id"], "width": width, "height": height})
                    wait_for(lambda: ipc.get_window_debug(win["id"])["client_box"]["width"] == width,
                             f"Files did not resize to {width}x{height}")
                    ipc.wait_for("window_geometry_settled", window_id=win["id"])
                    settle()

                def player_control(control_id):
                    """The control's current description, straight from a
                    fresh snapshot (the same enabled gate hit testing uses)."""
                    snap = ui.client_snapshot(win)
                    return next(c for c in snap["player_controls"] if c["id"] == control_id)

                display = wayland_display_name(tmp)
                files = start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                win = ui.client_window(app_id="rediwm-files")
                ui.client_focus(win)
                settle()
                shot("grid-idle")

                # Grid view by name: notes.txt, song.wav, track.ogg, z-second.wav.
                # The play overlay on song.wav's row, resolved by the entry's
                # own identity on fresh geometry.
                song = {"audio_button": {"name": "song.wav"}}
                ui.client_hover(win, song)
                shot("grid-hover")
                # The hit is on the play overlay of the audio icon.
                ui.client_click(win, song)
                wait_for(lambda: status() == 's "Playing"', "click on the play button did not start playback")
                assert "song.wav" in mpris("Metadata"), mpris("Metadata")
                shot("grid-playing")
                # The overlay on the current track toggles playback.
                ui.client_click(win, song)
                wait_for(lambda: status() == 's "Paused"', "second click did not pause")
                ui.client_click(win, song)
                wait_for(lambda: status() == 's "Playing"', "third click did not resume")
                # The sidebar section follows playback and stays usable
                # while paused.
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Paused"', "player section did not pause")
                # The seek slider under the title: a click at its center
                # seeks to the track's middle.
                ui.client_click(win, {"player": "slider"})
                wait_for(lambda: position_us() > 10_000_000,
                         "slider seek did not move position")
                # The thumb also seeks when the drag ends outside the
                # slider's own rect: the grab belongs to the slider, so a
                # release over the playlist toggle seeks instead of toggling.
                ui.client_drag(win, {"player": "slider"}, {"player": "playlist"})
                wait_for(lambda: position_us() < 10_000_000,
                         "slider drag did not seek backward")
                assert status() == 's "Paused"'
                ui.client_click(win, {"player": "slider"})
                wait_for(lambda: position_us() > 10_000_000,
                         "slider click did not seek forward")
                shot("player-paused")
                # Previous is the player's (MPRIS CanGoPrevious): the first
                # track has nothing before it, however long it has played.
                # The snapshot's enabled flag is the same gate the hit test
                # consults, the strict helper refuses the target, and a real
                # click at the disabled control's own rect does nothing.
                previous = player_control("previous")
                assert previous["enabled"] is False, "Previous is enabled on the first track"
                try:
                    ui.client_click(win, {"player": "previous"})
                    raise AssertionError("a disabled control must refuse the click")
                except ClientTargetError as err:
                    assert "disabled target" in str(err), err
                position = position_us()
                x, y = ui.client_point(win, previous)
                ipc.move_cursor(x, y)
                time.sleep(.15)
                ipc.pointer_button(0x110, True)
                ipc.pointer_button(0x110, False)
                time.sleep(.3)
                assert position_us() >= position, "Previous on the first track seeked"
                assert "song.wav" in mpris("Metadata"), mpris("Metadata")
                # Navigation must not hide the controls for the current track.
                ui.client_click(win, "up")
                ui.wait_client(win, lambda s: s["folder"] == str(home), what="Up to Home")
                shot("player-other-folder")
                assert status() == 's "Paused"'
                snap = ui.client_snapshot(win)
                assert snap["player_section"] is not None, "the player section vanished in another folder"
                # The queue popover replaces the sidebar's places; its close
                # button is the header band's rightmost pointer target.
                ui.client_click(win, {"player": "playlist"})
                ui.wait_client(win, lambda s: len(s["playlist"]) > 0, what="the queue to open")
                shot("playlist-region")
                # The queue wears the sidebar's own card and heading; the
                # source folder rides the status bar with a note icon while
                # the queue shows. The segment itself is a tooltip region,
                # not an actionable control: it is deliberately absent from
                # the snapshot's actionable regions, and its hover artwork
                # belongs to the layout pixel qualification.
                shot("playlist-card")
                # Press the described close button: the normal sidebar
                # returns without touching playback.
                ui.client_click(win, {"playlist_close": "close"})
                ui.wait_client(win, lambda s: len(s["playlist"]) == 0, what="the queue to close")
                assert status() == 's "Paused"', "closing the queue interrupted playback"
                ui.client_click(win, {"player": "playlist"})  # the toggle brings the queue back
                ui.wait_client(win, lambda s: len(s["playlist"]) > 0, what="the queue to reopen")
                # Only supported audio appears: song.wav then z-second.wav.
                # The queue keeps Music even though Files now shows Home.
                ui.client_click(win, {"playlist": {"path": str(music / "z-second.wav")}})
                wait_for(lambda: "z-second.wav" in mpris("Metadata"),
                         "playlist did not play the second audio file from Music")
                # Keyboard navigation reaches tracks below the visible rows.
                tap(107)  # End
                shot("playlist-scrolled")
                tap(28)    # Enter
                wait_for(lambda: "zz-09.wav" in mpris("Metadata"),
                         "playlist keyboard navigation did not reach last track")
                # Escape closes the queue under its own focus and
                # restores the keyboard focus it took.
                tap(1)
                ui.wait_client(win, lambda s: len(s["playlist"]) == 0, what="Escape to close the queue")
                # The last track has no Next; Previous goes back one, and
                # Next returns.
                assert player_control("next")["enabled"] is False, "Next is enabled on the last track"
                ui.client_click(win, {"player": "previous"})
                wait_for(lambda: "zz-08.wav" in mpris("Metadata"), "Previous did not go back a track")
                ui.client_click(win, {"player": "next"})
                wait_for(lambda: "zz-09.wav" in mpris("Metadata"), "Next did not advance a track")
                # Repeat cycles the player's LoopStatus: off, all, one, off.
                # Repeat all gives the last track a Next.
                ui.client_click(win, {"player": "repeat"})
                wait_for(lambda: mpris("LoopStatus") == 's "Playlist"', "Repeat did not turn on repeat all")
                ui.wait_client(win, lambda s: next(c for c in s["player_controls"]
                                                   if c["id"] == "next")["enabled"],
                               what="Next to be enabled with repeat all")
                shot("player-repeat-all")
                ui.client_click(win, {"player": "repeat"})
                wait_for(lambda: mpris("LoopStatus") == 's "Track"', "Repeat did not turn on repeat one")
                shot("player-repeat-one")
                ui.client_click(win, {"player": "repeat"})
                wait_for(lambda: mpris("LoopStatus") == 's "None"', "Repeat did not turn off")
                # The wheel routes by region: over a queue row it scrolls
                # the queue and leaves the file view alone. The queue still
                # shows, scrolled to the last track.
                ui.client_click(win, {"player": "playlist"})
                ui.wait_client(win, lambda s: len(s["playlist"]) > 0, what="the queue to reopen")
                for _ in range(6):
                    snap = ui.client_snapshot(win)
                    if any(row["path"] == str(music / "song.wav") for row in snap["playlist"]):
                        break
                    # Scroll over the queue's own rows, whichever is on
                    # screen: the target is a queue row, never a point.
                    row = snap["playlist"][-1]
                    ui.client_scroll(win, {"playlist": {"path": row["path"]}}, dy=-600)
                ui.client_click(win, {"playlist": {"path": str(music / "song.wav")}})
                wait_for(lambda: "song.wav" in mpris("Metadata"),
                         "wheel scrolling did not reach the queue")
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Paused"', "playlist track did not pause")
                # A wide window keeps the section at the sidebar's bottom
                # edge, and a narrow one keeps the sidebar and the section.
                resize(1200, 540)
                shot("player-wide")
                resize(560, 500)
                shot("player-narrow")
                # Collapsing keeps playback running and keeps play/pause
                # in the collapsed header.
                ui.client_click(win, {"player": "expand"})
                wait_for(lambda: len(ui.client_snapshot(win)["player_controls"]) <= 3,
                         "the section did not collapse")
                assert status() == 's "Paused"', "collapsing the player stopped playback"
                shot("player-collapsed")
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Playing"', "collapsed header did not resume")
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Paused"', "collapsed header did not pause")
                ui.client_click(win, {"player": "expand"})  # expand again
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Playing"', "narrow section did not resume")
                # Hidden-sidebar playback: below 500 px the pane hides and
                # the status bar carries the playlist access. The icon shows
                # the track's file name (no artist metadata exists) and the
                # filesystem status keeps its space.
                resize(460, 500)
                shot("player-statusbar")
                # One click reveals the sidebar (160 px), opens the queue
                # and expands the player.
                ui.wait_client(win, lambda s: any(c["id"] == "playlist_media"
                                                 for c in s["status_segments"]),
                               what="the status bar's playlist icon")
                ui.client_click(win, {"status": "playlist_media"})
                ui.wait_client(win, lambda s: len(s["playlist"]) > 0 and s["player_section"] is not None,
                               what="the status bar to open the queue")
                shot("player-statusbar-open")
                # The queue fills the sidebar's region above the section.
                # The playing track (song.wav, after the wheel step) is the
                # first row, so the fourth visible row is zz-01.
                ui.client_click(win, {"playlist": {"path": str(music / "zz-01.wav")}})
                wait_for(lambda: "zz-01.wav" in mpris("Metadata"),
                         "the status bar's playlist did not open the queue")
                assert status() == 's "Playing"', "opening the queue interrupted playback"
                ui.client_click(win, {"player": "playlist"})  # the toggle dismisses the queue
                ui.wait_client(win, lambda s: len(s["playlist"]) == 0, what="the queue to dismiss")
                ui.client_click(win, {"player": "stop"})
                wait_for(lambda: status() == "", "section Stop did not exit player")
                ui.wait_client(win, lambda s: s["player_section"] is None, what="the section to leave")
                shot("player-stopped")
                resize(960, 540)
                ui.client_click(win, "back")
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="Back to Music")
                # The overlay starts playback again after Stop.
                ui.client_click(win, song)
                wait_for(lambda: status() == 's "Playing"', "play did not restart")
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Paused"', "player section did not pause restarted track")
                ui.client_click(win, {"player": "play"})
                wait_for(lambda: status() == 's "Playing"', "player section did not resume")
                ui.client_click(win, "list")
                ui.wait_client(win, lambda s: s["list_view"] is True, what="list view")
                shot("list-playing")
                # Double click plays in the built-in player.
                ui.client_double_click(win, {"entry": {"name": "z-second.wav"}})
                wait_for(lambda: "z-second.wav" in mpris("Metadata"),
                         "double click did not play another audio file")
                # Closing Files leaves the player running.
                ipc.close_window(win["id"])
                wait_for(lambda: not [w for w in ipc.get_windows()
                                      if w["app_id"] == "rediwm-files"], "Files did not close")
                assert status() == 's "Playing"', "playback stopped with Files"
                subprocess.run(["busctl", "--user", "call", "org.mpris.MediaPlayer2.rediwm",
                                "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Stop"],
                               env=env, check=True, capture_output=True)
                wait_for(lambda: status() == "", "the player did not exit on Stop")

                # A relaunch maps its window again and renders the
                # remembered view. Input to a window relaunched after the
                # previous Files window closed was the subject of
                # https://github.com/oxydizer/rediwm/issues/287: the
                # original report's "input-dead" relaunch traced to stale
                # test coordinates, and the relaunched window's mouse,
                # keyboard and audio activation are qualified by identity in
                # the separately tracked tests/files_relaunch_input.py.
                # This suite keeps its activation coverage in the first
                # window and only verifies the relaunch maps and renders.
                # The same relaunch blocks the explicit-default scenario
                # here: GIO only reads a default written before the process
                # starts. The defaults machinery itself stays covered by
                # tests/files_associations.py.

                def open_files():
                    start("rediwm-files", str(music), WAYLAND_DISPLAY=display)
                    new = ui.client_window(app_id="rediwm-files")
                    assert new["id"] != win["id"], "the relaunched window reused the old id"
                    ui.client_focus(new)
                    return new

                win = open_files()
                ui.wait_client(win, lambda s: s["folder"] == str(music), what="the relaunched window's view")
                shot("relaunched")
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
                if "--verbose" in sys.argv or sys.exc_info()[0] is not None:
                    print("==", log.name, "\n", text[-2000:])
    print("ok")


if __name__ == "__main__":
    run()
