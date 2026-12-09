#!/usr/bin/env python3
"""Activate the real wlr ScreenCast backend on a private bus and PipeWire."""
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import subprocess
import sys
import tempfile

from capture_socket import LEFT, displays
from desktop_zoom import ROOT, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from virtual_monitors import SPLIT

BUS = "org.freedesktop.impl.portal.desktop.wlr"
DESKTOP = "/org/freedesktop/portal/desktop"
INTERFACE = "org.freedesktop.impl.portal.ScreenCast"


def find_backend():
    for path in ("/usr/lib", "/usr/libexec", "/usr/local/libexec", "/usr/local/lib", "/usr/bin", "/usr/local/bin"):
        executable = Path(path) / "xdg-desktop-portal-wlr"
        if os.access(executable, os.X_OK):
            return executable
    return None


def prepare_chooser(tmp, config):
    request = tmp / "choice"
    result = tmp / "choices.json"
    chooser = tmp / "chooser.py"
    chooser.write_text("""
import json, os, sys
from pathlib import Path
request = Path(sys.argv[1]).read_text()
labels = sys.stdin.read().splitlines()
Path(sys.argv[2]).write_text(json.dumps({
    "capture": os.environ.get("WAYLAND_DISPLAY"),
    "picker": os.environ.get("REDIWM_PICKER_DISPLAY"),
    "labels": labels,
}))
chosen = next((label for label in labels if request in label), None)
if chosen is not None:
    print(chosen)
""")
    target = config / "xdg-desktop-portal-wlr" / "rediwm"
    target.parent.mkdir(parents=True)
    command = shlex.join((sys.executable, str(chooser), str(request), str(result)))
    target.write_text(f"[screencast]\nchooser_type=dmenu\nchooser_cmd={command}\n")
    return request, result


def check_screencast(conn, Gio, GLib, choose, result, main_display, capture_display):
    def call(bus, path, interface, method, signature, args):
        return conn.call_sync(bus, path, interface, method, GLib.Variant(signature, args),
                              None, Gio.DBusCallFlags.NONE, 12000, None).unpack()

    call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReloadConfig", "()", ())
    for index, (title, size) in enumerate((("Whole display", (1280, 720)), (LEFT, (640, 720)))):
        choose.write_text(title)
        session = f"{DESKTOP}/session/fixture/s{index}"
        app = "org.rediwm.CaptureFixture"
        for step, method, signature, args in (
                (0, "CreateSession", "(oosa{sv})", (session, app, {})),
                (1, "SelectSources", "(oosa{sv})", (session, app, {
                    "types": GLib.Variant("u", 1), "cursor_mode": GLib.Variant("u", 2),
                })),
                (2, "Start", "(oossa{sv})", (session, app, "", {}))):
            request = f"{DESKTOP}/request/fixture/r{index}{step}"
            code, values = call(BUS, DESKTOP, INTERFACE, method, signature, (request, *args))
            assert code == 0, (method, code, values)
        streams = values["streams"]
        assert len(streams) == 1 and streams[0][0] > 0, streams
        assert tuple(streams[0][1]["size"]) == size, streams
        offered = json.loads(result.read_text())
        assert (offered["capture"], offered["picker"]) == (capture_display, main_display), offered
        assert sum("Whole display" in line for line in offered["labels"]) == 1, offered
        assert all(any(name in line for line in offered["labels"]) for name in (LEFT, "HEADLESS-1.2")), offered
        call(BUS, session, "org.freedesktop.impl.portal.Session", "Close", "()", ())


def run(bin_dir=ROOT / "zig-out/bin"):
    backend = find_backend()
    if not (backend and shutil.which("pipewire") and shutil.which("dbus-daemon")):
        print("SKIP: the portal test needs xdg-desktop-portal-wlr, PipeWire and dbus-daemon")
        return
    try:
        from gi.repository import Gio, GLib
    except ImportError:
        print("SKIP: the portal test needs PyGObject")
        return

    with tempfile.TemporaryDirectory(prefix="redi-panel-portal-") as directory:
        tmp = Path(directory)
        chooser, choices = prepare_chooser(tmp, tmp / "config")
        comp, compositor_log = spawn_compositor(tmp, config_content=SPLIT, binary=bin_dir / "rediwm")
        pipewire = bus = conn = None
        try:
            with IPCClient(tmp) as ipc:
                main, capture = displays(tmp, ipc)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), PIPEWIRE_RUNTIME_DIR=str(tmp),
                           PIPEWIRE_REMOTE="pipewire-0", WAYLAND_DISPLAY=main, REDIWM_CAPTURE_DISPLAY=capture,
                           XDG_CURRENT_DESKTOP="rediwm", XDG_CONFIG_HOME=str(tmp / "config"),
                           DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus")
                env.pop("WAYLAND_SOCKET", None)
                env.pop("DBUS_SESSION_BUS_ADDRESS", None)
                with (tmp / "bus.log").open("w") as log:
                    bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                                           env=env, stdout=subprocess.PIPE, stderr=log, text=True)
                assert select.select([bus.stdout], [], [], 10)[0], "private session bus did not start"
                env["DBUS_SESSION_BUS_ADDRESS"] = bus.stdout.readline().strip()
                assert env["DBUS_SESSION_BUS_ADDRESS"].startswith("unix:"), env["DBUS_SESSION_BUS_ADDRESS"]
                service = tmp / "dbus-1" / "services" / (BUS + ".service")
                service.parent.mkdir(parents=True, exist_ok=True)
                picker = bin_dir / "rediwm-share-picker"
                service.write_text(f'[D-BUS Service]\nName={BUS}\nExec="{picker}" --portal-backend "{backend}" -l DEBUG\n')
                with (tmp / "pipewire.log").open("w") as log:
                    pipewire = subprocess.Popen(["pipewire"], env=env, stdout=log, stderr=log)
                wait_for(lambda: (tmp / "pipewire-0").is_socket(), "private PipeWire socket")
                flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION
                conn = Gio.DBusConnection.new_for_address_sync(env["DBUS_SESSION_BUS_ADDRESS"], flags, None, None)
                check_screencast(conn, Gio, GLib, chooser, choices, main, capture)
                print("PASS: the actual wlr portal offers the whole panel and streams both a panel and a virtual monitor")
        except Exception:
            for name in ("bus.log", "pipewire.log", "compositor.log"):
                path = tmp / name
                if path.exists():
                    print(f"{name}\n{path.read_text(errors='replace')[-5500:]}")
            raise
        finally:
            if conn is not None:
                conn.close_sync(None)
            for child in (bus, pipewire, comp):
                if child is not None and child.poll() is None:
                    stop_process(child)
            compositor_log.close()


if __name__ == "__main__":
    run()
