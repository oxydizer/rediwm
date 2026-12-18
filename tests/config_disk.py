#!/usr/bin/env python3
"""Config reload must not stall the IPC loop on a blocked config read."""
import errno
import os
from pathlib import Path
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process

CONFIG = "[compositor]\nxwayland = false\n"


def wait_for_reader(path):
    deadline = time.monotonic() + 5
    while True:
        try:
            return os.open(path, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as err:
            if err.errno != errno.ENXIO or time.monotonic() >= deadline:
                raise
        time.sleep(0.01)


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
                # This succeeds only once the watcher has a reader. Keep the
                # FIFO open without data while querying the compositor.
                fd = wait_for_reader(config)
                try:
                    with IPCClient(tmp, timeout=1) as observer:
                        assert observer.get_config()["generation"] == before
                finally:
                    replacement = tmp / "valid-config"
                    replacement.write_text(CONFIG + "# replacement while reload was blocked\n")
                    os.replace(replacement, config)
                    try:
                        os.write(fd, CONFIG.encode())
                    except BrokenPipeError:
                        pass
                    finally:
                        os.close(fd)
                # Explicit reload must reply after publication, not after
                # submission to the worker. The watch request may also finish.
                ipc.reload_config()
                status = ipc.get_config()
                assert status["generation"] > before and status["last_reload_result"] == "ok", status
                print("PASS: blocked config I/O leaves IPC responsive and later reload publishes")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
