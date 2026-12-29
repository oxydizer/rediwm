#!/usr/bin/env python3
"""Classic's tab group scenarios (`tests/tab_groups.py`) on Clint, and cases of Clint's own.

Run with the environment of the other Clint IPC suites (`ipc_suite.py`). Names
of scenarios may be given; the default is all of them.
"""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import tab_groups as classic  # noqa: E402
from desktop_zoom import build_client, wait_for  # noqa: E402
from ipc_client import IPCClient, IPCError  # noqa: E402
from PIL import Image, ImageChops  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WALLPAPER = (42, 83, 129)


def widgets(ipc, wid):
    return ipc.get_widget_tree(f"window/{wid}")["widgets"]


def center(box):
    return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2


class ClintClient(IPCClient):
    """What Classic's scenarios ask of the IPC, where Clint has no such action."""

    def wait_for_frame(self, *args, **kwargs):
        # Clint shows no frame while nothing changes.
        del args, kwargs
        time.sleep(0.15)

    def click_widget(self, path, button=None, at=None):
        del button, at
        root = "/".join(path.split("/")[:2])
        self.click_at(*center(next(w for w in self.get_widget_tree(root)["widgets"] if w["path"] == path)["global_box"]))

    def action(self, name, *args, **kwargs):
        if name != "undo":
            try:
                return super().action(name, *args, **kwargs)
            except IPCError as error:
                # Clint lets go of an injected key or button itself when the focus moves.
                params = args[0] if args else {}
                if params.get("pressed") is False and str(error) in ("KeyNotHeld", "ButtonNotHeld"):
                    return None
                raise
        # Clint undoes no focus change. The only use here is to switch a tab back.
        shown = next(w for w in self.get_windows() if w.get("tab_group_front") == w["id"])
        hidden = next(w for w in self.get_windows() if w["is_minimized"] and w.get("tab_group_front") == shown["id"])
        return super().action("restore_window", {"id": hidden["id"]})


def lifecycle(ipc, window, start, chips, settled, tmp, process, clients):
    """Applications that die, unknown windows, workspaces, keys and hit boxes at a fractional scale."""
    del chips, process
    for workspace in (1, 2):
        ipc.action("set_workspace_layout", {"workspace": workspace, "layout": "floating"})
    names = ("tabs.one", "tabs.two", "tabs.three")
    one, two, three = (start(names[0], strip="Alpha Beta"), start(names[1], strip="Gamma"), start(names[2], strip="Delta"))
    for wid in (two, three):
        ipc.action("tab_group_join", {"id": wid, "into": one})
    ipc.focus_window(one)
    # A tab behind the front has no place of its own to change.
    before = ipc.get_windows()
    for name, params in (("move_window_to", {"x": 5, "y": 5}), ("set_window_size", {"width": 500, "height": 300}), ("minimize_window", {}),
                         ("maximize_window", {}), ("fullscreen_window", {}), ("move_to_workspace", {"workspace": 2})):
        try:
            ipc.action(name, {"id": two, **params})
        except IPCError as error:
            assert str(error) == "WindowNotVisible", (name, error)
        else:
            raise AssertionError(f"{name} acted on a hidden tab")
    assert ipc.get_windows() == before
    ipc.action("set_window_size", {"id": one, "width": 900, "height": 400})
    settled()

    def tab(front, label):
        return next(w["global_box"] for w in widgets(ipc, front)
                    if w["name"].startswith("tab/") and not w["name"].endswith("/close") and w.get("label") == label)

    def front():
        shown = [w for w in ipc.get_windows() if not w["is_minimized"]]
        assert len(shown) == 1, shown
        return shown[0]["app_id"]

    def frame(name):
        return ipc.get_window_debug(window(name)["id"])["chrome_box"]

    # Every tab is hit where it is drawn, left edge to right edge.
    place = frame("tabs.one")
    for label, name in (("Gamma", "tabs.two"), ("Delta", "tabs.three"), ("Beta", "tabs.one")):
        box = tab(window(front())["id"], label)
        assert place["x"] <= box["x"] and box["x"] + box["width"] <= place["x"] + place["width"], (place, box)
        ipc.click_at(box["x"] + 3, box["y"] + box["height"] // 2)
        wait_for(lambda: front() == name and window(name)["is_focused"], f"{label} did not select {name}")
        settled()
        assert frame(name) == place, (name, frame(name), place)

    # Ctrl+Tab goes on into the next application's tabs, for those that ask for the key.
    clients["tabs.two"].stdin.write("cycle-shortcut\n")
    clients["tabs.two"].stdin.flush()
    wait_for(lambda: "ack cycle-shortcut\n" in (tmp / "tabs.two.log").read_text(), "the key was not asked for")
    ipc.focus_window(two)
    settled()
    control, shift, tab_key = 29, 42, 15
    for held, name in (((control,), "tabs.three"), ((control, shift), "tabs.one")):
        ipc.focus_window(two)
        wait_for(lambda: front() == "tabs.two" and window("tabs.two")["is_focused"], "the middle application was not shown")
        settled()
        for key in held:
            ipc.key(key, True)
        ipc.key_down_up(tab_key)
        for key in reversed(held):
            ipc.key(key, False)
        wait_for(lambda: front() == name and window(name)["is_focused"], f"Ctrl+Tab did not lead to {name}")
        settled()

    # A window that does not exist changes nothing.
    for params in ({"id": 999999, "into": one}, {"id": two, "into": 999999}):
        try:
            ipc.action("tab_group_join", params)
        except IPCError:
            pass
        else:
            raise AssertionError(f"an unknown window joined: {params}")
    assert front() == "tabs.one" and window("tabs.two")["tab_group_front"] == one

    # The group is on its front's workspace, and a hidden member follows it.
    ipc.action("move_to_workspace", {"id": one, "workspace": 2})
    ipc.action("switch_workspace", {"workspace": 2})
    settled()
    ipc.action("focus_window", {"id": two})
    wait_for(lambda: window("tabs.two")["is_focused"], "the hidden member was not shown")
    assert window("tabs.two")["workspace_id"] == 2 and front() == "tabs.two"
    assert window("tabs.one")["is_minimized"]

    # A hidden application dies: its tab goes, and the front stays.
    clients["tabs.three"].send_signal(signal.SIGKILL)
    wait_for(lambda: not window("tabs.three"), "the dead window is still listed")
    assert front() == "tabs.two" and window("tabs.two")["is_focused"]
    assert {w["label"] for w in widgets(ipc, two) if w["name"].startswith("tab/") and not w["name"].endswith("/close")} == {
        "Alpha", "Beta", "Gamma"}

    # The front's application dies: the last member is an ordinary window in its place.
    settled()
    place = frame("tabs.two")
    clients["tabs.two"].send_signal(signal.SIGKILL)
    wait_for(lambda: not window("tabs.two"), "the dead front is still listed")
    wait_for(lambda: front() == "tabs.one" and window("tabs.one")["is_focused"], "nothing took the dead front's place")
    settled()
    assert window("tabs.one").get("tab_group_front") is None and window("tabs.one")["workspace_id"] == 2
    left = frame("tabs.one")
    assert (left["x"], left["y"]) == (place["x"], place["y"]), (left, place)
    print("PASS: tab groups on Clint: hit boxes at a fractional scale, unknown windows, workspaces, and members that die")


def dragging(ipc, window, start, chips, settled, tmp, process, clients):
    """The dragged-out tab under the pointer, a window over a strip, and a file resting on a tab, which opens it."""
    del chips, process
    front, behind = start("tabs.front", strip="Alpha Beta"), start("tabs.behind", strip="Gamma")
    ipc.action("tab_group_join", {"id": behind, "into": front})
    ipc.focus_window(front)
    ipc.action("set_window_size", {"id": front, "width": 700, "height": 300})
    ipc.action("move_window_to", {"id": front, "x": 60, "y": 100})
    settled()

    def tab(label):
        return center(next(w["global_box"] for w in widgets(ipc, front)
                           if w["name"].startswith("tab/") and w.get("label") == label))

    def picture(name):
        path = tmp / f"{name}.png"
        ipc.screenshot(path=str(path))
        with Image.open(path) as image:
            return image.convert("RGB")

    away = 900, 600
    tile = (away[0] - 24, away[1] - 17, away[0] + 176, away[1] + 17)
    before = picture("before").crop(tile)
    x, y = tab("Beta")
    ipc.move_cursor(x, y)
    ipc.pointer_button(0x110, True)
    ipc.move_cursor(x + 40, y)
    ipc.move_cursor(x + 40, y + 120)
    ipc.move_cursor(*away)
    ipc.wait_for_frame()
    during = picture("during").crop(tile)
    assert ImageChops.difference(before, during).getbbox() == (0, 0, 200, 34), "no tab under the pointer"
    ipc.move_cursor(x, y)
    ipc.wait_for_frame()
    ipc.pointer_button(0x110, False)
    ipc.move_cursor(*away)
    ipc.wait_for_frame()
    assert ImageChops.difference(before, picture("after").crop(tile)).getbbox() is None, "the dragged tab was left behind"

    # A window moved over the strip fades, so the marker under it shows, and is itself again elsewhere.
    ipc.action("tab_group_leave", {"id": behind})
    settled()
    ipc.action("move_window_to", {"id": behind, "x": 300, "y": 420})
    settled()
    box = ipc.get_window_debug(behind)["chrome_box"]
    grip = box["x"] + box["width"] - 130, box["y"] + 20
    solid = picture("solid").getpixel((box["x"] + 60, box["y"] + 100))
    ipc.move_cursor(*grip)
    ipc.pointer_button(0x110, True)
    ipc.move_cursor(grip[0], grip[1] - 40)
    over = tab("Beta")
    ipc.move_cursor(*over)
    ipc.wait_for_frame()
    # Left of the other window it lies over the wallpaper alone.
    beside = 20, over[1] - grip[1] + box["y"] + 100
    blend = [round(0.45 * window_color + 0.55 * wall) for window_color, wall in zip(solid, WALLPAPER)]
    shown = picture("faded").getpixel(beside)
    assert all(abs(got - want) <= 2 for got, want in zip(shown, blend)), (shown, blend)
    ipc.move_cursor(*grip)
    ipc.wait_for_frame()
    assert picture("restored").getpixel((box["x"] + 60, box["y"] + 100)) == solid, "the moved window stayed faded"
    ipc.pointer_button(0x110, False)
    ipc.action("tab_group_join", {"id": behind, "into": front})
    settled()

    # A file dragged from another application over the strip.
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=classic.find_wayland_display_name(tmp),
               REDIWM_TEST_TRANSFER="file:///tmp/example\r\n")
    source = tmp / "transfer-client"
    build_client(tmp)
    subprocess.run(["cc", f"-I{tmp}", str(ROOT / "tests/desktop_transfer.c"), str(tmp / "xdg-shell-protocol.c"),
                    str(tmp / "xdg-decoration-protocol.c"), "-lwayland-client", "-o", str(source)], check=True)
    clients["transfer"] = subprocess.Popen([str(source)], env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    wait_for(lambda: window("rediwm.desktop-transfer"), "the drag source did not map")
    ipc.action("move_window_to", {"id": window("rediwm.desktop-transfer")["id"], "x": 800, "y": 300})
    settled()
    box = ipc.get_window_debug(window("rediwm.desktop-transfer")["id"])["chrome_box"]
    ipc.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
    ipc.pointer_button(0x110, True)
    ipc.wait_for_frame()
    ipc.move_cursor(*tab("Gamma"))
    time.sleep(0.3)
    assert window("tabs.behind")["is_minimized"], "a drag crossing the strip opened a tab"
    wait_for(lambda: not window("tabs.behind")["is_minimized"], "a file resting on a tab did not open it")
    assert window("tabs.front")["is_minimized"]
    ipc.pointer_button(0x110, False)
    print("PASS: a dragged tab follows the pointer, a window over a strip fades, and a file resting on a tab opens it")


SCENARIOS = {
    "canvas": ("", classic.canvas),
    "between": ("", classic.between_apps),
    "tiled": ('desktop_mode = "tiling"\nwindow_gap = 8\n', classic.tiled),
    "border": ('desktop_mode = "classic"\nwindow_controls = "border"\n', classic.border_close),
    "dragging": ("", dragging),
    "maximized": ("", classic.maximized_handoff),
    "lifecycle": ('desktop_mode = "tiling"\n[[outputs]]\nname = "NATIVE-1"\nscale = 1.5\n', lifecycle),
}


def main():
    classic.IPCClient = ClintClient
    with tempfile.TemporaryDirectory(prefix="rediwm-tab-groups-") as directory:
        wallpaper = Path(directory) / "wallpaper.png"
        Image.new("RGB", (16, 16), WALLPAPER).save(wallpaper)
        for name in sys.argv[1:] or SCENARIOS:
            config, scenario = SCENARIOS[name]
            classic.run_session("rediwm-tab-groups-", f'wallpaper = "{wallpaper}"\n{config}', scenario)


if __name__ == "__main__":
    main()
