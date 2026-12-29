"""Connect real clients through private wp_security_context listeners."""
import os
from pathlib import Path
import select
import subprocess

from seat import Observer
from security_context import dump_registry
from wlr_protocols import compile_fixture


def compile_listener(directory, out):
    listener = directory / "list"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", f"-I{out}",
                    Path(__file__).with_name("foreign.c"), out / "ext-foreign-list.c",
                    "-lwayland-client", "-o", listener], check=True)
    return listener


def compile_data_control(directory):
    protocols = Path(subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    xml = protocols / "staging/ext-data-control/ext-data-control-v1.xml"
    header = directory / "ext-data-control-client.h"
    code = directory / "ext-data-control.c"
    control = directory / "data-control"
    subprocess.run(["wayland-scanner", "client-header", xml, header], check=True)
    subprocess.run(["wayland-scanner", "private-code", xml, code], check=True)
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{directory}",
                    Path(__file__).with_name("data_control.c"), code, "-lwayland-client", "-o", control], check=True)
    return control


def exercise(root, launch, child, out):
    directory = root / "registry"
    directory.mkdir()
    compile_fixture(directory)
    fixture = directory / "fixture"
    listener = compile_listener(directory, out)
    control = compile_data_control(directory)
    manager = "wp_security_context_manager_v1"
    windows = {"ext_foreign_toplevel_list_v1", "zwlr_foreign_toplevel_manager_v1", "ext_workspace_manager_v1"}

    def registry(display):
        return dump_registry(fixture, dict(PATH=os.environ["PATH"], XDG_RUNTIME_DIR=str(root),
                                           HOME=str(root), WAYLAND_DISPLAY=display))

    def context(name, app):
        path = str(root / name)
        creator = Observer(launch([fixture, "security-context", path, "org.rediwm.test", app],
                                  WAYLAND_DISPLAY=child))
        creator.expect("listening")
        return path, creator.process

    lock = "ext_session_lock_manager_v1"
    capture = {"ext_image_copy_capture_manager_v1", "ext_output_image_capture_source_manager_v1",
               "ext_foreign_toplevel_image_capture_source_manager_v1"}
    layers = "zwlr_layer_shell_v1"
    idle = "ext_idle_notifier_v1"
    clipboard = "ext_data_control_manager_v1"
    remote = "zwlr_virtual_pointer_manager_v1"
    assert {manager, lock, layers, idle, clipboard, remote} | windows | capture <= registry(child)
    private, untrusted = context("private.sock", "org.example.Client")
    allowed, trusted = context("allowed.sock", "org.example.List")
    restricted = registry(private)
    assert {"wl_compositor", "wl_shm", "xdg_wm_base", "wl_seat"} <= restricted
    assert not ({manager, lock, layers, idle, clipboard, remote} | windows | capture) & restricted, restricted
    assert registry(allowed) - restricted == windows
    clipboard_allowed, clipboard_broker = context("clipboard.sock", "org.example.Clipboard")
    assert registry(clipboard_allowed) - restricted == {clipboard}
    peer = Observer(launch([control, "basic", private, clipboard_allowed], WAYLAND_DISPLAY=child))
    peer.expect("data-control-PASS:")
    assert peer.process.wait(timeout=5) == 0
    clipboard_broker.stdin.write("exit\n")
    clipboard_broker.stdin.flush()
    assert clipboard_broker.wait(timeout=5) == 0
    # xdg-foreign crosses versions and the sandbox border: a portal's file
    # dialog is not sandboxed, the app that asked for it may be.
    for app_display, exported, imported in ((child, 1, 2), (private, 2, 1)):
        app = Observer(launch([fixture, "xdg-foreign", str(exported)], WAYLAND_DISPLAY=app_display))
        while not app.pending.endswith(b"\n"):
            assert select.select([app.process.stdout], [], [], 4)[0], app.process.poll()
            chunk = os.read(app.process.stdout.fileno(), 4096)
            assert chunk, app.process.poll()
            app.pending += chunk
        handle = app.pending.decode().strip()
        assert len(handle) == 32, handle
        dialog = Observer(launch([fixture, "xdg-foreign", str(imported), handle], WAYLAND_DISPLAY=child))
        dialog.expect("parented")
        for peer in (app, dialog):  # the export ends, then both windows
            peer.process.stdin.write("\n")
            peer.process.stdin.flush()
        dialog.expect("revoked")
        app.process.stdin.write("\n")
        app.process.stdin.flush()
        assert app.process.wait(timeout=5) == 0 and dialog.process.wait(timeout=5) == 0
    observers = [Observer(launch([listener], WAYLAND_DISPLAY=name)) for name in (child, allowed)]
    for observer in observers:
        observer.expect("watching")

    target = Observer(launch([directory / "client", "--app-id", "native.test", "--title", "Test window"],
                             REDIWM_TEST_COMMANDS="1", WAYLAND_DISPLAY=private))
    target.expect("configure")

    def mapping():
        messages = [watcher.expect("mapped native.test") for watcher in observers]
        assert messages[0] == messages[1], messages
        return messages[0].split()[2]

    original = mapping()
    target.expect("configure")  # Finish the activation configure before unmapping.
    # Destroy both listening contexts. Existing client identities and
    # handles must survive closing the applications' connection brokers.
    for broker in (untrusted, trusted):
        broker.stdin.write("exit\n")
        broker.stdin.flush()
        assert broker.wait(timeout=5) == 0
    seen = {original}
    for _ in range(4):
        target.process.stdin.write("unmap\n")
        target.process.stdin.flush()
        for observer in observers:
            observer.expect("closed " + original)
        target.process.stdin.write("remap\n")
        target.process.stdin.flush()
        target.expect("configure")
        original = mapping()
        assert original not in seen, original
        seen.add(original)
        target.expect("configure")  # Wait for the new activation before unmapping again.
    for peer in [target, *observers]:
        peer.process.terminate()
        peer.process.wait(timeout=5)
    print("Native security contexts passed: scoped registry visibility, peer lifetime and remap identity")


def exercise_lock(root, launch, child, out, ipc, identity, reports, palette):
    from desktop_zoom import wait_for
    fixture = root / "registry/fixture"
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    client = Observer(launch([out / "client", "inset"], WAYLAND_DISPLAY=child))
    client.expect("mapped")
    ipc.key_down_up(48)
    client.expect("key 48 0")

    def lock():
        return Observer(launch([fixture, "lock"], WAYLAND_DISPLAY=child))

    def covered(color):
        # Include the underlying SHM client's first pixel, the center and
        # the far corner of the live parent content area.
        ipc.wait_for_frame()
        return all(ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"] == [color]
                   for x, y in ((40, 40), (box["width"] // 2, box["height"] // 2),
                                (box["width"] - 1, box["height"] - 1)))

    recording = exercise_capture(root, launch, child, ipc, identity, palette)
    control = Observer(launch([root / "registry/data-control", "lock"], WAYLAND_DISPLAY=child))
    control.expect("control-ready")
    first = lock()
    assert reports.recv(32) == b"locked"
    recording.expect("stopped")
    recording.process.stdin.write("quit\n")
    recording.process.stdin.flush()
    assert recording.process.wait(timeout=5) == 0
    print("Native capture passed: occlusion, themed indicator, Stop sharing and lock revocation")
    first.expect("locked")
    control.process.stdin.write("locked\n")
    control.process.stdin.flush()
    control.expect("control-locked")
    client.expect("blur")
    wait_for(lambda: covered(0xff203040), "lock surface did not cover the client and desktop")
    refused = lock()
    refused.expect("finished")
    assert refused.process.wait(timeout=5) == 0
    ipc.key_down_up(30)
    first.process.stdin.write("exit\n")
    first.process.stdin.flush()
    assert first.process.wait(timeout=5) == 0
    wait_for(lambda: covered(0xff000000), "abandoned lock exposed application pixels")
    assert not select.select([reports], [], [], .1)[0], "client death changed supervisor lock state"
    ipc.key_down_up(46)
    replacement = lock()
    replacement.expect("locked")
    wait_for(lambda: covered(0xff203040), "replacement did not cover the abandoned lock")
    replacement.process.stdin.write("unlock\n")
    replacement.process.stdin.flush()
    replacement.expect("unlocked")
    control.process.stdin.write("unlocked\n")
    control.process.stdin.flush()
    control.expect("control-unlocked")
    control.expect("data-control-PASS:")
    assert control.process.wait(timeout=5) == 0
    assert reports.recv(32) == b"unlocked"
    assert replacement.process.wait(timeout=5) == 0
    client.expect("focus 0")
    ipc.key_down_up(32)
    client.expect("key 32 0")
    assert not any(line.startswith(("key 30 ", "key 46 ")) for line in client.events), client.events
    client.process.terminate()
    client.process.wait(timeout=5)
    print("Native client lock passed: coverage, input isolation, competing client, death and recovery")


def exercise_capture(root, launch, child, ipc, identity, palette):
    from capture_fixture import build_client
    from desktop_zoom import wait_for
    from ui_driver import UIDriver
    from PIL import Image
    directory = root / "capture"
    directory.mkdir()
    build_client(directory, shm_only=True)
    ui = UIDriver(ipc)
    box = ipc.get_window_debug(identity)["client_box"]

    def client(name, **extra):
        peer = Observer(launch([directory / "client"], WAYLAND_DISPLAY=child, CAPTURE_APP_ID=name, **extra))
        peer.expect("presented")
        return peer

    def send(peer, command, response):
        peer.process.stdin.write(command + "\n")
        peer.process.stdin.flush()
        return peer.expect(response)

    red = client("capture.red")
    green = client("capture.green", CAPTURE_GREEN="1")
    send(red, "window_capture", "ready 200 150 0")
    send(green, "capture", f"ready {box['width']} {box['height']} 1")
    # Both solid windows start at the scene origin. The window capture
    # must recover red content hidden by the green occluder on the output.
    send(red, "sample 10 10", "pixel 10 10 0 0 255 255")
    send(green, "sample 10 10", "pixel 10 10 0 255 0 255")

    def sharing():
        return any(item["id"] == "taskbar/capture" for item in ui.client_snapshot(identity)["toolbar"])

    wait_for(sharing, "capture control did not appear")
    control = ui.client_locate(identity, "taskbar/capture")["rect"]
    x, y = round(control["x"]), round(control["y"])
    path = directory / "indicator.png"
    ipc.wait_for_frame()
    ipc.screenshot(path=str(path), window_id=identity)
    with Image.open(path) as shot:
        indicator = shot.crop((x, y, x + round(control["w"]), y + round(control["h"]))).convert("RGB")
        pixels = set(indicator.getdata())
        for value in palette:
            expected = tuple(bytes.fromhex(value))
            assert any(max(abs(a - b) for a, b in zip(expected, pixel)) <= 3 for pixel in pixels), expected
    ui.client_click(identity, "taskbar/capture")
    red.expect("stopped")
    green.expect("stopped")
    wait_for(lambda: not sharing(), "capture control survived Stop sharing")
    send(red, "end_window_capture", "ended window capture")
    send(red, "window_capture", "ready 200 150 0")
    wait_for(sharing, "new capture did not start")
    green.process.stdin.write("quit\n")
    green.process.stdin.flush()
    assert green.process.wait(timeout=5) == 0
    return red
