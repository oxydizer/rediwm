#!/usr/bin/env python3
"""Start actual isolated sessions to check backend selection, reporting and retry."""
import argparse
from pathlib import Path
import tempfile

from ipc_client import IPCClient, spawn_compositor, stop_process


def check(setting, override, expected, fallback, missing_icd=False, binary=None):
    with tempfile.TemporaryDirectory(prefix="rediwm-renderer-") as directory:
        tmp = Path(directory)
        env = {name: str(tmp / name) for name in ("HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME")}
        env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=/nonexistent-rediwm-renderer-bus"
        if missing_icd:
            env["VK_DRIVER_FILES"] = str(tmp / "absent-driver.json")
        proc, log = spawn_compositor(tmp, config_content=f'[compositor]\nxwayland = false\nrenderer = "{setting}"\n',
                                     renderer=override, env_extra=env, binary=binary)
        try:
            with IPCClient(tmp) as ipc:
                runtime = ipc.get_runtime()
                assert (runtime["renderer"], runtime["renderer_setting"], runtime["renderer_fallback"]) == (
                    expected, setting, fallback), runtime
                ipc.wait_for("wallpaper_presented", timeout_ms=15000)
        finally:
            stop_process(proc)
            log.close()
        print(f"PASS config={setting} override={override or 'unset'} active={expected} fallback={fallback}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gles-only", action="store_true", help="exercise a build with Vulkan disabled")
    parser.add_argument("--binary", type=Path)
    args = parser.parse_args()
    check("auto", "", "gles2", False, binary=args.binary)
    check("vulkan", "gles2", "gles2", False, binary=args.binary)
    check("vulkan", "", "gles2", True, missing_icd=True, binary=args.binary)
    if args.gles_only:
        check("vulkan", "", "gles2", True, binary=args.binary)
    else:
        check("vulkan", "", "vulkan", False, binary=args.binary)
        check("gles2", "vulkan", "vulkan", False, binary=args.binary)
