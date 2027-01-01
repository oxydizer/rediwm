#!/usr/bin/env python3
"""A config that is no file must not stall reloads."""
import os
from pathlib import Path
import tempfile

from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process

CONFIG = "[compositor]\nxwayland = false\n"


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-config-disk-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, config_content=CONFIG)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                before = ipc.get_config()["generation"]
                config = tmp / "rediwm-config.toml"
                fifo = tmp / "blocked-config"
                os.mkfifo(fifo, 0o600)
                os.replace(fifo, config)
                # Nobody writes to the pipe: whoever waited for it would wait
                # for ever, and hold every later load and save.
                wait_for(lambda: ipc.get_config()["last_reload_result"] != "ok", "the pipe is refused")
                assert ipc.get_config()["generation"] == before
                replacement = tmp / "valid-config"
                replacement.write_text(CONFIG + "# a file again\n")
                os.replace(replacement, config)
                # Explicit reload must reply after publication, not after
                # submission to the worker. The watch request may also finish.
                ipc.reload_config()
                status = ipc.get_config()
                assert status["generation"] > before and status["last_reload_result"] == "ok", status
                print("PASS: a pipe for a config is refused at once and a later reload publishes")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
