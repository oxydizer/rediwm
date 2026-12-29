#!/usr/bin/env python3
"""Event sounds end to end: themes, the bell, IPC, notifications and power.

Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint. The themes are
empty files, the player a script that writes down which one it was given, and
the bus, battery and input devices belong to the test: nothing is heard, and
no host service is asked.
"""
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import tomllib

from desktop_zoom import wait_for
from hardware_keys import private_audio
from ipc_client import ROOT, IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import UIDriver
from wayland_test_socket import wayland_display_name

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
NAME, OBJECT = "org.freedesktop.Notifications", "/org/freedesktop/Notifications"
PLAYER = """#!/bin/sh
[ "$1" = --client-name=RediWM ] && [ "$3" = -- ] && [ $# = 4 ] || exit 9
[ -z "$REDIWM_SESSION_FD$REDIWM_LOGIN_SESSION" ] || exit 8
printf '%s\\n' "$4" >> "$PLAYED"
"""
QUIET_S = 0.4  # longer than the bell's limit, and time for a sound too many


def compile_fixtures(tmp):
    xml = Path(subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    xml = xml / "staging/xdg-system-bell/xdg-system-bell-v1.xml"
    for mode, name in (("client-header", "xdg-system-bell-client-protocol.h"), ("private-code", "bell.c")):
        subprocess.run(["wayland-scanner", mode, str(xml), str(tmp / name)], check=True)
    subprocess.run(["cc", "-Wall", "-Wextra", f"-I{tmp}", str(ROOT / "tests/bell_client.c"), str(tmp / "bell.c"),
                    "-lwayland-client", "-o", str(tmp / "bell")], check=True)
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", str(ROOT / "tests/battery_hook.c"),
                    "-ldl", "-o", str(tmp / "battery.so")], check=True)


def sound(tmp, theme, name):
    path = tmp / "data/sounds" / theme / "stereo" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch()
    return path


def power(tmp, online, percent=80):
    supplies = tmp / "power_supply"
    for name, text in (("AC", f"POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE={int(online)}\n"),
                       ("BAT0", f"POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=1\nPOWER_SUPPLY_CAPACITY={percent}\n"
                                f"POWER_SUPPLY_STATUS={'Charging' if online else 'Discharging'}\n")):
        (supplies / name).mkdir(parents=True, exist_ok=True)
        (supplies / name / "uevent").write_text(text)
        (supplies / name / "type").write_text("Mains\n" if name == "AC" else "Battery\n")


def settings(ipc, tmp, expect, sounds):
    """The Event sounds card: saved choices, previews and the theme menu."""
    def saved():
        return tomllib.loads((tmp / "rediwm-config.toml").read_text())["compositor"]

    ipc.clear_notifications() if not CLINT else time.sleep(6)  # toasts lie over the page
    ipc.open_control_center()
    ui = UIDriver(ipc)
    ui.click("control_center/settings_sidebar/nav/audio")
    wait_for(lambda: any(w.get("name") == "sound_theme" for w in ui.widgets()), "no Event sounds card")

    def click(name):
        ui.scroll_into_view(name)
        ui.click(ui.find(name, panel="control_center"))

    def disabled(name):
        return ui.find(name, panel="control_center").get("is_disabled")

    wait_for(lambda: disabled("preview_desktop-login"), "a missing sound can be previewed")
    assert not disabled("preview_complete")
    shot = os.environ.get("REDIWM_TEST_SCREENSHOT")
    if shot:
        ui.scroll_into_view("sound_complete")
        ipc.action("screenshot", {"path": shot})
    # Turning an event off keeps its preview, and two clicks in a row both count.
    click("sound_complete")
    click("sound_bell")
    wait_for(lambda: saved().get("sound_disabled_events") == ["complete", "bell"], "disabled events were not saved")
    click("preview_complete")
    expect("Settings preview", sounds["complete"])
    click("sound_bell")
    wait_for(lambda: saved()["sound_disabled_events"] == ["complete"], "the bell was not turned on again")
    click("automatic_sounds")
    wait_for(lambda: saved().get("automatic_sounds") is False, "automatic sounds were not saved")
    click("sound_enabled")
    wait_for(lambda: saved().get("sound_enabled") is False, "event sounds were not saved")
    ui.scroll_into_view("sound_theme")
    menu = ui.find("sound_theme", panel="control_center")
    assert "Child" in str(menu), menu
    ipc.close_panel("control_center")
    print("PASS: Settings switches, previews and theme menu")


def volume(tmp, env, played):
    """The user's confirmed volume changes, not another program's."""
    folder = tmp / "volume"
    folder.mkdir(mode=0o700)
    # Clint's launcher keeps only data directories below its own.
    (folder / "data").symlink_to(tmp / "data")
    env = {**env, "XDG_DATA_HOME": str(folder / "data")}
    with private_audio(folder) as (audio_env, pactl):
        config = '[ipc]\nautomation = true\n[compositor]\nxwayland = false\nsound_theme = "child"\nautomatic_sounds = true\n'
        server = {key: audio_env[key] for key in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "DBUS_SESSION_BUS_ADDRESS")}
        compositor, log = spawn_compositor(folder, audio=True, config_content=config, env_extra={**env, **server})
        try:
            with IPCClient(folder, timeout=15) as ipc:
                if not CLINT:  # whose fixture has no wallpaper
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                wait_for(lambda: "rediwm" in pactl("list", "clients").lower(), "the compositor did not connect")
                time.sleep(1.5)

                def heard():
                    return sum(Path(line).name == "audio-volume-change.oga" for line in played.read_text().splitlines())

                def level():
                    return pactl("get-sink-volume", "@DEFAULT_SINK@")

                def press(code):
                    before = level(), pactl("get-sink-mute", "@DEFAULT_SINK@")
                    if CLINT:
                        for down in (1, 0):
                            compositor.input_events.sendall(struct.pack("=iii", ord("k"), code, down))
                    else:
                        ipc.key_press({115: "XF86AudioRaiseVolume", 113: "XF86AudioMute"}[code])
                    wait_for(lambda: (level(), pactl("get-sink-mute", "@DEFAULT_SINK@")) != before, "the key did not work")

                start = heard()
                pactl("set-sink-volume", "@DEFAULT_SINK@", "40%")
                time.sleep(1)
                assert heard() == start, "another program's change was heard"
                time.sleep(1)
                press(115)  # KEY_VOLUMEUP
                wait_for(lambda: heard() == start + 1, "the volume key was not heard")
                time.sleep(QUIET_S)
                assert heard() == start + 1, "one press, one sound"
                press(113)  # KEY_MUTE
                time.sleep(1)
                assert heard() == start + 1, "muting was heard"
        finally:
            stop_process(compositor)
            log.close()
    print("PASS: volume keys, confirmed by a private sound server")


def login(tmp, env, played):
    """Classic: a login is heard, the same session started again is not."""
    for restarted in (False, True):
        folder = tmp / f"login-{restarted}"
        folder.mkdir(mode=0o700)
        before = len(played.read_text().splitlines())
        extra = {"REDIWM_LOGIN_SESSION": "test", **({"REDIWM_SESSION_RESTARTED": "1"} if restarted else {})}
        compositor, log = spawn_compositor(folder, config_content='[compositor]\nxwayland = false\nsound_theme = "child"\nautomatic_sounds = true\n',
                                           env_extra={**env, **extra})
        try:
            with IPCClient(folder, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                if not restarted:
                    wait_for(lambda: len(played.read_text().splitlines()) > before, "no login sound")
                time.sleep(1)
                got = [Path(line).name for line in played.read_text().splitlines()[before:]]
                assert got == ([] if restarted else ["desktop-login.oga"]), (restarted, got)
        finally:
            stop_process(compositor)
            log.close()
    print("PASS: login sound, and none for a restarted compositor")


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-event-sounds-") as directory:
        tmp = Path(directory)
        compile_fixtures(tmp)
        played = tmp / "played"
        played.touch()
        player = tmp / "bin/paplay"
        player.parent.mkdir()  # the whole PATH, so never the host's paplay
        player.write_text(PLAYER)
        player.chmod(0o755)
        (tmp / "data/sounds/child").mkdir(parents=True)
        (tmp / "data/sounds/child/index.theme").write_text("[Sound Theme]\nName=Child\nInherits=parent\nDirectories=stereo\n[stereo]\nOutputProfile=stereo\n")
        bell = sound(tmp, "child", "bell-window-system.oga")
        sounds = {name: sound(tmp, "parent", f"{name}.wav") for name in (
            "message-new-email", "dialog-information", "dialog-warning", "complete", "power-plug", "power-unplug", "battery-low",
            "device-added", "device-removed")}
        power(tmp, online=True)
        events = tmp / "uevents"
        address = f"unix:path={tmp}/bus"
        daemon = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--nopidfile", f"--address={address}", "--print-address=1"],
                                  stdout=subprocess.PIPE, text=True)
        assert daemon.stdout.readline().startswith(address)
        base = '[ipc]\nautomation = true\n[notifications]\ndnd = {dnd}\n[compositor]\nxwayland = false\nsound_theme = "child"\n'
        hook = str(tmp / "battery.so")

        def config(extra="automatic_sounds = true\n", dnd=False):
            return base.format(dnd=str(dnd).lower()) + extra

        compositor, log = spawn_compositor(tmp, config_content=config(""), env_extra={
            "XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "none"), "PLAYED": str(played),
            "PATH": str(player.parent), "REDIWM_FORCE_DBUS": "1", "DBUS_SESSION_BUS_ADDRESS": address,
            "REDIWM_TEST_BATTERY_DIR": str(tmp / "power_supply"), "REDIWM_TEST_BATTERY_SOCKET": str(events),
            **({"REDIWM_TEST_PRELOAD": hook} if CLINT else {"LD_PRELOAD": hook})})
        try:
            busctl = ["busctl", f"--address={address}"]
            wait_for(lambda: subprocess.run(busctl + ["status", NAME], capture_output=True).returncode == 0, "no notification service")
            with IPCClient(tmp, timeout=15) as ipc:
                total = 0

                def expect(what, *wanted):
                    """Exactly these files since the last call, in any order."""
                    nonlocal total
                    wait_for(lambda: len(played.read_text().splitlines()) >= total + len(wanted), f"{what}: no sound")
                    time.sleep(QUIET_S)
                    got = played.read_text().splitlines()[total:]
                    total += len(got)
                    assert sorted(got) == sorted(map(str, wanted)), (what, got)

                def reload(*args, **kwargs):
                    text = config(*args, **kwargs)
                    if CLINT:  # what the launcher adds to the first one
                        path = tmp / "rediwm-config.toml"
                        prefix = path.read_text().split("[ipc]")[0]
                        text = prefix + text if "[ipc]" not in prefix else text
                    (tmp / "rediwm-config.toml").write_text(text)
                    ipc.reload_config()

                def ring(count=1):
                    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                    subprocess.run([str(tmp / "bell"), str(count)], env=env, check=True, timeout=10)

                def refused(event):
                    try:
                        ipc.action("play_sound", {"event": event})
                    except IPCError as error:
                        return str(error)
                    raise AssertionError(f"{event} was not refused")

                def notify(hints=(), replaces=0, urgency=1):
                    hints = [("urgency", "y", str(urgency)), *hints]
                    reply = subprocess.check_output(busctl + ["--",
                        "call", NAME, OBJECT, NAME, "Notify", "susssasa{sv}i", "Test", str(replaces), "", "Title", "Body", "0",
                        str(len(hints)), *(part for hint in hints for part in hint), "-1"], text=True)
                    return int(reply.split()[1])

                # Manual playback and the listing, which name the standard bell.
                listing = ipc.request("get_sounds")
                listing = listing.get("Sounds", listing)
                rows = {row["name"]: row for row in listing["events"]}
                assert listing["theme"] == "child" and listing["player_available"], listing
                assert rows["bell"]["path"] == str(bell) and rows["complete"]["path"] == str(sounds["complete"]), rows
                assert not rows["service-login"]["available"], rows
                result = ipc.action("play_sound", {"event": "bell"})
                assert result["event"] == "bell" and result["pid"] > 0, result
                expect("play_sound", bell)
                assert refused("service-login") == "SoundEventUnavailable"
                assert refused("../../etc/passwd") == "UnknownSoundEvent"
                print("PASS: inherited themes, listing and manual playback")

                ring()
                expect("bell", bell)
                ring(16)
                expect("bell burst", bell)
                # The bell alone does not need automatic sounds; the rest does.
                notify()
                expect("automatic sounds are off")
                print("PASS: system bell and its limit")

                reload()
                first = notify([("sound-name", "s", "message-new-email")])
                expect("named notification", sounds["message-new-email"])
                notify([("sound-name", "s", "message-new-email")], replaces=first)
                expect("updated notification")
                notify([("suppress-sound", "b", "true")])
                expect("suppressed notification")
                notify([("sound-file", "s", str(bell)), ("sound-name", "s", "desktop-login")])
                expect("a file or another event cannot be named", sounds["dialog-information"])
                capabilities = subprocess.check_output(busctl + ["call", NAME, OBJECT, NAME, "GetCapabilities"], text=True)
                assert "sound" not in capabilities, capabilities
                reload(dnd=True)
                notify()
                expect("do not disturb")
                notify(urgency=2)
                expect("critical during do not disturb", sounds["dialog-warning"])
                reload()
                print("PASS: notifications, updates, suppression and do not disturb")

                uevents = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)

                def supply(**state):
                    power(tmp, **state)
                    uevents.sendto(b"change@/devices/power_supply/AC\0SUBSYSTEM=power_supply\0", str(events))

                supply(online=True)
                expect("no change of power")
                supply(online=False)
                expect("unplugged", sounds["power-unplug"])
                supply(online=False, percent=70)
                expect("still unplugged")
                supply(online=True)
                expect("plugged in", sounds["power-plug"])
                supply(online=False, percent=5)
                expect("low battery", sounds["battery-low"])
                supply(online=False, percent=4)
                expect("low battery is said once")
                # Which also takes the warning off the screen, and out of the way.
                supply(online=True)
                expect("plugged in again", sounds["power-plug"])
                print("PASS: power edges and the low battery warning")

                if CLINT:
                    def device(kind, number):
                        compositor.input_events.sendall(struct.pack("=iii", ord(kind), number, 0))
                    device("a", 0)
                    device("a", 1)
                    expect("plugged in once", sounds["device-added"])
                    device("r", 0)
                    device("r", 1)
                    expect("unplugged once", sounds["device-removed"])
                    print("PASS: physical devices, simulated")

                if CLINT and not (Path(os.environ["REDIWM_TEST_CLINT_BINARY"]).parent / "rediwm-settings").exists():
                    print("SKIP: Settings is not built beside Clint")
                else:
                    settings(ipc, tmp, expect, sounds)
                    reload()

                reload('automatic_sounds = true\nsound_disabled_events = ["complete", "bell"]\n')
                assert refused("complete") == "SoundEventDisabled"
                ring()
                expect("disabled events")
                # Settings previews what is off, but not what the theme forbids.
                ipc.action("settings_action", {"action": {"preview_sound": "complete"}})
                expect("preview", sounds["complete"])
                marker = sound(tmp, "child", "complete.disabled")
                try:
                    ipc.action("settings_action", {"action": {"preview_sound": "complete"}})
                    raise AssertionError("the marker did not silence the preview")
                except IPCError as error:
                    assert str(error) == "SoundEventDisabled", error
                marker.unlink()
                reload("automatic_sounds = true\nsound_enabled = false\n")
                ring()
                notify()
                expect("all sounds off")
                reload()
                player.unlink()
                assert refused("complete") == "SoundPlayerUnavailable"
                ring()
                notify()
                expect("no player")
                assert compositor.poll() is None and ipc.request("version")
                print("PASS: disabled events, previews, markers and a missing player")
            sound(tmp, "child", "desktop-login.oga")
            sound(tmp, "child", "audio-volume-change.oga")
            player.write_text(PLAYER)
            player.chmod(0o755)
            env = {"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "none"), "PLAYED": str(played),
                   "PATH": str(player.parent)}
            if not CLINT:
                login(tmp, {**env, "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent-rediwm-test-bus"}, played)
            if all(shutil.which(name) for name in ("pipewire", "pipewire-pulse", "wireplumber", "pactl")):
                volume(tmp, env, played)
            else:
                print("SKIP: volume keys need PipeWire, WirePlumber and pactl")
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-4000:])
            raise
        finally:
            stop_process(compositor)
            log.close()
            stop_process(daemon)


if __name__ == "__main__":
    run()
