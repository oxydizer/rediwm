"""Real Scrolling client geometry on isolated native simulated KMS."""
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib

from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from desktop_zoom import build_client, wait_for
from xwayland_support import wayland_display_name


def run(direction):
    with tempfile.TemporaryDirectory(prefix="clint-scroll-") as directory:
        tmp = Path(directory)
        config = ('[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                  'scroll_column_width = 0.5\nscroll_column_widths = [0.25, 0.5, 0.75]\nscroll_center = "never"\nwindow_gap = 12\n'
                  f'[[outputs]]\nname = "NATIVE-1"\nscroll_direction = "{direction}"\n'
                  '[keybinds]\n"F10" = "toggle_desktop_mode"\n'
                  '[keybinds.workspace]\n"F8" = "focus_right"\n"F9" = "focus_down"\n"F10" = "toggle_desktop_mode"\n')
        proc, log = spawn_compositor(tmp, renderer="pixman", outputs="1", config_content=config,
                                     env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        clients = []
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=20) as ipc:
                def add(name):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                    env=env))
                    ipc.wait_for("window_mapped", app_id=name)
                    return next(w["id"] for w in ipc.get_windows() if w["app_id"] == name)

                ids = [add(f"strip-{i}") for i in range(4)]

                def current():
                    return next(w for w in ipc.get_workspaces() if w["is_focused"])

                def rows():
                    return {w["id"]: w for w in ipc.get_windows()}

                def ordered():
                    return [member["id"] for col in current()["columns"] for member in col["members"]]

                def settled(wid):
                    assert ipc.wait_for("window_geometry_settled", window_id=wid)["condition"] == "window_geometry_settled"

                if direction == "horizontal":
                    def click_widget(path):
                        widget = wait_for(lambda: next((w for w in ipc.get_widget_tree("taskbar")["widgets"]
                                                        if w["path"] == path), None), f"missing native widget {path}")
                        box = widget["global_box"]
                        proc.inject_input("p", box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                        proc.inject_input("b", 0x110, 1)
                        proc.inject_input("b", 0x110, 0)
                    click_widget("taskbar/workspaces")
                    click_widget("taskbar/workspaces/scrolling")
                    wait_for(lambda: current()["layout"] == "scrolling", "workspace selector did not enter Scrolling")
                ipc.action("set_desktop_mode", {"mode": "scrolling", "persist": False})
                wait_for(lambda: current()["layout"] == "scrolling" and ordered() == ids,
                         "four real native columns not admitted")
                assert current()["direction"] == direction
                assert all(abs(col["width"] - 0.5) < 1e-6 for col in current()["columns"])
                assert ipc.query("get_settings_state")["temporary_mode"] == "scrolling"
                head = ipc.get_outputs()[0]
                axis, extent = (("x", "width") if direction == "horizontal" else ("y", "height"))
                head_start = head[axis]
                limit = head_start + head["logical_" + extent]

                ipc.focus_window(ids[0])
                ipc.wait_for("window_focused", window_id=ids[0])
                wait_for(lambda: current()["view"] == 0 and rows()[ids[0]][axis] >= head_start
                         and rows()[ids[-1]][axis] >= limit, "leading column not revealed / trailing column not offscreen")
                for wid in ids:
                    settled(wid)
                first = rows()
                assert all(first[wid]["placement"] == "automatic" for wid in ids), first
                assert all(abs(first[wid][extent] - first[ids[0]][extent]) <= 1 for wid in ids), first
                assert first[ids[-1]][axis] - first[ids[0]][axis] > head["logical_" + extent]

                # A real interposed libinput keyboard invokes native arrows;
                # the later columns cannot be hit through the visible screen.
                key = 66 if direction == "horizontal" else 67  # F8 / F9
                for wid in ids[1:]:
                    proc.inject_input("k", key, 1)
                    proc.inject_input("k", key, 0)
                    ipc.wait_for("window_focused", window_id=wid)
                wait_for(lambda: current()["view"] > 0 and rows()[ids[0]][axis] < head_start
                         and rows()[ids[-1]][axis] + rows()[ids[-1]][extent] <= limit,
                         "focusing the last column did not move actual clients")
                for wid in ids:
                    settled(wid)
                last = rows()
                assert all(last[wid][extent] == first[wid][extent] for wid in ids)
                assert all(last[wid][axis] < first[wid][axis] for wid in ids)

                # Shared column navigation/mutation on the actual direction.
                swap = "swap_left" if direction == "horizontal" else "swap_up"
                ipc.action("tiling_action", {"action": swap, "id": ids[-1]})
                wait_for(lambda: ordered() == [ids[0], ids[1], ids[3], ids[2]], "column move not reflected")
                resize = "resize_split_right" if direction == "horizontal" else "resize_split_down"
                old_size = rows()[ids[3]][extent]
                ipc.action("tiling_action", {"action": resize, "id": ids[3]})
                wait_for(lambda: rows()[ids[3]][extent] > old_size, "column width did not reach client geometry")
                settled(ids[3])
                ipc.action("tiling_action", {"action": "cycle_column_width", "id": ids[3]})
                wait_for(lambda: any(col["width"] == 0.75 and any(m["id"] == ids[3] for m in col["members"])
                                     for col in current()["columns"]), "configured column width preset did not cycle")
                ipc.action("tiling_action", {"action": "consume_right", "id": ids[3]})
                wait_for(lambda: len(current()["columns"]) == 3 and any(
                    {m["id"] for m in col["members"]} == {ids[2], ids[3]} for col in current()["columns"]),
                    "consume did not join the neighboring column")
                cross = "height" if direction == "horizontal" else "width"
                wait_for(lambda: rows()[ids[2]][cross] < first[ids[2]][cross]
                         and rows()[ids[3]][cross] < first[ids[3]][cross], "stacked column not reflected in client geometry")
                ipc.action("tiling_action", {"action": "consume_left", "id": ids[3]})
                wait_for(lambda: len(current()["columns"]) == 4, "expel did not create its own column")

                ipc.action("tiling_action", {"action": "toggle_floating", "id": ids[3]})
                wait_for(lambda: rows()[ids[3]]["placement"] == "floating" and ids[3] not in ordered(),
                         "floating window still occupies strip")
                ipc.action("tiling_action", {"action": "toggle_floating", "id": ids[3]})
                wait_for(lambda: rows()[ids[3]]["placement"] == "automatic" and ids[3] in ordered(),
                         "floating window did not rejoin strip")

                ipc.action("set_workspace_layout", {"workspace": 1, "layout": "floating"})
                wait_for(lambda: current()["layout"] == "floating"
                         and all(rows()[wid]["placement"] == "floating" for wid in ids), "per-workspace float did not restore windows")
                ipc.action("set_workspace_layout", {"workspace": 1, "layout": "default"})
                wait_for(lambda: current()["layout"] == "scrolling" and len(ordered()) == 4,
                         "workspace did not return to scrolling")

                retained = ordered()
                ipc.action("switch_workspace", {"workspace": 2})
                fifth = add("strip-private")
                wait_for(lambda: current()["id"] == 2 and ordered() == [fifth],
                         "workspace 2 has wrong strip membership")
                ipc.action("switch_workspace", {"workspace": 1})
                wait_for(lambda: current()["id"] == 1 and ordered() == retained,
                         "workspace 1 strip order lost")

                proc.inject_input("k", 68, 1)  # F10 mapped to toggle desktop mode
                proc.inject_input("k", 68, 0)
                wait_for(lambda: current()["layout"] == "floating"
                         and all(rows()[wid]["placement"] == "floating" for wid in ids),
                         "leaving scrolling did not restore floating placement")
                assert ipc.query("get_settings_state")["workspaces"]["last_tiled"] == "scrolling"
                proc.inject_input("k", 68, 1)
                proc.inject_input("k", 68, 0)
                wait_for(lambda: current()["layout"] == "scrolling", "mode toggle forgot Scrolling")
                ipc.action("set_desktop_mode", {"mode": "scrolling"})
                wait_for(lambda: current()["layout"] == "scrolling", "persistent mode not live")
                saved = tomllib.loads((tmp / "rediwm-config.toml").read_text())
                assert saved["compositor"]["desktop_mode"] == "scrolling"
                assert ipc.query("get_settings_state").get("temporary_mode") is None
                # Classic distinguishes the Canvas camera from workspace view.
                assert ipc.action("get_camera")["x"] == 0
                assert ipc.action("get_camera")["max_x"] == 0
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(proc)
            log.close()
        assert proc.returncode == 0, proc.returncode


def multihead_boundary():
    with tempfile.TemporaryDirectory(prefix="clint-scroll-multi-") as directory:
        tmp = Path(directory)
        proc, log = spawn_compositor(tmp, renderer="pixman", outputs="2",
                                     config_content='[compositor]\nxwayland = false\ndesktop_mode = "scrolling"\n',
                                     env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                assert len(ipc.get_outputs()) == 2
                assert ipc.query("get_settings_state")["temporary_mode"] == "tiling"
                assert next(w for w in ipc.get_workspaces() if w["is_focused"])["layout"] == "split"
                for persist in (True, False):
                    try:
                        ipc.action("set_desktop_mode", {"mode": "scrolling", "persist": persist})
                    except IPCError as error:
                        assert str(error) == "Unsupported", error
                    else:
                        raise AssertionError("unqualified two-output scrolling was accepted")
        finally:
            stop_process(proc)
            log.close()
        assert proc.returncode == 0, proc.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run("horizontal")
    run("vertical")
    multihead_boundary()
