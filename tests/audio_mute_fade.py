#!/usr/bin/env python3
"""Mute and unmute fade through the bass filter in a private audio session.

Requires PipeWire, WirePlumber (smart filters and its MPRIS pause policy),
dbus-daemon, python-dbus, pactl, pw-dump, pw-record, pw-link and paplay. A tone
plays through the filter into a null sink whose monitor is recorded; no host
devices or settings are touched. Also checks that a second, nested compositor
adds no filter of its own, and that restarting or quitting leaves media playing.
"""
import array
import json
import math
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import time
import wave

from hardware_keys import wait
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process

RATE = 48000
WINDOW_MS = 5


# A media player on the test bus. WirePlumber matches it to the stream it plays
# (a child process) and calls Pause when a sink under that stream goes away.
PLAYER = '''
import subprocess, sys
import dbus, dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.mpris.MediaPlayer2.rediwmtest", bus)
log = open(sys.argv[1], "a", buffering=1)
PROPS = {"org.mpris.MediaPlayer2": {"Identity": "test"},
         "org.mpris.MediaPlayer2.Player": {"PlaybackStatus": "Playing", "CanPause": True, "CanControl": True}}
class Player(dbus.service.Object):
    @dbus.service.method("org.mpris.MediaPlayer2.Player")
    def Pause(self):
        log.write("PAUSE\\n")
    @dbus.service.method(dbus.PROPERTIES_IFACE, in_signature="ss", out_signature="v")
    def Get(self, interface, prop):
        return PROPS[interface][prop]
    @dbus.service.method(dbus.PROPERTIES_IFACE, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return PROPS.get(interface, {})
player = Player(bus, "/org/mpris/MediaPlayer2")
stream = subprocess.Popen(["paplay", sys.argv[2]])
log.write("READY\\n")
GLib.MainLoop().run()
'''


def write_tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(RATE)
        frames = array.array("h")
        for i in range(RATE * seconds):
            v = int(8000 * math.sin(2 * math.pi * 440 * i / RATE))
            frames.extend((v, v))
        w.writeframes(frames.tobytes())


def check_restart_keeps_playing(tmp, extra, config, command, bus_env):
    """Removing a sink under a playing stream makes WirePlumber pause its
    player, so on a restart or quit the filter leaves the path first."""
    directory = tmp / "restart"
    directory.mkdir(mode=0o700)
    tone = directory / "tone.wav"
    write_tone(tone, 40)
    script = directory / "player.py"
    script.write_text(PLAYER)
    events = directory / "player.log"

    def filter_id():
        return next((n["id"] for n in json.loads(command("pw-dump"))
                     if n["type"] == "PipeWire:Interface:Node" and
                     n["info"]["props"].get("node.name", "").startswith("rediwm.bass.") and
                     not n["info"]["props"]["node.name"].endswith(".output")), None)

    def plays_into(prefix):
        lines = iter(command("pw-link", "-l").splitlines())
        return any(line == "paplay:output_FL" and next(lines, "").strip().startswith("|-> " + prefix)
                   for line in lines)

    def pauses():
        return events.read_text().count("PAUSE")

    def check_runtime_limit():
        if sys.platform == "linux":
            soft, hard = resource.prlimit(process.pid, resource.RLIMIT_RTTIME)
            assert 0 < soft <= hard // 2, f"unexpected real-time CPU limits in microseconds ({soft}, {hard})"

    extra = dict(extra, REDIWM_BASS_FILTER="1")
    if sys.platform == "linux":
        # A reachable private bus makes PipeWire try RTKit. Without the
        # service it falls back to these module arguments. Only the
        # compositor sees this client config.
        extra["DBUS_SYSTEM_BUS_ADDRESS"] = bus_env["DBUS_SESSION_BUS_ADDRESS"]
        extra["XDG_CONFIG_HOME"] = str(directory / "config")
        dropins = Path(extra["XDG_CONFIG_HOME"]) / "pipewire/client.conf.d"
        dropins.mkdir(parents=True)
        rtkit_limit_us = 200_000
        (dropins / "rt.conf").write_text(
            f"module.rt.args = {{ rt.time.soft = {rtkit_limit_us} rt.time.hard = {rtkit_limit_us} }}\n")

    process, log = spawn_compositor(directory, audio=True, env_extra=extra, config_content=config)
    player = None
    try:
        def ready():
            try:
                with IPCClient(directory, timeout=5) as ipc:
                    return ipc.action("get_audio_state")["default_sink"]
            except (OSError, EOFError, IPCError):
                return False
        wait(ready, "compositor audio state")
        wait(filter_id, "bass filter")
        player = subprocess.Popen([sys.executable, str(script), str(events), str(tone)], env=bus_env,
                                  start_new_session=True)
        wait(lambda: plays_into("rediwm.bass."), "the player's stream on the filter")
        time.sleep(1)

        check_runtime_limit()
        first = filter_id()
        with IPCClient(directory, timeout=5) as ipc:
            try:
                ipc.request("restart_shell")
            except (OSError, EOFError):
                pass  # It restarted before replying.
        wait(lambda: filter_id() not in (None, first) and plays_into("rediwm.bass."),
             "the stream on the restarted filter", timeout=20)
        wait(ready, "restarted audio state")
        time.sleep(1)  # A pause would have arrived by now.
        check_runtime_limit()
        assert pauses() == 0, "restarting paused the player"

        with IPCClient(directory, timeout=5) as ipc:
            try:
                ipc.key_press("F12")
            except (OSError, EOFError):
                pass
        process.wait(timeout=10)
        wait(lambda: plays_into("fade_test:"), "the stream on the device after quitting")
        time.sleep(1)
        assert pauses() == 0, "quitting paused the player"

        # Control: a killed compositor cannot step out, so the pause must come.
        process, killed_log = spawn_compositor(directory, audio=True, env_extra=extra, config_content=config)
        log.close()
        log = killed_log
        wait(lambda: plays_into("rediwm.bass."), "the stream on a new filter")
        time.sleep(1)
        process.kill()
        wait(pauses, "WirePlumber to pause the player of a killed compositor")
        print("PASS: restarting and quitting leave media playing")
    finally:
        if player:
            os.killpg(player.pid, signal.SIGKILL)
            player.wait()
        stop_process(process)
        log.close()


def levels(raw):
    """Peak level per 5 ms window, relative to the loudest window."""
    data = array.array("h")
    data.frombytes(raw[:len(raw) // 2 * 2])
    window = RATE * WINDOW_MS // 1000
    peaks = [max(map(abs, data[i:i + window])) for i in range(0, len(data) - window, window)]
    top = max(peaks) or 1
    return [p / top for p in peaks]


def transition(values, start_ms, falling):
    """Milliseconds between the 90% and 10% crossings after `start_ms`."""
    first, last = (.9, .1) if falling else (.1, .9)
    i = start_ms // WINDOW_MS
    # Start from the settled level, then find where it leaves it.
    while i < len(values) and not (values[i] >= first if falling else values[i] <= first):
        i += 1
    while i < len(values) and not (values[i] < first if falling else values[i] > first):
        i += 1
    j = i
    while j < len(values) and not (values[j] < last if falling else values[j] > last):
        j += 1
    assert j < len(values), f"no {'fade out' if falling else 'fade in'} after {start_ms} ms"
    return i * WINDOW_MS, (j - i) * WINDOW_MS


def check_nested_adds_no_filter(tmp, extra, config, bass_nodes):
    """A nested compositor shares the sound server. Its filter would join the
    host's audio path, and removing it on exit would make WirePlumber pause the
    host's players (#155)."""
    host = bass_nodes()
    directory = tmp / "nested"
    directory.mkdir(mode=0o700)
    process, log = spawn_compositor(directory, audio=True, env_extra=extra, config_content=config)
    try:
        with IPCClient(directory, timeout=15) as ipc:
            ipc.wait_for("wallpaper_presented", timeout_ms=10000)
            wait(lambda: ipc.action("get_audio_state")["default_sink"], "nested audio state")
            time.sleep(1)  # A filter's node would be listed by now.
            assert bass_nodes() == host, f"the nested compositor added a filter: {bass_nodes() - host}"
    finally:
        stop_process(process)
        log.close()
    assert bass_nodes() == host, "the host's filter changed when the nested compositor left"
    print("PASS: a nested compositor leaves the audio path alone")


def run(tmp):
    runtime = tmp / "audio"
    runtime.mkdir(mode=0o700)
    env = dict(os.environ, XDG_RUNTIME_DIR=str(runtime), PIPEWIRE_RUNTIME_DIR=str(runtime),
               PULSE_SERVER="unix:" + str(runtime / "pulse/native"),
               DBUS_SESSION_BUS_ADDRESS="unix:path=" + str(runtime / "no-bus"),
               GIO_USE_VFS="local", XDG_STATE_HOME=str(tmp / "state"), XDG_CONFIG_HOME=str(tmp / "config"))
    env.pop("PIPEWIRE_REMOTE", None)
    procs = []
    audio_log = (tmp / "audio.log").open("w")
    # A bus of its own for WirePlumber and the media player; the compositor
    # stays without one.
    bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address",
                            "--address=unix:path=" + str(runtime / "bus")],
                           env=env, stdout=subprocess.PIPE, stderr=audio_log, text=True)
    bus_env = dict(env, DBUS_SESSION_BUS_ADDRESS=bus.stdout.readline().strip())

    def command(*args):
        return subprocess.check_output(args, env=env, text=True, stderr=subprocess.DEVNULL, timeout=5)

    def device_muted():
        return "yes" in command("pactl", "get-sink-mute", "fade_test")

    def start_audio():
        """PipeWire, pipewire-pulse and WirePlumber with the test sink."""
        started = [subprocess.Popen(args, env=env, stdout=audio_log, stderr=audio_log)
                   for args in (["pipewire", "-c", "/usr/share/pipewire/pipewire.conf"], ["pipewire-pulse"])]
        wait(lambda: subprocess.run(["pactl", "info"], env=env, capture_output=True).returncode == 0, "private audio")
        # The policy-only profile has no ALSA, Bluetooth or camera monitors.
        started.append(subprocess.Popen(["wireplumber", "--profile=policy"],
                                        env=bus_env, stdout=audio_log, stderr=audio_log))
        command("pactl", "load-module", "module-null-sink", "sink_name=fade_test")
        wait(lambda: "filters" in command("pw-metadata", "-l"), "smart-filter policy")
        command("pactl", "set-default-sink", "fade_test")
        return started

    try:
        procs.extend(start_audio())
        extra = {key: env[key] for key in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "DBUS_SESSION_BUS_ADDRESS")}
        config = '[compositor]\nxwayland = false\n[keybinds]\n"F12" = "quit"\n'
        # Headless is nested as far as audio goes: ask for the filter.
        process, log = spawn_compositor(tmp, audio=True, env_extra={**extra, "REDIWM_BASS_FILTER": "1"}, config_content=config)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)

                def bass_node():
                    return {n["info"]["props"]["node.name"] for n in json.loads(command("pw-dump"))
                            if n["type"] == "PipeWire:Interface:Node" and
                            n["info"]["props"].get("node.name", "").startswith("rediwm.bass.")}
                wait(bass_node, "bass filter")
                check_nested_adds_no_filter(tmp, extra, config, bass_node)

                def muted():
                    return ipc.action('get_audio_state')["master_muted"]

                tone = tmp / "tone.wav"
                write_tone(tone, 12)
                # Linked by hand: WirePlumber moves a sink-monitor capture onto
                # the smart filter's own (pre-fade) monitor.
                recording = tmp / "monitor.raw"
                recorder = subprocess.Popen(["pw-record", "--raw", "--format=s16", "--rate=48000", "--channels=1", "--latency=5ms",
                                             "-P", "{ node.name = fade_probe node.autoconnect = false }", "-"],
                                            env=env, stdout=recording.open("wb"), stderr=audio_log)
                procs.append(recorder)
                wait(lambda: "fade_probe:" in command("pw-link", "-i"), "recorder ports")
                port = next(line.strip() for line in command("pw-link", "-i").splitlines() if line.strip().startswith("fade_probe:"))
                command("pw-link", "fade_test:monitor_FL", port)
                procs.append(subprocess.Popen(["paplay", str(tone)], env=env, stdout=audio_log, stderr=audio_log))
                time.sleep(1.5)

                started = time.monotonic()
                marks = {}

                def mark(name):
                    marks[name] = round((time.monotonic() - started) * 1000)

                # Mute: reads as muted at once, the device follows the fade.
                mark("mute")
                ipc.key_press("XF86AudioMute")
                wait(muted, "muted")
                assert not device_muted(), "device muted before the fade played"
                wait(device_muted, "device muted after the fade")
                mark("device muted")
                time.sleep(.6)
                mark("unmute")
                ipc.key_press("XF86AudioMute")
                wait(lambda: not muted(), "unmuted")
                time.sleep(1)
                # Unmuting mid-fade turns the fade around; the device never mutes.
                mark("flick")
                ipc.key_press("XF86AudioMute")
                time.sleep(.06)
                ipc.key_press("XF86AudioMute")
                wait(lambda: not muted(), "flick unmuted")
                time.sleep(.6)
                assert not device_muted(), "a canceled mute still muted the device"
                time.sleep(.4)
                # Another client unmuting fades the filter back in too.
                ipc.key_press("XF86AudioMute")
                wait(device_muted, "device muted again")
                time.sleep(.4)
                mark("external unmute")
                command("pactl", "set-sink-mute", "fade_test", "0")
                time.sleep(1)
                recorder.terminate()
                recorder.wait()

                values = levels(recording.read_bytes())
                # The recording started before `started`: align on the first fade.
                fade_out_at, fade_out = transition(values, 0, falling=True)
                offset = fade_out_at - marks["mute"]
                device_delay = marks["device muted"] - marks["mute"]
                assert 90 <= fade_out <= 170, f"fade out took {fade_out} ms"
                assert 200 <= device_delay <= 1000, f"device muted {device_delay} ms after the key"
                _, fade_in = transition(values, offset + marks["unmute"], falling=False)
                assert 160 <= fade_in <= 280, f"fade in took {fade_in} ms"
                flick = values[(offset + marks["flick"]) // WINDOW_MS:(offset + marks["flick"] + 600) // WINDOW_MS]
                assert min(flick) > .05, f"a canceled mute went silent ({min(flick):.2f})"
                assert flick[-1] > .9, "a canceled mute did not fade back in"
                _, external = transition(values, offset + marks["external unmute"], falling=False)
                assert 160 <= external <= 280, f"external unmute faded in over {external} ms"
                print(f"fade out {fade_out} ms, device mute after {device_delay} ms, fade in {fade_in} ms, "
                      f"canceled mute dipped to {min(flick):.0%}, external unmute fade {external} ms")

                # The daemon dying (a crash, `systemctl restart pipewire`)
                # takes the filter, pipewire-pulse and WirePlumber with it.
                for proc in procs[:3]:
                    stop_process(proc)
                procs[:3] = start_audio()
                wait(bass_node, "bass filter after a PipeWire restart", timeout=20)
                wait(lambda: ipc.action('get_audio_state')["default_sink"], "audio state after a PipeWire restart", timeout=10)
                time.sleep(.5)  # The node is listed before the compositor binds it.
                # Only a live filter fades: the device mutes after it.
                ipc.key_press("XF86AudioMute")
                wait(muted, "muted after a PipeWire restart")
                assert not device_muted(), "no fade after a PipeWire restart"
                wait(device_muted, "device muted after the restarted filter's fade")
                ipc.key_press("XF86AudioMute")
                wait(lambda: not muted(), "unmuted after a PipeWire restart")
                print("PASS: filter and audio state return after a PipeWire restart")

                # Quitting mid-fade still leaves the device muted.
                ipc.key_press("XF86AudioMute")
                wait(muted, "muted before quit")
                try:
                    ipc.key_press("F12")
                except EOFError:
                    pass  # It quit before replying.
            process.wait(timeout=10)
            assert device_muted(), "quitting during the fade left the device unmuted"
            contents = (tmp / "compositor.log").read_text()
            assert "bass boost: reconnected to PipeWire" in contents, "no filter reconnect logged"
            print("PASS: mute fades out before the device mutes, unmute fades in, cancel and quit are clean")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            stop_process(process)
            log.close()
        command("pactl", "set-sink-mute", "fade_test", "0")
        check_restart_keeps_playing(tmp, extra, config, command, bus_env)
    finally:
        for proc in reversed(procs):
            stop_process(proc)
        stop_process(bus)
        audio_log.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-mute-fade-") as directory:
        run(Path(directory))
