#!/usr/bin/env python3
"""rediwm-player as an MPRIS provider, seen from an independent client.

Runs the player alone on a private session bus and drives it with busctl,
watching its signals with `busctl monitor`: no compositor, no Files. The
player is the fixture build (zig build test-player-mpris passes it as the
first argument), whose output is miniaudio's paced null device.
"""
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave

NAME = "org.mpris.MediaPlayer2.rediwm"
PATH = "/org/mpris/MediaPlayer2"
PLAYER = "org.mpris.MediaPlayer2.Player"
TRACKLIST = "org.mpris.MediaPlayer2.TrackList"
NO_TRACK = "/org/mpris/MediaPlayer2/TrackList/NoTrack"
TRACK_ID = re.compile(r"^/org/rediwm/Player/Track/\d+$")
SECOND = 1_000_000


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(8000)
        w.writeframes(struct.pack("<h", 800) * (8000 * seconds))


def wait_for(check, message, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError(message)


class Bus:
    def __init__(self, env):
        self.env = env
        self.signals = []
        self.lock = threading.Lock()
        self.monitor = subprocess.Popen(["busctl", "--user", "monitor", "--json=short", NAME],
                                        env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.monitor.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if message.get("type") == "signal":
                with self.lock:
                    self.signals.append(message)

    def mark(self):
        with self.lock:
            return len(self.signals)

    def since(self, mark, member):
        with self.lock:
            return [s for s in self.signals[mark:] if s.get("member") == member]

    def busctl(self, *args, check=True):
        out = subprocess.run(["busctl", "--user", "--json=short", *args], env=self.env, capture_output=True, text=True)
        if check and out.returncode != 0:
            raise AssertionError(f"busctl {' '.join(args)}: {out.stderr.strip()}")
        return out

    def get(self, prop, iface=PLAYER):
        out = self.busctl("get-property", NAME, PATH, iface, prop)
        return plain(json.loads(out.stdout))

    def set(self, prop, signature, value, iface=PLAYER):
        self.busctl("set-property", "--", NAME, PATH, iface, prop, signature, str(value))

    def call(self, method, signature="", *args, iface=PLAYER, check=True):
        out = self.busctl("call", "--", NAME, PATH, iface, method, *([signature, *map(str, args)] if signature else []), check=check)
        return out

    def owned(self):
        out = subprocess.run(["busctl", "--user", "--json=short", "call", "org.freedesktop.DBus", "/org/freedesktop/DBus",
                              "org.freedesktop.DBus", "NameHasOwner", "s", NAME], env=self.env, capture_output=True, text=True)
        return out.returncode == 0 and json.loads(out.stdout)["data"][0]


def plain(value):
    """busctl's JSON (type/data pairs) as plain Python values."""
    if isinstance(value, dict) and set(value) == {"type", "data"}:
        return plain(value["data"])
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def changed_props(signal):
    """The changed values of a PropertiesChanged signal, as a dict."""
    data = signal["payload"]["data"]
    return data[0], plain(data[1])


def run():
    fixture = Path(next(a for a in sys.argv[1:] if not a.startswith("--")))
    native_runtime = "--native-runtime" in sys.argv[1:]
    with tempfile.TemporaryDirectory(prefix="rediwm-player-mpris-") as directory:
        tmp = Path(directory)
        music, other = tmp / "music", tmp / "other"
        music.mkdir()
        other.mkdir()
        for name in ("a", "b", "c"):
            write_tone(music / f"{name}.wav", 3)
        (music / "b2-broken.wav").write_bytes(b"RIFF not audio")
        (music / "notes.txt").write_text("not audio")
        write_tone(other / "x.wav", 3)
        state = tmp / "state"
        processes = []
        daemon = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                                  stdout=subprocess.PIPE, text=True)
        processes.append(daemon)
        env = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=daemon.stdout.readline().strip(), XDG_STATE_HOME=str(state))
        bus = Bus(env)
        processes.append(bus.monitor)
        log = (tmp / "player.log").open("w")

        def start(path):
            p = subprocess.Popen([str(fixture), "--no-scope", "--", str(path)], env=env, stdout=log, stderr=log)
            processes.append(p)
            wait_for(bus.owned, "the player did not take its name")
            return p

        def url():
            return bus.get("Metadata").get("xesam:url", "")

        def track():
            return bus.get("Metadata")["mpris:trackid"]

        def tracks():
            return bus.get("Tracks", TRACKLIST)

        def track_names():
            ids = tracks()
            if not ids:
                return []
            out = bus.call("GetTracksMetadata", "ao", len(ids), *ids, iface=TRACKLIST)
            return [Path(m["xesam:url"]).name for m in plain(json.loads(out.stdout))[0]]

        def position():
            return bus.get("Position")

        try:
            player = start(music / "b.wav")
            # Identity, capabilities and the queue of the folder.
            assert bus.get("HasTrackList", "org.mpris.MediaPlayer2") is True
            assert bus.get("CanControl") is True
            wait_for(lambda: track_names() == ["a.wav", "b.wav", "b2-broken.wav", "c.wav"], "queue is not the folder's audio files")
            ids = tracks()
            assert len(set(ids)) == len(ids) and all(TRACK_ID.match(i) for i in ids), ids
            assert track() == ids[1] and url().endswith("/b.wav")
            assert bus.get("PlaybackStatus") == "Playing"
            assert bus.get("CanGoNext") and bus.get("CanGoPrevious")
            assert bus.get("CanPlay") and bus.get("CanPause") and bus.get("CanSeek")

            # Next passes over the entry that cannot be decoded; the last has no Next.
            mark = bus.mark()
            bus.call("Next")
            wait_for(lambda: url().endswith("/c.wav"), "Next did not reach c.wav past the broken entry")
            assert track() == ids[3]
            assert bus.get("PlaybackStatus") == "Playing"
            assert bus.get("CanGoNext") is False and bus.get("CanGoPrevious") is True
            assert any(changed_props(s)[1].get("CanGoNext") is False for s in bus.since(mark, "PropertiesChanged")), \
                "CanGoNext change was not signaled"
            bus.call("Next")  # no effect at the end
            time.sleep(.2)
            assert url().endswith("/c.wav") and bus.get("PlaybackStatus") == "Playing"

            # Previous keeps a paused player paused.
            bus.call("Pause")
            wait_for(lambda: bus.get("PlaybackStatus") == "Paused", "Pause")
            bus.call("Previous")
            wait_for(lambda: url().endswith("/b.wav"), "Previous did not go back past the broken entry")
            assert bus.get("PlaybackStatus") == "Paused", "Previous started a paused player"
            assert track() == ids[1], "an entry changed its track ID"

            # SetPosition: only for the current track, within it.
            assert position() < SECOND // 10
            for stale in (ids[3], NO_TRACK, "/org/rediwm/Player/Track/999999"):
                bus.call("SetPosition", "ox", stale, SECOND)
            bus.call("SetPosition", "ox", ids[1], -SECOND)
            bus.call("SetPosition", "ox", ids[1], 10 * SECOND)
            time.sleep(.1)
            assert position() < SECOND // 10, "a stale or out-of-range SetPosition moved the track"
            mark = bus.mark()
            bus.call("SetPosition", "ox", ids[1], 2 * SECOND)
            wait_for(lambda: bus.since(mark, "Seeked"), "SetPosition sent no Seeked")
            assert abs(position() - 2 * SECOND) < SECOND // 10
            bus.call("Seek", "x", -10 * SECOND)
            assert position() == 0, "Seek before the start did not stop at 0"

            # A file that cannot be played leaves the current track alone.
            failed = bus.call("OpenUri", "s", (music / "b2-broken.wav").as_uri(), check=False)
            assert failed.returncode != 0, "OpenUri of a broken file succeeded"
            assert url().endswith("/b.wav") and bus.get("PlaybackStatus") == "Paused"
            assert player.poll() is None, "a failed OpenUri ended the player"

            # Volume and Rate.
            mark = bus.mark()
            bus.set("Volume", "d", 0.5)
            wait_for(lambda: any(changed_props(s)[1].get("Volume") == 0.5 for s in bus.since(mark, "PropertiesChanged")),
                     "Volume change was not signaled")
            bus.set("Volume", "d", -1)
            assert bus.get("Volume") == 0
            bus.set("Volume", "d", 1)
            bus.set("Rate", "d", 1.0)
            bus.call("Play")
            wait_for(lambda: bus.get("PlaybackStatus") == "Playing", "Play")
            bus.set("Rate", "d", 0.0)
            wait_for(lambda: bus.get("PlaybackStatus") == "Paused", "Rate 0.0 did not pause")

            # The queue cannot be edited by clients.
            assert bus.call("AddTrack", "sob", (music / "a.wav").as_uri(), NO_TRACK, "false",
                            iface=TRACKLIST, check=False).returncode != 0
            assert bus.call("RemoveTrack", "o", ids[0], iface=TRACKLIST, check=False).returncode != 0

            # A folder is a dynamic playlist: files come and go, IDs of the
            # others stay.
            mark = bus.mark()
            write_tone(music / "d.wav", 3)
            wait_for(lambda: "d.wav" in track_names(), "a new file did not join the queue")
            assert bus.since(mark, "TrackListReplaced"), "no TrackListReplaced for a new file"
            assert tracks()[:4] == ids, "existing entries changed their IDs"
            (music / "a.wav").unlink()
            wait_for(lambda: "a.wav" not in track_names(), "a deleted file stayed in the queue")
            wait_for(lambda: bus.get("CanGoPrevious") is False, "CanGoPrevious stayed on with nothing before b.wav")
            # The current track's file leaves: it stays until playback moves on.
            (music / "b.wav").unlink()
            time.sleep(.5)
            assert "b.wav" in track_names() and url().endswith("/b.wav")
            bus.call("Next")
            wait_for(lambda: url().endswith("/c.wav"), "Next from a deleted track")
            wait_for(lambda: "b.wav" not in track_names(), "the deleted track stayed after moving on")

            # GoTo plays an entry; an unknown ID does nothing.
            d_id = next(i for i, n in zip(tracks(), track_names()) if n == "d.wav")
            bus.call("GoTo", "o", d_id, iface=TRACKLIST)
            wait_for(lambda: url().endswith("/d.wav"), "GoTo")
            assert bus.get("PlaybackStatus") == "Playing"
            bus.call("GoTo", "o", ids[0], iface=TRACKLIST)  # a.wav is gone
            time.sleep(.2)
            assert url().endswith("/d.wav")

            # Seek past the end acts like Next.
            bus.call("Previous")
            wait_for(lambda: url().endswith("/c.wav"), "Previous to c")
            bus.call("Seek", "x", 60 * SECOND)
            wait_for(lambda: url().endswith("/d.wav"), "Seek past the end did not go to the next track")

            # Another folder replaces the queue with new IDs; old IDs are stale.
            old = set(tracks())
            mark = bus.mark()
            bus.call("OpenUri", "s", (other / "x.wav").as_uri())
            wait_for(lambda: track_names() == ["x.wav"], "the queue did not follow the new folder")
            assert bus.since(mark, "TrackListReplaced")
            assert not old & set(tracks()), "a track ID was reused"
            assert bus.get("CanGoNext") is False and bus.get("CanGoPrevious") is False

            # LoopStatus: None by default, remembered between runs.
            assert bus.get("LoopStatus") == "None"
            assert bus.busctl("set-property", "--", NAME, PATH, PLAYER, "LoopStatus", "s", "Bogus",
                              check=False).returncode != 0, "an invalid LoopStatus was accepted"
            bus.call("OpenUri", "s", (music / "c.wav").as_uri())
            wait_for(lambda: url().endswith("/c.wav"), "OpenUri c")
            # Track: the track starts again at its end.
            bus.set("LoopStatus", "s", "Track")
            wait_for(lambda: (state / "rediwm/player.ini").exists() and "loop=Track" in (state / "rediwm/player.ini").read_text(),
                     "LoopStatus was not published to the state file")
            bus.call("Seek", "x", 2 * SECOND)
            wait_for(lambda: position() < SECOND and url().endswith("/c.wav"), "LoopStatus Track did not replay the track", timeout=5)
            assert bus.get("PlaybackStatus") == "Playing"
            # Playlist: the last track has a Next, round to the first playable.
            bus.set("LoopStatus", "s", "Playlist")
            wait_for(lambda: "d.wav" in track_names(), "new directory listing was not published")
            d_id = next(i for i, n in zip(tracks(), track_names()) if n == "d.wav")
            bus.call("GoTo", "o", d_id, iface=TRACKLIST)
            wait_for(lambda: url().endswith("/d.wav"), "GoTo d")
            assert bus.get("CanGoNext") is True, "Playlist loop: no Next on the last track"
            bus.call("Next")
            wait_for(lambda: url().endswith("/c.wav"), "Next did not wrap past the broken first entry")
            # None: a track's end plays the next one; after the last, playback stops.
            mark = bus.mark()
            bus.set("LoopStatus", "s", "None")
            wait_for(lambda: any(changed_props(s)[1].get("LoopStatus") == "None" for s in bus.since(mark, "PropertiesChanged")),
                     "LoopStatus change was not signaled")
            bus.call("Seek", "x", 2 * SECOND)
            wait_for(lambda: url().endswith("/d.wav"), "the end of a track did not play the next one", timeout=5)
            assert bus.get("CanGoNext") is False
            mark = bus.mark()
            bus.call("Seek", "x", 2 * SECOND)
            player.wait(timeout=5)
            stops = [changed_props(s)[1].get("PlaybackStatus") for s in bus.since(mark, "PropertiesChanged")]
            assert "Stopped" in stops, "no Stopped before exiting"

            # A new player reads the setting back.
            player = start(music / "c.wav")
            bus.set("LoopStatus", "s", "Track")
            bus.call("Quit", iface="org.mpris.MediaPlayer2")
            player.wait(timeout=5)
            player = start(music / "c.wav")
            assert bus.get("LoopStatus") == "Track", "LoopStatus was not remembered"
            bus.set("LoopStatus", "s", "None")
            bus.call("Quit", iface="org.mpris.MediaPlayer2")
            player.wait(timeout=5)

            # Stop exits after announcing Stopped.
            player = start(music / "c.wav")
            mark = bus.mark()
            bus.call("Stop")
            player.wait(timeout=5)
            assert any(changed_props(s)[1].get("PlaybackStatus") == "Stopped" for s in bus.since(mark, "PropertiesChanged"))
            if native_runtime:
                # A second launch forwards to the owner and exits, not a
                # second playback engine. The owner must accept the new URI.
                player = start(music / "c.wav")
                second = start(other / "x.wav")
                assert second.wait(timeout=5) == 0, "forwarding process failed"
                assert player.poll() is None, "the original player exited"
                wait_for(lambda: url().endswith("/x.wav"), "second launch did not reach the original player")
                bus.call("Pause")
                mark = bus.mark()
                player.terminate()
                assert player.wait(timeout=5) == 0, "SIGTERM did not retire the native player"
                wait_for(lambda: any(changed_props(s)[1].get("PlaybackStatus") == "Stopped" for s in bus.since(mark, "PropertiesChanged")),
                         "SIGTERM emitted no Stopped")
            print("player MPRIS: ok")
        except Exception:
            log.flush()
            sys.stderr.write((tmp / "player.log").read_text())
            raise
        finally:
            for p in reversed(processes):
                if p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        p.kill()


if __name__ == "__main__":
    run()
