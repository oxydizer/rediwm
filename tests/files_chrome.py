#!/usr/bin/env python3
"""Exercise Files chrome in a headless session, optionally saving window crops."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from desktop_zoom import wait_for


def run(binaries, screenshots, monolith=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-files-chrome-") as directory:
        tmp = Path(directory)
        home = tmp / "Home"
        home.mkdir()
        ordinary = home / "Documents"
        ordinary.mkdir()
        (ordinary / "Notes.txt").write_text("Example notes\n")
        (ordinary / "Pictures").mkdir()
        repo = home / "Project"
        repo.mkdir()
        isolated = dict(HOME=str(home), XDG_CONFIG_HOME=str(tmp / "config"),
                        XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"),
                        XDG_CACHE_HOME=str(tmp / "cache"), DBUS_SESSION_BUS_ADDRESS="",
                        DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus")
        env = dict(os.environ, **isolated, REDIWM_FILES_DEVICES="0", REDIWM_FILES_THUMBNAILS="0")
        def git(*args):
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=Files Test",
                            "-c", "user.email=files@example.invalid", *args], env=env, check=True)

        readme = repo / "README.md"
        readme.write_text("Example project\n")
        git("init", "-q")
        git("add", "README.md")
        git("commit", "-qm", "Initial files")
        readme.write_text("Example project\nA local edit\n")
        config = ('[compositor]\nxwayland = false\nfocus_zoom = "keep"\n'
                  '[desktop]\nenabled = false\n[animations]\nenabled = false\n'
                  '[theme]\nchrome_height = 46\n')
        if monolith:
            config = config.replace("chrome_height = 46", 'base = "monolith"').replace("[animations]\nenabled = false", "[animations]\nenabled = true")
        comp, log = spawn_compositor(tmp, config_content=config, binary=binaries / "rediwm",
                                     env_extra=isolated)
        env["REDIWM_CONFIG"] = str(tmp / "rediwm-config.toml")
        client = None
        try:
            with IPCClient(tmp, timeout=12) as ipc:
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                client = subprocess.Popen([str(binaries / "rediwm-files"), str(ordinary)],
                                          env=dict(env, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display))

                def find_window():
                    return next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None)

                wid = wait_for(find_window, "Files did not map")["id"]
                ipc.focus_window(wid)
                ipc.set_zoom(wid, 100)

                def widgets():
                    return {w["name"]: w for w in ipc.get_widget_tree(f"window/{wid}")["widgets"]}

                def tabs():
                    return [w for name, w in widgets().items() if name.startswith("tab/") and
                            not name.endswith("/close")]

                def click_widget(name, dx=None):
                    box = widgets()[name]["global_box"]
                    ipc.click_at(box["x"] + (dx if dx is not None else box["width"] // 2),
                                 box["y"] + box["height"] // 2)

                def key(code, ctrl=False):
                    if ctrl:
                        ipc.key(29, True)
                    ipc.key_down_up(code)
                    if ctrl:
                        ipc.key(29, False)

                def title(name):
                    wait_for(lambda: (find_window() or {}).get("title") == name + " — RediWM Files", name)

                def resize(width, height):
                    frame = find_window()
                    client_box = ipc.get_window_debug(wid)["client_box"]
                    client_width = width - (frame["width"] - client_box["width"])
                    client_height = height - (frame["height"] - client_box["height"])
                    ipc.action("set_window_size", {"id": wid, "width": client_width, "height": client_height})
                    wait_for(lambda: (find_window()["width"], find_window()["height"]) == (width, height),
                             f"frame did not resize to {width}x{height}")
                    ipc.action("move_window_to", {"id": wid, "x": 32, "y": 32})
                    ipc.wait_for_frame()

                def local(x, y):
                    box = ipc.get_window_debug(wid)["client_box"]
                    return box["x"] + x, box["y"] + y

                def capture(x, y, w, h):
                    ipc.wait_for_frame()
                    full = tmp / "shot.png"
                    full.unlink(missing_ok=True)
                    ipc.screenshot(path=str(full))
                    with Image.open(full) as image:
                        return image.crop((x, y, x + w, y + h))

                def shot(name):
                    if screenshots is None:
                        return
                    win = find_window()
                    capture(*(win[k] for k in ("x", "y", "width", "height"))).save(screenshots / (name + ".png"))

                # The single navigation row retired the relieved labelled
                # buttons this check inspected; the toolbar's hover and
                # proximity visuals stay covered by the retained-hover pixel
                # repair tests.
                resize(962, 590)
                wait_for(lambda: len(tabs()) == 1, "single tab did not publish")
                title("Documents")
                def check_rail():
                    ipc.action("move_window_to", {"id": wid, "x": 144, "y": 70})

                    def settled():
                        ipc.wait_for("window_geometry_settled", window_id=wid)
                        return ipc.get_window_debug(wid)

                    def click_and_wait(name):
                        click_widget(name)
                        return settled()

                    frame = settled()["chrome_box"]
                    bar = widgets()["titlebar"]["box"]
                    assert bar["x"] + bar["width"] == frame["width"] and bar["height"] == frame["height"]
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "rail did not add a tab")
                    first, second = tabs()
                    assert first["box"]["y"] < second["box"]["y"]
                    box = second["global_box"]
                    ipc.move_cursor(box["x"] + 15, box["y"] + 15)
                    close = second["name"] + "/close"
                    wait_for(lambda: close in widgets() and widgets()[close]["box"]["width"] > 0, "compact flyout")
                    wait_for(lambda: settled()["client_box"]["y"] == frame["y"] + 33, "active tab header")
                    shot("monolith-compact")
                    click_widget(close)
                    wait_for(lambda: len(tabs()) == 1, "flyout close")
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "second rail tab")
                    before = settled()
                    expanded = click_and_wait("toggle")
                    assert expanded["chrome_box"] == frame, expanded
                    assert before["client_box"]["width"] - expanded["client_box"]["width"] == 172, expanded
                    shot("monolith-expanded")
                    first, second = tabs()
                    a, b = first["global_box"], second["global_box"]
                    ipc.drag(a["x"] + 24, a["y"] + 12, b["x"] + 24, b["y"] + 20)
                    wait_for(lambda: tabs()[0]["name"] == second["name"], "vertical reorder")
                    click_widget(first["name"] + "/close")
                    wait_for(lambda: len(tabs()) == 1, "expanded close")
                    parked = click_and_wait("collapse")
                    assert parked["chrome_box"]["width"] == widgets()["titlebar"]["box"]["width"]
                    shot("monolith-parked")
                    assert click_and_wait("collapse")["chrome_box"] == frame
                    assert click_and_wait("toggle")["chrome_box"] == frame
                    config_path = tmp / "rediwm-config.toml"
                    config_path.write_text(config_path.read_text().replace('[theme]', '[theme]\nchrome_position = "left"'))
                    ipc.reload_config()
                    wait_for(lambda: widgets()["titlebar"]["box"]["x"] == 0, "left rail")
                    assert settled()["client_box"]["x"] == frame["x"] + bar["width"]
                    shot("monolith-left")
                    click_widget("maximize")
                    wait_for(lambda: find_window()["is_maximized"], "rail maximize")
                    settled()
                    click_widget("restore")
                    wait_for(lambda: not find_window()["is_maximized"], "rail restore")
                    assert settled()["chrome_box"] == frame
                    click_widget("close")
                    wait_for(lambda: find_window() is None, "window close on left rail")

                if monolith:
                    check_rail()
                    return
                bar = widgets()["titlebar"]["box"]
                # Files uses the same titlebar as the editor and terminal.
                assert bar["height"] == 46, bar
                shot("wide-single-grid")

                ipc.click_at(*local(141, 21))
                title("Home")
                ipc.click_at(*local(26, 21))
                title("Documents")
                # Ctrl+L focuses the same field used by the breadcrumb trail.
                key(38, ctrl=True)
                shot("wide-address")
                key(1)
                click_widget("tab_new")
                wait_for(lambda: len(tabs()) == 2, "new tab did not publish")
                key(38, ctrl=True)
                ipc.action("type_text", {"text": str(repo)})
                key(28)
                title("Project")
                # The Details toggle: switch the repository to list view.
                def nav_center(offset):
                    width = ipc.get_window_debug(wid)["client_box"]["width"]
                    return local(width - offset, 21)
                ipc.click_at(*nav_center(36))
                shot("wide-repository-list")

                # Hover Sort — which now also hosts the retired Filter menu's
                # rows — and verify the menu opens from its new anchor.
                ipc.move_cursor(*nav_center(112))
                shot("wide-sort-hover")
                ipc.click_at(*nav_center(112))
                shot("wide-sort-menu")
                key(1)

                resize(362, 500)
                w = widgets()
                assert "tab_previous" in w and "tab_next" in w, w.keys()
                shot("narrow-repository-overflow")
                click_widget("tab_previous")
                title("Documents")
                # Overflow arrows step through tabs and keep the selected tab visible.
                resize(962, 590)
                document = next(w for w in tabs() if w["label"] == "Documents")
                project = next(w for w in tabs() if w["label"] == "Project")
                click_widget(project["name"], dx=20)
                title("Project")
                a, b = (w["global_box"] for w in (document, project))
                ipc.action("drag", {"from_x": a["x"] + 20, "from_y": a["y"] + 15,
                                    "to_x": b["x"] + b["width"] - 15, "to_y": b["y"] + 15})
                wait_for(lambda: [w["label"] for w in tabs()] == ["Project", "Documents"], "tab did not reorder")
                click_widget(document["name"], dx=20)
                title("Documents")
                shot("wide-multiple-tabs")
                click_widget(document["name"] + "/close")
                wait_for(lambda: len(tabs()) == 1, "close tab did not remove it")
                title("Project")

                # Drag the gap between the plus button and window controls.
                w = widgets()
                plus = w["tab_new"]["global_box"]
                minimize = w["minimize"]["global_box"]
                x = (plus["x"] + plus["width"] + minimize["x"]) // 2
                y = plus["y"] + plus["height"] // 2
                before = find_window()
                ipc.action("drag", {"from_x": x, "from_y": y, "to_x": x + 50, "to_y": y + 30})
                wait_for(lambda: find_window()["x"] != before["x"], "titlebar drag did not move Files")
                click_widget("close")
                wait_for(lambda: find_window() is None, "window close button did not close Files")
        except Exception:
            print(Path(log.name).read_text()[-4000:])
            raise
        finally:
            if client is not None:
                stop_process(client)
            stop_process(comp)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binaries", type=Path, default=ROOT / "zig-out/bin")
    parser.add_argument("--screenshots", type=Path)
    args = parser.parse_args()
    if args.screenshots:
        args.screenshots.mkdir(parents=True, exist_ok=True)
    run(args.binaries, args.screenshots)
    run(args.binaries, args.screenshots, monolith=True)
    print("Files chrome checks passed")
