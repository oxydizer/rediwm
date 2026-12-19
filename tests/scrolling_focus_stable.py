#!/usr/bin/env python3
"""Focus changes must not move two visible half tiles."""
from pathlib import Path
import tempfile

from desktop_zoom import build_client
from scrolling import BASE, MOTION_OFF, Session


def border_focus_stable():
    """Changing focus between two half tiles moves neither frame nor content."""
    with tempfile.TemporaryDirectory(prefix="rediwm-border-focus-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling").replace("window_gap = 8", "window_gap = 0")
        config += 'window_controls = "border"\nscroll_center = "on_overflow"\n' + MOTION_OFF
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            a, b = [s.launch(f"border-focus-{name}") for name in "ab"]

            def geometry():
                s.settle_all()
                windows = {}
                for wid in (a, b):
                    state = ipc.get_window_debug(wid)
                    windows[wid] = (state["chrome_box"], state["client_box"], state["frame_border"])
                return windows

            ipc.focus_window(a)
            before = geometry()
            left, right = before[a][0], before[b][0]
            assert right["x"] - left["x"] - left["width"] == 3, (left, right)
            for wid in (b, a):
                ipc.focus_window(wid)
                ipc.wait_for("window_focused", window_id=wid)
                after = geometry()
                assert after == before, (wid, before, after)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: focusing half tiles leaves both frames and client content in place")


if __name__ == "__main__":
    border_focus_stable()
