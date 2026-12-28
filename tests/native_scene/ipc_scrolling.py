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


def multihead_strips():
    capture = os.environ.get("REDIWM_SCROLL_TEST_CAPTURE") == "1"
    with tempfile.TemporaryDirectory(prefix="clint-scroll-multi-") as directory:
        tmp = Path(directory)
        config = ('[compositor]\nxwayland = false\ndesktop_mode = "scrolling"\n'
                  'scroll_column_width = 0.5\nscroll_center = "never"\n'
                  '[[outputs]]\nname = "NATIVE-1"\nscroll_direction = "horizontal"\n'
                  '[[outputs]]\nname = "NATIVE-2"\nscale = 1.25\nscroll_direction = "vertical"\n'
                  '[keybinds.workspace]\n"F8" = "focus_right"\n')
        proc, log = spawn_compositor(tmp, renderer="pixman", outputs="2", config_content=config,
                                     env_extra={"REDIWM_IPC_AUTOMATION": "1" if capture else "0"})
        clients = []
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=20) as ipc:
                def add(name):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                    env=dict(env, REDIWM_TEST_FILL="ffb837ed" if name.startswith("left-") else "ff39c481", REDIWM_TEST_NO_CHILD="1"), stdout=subprocess.DEVNULL))
                    ipc.wait_for("window_mapped", app_id=name)
                    wid = next(w["id"] for w in ipc.get_windows() if w["app_id"] == name)
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                    return wid
                def current():
                    return next(w for w in ipc.get_workspaces() if w["is_focused"])
                def strips():
                    return {s["output"]:s for s in current().get("output_strips", [])}
                def ids(output):
                    return [m["id"] for col in strips()[output]["columns"] for m in col["members"]]
                def rows():
                    return {w["id"]:w for w in ipc.get_windows()}
                def focus(wid):
                    ipc.focus_window(wid)
                    ipc.wait_for("window_focused", window_id=wid)
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                heads = {head["name"]:head for head in ipc.get_outputs()}
                first, second = heads["NATIVE-1"], heads["NATIVE-2"]
                assert first["logical_width"] != second["logical_width"], heads
                assert current()["layout"] == "scrolling"
                assert strips()["NATIVE-1"]["direction"] == "horizontal"
                assert strips()["NATIVE-2"]["direction"] == "vertical"
                left = [add(f"left-{i}") for i in range(4)]
                right = [add(f"right-{i}") for i in range(3)]
                first_flip = len(proc.fixture_displays.events)
                for wid in right:
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                    ipc.action("move_window_to", {"id":wid,"output":"NATIVE-2"})
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                wait_for(lambda: ids("NATIVE-1") == left and ids("NATIVE-2") == right, "ownership transfer failed")
                wait_for(lambda: {n // 10 for event,n in proc.fixture_displays.events[first_flip:] if event=="queued"} == {0,1}, "both heads did not request fresh page flips")
                def pixel(head, point, label):
                    from PIL import Image
                    path = tmp / (label + ".png")
                    ipc.screenshot(str(path), output=head["name"])
                    with Image.open(path) as img:
                        x = round((point[0]-head["x"])*img.width/head["logical_width"])
                        y = round((point[1]-head["y"])*img.height/head["logical_height"])
                        return img.convert("RGB").getpixel((x,y))
                def check_pixel(wid, head, color, label):
                    box=rows()[wid]
                    x=(max(box["x"],head["x"])+min(box["x"]+box["width"],head["x"]+head["logical_width"]))//2
                    y=(max(box["y"],head["y"])+min(box["y"]+box["height"],head["y"]+head["logical_height"]))//2
                    observed=pixel(head,(x,y),label)
                    assert all(abs(a-b)<8 for a,b in zip(observed,color)), (observed,color,box,head)
                if capture:
                    focus(left[0])
                    check_pixel(left[0],first,(184,55,237),"left-after-transfer")
                    focus(right[-1])
                    check_pixel(right[-1],second,(57,196,129),"right-after-transfer")

                focus(left[0])
                wait_for(lambda: strips()["NATIVE-1"]["view"] == 0, "first strip did not reveal leading tile")
                trailing = rows()[left[-1]]
                assert trailing["x"] >= first["x"] + first["logical_width"], trailing
                assert ipc.get_window_debug(left[-1])["outputs"] == []
                # An offscreen left tile physically overlaps the right display,
                # but must not win its hit test or send wl_output.enter there.
                point_x = max(second["x"] + 5, trailing["x"] + 5)
                point_y = max(second["y"] + 5, trailing["y"] + 5)
                assert point_x < second["x"]+second["logical_width"], (point_x,second,trailing)
                hit = ipc.hit_test(point_x,point_y)
                assert hit.get("window_id") != left[-1], hit
                if capture:
                    observed = pixel(second,(point_x,point_y),"no-left-overflow")
                    assert observed != (184,55,237), observed
                # Real three-finger events from the interposed touchpad.
                proc.inject_input("a",2,0)
                def point(head):
                    proc.inject_input("p",head["x"]+head["logical_width"]//2,head["y"]+head["logical_height"]//2)
                right_start = strips()["NATIVE-2"]["view"]
                x_before = rows()[left[0]]["x"]
                point(first)
                proc.inject_input("G",3,0)
                proc.inject_input("g",-150,0)
                wait_for(lambda: strips()["NATIVE-1"]["view"] > 0 and rows()[left[0]]["x"] < x_before,"real swipe didn't move strip")
                swipe_view = strips()["NATIVE-1"]["view"]
                point(second)
                proc.inject_input("g",-100,0)
                wait_for(lambda: strips()["NATIVE-1"]["view"] > swipe_view,"gesture lost starting monitor")
                assert strips()["NATIVE-2"]["view"] == right_start
                proc.inject_input("E",1,0)
                wait_for(lambda: strips()["NATIVE-1"]["view"] == 0 and rows()[left[0]]["x"] == x_before,"canceled swipe did not restore")
                point(first)
                proc.inject_input("G",3,0)
                proc.inject_input("g",-150,0)
                proc.inject_input("E",0,0)
                wait_for(lambda: strips()["NATIVE-1"]["view"] > 0,"completed swipe reverted")
                left_view = strips()["NATIVE-1"]["view"]
                focus(right[0])
                point(second)
                proc.inject_input("G",3,0)
                proc.inject_input("g",0,-150)
                proc.inject_input("E",0,0)
                wait_for(lambda: strips()["NATIVE-2"]["view"] > 0,"vertical swipe did not scroll")
                assert strips()["NATIVE-1"]["view"] == left_view
                focus(left[0])
                wait_for(lambda: strips()["NATIVE-1"]["view"] == 0, "explicit focus did not resume auto-reveal")
                right_saved = strips()["NATIVE-2"]["view"]
                focus(left[-1])
                assert strips()["NATIVE-1"]["view"] > 0
                assert strips()["NATIVE-2"]["view"] == right_saved
                right_before = strips()["NATIVE-1"]["view"]
                focus(right[0])
                assert strips()["NATIVE-1"]["view"] == right_before
                focus(right[-1])
                assert strips()["NATIVE-2"]["view"] > 0
                assert strips()["NATIVE-1"]["view"] == right_before
                focus(left[-1])
                proc.inject_input("k",66,1)
                proc.inject_input("k",66,0)
                wait_for(lambda: any(w["is_focused"] and w["id"] in right for w in rows().values()), "keyboard did not cross output at strip boundary")
                # Workspace state is synchronized globally, but each numbered
                # workspace has a separate strip per output.
                retained = {key:ids(key) for key in strips()}
                ipc.action("switch_workspace", {"workspace":2})
                fresh = add("workspace-two")
                assert set(sum([ids(key) for key in strips()],[])) == {fresh}
                ipc.action("switch_workspace", {"workspace":1})
                wait_for(lambda: {key:ids(key) for key in strips()} == retained,"workspace strips not retained")
                # Hotplug the second connector through the private monitor.
                point(second)
                proc.inject_input("G",3,0)
                proc.inject_input("g",0,-50)
                proc.fixture_monitor.sendall(b"1")
                wait_for(lambda: len([h for h in ipc.get_outputs() if h["enabled"]]) == 1, "second connector not removed")
                assert current()["layout"] == "scrolling"
                wait_for(lambda: {m["id"] for col in current()["columns"] for m in col["members"]} == set(left+right), "removed head windows orphaned")
                view_after_remove = current()["view"]
                proc.inject_input("g",-500,0)
                proc.inject_input("E",0,0)
                x,y=first["x"]+20,first["y"]+20
                proc.inject_input("p",x,y)
                wait_for(lambda: abs(ipc.get_input_state()["pointer_x"]-x)<2
                         and abs(ipc.get_input_state()["pointer_y"]-y)<2,"post-removal event barrier")
                assert current()["view"] == view_after_remove,"stale swipe affected remaining monitor"
                wait_for(lambda: {m["id"] for col in current()["columns"] for m in col["members"]} == set(left+right), "removed head windows orphaned")
                proc.fixture_monitor.sendall(b"2")
                wait_for(lambda: len([h for h in ipc.get_outputs() if h["enabled"]]) == 2, "second connector not restored")
                wait_for(lambda: set(sum([ids(key) for key in strips()],[])) == set(left+right), "windows disappeared on reconnect")
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace")[-6000:])
            raise
        finally:
            for peer in clients:
                stop_process(peer)
            stop_process(proc)
            log.close()
        assert proc.returncode == 0, proc.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run("horizontal")
    run("vertical")
    multihead_strips()
