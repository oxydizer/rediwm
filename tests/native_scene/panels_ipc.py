#!/usr/bin/env python3
"""Real native panel inventory on the isolated simulated seat, no host bus."""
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
    with TemporaryDirectory(prefix="rediwm-clint-panels-") as directory:
        tmp = Path(directory)
        compositor, log = spawn_compositor(
            tmp, renderer="pixman", outputs="2", scale="1.25",
            config_content="[compositor]\nxwayland = false\n")
        try:
            with IPCClient(tmp) as ipc:
                def panels():
                    try:
                        # Inspect the actual native inventory, not the client helper's
                        # synthetic external Settings row.
                        rows = ipc.query("list_panels")["panels"]
                    except IPCError as error:
                        if str(error) in ("Busy", "Unavailable"):
                            return None
                        raise
                    result = {row["name"]: row for row in rows}
                    assert len(result) == len(rows), rows
                    for row in rows:
                        assert row["open"] == (row.get("box") is not None), row
                    assert "dock" not in result and "window_picker" not in result, result
                    return result

                def opened(name):
                    current = panels()
                    if current and current[name]["open"]:
                        return current[name]["box"]
                    return None

                def closed(name):
                    current = panels()
                    return current is not None and not current[name]["open"]

                bar_box = wait_for(lambda: opened("taskbar"), "actual applied taskbar")
                initial = wait_for(panels, "panel inventory")
                assert not initial["capture_picker"]["open"] and not initial["start_menu"]["open"], initial
                heads = ipc.get_outputs()
                assert len(heads) == 2, heads
                shell = ipc.get_shell_state()
                assert len(shell["taskbars"]) == 1, shell
                bar = shell["taskbars"][0]
                assert bar["box"] == bar_box, (bar, initial)
                primary = next(o for o in heads if o["name"] == bar["output"])
                secondary = next(o for o in heads if o["name"] != primary["name"])
                # Clint has one actual bar; a secondary pointer cannot
                # invent a second one or move the returned global bounds.
                ipc.move_cursor(32, 32, output=secondary["name"])
                assert wait_for(lambda: opened("taskbar"), "taskbar under secondary pointer") == bar_box

                def check_menu(action):
                    ipc.action(action)
                    box = wait_for(lambda: opened("start_menu"), action + " real applied panel")
                    assert box["width"] > 0 and box["height"] > 0, box
                    x = box["x"] + box["width"] // 2 - primary["x"]
                    y = box["y"] + box["height"] // 2 - primary["y"]

                    def actual_hit():
                        try:
                            hit = ipc.hit_test(x, y, output=primary["name"])
                        except IPCError as error:
                            if str(error) in ("Busy", "UnsupportedHitTarget"):
                                return None
                            raise
                        return hit if hit["target_type"] == "start_menu" else None

                    wait_for(actual_hit, action + " actual seat hit agrees with panel bounds")
                    assert ipc.get_shell_state()["start_menu"]["box"] == box
                    ipc.key_down_up(1)
                    wait_for(lambda: closed("start_menu"), action + " retired panel")
                    return box

                check_menu("open_start_menu")
                check_menu("open_launcher")
                # The empty shell's own synthetic plain key may cross a
                # Start close/reopen. A second caller must never borrow it,
                # nor open the Launcher while this key remains held.
                ipc.open_start_menu()
                wait_for(lambda: opened("start_menu"), "owned Start")
                ipc.key(30, True)
                try:
                    with IPCClient(tmp) as foreign:
                        for operation in (foreign.open_start_menu, lambda: foreign.close_panel("start_menu")):
                            try:
                                operation()
                            except IPCError as error:
                                assert str(error) == "Busy", error
                            else:
                                raise AssertionError("foreign caller took Start key lease")
                    try:
                        ipc.action("open_launcher")
                    except IPCError as error:
                        assert str(error) == "Busy", error
                    else:
                        raise AssertionError("held Start key admitted Launcher")
                    ipc.close_panel("start_menu")
                    wait_for(lambda: closed("start_menu"), "owner closed Start")
                    ipc.open_start_menu()
                    wait_for(lambda: opened("start_menu"), "owner reopened Start")
                finally:
                    ipc.key(30, False)
                ipc.close_panel("start_menu")
                wait_for(lambda: closed("start_menu"), "owner retired Start")
                clock = next(item for item in bar["right_items"] if item["name"] == "clock")["box"]
                ipc.move_cursor(clock["x"] + clock["width"] // 2 - primary["x"],
                                 clock["y"] + clock["height"] // 2 - primary["y"], output=primary["name"])
                ipc.click()
                calendar = wait_for(lambda: opened("calendar"), "actual calendar panel")
                assert calendar["width"] > 0 and calendar["height"] > 0, calendar
                ipc.key_down_up(1)
                wait_for(lambda: closed("calendar"), "calendar retired")
                print("PASS: actual native taskbar, Start, launcher and calendar panel boxes and retirement")
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
