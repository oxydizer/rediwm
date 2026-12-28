#!/usr/bin/env python3
"""Exercise Files chrome in a headless session, optionally saving window crops."""

from wayland_test_socket import wayland_display_name
import argparse
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

from PIL import Image

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from desktop_zoom import wait_for


def run(binaries, screenshots, vertical=False):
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
        if vertical:
            config = config.replace("chrome_height = 46", 'chrome_position = "right"\nshell_accent = "#ff3040"').replace("[animations]\nenabled = false", "[animations]\nenabled = true")
        comp, log = spawn_compositor(tmp, config_content=config, binary=binaries / "rediwm",
                                     env_extra=isolated)
        env["REDIWM_CONFIG"] = str(tmp / "rediwm-config.toml")
        client = None
        try:
            with IPCClient(tmp, timeout=12) as ipc:
                display = wayland_display_name(tmp)
                client = subprocess.Popen([str(binaries / "rediwm-files"), str(ordinary)],
                                          env=dict(env, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display))

                def find_window():
                    return next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None)

                wid = wait_for(find_window, "Files did not map")["id"]
                ipc.focus_window(wid)
                ipc.set_zoom(wid, 100)
                ui = UIDriver(ipc)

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

                # The single navigation row retired the relieved labeled
                # buttons this check inspected; the toolbar's hover and
                # proximity visuals stay covered by the retained-hover pixel
                # repair tests.
                resize(962, 590)
                wait_for(lambda: len(tabs()) == 1, "single tab did not publish")
                title("Documents")
                def check_rail():
                    ipc.action("move_window_to", {"id": wid, "x": 144, "y": 18})

                    def settled():
                        ipc.wait_for("window_geometry_settled", window_id=wid)
                        return ipc.get_window_debug(wid)

                    def click_and_wait(name):
                        click_widget(name)
                        return settled()

                    frame = settled()["chrome_box"]
                    bar = widgets()["titlebar"]["box"]
                    assert bar["x"] + bar["width"] == frame["width"] and bar["height"] == frame["height"]
                    assert "tab_previous" not in widgets() and "tab_next" not in widgets()
                    active = tabs()[0]["global_box"]
                    marker = capture(active["x"] + active["width"] // 2, active["y"] + active["height"] - 4, 1, 1)
                    red, green, blue = marker.convert("RGB").getpixel((0, 0))
                    assert red > 240 and abs(green - 48) < 8 and abs(blue - 64) < 8, (red, green, blue)
                    menu = widgets()["tab_leading"]["global_box"]

                    def menu_pixels():
                        return capture(menu["x"], menu["y"], menu["width"], menu["height"]).tobytes()

                    idle = menu_pixels()
                    ipc.move_cursor(menu["x"] + menu["width"] // 2, menu["y"] + menu["height"] // 2)
                    wait_for(lambda: menu_pixels() != idle, "app icon hover")
                    shot("rail-icon-hover")
                    content = settled()["client_box"]
                    center_x = frame["x"] + frame["width"] // 2

                    def header_pixels():
                        return ipc.sample_pixels(center_x, frame["y"] + 31, 16, 1)["pixels"]

                    uncovered = header_pixels()
                    ipc.move_cursor(center_x, frame["y"] + 2)
                    wait_for(lambda: header_pixels() != uncovered, "top edge reveals title")
                    assert settled()["client_box"] == content
                    shot("rail-header")
                    ipc.move_cursor(center_x, frame["y"] + 180)
                    time.sleep(.1)
                    assert header_pixels() != uncovered, "header hid too soon"
                    wait_for(lambda: header_pixels() == uncovered, "header did not hide", timeout=2)
                    assert settled()["client_box"] == content
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "rail did not add a tab")
                    first, second = tabs()
                    assert first["box"]["y"] < second["box"]["y"]
                    box = second["global_box"]
                    ipc.move_cursor(box["x"] + 15, box["y"] + 15)
                    close = second["name"] + "/close"
                    wait_for(lambda: close in widgets() and widgets()[close]["box"]["width"] > 0, "compact flyout")
                    assert header_pixels() == uncovered, "active tab revealed the header"
                    shot("rail-compact")
                    click_widget(close)
                    wait_for(lambda: len(tabs()) == 1, "flyout close")
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "second rail tab")
                    before = settled()

                    def toggle_with_delayed_commit():
                        # Leave the compositor running while the client holds its old buffer.
                        client.send_signal(signal.SIGSTOP)
                        try:
                            click_widget("toggle")
                            for _ in range(3):
                                ipc.wait_for_frame()
                            content = ipc.get_window_debug(wid)["client_box"]
                            rail = widgets()["titlebar"]["global_box"]
                            assert content["x"] + content["width"] == rail["x"], (content, rail)
                        finally:
                            client.send_signal(signal.SIGCONT)
                        return settled()

                    expanded = toggle_with_delayed_commit()
                    assert expanded["chrome_box"] == frame, expanded
                    controls = widgets()
                    close_box = controls["close"]["box"]
                    park_box = controls["collapse"]["box"]
                    assert park_box["x"] < close_box["x"]
                    assert all(park_box[key] == close_box[key] for key in ("y", "width", "height"))
                    assert before["client_box"]["width"] - expanded["client_box"]["width"] == 172, expanded
                    shot("rail-expanded")
                    config_path = tmp / "rediwm-config.toml"
                    divider = widgets()["titlebar"]["global_box"]
                    edge_x = divider["x"]
                    edge_y = divider["y"] + divider["height"] // 2
                    press_x = edge_x + 1
                    ipc.move_cursor(press_x, edge_y)

                    def highlighted():
                        pixel = capture(edge_x, edge_y, 1, 1).convert("RGB").getpixel((0, 0))
                        return all(abs(channel - target) < 8 for channel, target in zip(pixel, (255, 48, 64)))

                    wait_for(highlighted, "expanded rail divider hover")
                    shot("rail-divider")
                    delta = 48
                    wider = divider["width"] + delta
                    left_button = 0x110
                    ipc.pointer_button(left_button, True)
                    ipc.move_cursor(press_x - delta, edge_y)
                    wait_for(lambda: widgets()["titlebar"]["box"]["width"] == wider, "live rail resize")
                    assert "title_rail_width" not in config_path.read_text()
                    ipc.pointer_button(left_button, False)
                    assert settled()["chrome_box"] == frame
                    assert f"title_rail_width = {wider}" in config_path.read_text()
                    shot("rail-resized")
                    toggle_with_delayed_commit()
                    click_and_wait("toggle")
                    assert widgets()["titlebar"]["box"]["width"] == wider
                    ipc.drag(press_x - delta, edge_y, press_x, edge_y)
                    assert settled()["client_box"] == expanded["client_box"]
                    assert f'title_rail_width = {divider["width"]}' in config_path.read_text()
                    first, second = tabs()
                    a, b = first["global_box"], second["global_box"]
                    ipc.drag(a["x"] + 24, a["y"] + 12, b["x"] + 24, b["y"] + 20)
                    wait_for(lambda: tabs()[0]["name"] == second["name"], "vertical reorder")
                    click_widget(first["name"] + "/close")
                    wait_for(lambda: len(tabs()) == 1, "expanded close")
                    parked = click_and_wait("collapse")
                    assert parked["chrome_box"]["width"] == widgets()["titlebar"]["box"]["width"]
                    shot("rail-parked")
                    assert click_and_wait("collapse")["chrome_box"] == frame
                    assert click_and_wait("toggle")["chrome_box"] == frame

                    def positions(edge, placement, stack="left"):
                        config_path.write_text(config.replace('chrome_position = "right"',
                            f'chrome_position = "{edge}"\ntab_position = "{placement}"\nstack_position = "{stack}"'))
                        ipc.reload_config()
                        settled()

                    positions("left", "follow")
                    wait_for(lambda: widgets()["titlebar"]["box"]["x"] == 0, "left rail")
                    assert settled()["client_box"]["x"] == frame["x"] + bar["width"]
                    shot("rail-left")
                    tab = tabs()[0]
                    box = tab["global_box"]
                    ipc.move_cursor(box["x"] + 15, box["y"] + 15)
                    wait_for(lambda: widgets().get(tab["name"] + "/close", {}).get("box", {}).get("width") == 24,
                             "left tab flyout")
                    settled()
                    shot("rail-flyout")
                    close_y = widgets()["close"]["box"]["y"]
                    parked = click_and_wait("collapse")["chrome_box"]
                    assert parked["x"] < frame["x"] and parked["width"] == bar["width"]
                    assert widgets()["close"]["box"]["y"] > close_y, "no room for parked app icon"
                    shot("stack-left")
                    positions("left", "follow", "right")
                    wait_for(lambda: settled()["chrome_box"]["x"] > frame["x"] + frame["width"],
                             "changing the stack edge should move a parked window")
                    shot("stack-right")
                    assert click_and_wait("collapse")["chrome_box"] == frame
                    assert widgets()["titlebar"]["box"]["x"] == 0
                    shot("rail-left-stack-right")
                    controls = widgets()
                    assert "restore" not in controls
                    maximize_box = controls["maximize"]["box"]
                    assert maximize_box["y"] < controls["minimize"]["box"]["y"] < controls["collapse"]["box"]["y"]
                    click_widget("minimize")
                    wait_for(lambda: ipc.get_window_debug(wid)["minimized"], "rail minimize to taskbar")
                    ipc.restore(wid)
                    wait_for(lambda: not ipc.get_window_debug(wid)["minimized"], "taskbar restore")
                    assert settled()["chrome_box"] == frame
                    click_widget("maximize")
                    wait_for(lambda: find_window()["is_maximized"], "rail maximize")
                    settled()
                    controls = widgets()
                    assert "maximize" not in controls and "minimize" in controls
                    assert controls["restore"]["box"]["y"] == maximize_box["y"]
                    shot("rail-maximized")
                    click_widget("restore")
                    wait_for(lambda: not find_window()["is_maximized"], "rail restore")
                    assert settled()["chrome_box"] == frame
                    positions("left", "top")
                    assert "toggle" not in widgets()
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "top strip beside left rail")
                    first, second = tabs()
                    assert bar["width"] <= first["box"]["x"] < second["box"]["x"]
                    shot("rail-top-tabs")
                    click_widget(second["name"] + "/close")
                    wait_for(lambda: len(tabs()) == 1, "top strip close")
                    positions("top", "side")
                    assert "minimize" in widgets() and "collapse" not in widgets()
                    assert tabs()[0]["box"]["y"] >= widgets()["titlebar"]["box"]["height"]
                    click_widget("tab_new")
                    wait_for(lambda: len(tabs()) == 2, "side strip below top controls")
                    assert tabs()[0]["box"]["y"] < tabs()[1]["box"]["y"]
                    shot("rail-top-controls")
                    before = settled()
                    expanded = click_and_wait("toggle")
                    assert expanded["client_box"]["width"] < before["client_box"]["width"]
                    click_widget(tabs()[1]["name"] + "/close")
                    wait_for(lambda: len(tabs()) == 1, "side strip close")
                    positions("top", "follow")
                    wait_for(lambda: settled()["client_box"]["width"] == before["client_box"]["width"],
                             "removing an expanded rail should return the space to Files")
                    assert "toggle" not in widgets()
                    positions("left", "follow")

                    def selected():
                        return next((tab["name"] for tab in tabs() if tab["is_focused"]), None)

                    extra_tabs = 12
                    for _ in range(extra_tabs):
                        previous = selected()
                        click_widget("tab_new")
                        wait_for(lambda: selected() and selected() != previous, "new tab selected")
                    last = selected()
                    assert "tab_previous" in widgets() and "tab_next" not in widgets()
                    shot("rail-overflow-bottom")
                    click_widget("tab_previous")
                    wait_for(lambda: "tab_next" in widgets(), "up arrow reveals the previous hidden tab")
                    assert selected() == tabs()[0]["name"]
                    shot("rail-overflow-middle")
                    click_widget("tab_next")
                    wait_for(lambda: selected() == last, "down arrow reveals last hidden tab")
                    click_and_wait("toggle")
                    for _ in range(extra_tabs):
                        if "tab_previous" not in widgets():
                            break
                        previous = selected()
                        click_widget("tab_previous")
                        wait_for(lambda: selected() != previous, "expanded up arrow")
                    assert "tab_previous" not in widgets()
                    assert "tab_next" in widgets() and selected() == tabs()[0]["name"]
                    shot("rail-overflow-top")
                    click_widget("close")
                    wait_for(lambda: find_window() is None, "window close after switching layouts")

                if vertical:
                    check_rail()
                    return
                bar = widgets()["titlebar"]["box"]
                # Files uses the same titlebar as the editor and terminal.
                assert bar["height"] == 46, bar
                shot("wide-single-grid")

                # Files' own toolbar controls resolve by identity through the
                # window's snapshot; the chrome around them (tabs, rail,
                # window buttons) stays with the compositor's widget tree.
                ui.client_click(wid, "up")
                title("Home")
                ui.client_click(wid, "back")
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
                # The Details toggle's body switches the repository to list
                # view; its chevron end is the Git View menu's own target.
                ui.client_click(wid, "list")
                ui.wait_client(wid, lambda s: s["list_view"] is True, what="list view")
                shot("wide-repository-list")

                # Hover Sort — which now also hosts the retired Filter menu's
                # rows — and verify the menu opens from its anchor.
                ui.client_hover(wid, "sort")
                shot("wide-sort-hover")
                ui.client_click(wid, "sort")
                ui.wait_client(wid, lambda s: (s.get("menu") or {}).get("kind") == "sort",
                               what="the sort menu")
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
    run(args.binaries, args.screenshots, vertical=True)
    print("Files chrome checks passed")
