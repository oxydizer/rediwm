"""Manual graphical test. Only a disposable vault and synthetic passphrase."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(worker, ui):
    with tempfile.TemporaryDirectory(prefix="rediwm-prompt-transport-") as directory:
        vault = Path(directory) / "vault"
        vault.mkdir(mode=0o700)
        worker_env = dict(os.environ, XDG_RUNTIME_DIR=directory, HOME=directory)
        worker_env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        worker_env.pop("WAYLAND_DISPLAY", None)
        for mode in ("--setup", "--unlock"):
            print("Use the disposable test passphrase 'synthetic sample passphrase' in the fixture.", flush=True)
            read_fd, write_fd = os.pipe()
            status_r, status_w = os.pipe()
            os.set_blocking(status_r, False)
            os.set_blocking(write_fd, False)
            process = None
            dialog = None
            try:
                process = subprocess.Popen(
                    [worker, "--fixture-pipe", str(read_fd), mode, "--interactive-fixture", "--status-fd", str(status_w)],
                    pass_fds=(read_fd, status_w), env=worker_env, stdin=subprocess.DEVNULL,
                )
                os.close(read_fd)
                read_fd = -1
                os.close(status_w)
                status_w = -1
                dialog = subprocess.Popen(
                    [ui, "--synthetic-prompt-pipe", str(write_fd), mode, "--status-fd", str(status_r)],
                    pass_fds=(write_fd, status_r), stdin=subprocess.DEVNULL,
                )
                os.close(write_fd)
                write_fd = -1
                os.close(status_r)
                status_r = -1
                print("Wait for the confirmed result, then close the dialog.", flush=True)
                dialog.wait(timeout=70)
                if process.wait(timeout=5) != 0 or dialog.returncode != 0:
                    raise AssertionError(f"{mode} cancelled, expired, or failed")
                assert (vault / "vault.bin").is_file()
            finally:
                for fd in (read_fd, write_fd, status_r, status_w):
                    if fd >= 0:
                        os.close(fd)
                for child in (dialog, process):
                    if child is not None and child.poll() is None:
                        child.kill()
                        child.wait()
        print("PASS: graphical setup and unlock of disposable test vault")


if __name__ == "__main__":
    run(sys.argv[1], sys.argv[2])
