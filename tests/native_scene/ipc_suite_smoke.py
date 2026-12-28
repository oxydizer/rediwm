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
        check_window_actions(ipc, ids)
    finally:
        for client in clients:
            stop_process(client)


def check_window_actions(ipc, ids, *, automation=True):
    """Use real native mapped toplevels and shared v1 semantic actions."""
    from desktop_zoom import wait_for
    a, b = ids["focus-fixture-a"], ids["focus-fixture-b"]

    def window(wid):
        return next(row for row in ipc.get_windows() if row["id"] == wid)

    def focused(wid):
        if automation:
            assert ipc.wait_for("window_focused", window_id=wid)["condition"] == "window_focused"
        else:
            wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == wid, "semantic focus failed")

    def closed(wid):
        if automation:
            assert ipc.wait_for("window_closed", window_id=wid)["condition"] == "window_closed"
        else:
            wait_for(lambda: all(row["id"] != wid for row in ipc.get_windows()), "semantic close failed")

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
                                       config_content=f'[compositor]\nxwayland = false\nwallpaper = "{wallpaper}"\n')
        try:
            assert wayland_display_name(tmp) == "native-ipc-suite"
            with IPCClient(tmp, timeout=15) as ipc:
                assert ipc.get_version() == "0.1.0"
                caps = ipc.get_capabilities()
                assert len(caps) == len(set(caps)), caps
                assert {"focus_window", "close_window", "wait_for", "move_cursor", "screenshot"} <= set(caps), caps
                assert "get_widget_tree" not in caps and "event_stream" not in caps, caps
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
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode

def run_semantic_only():
    """Production semantic IPC must work with the automation switch off."""
    from desktop_zoom import build_client, wait_for
    with tempfile.TemporaryDirectory(prefix="clint-ipc-normal-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, renderer="pixman",
                                       config_content="[compositor]\nxwayland = false\n",
                                       env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        clients = []
        try:
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=15) as ipc:
                caps = ipc.get_capabilities()
                assert {"capabilities", "focus_window", "close_window", "move_to_workspace"} <= set(caps), caps
                assert not ({"wait_for", "wait_for_frame", "click", "key", "move_cursor", "screenshot"} & set(caps)), caps
                for command, operation in (("move_cursor", lambda: ipc.move_cursor(1, 2)),
                                           ("wait_for", lambda: ipc.wait_for("window_mapped", app_id="never"))):
                    try:
                        operation()
                    except IPCError as error:
                        assert str(error) == "Unsupported", error
                    else:
                        raise AssertionError(f"{command} available without automation")
                for name in ("focus-fixture-a", "focus-fixture-b"):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
                    wait_for(lambda: any(w["app_id"] == name for w in ipc.get_windows()), f"{name} not mapped")
                ids = {window["app_id"]: window["id"] for window in ipc.get_windows()}
                ipc.focus_window(ids["focus-fixture-a"])
                wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == ids["focus-fixture-a"], "ordinary IPC focus failed")
                check_window_actions(ipc, ids, automation=False)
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
    print("PASS: shared IPC launcher against actual one- and two-output Clint; semantic-only production route")
