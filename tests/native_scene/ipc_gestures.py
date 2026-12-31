"""Private native gesture leases through the actual Clint IPC socket."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ipc_dump_buffer import denied
from seat import Observer
from wlr_protocols import compile_fixture
from xwayland_support import wayland_display_name


def swipe(ipc, phase, **params):
    if phase == "begin":
        params.setdefault("fingers", 3)
    ipc.action("swipe", dict(phase=phase, **params))


def pinch(ipc, phase, **params):
    ipc.action("pinch", dict(phase=phase, **params))


def check_hold_delivery(ipc, tmp, env):
    # Use the observer built by tests/native_scene's smoke target.
    binary = Path(__file__).resolve().parents[2] / "zig-out/native-scene/client"
    client = subprocess.Popen([binary, "inset", "hold-client", "Gesture fixture"],
                              env=env, stdout=subprocess.PIPE)
    try:
        reader = Observer(client)
        reader.expect("mapped")
        ipc.wait_for("window_mapped", app_id="hold-client")
        wid, = (row["id"] for row in ipc.get_windows() if row["app_id"] == "hold-client")
        ipc.wait_for("window_geometry_settled", window_id=wid)
        # The committed client surface itself must own the pointer gesture.
        box = ipc.get_window_debug(wid)["client_box"]
        x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
        ipc.move_cursor(x, y)
        assert ipc.hit_test(x, y)["window_id"] == wid
        with IPCClient(tmp) as peer:
            peer.action("hold", {"phase": "begin", "fingers": 3})
            reader.expect("hold 3")
            peer.action("hold", {"phase": "end"})
            reader.expect("hold-end 0")
            peer.action("hold", {"phase": "begin", "fingers": 2})
            reader.expect("hold 2")
        reader.expect("hold-end 1")
    finally:
        stop_process(client)
    ipc.wait_for("window_closed", window_id=wid)


def check_canvas(ipc, proc, tmp, env):
    def camera():
        return ipc.query("get_camera")

    def active():
        return ipc.get_input_state()["has_active_sequence"]

    head = ipc.get_outputs()[0]
    # Use bare Canvas as the anchor, before any client is mapped.
    x, y = head["logical_width"] // 4, head["logical_height"] // 4
    ipc.move_cursor(x, y)
    start = camera()
    assert start["max_x"] > 0 and start["zoom_percent"] == 100, start
    denied(lambda: swipe(ipc, "update", dx=4), "NoActiveGesture")
    denied(lambda: pinch(ipc, "end"), "NoActiveGesture")
    denied(lambda: swipe(ipc, "cancel"), "InvalidRequest")
    denied(lambda: ipc.action("swipe", {"phase": "begin"}), "InvalidRequest")
    denied(lambda: swipe(ipc, "begin", fingers=2), "InvalidRequest")
    denied(lambda: swipe(ipc, "begin", dx=1), "InvalidRequest")
    denied(lambda: pinch(ipc, "begin", fingers=1), "InvalidRequest")
    denied(lambda: pinch(ipc, "begin", scale=.8), "InvalidRequest")
    denied(lambda: pinch(ipc, "begin", cancelled=True), "InvalidRequest")
    ipc.key(42, True)
    denied(lambda: swipe(ipc, "begin"), "Busy")
    ipc.key(42, False)
    ipc.pointer_button(272, True)
    denied(lambda: pinch(ipc, "begin"), "Busy")
    ipc.pointer_button(272, False)

    swipe(ipc, "begin")
    assert active()
    denied(lambda: swipe(ipc, "begin"), "Busy")
    denied(lambda: pinch(ipc, "begin"), "Busy")
    denied(lambda: pinch(ipc, "end"), "InvalidRequest")
    denied(lambda: swipe(ipc, "update", fingers=2, dx=1), "InvalidRequest")
    denied(lambda: swipe(ipc, "update"), "InvalidRequest")
    denied(lambda: swipe(ipc, "update", dy=5000), "InvalidCoordinates")
    denied(lambda: swipe(ipc, "end", dx=1), "InvalidRequest")
    denied(lambda: ipc.move_cursor(x, y), "Busy")
    denied(lambda: ipc.pointer_button(272, True), "Busy")
    denied(lambda: ipc.key(42, True), "Busy")
    with IPCClient(tmp) as peer:
        denied(lambda: swipe(peer, "update", dx=-50), "Busy")
        denied(lambda: swipe(peer, "end", cancelled=True), "Busy")
        denied(lambda: pinch(peer, "begin"), "Busy")
    assert camera() == start
    swipe(ipc, "update", dx=-50, dy=-25)
    moved = camera()
    assert (moved["x"], moved["y"]) == (start["x"] + 150, start["y"] + 75), moved
    swipe(ipc, "end", cancelled=True)
    assert not active() and camera() == start
    with IPCClient(tmp) as peer:
        swipe(peer, "begin")
        swipe(peer, "update", dx=-50, dy=-25)
        assert camera() == moved
    wait_for(lambda: not active() and camera() == start, "disconnect left a swipe")
    swipe(ipc, "begin")
    swipe(ipc, "update", dx=-50, dy=-25)
    swipe(ipc, "end")
    assert camera() == moved

    pinch(ipc, "begin", fingers=3)
    denied(lambda: pinch(ipc, "update", fingers=2, scale=.9), "InvalidRequest")
    denied(lambda: pinch(ipc, "end", scale=.9), "InvalidRequest")
    for params in ({"rotation": 1}, {"dx": 2}, {"dy": -1}):
        denied(lambda: pinch(ipc, "update", **params), "Unsupported")
    for params in ({"scale": 0}, {"scale": -1}, {"cancelled": True}):
        denied(lambda: pinch(ipc, "update", **params), "InvalidRequest")
    assert camera() == moved
    pinch(ipc, "update", scale=.73)
    live = camera()
    assert live["zoom_percent"] == 73 and abs(live["x"] - (moved["x"] + x - x / .73)) < 2, live
    pinch(ipc, "update", scale=.82)
    assert camera()["zoom_percent"] == 82
    pinch(ipc, "end", cancelled=True)
    assert camera() == moved
    pinch(ipc, "begin")
    pinch(ipc, "update", scale=.73)
    pinch(ipc, "end")
    settled = camera()
    assert settled["zoom_percent"] == 70, settled
    with IPCClient(tmp) as peer:
        pinch(peer, "begin")
        pinch(peer, "update", scale=.8)
        assert camera()["zoom_percent"] == 56
        denied(lambda: pinch(ipc, "end"), "Busy")
    wait_for(lambda: not active() and camera() == settled, "disconnect left a pinch")

    pinch(ipc, "begin")
    pinch(ipc, "update", scale=.8)
    ipc.action("set_zoom", {"percent": 85})
    denied(lambda: pinch(ipc, "end", cancelled=True), "NoActiveGesture")
    assert camera()["zoom_percent"] == 85
    ipc.action("reset_camera")
    swipe(ipc, "begin")
    swipe(ipc, "update", dx=-50)
    proc.inject_input("p", x + 10, y)
    wait_for(lambda: not active() and camera() == start, "real pointer did not cancel swipe")
    denied(lambda: swipe(ipc, "end"), "NoActiveGesture")
    proc.inject_input("a", 2, 0)
    proc.inject_input("G", 3, 0)
    proc.inject_input("g", -50, -25)
    wait_for(lambda: camera() == moved, "interposed swipe did not use configured speed")
    denied(lambda: swipe(ipc, "begin"), "Busy")
    denied(lambda: swipe(ipc, "end"), "Busy")
    proc.inject_input("E", 1, 0)
    wait_for(lambda: camera() == start, "physical cancel lost its start")

    swipe(ipc, "begin")
    swipe(ipc, "update", dx=-20)
    ipc.action("set_camera", {"x": 100, "y": 0})
    denied(lambda: swipe(ipc, "end", cancelled=True), "NoActiveGesture")
    assert camera()["x"] == 100
    swipe(ipc, "begin")
    ipc.action("set_desktop_mode", {"mode": "classic", "persist": False})
    denied(lambda: swipe(ipc, "end"), "NoActiveGesture")
    denied(lambda: swipe(ipc, "begin"), "Unavailable")
    ipc.action("set_desktop_mode", {"mode": "canvas", "persist": False})
    lock_dir = tmp / "lock"
    lock_dir.mkdir()
    compile_fixture(lock_dir)
    pinch(ipc, "begin")
    pinch(ipc, "update", scale=.73)
    locker = subprocess.Popen([str(lock_dir / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        Observer(locker).expect("locked")
        denied(lambda: pinch(ipc, "end"), "SessionLocked")
        locker.stdin.write(b"unlock\n")
        locker.stdin.flush()
        assert locker.wait(timeout=5) == 0
    finally:
        stop_process(locker)

    def unlocked():
        try:
            return not active()
        except IPCError as error:
            assert "SessionLocked" in str(error), error
    wait_for(unlocked, "gesture survived lock/unlock")
    denied(lambda: pinch(ipc, "end"), "NoActiveGesture")


def check_ownership(ipc, proc, tmp, env):
    ipc.hover_widget("taskbar/start")
    denied(lambda: swipe(ipc, "begin"), "Busy")
    denied(lambda: pinch(ipc, "begin"), "Busy")
    build_client(tmp)
    client = subprocess.Popen([str(tmp / "client")], env=env, stdout=subprocess.DEVNULL)
    try:
        ipc.wait_for("window_mapped", app_id="rediwm.zoom-fixture")
        wid = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm.zoom-fixture")
        ipc.wait_for("window_geometry_settled", window_id=wid)
        box = ipc.get_window_debug(wid)["client_box"]
        x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
        ipc.move_cursor(x, y)
        assert ipc.hit_test(x, y)["window_id"] == wid
        denied(lambda: pinch(ipc, "begin"), "Unavailable")
        assert not ipc.get_input_state()["has_active_sequence"]
        # A refused physical begin must also leave the shared slot free.
        proc.inject_input("P", 2, 0)
        proc.inject_input("Q", 0, 0)
        proc.inject_input("p", x + 1, y)
        wait_for(lambda: ipc.get_input_state()["pointer_x"] == x + 1, "missing pointer barrier")
        assert not ipc.get_input_state()["has_active_sequence"]
        # Native three-finger navigation can start over ordinary windows.
        before = ipc.query("get_camera")
        swipe(ipc, "begin")
        swipe(ipc, "update", dx=-20)
        assert ipc.query("get_camera")["x"] > before["x"]
        swipe(ipc, "end", cancelled=True)
        assert ipc.query("get_camera") == before
    finally:
        stop_process(client)
    wait_for(lambda: not ipc.get_windows(), "client still mapped")


def check_config(ipc, tmp):
    head = ipc.get_outputs()[0]
    ipc.move_cursor(head["logical_width"] // 2, head["logical_height"] // 2)
    config = tmp / "rediwm-config.toml"
    original = config.read_text()
    pinch(ipc, "begin")
    config.write_text(original.replace("[input]", "[input]\ncanvas_pinch_zoom = false\ncanvas_three_finger_pan = false"))
    ipc.reload_config()
    denied(lambda: pinch(ipc, "end"), "NoActiveGesture")
    denied(lambda: pinch(ipc, "begin"), "Unavailable")
    denied(lambda: swipe(ipc, "begin"), "Unavailable")
    config.write_text(original)
    ipc.reload_config()
    swipe(ipc, "begin")
    config.write_text(original.replace("automation = true", "automation = false"))
    ipc.reload_config()
    assert not {"swipe", "pinch"} & set(ipc.get_capabilities())
    denied(lambda: swipe(ipc, "update", dx=10), "Unavailable")
    config.write_text(original)
    ipc.reload_config()
    denied(lambda: swipe(ipc, "end"), "NoActiveGesture")


def check_scrolling(ipc, proc, tmp, env):
    heads = {head["name"]: head for head in ipc.get_outputs()}
    assert "pinch" not in ipc.get_capabilities() and "swipe" in ipc.get_capabilities()
    build_client(tmp)
    clients = []

    def views():
        workspace = next(w for w in ipc.get_workspaces() if w["is_focused"])
        return {strip["output"]: strip["view"] for strip in workspace["output_strips"]}

    def position(wid, axis):
        return next(w[axis] for w in ipc.get_windows() if w["id"] == wid)

    try:
        # Populate both strips with real windows wider than the viewport in total.
        first = {}
        for output in heads:
            for i in range(3):
                name = f"strip-{output}-{i}"
                clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                env=env, stdout=subprocess.DEVNULL))
                ipc.wait_for("window_mapped", app_id=name)
                wid = next(w["id"] for w in ipc.get_windows() if w["app_id"] == name)
                ipc.wait_for("window_geometry_settled", window_id=wid)
                if output == "NATIVE-2":
                    ipc.action("move_window_to", {"id": wid, "output": output})
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                first.setdefault(output, wid)
        for output, axis in (("NATIVE-1", "x"), ("NATIVE-2", "y")):
            head, wid = heads[output], first[output]
            ipc.focus_window(wid)
            ipc.wait_for("window_focused", window_id=wid)
            wait_for(lambda: views()[output] == 0, "leading column not revealed")
            ipc.wait_for("window_geometry_settled", window_id=wid)
            ipc.move_cursor(head["logical_width"] // 2, head["logical_height"] // 2, output)
            before, origin = views(), position(wid, axis)
            for cancel in (True, False):
                swipe(ipc, "begin")
                swipe(ipc, "update", **{"d" + axis: -50})
                wait_for(lambda: views()[output] > 0 and position(wid, axis) < origin, "strip did not move")
                moved = views()
                assert moved == {**before, output: moved[output]}, (before, moved)
                swipe(ipc, "end", cancelled=cancel)
                if cancel:
                    wait_for(lambda: views() == before and position(wid, axis) == origin, "strip did not restore")
                else:
                    assert views() == moved
        swipe(ipc, "begin")
        ipc.action("switch_workspace", {"workspace": 2})
        ipc.action("switch_workspace", {"workspace": 1})
        denied(lambda: swipe(ipc, "end"), "NoActiveGesture")
        swipe(ipc, "begin")
        proc.fixture_monitor.sendall(b"1")
        wait_for(lambda: sum(h["enabled"] for h in ipc.get_outputs()) == 1, "second head not removed")
        denied(lambda: swipe(ipc, "update", dy=-100), "NoActiveGesture")
    finally:
        for client in clients:
            stop_process(client)


def run(automation, scrolling=False):
    with tempfile.TemporaryDirectory(prefix="clint-gesture-") as directory:
        tmp = Path(directory)
        config = ('[compositor]\nxwayland = false\ndesktop_mode = "canvas"\ncamera_zoom_min = 0.25\n'
                  '[input]\npan_speed = 3.0\n')
        if scrolling:
            config = ('[compositor]\nxwayland = false\ndesktop_mode = "scrolling"\n'
                      'scroll_column_width = 0.5\nscroll_center = "never"\n'
                      '[[outputs]]\nname = "NATIVE-1"\nscroll_direction = "horizontal"\n'
                      '[[outputs]]\nname = "NATIVE-2"\nscale = 1.25\nscroll_direction = "vertical"\n')
        proc, log = spawn_compositor(tmp, renderer="pixman", outputs="2" if scrolling else "1", config_content=config,
                                     env_extra={"REDIWM_IPC_AUTOMATION": str(int(automation))})
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                caps = set(ipc.get_capabilities())
                assert caps == {cmd["name"] for cmd in ipc.query("describe_ipc")["commands"]}
                assert ("hold" in caps) == automation
                if not automation:
                    denied(lambda: ipc.action("hold", {"phase": "begin"}), "Unsupported")
                    assert not {"pinch", "swipe"} & caps
                    denied(lambda: swipe(ipc, "begin"), "Unsupported")
                    denied(lambda: pinch(ipc, "begin"), "Unsupported")
                    return
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                denied(lambda: ipc.action("hold", {"phase": "update"}), "InvalidRequest")
                denied(lambda: ipc.action("hold", {"phase": "begin", "fingers": 0}), "InvalidRequest")
                with IPCClient(tmp) as other:
                    other.action("hold", {"phase": "begin", "fingers": 3})
                    assert ipc.get_input_state()["has_active_sequence"]
                    denied(lambda: ipc.action("hold", {"phase": "end"}), "Busy")
                    denied(lambda: swipe(ipc, "begin"), "Busy")
                    other.action("hold", {"phase": "end", "cancelled": True})
                    assert not ipc.get_input_state()["has_active_sequence"]
                    other.action("hold", {"phase": "begin"})
                wait_for(lambda: not ipc.get_input_state()["has_active_sequence"], "abandoned hold")
                if scrolling:
                    check_scrolling(ipc, proc, tmp, env)
                else:
                    assert {"pinch", "swipe"} <= caps, caps
                    check_hold_delivery(ipc, tmp, env)
                    check_canvas(ipc, proc, tmp, env)
                    check_ownership(ipc, proc, tmp, env)
                    check_config(ipc, tmp)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace")[-3000:])
            raise
        finally:
            stop_process(proc)
            log.close()
        assert proc.returncode == 0, proc.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run(False)
    run(True)
    run(True, scrolling=True)
    print("PASS: private native IPC gestures")
