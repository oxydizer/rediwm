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
        for name in ("focus-fixture-a", "focus-fixture-b", "focus-fixture-a"):
            ipc.focus_window(ids[name])
            assert ipc.wait_for("window_focused", window_id=ids[name])["condition"] == "window_focused"
            assert ipc.get_focused_window()["id"] == ids[name]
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


def run(outputs):
    with tempfile.TemporaryDirectory(prefix="clint-ipc-") as directory:
        tmp = Path(directory)
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (16, 16), (42, 83, 129)).save(wallpaper)
        process, log = spawn_compositor(tmp, outputs=str(outputs), renderer="pixman",
                                       config_content=f'[compositor]\nxwayland = false\nwallpaper = "{wallpaper}"\n')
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
                if outputs == 1:
                    check_focus(tmp, ipc)
                    check_close(tmp, ipc)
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
