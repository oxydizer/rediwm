#!/usr/bin/env python3
"""Read changing pixels through ScreenCast and the portal's PipeWire remote.

Only start this stack in the private runtime below. All services use the
same isolated bus and WirePlumber's policy-only profile has no device monitors.
"""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

from capture import wait_for_capture_sessions
from desktop_zoom import ROOT, wait_for
from presentation_time import build_client
from vulkan_drm import read_presentation
from ipc_client import IPCClient, isolated_env, spawn_compositor, stop_process
from xwayland_support import wayland_display_name

DESKTOP = "org.freedesktop.portal.Desktop"
PATH = "/org/freedesktop/portal/desktop"
CAST = "org.freedesktop.portal.ScreenCast"
PORTAL = "xdg-desktop-portal"
BACKEND = PORTAL + "-wlr"


def executable(name):
    return shutil.which(name, path=os.pathsep.join([
        os.environ.get("PATH", ""), "/usr/lib", "/usr/libexec", "/usr/local/lib", "/usr/local/libexec",
        "/usr/lib/xdg-desktop-portal", "/usr/lib/xdg-desktop-portal-wlr"]))


def missing_dependencies(gstreamer=False):
    missing = [name for name in (PORTAL, BACKEND, "xdg-permission-store", "pipewire", "wireplumber",
                                 "pw-metadata", "dbus-daemon") if not executable(name)]
    try:
        from gi.repository import Gio
        if gstreamer:
            import gi
            gi.require_version("Gst", "1.0")
            gi.require_version("GstVideo", "1.0")
    except (ImportError, ValueError):
        missing.append("PyGObject with Gio" + (" and Gst/GstVideo" if gstreamer else ""))
    packages = ["wayland-egl", "egl", "glesv2"]
    if not gstreamer:
        packages.append("libpipewire-0.3")
    for package in packages:
        if subprocess.run(["pkg-config", "--exists", package]).returncode:
            missing.append(package)
    return missing


def request(bus, method, signature, args):
    from gi.repository import Gio, GLib
    loop = GLib.MainLoop()
    responses = {}
    args[-1]["handle_token"] = GLib.Variant("s", "request_" + uuid4().hex)

    def response(conn, sender, path, interface, signal, payload):
        responses[path] = payload.unpack()
        loop.quit()

    subscription = bus.signal_subscribe(DESKTOP, "org.freedesktop.portal.Request", "Response", None, None,
                                        Gio.DBusSignalFlags.NONE, response)
    try:
        handle, = bus.call_sync(DESKTOP, PATH, CAST, method, GLib.Variant(signature, args),
                                None, Gio.DBusCallFlags.NONE, 10000, None).unpack()
        timeout = GLib.timeout_add_seconds(15, loop.quit)
        loop.run()
        assert handle in responses, (method, handle, responses)
        GLib.source_remove(timeout)
        code, reply = responses[handle]
        assert code == 0, (method, code, reply)
        return reply
    finally:
        bus.signal_unsubscribe(subscription)


def pixels(consumer, expected=None):
    deadline = time.monotonic() + 10
    actual = None
    while (remaining := deadline - time.monotonic()) > 0:
        if not select.select([consumer.stdout], [], [], remaining)[0]:
            break
        line = consumer.stdout.readline()
        assert line, f"PipeWire consumer exited with {consumer.wait(timeout=2)}"
        actual = tuple(map(int, line.split()))
        if expected is None or actual == expected:
            return
    raise AssertionError(("unexpected portal pixels", expected, actual))


def stream(bus, node, session, ipc, source, probe, feedback, box, output, alpha, command):
    from gi.repository import Gio, GLib
    result, fds = bus.call_with_unix_fd_list_sync(DESKTOP, PATH, CAST, "OpenPipeWireRemote",
        GLib.Variant("(oa{sv})", (session, {})), None, Gio.DBusCallFlags.NONE, 10000, None, None)
    fd = fds.get(result.unpack()[0])
    if source == 1:
        width, height = output["buffer_width"], output["buffer_height"]
        x, y = box["x"], box["y"]
    else:
        width, height = box["width"], box["height"]
        x, y = 0, 0
    args = [fd, node, width, height, x + box["width"] // 4, x + 3 * box["width"] // 4, y + box["height"] // 2, int(alpha)]
    try:
        consumer = subprocess.Popen([*command, *map(str, args)], pass_fds=(fd,),
                                    stdout=subprocess.PIPE, bufsize=0)
    finally:
        os.close(fd)
    try:
        pixels(consumer)
        for left, right in ((1, 2), (4, 3), (5, 6), (2, 4)):
            read_presentation(probe, feedback, f"pattern {left} {right}")
            pixels(consumer, tuple(255 if color & bit else 0 for color in (left, right) for bit in (1, 2, 4)))
        wait_for_capture_sessions(ipc, 1, "missing live portal capture")
    finally:
        stop_process(consumer)
        consumer.stdout.close()


def exercise(bus, ipc, source, probe, feedback, box, output, command, alpha=False):
    from gi.repository import Gio, GLib
    session = request(bus, "CreateSession", "(a{sv})", ({
        "session_handle_token": GLib.Variant("s", f"rediwm_session_{source}_{int(alpha)}")},))["session_handle"]
    try:
        request(bus, "SelectSources", "(oa{sv})", (session, {
            "types": GLib.Variant("u", source), "cursor_mode": GLib.Variant("u", 1)}))
        streams = request(bus, "Start", "(osa{sv})", (session, "", {}))["streams"]
        (node, properties), = streams
        label = "monitor" if source == 1 else "window with alpha" if alpha else "opaque window"
        print("Portal stream", label, node, properties, flush=True)
        assert properties["source_type"] == source, properties
        stream(bus, node, session, ipc, source, probe, feedback, box, output, alpha, command)
    finally:
        failed = sys.exc_info()[0] is not None
        try:
            bus.call_sync(DESKTOP, session, "org.freedesktop.portal.Session", "Close", None, None,
                          Gio.DBusCallFlags.NONE, 5000, None)
        except GLib.Error:
            if not failed:
                raise
    wait_for_capture_sessions(ipc, 0, "portal session did not release the source")


def run(tmp, stack, renderer, gstreamer):
    env = dict(isolated_env(tmp), XDG_RUNTIME_DIR=str(tmp), XDG_CURRENT_DESKTOP="rediwm",
               XDG_SESSION_TYPE="wayland", REDIWM_APP_SCOPES="0", PIPEWIRE_RUNTIME_DIR=str(tmp),
               GIO_USE_VFS="local", GSETTINGS_BACKEND="memory", XDG_CONFIG_DIRS=str(tmp / "config"))
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "REDIWM_SOCKET", "PIPEWIRE_REMOTE",
                "DBUS_STARTER_ADDRESS", "PIPEWIRE_CORE", "DBUS_STARTER_BUS_TYPE"):
        os.environ.pop(key, None)
    os.environ.update(env)
    build_client(tmp, scanout=True)
    if gstreamer:
        command = [sys.executable, Path(__file__).with_name("portal_gstreamer.py")]
    else:
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libpipewire-0.3"], text=True)
        subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", ROOT / "tests/portal_consumer.c",
                        "-o", tmp / "consumer", *shlex.split(flags)], check=True)
        command = [tmp / "consumer"]
    proc, log = spawn_compositor(tmp, renderer=renderer, env_extra=env,
        config_content="[compositor]\nxwayland = false\ninactive_dim = false\n[animations]\nenabled = false\n")
    stack.callback(log.close)
    stack.callback(stop_process, proc)
    ipc = stack.enter_context(IPCClient(tmp))
    ipc.require_renderer(renderer)
    ipc.wait_for("wallpaper_presented")
    output, = ipc.get_outputs()
    os.environ["WAYLAND_DISPLAY"] = wayland_display_name(tmp)
    log = stack.enter_context((tmp / "services.log").open("w"))

    def launch(*args, stdout=None, stdin=None):
        process = subprocess.Popen(args, stdout=stdout or log, stdin=stdin, stderr=log, text=True)
        if process.stdout:
            stack.callback(process.stdout.close)
        if process.stdin:
            stack.callback(process.stdin.close)
        stack.callback(stop_process, process)
        return process

    feedback = tmp / "feedback"
    probe = launch(tmp / "client", "2", stdin=subprocess.PIPE, stdout=stack.enter_context(feedback.open("w")))
    wait_for(lambda: "ready" in feedback.read_text(), "EGL client did not present")
    window = wait_for(lambda: next((w for w in ipc.get_windows()
                                    if w["app_id"] == "rediwm.presentation-fixture"), None),
                      "private pixel client did not map")
    ipc.action("move_window_to", {"id": window["id"], "x": 100, "y": 80})
    ipc.wait_for("window_geometry_settled", window_id=window["id"])
    box = ipc.get_window_debug(window["id"])["client_box"]
    # A bus with no activation directories cannot start unrelated session services.
    config = tmp / "bus.conf"
    config.write_text(f"""<busconfig><type>session</type><listen>unix:path={tmp}/bus</listen>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>
<allow send_requested_reply="true"/><allow receive_requested_reply="true"/><allow own="*"/></policy></busconfig>""")
    daemon = launch("dbus-daemon", "--nofork", "--config-file=" + str(config), "--print-address=1", stdout=subprocess.PIPE)
    address = daemon.stdout.readline().strip()
    assert address.startswith("unix:path=" + str(tmp))
    os.environ["DBUS_SESSION_BUS_ADDRESS"] = address
    from gi.repository import GLib, Gio
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)

    def service(name, *args):
        process = launch(*args)
        def ready():
            assert process.poll() is None, f"{args[0]} exited"
            return bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                 "NameHasOwner", GLib.Variant("(s)", (name,)), None,
                                 Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
        wait_for(ready, name)

    conf = tmp / "config/xdg-desktop-portal"
    conf.mkdir(parents=True, exist_ok=True)
    shutil.copy(ROOT / "zig-out/share/xdg-desktop-portal/rediwm-portals.conf", conf)
    picker = shlex.quote(str(ROOT / "zig-out/bin/rediwm-share-picker"))
    xdpw = tmp / "wlr.conf"
    xdpw.write_text(f"[screencast]\nmax_fps=30\nchooser_type=dmenu\nchooser_cmd={picker} --xdpw-dmenu --select-index 0\n")
    service("org.freedesktop.impl.portal.PermissionStore", executable("xdg-permission-store"))
    launch("pipewire")
    wait_for(lambda: (tmp / "pipewire-0").is_socket(), "private PipeWire did not start")
    launch("wireplumber", "--profile=policy")
    wait_for(lambda: "filters" in subprocess.check_output(["pw-metadata", "-l"], text=True, timeout=3),
             "WirePlumber policy metadata")
    print("Portal backend", executable(BACKEND), flush=True)
    service("org.freedesktop.impl.portal.desktop.wlr", executable(BACKEND), "-l", "DEBUG", "-c", xdpw)
    service(DESKTOP, executable(PORTAL), "--verbose")
    exercise(bus, ipc, 1, probe, feedback, box, output, command)
    exercise(bus, ipc, 2, probe, feedback, box, output, command, alpha=True)
    exercise(bus, ipc, 2, probe, feedback, box, output, command)
    print(f"PASS: {renderer} live ScreenCast, PipeWire pixels and session release")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--renderer", default=os.environ.get("REDIWM_TEST_RENDERER", "gles2"))
    parser.add_argument("--gstreamer", action="store_true", help="test pipewiresrc stream renegotiation")
    args = parser.parse_args()
    if missing := missing_dependencies(args.gstreamer):
        parser.error("missing " + ", ".join(missing))
    with tempfile.TemporaryDirectory(prefix="rediwm-portal-") as directory:
        tmp = Path(directory)
        try:
            with ExitStack() as stack:
                run(tmp, stack, args.renderer, args.gstreamer)
        except Exception:
            for path in tmp.glob("*.log"):
                print(path.read_text(errors="replace")[-4000:])
            raise


if __name__ == "__main__":
    main()
