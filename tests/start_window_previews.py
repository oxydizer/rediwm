#!/usr/bin/env python3
"""Start shows a live picture on every window card in view, also a cut one.

More windows are open than the list holds. Cards out of view must not cost the
others their picture, and what a cut card shows is what a click there hits.
Runs on both desktops, in Start and the launcher, at 100% and 125%.
"""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parent / "native_scene")]
from desktop_zoom import build_client, wait_for  # noqa: E402
from scrolling import Session  # noqa: E402

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
COUNT = 7
COLORS = [(200 - 15 * i, 40 + 15 * i, 90) if i % 2 else (40, 60 + 12 * i, 220 - 12 * i) for i in range(COUNT)]
LIVE = (240, 200, 30)


def write(path, color, title):
    after = path.with_suffix(".next")
    after.write_text("ff%02x%02x%02x 400 260 %s" % (*color, title))
    after.replace(path)


def run(launcher, scale):
    mode = "launcher" if launcher else "Start"
    with tempfile.TemporaryDirectory(prefix="rediwm-start-previews-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        applications = tmp / "data/applications"
        applications.mkdir(parents=True)
        (applications / "start-windows.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Window Fixture\nStartupWMClass=start.windows\n"
            f"Exec={tmp / 'client'} --app-id start.windows\n")
        config = ("[ipc]\nautomation = true\n" if CLINT else "") + (
            "[compositor]\nxwayland = false\n[animations]\nenabled = false\n"
            f'[[outputs]]\nname = "{"NATIVE" if CLINT else "HEADLESS"}-1"\nscale = {scale}\n')
        session = Session(tmp, config, scale="1" if CLINT else str(scale),
                          env_extra={"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty")})
        ipc = session.ipc
        try:
            ipc.wait_for("catalog_published", timeout_ms=10000)
            ids, colors = [], list(COLORS)
            files = [tmp / f"live-{i}" for i in range(COUNT)]
            for i in range(COUNT):
                before = {w["id"] for w in ipc.get_windows()}
                write(files[i], colors[i], f"Window {i}")
                session.clients[str(i)] = subprocess.Popen(
                    [str(tmp / "client"), "--app-id", "start.windows", "--title", f"Window {i}"],
                    env={**session.env, "REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_LIVE_FILE": str(files[i])},
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                ids.append(wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["id"] not in before), None),
                                    "a window did not open"))
                session.settled(ids[-1])

            def tree():
                return ipc.get_widget_tree("start_menu")["widgets"]

            def boxes():
                return {w.get("semantic_id") or w.get("name"): w["global_box"] for w in tree()}

            def box(identity):
                return boxes().get(identity)

            def open_app():
                if launcher:
                    ipc.key(125, True)
                    ipc.key_down_up(57)
                    ipc.key(125, False)
                else:
                    ipc.open_start_menu()
                ipc.wait_for_panel_settled("start_menu")
                row = wait_for(lambda: box("app_row_start-windows.desktop"), "the app is not listed")
                ipc.click_at(round(row["x"] + 60), round(row["y"] + row["height"] / 2))
                wait_for(lambda: box(f"drill_window_{ids[-1]}"), "the app did not open to its windows")

            def in_view():
                """{window: the picture's part in view, as x, top, bottom}"""
                nodes = boxes()
                view = nodes["results"]
                found = {}
                for i, window in enumerate(ids):
                    card = nodes.get(f"drill_window_{window}")
                    if card is None:
                        continue
                    # Between the top band and the caption, wherever it is drawn.
                    top = max(card["y"] + 36, view["y"] + 3)
                    bottom = min(card["y"] + card["height"] - 46, view["y"] + view["height"] - 3)
                    if bottom - top >= 6:
                        found[i] = card["x"] + card["width"] / 2, top, bottom
                return found

            def sample(points):
                path = tmp / "shot.png"
                path.unlink(missing_ok=True)
                try:
                    ipc.screenshot(path=str(path))
                except RuntimeError as error:
                    if "CaptureUnavailable" in str(error):
                        return None
                    raise
                wait_for(path.exists, "no screenshot")
                with Image.open(path) as image:
                    image = image.convert("RGB")
                    return [image.getpixel((round(x * scale), round(y * scale))) for x, y in points]

            def close_to(pixel, color):
                return max(abs(a - b) for a, b in zip(pixel, color)) <= 12

            missing = []

            def all_shown():
                missing.clear()
                points = [(i, x, y) for i, (x, top, bottom) in in_view().items() for y in (top + 1, (top + bottom) / 2, bottom - 1)]
                pixels = sample([(x, y) for _, x, y in points])
                if not points or pixels is None:
                    return False
                missing.extend((i, round(y), pixel) for (i, _, y), pixel in zip(points, pixels) if not close_to(pixel, colors[i]))
                return not missing

            def expect_shown(what):
                try:
                    wait_for(all_shown, what)
                except AssertionError as error:
                    raise AssertionError(f"{mode} at {scale}: {what}: {missing}") from error

            def scroll(by):
                view = box("results")
                ipc.move_cursor(round(view["x"] + view["width"] / 2), round(view["y"] + view["height"] / 2))
                ipc.scroll(0, by)
                ipc.wait_for_frame()

            open_app()
            seen, cut, last = set(), 0, None
            for _ in range(60):
                expect_shown("a card in view has no picture")
                shown = in_view()
                seen |= set(shown)
                cut += len({round(bottom - top) for _, top, bottom in shown.values()}) > 1
                offset = box(f"drill_window_{ids[0]}")["y"]
                if offset == last:
                    break
                last = offset
                scroll(60)
            assert seen == set(range(COUNT)) and cut, (mode, scale, seen, cut)

            # The end of the list. A window that is out of view now changes, and
            # so does one in view.
            here = in_view()
            away = next(i for i in range(COUNT) if i not in here)
            near = next(iter(here))
            for i in (away, near):
                colors[i] = tuple(LIVE if i == near else reversed(LIVE))
                write(files[i], colors[i], f"Window {i}")
            expect_shown("a picture in view is not live")
            for _ in range(60):
                if away in in_view():
                    break
                scroll(-60 if box(f"drill_window_{ids[away]}")["y"] < box("results")["y"] else 60)
            assert away in in_view(), (mode, scale, "did not scroll back", away)
            expect_shown("a picture scrolled into view is out of date")

            # A closed window leaves nothing behind and the others move up.
            gone = next(iter(in_view()))
            session.clients[str(gone)].terminate()
            wait_for(lambda: ids[gone] not in {w["id"] for w in ipc.get_windows()}, "a window did not close")
            wait_for(lambda: gone not in in_view(), "the closed window stayed listed")
            expect_shown("a wrong picture after a window closed")

            # A card reaching past the end of the list is only there as far as
            # it shows: the click below the list does not reach its window.
            view = box("results")
            end = view["y"] + view["height"]

            scroll(-5000)

            def reaching():
                for i, window in enumerate(ids):
                    card = box(f"drill_window_{window}")
                    if card and card["y"] + 20 < end - 6 and card["y"] + card["height"] - 20 > end + 12:
                        return i, card
                scroll(20)
                return None
            i, card = wait_for(reaching, "no card is cut by the end of the list")
            expect_shown("a cut card has no picture")
            x = round(card["x"] + card["width"] / 2)
            ipc.click_at(x, round(end + 8))
            ipc.wait_for_frame()
            assert ipc.get_shell_state()["start_menu"]["state"] == "open", (mode, scale, "the hidden part of a card was clicked")
            ipc.click_at(x, round(end - 5))
            ipc.wait_for("menu_closed", timeout_ms=5000)
            ipc.wait_for("window_focused", window_id=ids[i])
        finally:
            session.stop()
    print(f"ok {mode} at {scale}")


if __name__ == "__main__":
    for launcher in (False, True):
        for scale in (1, 1.25):
            run(launcher, scale)
    print("ok start window previews")
