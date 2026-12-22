"""Check the saved startup preference and navigation without a real keyring."""
import argparse
import os
from pathlib import Path
import tempfile
import tomllib

from hardware_keys import wait
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-secret-settings-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        process, log = spawn_compositor(
            tmp, scale=scale,
            env_extra={
                "HOME": str(home),
                "XDG_CONFIG_HOME": str(home / ".config"),
                "XDG_DATA_HOME": str(home / ".local/share"),
                "DBUS_SESSION_BUS_ADDRESS": "unix:path=" + str(tmp / "no-bus"),
            },
            config_content="[storage]\nautomount_removable = false\n",
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.open_control_center()
                ui = UIDriver(ipc)
                ui.wait_settled("control_center")
                def page(name):
                    ui.click(name, panel="control_center")
                    ui.wait_settled("control_center")
                def saved(value):
                    with (tmp / "rediwm-config.toml").open("rb") as file:
                        cfg = tomllib.load(file)
                    return cfg.get("services", {}).get("secret_service_enabled") is value and not cfg["storage"]["automount_removable"]
                def has_widget(name):
                    return any(w["name"] == name for w in ui.widgets())
                page("services")
                assert ui.find("secret_service_enabled")["on"] is True
                assert not has_widget("services_search")
                ui.click("secret_service_enabled", panel="control_center")
                wait(lambda: saved(False), "startup preference saved off")
                wait(lambda: not ui.find("secret_service_enabled")["on"] and not ui.find("secret_service_enabled")["is_disabled"], "off preference reloaded")
                page("keys")
                wait(lambda: has_widget("keys_secret_services_link"), "link to Services")
                assert not has_widget("secret_service_enabled")
                ui.click(ui.scroll_into_view("keys_secret_services_link"), panel="control_center")
                ui.wait_settled("control_center")
                assert ipc.get_shell_state()["control_center"]["category"] == "services"
                assert ui.find("secret_service_enabled")["on"] is False
                ui.click("secret_service_enabled", panel="control_center")
                wait(lambda: saved(True), "startup preference saved on")
                wait(lambda: ui.find("secret_service_enabled")["on"] and not ui.find("secret_service_enabled")["is_disabled"], "on preference reloaded")
                page("keys")
                assert not has_widget("keys_secret_services_link")
            print(f"PASS: default-on Secret Service preference, saved Off/On and Services link at {scale}x")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--scale", default="1")
    run(parser.parse_args().scale)
