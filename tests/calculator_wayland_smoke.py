#!/usr/bin/env python3
"""Check that standalone Calculator maps a shared-memory frame on Weston."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


def wait_until(condition, processes, what):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if any(process.poll() is not None for process in processes):
            raise AssertionError(f"Process exited while waiting for {what}")
        if condition():
            return
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {what}")


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def smoke(binary):
    with tempfile.TemporaryDirectory(prefix="rediwm-calculator-") as directory:
        root = Path(directory)
        env = dict(os.environ)
        env.pop("WAYLAND_SOCKET", None)
        env.update(HOME=str(root), XDG_RUNTIME_DIR=str(root), XDG_CONFIG_HOME=str(root / "config"),
                   XDG_CACHE_HOME=str(root / "cache"), WAYLAND_DISPLAY="calculator-test")
        weston_log = root / "weston.log"
        client_log = root / "calculator.log"
        with weston_log.open("w") as server_output, client_log.open("w") as client_output:
            weston = subprocess.Popen(
                ["weston", "--no-config", "--backend=headless", "--renderer=pixman",
                 "--shell=kiosk", "--socket=calculator-test", "--idle-time=0"],
                env=env, stdout=server_output, stderr=subprocess.STDOUT,
            )
            try:
                wait_until((root / "calculator-test").is_socket, (weston,), "Weston's private socket")
                calculator = subprocess.Popen(
                    [binary], env=dict(env, WAYLAND_DEBUG="client"),
                    stdout=client_output, stderr=subprocess.STDOUT,
                )
                try:
                    def mapped():
                        trace = client_log.read_text(errors="replace")
                        attach = re.search(r"(wl_surface[@#]\d+)\.attach\(wl_buffer[@#]\d+", trace)
                        return (attach is not None and
                                '.set_app_id("rediwm-calculator")' in trace and
                                f"{attach[1]}.commit(" in trace[attach.end():])

                    wait_until(mapped, (weston, calculator), "Calculator's first Wayland buffer commit")
                finally:
                    stop(calculator)
            except Exception:
                for log in (weston_log, client_log):
                    print(f"== {log.name} ==\n{log.read_text(errors='replace')[-5000:]}", file=sys.stderr)
                raise
            finally:
                stop(weston)
    print("PASS: standalone Calculator attached and committed a buffer on Weston")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: calculator_wayland_smoke.py PATH_TO_CALCULATOR")
    smoke(Path(sys.argv[1]).resolve())
