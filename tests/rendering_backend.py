#!/usr/bin/env python3
"""Start actual isolated sessions to check backend selection, reporting and retry."""
import argparse
from pathlib import Path
import subprocess
import tempfile
import time

from desktop_zoom import wait_for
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
            if expected is None:
                assert proc.wait(timeout=15) != 0
                text = Path(log.name).read_text(errors="replace")
                assert "VulkanUnavailable" in text and "Running compositor on" not in text, text[-1500:]
                print(f"PASS override={override} rejected without a usable Vulkan device")
                return
            with IPCClient(tmp) as ipc:
                runtime = ipc.get_runtime()
                assert (runtime["renderer"], runtime["renderer_setting"], runtime["renderer_fallback"]) == (
                    expected, setting, fallback), runtime
                ipc.wait_for("wallpaper_presented", timeout_ms=15000)
        finally:
            stop_process(proc)
            log.close()
        print(f"PASS config={setting} override={override or 'unset'} active={expected} fallback={fallback}")


def output_failures(binary, renderer):
    with tempfile.TemporaryDirectory(prefix="rediwm-renderer-failure-") as directory:
        root = Path(directory)
        hook = root / "failure.so"
        flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "wlroots-0.20"], text=True).split()
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                        str(Path(__file__).with_name("renderer_failure_hook.c")), "-o", str(hook),
                        *flags, "-ldl"], check=True)
        for failure, outputs, fallback in (("once", 1, False), ("modeset", 1, True),
                                           ("modeset", 2, True), ("invisible", 1, True),
                                           ("persistent", 1, True), ("persistent", 2, False)):
            tmp = root / f"{failure}-{outputs}"
            tmp.mkdir(mode=0o700)
            env = {name: str(tmp / name) for name in ("HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME")}
            env.update(LD_PRELOAD=str(hook), REDIWM_TEST_OUTPUT_FAILURE=failure, DBUS_SESSION_BUS_ADDRESS="")
            config = '[compositor]\nxwayland = false\nrenderer = "vulkan"\n'
            if outputs == 2 and fallback:
                config += '[[outputs]]\nname = "HEADLESS-2"\nenabled = false\n'
            proc, log = spawn_compositor(tmp, config_content=config,
                                         outputs=str(outputs), renderer="" if renderer == "vulkan" else renderer,
                                         env_extra=env, binary=binary)

            def log_text():
                assert proc.poll() is None, Path(log.name).read_text(errors="replace")[-2000:]
                return Path(log.name).read_text(errors="replace")

            try:
                wait_for(lambda: "fixture: " in log_text(), "Vulkan fault never fired")
                if fallback:
                    wait_for(lambda: log_text().count("Running compositor on WAYLAND_DISPLAY") == 2,
                             "no compositor restart after Vulkan failure")
                with IPCClient(tmp) as ipc:
                    ipc.require_renderer("gles2" if fallback else renderer)
                    assert ipc.get_runtime()["renderer_fallback"] == fallback
                    wait_for(lambda: ipc.get_perf()["startup"]["first_visible_ns"], "no visible desktop")
                    if outputs == 2 and not fallback:
                        # Wait beyond the first-frame deadline. The healthy output must survive.
                        time.sleep(7)
                        ipc.require_renderer(renderer)
                        assert ipc.get_perf()["output_commits"] > 0
                rejected = log_text().count("fixture: rejected")
                if failure == "persistent":
                    assert 2 <= rejected <= 12, rejected
                    assert log_text().count("scene commit failed") == 1
                elif failure == "invisible":
                    assert "fixture: withheld presentation" in log_text()
                else:
                    assert rejected == 1
                print(f"PASS {renderer} {failure}, {outputs} outputs, {rejected} rejected commits, fallback={fallback}")
            finally:
                stop_process(proc)
                log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gles-only", action="store_true", help="exercise a build with Vulkan disabled")
    parser.add_argument("--binary", type=Path)
    args = parser.parse_args()
    check("auto", "", "gles2", False, binary=args.binary)
    check("vulkan", "gles2", "gles2", False, binary=args.binary)
    check("vulkan", "owned-gles2", "owned-gles2", False, binary=args.binary)
    check("vulkan", "", "gles2", True, missing_icd=True, binary=args.binary)
    check("gles2", "owned-vulkan", None, False, missing_icd=True, binary=args.binary)
    if args.gles_only:
        check("vulkan", "", "gles2", True, binary=args.binary)
    else:
        check("vulkan", "", "vulkan", False, binary=args.binary)
        check("gles2", "vulkan", "vulkan", False, binary=args.binary)
        check("gles2", "owned-vulkan", "owned-vulkan", False, binary=args.binary)
        for renderer in ("vulkan", "owned-vulkan"):
            output_failures(args.binary, renderer)
