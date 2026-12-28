#!/usr/bin/env python3
"""Real private power-popup readiness and retirement. Never activate tiles."""
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wait_for


def run():
    os.environ["REDIWM_TEST_BACKEND"] = "clint"
    os.environ["REDIWM_TEST_RENDERER"] = "pixman"
    with TemporaryDirectory(prefix="rediwm-clint-power-wait-") as directory:
        tmp = Path(directory)
        config = ('[compositor]\nxwayland = false\n'
                  'taskbar_items = ["left:start","left:windows","-right:capture",'
                  '"-right:tray","-right:transfers","-right:notifications","-right:battery",'
                  '"-right:wifi","-right:wired","-right:desktop_mode","-right:input_source",'
                  '"-right:volume","-right:clock","right:power"]\n')
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=config)
        try:
            with IPCClient(tmp) as ipc:
                def power_control():
                    bars = ipc.get_shell_state()["taskbars"]
                    if not bars:
                        return None
                    box = next((item["box"] for item in bars[0]["right_items"]
                                if item["name"] == "power" and item["visible"]), None)
                    return (bars[0]["output"], box) if box else None

                output, box = wait_for(power_control, "fixture's explicit power icon")
                head = next(row for row in ipc.get_outputs() if row["name"] == output)
                x = box["x"] + box["width"] // 2 - head["x"]
                y = box["y"] + box["height"] // 2 - head["y"]

                def verify_control():
                    try:
                        target = ipc.hit_test(x, y, output=output)
                    except IPCError as error:
                        if str(error) == "Busy":
                            return None
                        raise
                    # Taskbar is safe; never dispatch a click to an open
                    # power-menu tile, including on reopening.
                    return target if target["target_type"] == "taskbar" and target["widget"] == "tray" else None

                def expect_timeout(condition):
                    try:
                        ipc.wait_for(condition, timeout_ms=150)
                    except TimeoutError:
                        return
                    except IPCError as error:
                        if str(error).startswith("Timeout:"):
                            return
                        raise
                    raise AssertionError(condition + " unexpectedly matched")

                assert ipc.wait_for("power_menu_closed")["condition"] == "power_menu_closed"
                expect_timeout("power_menu_opened")
                ipc.open_start_menu()
                assert ipc.wait_for("menu_opened")["condition"] == "menu_opened"
                assert ipc.wait_for("power_menu_closed")["condition"] == "power_menu_closed"
                expect_timeout("power_menu_opened")
                ipc.key_down_up(1)
                assert ipc.wait_for("menu_closed")["condition"] == "menu_closed"

                for _ in range(2):
                    wait_for(verify_control, "safe power icon hit")
                    ipc.move_cursor(x, y, output=output)
                    wait_for(verify_control, "safe power icon remains the target")
                    ipc.click()  # opens only the menu, no tile click
                    assert ipc.wait_for("power_menu_opened")["condition"] == "power_menu_opened"
                    panel = ipc.get_shell_state()["power_menu"]
                    assert panel and panel["box"]["width"] > 0 and panel["box"]["height"] > 0, panel
                    assert ipc.wait_for("menu_closed")["condition"] == "menu_closed"
                    expect_timeout("power_menu_closed")
                    ipc.key_down_up(1)  # close only; never activate a tile
                    assert ipc.wait_for("power_menu_closed")["condition"] == "power_menu_closed"
                    assert ipc.get_shell_state()["power_menu"] is None
                print("PASS: real scoped power menu open, close, reopen and Start-family isolation")
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
