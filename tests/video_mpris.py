"""Exercise the real video provider on an isolated session bus."""
import os
import re
import shutil
import socket
import subprocess
import time

from video import playing, wait, control_clip, check_idle, capture, reference

ROOT = "org.mpris.MediaPlayer2"
PLAYER = ROOT + ".Player"
PATH = "/org/mpris/MediaPlayer2"
PROPS = "org.freedesktop.DBus.Properties"


def check(ipc, env, tmp, binary):
    for tool in ("dbus-daemon", "gdbus"):
        if not shutil.which(tool):
            raise AssertionError(f"MPRIS qualification requires {tool}")
    address = "unix:path=" + str(tmp / "video-mpris.sock")
    bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork",
                            "--address=" + address], env=env)
    private = dict(env, DBUS_SESSION_BUS_ADDRESS=address)

    def call(name, method, *args, path=PATH, error=None):
        result = subprocess.run(["gdbus", "call", "--address", address,
                                 "--dest", name, "--object-path", path,
                                 "--method", method, "--", *map(str, args)],
                                env=private, capture_output=True, text=True, timeout=5)
        if error is None:
            assert result.returncode == 0, (method, args, result.stdout, result.stderr)
        else:
            assert result.returncode != 0 and "GDBus.Error:" + error + ":" in result.stderr, (method, args, result.stdout, result.stderr)
        return result.stdout

    def names():
        return call("org.freedesktop.DBus", "org.freedesktop.DBus.ListNames",
                    path="/org/freedesktop/DBus")

    try:
        wait(lambda: (tmp / "video-mpris.sock").exists(), "private bus")
        clip = tmp / "mpris-clock.mp4"
        control_clip(clip, False)
        with playing(ipc, private, tmp, binary, ["--hwdec=no", "--paused", clip]) as (win, proc, _):
            name = ROOT + ".rediwm_video.instance" + str(proc.pid)
            wait(lambda: name in names(), "MPRIS name")

            def get(key, iface=PLAYER):
                return call(name, PROPS + ".Get", iface, key)

            def method(key, *args):
                return call(name, PLAYER + "." + key, *args)

            def status(expected):
                wait(lambda: expected in get("PlaybackStatus"), expected)

            def position():
                return int(re.search(r"int64 (-?\d+)", get("Position"))[1])

            def volume(value):
                call(name, PROPS + ".Set", PLAYER, "Volume", "<" + value + ">")

            def frame(at):
                expected = reference(clip, at, tmp / "mpris-ref.png").getpixel((160, 90))[0]
                def matches():
                    im = capture(ipc, win, tmp / "mpris-frame.png")
                    return abs(im.getpixel((im.width // 2, im.height // 2))[0] - expected) <= 1
                wait(matches, f"MPRIS frame at {at}")

            status("Paused")
            assert "Videos" in get("Identity", ROOT)
            metadata = get("Metadata")
            assert clip.name in metadata and "12000000" in metadata, metadata
            track = re.search(r"objectpath '([^']+)'", metadata)[1]
            assert "true" in get("CanSeek")
            assert "false" in get("CanGoNext")
            assert "PlaybackStatus" in call(name, PROPS + ".GetAll", PLAYER)
            frame(0)
            signal_log = tmp / "mpris-signals.log"
            with signal_log.open("w") as out:
                monitor = subprocess.Popen(["gdbus", "monitor", "--address", address,
                                            "--dest", name, "--object-path", PATH],
                                           env=private, stdout=out, stderr=out)
                try:
                    wait(lambda: "is owned by" in signal_log.read_text(), "signal monitor ready")
                    def signals(member):
                        return [line for line in signal_log.read_text().splitlines()
                                if member in line and line.startswith(PATH + ":")]

                    volume("0.25")
                    wait(lambda: signals("PropertiesChanged"), "volume notification")
                    changed = signals("PropertiesChanged")[-1]
                    assert "'Volume'" in changed and "0.25" in changed, changed
                    assert "'Metadata'" not in changed and "'PlaybackStatus'" not in changed, changed
                    count = len(signals("PropertiesChanged"))
                    volume("0.25")
                    time.sleep(0.2)
                    assert len(signals("PropertiesChanged")) == count
                    volume("1.0")
                    wait(lambda: len(signals("PropertiesChanged")) == count + 1, "volume restored")
                    method("SetPosition", track, "2000000")
                    frame(2)
                    wait(lambda: signals("Seeked"), "seek notification")
                    assert "2000000" in signals("Seeked")[-1], signals("Seeked")
                    count = len(signals("Seeked"))
                    method("SetPosition", track, "4000000")
                    method("SetPosition", track, "2000000")
                    wait(lambda: len(signals("Seeked")) >= count + 2, "ordered seek notifications")
                    ordered = signals("Seeked")[count:]
                    assert len(ordered) == 2 and "4000000" in ordered[0] and "2000000" in ordered[1], ordered
                    frame(2)
                    count = len(signals("Seeked"))
                    method("SetPosition", track + "stale", "8000000")
                    time.sleep(0.2)
                    assert len(signals("Seeked")) == count
                    frame(2)
                    print("MPRIS signal payloads, unchanged volume and stale seek silence OK")
                finally:
                    monitor.terminate()
                    monitor.wait(timeout=5)
            method("SetPosition", track, "3000000")
            frame(3)
            assert abs(position() - 3000000) <= 100000
            method("SetPosition", track + "stale", "8000000")
            frame(3)
            assert abs(position() - 3000000) <= 100000
            method("Seek", "2000000")
            frame(5)
            method("Seek", "-2000000")
            frame(3)
            for requested, expected in (("0.25", 0.25), ("1.5", 1.5), ("0.0", 0.0), ("1.0", 1.0)):
                volume(requested)
                assert abs(float(re.search(r"<([^>]+)>", get("Volume"))[1]) - expected) < 0.001
            call(name, PROPS + ".Get", PLAYER, "Unknown", error="org.freedesktop.DBus.Error.UnknownProperty")
            invalid = "org.freedesktop.DBus.Error.InvalidArgs"
            before = position()
            old_volume = get("Volume")
            call(name, PROPS + ".Set", PLAYER, "Volume", "<'invalid'>", error=invalid)
            call(name, PROPS + ".Set", PLAYER, "Volume", "<double nan>", error=invalid)
            assert get("Volume") == old_volume
            for rejected in ("-1000000", "13000000"):
                method("SetPosition", track, rejected)
                assert abs(position() - before) <= 100000
            status("Paused")
            frame(3)
            print("MPRIS rejected volume and out-of-range positions preserve state OK")
            method("Play")
            status("Playing")
            wait(lambda: position() > 3400000, "advancing playback")
            method("Pause")
            status("Paused")
            before = position()
            time.sleep(0.3)
            assert abs(position() - before) <= 100000
            method("PlayPause")
            status("Playing")
            method("PlayPause")
            status("Paused")
            method("Stop")
            status("Stopped")
            method("Play")
            status("Playing")
            wait(lambda: 0 < position() < 2000000, "replay after stop")
            method("Pause")
            status("Paused")
            # A second provider must have its own name and independent state.
            with (tmp / "mpris-second.log").open("w") as log:
                second = subprocess.Popen([str(binary), "--hwdec=no", "--paused", str(clip)],
                                          env=private, stdout=log, stderr=log)
                try:
                    other = ROOT + ".rediwm_video.instance" + str(second.pid)
                    wait(lambda: other in names(), "second MPRIS name")
                    first_position = position()
                    other_metadata = call(other, PROPS + ".Get", PLAYER, "Metadata")
                    other_track = re.search(r"objectpath '([^']+)'", other_metadata)[1]
                    call(other, PLAYER + ".SetPosition", other_track, "6000000")
                    def other_at_target():
                        reply = call(other, PROPS + ".Get", PLAYER, "Position")
                        match = re.search(r"int64 (-?\d+)", reply)
                        assert match, reply
                        return abs(int(match[1]) - 6000000) <= 100000
                    wait(other_at_target, "second instance seek position")
                    assert abs(position() - first_position) <= 100000
                    print("MPRIS simultaneous instance seek isolation OK")
                    first_volume = get("Volume")
                    call(other, PROPS + ".Set", PLAYER, "Volume", "<0.25>")
                    assert get("Volume") == first_volume
                    assert "0.25" in call(other, PROPS + ".Get", PLAYER, "Volume")
                    print("MPRIS simultaneous instance volume isolation OK")
                    call(other, PLAYER + ".Play")
                    assert "Playing" in call(other, PROPS + ".Get", PLAYER, "PlaybackStatus")
                    status("Paused")
                    print("MPRIS simultaneous instance playback isolation OK")
                finally:
                    second.terminate()
                    second.wait(timeout=5)
            wait(lambda: other not in names(), "second MPRIS name removed")
            assert name in names()
            status("Paused")
            print("MPRIS independent instance removal OK")
            # Volume.Set reveals the OSD for three seconds. Wait for this
            # intentionally active UI to disappear before asserting the
            # player's strict, zero-wakeup steady-state idle contract.
            time.sleep(3.2)
            check_idle(proc, 2)
            print("MPRIS properties, volume, playback, exact frames, stale track and connected idle OK")
            bus.terminate()
            bus.wait(timeout=5)
            ipc.focus_window(win)
            ipc.key_down_up(57)
            time.sleep(0.5)
            assert proc.poll() is None
            ipc.key_down_up(57)
            check_idle(proc, 2)
            print("MPRIS bus loss preserves local controls and idle OK")
            # Restart at the same address. No periodic retry is permitted.
            bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork",
                                    "--address=" + address], env=env)
            wait(lambda: (tmp / "video-mpris.sock").exists(), "restarted bus")
            check_idle(proc, 2)
            assert name not in names()
            ipc.key_down_up(57)
            wait(lambda: name in names(), "republished MPRIS name")
            status("Playing")
            method("Pause")
            status("Paused")
            assert clip.name in get("Metadata")
            time.sleep(3.2)
            check_idle(proc, 2)
            print("MPRIS activity-driven reconnection and recovered idle OK")
            from video_controls import make_drop_sender, drop_video
            sender = make_drop_sender(tmp)
            drop_video(ipc, dict(private, WAYLAND_DEBUG="client"), tmp, win, sender, clip.name)
            wait(lambda: "two words #1.mp4" in get("Metadata"), "replacement metadata")
            new_track = re.search(r"objectpath '([^']+)'", get("Metadata"))[1]
            assert new_track != track
            method("Pause")
            status("Paused")
            before = position()
            method("SetPosition", track, "1000000")
            assert abs(position() - before) <= 100000
            method("SetPosition", new_track, "2000000")
            wait(lambda: abs(position() - 2000000) <= 100000, "replacement track seek")
            print("MPRIS actual track replacement and obsolete identity rejection OK")
    finally:
        if bus.poll() is None:
            bus.terminate()
            bus.wait(timeout=5)


    # Exercise both submission failure and asynchronous authentication failure
    # before any successful connection, using the same address for recovery.
    for reject_auth in (False, True):
        socket_path = tmp / ("mpris-auth.sock" if reject_auth else "mpris-missing.sock")
        address = "unix:path=" + str(socket_path)
        private = dict(env, DBUS_SESSION_BUS_ADDRESS=address)
        listener = None
        recovery = None
        try:
            if reject_auth:
                listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                listener.bind(str(socket_path))
                listener.listen(1)
                listener.settimeout(5)
            with playing(ipc, private, tmp, binary, ["--hwdec=no", "--paused", clip]) as (win, proc, log):
                if listener is not None:
                    with listener.accept()[0] as peer:
                        peer.settimeout(5)
                        request = b""
                        while not request.endswith(b"\r\n"):
                            chunk = peer.recv(128)
                            assert chunk, request
                            request += chunk
                        assert request.startswith(b"\x00AUTH EXTERNAL "), request
                        peer.sendall(b"REJECTED EXTERNAL\r\n")
                    listener.close()
                    listener = None
                    socket_path.unlink()
                diagnostic = "MPRIS connection failed:" if reject_auth else "MPRIS connection submission failed:"
                wait(lambda: diagnostic in log.read_text(), "initial connection failure")
                check_idle(proc, 2)
                recovery = subprocess.Popen(["dbus-daemon", "--session", "--nofork",
                                             "--address=" + address], env=env)
                wait(socket_path.exists, "recovery bus")
                name = ROOT + ".rediwm_video.instance" + str(proc.pid)
                check_idle(proc, 2)
                assert name not in names()
                ipc.focus_window(win)
                ipc.key_down_up(57)
                wait(lambda: name in names(), "initial failure recovery")
                assert "Playing" in call(name, PROPS + ".Get", PLAYER, "PlaybackStatus")
                call(name, PLAYER + ".Pause")
                assert "Paused" in call(name, PROPS + ".Get", PLAYER, "PlaybackStatus")
                time.sleep(3.2)
                check_idle(proc, 2)
                print("MPRIS initial " + ("authentication" if reject_auth else "submission") + " failure recovery OK")
        finally:
            if listener is not None:
                listener.close()
            if recovery is not None and recovery.poll() is None:
                recovery.terminate()
                recovery.wait(timeout=5)
