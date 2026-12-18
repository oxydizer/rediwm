#!/usr/bin/env python3
"""An output save must not block IPC, and failed publication rolls back the mode."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import tempfile

from ipc_client import IPCClient, IPCError
from wlr_protocols import Session
from xwayland import wait_for


def run(tmp):
    hook = tmp / "display-save-hook.so"
    subprocess.run(
        ["cc", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC",
         str(Path(__file__).with_name("display_save_hook.c")), "-o", str(hook), "-ldl"],
        check=True,
    )
    entered, release, fail = (tmp / name for name in ("entered", "release", "fail"))
    fail.touch()
    session = Session(tmp, scale="auto", env_extra={
        "LD_PRELOAD": str(hook),
        "REDIWM_TEST_DISPLAY_SAVE_ENTERED": str(entered),
        "REDIWM_TEST_DISPLAY_SAVE_RELEASE": str(release),
        "REDIWM_TEST_DISPLAY_SAVE_FAIL": str(fail),
    })
    name = "HEADLESS-1"
    original_scale = session.output(name)["scale"]
    wanted_scale = 1.5 if original_scale != 1.5 else 2.0
    config = tmp / "rediwm-config.toml"
    original = config.read_bytes()

    def set_scale(ipc):
        return ipc.request(query="set_output_config", params={"output": name, "scale": wanted_scale})

    def start_save():
        with IPCClient(tmp, timeout=15) as ipc:
            return set_scale(ipc)

    try:
        with ThreadPoolExecutor(max_workers=1) as executor:
            save = executor.submit(start_save)
            try:
                wait_for(entered.exists, "display save never reached publication")
                with IPCClient(tmp, timeout=2) as other:
                    outputs = other.get_outputs()
                    assert next(out for out in outputs if out["name"] == name)["scale"] == wanted_scale, outputs
                assert not save.done(), "display settings replied before publication"
                assert config.read_bytes() == original, "the blocked rename already changed the config"
            finally:
                release.touch()
            try:
                save.result(timeout=5)
            except IPCError as exc:
                assert "OutputSaveFailed" in str(exc), exc
            else:
                raise AssertionError("failed output save reported success")
        assert session.output(name)["scale"] == original_scale, "display scale did not roll back"
        assert config.read_bytes() == original, "failed save changed the config"
        fail.unlink()
        set_scale(session.ipc)
        assert session.output(name)["scale"] == wanted_scale, "retry did not apply the scale"
        assert wanted_scale == float(config.read_text().rsplit("scale = ", 1)[-1].splitlines()[0])
    finally:
        release.touch()
        session.close()


if __name__ == "__main__":
    if sys.platform != "linux":
        print("SKIP: display persistence interposer requires Linux")
    else:
        with tempfile.TemporaryDirectory(prefix="rediwm-display-persistence-") as directory:
            run(Path(directory))
        print("PASS: blocked display publication leaves IPC responsive, and failure rolls back")
