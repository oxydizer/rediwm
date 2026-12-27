"""Prove that a Classic test's public launch/client helpers drive Clint."""
import os
from pathlib import Path
import sys
import tempfile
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
    finally:
        for client in clients:
            stop_process(client)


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
                # The scene query does not move the pointer or repaint.
                for head in heads:
                    hit = ipc.hit_test(640, 360, output=head["name"])
                    assert hit["target_type"] == "desktop" and hit["window_id"] is None, hit
                    assert (hit["layout_x"], hit["layout_y"]) == (head["x"] + 640, head["y"] + 360)
                if outputs == 1:
                    check_focus(tmp, ipc)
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
