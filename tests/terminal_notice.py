"""Run with dbus-run-session to test OSC 133 notices on a private session bus."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from xwayland_support import wait_for


PROBE = r"""
import os
from pathlib import Path
import sys
import time

name, code = sys.argv[1:]
os.write(1, b"\x1b]133;A\x07\x1b]133;B\x07\x1b]133;")
os.write(1, f"C\x1b\\\x1b]2;{name} running\x07".encode())
while name != "short" and not Path(f"{name}.finish").exists():
    time.sleep(0.02)
os.write(1, f"\x1b]133;D;{code}\x07\x1b]133;D;{code}\x07\x1b]133;A\x07\x1b]2;{name} done\x07".encode())
while True:
    time.sleep(1)
"""


def main():
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS") or not shutil.which("notify-send"):
        raise SystemExit("run with dbus-run-session and notify-send installed")
    with TemporaryDirectory(prefix="rediwm-terminal-notice-") as directory:
        tmp = Path(directory)
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(tmp / "data"),
                   XDG_CACHE_HOME=str(tmp / "cache"), XDG_STATE_HOME=str(tmp / "state"),
                   WLR_RENDERER_ALLOW_SOFTWARE="1", GIO_USE_VFS="local", LANG="C", LC_ALL="C")
        config = '[compositor]\nxwayland = false\n[animations]\nenabled = false\n[notifications]\ndnd = false\n'
        compositor, log = spawn_compositor(tmp, config_content=config, env_extra=dict(env, REDIWM_FORCE_DBUS="1"))
        apps = []
        try:
            with IPCClient(tmp) as ipc:
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None),
                                   "private display did not start")
                app_env = dict(os.environ, **env, XDG_RUNTIME_DIR=directory, WAYLAND_DISPLAY=display,
                               REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), SHELL="/bin/sh", ENV="", PS1="$ ")

                def window(title):
                    return next((w["id"] for w in ipc.get_windows() if w["title"] == title), None)

                def launch(name, status):
                    app = subprocess.Popen([ROOT / "zig-out/bin/rediwm-terminal", "-e", sys.executable, "-c",
                                            PROBE, name, str(status)], env=app_env, cwd=tmp)
                    apps.append(app)
                    state = "done" if name == "short" else "running"
                    return wait_for(lambda: window(f"{name} {state}"), f"{name} command did not start")

                def notices():
                    return [item for item in ipc.get_notifications()["history"] if item["app_name"] == "RediTerm"]

                def finish(name):
                    (tmp / f"{name}.finish").touch()

                background = launch("background", 0)
                ipc.focus_window(background)
                ipc.key_down_up(29)
                ipc.key(29, True)
                ipc.key(42, True)
                ipc.key_down_up(20)  # Ctrl+Shift+T
                ipc.key(42, False)
                ipc.key(29, False)
                wait_for(lambda: window("RediTerm") == background, "the background command's tab stayed active")

                unfocused = launch("unfocused", 7)
                foreground = launch("foreground", 0)
                launch("short", 0)
                ipc.focus_window(background)
                time.sleep(10.15)  # Both commands have crossed the production threshold.
                assert not notices(), "a command notified before finishing"
                finish("background")
                first = wait_for(lambda: notices(), "the background tab did not notify")
                assert len(first) == 1 and first[0]["summary"] == "Command finished", first
                assert first[0]["body"].startswith("Tab 1") and first[0]["body"].endswith("Exit status 0"), first

                ipc.focus_window(foreground)
                finish("foreground")
                finish("unfocused")
                wait_for(lambda: window("foreground done") == foreground and window("unfocused done") == unfocused,
                         "commands did not emit their completion markers")
                result = wait_for(lambda: items if len(items := notices()) >= 2 else None,
                                  "the unfocused terminal did not notify")
                assert len(result) == 2, result
                failed = next(item for item in result if item["summary"] == "Command failed")
                assert failed["body"].endswith("Exit status 7"), result
                time.sleep(0.2)  # Let any unintended notification helper exit.
                assert len(notices()) == 2
                print("PASS: long OSC 133 commands notify from a background tab or unfocused window")
                print("PASS: foreground, short and duplicate completions stay quiet")
        finally:
            for app in apps:
                stop_process(app)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    main()
