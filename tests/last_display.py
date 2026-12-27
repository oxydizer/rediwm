#!/usr/bin/env python3
"""A display that is off in the settings goes on while no other one is there,
at login and when the last other one is unplugged. The settings stay."""
from pathlib import Path
import tempfile

from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from output_reconnect import hotplug, hotplug_environment

OFF = '[compositor]\nxwayland = false\n[[outputs]]\nname = "HEADLESS-1"\nenabled = false\n'


def check(count):
    with tempfile.TemporaryDirectory(prefix="rediwm-last-") as directory:
        tmp = Path(directory)
        compositor, log = spawn_compositor(tmp, outputs=str(count), config_content=OFF,
                                           env_extra={**hotplug_environment(tmp), "XDG_CACHE_HOME": str(tmp / "cache")})
        try:
            with IPCClient(tmp) as ipc:
                config = tmp / "rediwm-config.toml"
                before = config.read_bytes()
                lit = lambda: [o["name"] for o in ipc.get_outputs() if o["enabled"]]
                if count == 1:
                    wait_for(lambda: lit() == ["HEADLESS-1"], "the only display at login")
                    # Not a change that the file has to be told about.
                    ipc.reload_config()
                    assert lit() == ["HEADLESS-1"]
                else:
                    wait_for(lambda: lit() == ["HEADLESS-2"], "as the settings say")
                    for _ in range(2):
                        hotplug(tmp / "hotplug", "unplug HEADLESS-2")
                        wait_for(lambda: lit() == ["HEADLESS-1"], "the last display")
                        hotplug(tmp / "hotplug", "replug HEADLESS-2")
                        wait_for(lambda: lit() == ["HEADLESS-2"], "back to the settings")
                    assert (tmp / "compositor.log").read_text().count("off in the settings, but") == 2
                assert config.read_bytes() == before and compositor.poll() is None
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    check(1)
    check(2)
    print("PASS: the last display stays on, and the settings apply again beside another one")
