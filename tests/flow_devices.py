#!/usr/bin/env python3
"""Real audio, power, storage and Files operations with private fixtures."""
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
from contextlib import ExitStack

from hardware_keys import private_audio, wait
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from player_mpris import NAME, PATH, PLAYER, write_tone
from power_profiles import read_line, start_fake
from flow import BIN, Session, private_env
from wifi_popup import start_fake as start_network_manager

ROOT_PATH = "/org/freedesktop/UDisks2"
BLOCK = ROOT_PATH + "/block_devices/test1"
DRIVE = ROOT_PATH + "/drives/test"
UUID = "Flow-1234"


def fake_drive(root):
    from gi.repository import GLib, Gio
    # The same bus is used as a private system bus by the compositor,
    # RediFlow and Files. No kernel mount or real block device is involved.
    name = "org.freedesktop.UDisks2"
    manager = "org.freedesktop.DBus.ObjectManager"
    filesystem = name + ".Filesystem"
    xml = f"""<node>
        <interface name="{manager}">
          <method name="GetManagedObjects"><arg type="a{{oa{{sa{{sv}}}}}}" direction="out"/></method>
        </interface>
        <interface name="{filesystem}">
          <method name="Mount"><arg type="a{{sv}}" direction="in"/><arg type="s" direction="out"/></method>
        </interface>
        </node>"""
    interfaces = Gio.DBusNodeInfo.new_for_xml(xml).interfaces
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    mount = root / "External Drive"
    objects = {}
    mounts = []
    value = GLib.Variant

    def serve(conn, sender, path, interface, method, params, invocation):
        if method == "GetManagedObjects":
            invocation.return_value(value("(a{oa{sa{sv}}})", (objects,)))
            (root / "enumerated").touch()
        elif method == "Mount":
            assert path == BLOCK
            mounts.append(os.fsencode(mount) + b"\0")
            changes = {"MountPoints": value("aay", mounts)}
            objects[BLOCK][filesystem] = changes
            conn.emit_signal(None, BLOCK, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                             value("(sa{sv}as)", (filesystem, changes, [])))
            invocation.return_value(value("(s)", (str(mount),)))
            (root / "mounted").touch()

    def command(*args):
        line = sys.stdin.readline().strip()
        if not line:
            loop.quit()
            return False
        assert line == "attach"
        objects[DRIVE] = {name + ".Drive": {"ConnectionBus": value("s", "usb"),
                                            "Optical": value("b", False),
                                            "Removable": value("b", True)}}
        objects[BLOCK] = {name + ".Block": {
            "Device": value("ay", b"/dev/test1\0"),
            "Drive": value("o", DRIVE), "IdType": value("s", "ext4"), "IdUUID": value("s", UUID),
            "IdLabel": value("s", "Test volume"), "HintSystem": value("b", False),
            "HintIgnore": value("b", False)}, filesystem: {"MountPoints": value("aay", mounts)}}
        for path, data in objects.items():
            bus.emit_signal(None, ROOT_PATH, manager, "InterfacesAdded", value("(oa{sa{sv}})", (path, data)))
        bus.flush_sync()
        return True

    bus.register_object(ROOT_PATH, interfaces[0], serve, None, None)
    bus.register_object(BLOCK, interfaces[1], serve, None, None)
    GLib.io_add_watch(sys.stdin.fileno(), GLib.IO_IN, command)
    Gio.bus_own_name_on_connection(bus, name, Gio.BusNameOwnerFlags.NONE,
                                   lambda *_: (root / "udisks-ready").touch(), None)
    loop = GLib.MainLoop()
    loop.run()


def exercise(session, pactl, stack):
    root = session.root
    ipc = session.ipc
    ui = session.ui
    source = root / "Documents"
    source.mkdir(exist_ok=True)
    (source / "Project.txt").write_text("work in progress")
    drive = root / "External Drive"
    drive.mkdir()
    fake = subprocess.Popen([sys.executable, __file__, "--fake-drive", root],
                            stdin=subprocess.PIPE, env=session.env, text=True)
    stack.callback(stop_process, fake)
    wait((root / "udisks-ready").exists, "fake UDisks did not start")
    state = root / "state/rediwm/flows.json"
    state.parent.mkdir(parents=True, exist_ok=True)
    # Test the actual MPRIS player with the existing null-output fixture.
    # Only this disposable copy of RediFlow finds it as a sibling.
    fixture = ROOT / "zig-out/bin/rediwm-player-test"
    assert fixture.is_file(), "build the null player with zig build files-test-fixture"
    binaries = root / "bin"
    binaries.mkdir()
    shutil.copy(fixture, binaries / "rediwm-player")
    shutil.copy(BIN / "rediwm-flow", binaries / "rediwm-flow")
    song = root / "Example song.wav"
    write_tone(song, 20)
    network = start_network_manager()
    stack.callback(stop_process, network)
    rules = [
        dict(name="Pause at home", conditions=[dict(kind="wifi", value="REDI_Home")],
             actions=[dict(kind="music", value="Pause")]),
        dict(name="Resume", actions=[dict(kind="music", value="Play")]),
        dict(name="Headphones", enabled=True, trigger="headphones", match="flow_headphones",
             actions=[dict(kind="audio_output"), dict(kind="volume", value="35"),
                      dict(kind="music", value=str(song)), dict(kind="launch", value="rediwm-calculator")]),
        dict(name="Foreground", enabled=True, trigger="application", match="rediwm-calculator",
             actions=[dict(kind="power_profile", value="performance"), dict(kind="dnd", value="on")]),
        dict(name="Backup", enabled=True, trigger="usb", match=UUID, actions=[dict(kind="offer_backup")]),
    ]
    state.write_text(json.dumps(dict(workflows=rules)))
    ppd = start_fake()
    stack.callback(stop_process, ppd)
    wait(lambda: ipc.action("get_audio_state")["default_sink"], "compositor missing private audio")
    watch_log = stack.enter_context((root / "watch.log").open("w"))
    (root / "enumerated").unlink(missing_ok=True)
    listener = subprocess.Popen([binaries / "rediwm-flow", "--watch"], env=session.env,
                                stdout=watch_log, stderr=watch_log)
    stack.callback(stop_process, listener)
    wait((root / "enumerated").exists, "no UDisks baseline")
    wait(lambda: "RediFlow" in pactl("list", "clients"), "no audio listener")
    session.cli("flow", "--watch")  # Claims are exclusive. A second watcher must exit.
    assert listener.poll() is None
    assert not ipc.get_notifications()["dnd"]
    pactl("set-sink-volume", "osd_test", "43%")
    wait(lambda: "43%" in pactl("get-sink-volume", "osd_test"), "initial speaker volume")
    pactl("load-module", "module-null-sink", "sink_name=flow_headphones")
    ipc.wait_for("window_mapped", app_id="rediwm-calculator", timeout_ms=9000)
    assert read_line(ppd) == {"set": "performance"}
    wait(lambda: ipc.get_notifications()["dnd"], "app-open trigger missed")
    wait(lambda: "Default Sink: flow_headphones" in pactl("info"), "output did not switch")
    sinks = json.loads(pactl("--format=json", "list", "sinks"))
    for sink in sinks:
        expected = 0.35 if sink["name"] == "flow_headphones" else 0.43
        for channel in sink["volume"].values():
            assert abs(channel["value"] / 65536 - expected) < .005, sink
    def playing():
        result = subprocess.run(["busctl", "--user", "get-property", NAME, PATH, PLAYER, "Metadata"],
                                env=session.env, capture_output=True, text=True, timeout=5)
        return result.returncode == 0 and song.as_uri() in result.stdout
    wait(playing, "music action did not open the expected song on the private player")
    def playback():
        return subprocess.check_output(
            ["busctl", "--user", "get-property", NAME, PATH, PLAYER, "PlaybackStatus"],
            env=session.env, text=True, timeout=5).strip()

    session.cli("flow", "--run", "Pause at home")
    wait(lambda: playback() == 's "Paused"', "connected Wi-Fi condition did not pause playback")
    session.cli("flow", "--run", "Resume")
    wait(lambda: playback() == 's "Playing"', "Play did not resume playback")
    subprocess.run(["busctl", "--user", "call", NAME, PATH, PLAYER, "Stop"], env=session.env, check=True)
    app = ui.client_window("rediwm-calculator")
    ipc.close_window(app["id"])
    ipc.wait_for("window_closed", window_id=app["id"])
    print("Headphones switched the private sink, set 35%, started Music and Calculator, and enabled performance and DND")

    def enable(control):
        return any(item["id"] == control and item["enabled"]
                   for item in ui.client_snapshot(offer)["toolbar"])

    assert not any(w["app_id"] == "rediwm-flow" for w in ipc.get_windows())
    fake.stdin.write("attach\n")
    fake.stdin.flush()
    ipc.wait_for("window_mapped", app_id="rediwm-flow")
    offer = ui.client_window("rediwm-flow")
    ui.client_focus(offer)
    ipc.wait_for("window_geometry_settled", window_id=offer["id"])
    wait(lambda: enable("mount"), "no manual mount offer")
    assert not (root / "mounted").exists() and not list(drive.iterdir())
    ui.client_click(offer, "mount")
    wait(lambda: enable("backup"), "confirmation not offered after mounting")
    assert (root / "mounted").exists() and not list(drive.iterdir())
    ui.client_click(offer, "backup")
    target = drive / "Documents/Project.txt"
    wait(lambda: target.exists() and target.read_bytes() == (source / "Project.txt").read_bytes(),
         "Files service did not complete the requested copy", timeout=12)
    assert not enable("backup"), "one click must schedule only one copy"
    ui.client_click(offer, "cancel")
    ipc.wait_for("window_closed", window_id=offer["id"])
    assert (root / "watch.log").read_text().count("completed Backup") == 1
    print("USB discovery, manual mount, confirmation and Files backup passed")
    replacement = state.with_suffix(".new")
    replacement.write_text('{"workflows":[]}')
    replacement.replace(state)
    assert listener.wait(timeout=6) == 0


def run(root):
    with ExitStack() as stack:
        audio_env, pactl = stack.enter_context(private_audio(root))
        env = private_env(root)
        env.update({key: audio_env[key] for key in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER")})
        env["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
        # The policy-only profile publishes the current default from the
        # configured default. It has no hardware or Bluetooth monitors.
        policy_log = stack.enter_context((root / "policy.log").open("w"))
        policy = subprocess.Popen(["wireplumber", "--profile=policy"],
                                  env=dict(audio_env, DBUS_SESSION_BUS_ADDRESS=env["DBUS_SESSION_BUS_ADDRESS"]),
                                  stdout=policy_log, stderr=policy_log)
        stack.callback(stop_process, policy)
        wait(lambda: "filters" in subprocess.check_output(["pw-metadata", "-l"], env=audio_env, text=True),
             "WirePlumber policy did not start")
        pactl("set-default-sink", "osd_test")
        # The fixture points at a temporary directory. Advertise its actual
        # mount ID under a synthetic USB root in this private session only.
        table = root / "mountinfo"
        shim = root / "mount.so"
        subprocess.run(["cc", "-shared", "-fPIC", ROOT / "tests/flow_mount.c", "-o", shim], check=True)
        fd = os.open(root, os.O_DIRECTORY)
        try:
            info = Path(f"/proc/self/fdinfo/{fd}").read_text()
            mount_id = next(line.split()[1] for line in info.splitlines() if line.startswith("mnt_id:"))
        finally:
            os.close(fd)
        table.write_text(f"{mount_id} 0 8:1 / {root}/External\\040Drive rw - ext4 /dev/test1 rw\n")
        env.update(LD_PRELOAD=str(shim), FLOW_FIXTURE_MOUNTS=str(table))
        compositor, log = spawn_compositor(
            root, audio=True, env_extra=env, binary=BIN / "rediwm",
            scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
            config_content='[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                           '[animations]\nenabled = false\n')
        stack.callback(log.close)
        stack.callback(stop_process, compositor)
        ipc = stack.enter_context(IPCClient(root, timeout=15))
        try:
            exercise(Session(root, ipc, env), pactl, stack)
        except Exception:
            for path in (root / "watch.log", root / "compositor.log"):
                if path.exists():
                    print(path.read_text()[-2600:], file=sys.stderr)
            raise


if __name__ == "__main__":
    os.umask(0o077)
    if "--fake-drive" in sys.argv:
        fake_drive(Path(sys.argv[-1]))
    elif "--session" in sys.argv:
        run(Path(sys.argv[-1]))
    else:
        with tempfile.TemporaryDirectory(prefix="rediflow-") as folder:
            env = dict(os.environ, HOME=folder, XDG_RUNTIME_DIR=folder, XDG_CONFIG_HOME=folder + "/config",
                       XDG_STATE_HOME=folder + "/state", XDG_DATA_HOME=folder + "/data",
                       XDG_CACHE_HOME=folder + "/cache", DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent",
                       GIO_USE_VFS="local")
            for key in ("DISPLAY", "WAYLAND_DISPLAY", "REDIWM_SOCKET", "PIPEWIRE_REMOTE"):
                env.pop(key, None)
            subprocess.run(["dbus-run-session", "--", sys.executable, __file__, "--session", folder],
                           env=env, check=True)
