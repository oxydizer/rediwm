"""Always on Top windows on a scrolling desktop: a pinned floating window
stays above the strip, focused, maximized and fullscreen windows included;
once unpinned it is an ordinary floating window again (above the strip,
below a fullscreen window)."""
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import build_client, wait_for


def always_on_top():
    from scrolling import BASE, MOTION_OFF, Session
    with tempfile.TemporaryDirectory(prefix="rediwm-strip-on-top-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling") + MOTION_OFF + '''[[window_rules]]
app_id = "strip-pip"
always_on_top = true
floating = true
focus = false
'''
        s = Session(tmp, config)
        try:
            a, b, c = [s.launch("strip-" + name) for name in "abc"]
            s.ipc.focus_window(a)
            s.settle_all()
            pip = s.launch("strip-pip")
            s.settle_all()
            assert s.window(pip)["placement"] == "floating", s.window(pip)
            assert s.window(pip).get("is_always_on_top") is True, s.window(pip)
            assert s.ipc.get_focused_window()["id"] == a, "the PiP rule maps without focus"

            # Over the middle of A's frame.
            ax, ay, aw, ah = s.frame(a)
            point = (ax + aw // 2, ay + ah // 2)
            s.ipc.action("move_window_to", {"id": pip, "x": point[0] - 60, "y": point[1] - 60})
            s.settle_all()

            def top_at():
                s.settle_all()
                s.ipc.wait_for_frame()
                return s.ipc.hit_test(*point).get("window_id")

            def focused():
                return s.ipc.get_focused_window()["id"]

            assert top_at() == pip

            # Focusing and raising ordinary windows, strip and foreground alike.
            for wid in (b, c, a):
                s.ipc.focus_window(wid)
                wait_for(lambda: focused() == wid, "focus")
                assert top_at() == pip, ("focusing an ordinary window covered the PiP", wid)
            s.ipc.maximize(a)
            wait_for(lambda: s.window(a)["placement"] == "maximized", "maximize")
            assert top_at() == pip, "a focused maximized window covered the PiP"
            s.ipc.restore(a)
            wait_for(lambda: s.window(a)["placement"] != "maximized", "unmaximize")
            s.ipc.fullscreen(a)
            wait_for(lambda: s.window(a)["placement"] == "fullscreen", "fullscreen")
            assert top_at() == pip, "a focused fullscreen window covered the PiP"
            assert focused() == a
            s.ipc.fullscreen(a)
            wait_for(lambda: s.window(a)["placement"] != "fullscreen", "leave fullscreen")
            assert top_at() == pip

            # Unpinned from the window menu (Always on Top is third from the
            # bottom, above Close and Force Close), without focusing it.
            bar = s.ipc.get_shell_state()["taskbars"][0]
            box = next(chip["box"] for chip in bar["chips"] if chip["window_id"] == pip)
            s.ipc.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
            s.ipc.action("pointer_button", {"button": 273, "pressed": True})
            s.ipc.action("pointer_button", {"button": 273, "pressed": False})
            s.ipc.wait_for_frame()
            for code in (103, 103, 103, 28):
                s.ipc.key(code, True)
                s.ipc.key(code, False)
            wait_for(lambda: not s.window(pip).get("is_always_on_top"), "menu unpin")
            assert focused() == a, "unpinning changed focus"
            assert s.window(pip)["placement"] == "floating"

            # Ordinary scrolling layers again: a floating window stays above
            # the strip, but the focused fullscreen window covers it.
            assert top_at() == pip, "an unpinned floating window left the floating layer"
            s.ipc.fullscreen(a)
            wait_for(lambda: s.window(a)["placement"] == "fullscreen", "fullscreen after unpin")
            assert top_at() == a, "the unpinned window still covers a fullscreen window"
            s.ipc.fullscreen(a)
            wait_for(lambda: s.window(a)["placement"] != "fullscreen", "leave fullscreen after unpin")
            assert top_at() == pip
            assert [w["id"] for w in s.ipc.get_windows() if w.get("is_always_on_top")] == []

            # Control the same window through the public CLI. Repeated "on"
            # is not a toggle, and "off" overrides the PiP rule again.
            msg = Path(__file__).resolve().parents[1] / "zig-out/bin/rediwm-msg"
            cli = [str(msg), "--socket", str(s.ipc.socket_path), "set-always-on-top", str(pip)]
            s.ipc.fullscreen(a)
            wait_for(lambda: s.window(a)["placement"] == "fullscreen", "fullscreen before IPC pin")
            assert top_at() == a
            for state in ("on", "on", "off", "off"):
                subprocess.run([*cli, state], check=True, capture_output=True, text=True, timeout=5)
                # The IPC response omits this field when the window is not pinned.
                assert s.window(pip).get("is_always_on_top", False) == (state == "on"), state
                assert focused() == a and s.window(pip)["placement"] == "floating", state
                assert top_at() == (pip if state == "on" else a), state
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: Always on Top over a scrolling strip: focus, maximize, fullscreen, unpin", flush=True)
