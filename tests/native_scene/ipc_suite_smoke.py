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
    # Clint draws the titlebar, above the window's own box: Settings has all of it.
    debug = ipc.get_window_debug(window["id"])
    assert debug["decoration_mode"] == "server" and debug["titlebar_height"] == header, debug
    assert debug["chrome_box"]["y"] == window["y"] - header, debug
    assert panel["box"] == debug["client_box"] == {key: window[key] for key in ("x", "y", "width", "height")}, panel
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
        # RediWM applications get what they ask for, whatever the setting for other applications.
        fixed = {"rediwm-server": (server_side, True), "rediwm-client": (client_side, False), "ruled": (server_side, True)}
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
    # Without a chrome_height of the user or of a theme pack, the bar follows
    # the window controls.
    automatic = {"buttons": 46, "border": 42}
    height = automatic["buttons"]
    client = None

    def configure(controls, theme=""):
        path.write_text(original.replace('window_controls = "border"', f'window_controls = "{controls}"')
                        .replace('other_app_chrome = "always"', 'other_app_chrome = "automatic"') + theme)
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

    def frame_pixels(boxes):
        # Every reference is sampled from the same published frame.
        shot = tmp / "titlebar.png"
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            rgb = image.convert("RGB")
            return {kind: rgb.crop((box["x"], box["y"], box["x"] + box["width"],
                                    box["y"] + box["height"])).tobytes()
                    for kind, box in boxes.items()}

    def pixels(box):
        return frame_pixels({"button": box})["button"]

    def framed(rim, height=height):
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
        # The titlebar stays with the client when the rim grows and the bar
        # changes its height, live. The client keeps its size.
        def keeps_client():
            return (debug()["client_box"]["width"], debug()["client_box"]["height"]) == size

        def bordered(height):
            rim = debug()["frame_border"]
            return rim > 1 and framed(rim, height) and keeps_client()

        configure("border")
        wait_for(lambda: bordered(automatic["border"]), "wrong titlebar geometry with Border")
        assert set(buttons()) == {"close"}
        # A height that the user has set holds with either controls.
        explicit = "\n[theme]\nchrome_height = 52\n"
        configure("border", explicit)
        wait_for(lambda: bordered(52), "Border did not take the explicit height")
        configure("buttons", explicit)
        wait_for(lambda: framed(1, 52) and keeps_client(), "Buttons did not keep the explicit height")
        configure("buttons")
        wait_for(lambda: framed(1) and keeps_client(), "Buttons did not restore the titlebar")

        ipc.move_cursor(1200, 600)
        # Live reload can settle the frame geometry before its translucent
        # background has been presented. Wait for the current wallpaper
        # revision and the XDG client's acknowledged geometry, then let any
        # prior hover/focus fade retire before taking an untouched reference.
        ipc.wait_for("wallpaper_presented", timeout_ms=10000)
        ipc.wait_for("window_geometry_settled", window_id=window_id, timeout_ms=10000)
        ipc.wait_for("window_focused", window_id=window_id, timeout_ms=10000)
        time.sleep(0.6)
        boxes = buttons()
        idle = frame_pixels(boxes)
        time.sleep(0.3)
        assert frame_pixels(boxes) == idle, "idle titlebar changed without input"
        assert all(len(set(shot)) > 1 for shot in idle.values()), "a titlebar button has no glyph"
        lit = {}
        for kind, box in boxes.items():
            ipc.move_cursor(*center(box))
            wait_for(lambda: pixels(box) != idle[kind], f"{kind} does not light under the pointer")
            time.sleep(0.6)  # the fade and glide take a quarter second
            lit[kind] = pixels(box)
        ipc.move_cursor(1200, 600)
        def await_idle():
            try:
                wait_for(lambda: frame_pixels(boxes) == idle, "a button stayed lit")
            except AssertionError:
                actual = frame_pixels(boxes)
                differences = {kind: sum(a != b for a, b in zip(actual[kind], idle[kind]))
                               for kind in boxes}
                raise AssertionError(f"titlebar failed to return to idle: changed RGB bytes={differences}, "
                                     f"current boxes={buttons()}, reference boxes={boxes}, "
                                     f"window={debug()}") from None

        await_idle()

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
        await_idle()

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


def check_window_menu(tmp, ipc):
    """Classic's window menu from the titlebar's icon and from the taskbar."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")
    clients, ids = {}, {}
    plain = ("always_on_top", "close", "force_close")
    tiled = ("float", "always_float_app") + plain

    def start(name):
        clients[name] = subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env)
        assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
        ids[name] = next(w["id"] for w in ipc.get_windows() if w["app_id"] == name)

    def window(name):
        return next(w for w in ipc.get_windows() if w["id"] == ids[name])

    def chrome(name):
        return ipc.get_window_debug(ids[name])["chrome_box"]

    def icon(name):
        # 15 px in and 20 px large with the default theme's 46 px bar.
        return chrome(name)["x"] + 25, chrome(name)["y"] + 23

    def chip(name):
        box = next(w["global_box"] for w in ipc.get_widget_tree("taskbar")["widgets"] if w["role"] == "chip" and str(ids[name]) in w["path"])
        return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2

    def focus(name):
        ipc.focus_window(ids[name])
        wait_for(lambda: window(name)["is_focused"], f"{name} was not focused")

    def picture():
        shot = tmp / "window-menu.png"
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            return image.convert("RGB")

    def open_at(point, corner, button, rows):
        """Presses `point`; `corner(size)` is where the menu must appear."""
        size = 216 if rows == plain else 248, 12 + 32 * len(rows) + 7 * (len(rows) - 1)
        x, y = corner(size)
        area = x - 20, y, x + size[0] + 20, y + size[1]
        ipc.move_cursor(*point)
        wait_for(lambda: picture().crop(area).tobytes() == picture().crop(area).tobytes(), "the desktop did not settle")
        before = picture().crop(area)
        ipc.click(button)
        wait_for(lambda: ImageChops.difference(before, picture().crop(area)).getbbox() == (20, 0, 20 + size[0], size[1]),
                 f"no menu of {size} at {(x, y)}")
        # A row is 32 px high, with 7 px to the next.
        return {action: (x + 60, y + 22 + 39 * index) for index, action in enumerate(rows)}

    def icon_menu(name, button=0x110):
        focus(name)
        x, y = icon(name)
        return open_at((x, y), lambda size: (x - 10, y + 14), button, plain)

    def chip_menu(name, rows=plain):
        x, y = chip(name)
        top = next(w["global_box"]["y"] for w in ipc.get_widget_tree("taskbar")["widgets"] if w["role"] == "taskbar")
        return open_at((x, y), lambda size: (min(x, 1280 - size[0]), top - 4 - size[1]), 0x111, rows)

    def on_top():
        # Both windows cover this point.
        box = chrome("menu-above")
        return ipc.hit_test(box["x"] + 60, box["y"] + 60)["window_id"]

    try:
        path.write_text(original.replace('window_controls = "border"', 'window_controls = "buttons"')
                        .replace('other_app_chrome = "always"', 'other_app_chrome = "automatic"'))
        ipc.reload_config()
        for name in ("menu-below", "menu-above"):
            start(name)
            wait_for(lambda: ipc.get_window_debug(ids[name])["titlebar_height"] == 46, f"{name} has no titlebar")
        box = chrome("menu-above")
        grip = box["x"] + box["width"] // 3, box["y"] + 23
        ipc.drag(*grip, grip[0] + 160, grip[1] + 120)
        wait_for(lambda: chrome("menu-above")["x"] == box["x"] + 160, "the window did not move")

        # A second press on the icon, a press outside and Escape only close it.
        placed = {name: chrome(name) for name in ids}
        icon_menu("menu-below")
        ipc.click_at(*icon("menu-below"))
        icon_menu("menu-below", button=0x111)
        ipc.click_at(1200, 600)
        icon_menu("menu-below")
        ipc.key_down_up(1)
        assert placed == {name: chrome(name) for name in ids}, "opening the menu moved a window"
        assert len(ipc.get_windows()) == 2 and not window("menu-below").get("is_always_on_top")

        ipc.click_at(*icon_menu("menu-below")["always_on_top"])
        wait_for(lambda: window("menu-below").get("is_always_on_top"), "Always on Top did nothing")
        focus("menu-above")
        assert on_top() == ids["menu-below"], "a raised window covers one Always on Top"
        # Switched off from the taskbar, it goes under the active window.
        ipc.click_at(*chip_menu("menu-below")["always_on_top"])
        wait_for(lambda: not window("menu-below").get("is_always_on_top") and on_top() == ids["menu-above"], "the window did not go under the active one")
        assert window("menu-above")["is_focused"], "the taskbar menu moved the focus"

        # Only the window's own client is ended.
        ipc.click_at(*icon_menu("menu-below")["force_close"])
        assert clients["menu-below"].wait(timeout=5) == -9
        assert clients["menu-above"].poll() is None
        # A menu whose window is gone acts on nothing.
        start("menu-below")
        wait_for(lambda: ipc.get_window_debug(ids["menu-below"])["titlebar_height"] == 46, "no titlebar")
        rows = icon_menu("menu-below")
        clients["menu-below"].kill()
        wait_for(lambda: len(ipc.get_windows()) == 1, "the killed window stayed")
        ipc.click_at(*rows["force_close"])
        ipc.click_at(*rows["close"])
        assert clients["menu-above"].poll() is None and window("menu-above")

        path.write_text(path.read_text().replace("[compositor]\n", '[compositor]\ndesktop_mode = "tiling"\n', 1))
        ipc.reload_config()
        wait_for(lambda: window("menu-above")["placement"] == "automatic", "the window did not tile")
        ipc.click_at(*chip_menu("menu-above", tiled)["float"])
        wait_for(lambda: window("menu-above")["placement"] == "floating", "the menu did not float the window")
        ipc.click_at(*chip_menu("menu-above", tiled)["float"])
        wait_for(lambda: window("menu-above")["placement"] == "automatic", "the menu did not tile the window")
        ipc.click_at(*chip_menu("menu-above", tiled)["close"])
        assert clients["menu-above"].wait(timeout=5) == 0
        print("PASS: Classic's window menu, from the titlebar and the taskbar, acts on its own window only")
    finally:
        for client in clients.values():
            stop_process(client)
        path.write_text(original)
        ipc.reload_config()


def check_animation_settings(tmp, outputs):
    """[animations] at startup and on reload, seen on the titlebar's buttons."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    # The bar lets the wallpaper through, so it must be there before the first
    # picture.
    wallpaper = tmp / "wallpaper.png"
    Image.new("RGB", (16, 16), (42, 83, 129)).save(wallpaper)
    base = f'[compositor]\nxwayland = false\nwallpaper = "{wallpaper}"\nwindow_controls = "buttons"\n'
    process, log = spawn_compositor(tmp, outputs=str(outputs), renderer="pixman", config_content=base + "[animations]\nenabled = false\n")
    path = tmp / "rediwm-config.toml"
    original = path.read_text()
    assert original.count("enabled = false\n") == 1, original
    client = None
    try:
        with IPCClient(tmp, timeout=15) as ipc:
            ipc.wait_for("wallpaper_presented", timeout_ms=10000)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")
            client = subprocess.Popen([str(tmp / "client"), "--app-id", "animated"], env=env)
            ipc.wait_for("window_mapped", app_id="animated")
            window_id = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "animated")
            wait_for(lambda: len(ipc.get_widget_tree(f"window/{window_id}")["widgets"]) == 3, "no titlebar")
            boxes = {w["name"]: w["global_box"] for w in ipc.get_widget_tree(f"window/{window_id}")["widgets"]}

            def pixels(kind):
                box, shot = boxes[kind], tmp / "animated.png"
                shot.unlink(missing_ok=True)
                ipc.screenshot(str(shot))
                with Image.open(shot) as image:
                    return image.convert("RGB").crop((box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])).tobytes()

            def hover(kind):
                ipc.move_cursor(boxes[kind]["x"] + 17, boxes[kind]["y"] + 17)

            def configure(settings):
                ipc.move_cursor(1200, 600)
                path.write_text(original.replace("enabled = false\n", settings))
                ipc.reload_config()

            def first_change(kind):
                """The first picture that differs from the idle button."""
                hover(kind)
                wait_for(lambda: pixels(kind) != idle[kind], f"{kind} did not light")
                return pixels(kind)

            ipc.move_cursor(1200, 600)
            idle = {kind: pixels(kind) for kind in boxes}
            lit = {kind: first_change(kind) for kind in boxes}
            time.sleep(0.6)
            assert pixels("close") == lit["close"], "animations = false at startup still animated"
            # Ten times slower: under way for seconds, through the middle button.
            configure("speed = 0.1\n")
            wait_for(lambda: pixels("close") == idle["close"], "the button stayed lit")
            assert first_change("minimize") != lit["minimize"], "speed had no effect"
            wait_for(lambda: pixels("minimize") == lit["minimize"], "the slow fade did not finish", timeout=10)
            hover("close")
            wait_for(lambda: pixels("maximize") != idle["maximize"], "the slow glide passed no button")
            # Reduced motion: the highlight fades in place, and never travels.
            configure('speed = 0.1\nreduced_motion = "on"\n')
            wait_for(lambda: all(pixels(kind) == idle[kind] for kind in boxes), "a button stayed lit", timeout=10)
            hover("minimize")
            wait_for(lambda: pixels("minimize") == lit["minimize"], "minimize did not light", timeout=10)
            hover("close")
            wait_for(lambda: pixels("close") == lit["close"], "reduced motion still glides", timeout=0.6)
            assert pixels("maximize") == idle["maximize"]
        print("PASS: animations off, slower and reduced, at startup and on reload")
    finally:
        if client is not None:
            stop_process(client)
        stop_process(process)
        log.close()


def check_app_choices(tmp):
    """The window menu's choices for an app: applied, saved, forgotten, refused."""
    from desktop_zoom import build_client, wait_for
    build_client(tmp)
    apps = "org.example.ChoiceOne", "org.example.ChoiceTwo"
    saved = tmp / "state/rediwm/app_float"
    config = '[compositor]\nxwayland = false\ndesktop_mode = "tiling"\n'

    def session(body, outputs="1"):
        process, log = spawn_compositor(tmp, outputs=outputs, renderer="pixman", config_content=config)
        clients = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp), REDIWM_TEST_DECORATION="server")

                def launch(app_id):
                    known = {w["id"] for w in ipc.get_windows()}
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", app_id], env=env))
                    return wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["id"] not in known), None), f"{app_id} did not map")

                def placed(window_id, expected):
                    wait_for(lambda: next(w for w in ipc.get_windows() if w["id"] == window_id)["placement"] == expected, f"window {window_id} is not {expected}")

                def choose(window_id, rows, action):
                    """Picks `action` in the taskbar's menu, which must have `rows` rows."""
                    widgets = ipc.get_widget_tree("taskbar")["widgets"]
                    chip = next(w["global_box"] for w in widgets if w["path"] == f"taskbar/window/{window_id}")
                    x = chip["x"] + chip["width"] // 2
                    y = widgets[0]["global_box"]["y"] - 4 - (12 + 39 * rows - 7) + 22 + 39 * action
                    ipc.click_at(x, chip["y"] + chip["height"] // 2, 0x111)
                    ipc.click_at(min(x, 1280 - 248) + 60, y)

                body(ipc, launch, placed, choose)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()

    def lines():
        return sorted(line.split("\t")[1] for line in saved.read_text().splitlines())

    def picture(ipc):
        shot = tmp / "choice.png"
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            return image.convert("RGB").crop((440, 500, 840, 670))

    def first(ipc, launch, placed, choose):
        one, two = (launch(app) for app in apps)
        placed(one, "automatic")
        placed(two, "automatic")
        ipc.move_cursor(1270, 10)
        # Float, Always float this app, Always on Top, Close, Force Close.
        choose(one, 5, 1)
        placed(one, "floating")
        placed(two, "automatic")
        assert lines() == ["1"] and saved.stat().st_mode & 0o777 == 0o600
        # The app's next window too, and no app's name on disk.
        placed(launch(apps[0]), "floating")
        assert not any(b"Choice" in path.read_bytes() for path in (saved, saved.with_name("app_key")))
        # Tile, Always tile this app, Forget choice for this app, and the rest.
        choose(one, 6, 1)
        placed(one, "automatic")
        assert lines() == ["0"]
        choose(two, 5, 1)
        placed(two, "floating")
        assert lines() == ["0", "1"]

    def second(ipc, launch, placed, choose):
        # Read again at the next start.
        one, two = (launch(app) for app in apps)
        placed(one, "automatic")
        placed(two, "floating")
        choose(two, 6, 2)
        placed(two, "automatic")
        assert lines() == ["0"], "forgetting one app touched the other"
        # What cannot be saved is not applied either.
        before = saved.read_bytes()
        saved.parent.chmod(0o500)
        try:
            choose(two, 5, 1)
            wait_for(lambda: "could not persist app placement" in (tmp / "compositor.log").read_text(errors="replace"), "no word of the failed save")
            placed(two, "automatic")
        finally:
            saved.parent.chmod(0o700)
        assert saved.read_bytes() == before
        choose(two, 5, 1)
        placed(two, "floating")
        # Once the window rests, only the notice still leaves the picture.
        time.sleep(0.5)
        shown = picture(ipc)
        wait_for(lambda: ImageChops.difference(shown, picture(ipc)).getbbox(), "no notice", timeout=5)

    def keys_and_ipc(ipc, launch, placed, choose):
        # Both apps start with a saved choice: tiled and floating.
        one, two = (launch(app) for app in apps)
        placed(one, "automatic")
        placed(two, "floating")

        def pick(window_id, action):
            ipc.action("tiling_action", {"action": action, "id": window_id})

        pick(one, "always_float_app")
        placed(one, "floating")
        assert lines() == ["1", "1"]
        pick(two, "always_tile_app")
        placed(two, "automatic")
        placed(one, "floating")
        pick(one, "forget_app_floating")
        placed(one, "automatic")
        assert lines() == ["0"]
        # A window the user tiles by hand keeps that over its app's choice.
        pick(one, "always_float_app")
        placed(one, "floating")
        pick(one, "toggle_floating")
        placed(one, "automatic")
        pick(one, "always_float_app")
        placed(launch(apps[0]), "floating")
        placed(one, "automatic")
        try:
            pick(987654, "always_float_app")
        except IPCError as error:
            assert "UnknownWindow" in str(error), error
        else:
            raise AssertionError("a choice for a window that is gone was taken")
        # Super+Shift+V, for the focused window's app only.
        pick(one, "forget_app_floating")
        wait_for(lambda: lines() == ["0"], "the choice was not forgotten")
        ipc.focus_window(two)
        for code, down in ((125, True), (42, True), (47, True), (47, False), (42, False), (125, False)):
            ipc.key(code, down)
        placed(two, "floating")
        assert lines() == ["1"]

    def second_display(ipc, launch, placed, choose):
        one = launch(apps[0])
        placed(one, "automatic")
        ipc.action("tiling_action", {"action": "toggle_floating", "id": one})
        placed(one, "floating")
        left, right = sorted(ipc.get_outputs(), key=lambda output: output["x"])
        ipc.action("move_window_to", {"id": one, "x": right["x"] + 100, "y": 100})
        wait_for(lambda: ipc.get_window_debug(one)["chrome_box"]["x"] >= right["x"], "the window did not move over")
        ipc.move_cursor(left["x"] + 10, 10)
        time.sleep(0.5)

        def bottom(output):
            shot = tmp / "choice.png"
            shot.unlink(missing_ok=True)
            ipc.screenshot(str(shot), output=output["name"])
            with Image.open(shot) as image:
                width, height = image.size
                return image.convert("RGB").crop((width // 2 - 180, height - 110, width // 2 + 180, height))

        rest = bottom(left), bottom(right)
        ipc.action("tiling_action", {"action": "always_float_app", "id": one})
        wait_for(lambda: ImageChops.difference(rest[1], bottom(right)).getbbox(), "no notice on the window's display", timeout=5)
        assert not ImageChops.difference(rest[0], bottom(left)).getbbox(), "the notice is on the other display too"
        wait_for(lambda: not ImageChops.difference(rest[1], bottom(right)).getbbox(), "the notice stayed", timeout=5)

    session(first)
    session(second)
    session(keys_and_ipc)
    session(second_display, outputs="2")
    print("PASS: choices for an app are saved by app, survive a restart and are refused whole")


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
                    check_window_menu(tmp, ipc)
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
    with tempfile.TemporaryDirectory(prefix="clint-ipc-") as directory:
        check_animation_settings(Path(directory), 1)
    with tempfile.TemporaryDirectory(prefix="clint-ipc-") as directory:
        check_app_choices(Path(directory))
    print("PASS: shared IPC launcher against actual one- and two-output Clint")
