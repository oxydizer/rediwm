#!/usr/bin/env python3
"""Edit the split and each monitor's settings, then check CLI save and reload."""
import json
from pathlib import Path
import subprocess
import tempfile
import tomllib

from desktop_zoom import ROOT, wait_for
from display_arrangement import drag
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

CONNECTOR = "HEADLESS-1"
LEFT, RIGHT = CONNECTOR + ".1", CONNECTOR + ".2"
CONFIG = """# keep this comment
[compositor]
xwayland = false
dock_enabled = false

[[outputs]]
name = "HEADLESS-1"
split = "50:50"

[[screens]]
output = "HEADLESS-1"
index = 1
scale = 1

[[screens]]
output = "HEADLESS-1"
index = 2
scale = 1
"""


def run(bin_dir=ROOT / "zig-out/bin"):
    with tempfile.TemporaryDirectory(prefix="rediwm-split-settings-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, scale="2", config_content=CONFIG, binary=bin_dir / "rediwm", env_extra={
            "XDG_CACHE_HOME": str(tmp / "cache"),
        })
        config_path = tmp / "rediwm-config.toml"
        try:
            socket = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            with IPCClient(socket) as ipc:
                def cli(*args, ok=True):
                    result = subprocess.run(
                        [str(bin_dir / "rediwm-msg"), "--socket", str(socket), *args],
                        capture_output=True, text=True, timeout=12,
                    )
                    assert (result.returncode == 0) == ok, (args, result.stdout, result.stderr)
                    return result.stdout

                def heads():
                    return json.loads(cli("outputs", "--heads", "--json"))

                def split():
                    return heads()[0]["split"]

                def screen(index):
                    values = tomllib.loads(config_path.read_text()).get("screens", [])
                    return next((v for v in values if v["output"] == CONNECTOR and v["index"] == index), {})

                def workspace_layouts():
                    return {ws["output"]: ws["layout"] for ws in ipc.get_workspaces() if ws["is_visible"]}

                assert split() == "50:50"
                cli("split-output", CONNECTOR, "60:40")
                assert split() == "60:40"
                assert config_path.read_text() == CONFIG
                ipc.reload_config()
                assert split() == "50:50"
                cli("split-output", CONNECTOR, "90:10", "--save", ok=False)
                assert split() == "50:50" and config_path.read_text() == CONFIG
                occupied = config_path.with_suffix(".toml.display-save.tmp")
                occupied.write_text("occupied")
                cli("split-output", CONNECTOR, "60:40", "--save", ok=False)
                assert split() == "50:50" and config_path.read_text() == CONFIG
                assert occupied.read_text() == "occupied"
                occupied.unlink()
                cli("split-output", CONNECTOR, "--monitor", "1", "--layout", "floating", "--save")
                assert screen(1)["layout"] == "floating" and screen(1)["scale"] == 1

                ui = UIDriver(ipc)
                ipc.move_cursor(320, 320, output=LEFT)
                ipc.open_control_center()
                ui.wait_settled("control_center")
                ui.click(ui.find("Displays"))
                wait_for(lambda: ipc.get_shell_state()["control_center"]["category"] == "displays", "Displays page")
                ui.wait_settled("control_center")

                # One tile represents the physical head. Its seam adjusts the
                # two monitors' percentages without dragging the head itself.
                tile = ui.find(CONNECTOR, "control_center", role="arrangement_item")
                box = tile["global_box"]
                seam = (box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                drag(ipc, seam, (seam[0] + round(box["width"] * 0.1), seam[1]))
                wait_for(lambda: split() != "50:50", "the divider saved a new split")
                left_width = heads()[0]["monitors"][0]["width"]
                assert 1450 < left_width < 1620, heads()
                assert ipc.get_shell_state()["control_center"]["category"] == "displays"

                def select(name, *keys):
                    widget = ui.scroll_into_view(name)
                    ui.click(widget)
                    for key in keys:
                        ipc.key_press(key)
                    ipc.key_press("Return")
                    ui.wait_settled("control_center")

                select("display_split", "Home", "Down")
                wait_for(lambda: split() == "50:50", "Halves preset")
                assert screen(1)["layout"] == "floating" and screen(2)["scale"] == 1
                select("virtual_monitor", "End")
                select("virtual_monitor_layout", "End")
                ui.click(ui.scroll_into_view("virtual_monitor_taskbar"))
                ui.click(ui.scroll_into_view("virtual_monitor_dock"))
                wait_for(lambda: screen(2).get("dock") is True, "monitor preferences saved")
                assert screen(2)["layout"] == "scrolling" and screen(2)["taskbar"] is False
                wait_for(lambda: next(o for o in ipc.get_outputs() if o["name"] == RIGHT)["bottom_exclusion"] == 0,
                         "hidden taskbar releases its strip")
                assert next(o for o in ipc.get_outputs() if o["name"] == LEFT)["bottom_exclusion"] > 0
                ipc.action("close_panel", {"panel": "control_center"})
                ipc.move_cursor(300, 300, output=RIGHT)
                wait_for(lambda: ui.widgets("dock"), "dock visible on its own monitor")
                ipc.move_cursor(300, 300, output=LEFT)
                assert not ui.widgets("dock"), "dock should stay disabled on its sibling"

                ipc.action("set_desktop_mode", {"mode": "tiling", "persist": False})
                assert workspace_layouts() == {LEFT: "floating", RIGHT: "scrolling"}, workspace_layouts()
                cli("split_output", CONNECTOR, "--monitor", "2", "--layout", "tiling")
                assert workspace_layouts()[RIGHT] == "scrolling"
                cli("split-output", CONNECTOR, "none")
                assert [o["name"] for o in ipc.get_outputs()] == [CONNECTOR]
                ipc.reload_config()
                assert split() == "50:50" and len(heads()[0]["monitors"]) == 2
                assert config_path.read_text().startswith("# keep this comment\n")

            saved = config_path.read_text()
            stop_process(process)
            log.close()
            process, log = spawn_compositor(tmp, scale="2", config_content=saved, binary=bin_dir / "rediwm",
                                           env_extra={"XDG_CACHE_HOME": str(tmp / "cache")})
            socket = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable after restart")
            with IPCClient(socket) as ipc:
                assert split() == "50:50"
                monitors = heads()[0]["monitors"]
                assert [(m["default_layout"], m["taskbar"], m["dock"]) for m in monitors] == [
                    ("floating", True, False), ("scrolling", False, True),
                ]
                ui = UIDriver(ipc)
                ipc.move_cursor(320, 320, output=LEFT)
                ipc.open_control_center()
                ui.wait_settled("control_center")
                ui.click(ui.find("Displays"))
                wait_for(lambda: ipc.get_shell_state()["control_center"]["category"] == "displays", "Displays after restart")
                select("display_split", "Home")
                assert split() is None
                assert ipc.get_shell_state()["control_center"]["category"] == "displays"
                select("display_split", "Home", "Down")
                assert split() == "50:50"
                config_path.write_text(config_path.read_text() + """
[[screens]]
output = "HEADLESS-1"
index = 1
rect = "0% 0% 45% 100%"
scale = 1

[[screens]]
output = "HEADLESS-1"
index = 2
rect = "55% 0% 45% 100%"
scale = 1
""")
                ipc.reload_config()
                assert heads()[0]["custom"]
                ui.wait_settled("control_center")
                assert ui.find("display_split")["is_disabled"]
                cli("split-output", CONNECTOR, "--monitor", "2", "--dock", "on", "--save")
                assert screen(2)["rect"] == "55% 0% 45% 100%" and screen(2)["dock"] is True
                print("PASS: display presets, divider, workspace defaults, taskbar, dock, CLI save and restart")
        except Exception:
            log.flush()
            log_path = Path(log.name)
            print(log_path.read_text(errors="replace")[-4500:])
            raise
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
