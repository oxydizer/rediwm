"""Exercise the nested seat from the production headless touch fixture."""
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ipc_client import IPCClient, stop_process
import touch_mapping as mapping


def run(binary, hook, root):
    config = ('[compositor]\nxwayland = false\nother_app_chrome = "never"\n'
              '[animations]\nenabled = false\n')
    root.mkdir(mode=0o700)
    with ExitStack() as stack:
        fixture = mapping.Fixture(root, hook, config)
        stack.callback(fixture.close)
        ipc = stack.enter_context(IPCClient(root, timeout=15))
        ipc.wait_for("wallpaper_presented", timeout_ms=10000)
        parent, = [path.name for path in root.glob("wayland-*") if path.is_socket()]
        child = "native-touch"
        fixture.command(mapping.CONNECT, 0)
        (root / "Desktop").mkdir()
        env = dict(PATH=os.environ["PATH"], XDG_RUNTIME_DIR=str(root), HOME=str(root),
                   XDG_DATA_HOME=str(root / "data"), XDG_STATE_HOME=str(root / "state"),
                   XDG_CONFIG_HOME=str(root / "config"), XDG_CACHE_HOME=str(root / "cache"),
                   DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus", REDIWM_DESKTOP_BUILTINS="0")
        server = stack.enter_context(subprocess.Popen([binary, parent, child], env=env))
        stack.callback(stop_process, server)
        ipc.wait_for("window_mapped", app_id=binary.name)
        window, = [item for item in ipc.get_windows() if item["app_id"] == binary.name]
        identity = window["id"]
        ipc.wait_for("window_geometry_settled", window_id=identity)
        box = ipc.get_window_debug(identity)["client_box"]
        # The synthetic device is mapped to the live output containing the
        # nested window. Test relative coordinates in the fullscreen peer.
        x = box["x"] + box["width"] // 2
        y = box["y"] + box["height"] // 2
        name = ipc.query("hit_test", {"x": x, "y": y})["output"]
        output = mapping.output_boxes(ipc)[name]
        device = mapping.by_name(ipc, "Fixture Touchscreen A")["id"]
        ipc.action("set_touch_mapping", {"id": device, "output": name})
        fixture.wait_mapped(0, name)
        peer = mapping.TouchPeer(root, child)
        stack.callback(peer.close)
        peer.wait("touch-bound")
        peer.wait("ready")

        def touch(command, point, dx=0, dy=0):
            fixture.touch(command, 0, point, (x + dx - output["x"]) / output["logical_width"],
                          (y + dy - output["y"]) / output["logical_height"])

        def events(kind):
            return [line.split() for line in peer.text().splitlines() if line.startswith(kind)]

        def count(kind, total):
            mapping.wait(lambda: len(events(kind)) == total, f"expected {total} {kind} events")
            return events(kind)

        touch(mapping.DOWN, 1)
        touch(mapping.DOWN, 2, 20, 12)
        first, second = count("touch-down", 2)
        assert first[3] != second[3] and first[1] != second[1], (first, second)
        for event, dx, dy in ((first, 0, 0), (second, 20, 12)):
            assert abs(float(event[4]) - (x + dx - box["x"])) < 1, event
            assert abs(float(event[5]) - (y + dy - box["y"])) < 1, event
        touch(mapping.MOTION, 1, 16, 8)
        moved, = count("touch-motion", 1)
        assert moved[2] == first[3] and abs(float(moved[3]) - float(first[4]) - 16) < 1, moved
        touch(mapping.UP, 2)
        touch(mapping.UP, 1)
        assert [event[3] for event in count("touch-up", 2)] == [second[3], first[3]]
        peer.wait("touch-frame")
        touch(mapping.DOWN, 3)
        count("touch-down", 3)
        fixture.command(mapping.DISCONNECT, 0)
        peer.wait("touch-cancel")
        peer.wait("caps 3")
        fixture.command(mapping.CONNECT, 0)
        fixture.wait_mapped(0, name)
        mapping.wait(lambda: len(events("caps 7")) >= 2, "touch capability did not return")
        touch(mapping.DOWN, 4)
        touch(mapping.UP, 4)
        count("touch-up", 3)
        assert server.poll() is None
        print(f"{binary.parent.parent.name}: touch focus, two contacts, coordinates, cancel and reconnect passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        base = Path(directory)
        hook = mapping.build_hook(base)
        for index, name in enumerate(sys.argv[1:]):
            run(Path(name).resolve(), hook, base / str(index))
