#!/usr/bin/env python3
"""The Start menu's decorative loops stop once input has been quiet.

The light around the focused search field, the light along the projected rim
and the smoke run while the user interacts. About 10.5 s after the last input
they stand still, the rim dot vanishes and the open menu asks for no more frames. The next input
resumes them, and the caret blinks on its own schedule. Run after zig build.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

# src/effects/idle_clock.zig: hold_ms + settle_ms, and some slack.
SETTLED_AFTER = 10.5 + 0.7
KEY_A = 30
CONFIGS = {
    "default effects": "",
    "with smoke": "popup_material_enabled = true\n",
    "with clear air": 'popup_material_enabled = true\npopup_material = "clear"\n',
    "rim light alone": "text_field_focus_trace = false\n",
    "field light alone": "start_projection = false\n",
}


def run(binary, scale, label, options):
    with tempfile.TemporaryDirectory(prefix="rediwm-idle-effects-") as directory:
        tmp = Path(directory)
        # Keep the caret blinking beyond the decorative idle threshold.
        # Its independent production timeout is 10 seconds, shorter than
        # the 10.5-second decorative settle period plus this sampling window.
        config = "[compositor]\nxwayland = false\n" + options + "\n[input]\ncaret_blink_timeout = 20\n"
        process, log = spawn_compositor(tmp, scale=scale, config_content=config, binary=binary)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.wait_for("catalog_published", timeout_ms=10000)
                ui = UIDriver(ipc)

                def counts():
                    stats = ipc.action("get_panel_stats")
                    perf = ipc.get_perf()
                    # Frames that commit nothing are still wakeups.
                    frames = perf["output_commits"] + perf.get("output_skipped_commits", 0)
                    return stats.get("PanelStats", stats)["paints"], perf["output_commits"], frames

                def spent(seconds):
                    before = counts()
                    time.sleep(seconds)
                    return tuple(after - start for start, after in zip(before, counts()))

                def expect_running(when):
                    paints, commits, _ = spent(0.6)
                    assert commits >= 8, f"{label}: effects did not run {when}: {commits} commits"
                    if "text_field_focus_trace" not in options:
                        assert paints >= 8, f"{label}: field light did not run {when}: {paints} paints"

                def expect_still(when):
                    time.sleep(SETTLED_AFTER)
                    paints, commits, frames = spent(3)
                    # The taskbar clock may turn over once in the window: a frame or
                    # two, where a running effect takes over 90.
                    assert paints == 0 and commits <= 3 and frames <= 3, (label, when, paints, commits, frames)

                # Open with a real click, then leave the pointer off the panel.
                ui.panel_click("taskbar", "taskbar/start")
                ipc.wait_for("menu_opened", timeout_ms=5000)
                expect_running("after opening")
                if label == "rim light alone":
                    time.sleep(3)
                    expect_running("after the previous idle timeout")
                expect_still("after opening")

                # Any input resumes them, a pointer over the desktop included.
                output = ipc.get_outputs()[0]
                corner = output["x"] + output["logical_width"] - 5, output["y"] + 5
                ipc.move_cursor(*corner)
                expect_running("after pointer motion")
                expect_still("after pointer motion")

                # The control under a resting pointer keeps its light, still.
                def on_screen_row(widget):
                    return widget["role"] == "row" and widget["visible"] and not widget["clipped"] and widget["path"]

                row = next(filter(on_screen_row, ui.widgets("start_menu")), None)
                assert row, f"{label}: no visible row in the start menu"
                ui.panel_hover("start_menu", row["path"])
                expect_running("with the pointer on a row")
                expect_still("with the pointer on a row")
                ipc.move_cursor(*corner)

                # The caret blinks past the point where the effects stop.
                ipc.key_down_up(KEY_A)
                expect_running("after a key")
                time.sleep(SETTLED_AFTER)
                paints, _, _ = spent(3)
                assert 4 <= paints <= 8, f"{label}: caret blink painted {paints} times in 3 s"
                print(f"scale {scale}, {label}: effects run, stop and resume; caret blinks alone ({paints} paints in 3 s)")
        except Exception:
            print((tmp / "compositor.log").read_text()[-4000:])
            raise
        finally:
            log.close()
            stop_process(process)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary")
    parser.add_argument("--scale", action="append", choices=("1", "1.5"))
    args = parser.parse_args()
    sessions = [(args.binary, scale, label, options)
                for scale in args.scale or ("1", "1.5") for label, options in CONFIGS.items()]
    # Mostly waiting, each in a private session: a few at a time.
    with ThreadPoolExecutor(max_workers=4) as pool:
        for result in [pool.submit(run, *session) for session in sessions]:
            result.result()
