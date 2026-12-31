"""Prove that a Classic test's public launch/client helpers drive Clint."""
import os
import json
from pathlib import Path
import sys
import tempfile
import tomllib
import subprocess

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ipc_automation import check_empty_desktop
from xwayland_support import wayland_display_name
from PIL import Image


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
            assert depth > 0 and debug["titlebar_height"] == depth and debug["footer_height"] == depth, debug
            assert chrome == {"x": client["x"] - depth, "y": client["y"] - depth,
                              "width": client["width"] + 2 * depth, "height": client["height"] + 2 * depth}, debug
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
        check_window_actions(ipc, ids)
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
def check_window_actions(ipc, ids):
    """Use real native mapped toplevels and shared v1 semantic actions."""
    from desktop_zoom import wait_for
    a, b = ids["focus-fixture-a"], ids["focus-fixture-b"]

    def window(wid):
        return next(row for row in ipc.get_windows() if row["id"] == wid)

    def focused(wid):
        assert ipc.wait_for("window_focused", window_id=wid)["condition"] == "window_focused"

    def closed(wid):
        assert ipc.wait_for("window_closed", window_id=wid)["condition"] == "window_closed"

    ipc.action("maximize_window", {"id": a})
    wait_for(lambda: window(a)["is_maximized"], "maximize did not reach native window")
    ipc.action("maximize_window", {"id": a})  # idempotent, not a toggle
    assert window(a)["is_maximized"]
    ipc.action("restore_window", {"id": a})
    wait_for(lambda: not window(a)["is_maximized"], "restore did not leave maximize")
    ipc.action("minimize_window", {"id": a})
    wait_for(lambda: window(a)["is_minimized"], "minimize did not reach native window")
    ipc.action("restore_window", {"id": a})
    focused(a)
    assert not window(a)["is_minimized"]

    ipc.action("fullscreen_window", {"id": a})
    wait_for(lambda: window(a)["placement"] == "fullscreen", "fullscreen did not reach native window")
    ipc.action("restore_window", {"id": a})
    wait_for(lambda: window(a)["placement"] != "fullscreen", "restore did not leave fullscreen")

    # Classic move_to_workspace follows the named window, even when unfocused.
    ipc.action("move_to_workspace", {"id": b, "workspace": 2})
    assert window(b)["workspace_id"] == 2
    focused(b)
    ipc.action("switch_workspace", {"workspace": 1})
    assert any(row["id"] == 1 and row["is_focused"] for row in ipc.get_workspaces())
    ipc.action("switch_workspace", {"workspace": 2})
    assert any(row["id"] == 2 and row["is_focused"] for row in ipc.get_workspaces())
    ipc.focus_window(b)
    focused(b)
    ipc.action("move_to_workspace", {"id": b, "workspace": 1})
    assert window(b)["workspace_id"] == 1
    ipc.action("switch_workspace", {"workspace": 1})
    ipc.focus_window(b)
    ipc.action("close_window", {"id": b})
    closed(b)
    ipc.action("close_window", {"id": a})
    closed(a)

    for command in ("maximize_window", "minimize_window", "restore_window", "close_window"):
        try:
            ipc.action(command, {"id": a})
        except IPCError as error:
            assert "UnknownWindow" in str(error), error
        else:
            raise AssertionError(f"{command} accepted a stale mapping")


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
                caps = ipc.get_capabilities()
                assert len(caps) == len(set(caps)), caps
                assert {"focus_window", "close_window", "wait_for", "move_cursor", "screenshot"} <= set(caps), caps
                assert "get_widget_tree" in caps and "event_stream" in caps, caps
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
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode

def check_normal_window_events(tmp, ipc, stream, initial, clients, env):
    from desktop_zoom import wait_for
    last_seq = initial["seq"]

    def event(peer, name, predicate=lambda _: True, *, primary=True, only=None):
        nonlocal last_seq
        for _ in range(128):
            msg = json.loads(peer.reader.readline())
            tag, value = next(iter(msg.items()))
            if primary:
                assert value["seq"] > last_seq and value["session_id"] == initial["session_id"], msg
                last_seq = value["seq"]
            if only is not None and tag in ("WindowChanged", "WindowMoved", "WindowOpened", "WindowClosed"):
                assert value.get("window", {}).get("id", value.get("id")) == only, msg
            if tag == name and predicate(value):
                return value
        raise AssertionError(f"missing event {name}")

    ids = {}
    for name in ("focus-fixture-a", "focus-fixture-b"):
        clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
        opened = event(stream, "WindowOpened", lambda v: v["window"]["app_id"] == name)
        ids[name] = opened["window"]["id"]
        assert ipc.wait_for("window_mapped", window_id=ids[name])["condition"] == "window_mapped"
    a, b = ids["focus-fixture-a"], ids["focus-fixture-b"]

    def window(wid):
        return next(row for row in ipc.get_windows() if row["id"] == wid)

    def settled_action(command, params):
        def attempt():
            try:
                ipc.action(command, params)
                return True
            except IPCError as error:
                if str(error) != "Busy":
                    raise
                return False
        wait_for(attempt, f"{command} never became ready")

    # Focus ordering and coordinate/output placement must reach native state;
    # a second filtered subscription must not receive the other window's move.
    ipc.focus_window(b)
    wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == b, "ordinary IPC focus of second window failed")
    ipc.focus_window(a)
    event(stream, "WindowFocused", lambda v: v["id"] == a)
    wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == a, "ordinary IPC focus failed")
    with IPCClient(tmp, timeout=10) as filtered:
        filtered.query("event_stream", {"events": ["window_changed", "window_moved"], "window_id": b})
        snap = json.loads(filtered.reader.readline())["StateSnapshot"]
        assert {w["id"] for w in snap["windows"]} == {a, b}
        settled_action("set_window_size", {"id": a, "width": 520, "height": 300})
        assert ipc.wait_for("window_geometry_settled", window_id=a)["condition"] == "window_geometry_settled"
        wait_for(lambda: (window(a)["width"], window(a)["height"]) == (520, 300), "native size configure did not commit")
        ipc.action("set_always_on_top", {"id": a, "enabled": True})
        event(stream, "WindowChanged", lambda v: v["window"]["id"] == a and v["window"].get("is_always_on_top"))
        ipc.focus_window(b)
        wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == b, "pin incorrectly stole keyboard focus")
        assert window(a).get("is_always_on_top")
        ipc.action("set_always_on_top", {"id": a, "enabled": False})
        wait_for(lambda: not window(a).get("is_always_on_top"), "unpin did not apply")
        ipc.focus_window(a)
        settled_action("move_window_to", {"id": a, "x": 90, "y": 120})
        assert ipc.wait_for("window_geometry_settled", window_id=a)["condition"] == "window_geometry_settled"
        event(stream, "WindowMoved", lambda v: v["id"] == a and (v["x"], v["y"]) == (90, 120))
        assert (window(a)["x"], window(a)["y"]) == (90, 120)
        original = ipc.get_window_debug(b)
        # Placement may already have chosen the second display. Test an actual transfer.
        target = next(head for head in ipc.get_outputs() if head["name"] not in original["outputs"])
        settled_action("move_window_to", {"id": b, "output": target["name"]})
        event(stream, "WindowMoved", lambda v: v["id"] == b)
        moved = event(filtered, "WindowMoved", primary=False, only=b)
        assert moved["id"] == b
        assert target["x"] <= window(b)["x"] < target["x"] + target["logical_width"]
        assert ipc.get_window_debug(b)["outputs"] == [target["name"]]
        settled_action("undo", {})
        ipc.wait_for("window_geometry_settled", window_id=b)
        restored = ipc.get_window_debug(b)
        assert restored["client_box"] == original["client_box"] and restored["outputs"] == original["outputs"]
        assert ipc.get_focused_window()["id"] == a
        assert "set_window_zoom" not in ipc.get_capabilities()

    # The supported modes really change native workspace state.
    ipc.action("set_desktop_mode", {"mode": "tiling", "persist": False})
    wait_for(lambda: any(w["id"] == 1 and w["layout"] == "split" for w in ipc.get_workspaces()), "tiling did not apply")
    wait_for(lambda: all(w["placement"] == "automatic" for w in ipc.get_windows()), "native split never arranged windows")
    ipc.action("set_window_gap", {"gap": 19, "persist": False})
    wait_for(lambda: any(w["id"] == 1 and w["window_gap"] == 19 for w in ipc.get_workspaces()), "gap did not apply")
    ipc.action("tiling_action", {"id": a, "action": "toggle_floating"})
    wait_for(lambda: window(a)["placement"] == "floating", "native window did not float")
    ipc.action("tiling_action", {"id": a, "action": "toggle_floating"})
    wait_for(lambda: window(a)["placement"] == "automatic", "native window did not rejoin split")
    ipc.action("tiling_action", {"action": "toggle_workspace_tiling"})
    wait_for(lambda: any(w["id"] == 1 and w["layout"] == "floating" for w in ipc.get_workspaces()), "workspace toggle did not apply")
    ipc.action("tiling_action", {"action": "toggle_workspace_tiling"})
    wait_for(lambda: any(w["id"] == 1 and w["layout"] == "split" for w in ipc.get_workspaces()), "workspace toggle did not restore split")
    ipc.action("set_workspace_layout", {"workspace": 1, "layout": "floating"})
    wait_for(lambda: any(w["id"] == 1 and w["layout"] == "floating" for w in ipc.get_workspaces()), "floating layout did not apply")
    ipc.action("set_workspace_layout", {"workspace": 1, "layout": "default"})
    wait_for(lambda: any(w["id"] == 1 and w["layout"] == "split" for w in ipc.get_workspaces()), "default split did not apply")
    ipc.action("set_desktop_mode", {"mode": "classic", "persist": False})
    wait_for(lambda: all(w["placement"] == "floating" for w in ipc.get_windows()), "return to Classic did not restore floating placement")
    for params in ({"mode": "canvas", "persist": False}, {"mode": "canvas", "persist": True}):
        try:
            ipc.action("set_desktop_mode", params)
        except IPCError as error:
            assert str(error) == "Unsupported", error
        else:
            raise AssertionError("unsupported desktop mode acknowledged")
    check_window_actions(ipc, ids)
    closed = {event(stream, "WindowClosed")["id"] for _ in range(2)}
    assert closed == {a, b}, closed


def run_semantic_only():
    """Production semantic IPC must work with the automation switch off."""
    from desktop_zoom import build_client, wait_for
    with tempfile.TemporaryDirectory(prefix="clint-ipc-normal-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, renderer="pixman", outputs="2",
                                       config_content='[compositor]\nxwayland = false\n[input]\nxkb_layout = "us,de"\n',
                                       env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        clients = []
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=15) as ipc:
                caps = ipc.get_capabilities()
                assert {"capabilities", "describe_ipc", "get_runtime_info", "get_keyboard_layouts", "get_input_sources",
                        "focus_window", "close_window", "move_to_workspace", "set_window_size", "set_always_on_top",
                        "set_output_config"} <= set(caps), caps
                desc = ipc.query("describe_ipc")
                runtime = ipc.query("get_runtime_info")
                assert desc["renderer"] == runtime["renderer"] == "pixman"
                assert runtime["wlroots_version"] == "none" and runtime["compositor"] == "rediwm-clint"
                assert {c["name"] for c in desc["commands"]} == set(caps), desc
                assert ipc.action("get_camera")["zoom_percent"] == 100
                layouts = ipc.query("get_keyboard_layouts")
                sources = ipc.query("get_input_sources")
                assert len(layouts["names"]) == 2 and [r["id"] for r in sources["sources"][:2]] == ["us", "de"], (layouts, sources)
                ipc.action("switch_layout", {"layout": 1})
                wait_for(lambda: ipc.query("get_keyboard_layouts")["current_idx"] == 1, "keyboard group did not switch")
                ipc.action("switch_input_source", {"source": 0})
                wait_for(lambda: ipc.query("get_input_sources")["active"] == 0, "input source did not switch")
                assert "wait_for" in caps
                assert not ({"wait_for_frame", "click", "key", "move_cursor", "screenshot"} & set(caps)), caps
                for command, operation in (("move_cursor", lambda: ipc.move_cursor(1, 2)),
                                           ("wait_for_frame", lambda: ipc.wait_for_frame(timeout_ms=50)),
                                           ("wallpaper wait", lambda: ipc.wait_for("wallpaper_presented", timeout_ms=50))):
                    try:
                        operation()
                    except IPCError as error:
                        assert str(error) == "Unsupported", error
                    else:
                        raise AssertionError(f"{command} available without automation")
                with IPCClient(tmp, timeout=10) as stream:
                    stream.query("event_stream")
                    initial = json.loads(stream.reader.readline())["StateSnapshot"]
                    assert initial["windows"] == [] and len(initial["outputs"]) == 2, initial
                    assert initial["session_id"]
                    check_normal_window_events(tmp, ipc, stream, initial, clients, env)

        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    for count in (1, 2):
        run(count)
    run_semantic_only()
    print("PASS: real Clint semantic IPC, geometry, layouts, tiling controls and window event streams with automation off")
