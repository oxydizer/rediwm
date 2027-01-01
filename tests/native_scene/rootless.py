"""Use only inherited X sockets, with no shared X listener or DISPLAY."""
from contextlib import ExitStack
import math
import os
from pathlib import Path
import select
import socket
import subprocess

from desktop_zoom import wait_for
from seat import Observer
from security import compile_listener


def build_client(root):
    client = root / "x11-client"
    source = Path(__file__).resolve().parents[1] / "xwayland_client.c"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", str(source), "-lxcb", "-o", client], check=True)
    return client


def popup_input(ipc, identity, send, observer, listener, owner_id, factor=1, scale=1):
    from desktop import window_ids
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    owner, = window_ids(ui, identity)
    send("popup")
    _, x, y, width, height = observer.expect("popup-geometry").split()
    # IPC uses whole logical pixels. Map the chosen point back through
    # the displayed extent, including the rounded-up fractional row.
    logical_w, logical_h = math.ceil(int(width) / factor), math.ceil(int(height) / factor)
    local_x, local_y = logical_w // 2, logical_h // 2
    dx, dy = local_x * int(width) // logical_w, local_y * int(height) // logical_h
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    # Check X root to nested output translation at the center of the
    # fixture's undecorated black popup, over the white owner.
    gx = box["x"] + math.floor(int(x) / factor) + local_x
    gy = box["y"] + math.floor(int(y) / factor) + local_y
    px, py = round(gx * scale), round(gy * scale)
    wait_for(lambda: ipc.sample_pixels(px, py)["pixels"] == [0xff000000], "X11 popup did not paint")
    ipc.move_cursor(gx, gy)
    ipc.click()
    observer.expect(f"popup-button-press 1 {dx} {dy}")
    observer.expect(f"popup-button-release 1 {dx} {dy}")
    ipc.key_down_up(30)
    observer.expect("key-press 38")
    assert window_ids(ui, identity) == {owner}, "override-redirect popup received a taskbar entry"
    send("close-popup")
    wait_for(lambda: ipc.sample_pixels(px, py)["pixels"] == [0xffffffff], "popup left stale pixels")
    # The title update provides a barrier for the independent observer.
    start = len(listener.events)
    send("title AfterPopup")
    listener.expect(f"mapped XwaylandFixture {owner_id} AfterPopup")
    assert all(line.split()[2] == owner_id for line in listener.events[start:] if line.startswith("mapped ")), listener.events
    print("Native X11 popup passed: pixels, XCB click, owner keyboard focus and taskbar isolation")


def expect_wm_state(send, observer, state):
    """Read the client-visible ICCCM property, not the compositor's state."""
    def observed():
        send("wm-state")
        _, value, icon = observer.expect("wm-state").split()
        return int(value) == state and int(icon) == 0
    wait_for(observed, f"ICCCM WM_STATE {state} was not acknowledged", timeout=5)


def check_modes(ipc, identity, send, observer, factor=1, scale=1):
    """Verify the X server's actual geometry, properties and composed pixels."""
    def mode_info():
        send("mode-info")
        _, *fields = observer.expect("modes").split()
        return tuple(map(int, fields))

    def expect_modes(bits, geometry=None, predicate=None):
        def observed():
            state = mode_info()
            assert state[5] & 7 == 7, f"EWMH modes not advertised: {state}"
            if (state[4] != bits or (geometry is not None and state[:4] != geometry) or
                    (predicate is not None and not predicate(state[:4]))):
                return None
            return state
        return wait_for(observed, f"X11 state {bits}, geometry {geometry}", timeout=5)

    initial = mode_info()
    assert initial[4] == 0 and initial[5] & 7 == 7, initial
    floating = initial[:4]
    expect_wm_state(send, observer, 1)
    send("display-info")
    _, width, height, _, _ = observer.expect("root").split()
    full = (0, 0, int(width), int(height))
    # Output-sized ordinary windows do not become fullscreen by geometry.
    send(f"configure 0 0 {width} {height}")
    expect_modes(0, full)

    def ordinary_covered():
        ipc.wait_for_frame()
        box = ipc.get_window_debug(identity)["client_box"]
        cx = round((box["x"] + box["width"] / 2) * scale)
        cy = round((box["y"] + box["height"] / 2) * scale)
        edge_x = round((box["x"] + box["width"] - 5) * scale)
        edge_y = round((box["y"] + box["height"] - 5) * scale)
        return (ipc.sample_pixels(cx, cy)["pixels"] == [0xffffffff] and
                ipc.sample_pixels(edge_x, edge_y)["pixels"] != [0xffffffff])

    wait_for(ordinary_covered, "ordinary output-sized X11 window hid the taskbar", timeout=5)
    send("configure " + " ".join(map(str, floating)))
    expect_modes(0, floating)
    send("mode-foreign")
    expect_modes(8, floating)
    # A Wine-like managed client waits for NormalState before it sends
    # its actual late fullscreen EWMH request.
    send("fullscreen-after-normal")
    observer.expect("fullscreen-requested")
    expect_modes(9, full)

    def covers_output():
        ipc.wait_for_frame()
        box = ipc.get_window_debug(identity)["client_box"]
        # The fullscreen image must reach an old desktop/taskbar edge, not
        # merely report a new size from XCB.
        x = round((box["x"] + box["width"] - 5) * scale)
        y = round((box["y"] + box["height"] - 5) * scale)
        return ipc.sample_pixels(x, y)["pixels"] == [0xffffffff]

    wait_for(covers_output, "X11 fullscreen did not present through the scene", timeout=5)
    send("resize 10 10")
    observer.expect("synthetic-configure 0 0 " + width + " " + height)
    expect_modes(9, full)
    send("mode-change 1 6")  # Add both maximize states under fullscreen
    expect_modes(15, full)
    send("mode-change 0 1")
    # The default bottom taskbar reserves real space. Wait for the X
    # geometry too; the property update precedes the X configure request.
    expect_modes(14, predicate=lambda box: box[0] == 0 and box[2] == full[2] and
                 0 < box[3] < full[3])
    send("mode-change 0 6")
    expect_modes(8, floating)

    send("mode-change 2 2")  # Toggle horizontal only
    expect_modes(10, (0, floating[1], full[2], floating[3]))
    send("mode-change 2 2")
    expect_modes(8, floating)

    def restored():
        ipc.wait_for_frame()
        box = ipc.get_window_debug(identity)["client_box"]
        inside_x = round((box["x"] + (floating[0] + floating[2] / 2) / factor) * scale)
        inside_y = round((box["y"] + (floating[1] + floating[3] / 2) / factor) * scale)
        outside_x = round((box["x"] + box["width"] - 5) * scale)
        outside_y = round((box["y"] + box["height"] - 5) * scale)
        return (ipc.sample_pixels(inside_x, inside_y)["pixels"] == [0xffffffff] and
                ipc.sample_pixels(outside_x, outside_y)["pixels"] != [0xffffffff])

    wait_for(restored, "X11 cover exit did not restore the painted geometry", timeout=5)
    print("Native X11 EWMH passed: wire states, fullscreen composed pixels, rejected resize, maximize and restore")


def check_scale(ipc, identity, send, observer, listener, owner_id, selection, child, launch):
    output, = ipc.get_outputs()
    scale = output["scale"]
    assert scale == 1.5, output
    factor = math.ceil(scale) if selection == "auto" else float(selection)
    box = ipc.get_window_debug(identity)["client_box"]
    send("display-info")
    _, width, height, dpi, cursor = observer.expect("root").split()
    assert (int(width), int(height)) == (round(box["width"] * factor), round(box["height"] * factor)), (width, height, box)
    assert float(dpi) == 96 * factor and int(cursor) == 24, (dpi, cursor)
    info = launch(["wayland-info"], WAYLAND_DISPLAY=child)
    registry = info.communicate(timeout=5)[0]
    assert info.returncode == 0 and "logical_width: 320, logical_height: 240" in registry, registry
    send("configure 72 54 216 144")
    _, x, y, w, h = observer.expect("configure 72 54 216 144").split()
    left, top = box["x"] + int(x) / factor, box["y"] + int(y) / factor
    dx, dy = int(w) // 2, int(h) // 2

    def frame():
        ipc.wait_for_frame()
        # Straddle the right edge of the configured X11 window.
        edge = round((left + int(w) / factor) * scale)
        row = ipc.sample_pixels(edge - 3, round((top + dy / factor) * scale), 6, 1)["pixels"]
        return row[0] == 0xffffffff and row[-1] != 0xffffffff
    wait_for(frame, "scaled X11 window edge did not match ConfigureNotify", timeout=5)
    ipc.move_cursor(round(left + dx / factor), round(top + dy / factor))
    ipc.click()
    observer.expect(f"button-press 1 {dx} {dy}")
    observer.expect(f"button-release 1 {dx} {dy}")
    check_modes(ipc, identity, send, observer, factor, scale)
    if scale == factor:
        send("stripes")
        def sharp():
            ipc.wait_for_frame()
            row = ipc.sample_pixels(round(left * scale) + 10, round(top * scale) + 20, 20, 1)["pixels"]
            return any(row[start:start+16] == [0xff000000, 0xffffffff] * 8 for start in range(1, 4))
        wait_for(sharp, "X11 one-pixel stripes were resampled", timeout=5)
    popup_input(ipc, identity, send, observer, listener, owner_id, factor, scale)
    print(f"Native X11 scale passed: {selection}, {width}x{height} root, {dpi} dpi and logical Wayland output")


def exercise(root, launch, command, ipc, app, child, out, selection=None):
    client = build_client(root)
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

    def click_window(geometry="55 45 130 94", remap=False):
        # Check X11 coordinate conversion against the latest ConfigureNotify.
        send("configure " + geometry)
        _, x, y, width, height = observer.expect("configure " + geometry).split()
        if remap:
            send("map")
            observer.expect("mapped")
        ipc.wait_for("window_geometry_settled", window_id=identity)
        box = ipc.get_window_debug(identity)["client_box"]
        dx, dy = int(width) // 2, int(height) // 2
        px, py = box["x"] + int(x) + dx, box["y"] + int(y) + dy
        wait_for(lambda: ipc.sample_pixels(px, py, 1, 1)["pixels"] == [0xffffffff],
                 "X11 client did not paint", timeout=5)
        ipc.move_cursor(px, py)
        ipc.click()
        observer.expect(f"button-press 1 {dx} {dy}")
        observer.expect(f"button-release 1 {dx} {dy}")
        if not remap:
            ipc.key_down_up(30)
            observer.expect("key-press 38")  # evdev A plus the X11 keycode offset

    mapped = listener.expect("mapped XwaylandFixture")
    assert mapped.endswith(" X11 Fixture"), mapped
    initial = mapped.split()[2]
    if selection:
        check_scale(ipc, identity, send, observer, listener, initial, selection, child, launch)
        send("close")
        observer.expect("destroyed")
        listener.expect(f"closed {initial}")
        bridge.terminate()
        bridge.wait(timeout=5)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        return
    click_window()
    check_modes(ipc, identity, send, observer)
    send("title Updated")
    listener.expect(f"mapped XwaylandFixture {initial} Updated")
    send("unmap")
    observer.expect("unmapped")
    listener.expect(f"closed {initial}")
    expect_wm_state(send, observer, 0)
    # The same XID can change its role between maps. Verify actual X
    # pointer delivery using the new ConfigureNotify geometry.
    from desktop import window_ids
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    wait_for(lambda: not window_ids(ui, identity), "unmapped owner remained on taskbar")
    # Initial IconicState is a real hidden, listed map, not a fake normal
    # acknowledgement. Wine can then withdraw and remap to NormalState.
    send("mode-premap-iconic")
    send("map")
    observer.expect("mapped")
    iconic_handle = listener.expect("mapped XwaylandFixture").split()[2]
    expect_wm_state(send, observer, 3)

    wait_for(lambda: len(window_ids(ui, identity)) == 1,
             "initial iconic map was not listed on the taskbar", timeout=5)
    send("mode-info")
    _, x, y, width, height, _, _ = observer.expect("modes").split()
    client_box = ipc.get_window_debug(identity)["client_box"]
    cx = client_box["x"] + int(x) + int(width) // 2
    cy = client_box["y"] + int(y) + int(height) // 2
    ipc.wait_for_frame()
    assert ipc.sample_pixels(cx, cy)["pixels"] != [0xffffffff], "iconic map was visible"
    chip, = window_ids(ui, identity)
    ui.client_click(identity, chip)
    expect_wm_state(send, observer, 1)
    def visible_after_restore():
        send("mode-info")
        _, x, y, width, height, _, _ = observer.expect("modes").split()
        ipc.wait_for_frame()
        return ipc.sample_pixels(client_box["x"] + int(x) + int(width) // 2,
                                 client_box["y"] + int(y) + int(height) // 2)["pixels"] == [0xffffffff]
    wait_for(visible_after_restore, "taskbar restore did not reveal the iconic X11 window", timeout=5)
    send("unmap")
    observer.expect("unmapped")
    listener.expect(f"closed {iconic_handle}")
    expect_wm_state(send, observer, 0)
    send("mode-premap-iconic")
    send("map")
    observer.expect("mapped")
    iconic_handle = listener.expect("mapped XwaylandFixture").split()[2]
    expect_wm_state(send, observer, 3)
    send("unmap")
    observer.expect("unmapped")
    listener.expect(f"closed {iconic_handle}")
    expect_wm_state(send, observer, 0)
    send("mode-premap-normal")
    send("map")
    observer.expect("mapped")
    normal_handle = listener.expect("mapped XwaylandFixture").split()[2]
    expect_wm_state(send, observer, 1)
    send("fullscreen-after-normal")
    observer.expect("fullscreen-requested")
    send("display-info")
    _, width, height, _, _ = observer.expect("root").split()
    def late_fullscreen():
        send("mode-info")
        _, *fields = observer.expect("modes").split()
        return tuple(map(int, fields[:5])) == (0, 0, int(width), int(height), 1)
    wait_for(late_fullscreen, "late fullscreen after real iconic recovery was not acknowledged", timeout=5)
    send("mode-change 0 1")
    send("unmap")
    observer.expect("unmapped")
    listener.expect(f"closed {normal_handle}")
    expect_wm_state(send, observer, 0)
    send("override 1")
    click_window("40 40 120 90", remap=True)
    assert not window_ids(ui, identity), "unmanaged XID reached the taskbar"
    # The old WithdrawnState must not become NormalState for this OR map.
    expect_wm_state(send, observer, 0)
    send("unmap")
    observer.expect("unmapped")
    send("override 0")
    # A reused XID can request fullscreen before its next managed map.
    # The previous override-redirect role must not suppress it.
    send("mode-premap-fullscreen")
    send("map")
    observer.expect("mapped")
    remapped = listener.expect("mapped XwaylandFixture").split()[2]
    assert remapped != initial
    expect_wm_state(send, observer, 1)
    send("display-info")
    _, width, height, _, _ = observer.expect("root").split()

    def mode_is(bits, geometry):
        send("mode-info")
        _, *fields = observer.expect("modes").split()
        values = tuple(map(int, fields))
        return values[:4] == geometry and values[4] == bits

    wait_for(lambda: mode_is(1, (0, 0, int(width), int(height))),
             "premap fullscreen request was lost after override-redirect", timeout=5)

    def premap_painted():
        ipc.wait_for_frame()
        box = ipc.get_window_debug(identity)["client_box"]
        return ipc.sample_pixels(box["x"] + box["width"] - 5,
                                 box["y"] + box["height"] - 5)["pixels"] == [0xffffffff]

    wait_for(premap_painted, "premap fullscreen remained behind the taskbar", timeout=5)
    send("mode-change 0 1")
    wait_for(lambda: mode_is(0, (40, 40, 120, 90)),
             "premap fullscreen exit did not restore X11 geometry", timeout=5)

    def premap_restored():
        ipc.wait_for_frame()
        box = ipc.get_window_debug(identity)["client_box"]
        return (ipc.sample_pixels(box["x"] + 100, box["y"] + 85)["pixels"] == [0xffffffff] and
                ipc.sample_pixels(box["x"] + box["width"] - 5,
                                  box["y"] + box["height"] - 5)["pixels"] != [0xffffffff])

    wait_for(premap_restored, "premap fullscreen exit did not restore pixels", timeout=5)
    click_window()
    popup_input(ipc, identity, send, observer, listener, remapped)
    ipc.key(56, True)
    ipc.key_down_up(62)
    ipc.key(56, False)
    observer.expect("close")
    assert observer.process.wait(timeout=5) == 0
    listener.expect(f"closed {remapped}")
    from toolkits import x11_dialogs, x11_menu, x11_selections
    x11_menu(ipc, identity, root, launch, sockets, listener)
    x11_dialogs(ipc, identity, root, launch, sockets, listener)
    x11_selections(ipc, identity, root, launch, child, sockets)
    bridge.terminate()
    bridge.wait(timeout=5)
    assert server.poll() is None
    ipc.close_window(identity)
    assert server.wait(timeout=5) == 0
    print("Native Xwayland passed: rootless mapping, configure, keyboard, clicks, registry, remap, close and disconnect")

def check_glx(ipc, identity, listener, mapped, render):
    device = Path("/sys/class/drm") / Path(render).name / "device"
    pci_id = tuple(int((device / field).read_text(), 16) for field in ("vendor", "device"))

    def painted(line, expected):
        _, _, _, _, x, y, vendor, model = line.split()
        assert (int(vendor), int(model)) == pci_id, (line, pci_id)
        ipc.wait_for("window_geometry_settled", window_id=identity)
        box = ipc.get_window_debug(identity)["client_box"]
        # Probe inside the solid GL viewport at the client's reported origin.
        def matches():
            ipc.wait_for_frame()
            return ipc.sample_pixels(box["x"] + int(x) + 16, box["y"] + int(y) + 16)["pixels"] == [expected]
        wait_for(matches, f"missing accelerated X11 pixel {expected:#x}", timeout=5)

    prefix = f"mapped XwaylandFixture {mapped}"
    initial = listener.events[-1]
    painted(initial if initial.startswith(prefix + " red ") else listener.expect(prefix + " red"), 0xffff0000)
    ipc.key_down_up(30)
    painted(listener.expect(prefix + " green"), 0xff00ff00)
    print("Accelerated GLX passed: direct Mesa rendering, keyboard and swapped pixels")


def owned(root, launch, command, ipc, app, child, out, supervised, render=None, other=None):
    from desktop import launch_from_start
    if other is not None and render is None:
        raise ValueError("a second render node requires --glx-render")
    if render is not None:
        import re
        import stat
        devices = [render] if other is None else [other, render]
        if len(set(devices)) != len(devices):
            raise ValueError("the second GPU needs a distinct render node")
        for node in devices:
            if not re.fullmatch(r"/dev/dri/renderD[0-9]+", node) or not stat.S_ISCHR(os.lstat(node).st_mode):
                raise ValueError("provide DRM render nodes under /dev/dri/renderD...")
        client = root / "glx-client"
        subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", Path(__file__).with_name("glx.c"),
                        "-o", client, "-lX11", "-lGL"], check=True)
    else:
        client = build_client(root)
    catalog = root / "data/applications"
    (catalog / "rediwm-calculator.desktop").unlink()
    entry = catalog / "x11-fixture.desktop"
    entry.write_text(f'[Desktop Entry]\nType=Application\nName=X11 Fixture\nExec="{client}"\n')
    # The compositor can allocate its own display here. Both the abstract
    # socket namespace and /tmp are isolated from the host's X servers.
    binary, parent, _ = command
    wrapper = ["bwrap", "--unshare-net", "--unshare-pid", "--die-with-parent",
               "--ro-bind", "/usr", "/usr", "--ro-bind", "/etc", "/etc",
               "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64",
               "--symlink", "usr/bin", "/bin", "--dev", "/dev", "--proc", "/proc",
               "--tmpfs", "/tmp", "--dir", "/tmp/.X11-unix", "--bind", root, root,
               "--ro-bind", binary, "/bin-private/rediwm-native-desktop", "--chdir", root]
    flag = "--xwayland-gl" if render else "--xwayland"
    if render:
        wrapper += ["--ro-bind", "/sys", "/sys", "--setenv", "REDIWM_RENDER_DRM_DEVICE", render]
        for node in devices:
            wrapper += ["--dev-bind", node, node]
    if supervised:
        wrapper += ["--ro-bind", binary.with_name("rediwm-native-session"), "/bin-private/rediwm-native-session",
                    "/bin-private/rediwm-native-session", flag, parent]
    else:
        desktop = ["/bin-private/rediwm-native-desktop", flag, parent, child]
        missing = launch([*wrapper, "--setenv", "PATH", "/tmp/missing", *desktop])
        assert missing.wait(timeout=8) == 1
        assert "ready " not in missing.stdout.read()
        assert not list(root.glob("native-xauth-*")) and not (root / child).exists()
        wrapper += desktop
    server = launch(wrapper, WAYLAND_DISPLAY="unused", DISPLAY=":unavailable", XAUTHORITY=str(root / "unused"))
    peer = Observer(server)
    if supervised:
        from supervised import ready_socket
        child = wait_for(lambda: ready_socket(server, root, root / "state"),
                         "no supervised Xwayland readiness", timeout=12)
    else:
        peer.expect("ready " + child)
    if render:
        from interop import render_node
        render_node(launch, child, render)
    auth, = list(root.glob("native-xauth-*"))
    assert auth.stat().st_mode & 0o777 == 0o600
    ipc.wait_for("window_mapped", app_id=app)
    window, = [item for item in ipc.get_windows() if item["app_id"] == app]
    identity = window["id"]
    ipc.wait_for("window_geometry_settled", window_id=identity)
    listener = Observer(launch([compile_listener(root, out)], WAYLAND_DISPLAY=child))
    listener.expect("watching")
    launch_from_start(ipc, identity, "start/app/" + entry.name)
    mapped = listener.expect("mapped XwaylandFixture").split()[2]
    if not supervised and not render:
        peer.expect("created")
        peer.expect("mapped")
    if render:
        check_glx(ipc, identity, listener, mapped, render)
    ipc.key(56, True)
    ipc.key_down_up(62)
    ipc.key(56, False)
    if not supervised:
        peer.expect("close")
    listener.expect(f"closed {mapped}")
    ipc.close_window(identity)
    assert server.wait(timeout=8) == 0
    assert not auth.exists() and not (root / child).exists()
    print("Native Xwayland launch passed: private authority, Start, X11 map, close and teardown")
