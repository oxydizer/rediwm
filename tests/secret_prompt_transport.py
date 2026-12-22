"""Qualify the one-shot worker pipe using disposable synthetic vault data."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

MAGIC = b"RDIPRM\x01\x00"
SAMPLE = b"synthetic private pipe fixture passphrase"


def frame(mode, action=1, password=SAMPLE, confirmation=b"", generation=1):
    return struct.pack("<8sBBHQHH", MAGIC, action, mode, 0, generation,
                       len(password), len(confirmation)) + password + confirmation


def run(binary):
    with tempfile.TemporaryDirectory(prefix="rediwm-prompt-transport-") as directory:
        vault = Path(directory) / "vault"
        vault.mkdir(mode=0o700)
        env = dict(os.environ, XDG_RUNTIME_DIR=directory, HOME=directory,
                   XDG_CONFIG_HOME=directory, XDG_DATA_HOME=directory)
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        env.pop("WAYLAND_DISPLAY", None)

        def call(mode, data, expected, close_writer=True):
            reader, writer = os.pipe()
            try:
                process = subprocess.Popen(
                    [binary, "--fixture-pipe", str(reader), mode],
                    pass_fds=(reader,), env=env,
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                os.close(reader)
                reader = -1
                if data:
                    view = memoryview(data)
                    while view:
                        view = view[os.write(writer, view):]
                if close_writer:
                    os.close(writer)
                    writer = -1
                stdout, stderr = process.communicate(timeout=8)
                assert (process.returncode == 0) == expected, (mode, process.returncode, stderr)
                assert not stdout and SAMPLE not in stderr
            finally:
                if reader >= 0:
                    os.close(reader)
                if writer >= 0:
                    os.close(writer)
                if "process" in locals() and process.poll() is None:
                    process.kill()
                    process.wait()

        call("--setup", frame(0, action=0, password=b""), False)
        call("--setup", frame(0, confirmation=SAMPLE, generation=2), False)
        call("--setup", frame(0, confirmation=SAMPLE)[:-1], False)
        call("--setup", frame(0, confirmation=SAMPLE) + b"trailing", False)
        # A complete frame without EOF is not consent: timeout must retire it.
        call("--setup", frame(0, confirmation=SAMPLE), False, close_writer=False)
        assert not (vault / "vault.bin").exists()
        call("--setup", frame(0, confirmation=SAMPLE), True)
        before = (vault / "vault.bin").read_bytes()
        assert SAMPLE not in before
        call("--setup", frame(0, confirmation=SAMPLE), False)
        call("--unlock", frame(1, password=b"synthetic wrong passphrase"), False)
        call("--unlock", frame(1), True)
        assert (vault / "vault.bin").read_bytes() == before
    print("PASS: inherited process pipe; cancellation, stale generation, truncation, trailing data, timeout, setup and authenticated unlock")


if __name__ == "__main__":
    run(sys.argv[1])
