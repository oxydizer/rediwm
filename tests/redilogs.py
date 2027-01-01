#!/usr/bin/env python3
"""RediLogs in a private compositor with a journalctl JSON export."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from xwayland_support import wait_for


def records():
    messages = [
        ("systemd", 6, "Finished daily cleanup\n" + "long diagnostic " * 900),
        ("pipewire", 4, "Buffer underrun"),
        ("NetworkManager", 6, "Wi-Fi connected"),
        ("RediWM", 7, "Output eDP-1 configured"),
        ("RediFlow", 6, "Started Sort downloads"),
        ("RediFlow", 3, "Failed to move invoice.pdf\nPermission denied  token=private\n"
         '{"Authorization":"Basic TEST_AUTH","Cookie":"sessionid=TEST_COOKIE"}'),
        ("kernel", 4, "USB device reset"),
        ("PackageKit", 6, "Installed software update"),
        ("RediDrop", 6, "Listening on port 44079"),
    ]
    for i, (process, priority, message) in enumerate(messages):
        # Reverse journal order, including both time range boundaries.
        age = (0, 1, 2, 3, 4, 5, 3600, 86400, 86401)[i]
        data = dict(__REALTIME_TIMESTAMP=str((1800000000 - age) * 1000000),
                    SYSLOG_IDENTIFIER=process, PRIORITY=str(priority), MESSAGE=message,
                    _PID="2841")
        if process.startswith("Redi") or process == "pipewire":
            data["_UID"] = str(os.getuid())
        yield json.dumps(data)


def controls(snapshot):
    return {item["id"] for item in snapshot["toolbar"]}


def run(accent):
    with tempfile.TemporaryDirectory(prefix="redilogs-") as directory:
        tmp = Path(directory)
        source = tmp / "journal.jsonl"
        source.write_text("\n".join(records()) + "\n")
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"),
                   XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"),
                   XDG_CACHE_HOME=str(tmp / "cache"), XDG_RUNTIME_DIR=directory,
                   DBUS_SESSION_BUS_ADDRESS="", WLR_RENDERER_ALLOW_SOFTWARE="1",
                   XDG_DATA_DIRS=f"{ROOT}/zig-out/share:/usr/local/share:/usr/share",
                   LANG="C", LC_ALL="C", TZ="UTC")
        compositor, log = spawn_compositor(
            tmp, env_extra=env, config_content=(
                '[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                '[animations]\nenabled = false\n'
                f'[theme]\naccent = "{accent}"\ninfo = "{accent}"\n'))
        app = None
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                app_env = dict(os.environ, **env, WAYLAND_DISPLAY=display,
                               REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
                app_env.pop("REDIWM_THEME", None)
                with (tmp / "logs.log").open("w") as output:
                    app = subprocess.Popen([ROOT / "zig-out/bin/rediwm-logs", "--file", source],
                                           env=app_env, stdout=output, stderr=output)
                window = wait_for(lambda: next((w for w in ipc.get_windows()
                                                if w["app_id"] == "rediwm-logs"), None),
                                  lambda: "RediLogs did not map\n" + (tmp / "logs.log").read_text())
                ui.client_focus(window)
                ipc.wait_for("window_geometry_settled", window_id=window["id"])

                def click(target, **kwargs):
                    ui.client_click(window, target, **kwargs)

                def entries(*ids):
                    wanted = {f"entry-{value}" for value in ids}
                    ui.wait_client(window, lambda snap: {key for key in controls(snap)
                                   if key.startswith("entry-")} == wanted, what=str(wanted))

                def capture(name):
                    folder = Path(os.environ.get("REDIWM_TEST_CAPTURE_DIR", tmp))
                    path = folder / f"{name}-{accent[1:]}.png"
                    path.unlink(missing_ok=True)
                    ipc.wait_for_frame()
                    ipc.screenshot(path=str(path))
                    # Check the themed Info text within its entry's live bounds.
                    entry = ui.client_locate(window, "entry-4")["rect"]
                    box = ipc.get_window_debug(window["id"])["client_box"]
                    x, y = box["x"] + entry["x"], box["y"] + entry["y"]
                    with Image.open(path) as image:
                        region = image.convert("RGB").crop((x, y, x + entry["w"], y + entry["h"]))
                        expected = tuple(bytes.fromhex(accent[1:]))
                        assert any(max(abs(a-b) for a, b in zip(pixel, expected)) < 8
                                   for _, pixel in region.getcolors(region.width * region.height)), "severity ignored the info token"

                entries(*range(9))
                click("range")
                ipc.key_press("Down")
                ipc.key_press("Return")
                entries(*range(7))
                click("range")
                ipc.key_press("End")
                ipc.key_press("Return")
                entries(*range(8))
                click("reset")
                entries(*range(9))
                click("entry-5")
                capture("all")
                click("copy")
                copied = subprocess.check_output(["wl-paste", "-n"], env=app_env, timeout=5)
                assert b"RediFlow[2841]" in copied and b"\nPermission denied  token=private" in copied
                click("entry-5", button=0x111)
                click({"menu": "only-process"})
                entries(4, 5)
                click("reset")
                click("entry-0")
                ui.wait_client(window, lambda snap: "details-scroll" in controls(snap),
                               what="scrollable full diagnostic")
                click("close-details")
                click("source-system")
                entries(0, 2)
                click("source-personal")
                entries(1, 3, 4, 5, 8)
                click("source-kernel")
                entries(6)
                click("source-updates")
                entries(7)
                click("source-rediwm")
                entries(3)
                click("source-applications")
                entries(1, 3, 4, 5, 8)
                click("app-search")
                ipc.type_text("flow")
                snap = ui.wait_client(window, lambda snap: len([key for key in controls(snap)
                                      if key.startswith("app-") and key != "app-search"]) == 1,
                                      what="one matching application")
                target, = (key for key in controls(snap)
                           if key.startswith("app-") and key != "app-search")
                click(target)
                entries(4, 5)
                click("entry-5")
                capture("apps")
                click("regex")
                ipc.key(29, True)
                ipc.key_down_up(33)  # Ctrl+F
                ipc.key(29, False)
                ipc.type_text("fail.d")
                entries(5)
                click("save-filter")
                ipc.type_text("Invoices")
                click("confirm-save")
                click("reset")
                entries(1, 3, 4, 5, 8)
                saved, = (key for key in controls(ui.client_snapshot(window)) if key.startswith("saved-"))
                click(saved)
                entries(5)
                click("export")
                click("confirm-export")
                path, = tmp.glob("RediLogs-*.txt")
                assert path.stat().st_mode & 0o777 == 0o600
                result = path.read_text()
                assert "[redacted]" in result and "private" not in result
                assert "TEST_AUTH" not in result and "TEST_COOKIE" not in result
                assert "invoice.pdf" in result and "Started" not in result
                ipc.close_window(window["id"])
                assert app.wait(timeout=8) == 0
                if accent == "#dd1644":
                    # A real session relay file and watcher, never a write to the host journal.
                    relay = tmp / "state/rediwm/session.log"
                    assert not relay.exists()
                    with (tmp / "logs.log").open("a") as output:
                        app = subprocess.Popen([ROOT / "zig-out/bin/rediwm-logs"],
                                               env=app_env, stdout=output, stderr=output)
                    window = wait_for(lambda: next((w for w in ipc.get_windows()
                                                    if w["app_id"] == "rediwm-logs"), None),
                                      "live RediLogs did not map")
                    ui.client_focus(window)
                    ipc.wait_for("window_geometry_settled", window_id=window["id"])
                    ui.client_locate(window, saved)  # Persisted across the restart.
                    click("source-rediwm")
                    click("search")
                    ipc.type_text("redilogsprobe")

                    def matches(snapshot):
                        return {key for key in controls(snapshot) if key.startswith("entry-")}

                    relay.write_text("debug: redilogsprobe first\n")
                    ui.wait_client(window, lambda snap: len(matches(snap)) == 1,
                                   what="session log created after startup")
                    relay.rename(relay.with_suffix(".old"))
                    relay.write_text("debug: redilogsprobe replacement\n")
                    ui.wait_client(window, lambda snap: len(matches(snap)) == 2,
                                   what="replacement session log")
                    with relay.open("a") as stream:
                        for i in range(45):
                            stream.write(f"info: redilogsprobe {i}\n")
                    snap = ui.wait_client(window, lambda snap: len(matches(snap)) > 5,
                                          what="live session appends")
                    matches_before = matches(snap)
                    target = max(matches_before, key=lambda key: int(key.removeprefix("entry-")))
                    ui.client_scroll(window, target, dy=60)
                    paused = matches(ui.client_snapshot(window))
                    assert target not in paused, "log table did not scroll back"
                    with relay.open("a") as stream:
                        stream.write("warning: redilogsprobe new\n")
                    ipc.wait_for_frame()
                    assert matches(ui.client_snapshot(window)) == paused
                    click("follow")
                    ui.wait_client(window, lambda snap: target in matches(snap)
                                   and bool(matches(snap) - matches_before), what="resumed stream")
                    click("boot")
                    ipc.key_press("End")
                    ipc.key_press("Return")
                    ui.wait_client(window, lambda snap: "reload" in controls(snap)
                                   and not matches(snap), what="previous boot without current session")
                    ipc.close_window(window["id"])
                    assert app.wait(timeout=8) == 0
        except Exception:
            print((tmp / "logs.log").read_text() if (tmp / "logs.log").exists() else "")
            raise
        finally:
            if app and app.poll() is None:
                stop_process(app)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run("#dd1644")
    run("#17b5bf")
    print("RediLogs passed")
