#!/usr/bin/env python3
"""An opened app in Start and the launcher: which window comes first, how large
its picture is, and the buttons that close one window or all of them.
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
COUNT = 4
COLOR = 0x2A, 0x90, 0x50
RIM, CAPTION = 6, 43


def run(launcher, scale):
    where = f"{'launcher' if launcher else 'Start'} at {scale}"
    with tempfile.TemporaryDirectory(prefix="rediwm-start-cards-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        applications = tmp / "data/applications"
        applications.mkdir(parents=True)
        (applications / "start-cards.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Card Fixture\nStartupWMClass=start.cards\n"
            f"Exec={tmp / 'client'} --app-id start.cards\n")
        config = ("[ipc]\nautomation = true\n" if CLINT else "") + (
            "[compositor]\nxwayland = false\n[animations]\nenabled = false\n"
            f'[[outputs]]\nname = "{"NATIVE" if CLINT else "HEADLESS"}-1"\nscale = {scale}\n')
        session = Session(tmp, config, scale="1" if CLINT else str(scale),
                          env_extra={"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty")})
        ipc = session.ipc
        try:
            ipc.wait_for("catalog_published", timeout_ms=10000)
            ids = []
            for i in range(COUNT):
                before = {w["id"] for w in ipc.get_windows()}
                session.clients[str(i)] = subprocess.Popen(
                    [str(tmp / "client"), "--app-id", "start.cards", "--title", f"Window {i}"],
                    env={**session.env, "REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff%02x%02x%02x" % COLOR},
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                ids.append(wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["id"] not in before), None), "a window opens"))
                session.settled(ids[-1])
            # Used in the order 3, 0, 2; then 3 is minimized.
            for i in (3, 0, 2):
                ipc.focus_window(ids[i])
                wait_for(lambda: ipc.get_input_state()["keyboard_focused_window_id"] == ids[i], f"{i} has the focus")
            ipc.action("minimize_window", {"id": ids[3]})

            def boxes():
                return {w.get("semantic_id") or w.get("name"): w["global_box"] for w in ipc.get_widget_tree("start_menu")["widgets"]}

            def click(name):
                box = wait_for(lambda: boxes().get(name), f"{where}: {name}")
                ipc.click_at(round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] / 2))

            def cards():
                """The windows in the order of their cards."""
                found = boxes()
                shown = [(found[f"drill_window_{w}"], ids.index(w)) for w in ids if f"drill_window_{w}" in found]
                return [i for _, i in sorted(shown, key=lambda item: (item[0]["y"], item[0]["x"]))]

            def are(wanted, what):
                try:
                    wait_for(lambda: cards() == wanted, what)
                except AssertionError:
                    raise AssertionError(f"{where}: {what}: {wanted}, not {cards()}") from None

            if launcher:
                ipc.key(125, True)
                ipc.key_down_up(57)
                ipc.key(125, False)
            else:
                ipc.open_start_menu()
            ipc.wait_for_panel_settled("start_menu")
            click("app_row_start-cards.desktop")
            are([2, 0, 1, 3], "the last one used is first, a minimized one last")

            def filled():
                """The picture has the card's height, or its width, inside the rim."""
                found = boxes()
                card, view = found[f"drill_window_{ids[2]}"], found["results"]
                path = tmp / "shot.png"
                path.unlink(missing_ok=True)
                try:
                    ipc.screenshot(path=str(path))
                except IPCError:
                    return False
                middle = card["x"] + card["width"] / 2
                end = min(card["y"] + card["height"] - CAPTION, view["y"] + view["height"]) - 3
                with Image.open(path) as image:
                    image = image.convert("RGB")
                    seen = [image.getpixel((round(middle * scale), round(y * scale))) for y in (card["y"] + RIM + 2, end)]
                    # The caption lies on the picture.
                    y = card["y"] + card["height"] - RIM - 3
                    below = image.getpixel((round(middle * scale), round(y * scale))) if y < view["y"] + view["height"] - 2 else None
                near = [max(abs(a - b) for a, b in zip(pixel, COLOR)) <= 12 for pixel in seen]
                return all(near) and (below is None or (below[1] > below[0] and max(below) < 70))

            wait_for(filled, f"{where}: the picture fills its card")
            click(f"drill_window_{ids[2]}_close")
            are([0, 1, 3], "one was closed")
            wait_for(lambda: ids[2] not in {w["id"] for w in ipc.get_windows()}, f"{where}: its window is gone")
            assert {w["id"] for w in ipc.get_windows()} == {ids[i] for i in (0, 1, 3)}, f"{where}: only that window"
            click("drill_action_close_all")
            wait_for(lambda: not ipc.get_windows(), f"{where}: every window is gone")
            wait_for(lambda: "app_row_start-cards.desktop" in boxes() and not cards(), f"{where}: back at the apps")
        finally:
            session.stop()
    print(f"PASS: {where}")


if __name__ == "__main__":
    # Clint's display has 1280 x 720 pixels: at 200% it is a short one.
    for scale in (1, 1.25, 2) if CLINT else (1, 1.25):
        for launcher in (False, True):
            run(launcher, scale)
