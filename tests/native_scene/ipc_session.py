"""Clint session policy, package installation and clocks on a simulated seat."""
import json
from pathlib import Path
import tempfile
import tomllib
import threading

from gi.repository import Gio, GLib
from native_scene.fake_systemd import Bus

from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


def storage_success():
    # Own a fake UDisks service on a disposable bus. The path is a reply
    # string only. No real filesystem or block device is used.
    with tempfile.TemporaryDirectory(prefix="clint-disks-") as tmp:
        root = Path(tmp)
        bus = Bus(root)
        bus.start()
        address = bus.address
        name = "org.freedesktop.UDisks2"
        path = "/org/freedesktop/UDisks2"
        device = path + "/block_devices/fixture"
        interface = name + ".Filesystem"
        xml = """<node><interface name="org.freedesktop.DBus.ObjectManager">
          <method name="GetManagedObjects"><arg type="a{oa{sa{sv}}}" direction="out"/></method>
          </interface><interface name="org.freedesktop.UDisks2.Filesystem">
          <method name="Mount"><arg type="a{sv}" direction="in"/><arg type="s" direction="out"/></method>
          <method name="Unmount"><arg type="a{sv}" direction="in"/></method></interface></node>"""
        calls = []

        def respond(conn, sender, obj, iface, method, args, reply):
            if method == "GetManagedObjects":
                reply.return_value(GLib.Variant("(a{oa{sa{sv}}})", ({device: {interface: {}}},)))
                return
            calls.append((obj, method, args.unpack()))
            result = GLib.Variant("(s)", ("/media/fixture",)) if method == "Mount" else None
            reply.return_value(result)

        connection = Gio.DBusConnection.new_for_address_sync(address,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None)
        node = Gio.DBusNodeInfo.new_for_xml(xml)
        for obj, description in zip((path, device), node.interfaces):
            connection.register_object(obj, description, respond, None, None)
        response = connection.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
            "org.freedesktop.DBus", "RequestName", GLib.Variant("(su)", (name, 0)), None,
            Gio.DBusCallFlags.NONE, 3000, None)
        assert response.unpack() == (1,)
        loop = GLib.MainLoop()
        thread = threading.Thread(target=loop.run, daemon=True)
        thread.start()
        try:
            proc, log = spawn_compositor(root, renderer="pixman",
                env_extra={"REDIWM_FILES_DEVICES": "1", "DBUS_SYSTEM_BUS_ADDRESS": address,
                           "REDIWM_IPC_AUTOMATION": "0"})
            try:
                with IPCClient(root) as ipc:
                    for action in ("mount", "unmount"):
                        result = ipc.action("storage." + action, {"object": device})
                        assert result["ok"] and result["object"] == device, result
                        assert result["unmount"] == (action == "unmount")
                        if action == "mount":
                            assert result["path"] == "/media/fixture", result
                assert calls == [(device, "Mount", ({},)), (device, "Unmount", ({},))], calls
            finally:
                stop_process(proc)
                log.close()
        finally:
            loop.quit()
            thread.join(5)
            connection.close_sync(None)
            bus.stop()


def check(ipc, proc, root, automation):
    controls = {"get_animations", "get_idle_state", "set_idle_config",
                "get_night_light", "set_night_light", "get_services", "set_service_mode",
                "theme.install", "storage.mount", "storage.unmount"}
    clocks = {"set_anim_time", "advance_idle_time", "set_night_light_clock"}
    caps = set(ipc.get_capabilities())
    assert controls <= caps, controls - caps
    assert clocks & caps == (clocks if automation else set()), caps
    assert isinstance(ipc.query("get_animations"), list)
    if not automation:
        for name, params in (("set_anim_time", {"ms": 100}), ("advance_idle_time", {"seconds": 5}),
                             ("set_night_light_clock", {"unix_seconds": 1000})):
            try:
                ipc.action(name, params)
            except IPCError as error:
                assert str(error) == "Unsupported", error
            else:
                raise AssertionError(name)
        return

    config = Path(ipc.query("get_config_status")["config_path"])
    saved = config.read_bytes()
    ipc.action("set_night_light_clock", {"unix_seconds": 1735650000})
    ipc.action("set_night_light", {"enabled": True, "temperature": 3200, "persist": False})
    night = ipc.query("get_night_light")
    assert night["clock_overridden"] and night["temperature"] == 3200, night
    assert saved == config.read_bytes()
    ipc.action("set_night_light", {"enabled": True, "temperature": 3900})
    assert tomllib.loads(config.read_text())["night_light"]["temperature"] == 3900
    assert ipc.query("get_night_light")["temperature"] == 3900
    ipc.action("set_night_light_clock", {"unix_seconds": None})
    assert not ipc.query("get_night_light")["clock_overridden"]

    fixture = Path(__file__).resolve().parents[1] / "fixtures/theme-pack"
    installed = ipc.action("theme.install", {"path": str(fixture)})
    assert installed["id"] == "test-pack", installed
    assert (root / "data/rediwm/themes/test-pack/theme.toml").exists()
    assert ipc.action("theme.install", {"path": str(fixture), "replace": True})["id"] == "test-pack"

    # No real system bus or block device is present. A failed operation must
    # still complete asynchronously with the original string ID and object.
    device = "/org/freedesktop/UDisks2/block_devices/clintFixture"
    for name in ("storage.mount", "storage.unmount"):
        response = ipc.send_raw(json.dumps({"version": 1, "id": name, "command": name,
                                            "params": {"object": device}}))
        assert response["id"] == name, response
        result = response["Ok"]["StorageResult"]
        assert not result["ok"] and result["object"] == device and result["code"], result
        assert result["unmount"] == (name == "storage.unmount"), result

    ipc.action("set_anim_time", {"ms": 5000})
    ipc.open_start_menu()
    def slide():
        return next((row for row in ipc.query("get_animations") if row["site"] == "start_menu.slide"), None)
    opening = wait_for(slide, "no live Start slide")
    assert opening["target"] == 1 and not opening["settled"], opening
    ipc.action("set_anim_time", {"ms": 9000})
    assert slide()["settled"]
    ipc.action("set_anim_time", {"ms": None})
    ipc.close_panel("start_menu")
    ipc.wait_for("menu_closed")

    def idle():
        return ipc.query("get_idle_state")
    ipc.action("set_idle_config", {"enabled": True, "blank_after_seconds": 60, "suspend_after_seconds": 120})
    assert idle()["blank_after_seconds"] == 60
    ipc.action("advance_idle_time", {"seconds": 65})
    wait_for(lambda: idle()["state"] == "blanked", "simulated idle blank")
    wait_for(lambda: all(not out["enabled"] for out in ipc.get_outputs()), "outputs remained lit")
    ipc.action("advance_idle_time", {"seconds": 60})
    assert idle()["suspend_request_count"] == 1, idle()
    ipc.action("advance_idle_time", {"seconds": 5})
    assert idle()["suspend_request_count"] == 1
    proc.inject_input("k", 42, 1)
    proc.inject_input("k", 42, 0)
    wait_for(lambda: idle()["state"] == "active" and idle()["idle_ms"] < 10000, "input did not reset idle")
    ipc.action("set_idle_config", {"enabled": False})
    assert not idle()["enabled"]


def run(automation):
    with tempfile.TemporaryDirectory(prefix="clint-session-") as tmp:
        root = Path(tmp)
        proc, log = spawn_compositor(root, renderer="pixman",
            config_content='[compositor]\nxwayland = false\n[night_light]\nenabled = false\nschedule = "always"\n',
            env_extra={"REDIWM_IPC_AUTOMATION": str(int(automation)), "REDIWM_FILES_DEVICES": "1",
                       "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={root}/absent"})
        try:
            with IPCClient(root, timeout=12) as ipc:
                check(ipc, proc, root, automation)
        except BaseException:
            print((root / "compositor.log").read_text()[-2000:])
            raise
        finally:
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    storage_success()
    run(False)
    run(True)
    print("PASS: native session actions and private clock policy")
