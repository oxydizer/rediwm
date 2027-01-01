#!/usr/bin/env python3
"""Verify exact primary-display scaling and global X11 overrides in either backend."""
import json
import os
import signal
import sys
from pathlib import Path
import subprocess
import tempfile

# Shared fixture modules use sibling imports when launched as scripts.
sys.path.insert(0, str(Path(__file__).resolve().parent / "native_scene"))

from xwayland_support import ipc_connect, request, start_compositor, wait_for


# The fixture already needs libX11; avoid extra standalone X utilities.
# Run the probe in a separate process so a hung server cannot trap the test.
PROBE = r"""
import ctypes as c
import json
import os
from ctypes.util import find_library
x = c.CDLL(find_library("X11") or "libX11.so.6")
ptr = c.c_void_p
x.XOpenDisplay.argtypes = [c.c_char_p]
x.XOpenDisplay.restype = ptr
x.XDefaultScreen.argtypes = [ptr]
x.XDefaultScreen.restype = c.c_int
for name in ("XDisplayWidth", "XDisplayHeight"):
    fn = getattr(x, name)
    fn.argtypes = [ptr, c.c_int]
    fn.restype = c.c_int
x.XResourceManagerString.argtypes = [ptr]
x.XResourceManagerString.restype = c.c_char_p
x.XCloseDisplay.argtypes = [ptr]
display = x.XOpenDisplay(os.environ["DISPLAY"].encode())
assert display, "could not connect to fixture X server"
try:
    screen = x.XDefaultScreen(display)
    resources = x.XResourceManagerString(display) or b""
    print(json.dumps({"width": x.XDisplayWidth(display, screen),
                      "height": x.XDisplayHeight(display, screen),
                      "resources": resources.decode("utf-8", errors="replace")}))
finally:
    x.XCloseDisplay(display)
"""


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
                info = {}
                def ready():
                    nonlocal info
                    info = request(sock, reader, {"version": 1, "command": "get_runtime_info"})["RuntimeInfo"]
                    return info if info["xwayland_enabled"] and info["xwayland_display"] else None
                info = wait_for(ready, lambda: f"Xwayland did not become available: {info}")
                display = info["xwayland_display"]
                xenv = dict(os.environ, DISPLAY=display)
                xenv.pop("WAYLAND_DISPLAY", None)
                xenv.pop("XAUTHORITY", None)
                if native:
                    xenv["XAUTHORITY"] = str(wait_for(lambda: next(tmp.glob("native-xauth-*"), None),
                                                     "fixture Xauthority"))
                probe = json.loads(subprocess.check_output([sys.executable, "-c", PROBE],
                                                         text=True, timeout=10, env=xenv))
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
                    size = (round(primary["logical_width"] * expected), round(primary["logical_height"] * expected))
                    assert (probe["width"], probe["height"]) == size, (size, probe)
                dpi = float(next(line.split(":", 1)[1] for line in probe["resources"].splitlines()
                                 if line.startswith("Xft.dpi:")))
                assert abs(dpi - 96 * expected) < 0.01, probe
                print(f"PASS: {first} 1.25, legacy={legacy}, override={override}, factor={expected}, two={two}")
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace")[-10000:], file=sys.stderr)
            raise
        finally:
            try:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    # start_compositor created a private session. Retire only that
                    # fixture process group, not the user's running desktop.
                    if process.poll() is None:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    process.wait(timeout=5)
            finally:
                log.close()


if __name__ == "__main__":
    run(False, 0, 1.25)
    run(False, 0, 1.25, two=True)
    run(False, 1.0, 1.0, two=True)
    run(True, 0, 2.0, two=True)
