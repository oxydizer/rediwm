#!/usr/bin/env python3
"""Check provider discovery without activating a synthetic service."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def run(binary, activatable):
    with tempfile.TemporaryDirectory(prefix="rediwm-provider-probe-") as directory:
        path = Path(directory)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(path / "config"), XDG_DATA_HOME=str(path / "data"))
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        address = f"unix:path={path / 'bus'}"
        services = path / "services"
        services.mkdir()
        marker = path / "activated"
        if activatable:
            script = path / "start-provider"
            script.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            script.chmod(0o700)
            (services / "org.freedesktop.secrets.service").write_text(
                f"[D-BUS Service]\nName=org.freedesktop.secrets\nExec={script}\n"
            )
        config = path / "bus.conf"
        config.write_text(f"""<busconfig>
  <type>session</type>
  <listen>{address}</listen>
  <auth>EXTERNAL</auth>
  <servicedir>{services}</servicedir>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
  </policy>
</busconfig>
""")
        with subprocess.Popen(
            ["dbus-daemon", "--nofork", f"--config-file={config}"], env=env
        ) as bus:
            try:
                for _ in range(100):
                    if (path / "bus").exists():
                        break
                    assert bus.poll() is None, "private bus could not start"
                    time.sleep(0.025)
                assert (path / "bus").exists(), "private bus socket not created"
                expected = "activatable" if activatable else "absent"
                for _ in range(2):
                    result = subprocess.run([binary, "--fixture-bus", address], env=env,
                                            capture_output=True, text=True, timeout=20)
                    assert result.returncode == 0, result.stderr
                    assert result.stdout.strip() == expected, result.stdout
                assert not marker.exists(), "probe activated the provider"
            finally:
                bus.terminate()
                bus.wait(timeout=5)


if __name__ == "__main__":
    run(sys.argv[1], False)
    run(sys.argv[1], True)
    print("PASS: provider discovery distinguishes absence and availability without activation")
