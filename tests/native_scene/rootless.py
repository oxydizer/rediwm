"""Use only inherited X sockets, with no shared X listener or DISPLAY."""
from contextlib import ExitStack
import os
from pathlib import Path
import select
import socket
import subprocess

from desktop_zoom import wait_for
from seat import Observer
from security import compile_listener


def exercise(root, launch, command, ipc, app, child, out):
    client = root / "x11-client"
    source = Path(__file__).resolve().parents[1] / "xwayland_client.c"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", str(source), "-lxcb", "-o", client], check=True)
    with ExitStack() as stack:
        wayland, peer = socket.socketpair()
        manager, wm = socket.socketpair()
        listener = socket.socket(socket.AF_UNIX)
        for endpoint in (wayland, peer, manager, wm, listener):
            stack.enter_context(endpoint)
        sockets = root / "X11"
        sockets.mkdir(mode=0o700)
        path = str(sockets / "X1")
        listener.bind(path)
        listener.listen()
        ready, notify = os.pipe()
        with os.fdopen(ready, "rb"), os.fdopen(notify, "wb"):
            fds = (wayland.fileno(), manager.fileno(), ready)
            server = launch([command[0], "--xwayland-fds", *map(str, fds), *command[1:]],
                            pass_fds=fds, WAYLAND_DISPLAY="unused")
            assert select.select([server.stdout], [], [], 6)[0]
            assert server.stdout.readline().strip() == "ready " + child
            # Hide host X locks, abstract sockets and all physical devices.
            bridge = launch(["bwrap", "--unshare-net", "--die-with-parent", "--ro-bind", "/usr", "/usr",
                             "--ro-bind", "/etc", "/etc", "--symlink", "usr/lib", "/lib",
                             "--symlink", "usr/lib", "/lib64", "--symlink", "usr/bin", "/bin",
                             "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--chdir", "/tmp",
                             "Xwayland", ":1", "-rootless", "-shm", "-extension", "GLX", "-nolisten", "tcp",
                             "-listenfd", str(listener.fileno()), "-wm", str(wm.fileno()),
                             "-displayfd", str(notify)], WAYLAND_SOCKET=str(peer.fileno()),
                            pass_fds=(peer.fileno(), wm.fileno(), listener.fileno(), notify),
                            HOME="/tmp", XDG_RUNTIME_DIR="/tmp", TMPDIR="/tmp")
    ipc.wait_for("window_mapped", app_id=app)
    window, = [item for item in ipc.get_windows() if item["app_id"] == app]
    identity = window["id"]
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    listener = Observer(launch([compile_listener(root, out)], WAYLAND_DISPLAY=child))
    listener.expect("watching")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.connect(path)
        observer = Observer(launch([client, "--fd", str(connection.fileno())], pass_fds=(connection.fileno(),)))
    observer.expect("created")
    observer.expect("mapped")

    def send(command):
        observer.process.stdin.write(command + "\n")
        observer.process.stdin.flush()

    def click_window():
        # Check X11 coordinate conversion against the latest ConfigureNotify.
        send("configure 55 45 130 94")
        _, x, y, width, height = observer.expect("configure 55 45 130 94").split()
        dx, dy = int(width) // 2, int(height) // 2
        px, py = box["x"] + int(x) + dx, box["y"] + int(y) + dy
        wait_for(lambda: ipc.sample_pixels(px, py, 1, 1)["pixels"] == [0xffffffff],
                 "X11 client did not paint", timeout=5)
        ipc.move_cursor(px, py)
        ipc.click()
        observer.expect(f"button-press 1 {dx} {dy}")
        observer.expect(f"button-release 1 {dx} {dy}")
        ipc.key_down_up(30)
        observer.expect("key-press 38")  # evdev A plus the X11 keycode offset

    mapped = listener.expect("mapped XwaylandFixture")
    assert mapped.endswith(" X11 Fixture"), mapped
    initial = mapped.split()[2]
    click_window()
    send("title Updated")
    listener.expect(f"mapped XwaylandFixture {initial} Updated")
    send("unmap")
    observer.expect("unmapped")
    listener.expect(f"closed {initial}")
    send("configure 40 40 120 90")
    observer.expect("configure 40 40 120 90")
    send("map")
    observer.expect("mapped")
    remapped = listener.expect("mapped XwaylandFixture").split()[2]
    assert remapped != initial
    click_window()
    ipc.key(56, True)
    ipc.key_down_up(62)
    ipc.key(56, False)
    observer.expect("close")
    assert observer.process.wait(timeout=5) == 0
    listener.expect(f"closed {remapped}")
    from toolkits import x11_selections
    x11_selections(ipc, identity, root, launch, child, sockets)
    bridge.terminate()
    bridge.wait(timeout=5)
    assert server.poll() is None
    ipc.close_window(identity)
    assert server.wait(timeout=5) == 0
    print("Native Xwayland passed: rootless mapping, configure, keyboard, clicks, registry, remap, close and disconnect")
