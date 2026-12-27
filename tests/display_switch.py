#!/usr/bin/env python3
"""Settings turns off the display that it is on itself, and on again."""
import os
from pathlib import Path
import tempfile
import tomllib

from ipc_client import IPCClient, spawn_compositor, stop_process
from power_profiles import wait_for
from ui_driver import UIDriver


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-switch-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, outputs="2", config_content="[compositor]\nxwayland = false\n",
                                        renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"), env_extra={"XDG_CACHE_HOME": str(tmp)})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ui = UIDriver(ipc)
                lit = lambda: {o["name"]: o["enabled"] for o in ipc.get_outputs()}
                saved = lambda: {o["name"]: o.get("enabled") for o in
                                 tomllib.loads((tmp / "rediwm-config.toml").read_text()).get("outputs", [])}

                def switch():
                    ui.wait_settled("control_center")
                    ui.click("display_enabled", panel="control_center")

                def page():
                    return ui.find("monitor", panel="control_center")

                ipc.move_cursor(200, 200, output="HEADLESS-1")
                ipc.open_control_center()
                ui.wait_settled("control_center")
                window = next(w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings")
                ipc.action("set_window_size", {"id": window["id"], "width": 1000, "height": 680})
                ui.wait_settled("control_center")
                ui.click("displays", panel="control_center")
                wait_for(lambda: any(w["name"] == "display_enabled" for w in ui.widgets("control_center")), "switch")
                home = page()["options"][page()["selected_index"]]
                other = next(name for name in lit() if name != home)
                switch()
                wait_for(lambda: lit() == {home: False, other: True} and saved().get(home) is False, "off and saved")
                # The window moved to the other display, and shows the same page.
                ui.wait_settled("control_center")
                assert page()["options"][page()["selected_index"]] == home
                assert not any(w["name"] == "resolution" for w in ui.widgets("control_center")), "nothing to set while off"
                switch()
                wait_for(lambda: all(lit().values()) and saved().get(home) is not False, "on again")
        finally:
            stop_process(process)
            log.close()
    print("PASS: Settings turns its own display off and on again")


if __name__ == "__main__":
    main()
