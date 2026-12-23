#!/usr/bin/env python3
"""Exercise the synthetic Zig MPRIS provider via an independent busctl client.

Run only inside dbus-run-session. No audio output, real player, or user data.
"""
import os
import subprocess
import sys
import time

NAME = "org.mpris.MediaPlayer2.rediwm_native_fixture"
PATH = "/org/mpris/MediaPlayer2"
ROOT = "org.mpris.MediaPlayer2"
PLAYER = ROOT + ".Player"
TRACKS = ROOT + ".TrackList"
PREFIX = "/org/rediwm/Player/Track/"


def bus(*args, success=True):
    result = subprocess.run(["busctl", "--user", "--no-pager", "--timeout=3s", *args],
                            text=True, capture_output=True, timeout=5)
    if success and result.returncode:
        raise AssertionError(f"{args}: {result.stderr}")
    if not success and not result.returncode:
        raise AssertionError(f"{args}: unexpectedly accepted")
    return result.stdout.strip()


def prop(iface, key):
    return bus("get-property", NAME, PATH, iface, key)


def call(iface, method, *args, success=True):
    return bus("call", NAME, PATH, iface, method, *args, success=success)


def main(exe):
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        raise RuntimeError("requires disposable session bus")
    fixture = subprocess.Popen([exe], stderr=subprocess.PIPE, text=True,
                               env=dict(os.environ, REDIWM_TEST_AUDIO_PROVIDER="1"))
    monitor = None
    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if fixture.poll() is not None:
                raise RuntimeError(fixture.stderr.read())
            result = subprocess.run(["busctl", "--user", "--timeout=1s", "get-property", NAME,
                                     PATH, ROOT, "Identity"], text=True, capture_output=True, timeout=2)
            if result.returncode == 0:
                break
            time.sleep(0.05)
        else:
            raise AssertionError("fixture did not acquire name")
        assert prop(ROOT, "Identity") == 's "Audio Player"'
        assert prop(ROOT, "HasTrackList") == "b true"
        assert prop(PLAYER, "PlaybackStatus") == 's "Playing"'
        assert PREFIX + "1" in prop(PLAYER, "Metadata")
        assert PREFIX + "2" in prop(TRACKS, "Tracks")
        metadata = call(TRACKS, "GetTracksMetadata", "ao", "3", PREFIX + "2",
                        PREFIX + "999", PREFIX + "1")
        assert "file:///fixture/b.wav" in metadata and "file:///fixture/a.mp3" in metadata
        assert metadata.index("b.wav") < metadata.index("a.mp3")
        assert PREFIX + "999" not in metadata
        monitor = subprocess.Popen(["dbus-monitor", "--session",
                                    f"type='signal',path='{PATH}'"],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        time.sleep(0.2)
        assert monitor.poll() is None
        call(PLAYER, "Pause", "s", "bad", success=False)
        assert prop(PLAYER, "PlaybackStatus") == 's "Playing"'
        call(PLAYER, "Pause")
        assert prop(PLAYER, "PlaybackStatus") == 's "Paused"'
        call(PLAYER, "Next")
        assert PREFIX + "2" in prop(PLAYER, "Metadata")
        assert prop(PLAYER, "PlaybackStatus") == 's "Paused"'
        call(PLAYER, "SetPosition", "ox", PREFIX + "1", "123")
        assert prop(PLAYER, "Position") == "x 0"
        call(PLAYER, "SetPosition", "ox", PREFIX + "2", "123")
        assert prop(PLAYER, "Position") == "x 123"
        call(PLAYER, "Seek", "x", "10")
        assert prop(PLAYER, "Position") == "x 133"
        bus("set-property", NAME, PATH, PLAYER, "LoopStatus", "s", "Playlist")
        assert prop(PLAYER, "LoopStatus") == 's "Playlist"'
        bus("set-property", NAME, PATH, PLAYER, "Volume", "d", "1.25")
        assert float(prop(PLAYER, "Volume").split()[1]) == 1.25
        bus("set-property", NAME, PATH, ROOT, "CanQuit", "b", "false", success=False)
        call(TRACKS, "RemoveTrack", "o", PREFIX + "1", success=False)
        call(PLAYER, "OpenUri", "s", "https://example.invalid/remote", success=False)
        call(PLAYER, "OpenUri", "s", "file:///fixture/c.flac")
        assert "file:///fixture/c.flac" in prop(PLAYER, "Metadata")
        assert PREFIX + "3" in prop(TRACKS, "Tracks")
        assert prop(PLAYER, "PlaybackStatus") == 's "Playing"'
        call(ROOT, "Quit")
        assert fixture.wait(timeout=5) == 0, fixture.stderr.read()
        monitor.terminate()
        data, error = monitor.communicate(timeout=5)
        monitor = None
        assert "PropertiesChanged" in data and "PlaybackStatus" in data, (data, error)
        assert "Seeked" in data and "TrackListReplaced" in data, (data, error)
        print("PASS: native MPRIS private bus properties, commands, queue, validation, signals and shutdown")
    finally:
        if monitor is not None:
            monitor.kill()
            monitor.communicate()
        if fixture.poll() is None:
            fixture.kill()
        fixture.wait(timeout=5)


if __name__ == "__main__":
    main(sys.argv[1])
