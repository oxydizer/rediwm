#!/usr/bin/env python3
"""Verify exact primary-display scaling and global X11 overrides in either backend."""
import os
from pathlib import Path
import subprocess
import tempfile

from xwayland_support import ipc_connect, request, start_compositor, wait_for


def run(legacy, override, expected, two=False):
    native = os.environ.get("REDIWM_TEST_BACKEND", "classic") == "clint"
    first = "NATIVE-1" if native else "HEADLESS-1"
    second = "NATIVE-2" if native else "HEADLESS-2"
    config = ('[compositor]\nxwayland = true\n'
              f'xwayland_native_scaling = {str(legacy).lower()}\n'
              f'xwayland_scale = {override}\n'
              f'[[outputs]]\nname = "{first}"\nscale = 1.25\nprimary = true\n')
    if two:
        config += f'[[outputs]]\nname = "{second}"\nscale = 1.5\n'
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-auto-scale-") as directory:
        tmp = Path(directory)
        process, log = start_compositor(tmp, config, {
            "REDIWM_SCALE": "auto",
            "WLR_HEADLESS_OUTPUTS": "2" if two else "1",
            "REDIWM_TEST_CLINT_XWAYLAND": "1",
        })
        try:
            sock, reader = ipc_connect(tmp)
            with sock:
                info = request(sock, reader, {"version": 1, "command": "get_runtime_info"})["RuntimeInfo"]
                assert info["xwayland_enabled"], info
                display = info["xwayland_display"]
                xenv = dict(os.environ, DISPLAY=display)
                xenv.pop("WAYLAND_DISPLAY", None)
                xenv.pop("XAUTHORITY", None)
                if native:
                    xenv["XAUTHORITY"] = str(wait_for(lambda: next(tmp.glob("native-xauth-*"), None),
                                                     "fixture Xauthority"))
                probe = subprocess.run(["xdpyinfo", "-display", display], capture_output=True,
                                       text=True, timeout=10, check=True, env=xenv)
                info = request(sock, reader, {"version": 1, "command": "get_runtime_info"})["RuntimeInfo"]
                assert abs(info["xwayland_scale"] - expected) < 0.0001, info
                assert info["xwayland_scale_pending"] is None, info
                settings = request(sock, reader, {"version": 1, "command": "get_settings_state"})["SettingsState"]
                assert settings["primary_output"] == first, settings["primary_output"]
                assert abs(settings["xwayland_scale"] - expected) < 0.0001, settings["xwayland_scale"]
                heads = [o for o in settings["outputs"] if o["placed"]]
                assert len(heads) == (2 if two else 1), heads
                primary = next(o for o in heads if o["name"] == first)
                assert abs(primary["scale"] - 1.25) < 0.0001, primary
                if not two:
                    size = f'{round(primary["logical_width"] * expected)}x{round(primary["logical_height"] * expected)} pixels'
                    assert size in probe.stdout, (size, probe.stdout)
                rdb = subprocess.run(["xrdb", "-display", display, "-query"], capture_output=True,
                                     text=True, timeout=10, check=True, env=xenv)
                dpi = float(next(line.split(":", 1)[1] for line in rdb.stdout.splitlines()
                                 if line.startswith("Xft.dpi:")))
                assert abs(dpi - 96 * expected) < 0.01, rdb.stdout
                print(f"PASS: {first} 1.25, legacy={legacy}, override={override}, factor={expected}, two={two}")
        finally:
            process.terminate()
            process.wait(timeout=10)
            log.close()


if __name__ == "__main__":
    run(False, 0, 1.25)
    run(False, 0, 1.25, two=True)
    run(False, 1.0, 1.0, two=True)
    run(True, 0, 2.0, two=True)
