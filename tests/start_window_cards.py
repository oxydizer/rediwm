#!/usr/bin/env python3
"""An opened app in Start and the launcher: which window comes first, how large
its picture is, and what its buttons do: close one window or all, float or tile
one, turn a split, and fetch the windows of other workspaces.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from PIL import Image

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parent / "native_scene")]
from desktop_zoom import build_client, wait_for  # noqa: E402
from ipc_client import IPCError  # noqa: E402
from scrolling import Session  # noqa: E402

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
COLOR = 0x2A, 0x90, 0x50
RIM, CAPTION = 6, 43


class Menu:
    """A session with an app of several windows, opened in Start."""

    def __init__(self, tmp, launcher, scale, compositor="", extra=""):
        self.launcher, self.where = launcher, f"{'launcher' if launcher else 'Start'} at {scale}"
        self.tmp, self.scale, self.ids = tmp, scale, []
        build_client(tmp)
        applications = tmp / "data/applications"
        applications.mkdir(parents=True)
        (applications / "start-cards.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Card Fixture\nStartupWMClass=start.cards\n"
            f"Exec={tmp / 'client'} --app-id start.cards\n")
        config = ("[ipc]\nautomation = true\n" if CLINT else "") + (
            f"[compositor]\nxwayland = false\n{compositor}[animations]\nenabled = false\n{extra}"
            f'[[outputs]]\nname = "{"NATIVE" if CLINT else "HEADLESS"}-1"\nscale = {scale}\n')
        self.session = Session(tmp, config, scale="1" if CLINT else str(scale),
                               env_extra={"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty")})
        self.ipc = self.session.ipc
        self.ipc.wait_for("catalog_published", timeout_ms=10000)

    def add(self, title=None):
        before = {w["id"] for w in self.ipc.get_windows()}
        title = title or f"Window {len(self.ids)}"
        self.session.clients[title] = subprocess.Popen(
            [str(self.tmp / "client"), "--app-id", "start.cards", "--title", title],
            env={**self.session.env, "REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff%02x%02x%02x" % COLOR},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.ids.append(wait_for(lambda: next((w["id"] for w in self.ipc.get_windows() if w["id"] not in before), None), "a window opens"))
        self.session.settled(self.ids[-1])

    def focus(self, i):
        self.ipc.focus_window(self.ids[i])
        wait_for(lambda: self.ipc.get_input_state()["keyboard_focused_window_id"] == self.ids[i], f"{i} has the focus")

    def window(self, i):
        return next(w for w in self.ipc.get_windows() if w["id"] == self.ids[i])

    def tree(self):
        return self.ipc.get_widget_tree("start_menu")["widgets"]

    def boxes(self):
        return {w.get("semantic_id") or w.get("name"): w["global_box"] for w in self.tree()}

    def texts(self):
        return [w["label"] for w in self.tree() if w.get("role") == "text" and w.get("label")]

    def click(self, name):
        box = wait_for(lambda: self.boxes().get(name), f"{self.where}: {name}")
        self.ipc.click_at(round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] / 2))

    def show(self):
        if self.launcher:
            self.ipc.key(125, True)
            self.ipc.key_down_up(57)
            self.ipc.key(125, False)
        else:
            self.ipc.open_start_menu()
        self.ipc.wait_for_panel_settled("start_menu")
        self.click("app_row_start-cards.desktop")

    def cards(self):
        """The windows in the order of their cards."""
        found = self.boxes()
        shown = [(found[f"drill_window_{w}"], self.ids.index(w)) for w in self.ids if f"drill_window_{w}" in found]
        return [i for _, i in sorted(shown, key=lambda item: (item[0]["y"], item[0]["x"]))]

    def actions(self):
        return {name.removeprefix("drill_action_") for name in self.boxes() if name and name.startswith("drill_action_") and name != "drill_action_hint"}

    def becomes(self, read, wanted, what):
        try:
            wait_for(lambda: read() == wanted, what)
        except AssertionError:
            raise AssertionError(f"{self.where}: {what}: {wanted}, not {read()}") from None

    def gone(self):
        wait_for(lambda: not self.ipc.get_windows(), f"{self.where}: every window is gone")
        wait_for(lambda: "app_row_start-cards.desktop" in self.boxes() and not self.cards(), f"{self.where}: back at the apps")


def filled(menu, i):
    """The picture has the card's height, or its width, inside the rim."""
    found = menu.boxes()
    card, view = found[f"drill_window_{menu.ids[i]}"], found["results"]
    path = menu.tmp / "shot.png"
    path.unlink(missing_ok=True)
    try:
        menu.ipc.screenshot(path=str(path))
    except IPCError:
        return False
    middle = card["x"] + card["width"] / 2
    end = min(card["y"] + card["height"] - CAPTION, view["y"] + view["height"]) - 3
    with Image.open(path) as image:
        image = image.convert("RGB")
        seen = [image.getpixel((round(middle * menu.scale), round(y * menu.scale))) for y in (card["y"] + RIM + 2, end)]
        # The caption lies on the picture.
        y = card["y"] + card["height"] - RIM - 3
        below = image.getpixel((round(middle * menu.scale), round(y * menu.scale))) if y < view["y"] + view["height"] - 2 else None
    near = [max(abs(a - b) for a, b in zip(pixel, COLOR)) <= 12 for pixel in seen]
    return all(near) and (below is None or (below[1] > below[0] and max(below) < 70))


def shows_and_closes(menu):
    """Used in the order 3, 0, 2; then 4 opens unasked, and 3 is minimized."""
    ipc, ids = menu.ipc, menu.ids
    for _ in range(4):
        menu.add()
    for i in (3, 0, 2):
        menu.focus(i)
    menu.add("Quiet")
    assert ipc.get_input_state()["keyboard_focused_window_id"] == ids[2], f"{menu.where}: it leaves the focus"
    ipc.action("minimize_window", {"id": ids[3]})
    menu.show()
    menu.becomes(menu.cards, [2, 4, 0, 1, 3], "the last one used is first, a minimized one last")
    menu.becomes(menu.actions, {"new_window", "close_all"}, "nothing to tile here")
    wait_for(lambda: filled(menu, 2), f"{menu.where}: the picture fills its card")
    menu.click(f"drill_window_{ids[2]}_close")
    menu.becomes(menu.cards, [4, 0, 1, 3], "one was closed")
    wait_for(lambda: ids[2] not in {w["id"] for w in ipc.get_windows()}, f"{menu.where}: its window is gone")
    assert {w["id"] for w in ipc.get_windows()} == {ids[i] for i in (0, 1, 3, 4)}, f"{menu.where}: only that window"
    menu.click("drill_action_close_all")
    menu.gone()


def arranges(menu):
    """Two tiles here and a window on another workspace."""
    ipc, ids = menu.ipc, menu.ids
    for _ in range(3):
        menu.add()
    ipc.action("move_to_workspace", {"id": ids[2], "workspace": 2})
    ipc.action("switch_workspace", {"workspace": 1})
    menu.focus(0)
    menu.show()
    everything = {"new_window", "move_here", "toggle_split", "close_all"}
    menu.becomes(menu.actions, everything, "every action")

    def details():
        return sorted(text for text in menu.texts() if text.startswith("WS "))

    def floats():
        return {i for i, w in enumerate(ids) if f"drill_window_{w}_float" in menu.boxes()}

    menu.becomes(details, ["WS 1 · Tiled", "WS 1 · Tiled · Focused", "WS 2 · Tiled"], "where they are")
    menu.becomes(floats, {0, 1}, "only a window in view can float")

    def beside():
        a, b = menu.window(0), menu.window(1)
        return abs(a["y"] - b["y"]) < 5

    was = beside()
    menu.click("drill_action_toggle_split")
    menu.becomes(beside, not was, "the split turned")
    menu.click(f"drill_window_{ids[0]}_float")
    menu.becomes(details, ["WS 1 · Floating · Focused", "WS 1 · Tiled", "WS 2 · Tiled"], "one floats")
    menu.becomes(menu.actions, everything - {"toggle_split"}, "the one in use is in no split")
    menu.click(f"drill_window_{ids[0]}_float")
    menu.becomes(details, ["WS 1 · Tiled", "WS 1 · Tiled · Focused", "WS 2 · Tiled"], "and is a tile again")
    menu.click("drill_action_move_here")
    menu.becomes(details, ["WS 1 · Tiled", "WS 1 · Tiled", "WS 1 · Tiled · Focused"], "all are here")
    menu.becomes(menu.actions, everything - {"move_here"}, "nothing left to fetch")
    menu.becomes(floats, {0, 1, 2}, "all are in view")
    # The keyboard reaches the actions after the windows.
    ipc.key_press("End")
    ipc.key_press("Return")
    menu.gone()


def run(case, launcher, scale, **config):
    with tempfile.TemporaryDirectory(prefix="rediwm-start-cards-") as directory:
        menu = Menu(Path(directory), launcher, scale, **config)
        try:
            case(menu)
        finally:
            menu.session.stop()
    print(f"PASS: {menu.where}, {case.__name__.replace('_', ' ')}")


if __name__ == "__main__":
    QUIET = '[[window_rules]]\ntitle = "Quiet"\nfocus = false\n'
    # Clint's display has 1280 x 720 pixels: at 200% it is a short one.
    for scale in (1, 1.25, 2) if CLINT else (1, 1.25):
        for launcher in (False, True):
            run(shows_and_closes, launcher, scale, extra=QUIET)
    for launcher in (False, True):
        run(arranges, launcher, 1, compositor='desktop_mode = "tiling"\n')
