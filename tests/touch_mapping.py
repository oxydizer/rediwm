#!/usr/bin/env python3
"""Touchscreen output mapping: policy, lifecycle, Settings, IPC and restart.

The noninstalled preload fixture supplies wlr_touch devices with stable
identity facts, injects touch events and records the compositor's cursor
mapping decisions; a real wl_touch peer exercises native delivery. No host
input hardware or production testing hook is used.
"""
import json
import os
import shlex
import struct
import subprocess
import tempfile
import time
import tomllib
from pathlib import Path

from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import UIDriver

ROOT = Path(__file__).resolve().parents[1]
INITIAL = '''# keep this comment
[input]
pointer_speed = -0.4

# keep this disconnected device
[[input_device]]
id = "stale-device"
natural_scroll = false # preserve this inline comment

[compositor]
xwayland = false
'''

CONNECT, DISCONNECT, DOWN, MOTION, UP, FRAME = 1, 2, 3, 4, 5, 6
NO_BACKEND, BACKEND_1, BACKEND_2 = 0, 1, 2


def wait(condition, description):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        result = condition()
        if result:
            return result
        time.sleep(.05)
    raise AssertionError(description)


class Fixture:
    def __init__(self, directory, hook, config):
        self.directory = directory
        self.fifo = directory / "touch-commands"
        self.state_file = directory / "touch-state.json"
        self.config_file = directory / "rediwm-config.toml"
        os.mkfifo(self.fifo, 0o600)
        self.fd = os.open(self.fifo, os.O_RDWR | os.O_NONBLOCK)
        self.process, self.log = spawn_compositor(directory, scale=os.getenv("REDIWM_TEST_SCALE", "1"), outputs="2", config_content=config, env_extra={
            "LD_PRELOAD": str(hook),
            "REDIWM_TEST_TOUCH_COMMANDS": str(self.fifo),
            "REDIWM_TEST_TOUCH_STATE": str(self.state_file),
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent/rediwm-test-bus",
            "PULSE_SERVER": "unix:/nonexistent/rediwm-test-audio",
            "REDIWM_THEME": "",
            "HOME": str(directory / "home"),
            "XDG_CONFIG_HOME": str(directory / "config"),
            "XDG_DATA_HOME": str(directory / "data"),
            "XDG_CACHE_HOME": str(directory / "cache"),
            "REDIWM_APP_SCOPES": "0",
        })

    def close(self):
        stop_process(self.process)
        self.log.close()
        os.close(self.fd)

    def state(self):
        return json.loads(self.state_file.read_text())

    def command(self, cmd, index, param=0, x=0.0, y=0.0):
        if cmd == CONNECT:
            assert not self.state()[index]["live"]
        elif cmd == DISCONNECT:
            assert self.state()[index]["live"]
        # The snapshot the fixture writes after the compositor processed the
        # event is the barrier: a returned command has already taken effect.
        before = self.state_file.stat().st_mtime_ns
        os.write(self.fd, struct.pack("<IIIxxxxdd", cmd, index, param, x, y))
        wait(lambda: self.state_file.stat().st_mtime_ns != before, "fixture command")
        if cmd in (CONNECT, DISCONNECT):
            wait(lambda: self.state()[index]["live"] == (cmd == CONNECT), "touch hotplug")

    def touch(self, cmd, index, touch_id=0, x=0.5, y=0.5):
        self.command(cmd, index, touch_id, x, y)
        self.command(FRAME, index)

    def mapped(self, index):
        name = self.state()[index]["mapped"]
        return name or None

    def wait_mapped(self, index, name):
        wait(lambda: self.mapped(index) == name, f"device {index} mapped to {name!r}")

    def saved(self):
        return tomllib.loads(self.config_file.read_text())


class TouchPeer:
    def __init__(self, tmp, display, no_touch=False):
        self.tmp = tmp
        self.log = open(tmp / "touch-peer.log", "w+")
        protocol_dir = subprocess.check_output(
            ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip()
        protocol = Path(protocol_dir) / "stable/xdg-shell/xdg-shell.xml"
        for mode, target in (("client-header", "xdg-shell-client-protocol.h"), ("private-code", "xdg-shell-protocol.c")):
            subprocess.run(["wayland-scanner", mode, str(protocol), str(tmp / target)], check=True)
        self.binary = tmp / "touch-peer"
        subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{tmp}",
                        str(ROOT / "tests/touch_mapping_client.c"), str(tmp / "xdg-shell-protocol.c"),
                        "-lwayland-client", "-o", str(self.binary)], check=True)
        env = {**os.environ, "WAYLAND_DISPLAY": display, "XDG_RUNTIME_DIR": str(tmp)}
        if no_touch:
            env["REDIWM_TEST_NO_TOUCH"] = "1"
        self.process = subprocess.Popen([str(self.binary)], env=env, stdout=self.log, stderr=subprocess.STDOUT, stdin=subprocess.PIPE, text=True)

    def text(self):
        self.log.flush()
        return Path(self.log.name).read_text()

    def wait(self, marker):
        wait(lambda: marker in self.text(), f"peer missing {marker!r}: {self.text()[-800:]}")

    def sync(self):
        expected = self.text().count("sync-done") + 1
        self.process.stdin.write("sync\n")
        self.process.stdin.flush()
        wait(lambda: self.text().count("sync-done") == expected, "peer event barrier")

    def close(self):
        self.process.stdin.write("quit\n")
        self.process.stdin.flush()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
        self.log.close()


def touchscreens(ipc):
    return ipc.query("get_touchscreens")


def by_name(ipc, name):
    return next(t for t in touchscreens(ipc) if t["name"] == name)


def output_boxes(ipc):
    return {out["name"]: out for out in ipc.get_outputs()}


def select_option(ui, ipc, name, index, expect_change=True):
    ui.click(ui.scroll_into_view(name), panel="control_center")
    ui.wait_settled("control_center")
    ipc.key_down_up(102)  # Home
    for _ in range(index):
        ipc.key_down_up(108)  # Down
    ipc.key_down_up(28)  # Return
    ui.wait_settled("control_center")
    if expect_change:
        wait(lambda: ui.find(name)["selected_index"] == index and not ui.find(name)["open"], f"{name} selection")


def option_index(ui, name, label):
    return ui.find(name)["options"].index(label)


def run_session(fixture, ipc, restart):
    boxes = output_boxes(ipc)
    assert set(boxes) == {"HEADLESS-1", "HEADLESS-2"}, boxes
    left, right = sorted(boxes.values(), key=lambda out: out["x"])
    assert left["x"] == 0 and right["x"] > left["x"], boxes
    # Touch fractions resolve inside whichever output a device maps to.
    def expect_pointer(state, out, fx, fy):
        assert abs(state["pointer_x"] - (out["x"] + fx * out["logical_width"])) < 1, (state, out)
        assert abs(state["pointer_y"] - (out["y"] + fy * out["logical_height"])) < 1, (state, out)

    if restart:
        # Session 1's assignment is stored and applied to the reconnected device.
        fixture.command(CONNECT, 0)
        fixture.wait_mapped(0, "HEADLESS-2")
        listing = by_name(ipc, "Fixture Touchscreen A")
        assert listing["configured_output"] == "HEADLESS-2" and listing["mapping"] == "configured"
        records = fixture.saved()["input_device"]
        assert next(r for r in records if r["id"] == "stale-device") == {"id": "stale-device", "natural_scroll": False}
        assert "# keep this comment" in fixture.config_file.read_text()
        print("PASS: assignment survives compositor restart with unrelated records intact")
        return

    # Automatic mapping: no record, no backend association, no built-in panel.
    fixture.command(CONNECT, 0)
    fixture.wait_mapped(0, None)
    listing = by_name(ipc, "Fixture Touchscreen A")
    assert listing["id"] and listing["mapping"] == "layout" and listing["configured_output"] is None
    identity_a = listing["id"]
    print("PASS: an unassigned touchscreen spans the desktop and reports no stored mapping")

    # Pointer emulation follows the full layout while unassigned.
    fixture.touch(DOWN, 0, x=.9, y=.5)
    state = ipc.get_input_state()
    expect_pointer(state, right, .8, .5)  # 0.9 of the full layout lands right.
    fixture.touch(UP, 0)
    print("PASS: pointer emulation follows the full layout while unassigned")

    # The backend-reported association maps without any stored record.
    fixture.command(DISCONNECT, 0)
    fixture.command(CONNECT, 0, BACKEND_1)
    fixture.wait_mapped(0, "HEADLESS-1")
    assert by_name(ipc, "Fixture Touchscreen A")["mapping"] == "backend"
    out = boxes["HEADLESS-1"]
    fixture.touch(DOWN, 0, x=.25, y=.75)
    expect_pointer(ipc.get_input_state(), out, .25, .75)
    fixture.touch(UP, 0)
    print("PASS: backend-reported association and coordinate mapping")

    # IPC assignment and reporting; the file gains only this record.
    ipc.action("set_touch_mapping", {"id": identity_a, "output": "HEADLESS-2"})
    fixture.wait_mapped(0, "HEADLESS-2")
    listing = by_name(ipc, "Fixture Touchscreen A")
    assert listing["mapping"] == "configured" and listing["effective_output"] == "HEADLESS-2"
    record = next(r for r in fixture.saved()["input_device"] if r.get("output"))
    assert record["output"] == "HEADLESS-2" and record["id"] == identity_a
    print("PASS: IPC assignment persists and reports configured and effective state")

    # IPC rejects unknown ids, unknown outputs and ambiguous identities.
    for params in ({"id": "touch-v1:nope", "output": "HEADLESS-1"},
                   {"id": identity_a, "output": "DP-9"}):
        try:
            ipc.action("set_touch_mapping", params)
            raise AssertionError(params)
        except IPCError as err:
            assert str(err) in ("UnknownTouchscreen", "UnknownOutput"), err
    fixture.command(CONNECT, 2)  # Same hardware facts as device 0: ambiguous.
    fixture.wait_mapped(2, None)
    # The existing peer must lose its explicit assignment immediately.
    assert fixture.mapped(0) == "HEADLESS-1", fixture.state()
    assert by_name(ipc, "Fixture Touchscreen A")["mapping"] == "backend"
    for entry in touchscreens(ipc):
        if entry["name"] == "Fixture Touchscreen A":
            assert entry["id"] is None, entry
        try:
            ipc.action("set_touch_mapping", {"id": identity_a, "output": "HEADLESS-1"})
            raise AssertionError("ambiguous identity accepted")
        except IPCError as err:
            assert str(err) == "UnknownTouchscreen", err
    fixture.command(DISCONNECT, 2)
    assert fixture.mapped(0) == "HEADLESS-1", fixture.state()
    assert by_name(ipc, "Fixture Touchscreen A")["id"] is None
    assert next(r for r in fixture.saved()["input_device"] if r["id"] == identity_a)["output"] == "HEADLESS-2"
    print("PASS: collision remaps the existing peer and preserves its stored assignment")
    fixture.command(DISCONNECT, 0)
    fixture.command(CONNECT, 0, BACKEND_1)
    fixture.wait_mapped(0, "HEADLESS-2")  # Reconnection restores the assignment.
    print("PASS: ambiguous identities are unavailable; reconnect restores the assignment")

    # An unavailable assigned display suspends delivery instead of remapping.
    ipc.action("set_output_config", {"output": "HEADLESS-2", "enabled": False})
    fixture.wait_mapped(0, None)
    listing = by_name(ipc, "Fixture Touchscreen A")
    assert listing["mapping"] == "suspended" and listing["configured_output"] == "HEADLESS-2"
    before = ipc.get_input_state()
    fixture.touch(DOWN, 0, x=.5, y=.5)
    state = ipc.get_input_state()
    assert state["pointer_x"] == before["pointer_x"] and not state["held_buttons"], state
    fixture.touch(UP, 0)
    ipc.action("set_output_config", {"output": "HEADLESS-2", "enabled": True})
    fixture.wait_mapped(0, "HEADLESS-2")
    out = boxes["HEADLESS-2"]
    fixture.touch(DOWN, 0, x=.5, y=.5)
    expect_pointer(ipc.get_input_state(), out, .5, .5)
    fixture.touch(UP, 0)
    print("PASS: a suspended touchscreen touches nothing until its display returns")

    # Settings drives the same mutation: selector, status, reset.
    ui = UIDriver(ipc)
    ipc.action("open_control_center")
    ui.wait_settled("control_center")
    ui.click("control_center/settings_sidebar/nav/input", panel="control_center")
    ui.wait_settled("control_center")
    assert ui.find("touch_device")["selected_index"] is not None
    select_option(ui, ipc, "touch_output", option_index(ui, "touch_output", "HEADLESS-1"))
    fixture.wait_mapped(0, "HEADLESS-1")
    assert by_name(ipc, "Fixture Touchscreen A")["mapping"] == "configured"
    assert any(w["label"] == "Touch input is assigned to HEADLESS-1." for w in ui.widgets())
    # A failed save leaves the previous mapping and record intact.
    backup = fixture.config_file.with_suffix(".backup")
    fixture.config_file.rename(backup)
    fixture.config_file.mkdir()
    try:
        select_option(ui, ipc, "touch_output", option_index(ui, "touch_output", "HEADLESS-2"), expect_change=False)
        wait(lambda: any(w["label"] == "Could not save. The previous settings were restored."
                         for w in ui.widgets()), "failed touchscreen save status")
        assert fixture.mapped(0) == "HEADLESS-1", "mapping changed despite a failed save"
    finally:
        fixture.config_file.rmdir()
        backup.rename(fixture.config_file)
    assert next(r for r in fixture.saved()["input_device"] if r["id"] == identity_a)["output"] == "HEADLESS-1"
    select_option(ui, ipc, "touch_output", 0)  # Automatic again.
    fixture.wait_mapped(0, "HEADLESS-1")  # The backend association still applies.
    assert by_name(ipc, "Fixture Touchscreen A")["mapping"] == "backend"
    assert not any(r.get("output") for r in fixture.saved()["input_device"])
    # Assign through the UI, then the Reset button restores automatic.
    select_option(ui, ipc, "touch_output", option_index(ui, "touch_output", "HEADLESS-2"))
    fixture.wait_mapped(0, "HEADLESS-2")
    wait(lambda: not ui.find("touch_reset", panel="control_center")["is_disabled"],
         "Reset became enabled after Settings rebuilt with explicit mapping")
    reset = ui.scroll_into_view("touch_reset", panel="control_center")
    ui.panel_click("control_center", reset["path"])
    fixture.wait_mapped(0, "HEADLESS-1")
    wait(lambda: ui.find("touch_reset", panel="control_center")["is_disabled"],
         "Reset became disabled after Settings rebuilt with automatic mapping")
    assert ui.find("touch_output", panel="control_center")["selected_index"] == 0
    assert not any(r.get("output") for r in fixture.saved()["input_device"])
    print("PASS: Settings selector, failed-save rollback and reset to automatic")

    # A stored assignment whose display is disabled stays visible, disabled.
    ipc.action("set_touch_mapping", {"id": identity_a, "output": "HEADLESS-1"})
    ipc.action("set_output_config", {"output": "HEADLESS-1", "enabled": False})
    wait(lambda: ui.find("touch_output")["selected_index"] == 2 and 2 in ui.find("touch_output")["disabled_options"],
         "unavailable assignment kept visible but not selectable")
    assert any(w["label"] == "Waiting for HEADLESS-1 to reconnect. Touch input is paused." for w in ui.widgets())
    ipc.action("set_output_config", {"output": "HEADLESS-1", "enabled": True})
    fixture.wait_mapped(0, "HEADLESS-1")
    print("PASS: an unreachable assignment is shown, explained and never silently dropped")

    # Configuration reload re-evaluates mappings without touching other records.
    text = fixture.config_file.read_text()
    assigned = text.replace('output = "HEADLESS-1"', "")
    assert assigned != text
    fixture.config_file.write_text(assigned)
    ipc.reload_config()
    fixture.wait_mapped(0, "HEADLESS-1")  # The backend association takes over.
    listing = by_name(ipc, "Fixture Touchscreen A")
    assert listing["mapping"] == "backend" and listing["configured_output"] is None
    fixture.config_file.write_text(text)
    ipc.reload_config()
    fixture.wait_mapped(0, "HEADLESS-1")
    wait(lambda: by_name(ipc, "Fixture Touchscreen A")["mapping"] == "configured", "reload restored the assignment")
    assert "# preserve this inline comment" in fixture.config_file.read_text()
    print("PASS: reload re-evaluates the mapping and preserves unrelated records")

    # A client without wl_touch gets pointer emulation, and a remap during
    # the press releases the button instead of leaving it stuck.
    ipc.action("close_panel", {"panel": "control_center"})
    from xwayland_support import wayland_display_name
    display = wayland_display_name(Path(fixture.directory))
    peer = TouchPeer(Path(fixture.directory), display, no_touch=True)
    try:
        peer.wait("ready")
        win = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm.touch-peer")
        hit = ipc.query("hit_test", {"x": win["x"] + win["width"] // 2, "y": win["y"] + win["height"] // 2})
        peer_output = hit["output"]
        out = boxes[peer_output]
        ipc.action("set_touch_mapping", {"id": identity_a, "output": peer_output})
        fixture.wait_mapped(0, peer_output)
        fixture.touch(DOWN, 0, x=.5, y=.5)
        peer.wait("pointer-button 272 press")
        fixture.command(CONNECT, 1)
        identity_b = by_name(ipc, "Fixture Touchscreen B")["id"]
        ipc.action("set_touch_mapping", {"id": identity_b, "output": peer_output})
        fixture.wait_mapped(1, peer_output)
        peer.sync()
        assert "pointer-button 272 release" not in peer.text(), "unrelated mapping released the active press"
        fixture.command(DISCONNECT, 1)
        peer.sync()
        assert "pointer-button 272 release" not in peer.text(), "unrelated disconnect released the active press"
        print("PASS: unrelated mapping changes preserve pointer emulation")
        ipc.action("set_touch_mapping", {"id": identity_a, "output": "HEADLESS-1" if peer_output == "HEADLESS-2" else "HEADLESS-2"})
        peer.wait("pointer-button 272 release")
        fixture.touch(UP, 0)  # The canceled point's up arrives unbalanced; ignored.
        # Nothing is stuck: a fresh touch on the reassigned display presses again.
        ipc.action("set_touch_mapping", {"id": identity_a, "output": peer_output})
        fixture.wait_mapped(0, peer_output)
        fixture.touch(DOWN, 0, x=.5, y=.5)
        wait(lambda: peer.text().count("pointer-button 272 press") == 2, "fresh press after a canceled sequence")
        fixture.touch(UP, 0)
        peer.wait("pointer-button 272 release")
        print("PASS: pointer-emulated clients see a press, and a remap releases it")
    finally:
        peer.close()

    # Native wl_touch delivery: two devices, same raw touch id, distinct seat ids.
    peer = TouchPeer(Path(fixture.directory), display)
    try:
        peer.wait("touch-bound")
        peer.wait("ready")
        win = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm.touch-peer")
        hit = ipc.query("hit_test", {"x": win["x"] + win["width"] // 2, "y": win["y"] + win["height"] // 2})
        peer_output = hit["output"]
        other_output = "HEADLESS-1" if peer_output == "HEADLESS-2" else "HEADLESS-2"
        fixture.command(CONNECT, 1)
        ipc.action("set_touch_mapping", {"id": by_name(ipc, "Fixture Touchscreen B")["id"], "output": peer_output})
        fixture.wait_mapped(1, peer_output)
        ipc.action("set_touch_mapping", {"id": identity_a, "output": peer_output})
        fixture.wait_mapped(0, peer_output)
        fixture.touch(DOWN, 0, touch_id=0)
        fixture.touch(DOWN, 1, touch_id=0)
        wait(lambda: peer.text().count("touch-down") == 2, "both devices delivered a wl_touch down")
        downs = [line for line in peer.text().splitlines() if line.startswith("touch-down")]
        first, second = (line.split() for line in downs)
        assert first[3] != second[3], downs  # seat-global ids never collide
        assert float(first[4]) == float(second[4]), downs
        # Change a persisted record without changing either effective mapping.
        text = fixture.config_file.read_text()
        changed = text.replace("pointer_speed = -0.4", "pointer_speed = -0.3")
        # Change a disconnected device override to exercise input-device remap.
        changed = changed.replace("natural_scroll = false", "natural_scroll = true")
        assert changed != text
        fixture.config_file.write_text(changed)
        ipc.reload_config()
        fixture.touch(MOTION, 0, touch_id=0, x=.7, y=.6)
        fixture.touch(MOTION, 1, touch_id=0, x=.7, y=.6)
        wait(lambda: peer.text().count("touch-motion") == 2, "both devices delivered motion")
        fixture.touch(UP, 0, touch_id=0)
        fixture.touch(UP, 1, touch_id=0)
        wait(lambda: peer.text().count("touch-up") == 2, "both devices delivered up")
        assert "touch-cancel" not in peer.text()
        fixture.config_file.write_text(text)
        ipc.reload_config()
        print("PASS: unchanged effective mappings preserve native touch sequences across reload")
        # Changing the mapping during a client-routed touch cancels it.
        fixture.touch(DOWN, 0, touch_id=1)
        wait(lambda: peer.text().count("touch-down") == 3, "third touch delivered")
        ipc.action("set_touch_mapping", {"id": identity_a, "output": other_output})
        peer.wait("touch-cancel")
        fixture.touch(UP, 0, touch_id=1)
        # Nothing is stuck: after the canceled sequence a fresh touch delivers.
        ipc.action("set_touch_mapping", {"id": identity_a, "output": peer_output})
        fixture.wait_mapped(0, peer_output)
        fixture.touch(DOWN, 0, touch_id=2)
        wait(lambda: peer.text().count("touch-down") == 4, "fresh touch after a canceled sequence")
        fixture.touch(UP, 0, touch_id=2)
        # The canceled touch ends with a cancel, never an up: three ups total.
        wait(lambda: peer.text().count("touch-up") == 3, "fresh touch released")
        print("PASS: native wl_touch with device-scoped tracking, seat-global ids and sequence cancellation")
    finally:
        peer.close()
    fixture.command(DISCONNECT, 1)
    ipc.action("set_touch_mapping", {"id": identity_a, "output": "HEADLESS-2"})


def build_hook(root):
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "wlroots-0.20", "wayland-server", "libinput", "libudev"], text=True))
    hook = root / "touch-mapping.so"
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                    str(ROOT / "tests/touch_mapping_hook.c"), "-o", str(hook), *flags, "-ldl"], check=True)
    return hook


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-touch-mapping-") as directory:
        root = Path(directory)
        hook = build_hook(root)
        config = INITIAL
        for restart in range(2):
            runtime = root / str(restart)
            runtime.mkdir(mode=0o700)
            fixture = Fixture(runtime, hook, config)
            try:
                with IPCClient(fixture.directory, timeout=15) as ipc:
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                    run_session(fixture, ipc, restart)
                    config = fixture.config_file.read_text()
            except Exception:
                fixture.log.flush()
                print(Path(fixture.log.name).read_text()[-6000:])
                raise
            finally:
                fixture.close()


if __name__ == "__main__":
    run()
