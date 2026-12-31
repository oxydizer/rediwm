"""Clint's live inspection and guarded fixture keyboard/widget IPC."""
import os
import sys
from pathlib import Path
import subprocess
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wayland_display_name
from desktop_zoom import build_client, wait_for
from layer_lifecycle import build_layer_client


def denied(op, expected):
    try:
        op()
    except IPCError as error:
        assert expected in str(error), error
    else:
        raise AssertionError(f"unexpected success, expected {expected}")


def run(automation):
    with tempfile.TemporaryDirectory(prefix="clint-inspection-") as directory:
        tmp = Path(directory)
        config = '[compositor]\nxwayland = false\n[ipc]\nautomation = ' + str(automation).lower() + '\n'
        proc, log = spawn_compositor(tmp, renderer="pixman", config_content=config, env_extra={"REDIWM_IPC_AUTOMATION": str(int(automation))})
        client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                caps = set(ipc.get_capabilities())
                assert {"get_input_state", "hit_test", "get_widget_tree", "list_panels", "get_scene_tree", "get_layer_surfaces"} <= caps
                actions = {"key_press", "type_text", "click_widget", "hover_widget", "scroll", "drag"}
                assert (actions <= caps) if automation else not (actions & caps)
                tree = ipc.get_scene_tree(0)
                assert len(tree["nodes"]) == 1 and tree["nodes"][0]["role"] == "root"
                full = ipc.get_scene_tree(8)
                assert full["total_nodes"] == tree["total_nodes"] and len(full["nodes"]) >= len(tree["nodes"])
                assert ipc.hit_test(640, 360)["target_type"] == "desktop"
                assert not ipc.get_layer_surfaces()
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                layer = subprocess.Popen([str(build_layer_client(tmp)), "5"], env=env, stdin=subprocess.PIPE, text=True)
                try:
                    row = wait_for(lambda: next((s for s in ipc.get_layer_surfaces() if s["mapped"]), None), "native layer map")
                    assert row["namespace"] == "rediwm-test-layer" and row["layer"] == "top"
                    assert row["exclusive_zone"] == 40 and row["output"] == "NATIVE-1"
                    b = row["box"]
                    assert ipc.hit_test(b["x"] + b["width"] // 2, b["y"] + b["height"] // 2)["target_type"] == "layer"
                finally:
                    stop_process(layer)
                wait_for(lambda: not ipc.get_layer_surfaces(), "layer role retired")
                assert ipc.hit_test(-1, 360)["target_type"] == "none"
                denied(lambda: ipc.hit_test(1, 1, "missing"), "UnknownOutput")
                widget = next(w for w in ipc.get_widget_tree("taskbar")["widgets"] if w["path"] == "taskbar/start")
                box = widget["global_box"]
                x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
                assert ipc.hit_test(x, y)["widget"] == "start_button"
                assert any(row["open"] and row["name"] == "taskbar" for row in ipc.list_panels()["panels"])
                denied(lambda: ipc.get_widget_tree("invented"), "Unsupported")
                if not automation:
                    denied(lambda: ipc.key_press("Return"), "Unsupported")
                    denied(lambda: ipc.click_widget("taskbar/start"), "Unsupported")
                    return
                result = ipc.hover_widget("taskbar/start")
                assert result["point"] == {"x": x, "y": y}
                info = ipc.get_input_state()
                assert (info["pointer_x"], info["pointer_y"]) == (x, y)
                denied(lambda: ipc.hover_widget("taskbar/not-real"), "UnknownWidget")
                ipc.click_widget("taskbar/start")
                ipc.wait_for("menu_opened")
                ipc.wait_for_panel_settled("start_menu")
                assert any(p["name"] == "start_menu" and p["open"] for p in ipc.list_panels()["panels"])
                ipc.key_press("Escape")
                ipc.wait_for("menu_closed")
                build_client(tmp)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                with (tmp / "client.log").open("w") as output:
                    client = subprocess.Popen([str(tmp / "client"), "--app-id", "inspect", "--title", "inspect"], env=env, stdout=output, stderr=output)
                    ipc.wait_for("window_mapped", app_id="inspect")
                    win = next(w for w in ipc.get_windows() if w["app_id"] == "inspect")
                    ipc.focus_window(win["id"])
                    ipc.wait_for("window_focused", window_id=win["id"])
                    ipc.key_press("Return")
                    box = ipc.get_window_debug(win["id"])["client_box"]
                    px = box["x"] + box["width"] // 2
                    py = box["y"] + box["height"] // 2
                    assert ipc.hit_test(px, py)["window_id"] == win["id"]
                    ipc.move_cursor(px, py, "NATIVE-1")
                    ipc.scroll(0, 18)
                    ipc.action("drag", {"from_x": px, "from_y": py, "to_x": px + 10, "to_y": py + 10, "output": "NATIVE-1"})
                    wait_for(lambda: "axis 18.000" in (tmp / "client.log").read_text() and "button 272 0" in (tmp / "client.log").read_text(), "scroll and drag client events absent")
                    ipc.action("scroll", {"dx": 0, "dy": 5, "finger": True})
                    ipc.action("scroll", {"dx": 0, "dy": 0, "finger": True})
                    wait_for(lambda: "axis 5.000" in (tmp / "client.log").read_text(), "finger scroll did not reach client")
                    ipc.type_text("aA!")
                    wait_for(lambda: "key 28 1" in (tmp / "client.log").read_text() and "key 42 1" in (tmp / "client.log").read_text() and "key 2 0" in (tmp / "client.log").read_text(), "Wayland keyboard events absent")
                    info = ipc.get_input_state()
                    assert info["keyboard_focused_window_id"] == win["id"]
                    assert info["held_keys"] == [] and not info["modifiers"]["shift"]
                    with IPCClient(tmp) as other:
                        ipc.key(42, True)
                        assert ipc.get_input_state()["modifiers"]["shift"]
                        try:
                            denied(lambda: other.type_text("a"), "Busy")
                        finally:
                            ipc.key(42, False)
                    denied(lambda: ipc.type_text("a字"), "UnsupportedCharacter")
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            if (tmp / "client.log").exists():
                print((tmp / "client.log").read_text(errors="replace"))
            raise
        finally:
            if client is not None:
                stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run(True)
    run(False)
    print("PASS: live Clint scene, widget, input inspection and private fixture automation")
