#!/usr/bin/env python3
"""Desktop sound mappings, Settings previews and opt-in playback with a private player."""

import os
from pathlib import Path
import tempfile
import tomllib
import wave

from desktop_zoom import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver


PANEL = "control_center"
CUES = {
    "session_login": "desktop-login",
    "session_logout": "desktop-logout",
    "screen_lock": "screen-lock",
    "screen_unlock": "screen-unlock",
    "window_open": "window-open",
    "window_close": "window-close",
    "window_minimize": "window-minimize",
    "workspace_switch": "workspace-switch",
    "notification_message": "message-new-instant",
    "notification_info": "dialog-information",
    "alert_warning": "dialog-warning",
    "alert_critical": "dialog-error",
    "ui_click": "button-pressed",
    "task_complete": "complete",
    "volume_tick": "audio-volume-change",
    "trash_empty": "trash-empty",
    "device_connected": "device-added",
    "device_disconnected": "device-removed",
    "battery_low": "battery-low",
    "screenshot": "camera-shutter",
}


def control(ui, name):
    matches = [widget for widget in ui.widgets(PANEL) if widget["name"] == name]
    assert len(matches) == 1, f"Expected one {PANEL}/{name}, found {len(matches)}"
    path = ui.scroll_into_view(name, panel=PANEL)["path"]
    return ui.panel_target(PANEL, path)


def check(ipc, tmp, calls, bell):
    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
    sounds = ipc.query("get_sounds")
    assert sounds["player_available"] and sounds["enabled"], sounds
    events = {event["name"]: event for event in sounds["events"]}
    bundled = ROOT / "zig-out/share/sounds/enterprise-lcars/stereo"
    source = ROOT / "assets/sounds/enterprise-lcars/stereo"
    for name in CUES.values():
        event = events[name]
        filename = f"{name}.wav"
        assert event["available"] and Path(event["path"]) == bundled / filename, event
        assert (bundled / filename).read_bytes() == (source / filename).read_bytes(), filename
        with wave.open(event["path"], "rb") as cue:
            assert (cue.getnchannels(), cue.getframerate(), cue.getsampwidth()) == (2, 44100, 2), event
            assert cue.getnframes() > 0 and cue.getcomptype() == "NONE", event

    ui = UIDriver(ipc)
    ipc.open_control_center()
    ui.wait_settled(PANEL)
    window = ui.client_window(app_id="rediwm-settings")
    ipc.wait_for("window_geometry_settled", window_id=window["id"])
    ui.panel_click(PANEL, "control_center/settings_sidebar/nav/audio")
    ui.wait_settled(PANEL)
    assert not control(ui, "automatic_sounds")["on"]
    assert not calls.read_text(), "Opening Settings played a sound before opt-in"

    def played(path):
        wait_for(lambda: str(path) in calls.read_text().splitlines(), f"No playback of {path}", timeout=5)

    # Previews and the existing system bell are independent of automatic playback.
    for mapping, event in CUES.items():
        preview = control(ui, f"preview_{mapping}")
        assert preview["role"] == "button", preview
        ui.panel_click(PANEL, preview["path"])
        played(bundled / f"{event}.wav")
        ui.wait_settled(PANEL)
    ipc.action("play_sound", {"event": "bell"})
    played(bell)
    expected = [str(bundled / f"{event}.wav") for event in CUES.values()]
    assert calls.read_text().splitlines() == [*expected, str(bell)], calls.read_text()

    toggle = control(ui, "automatic_sounds")
    ui.panel_click(PANEL, toggle["path"])
    ipc.wait_for_widget_state(toggle["path"], "on", True)
    config = tmp / "rediwm-config.toml"
    wait_for(lambda: tomllib.loads(config.read_text())["compositor"].get("automatic_sounds"),
             "Automatic sound setting was not saved")
    ipc.reload_config()
    ui.wait_settled(PANEL)
    assert control(ui, "automatic_sounds")["on"]
    # The bundled cues win over stock audio, but a mute marker still wins
    # over both. Preview must never add an automatic button click.
    stock = bell.with_name("window-close.wav")
    stock.touch()
    bell.with_name("window-open.disabled").touch()
    events = {event["name"]: event for event in ipc.query("get_sounds")["events"]}
    assert not events["window-open"]["enabled"], events["window-open"]
    assert Path(events["window-close"]["path"]) == bundled / "window-close.wav"
    preview = control(ui, "preview_session_login")
    ui.panel_click(PANEL, preview["path"])
    wait_for(lambda: calls.read_text().splitlines().count(str(bundled / "desktop-login.wav")) == 2,
             "Preview did not play after opt-in")
    ipc.close_window(window["id"])
    ui.wait_absent(PANEL)
    wait_for(lambda: calls.read_text().splitlines().count(str(bundled / "window-close.wav")) == 2,
             "Closing Settings did not trigger the opted-in window-close sound", timeout=5)
    assert calls.read_text().splitlines().count(str(bundled / "button-pressed.wav")) == 1


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-event-sounds-") as directory:
        tmp = Path(directory)
        calls = tmp / "playbacks"
        calls.touch()
        player = tmp / "paplay"
        player.write_text('#!/bin/sh\nprintf "%s\\n" "$4" >> "$XDG_RUNTIME_DIR/playbacks"\n')
        player.chmod(0o700)
        bell = tmp / "sounds/freedesktop/stereo/bell.wav"
        bell.parent.mkdir(parents=True)
        bell.touch()
        env = {
            "PATH": f"{tmp}:{os.environ['PATH']}",
            "XDG_DATA_HOME": str(tmp),
            "XDG_DATA_DIRS": str(tmp / "share"),
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={tmp}/no-bus",
            "PULSE_SERVER": f"unix:{tmp}/no-pulse",
        }
        config = "[compositor]\nxwayland = false\n[animations]\nenabled = false\n"
        process, log = spawn_compositor(tmp, config_content=config, env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                check(ipc, tmp, calls, bell)
        finally:
            stop_process(process)
            log.close()
    print("PASS: bundled WAVs, Audio previews, system bell and opt-in window sounds")


if __name__ == "__main__":
    run()
