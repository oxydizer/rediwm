#!/usr/bin/env python3
"""Drive the installed read-only app against a private UDisks2 object manager."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from gi.repository import Gio, GLib, GLibUnix
from PIL import Image, ImageChops
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from xwayland_support import wait_for

SERVICE = "org.freedesktop.UDisks2"
MANAGER = "org.freedesktop.DBus.ObjectManager"
BASE = "/org/freedesktop/UDisks2"
GIB = 1 << 30


def serve():
    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM)
    objects = {}
    variant = GLib.Variant

    def drive(device, model, size, partitions, temp=None):
        drive_path = f"{BASE}/drives/{device}"
        block = f"{BASE}/block_devices/{device}"
        interfaces = {SERVICE + ".Drive": {"Model": variant("s", model),
                                            "ConnectionBus": variant("s", "nvme" if device.startswith("nvme") else "sata")}}
        if temp:
            interfaces[SERVICE + ".Drive.Ata"] = {
                "SmartUpdated": variant("t", 100), "SmartEnabled": variant("b", True),
                "SmartFailing": variant("b", False), "SmartTemperature": variant("d", temp + 273.15)}
        objects[drive_path] = interfaces

        def props(name, length):
            return {"Device": variant("ay", f"/dev/{name}\0".encode()),
                    "Size": variant("t", length), "Drive": variant("o", drive_path)}

        objects[block] = {SERVICE + ".Block": props(device, size * GIB),
                          SERVICE + ".PartitionTable": {"Type": variant("s", "gpt")}}
        offset = 1 << 20
        for number, (label, filesystem, length, mount) in enumerate(partitions, 1):
            name = device + ("p" if device[-1].isdigit() else "") + str(number)
            block_props = props(name, length)
            block_props.update(IdLabel=variant("s", label), IdType=variant("s", filesystem),
                               HintSystem=variant("b", True), HintIgnore=variant("b", label == "EFI"))
            objects[f"{BASE}/block_devices/{name}"] = {
                SERVICE + ".Block": block_props,
                SERVICE + ".Partition": {"Offset": variant("t", offset), "Size": variant("t", length),
                                          "Table": variant("o", block)},
                SERVICE + ".Filesystem": {"MountPoints": variant("aay", [(mount + "\0").encode()] if mount else [])}}
            offset += length

    drive("nvme0n1", "Samsung 980 PRO", 1024,
          [("EFI", "vfat", GIB // 2, ""), ("System", "ext4", 128 * GIB, ""),
           ("Home", "btrfs", 880 * GIB, "/media/fixture-home")], 42)
    drive("sda", "Crucial MX500", 500, [("Projects", "ext4", 498 * GIB, "/media/fixture-data")], 31)
    drive("sdb", "Seagate BarraCuda", 2048, [("Media", "ext4", 1536 * GIB, ""), ("Backup", "ext4", 510 * GIB, "")])
    xml = f"""<node><interface name="{MANAGER}">
      <method name="GetManagedObjects"><arg type="a{{oa{{sa{{sv}}}}}}" direction="out"/></method>
      </interface></node>"""
    info = Gio.DBusNodeInfo.new_for_xml(xml)
    def method(conn, sender, path, iface, name, args, invocation):
        invocation.return_value(variant("(a{oa{sa{sv}}})", (objects,)))

    bus.register_object(BASE, info.interfaces[0], method, None, None)
    bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                  variant("(su)", (SERVICE, 0)), None, Gio.DBusCallFlags.NONE, 1000, None)

    def remove_partition():
        path = BASE + "/block_devices/nvme0n1p3"
        removed = objects.pop(path)
        bus.emit_signal(None, BASE, MANAGER, "InterfacesRemoved", variant("(oas)", (path, list(removed))))
        return False

    GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, remove_partition)
    print("ready", flush=True)
    GLib.MainLoop().run()


def run():
    scale = os.environ.get("REDIWM_TEST_SCALE", "1")
    with tempfile.TemporaryDirectory(prefix="rediwm-disks-") as directory:
        tmp = Path(directory)
        bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                               stdout=subprocess.PIPE, text=True)
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(tmp / "data"),
                   XDG_STATE_HOME=str(tmp / "state"), XDG_CACHE_HOME=str(tmp / "cache"),
                   DBUS_SYSTEM_BUS_ADDRESS=bus.stdout.readline().strip(), DBUS_SESSION_BUS_ADDRESS="",
                   LANG="C", LC_ALL="C", WLR_RENDERER_ALLOW_SOFTWARE="1")
        children = [bus]
        try:
            compositor, log = spawn_compositor(tmp, scale=scale, env_extra=env,
                config_content='[compositor]\nxwayland = false\nfocus_zoom = "keep"\n[animations]\nenabled = false\n')
            children.append(compositor)
            with log, IPCClient(tmp, timeout=20) as ipc:
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                app_env = dict(os.environ, **env, WAYLAND_DISPLAY=display, XDG_RUNTIME_DIR=directory,
                               REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
                app_env.pop("REDIWM_THEME", None)
                binary = os.environ.get("REDIWM_TEST_DISK_MANAGER", ROOT / "zig-out/bin/rediwm-disk-manager")
                app = subprocess.Popen([binary], env=app_env)
                children.append(app)
                ipc.wait_for("window_mapped", app_id="rediwm-disk-manager")
                win = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-disk-manager")
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                bounds = ipc.get_window_debug(win["id"])["client_box"]
                width = bounds["width"]
                x = 182 if width >= 800 else 74
                def frame(region=None):
                    ipc.wait_for_frame()
                    dest = tmp / "frame.png"
                    dest.unlink(missing_ok=True)
                    ipc.screenshot(path=str(dest))
                    with Image.open(dest) as image:
                        factor = image.width / ipc.get_outputs()[0]["logical_width"]
                        left, top, right, bottom = region or (0, 0, width, bounds["height"])
                        return image.convert("RGB").crop(tuple(round(coord * factor) for coord in
                            (bounds["x"] + left, bounds["y"] + top, bounds["x"] + right, bounds["y"] + bottom)))

                def click(cx, cy):
                    ipc.click_at(round(bounds["x"] + cx), round(bounds["y"] + cy))
                    ipc.move_cursor(0, 0)

                def equal(left, right):
                    return ImageChops.difference(left, right).getbbox() is None

                # Appearing service must populate an already open window.
                summary = (x, 70, width - 16, 134)
                initial = frame(summary)
                fixture = subprocess.Popen([sys.executable, __file__, "--serve"], env=app_env,
                                           stdout=subprocess.PIPE, text=True)
                children.append(fixture)
                assert fixture.stdout.readline().strip() == "ready"
                wait_for(lambda: not equal(frame(summary), initial), "inventory never appeared")
                overview = frame(summary)
                destination = os.environ.get("REDIWM_TEST_CAPTURE")
                if destination:
                    frame().save(destination)
                # The last (large) partition opens details. Back restores the overview.
                click(x + (width - 16 - x) * 0.76, 222 if width - 16 - x >= 680 else 246)
                wait_for(lambda: not equal(frame(summary), overview), "partition map did not open details")
                details = frame((x, 112, width - 16, 369))
                ipc.key_down_up(1)
                wait_for(lambda: equal(frame(summary), overview), "Escape did not restore overview")
                # The EFI partition is subpixel on the map. The disk's full
                # partition list keeps it reachable even with HintIgnore set.
                click(30, 81)
                wait_for(lambda: not equal(frame(summary), overview), "disk list never opened")
                click(width - 46, 106)
                disk_details = frame((x, 112, width - 16, 369))
                click(width - 78, 84)
                wait_for(lambda: not equal(frame((x, 112, width - 16, 369)), disk_details),
                         "disk's partition list never opened")
                click(width - 46, 106)
                efi_details = frame((x, 112, width - 16, 369))
                assert not equal(efi_details, details), "EFI opened the wrong partition"
                click(30, 34)
                wait_for(lambda: equal(frame(summary), overview), "Overview navigation did not respond")
                click(x + (width - 16 - x) * 0.76, 222 if width - 16 - x >= 680 else 246)
                wait_for(lambda: equal(frame((x, 112, width - 16, 369)), details), "selection did not reopen")
                fixture.send_signal(signal.SIGUSR1)
                wait_for(lambda: not equal(frame((x, 112, width - 16, 369)), details),
                         "selected partition survived removal")
                after_remove = frame(summary)
                assert not equal(after_remove, overview), "partition count did not change"
                click(width - 65, 32)
                wait_for(lambda: equal(frame(summary), after_remove), "refresh lost the inventory")
                click(30, 126)
                wait_for(lambda: not equal(frame(summary), after_remove), "Partitions navigation did not respond")
                ipc.close_window(win["id"])
                assert app.wait(timeout=5) == 0
                print(f"Disk Manager passed at scale {scale}")
        finally:
            for child in reversed(children):
                if child.poll() is None:
                    stop_process(child)


if __name__ == "__main__":
    os.umask(0o077)
    serve() if "--serve" in sys.argv else run()
