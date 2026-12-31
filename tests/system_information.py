#!/usr/bin/env python3
"""Exercise discovery, reporting and live Settings with an isolated home."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile

from hardware_keys import wait
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

HELPER = Path(__file__).resolve().parents[1] / "zig-out/bin/rediwm-system-info"
PANEL = "control_center"


def fixtures(tmp):
    marker = "private-identifier"
    request = dict(action="load", choice=0, format=0, tab="overview", uptime=100, ram=None, renderer="pixman",
                   backend="headless", displays=[], version="demo", date="unknown", commit="unknown",
                   gl_renderer="", gl_version="", drm=None, dmabuf=False, battery=False, charge=None,
                   health=None, qt_colors=False, gtk_colors=False, fallback=False, xwayland=False,
                   zig="test", cpu_frame={"samples": 0, "avg_ms": 0}, gpu_elapsed={"samples": 0, "avg_ms": 0},
                   timing={"frame_time_ms": 0, "missed_frames": 0}, benchmarks=[""] * 3)
    env = dict(os.environ, HOME=str(tmp), XDG_CONFIG_HOME=str(tmp), XDG_CACHE_HOME=str(tmp),
               XDG_RUNTIME_DIR=str(tmp), PATH="", USER=marker, LOGNAME=marker,
               DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-system-bus",
               DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent-rediwm-session-bus")
    env.pop("WAYLAND_DISPLAY", None)
    env.pop("DISPLAY", None)

    def probe(helper=HELPER, **changes):
        raw = subprocess.check_output([helper, json.dumps(dict(request, **changes))],
                                      env=env, timeout=35)
        return json.loads(raw)

    view = probe()
    assert view["name"]
    staged = tmp / "bin" / HELPER.name
    staged.parent.mkdir(exist_ok=True)
    shutil.copy2(HELPER, staged)
    viewer = staged.with_name("rediwm-logs")
    viewer.touch(mode=0o600)
    assert probe(staged)["log_viewer"] != str(viewer)
    viewer.chmod(0o700)
    assert probe(staged)["log_viewer"] == str(viewer)
    assert any(item["value"] == "Software" for group in view["groups"] for item in group["rows"])
    assert probe(action="override", choice=3)["icon"] == "mini-pc"
    assert probe()["device"] == 3
    assert probe(action="override", choice=0)["device"] == 0
    for style, suffix in enumerate((".txt", ".md", ".json")):
        summary = probe(action="copy", format=style)["summary"]
        report = Path(probe(action="export_report", format=style)["saved"])
        assert report.parent == tmp / "Downloads"
        assert report.suffix == suffix and report.stat().st_mode & 0o077 == 0
        full = report.read_text()
        assert "Not run" in full
        for body, count in ((summary, 2), (full, 6)):
            assert marker not in body and str(tmp) not in body
            if style == 2:
                assert len(json.loads(body)["sections"]) == count
            elif style == 1:
                assert body.startswith("# Overview")
            else:
                assert body.startswith("Overview")
        report.unlink()


def close_during_probe(tmp, ipc, env):
    # Only the grandchild holds the connection. EOF proves that closing
    # Settings stopped it even when no more child events can be dispatched.
    settings = tmp / "bin/rediwm-settings"
    settings.parent.mkdir(exist_ok=True)
    shutil.copy2(HELPER.with_name(settings.name), settings)
    helper = settings.with_name(HELPER.name)
    helper.write_text(f"""#!{sys.executable}
import os, socket
if os.fork():
    os.wait()
else:
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(30)
        client.connect(os.path.join(os.environ["HOME"], "probe.sock"))
        client.recv(1)
""")
    helper.chmod(0o700)
    display = next(path.name for path in tmp.glob("wayland-*") if path.is_socket())
    child_env = dict(os.environ, **env, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
    child_env.pop("REDIWM_SOCKET", None)
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(tmp / "probe.sock"))
        listener.listen()
        listener.settimeout(10)
        process = subprocess.Popen([settings, "--page", "system_info"], env=child_env)
        try:
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(3)
                ipc.wait_for("window_mapped", app_id="rediwm-settings")
                window, = [item for item in ipc.get_windows() if item["app_id"] == "rediwm-settings"]
                ipc.close_window(window["id"])
                assert process.wait(timeout=5) == 0
                try:
                    assert connection.recv(1) == b""
                except TimeoutError as error:
                    raise AssertionError("diagnostic grandchild survived Settings") from error
        finally:
            stop_process(process)


def live(tmp):
    env = {"HOME": str(tmp), "XDG_CONFIG_HOME": str(tmp), "XDG_CACHE_HOME": str(tmp),
           "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent-rediwm-test-bus"}
    process, log = spawn_compositor(tmp, env_extra=env, config_content=
                                    "[compositor]\nxwayland=false\n[animations]\nenabled=false\n")
    try:
        with IPCClient(tmp) as ipc:
            ui = UIDriver(ipc)

            def click(name):
                matches = [node for node in ui.widgets(PANEL) if node["name"] == name]
                assert len(matches) == 1, (name, matches)
                ui.scroll_into_view(name, panel=PANEL)
                ui.panel_click(PANEL, ui.find(name, panel=PANEL)["path"])
                ui.wait_settled(PANEL)

            def ready():
                wait(lambda: any(node["name"] == "info_refresh" for node in ui.widgets(PANEL)),
                     "system probe did not finish", timeout=35)
                ui.wait_settled(PANEL)
                assert ui.find("info_card_0", panel=PANEL)

            assert ipc.query("get_settings_state").get("diagnostics") is None
            snapshot = ipc.query("get_settings_state", {"diagnostics": True})
            assert snapshot["diagnostics"]["renderer"] == ipc.get_runtime()["renderer"]
            assert snapshot["diagnostics"]["backend"]
            assert any(output["backend"] == "Headless" for output in snapshot["outputs"])
            invalid = ipc.send_raw(json.dumps({"version": 1, "command": "get_settings_state",
                                               "params": {"diagnostics": "yes"}}))
            assert "Err" in invalid, invalid
            close_during_probe(tmp, ipc, env)
            ipc.open_control_center()
            ui.wait_settled(PANEL)
            width = ipc.get_shell_state()[PANEL]["box"]["width"]
            click("settings_search")
            ipc.type_text("vulkan")
            ui.wait_settled(PANEL)
            ready()
            assert ipc.get_shell_state()[PANEL]["box"]["width"] == width
            assert any(node["label"] == "DMA-BUF" for node in ui.widgets(PANEL))
            ipc.key_press("Escape")
            ui.wait_settled(PANEL)
            click("general")
            click("system_info")
            ready()
            click("info_overview")
            ready()
            assert ui.find("info_banner", panel=PANEL)
            assert ui.find("info_card_0", panel=PANEL)["box"]["y"] == ui.find("info_card_1", panel=PANEL)["box"]["y"]
            click("info_device")
            ipc.key_press("Down")
            ipc.key_press("Return")
            wait(lambda: (tmp / "rediwm/device-type").exists(), "device override was not saved")
            ready()
            click("info_device")
            ipc.key_press("Up")
            ipc.key_press("Return")
            wait(lambda: not (tmp / "rediwm/device-type").exists(), "automatic detection was not restored")
            ready()
            for tab in ("hardware", "software", "compatibility", "performance", "overview"):
                click("info_" + tab)
                ready()
            click("info_format")
            ipc.key_press("Down")
            ipc.key_press("Down")
            ipc.key_press("Return")
            ui.wait_settled(PANEL)
            click("info_copy")
            ready()
            display = next(path.name for path in tmp.glob("wayland-*") if path.is_socket())
            summary = subprocess.check_output(["wl-paste", "-n"], timeout=5,
                                             env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display))
            overview = json.loads(summary)["sections"]["Overview"]
            assert any(item["label"] == "Renderer" and item["value"] == snapshot["diagnostics"]["renderer"]
                       for group in overview for item in group["rows"]), "live renderer missing from summary"
            click("info_export")
            ready()
            report, = (tmp / "Downloads").glob("RediWM-report-*.json")
            assert report.stat().st_mode & 0o077 == 0
            assert len(json.loads(report.read_text())["sections"]) == 6
            window = next(window for window in ipc.get_windows() if window["app_id"] == "rediwm-settings")
            ipc.action("set_window_size", {"id": window["id"], "width": 480, "height": 540})
            ipc.wait_for("window_geometry_settled", window_id=window["id"])
            ui.wait_settled(PANEL)
            assert ui.find("info_card_0", panel=PANEL)["box"]["y"] < ui.find("info_card_1", panel=PANEL)["box"]["y"]
            click("info_software")
            click("general")
    finally:
        stop_process(process)
        log.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-info-") as home:
        fixtures(Path(home))
        live(Path(home))
    print("PASS: System Information navigation, detection, reflow and private reports")
