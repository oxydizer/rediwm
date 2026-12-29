"""Prove that a Classic test's public launch/client helpers drive Clint."""
import os
from pathlib import Path
import sys
import tempfile
import subprocess
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ipc_automation import check_empty_desktop
from xwayland_support import wayland_display_name
from PIL import Image, ImageChops


def check_focus(tmp, ipc):
    from desktop_zoom import build_client
    build_client(tmp)
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
    clients = []
    try:
        for name in ("focus-fixture-a", "focus-fixture-b"):
            clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
            assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
        ids = {window["app_id"]: window["id"] for window in ipc.get_windows()}
        # The integrated desktop has real server-side control-band strips.
        # Wait for the applied frame, then verify its occupied client margin.
        from desktop_zoom import wait_for
        def applied_rim():
            debug = ipc.get_window_debug(ids["focus-fixture-a"])
            if debug["decoration_mode"] != "server":
                return False
            client, chrome = debug["client_box"], debug["chrome_box"]
            depth = debug["frame_border"]
            title = debug["titlebar_height"]
            assert title > depth > 0 and debug["footer_height"] == depth, debug
            assert chrome == {"x": client["x"] - depth, "y": client["y"] - title,
                              "width": client["width"] + 2 * depth, "height": client["height"] + title + depth}, debug
            return True
        wait_for(applied_rim, "painted border rim absent from window diagnostics")
        for name in ("focus-fixture-a", "focus-fixture-b", "focus-fixture-a"):
            ipc.focus_window(ids[name])
            assert ipc.wait_for("window_focused", window_id=ids[name])["condition"] == "window_focused"
            assert ipc.get_focused_window()["id"] == ids[name]
            assert ipc.wait_for("window_geometry_settled", window_id=ids[name])["condition"] == "window_geometry_settled"
            win = next(row for row in ipc.get_windows() if row["id"] == ids[name])
            heads = ipc.get_outputs()
            head = heads[0]
            hit = ipc.hit_test(win["x"] + win["width"] // 2 - head["x"],
                               win["y"] + win["height"] // 2 - head["y"],
                               output=head["name"])
            assert hit["target_type"] == "window" and hit["window_id"] == ids[name], hit
        ipc.move_cursor(1200, 650, output="NATIVE-1")
        ipc.click()
        assert ipc.wait_for("window_focused")["condition"] == "window_focused"
        assert ipc.get_focused_window() is None
        with IPCClient(tmp) as other:
            ipc.key(56, pressed=True)
            try:
                try:
                    other.click()
                except IPCError as error:
                    assert str(error) == "Busy", error
                else:
                    raise AssertionError("click accepted under another caller's chord")
            finally:
                ipc.key(56, pressed=False)
        with IPCClient(tmp) as other:
            ipc.pointer_button(0x110, True)
            try:
                for operation in (lambda: other.pointer_button(0x110, False),
                                  lambda: other.move_cursor(100, 100)):
                    try:
                        operation()
                    except IPCError as error:
                        assert str(error) == "Busy", error
                    else:
                        raise AssertionError("foreign input took a held pointer")
                ipc.move_cursor(1100, 650, output="NATIVE-1")
            finally:
                ipc.pointer_button(0x110, False)
            with IPCClient(tmp) as abandoned:
                abandoned.pointer_button(0x110, True)
            # Closing a client must retire its button before another click.
            from desktop_zoom import wait_for
            def reacquire():
                try:
                    other.click()
                    return True
                except IPCError as error:
                    assert str(error) == "Busy", error
                    return False
            wait_for(reacquire, "abandoned pointer was not retired")
        ipc.focus_window(ids["focus-fixture-a"])
        assert ipc.wait_for("window_focused", window_id=ids["focus-fixture-a"])["condition"] == "window_focused"
        try:
            ipc.focus_window(0)
        except IPCError as error:
            assert str(error) == "UnknownWindow: 0", error
        else:
            raise AssertionError("unknown window focus succeeded")
    finally:
        for client in clients:
            stop_process(client)


def check_settings(ipc):
    from desktop_zoom import wait_for

    assert not ipc.query("get_shell_state").get("control_center")
    assert ipc.wait_for("control_center_closed")["condition"] == "control_center_closed"
    ipc.action("open_control_center", {"page": "input"})
    wait_for(lambda: ipc.settings_tree()["page"] == "input", "Settings Input page")
    ipc.wait_for_panel_settled("control_center")
    rows = [row for row in ipc.get_windows() if row["app_id"] == "rediwm-settings"]
    assert len(rows) == 1 and rows[0]["pid"], rows
    window = rows[0]
    assert ipc.wait_for("window_focused", window_id=window["id"], timeout_ms=10000)["condition"] == "window_focused"
    assert ipc.get_focused_window()["id"] == window["id"], window
    tree = ipc.settings_tree()
    panel = ipc.query("get_shell_state")["control_center"]
    header = max(1, int(ipc.query("get_theme")["tokens"]["chrome_height"] + 0.5))
    assert panel["box"] == {"x": window["x"], "y": window["y"] + header,
                              "width": window["width"], "height": window["height"] - header}, panel
    assert tree["width"] == panel["box"]["width"] and tree["height"] == panel["box"]["height"], panel
    # The actual content coordinates must focus the search field using the
    # existing Classic widget helper, not just look plausible.
    ipc.click_widget("control_center/settings_search")
    ipc.wait_for_widget_state("control_center/settings_search", "is_focused", True)

    ipc.open_control_center()
    assert ipc.settings_tree()["page"] == "input"
    ipc.action("open_control_center", {"page": "general"})
    wait_for(lambda: ipc.settings_tree()["page"] == "general", "Settings General page")
    ipc.wait_for_panel_settled("control_center")
    again = [row for row in ipc.get_windows() if row["app_id"] == "rediwm-settings"]
    assert len(again) == 1 and again[0]["id"] == window["id"] and again[0]["pid"] == window["pid"], again
    ipc.close_panel("control_center")
    assert not ipc.query("get_shell_state").get("control_center")
    assert not any(row["app_id"] == "rediwm-settings" for row in ipc.get_windows())


def check_close(tmp, ipc):
    """A polite close is an offer, not a fabricated mapped-window removal."""
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
    env.pop("REDIWM_TEST_CLOSE_MARKER", None)
    marker = tmp / "refuse-close"
    marker.touch()
    clients = []

    def expect_error(operation, message):
        try:
            operation()
        except IPCError as error:
            assert str(error) == message, error
        else:
            raise AssertionError("close unexpectedly succeeded: " + message)

    def mapped_ids():
        return {window["id"] for window in ipc.get_windows()}

    try:
        from desktop_zoom import wait_for
        wait_for(lambda: not ipc.get_windows(), "focus fixtures still mapped")
        assert ipc.wait_for("window_focused")["condition"] == "window_focused"
        expect_error(ipc.close_window, "NoFocusedWindow")
        for name, client_env in (
            ("close-fixture-parent", dict(env, REDIWM_TEST_CLOSE_MARKER=str(marker))),
            ("close-fixture-other", env),
        ):
            clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name,
                                             "--title", name], env=client_env))
            assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
        ids = {window["app_id"]: window["id"] for window in ipc.get_windows()}
        parent, other = ids["close-fixture-parent"], ids["close-fixture-other"]
        ipc.focus_window(other)
        assert ipc.wait_for("window_focused", window_id=other)["condition"] == "window_focused"
        expect_error(lambda: ipc.close_window(0), "UnknownWindow: 0")

        # A background parent's client sees the real XDG close message and
        # chooses to open a confirmation window instead of unmapping.
        ipc.close_window(parent)
        assert ipc.wait_for("window_mapped", title="Confirm close")["condition"] == "window_mapped"
        dialog = next(window for window in ipc.get_windows() if window["title"] == "Confirm close")
        assert dialog["parent_id"] == parent, dialog
        assert {parent, other, dialog["id"]} <= mapped_ids()
        expect_error(lambda: ipc.wait_for("window_closed", window_id=parent, timeout_ms=250),
                     f"Timeout: window {parent} still open after 250ms")
        assert clients[0].poll() is None and clients[1].poll() is None

        # No-ID targets actual keyboard focus (the dialog), not its owner.
        ipc.focus_window(dialog["id"])
        assert ipc.wait_for("window_focused", window_id=dialog["id"])["condition"] == "window_focused"
        ipc.close_window()
        assert ipc.wait_for("window_closed", window_id=dialog["id"])["condition"] == "window_closed"
        assert {parent, other} <= mapped_ids()
        expect_error(lambda: ipc.close_window(dialog["id"]), f"UnknownWindow: {dialog['id']}")

        # Once the client permits the close, the normal unmap receipt
        # arrives. A subsequent request for that ID is stale.
        marker.unlink()
        ipc.close_window(parent)
        assert ipc.wait_for("window_closed", window_id=parent)["condition"] == "window_closed"
        assert clients[0].wait(timeout=5) == 0
        assert other in mapped_ids()
        expect_error(lambda: ipc.close_window(parent), f"UnknownWindow: {parent}")
        ipc.focus_window(other)
        assert ipc.wait_for("window_focused", window_id=other)["condition"] == "window_focused"
        ipc.close_window()
        assert ipc.wait_for("window_closed", window_id=other)["condition"] == "window_closed"
        assert clients[1].wait(timeout=5) == 0
        assert ipc.wait_for("window_focused")["condition"] == "window_focused"
        expect_error(ipc.close_window, "NoFocusedWindow")
        print("PASS: polite XDG close, confirmation, exact/focused IDs and stale rejection")
    finally:
        for client in clients:
            stop_process(client)


def check_border_policy(tmp, ipc):
    """Border controls frame other applications whatever is saved, live."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
    name = "border-policy-fixture"
    client = subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env)
    try:
        assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
        window_id = next(window["id"] for window in ipc.get_windows() if window["app_id"] == name)

        def frame(controls, saved, rule=""):
            path.write_text(original.replace('window_controls = "border"', f'window_controls = "{controls}"')
                            .replace('other_app_chrome = "always"', f'other_app_chrome = "{saved}"') + rule)
            ipc.reload_config()

        def depth():
            return ipc.get_window_debug(window_id)["frame_border"]

        wait_for(depth, "no rim with Border")
        border = depth()
        # Nothing else redraws here: each change has to repaint by itself.
        frame("buttons", "always")
        wait_for(lambda: 0 < depth() < border, "Buttons kept the control band")
        frame("border", "never")
        wait_for(lambda: depth() == border, "Border did not override the saved Never")
        frame("buttons", "never")
        wait_for(lambda: depth() == 0, "Buttons did not restore the saved Never")
        frame("buttons", "always")
        wait_for(depth, "Always did not restore the rim")
        frame("border", "always", f'\n[[window_rules]]\napp_id = "{name}"\ndecorations = "client"\n')
        wait_for(lambda: depth() == 0, "Border overrode an explicit window rule")
        print("PASS: Border frames other applications live and leaves the saved preference and rules alone")
    finally:
        stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def check_decorations(tmp, ipc):
    """The xdg-decoration answer and the frame follow the shared policy, live."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
    client_side, server_side = 1, 2
    # What each client asks for, then its last answer and whether it has a rim.
    asks = {"absent": "absent", "none": "default", "client": "client", "server": "server",
            "rediwm-server": "server", "rediwm-client": "client", "ruled": "client"}
    clients, logs, ids = {}, {}, {}

    def configure(controls, saved):
        path.write_text(original.replace('window_controls = "border"', f'window_controls = "{controls}"')
                        .replace('other_app_chrome = "always"', f'other_app_chrome = "{saved}"')
                        + '\n[[window_rules]]\napp_id = "ruled"\ndecorations = "server"\n')
        ipc.reload_config()

    def state(name):
        modes = [int(line.split()[1]) for line in logs[name].read_text().splitlines() if line.startswith("decoration ")]
        return modes[-1] if modes else None, ipc.get_window_debug(ids[name])["frame_border"] > 0

    try:
        configure("buttons", "automatic")
        for name, mode in asks.items():
            logs[name] = tmp / f"decoration-{name}.log"
            with logs[name].open("w") as output:
                clients[name] = subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                 env=dict(env, REDIWM_TEST_DECORATION=mode), stdout=output)
            assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
            ids[name] = next(window["id"] for window in ipc.get_windows() if window["app_id"] == name)
        # RediWM applications keep their own header, whose tabs Clint cannot take over.
        fixed = {"rediwm-server": (client_side, True), "rediwm-client": (client_side, False), "ruled": (server_side, True)}
        automatic = {"absent": (None, False), "none": (client_side, False), "client": (client_side, False),
                     "server": (server_side, True), **fixed}
        never = {**automatic, "server": (client_side, False)}
        border = {"absent": (None, True), "none": (server_side, True), "client": (server_side, True),
                  "server": (server_side, True), **fixed}
        for controls, saved, expected in (("buttons", "automatic", automatic), ("border", "automatic", border),
                                          ("buttons", "never", never), ("border", "never", border),
                                          ("buttons", "automatic", automatic)):
            configure(controls, saved)
            for name, want in expected.items():
                try:
                    wait_for(lambda: state(name) == want, "decoration")
                except AssertionError:
                    raise AssertionError(f"{name} with {controls}/{saved}: {state(name)}, expected {want}") from None
        print("PASS: xdg-decoration answers and frames, live, for foreign, RediWM and ruled clients")
    finally:
        for client in clients.values():
            stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def check_titlebar(tmp, ipc):
    """Classic's titlebar on a floating client: geometry, pixels and every action."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")
    name = "titlebar-fixture"
    height = 46  # the default theme's chrome_height
    client = None

    def configure(controls):
        path.write_text(original.replace('window_controls = "border"', f'window_controls = "{controls}"')
                        .replace('other_app_chrome = "always"', 'other_app_chrome = "automatic"'))
        ipc.reload_config()

    def start():
        process = subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", "Titlebar fixture"], env=env)
        assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
        return process, next(window["id"] for window in ipc.get_windows() if window["app_id"] == name)

    def debug():
        return ipc.get_window_debug(window_id)

    def buttons():
        return {w["name"]: w["global_box"] for w in ipc.get_widget_tree(f"window/{window_id}")["widgets"]}

    def center(box):
        return round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] / 2)

    def pixels(box):
        shot = tmp / "titlebar.png"
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            return image.convert("RGB").crop((box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])).tobytes()

    def framed(rim):
        frame = debug()
        chrome, inner = frame["chrome_box"], frame["client_box"]
        return (frame["titlebar_height"], frame["footer_height"], inner["x"] - chrome["x"], inner["y"] - chrome["y"],
                chrome["width"] - inner["width"], chrome["height"] - inner["height"]) == (height, rim, rim, height, 2 * rim, height + rim)

    try:
        configure("buttons")
        client, window_id = start()
        size = debug()["client_box"]["width"], debug()["client_box"]["height"]
        wait_for(lambda: framed(1), "wrong titlebar geometry with Buttons")
        assert set(buttons()) == {"minimize", "maximize", "close"}
        # The titlebar stays with the client when the rim grows, live.
        configure("border")
        wait_for(lambda: framed(debug()["frame_border"]) and debug()["frame_border"] > 1, "wrong titlebar geometry with Border")
        assert set(buttons()) == {"close"}
        configure("buttons")
        wait_for(lambda: framed(1), "Buttons did not restore the titlebar")
        assert (debug()["client_box"]["width"], debug()["client_box"]["height"]) == size

        ipc.move_cursor(1200, 600)
        boxes = buttons()
        idle = {kind: pixels(box) for kind, box in boxes.items()}
        assert all(len(set(shot)) > 1 for shot in idle.values()), "a titlebar button has no glyph"
        lit = {}
        for kind, box in boxes.items():
            ipc.move_cursor(*center(box))
            wait_for(lambda: pixels(box) != idle[kind], f"{kind} does not light under the pointer")
            time.sleep(0.6)  # the fade and glide take a quarter second
            lit[kind] = pixels(box)
        ipc.move_cursor(1200, 600)
        wait_for(lambda: {kind: pixels(box) for kind, box in boxes.items()} == idle, "a button stayed lit")

        # The highlight glides along the buttons: on its way between the outer
        # ones it lights the middle one, which the pointer never touches.
        def glides(source, target):
            ipc.move_cursor(*center(boxes[source]))
            wait_for(lambda: pixels(boxes[source]) == lit[source], f"{source} did not light")
            ipc.move_cursor(*center(boxes[target]))
            passed = False
            deadline = time.monotonic() + 5
            while pixels(boxes[target]) != lit[target]:
                assert time.monotonic() < deadline, f"{target} did not light"
                passed = passed or pixels(boxes["maximize"]) != idle["maximize"]
            wait_for(lambda: pixels(boxes[source]) == idle[source] and pixels(boxes["maximize"]) == idle["maximize"], "the highlight left a trace")
            return passed
        # A slow screenshot can miss a pass of a quarter second.
        assert any([glides("minimize", "close"), glides("close", "minimize"), glides("minimize", "close")]), "the highlight jumped"
        ipc.move_cursor(1200, 600)
        wait_for(lambda: {kind: pixels(box) for kind, box in boxes.items()} == idle, "a button stayed lit")

        before = debug()["chrome_box"]
        grip = before["x"] + before["width"] // 3, before["y"] + height // 2
        ipc.drag(*grip, grip[0] + 90, grip[1] + 60)
        wait_for(lambda: (debug()["chrome_box"]["x"], debug()["chrome_box"]["y"]) == (before["x"] + 90, before["y"] + 60) and framed(1),
                 "dragging the titlebar did not move the window")

        def maximized():
            return next(w for w in ipc.get_windows() if w["id"] == window_id)["is_maximized"]

        floating = debug()["chrome_box"]
        grip = floating["x"] + floating["width"] // 3, floating["y"] + height // 2
        ipc.click_at(*grip)
        ipc.click_at(*grip)
        wait_for(lambda: maximized() and framed(1) and (debug()["chrome_box"]["x"], debug()["chrome_box"]["y"]) == (0, 0) and
                 debug()["chrome_box"]["width"] == 1280, "a double-click on the titlebar did not maximize")
        ipc.click_at(*center(buttons()["maximize"]))
        wait_for(lambda: not maximized() and debug()["chrome_box"] == floating, "Maximize did not restore the window")
        ipc.click_at(*center(buttons()["minimize"]))
        wait_for(lambda: next(w for w in ipc.get_windows() if w["id"] == window_id)["is_minimized"], "Minimize did nothing")
        ipc.action("restore_window", {"id": window_id})
        wait_for(lambda: framed(1), "the titlebar did not come back")
        ipc.click_at(*center(buttons()["close"]))
        assert client.wait(timeout=5) == 0
        # Border keeps Close in the bar.
        configure("border")
        client, window_id = start()
        wait_for(lambda: set(buttons()) == {"close"}, "no Close with Border")
        ipc.click_at(*center(buttons()["close"]))
        assert client.wait(timeout=5) == 0
        print("PASS: Clint titlebar geometry, buttons, hover, move, double-click and live controls")
    finally:
        if client is not None:
            stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def check_titlebar_icon(tmp, ipc):
    """The app icon opens the window menu, below it and for its own window."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")
    clients, ids = [], {}
    # The shared menu's rows: 32 px each, with a separator before Close.
    width, height = 216, 115
    rows = {"minimize": 22, "maximize": 54, "close": 93}

    def window(name):
        return next(w for w in ipc.get_windows() if w["id"] == ids[name])

    def chrome(name):
        return ipc.get_window_debug(ids[name])["chrome_box"]

    def icon(name):
        # 15 px in and 20 px large with the default theme's 46 px bar.
        return chrome(name)["x"] + 25, chrome(name)["y"] + 23

    def picture():
        shot = tmp / "icon-menu.png"
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            return image.convert("RGB")

    def open_menu(name, button=0x110):
        """Presses the icon; returns where the menu appeared."""
        # Raise it first, so that only the menu changes the picture.
        ipc.focus_window(ids[name])
        wait_for(lambda: window(name)["is_focused"], f"{name} was not focused")
        x, y = icon(name)
        ipc.move_cursor(x, y)
        area = x - 40, y + 23, x + 300, y + 200
        wait_for(lambda: picture().crop(area).tobytes() == picture().crop(area).tobytes(), "the window did not settle")
        before = picture().crop(area)
        ipc.click(button)

        def shown():
            box = ImageChops.difference(before, picture().crop(area)).getbbox()
            return box and box[2] - box[0] >= width and box[3] - box[1] >= 100 and box
        wait_for(shown, "the icon did not open the window menu")
        box = shown()
        assert box[2] - box[0] == width and box[0] + area[0] == x - 10, (box, area)
        return x - 10, area[1] + box[3] - height

    def choose(name, action):
        x, y = open_menu(name)
        ipc.click_at(x + 60, y + rows[action])

    try:
        path.write_text(original.replace('window_controls = "border"', 'window_controls = "buttons"')
                        .replace('other_app_chrome = "always"', 'other_app_chrome = "automatic"'))
        ipc.reload_config()
        for name in ("icon-below", "icon-above"):
            clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
            assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
            ids[name] = next(w["id"] for w in ipc.get_windows() if w["app_id"] == name)
            wait_for(lambda: ipc.get_window_debug(ids[name])["titlebar_height"] == 46, f"{name} has no titlebar")
        start = chrome("icon-above")
        grip = start["x"] + start["width"] // 3, start["y"] + 23
        ipc.drag(*grip, grip[0] + 160, grip[1] + 120)
        wait_for(lambda: chrome("icon-above")["x"] == start["x"] + 160, "the window did not move")

        # A second press closes the menu: neither a double-click nor a move.
        placed = {name: chrome(name) for name in ids}
        open_menu("icon-below")
        assert window("icon-below")["is_focused"], "the menu's window is not focused"
        ipc.click_at(*icon("icon-below"))
        open_menu("icon-below", button=0x111)
        ipc.click_at(1200, 600)
        assert placed == {name: chrome(name) for name in ids}, "opening the menu moved a window"

        choose("icon-below", "maximize")
        wait_for(lambda: window("icon-below")["is_maximized"] and chrome("icon-below")["width"] == 1280, "the menu did not maximize")
        choose("icon-below", "maximize")  # now Restore
        wait_for(lambda: chrome("icon-below") == placed["icon-below"], "the menu did not restore")
        choose("icon-below", "minimize")
        wait_for(lambda: window("icon-below")["is_minimized"], "the menu did not minimize")
        ipc.action("restore_window", {"id": ids["icon-below"]})
        wait_for(lambda: window("icon-below")["is_focused"], "the window did not come back")
        choose("icon-below", "close")
        assert clients[0].wait(timeout=5) == 0
        assert clients[1].poll() is None and not window("icon-above")["is_minimized"], "the menu acted on another window"
        print("PASS: the titlebar icon opens the window menu, whose actions reach their own window")
    finally:
        for client in clients:
            stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def check_titlebar_halves(tmp, ipc):
    """Dragged by their titlebars onto the edges, two halves share one seam."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")
    height, rim = 46, 1
    clients, ids = [], {}

    def frame(name):
        debug = ipc.get_window_debug(ids[name])
        chrome, inner = debug["chrome_box"], debug["client_box"]
        # The client always fills what the rim and the titlebar leave.
        settled = inner == {"x": chrome["x"] + rim, "y": chrome["y"] + height,
                            "width": chrome["width"] - 2 * rim, "height": chrome["height"] - height - rim}
        return (chrome["x"], chrome["width"]) if settled and debug["titlebar_height"] == height else None

    try:
        path.write_text(original.replace('window_controls = "border"', 'window_controls = "buttons"')
                        .replace('other_app_chrome = "always"', 'other_app_chrome = "automatic"'))
        ipc.reload_config()
        for name, edge in (("half-left", 0), ("half-right", 1279)):
            clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
            assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
            ids[name] = next(window["id"] for window in ipc.get_windows() if window["app_id"] == name)
            wait_for(lambda: frame(name), f"{name} has no titlebar")
            box = ipc.get_window_debug(ids[name])["chrome_box"]
            ipc.drag(box["x"] + box["width"] // 3, box["y"] + height // 2, edge, 300)
            want = (0, 640) if edge == 0 else (640, 640)
            wait_for(lambda: frame(name) == want, f"{name} did not snap to its half")
        ipc.drag(639, 400, 739, 400)
        wait_for(lambda: (frame("half-left"), frame("half-right")) == ((0, 740), (740, 540)), "the seam did not resize both halves")
        print("PASS: titled halves snap from the titlebar and share one seam")
    finally:
        for client in clients:
            stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def run(outputs):
    with tempfile.TemporaryDirectory(prefix="clint-ipc-") as directory:
        tmp = Path(directory)
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (16, 16), (42, 83, 129)).save(wallpaper)
        process, log = spawn_compositor(tmp, outputs=str(outputs), renderer="pixman",
                                       config_content=f'[compositor]\nxwayland = false\nwallpaper = "{wallpaper}"\nwindow_controls = "border"\nother_app_chrome = "always"\n')
        try:
            assert wayland_display_name(tmp) == "native-ipc-suite"
            with IPCClient(tmp, timeout=15) as ipc:
                assert ipc.get_version() == "0.1.0"
                check_empty_desktop(ipc)
                heads = ipc.get_outputs()
                assert len(heads) == outputs, heads
                assert [(head["name"], head["logical_width"], head["logical_height"]) for head in heads] == [
                    (f"NATIVE-{index+1}", 1280, 720) for index in range(outputs)]
                assert ipc.wait_for("wallpaper_presented", timeout_ms=10000)["condition"] == "wallpaper_presented"
                for head in heads:
                    proof = tmp / (head["name"] + ".png")
                    ipc.screenshot(str(proof), output=head["name"])
                    with Image.open(proof) as image:
                        assert image.size == (1280, 720)
                        assert image.convert("RGB").getpixel((640, 360)) == (42, 83, 129)
                # Sample away from the initial centered software cursor.
                # Sample the already presented scanout, not the screenshot's
                # encoder or the next scene. The fixture is software only;
                # report that fact rather than forge a GPU readback receipt.
                from desktop_zoom import wait_for
                for head in heads:
                    def presented_sample():
                        try:
                            return ipc.sample_pixels(400, 300, 2, 2, output=head["name"])
                        except IPCError as error:
                            if str(error) != "CaptureUnavailable":
                                raise
                            return False
                    result = wait_for(presented_sample, "presented synthetic front was unavailable")
                    # The wallpaper is constant across these four pixels.
                    assert result and result["output"] == head["name"], result
                    assert result["x"] == 400 and result["y"] == 300
                    assert result["width"] == 2 and result["height"] == 2
                    assert result["pixels"] == [0xff2a5381] * 4 and not result["gpu_readback"], result
                for args, expected in (({"x": -1, "y": 0}, "InvalidCoordinates"),
                                       ({"x": 1279, "y": 719, "width": 2}, "InvalidCoordinates"),
                                       ({"x": 0, "y": 0, "output": "MISSING"}, "UnknownOutput")):
                    try:
                        ipc.action("sample_pixels", args)
                    except IPCError as error:
                        assert str(error) == expected, error
                    else:
                        raise AssertionError(f"sample accepted {args}")
                print("PASS: private present-only software sampling, both output names and bounded crop")
                # The scene query does not move the pointer or repaint.
                for head in heads:
                    hit = ipc.hit_test(640, 360, output=head["name"])
                    assert hit["target_type"] == "desktop" and hit["window_id"] is None, hit
                    assert (hit["layout_x"], hit["layout_y"]) == (head["x"] + 640, head["y"] + 360)
                if outputs == 1:
                    check_settings(ipc)
                    check_focus(tmp, ipc)
                    check_close(tmp, ipc)
                    check_border_policy(tmp, ipc)
                    check_decorations(tmp, ipc)
                    check_titlebar(tmp, ipc)
                    check_titlebar_halves(tmp, ipc)
                    check_titlebar_icon(tmp, ipc)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    for count in (1, 2):
        run(count)
    print("PASS: shared IPC launcher against actual one- and two-output Clint")
