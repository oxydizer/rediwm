#!/usr/bin/env python3
"""Drive the installed app against a private UDisks2 object manager."""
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
FILESYSTEM = SERVICE + ".Filesystem"
HOME_VOLUME = BASE + "/block_devices/nvme0n1p3"
DRIVE = SERVICE + ".Drive"
USB_DRIVE = BASE + "/drives/sda"
USB_VOLUMES = [BASE + "/block_devices/sda1", BASE + "/block_devices/sda2"]
OPTICAL_DRIVE = BASE + "/drives/sr0"
HOME_FOLDER = "Fixture Home"


def serve():
    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM)
    objects = {}
    variant = GLib.Variant
    home_mount = str(Path(os.environ["XDG_RUNTIME_DIR"]) / HOME_FOLDER)

    def drive(device, model, size, partitions, temp=None, *, usb=False, optical=False):
        drive_path = f"{BASE}/drives/{device}"
        block = f"{BASE}/block_devices/{device}"
        bus_name = "usb" if usb else "nvme" if device.startswith("nvme") else "sata"
        interfaces = {DRIVE: {"Model": variant("s", model), "ConnectionBus": variant("s", bus_name),
                              "CanPowerOff": variant("b", usb), "Ejectable": variant("b", usb or optical),
                              "MediaAvailable": variant("b", True), "Optical": variant("b", optical)}}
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
                FILESYSTEM: {"MountPoints": variant("aay", [(mount + "\0").encode()] if mount else [])}}
            offset += length

    drive("nvme0n1", "Samsung 980 PRO", 1024,
          [("EFI", "vfat", GIB // 2, ""), ("System", "ext4", 128 * GIB, ""),
           ("Home", "btrfs", 880 * GIB, home_mount)], 42)
    drive("sda", "Crucial MX500", 500,
          [("Projects", "ext4", 200 * GIB, "/media/fixture-data"),
           ("Archive", "exfat", 200 * GIB, "/media/fixture-archive"),
           ("Spare", "ext4", 98 * GIB, "")], 31, usb=True)
    drive("sr0", "DVD drive", 4, [], optical=True)
    drive("sdb", "Seagate BarraCuda", 2048, [("Media", "ext4", 1536 * GIB, ""), ("Backup", "ext4", 510 * GIB, "")])
    xml = f"""<node><interface name="{MANAGER}">
      <method name="GetManagedObjects"><arg type="a{{oa{{sa{{sv}}}}}}" direction="out"/></method>
      </interface></node>"""
    info = Gio.DBusNodeInfo.new_for_xml(xml)
    def method(conn, sender, path, iface, name, args, invocation):
        invocation.return_value(variant("(a{oa{sa{sv}}})", (objects,)))

    bus.register_object(BASE, info.interfaces[0], method, None, None)
    fs_info = Gio.DBusNodeInfo.new_for_xml(f"""<node><interface name="{FILESYSTEM}">
      <method name="Mount"><arg type="a{{sv}}" direction="in"/><arg type="s" direction="out"/></method>
      <method name="Unmount"><arg type="a{{sv}}" direction="in"/></method>
      </interface></node>""")
    request_log = Path(os.environ["XDG_RUNTIME_DIR"]) / "disk-requests"
    pending = None
    publish_mount = False
    busy_volumes = {HOME_VOLUME, *USB_VOLUMES}

    def record_request(path, name, args, invocation):
        with request_log.open("a") as log:
            print(f"{name} {path}", file=log)
        if args.unpack() != ({},):
            invocation.return_dbus_error(SERVICE + ".Error.Failed", "Unexpected options")
            return False
        if not invocation.get_message().get_flags() & Gio.DBusMessageFlags.ALLOW_INTERACTIVE_AUTHORIZATION:
            invocation.return_dbus_error(SERVICE + ".Error.Failed", "Interactive authorization was not allowed")
            return False
        return True

    def change_mount(conn, sender, path, iface, name, args, invocation):
        nonlocal pending, publish_mount
        if not record_request(path, name, args, invocation):
            return
        if path != HOME_VOLUME and (path not in USB_VOLUMES or name != "Unmount"):
            invocation.return_dbus_error(SERVICE + ".Error.Failed", "Unexpected volume")
            return
        if name == "Unmount" and path in busy_volumes:
            busy_volumes.difference_update(USB_VOLUMES if path in USB_VOLUMES else [path])
            pending = invocation
            return
        if name == "Mount":
            invocation.return_value(variant("(s)", (home_mount,)))
            publish_mount = True
        else:
            update_mount_points(path, False)
            invocation.return_value(None)

    def update_mount_points(path, mounted):
        points = variant("aay", [(home_mount + "\0").encode()] if mounted else [])
        objects[path][FILESYSTEM]["MountPoints"] = points
        bus.emit_signal(None, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                        variant("(sa{sv}as)", (FILESYSTEM, {"MountPoints": points}, [])))

    def finish_change():
        nonlocal pending, publish_mount
        if pending is not None:
            pending.return_dbus_error(SERVICE + ".Error.DeviceBusy", "Fixture filesystem is busy")
            pending = None
        elif publish_mount:
            update_mount_points(HOME_VOLUME, True)
            publish_mount = False
        return True

    for path, interfaces in objects.items():
        if FILESYSTEM in interfaces:
            bus.register_object(path, fs_info.interfaces[0], change_mount, None, None)
    drive_info = Gio.DBusNodeInfo.new_for_xml(f"""<node><interface name="{DRIVE}">
      <method name="PowerOff"><arg type="a{{sv}}" direction="in"/></method>
      <method name="Eject"><arg type="a{{sv}}" direction="in"/></method>
      </interface></node>""")

    def remove_object(path):
        removed = objects.pop(path)
        bus.emit_signal(None, BASE, MANAGER, "InterfacesRemoved", variant("(oas)", (path, list(removed))))

    def remove_drive(conn, sender, path, iface, name, args, invocation):
        if not record_request(path, name, args, invocation):
            return
        if (name, path) == ("Eject", OPTICAL_DRIVE):
            media = variant("b", False)
            objects[path][DRIVE]["MediaAvailable"] = media
            bus.emit_signal(None, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                            variant("(sa{sv}as)", (DRIVE, {"MediaAvailable": media}, [])))
        elif (name, path) == ("PowerOff", USB_DRIVE):
            if any(objects[volume][FILESYSTEM]["MountPoints"].n_children() for volume in USB_VOLUMES):
                invocation.return_dbus_error(SERVICE + ".Error.DeviceBusy", "USB filesystems still mounted")
                return
            for node in [*USB_VOLUMES, *(f"{BASE}/block_devices/sda{suffix}" for suffix in ("", "3")), path]:
                remove_object(node)
        else:
            invocation.return_dbus_error(SERVICE + ".Error.Failed", "Unexpected drive action")
            return
        invocation.return_value(None)

    for path in (USB_DRIVE, OPTICAL_DRIVE):
        bus.register_object(path, drive_info.interfaces[0], remove_drive, None, None)
    GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR2, finish_change)
    bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                  variant("(su)", (SERVICE, 0)), None, Gio.DBusCallFlags.NONE, 1000, None)

    def remove_partition():
        remove_object(HOME_VOLUME)
        return False

    GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, remove_partition)
    print("ready", flush=True)
    GLib.MainLoop().run()


def run():
    scale = os.environ.get("REDIWM_TEST_SCALE", "1")
    with tempfile.TemporaryDirectory(prefix="rediwm-disks-") as directory:
        tmp = Path(directory)
        (tmp / HOME_FOLDER).mkdir()
        bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address=1"],
                               stdout=subprocess.PIPE, text=True)
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(tmp / "data"),
                   XDG_STATE_HOME=str(tmp / "state"), XDG_CACHE_HOME=str(tmp / "cache"),
                   DBUS_SYSTEM_BUS_ADDRESS=bus.stdout.readline().strip(), DBUS_SESSION_BUS_ADDRESS="",
                   LANG="C", LC_ALL="C", WLR_RENDERER_ALLOW_SOFTWARE="1", REDIWM_FILES_DEVICES="0")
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
                app_env.pop("REDIWM_SOCKET", None)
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
                # Compare the mount field on its own. Free space on the test
                # filesystem can change while the fixture and builds are running.
                mount_field = (x + 16 + (width - x - 56) / 2, 268, width - 20, 315)
                mounted = frame(mount_field)
                click(width - 236, 84)
                ipc.wait_for("window_mapped", app_id="rediwm-files")
                files = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-files")
                assert HOME_FOLDER in files["title"], f"Files opened the wrong location: {files['title']}"
                ipc.close_window(files["id"])
                ipc.wait_for("window_closed", window_id=files["id"])
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                request_log = tmp / "disk-requests"

                def requests():
                    return request_log.read_text().splitlines() if request_log.exists() else []

                status_rect = (x, 370, width - 16, 396)
                idle_status = frame(status_rect)
                click(width - 78, 84)
                wait_for(lambda: requests() == [f"Unmount {HOME_VOLUME}"], "unmount request did not arrive")
                wait_for(lambda: not equal(frame(status_rect), idle_status), "unmount never showed progress")
                pending_status = frame(status_rect)
                click(width - 78, 84)
                click(width - 65, 32)
                assert equal(frame(status_rect), pending_status), "refresh interrupted the active unmount"
                fixture.send_signal(signal.SIGUSR2)
                wait_for(lambda: not equal(frame(status_rect), pending_status), "unmount error did not arrive")
                assert not equal(frame(status_rect), idle_status), "unmount error was not visible"
                assert requests() == [f"Unmount {HOME_VOLUME}"], "pending unmount allowed a duplicate"
                assert equal(frame(mount_field), mounted), "failed unmount changed the mount point"

                click(width - 78, 84)
                wait_for(lambda: not equal(frame(mount_field), mounted), "successful unmount did not update details")
                assert equal(frame(status_rect), idle_status), "successful unmount left a status message"
                click(width - 78, 84)
                expected_requests = [f"Unmount {HOME_VOLUME}", f"Unmount {HOME_VOLUME}", f"Mount {HOME_VOLUME}"]
                wait_for(lambda: requests() == expected_requests, "mount request did not arrive")
                wait_for(lambda: equal(frame(status_rect), idle_status), "mount reply was not handled")
                click(width - 78, 84)
                fixture.send_signal(signal.SIGUSR2)
                wait_for(lambda: equal(frame(mount_field), mounted), "mount did not restore the mount point")
                assert requests() == expected_requests, "mount became available before its snapshot arrived"
                fixture.send_signal(signal.SIGUSR1)
                wait_for(lambda: not equal(frame((x, 112, width - 16, 369)), details),
                         "selected partition survived removal")
                after_remove = frame(summary)
                assert not equal(after_remove, overview), "partition count did not change"
                click(width - 65, 32)
                wait_for(lambda: equal(frame(summary), after_remove), "refresh lost the inventory")
                click(30, 126)
                wait_for(lambda: not equal(frame(summary), after_remove), "Partitions navigation did not respond")
                # Disk actions address the drive, not its block device.
                click(30, 81)
                click(width - 46, 174)
                footer = (x, bounds["height"] - 30, width - 16, bounds["height"])
                idle_footer = frame(footer)
                click(width - 78, 84)
                wait_for(lambda: len(requests()) == len(expected_requests) + 1, "removal did not start an unmount")
                busy_request = requests()[-1]
                assert busy_request in {f"Unmount {volume}" for volume in USB_VOLUMES}
                wait_for(lambda: not equal(frame(footer), idle_footer), "removal did not show progress")
                pending_footer = frame(footer)
                fixture.send_signal(signal.SIGUSR2)
                wait_for(lambda: not equal(frame(footer), pending_footer), "busy removal did not show an error")
                busy_footer = frame(footer)
                assert not equal(busy_footer, idle_footer), "busy removal cleared its error"
                assert requests() == [*expected_requests, busy_request], "busy unmount did not stop removal"

                disk_details = frame((x, 112, width - 16, 369))
                click(width - 78, 84)
                power_off = f"PowerOff {USB_DRIVE}"
                wait_for(lambda: requests()[-1] == power_off, "power-off did not follow the unmounts")
                assert sorted(requests()[len(expected_requests) + 1:-1]) == sorted(f"Unmount {volume}" for volume in USB_VOLUMES)
                wait_for(lambda: not equal(frame((x, 112, width - 16, 369)), disk_details), "removed drive remained selected")
                wait_for(lambda: not equal(frame(footer), busy_footer) and not equal(frame(footer), idle_footer),
                         "successful removal did not leave a status message")
                # After the USB drive disappears, the optical drive is the third row.
                click(width - 46, 242)
                eject_button = (width - 166, 67, width - 16, 99)
                loaded_media = frame(eject_button)
                click(width - 78, 84)
                wait_for(lambda: requests()[-1] == f"Eject {OPTICAL_DRIVE}", "optical media was not ejected")
                wait_for(lambda: not equal(frame(eject_button), loaded_media), "optical drive did not update")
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
