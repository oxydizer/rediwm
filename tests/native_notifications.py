#!/usr/bin/env python3
"""Post a notification with the native client to RediWM on a private bus."""
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from ipc_client import IPCClient, spawn_compositor, stop_process
from xwayland_support import wait_for

NAME = "org.freedesktop.Notifications"


def run(fixture):
    with TemporaryDirectory(prefix="rediwm-native-notify-") as directory:
        tmp = Path(directory)
        compositor, log = spawn_compositor(tmp, config_content='[compositor]\nxwayland = false\n', env_extra={
            "REDIWM_FORCE_DBUS": "1",
            "HOME": str(tmp),
            "XDG_CONFIG_HOME": str(tmp / "config"),
            "XDG_DATA_HOME": str(tmp / "data"),
            "XDG_CACHE_HOME": str(tmp / "cache"),
        })
        try:
            with IPCClient(tmp) as ipc:
                wait_for(lambda: subprocess.run(["busctl", "--user", "status", NAME],
                                                capture_output=True, timeout=2).returncode == 0,
                         "built-in daemon did not own the notification name")
                subprocess.run([fixture, "--post"], check=True, timeout=3,
                               env=dict(os.environ, REDIWM_PRIVATE_NOTIFY_TEST="1"))
                history = wait_for(lambda: ipc.get_notifications()["history"],
                                   "native notice did not reach the notification history")
                entries = [entry for entry in history if entry["summary"] == "Native test notice"]
                assert len(entries) == 1 and entries[0]["app_name"] == "Files", history
                assert entries[0]["body"] == "One completed job", entries
                print("PASS: the native client posted exactly one notice to the built-in daemon")
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Run with zig build test-notification-client-builtin (private session bus).")
    run(sys.argv[1])
