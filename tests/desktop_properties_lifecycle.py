#!/usr/bin/env python3
"""Real headless Desktop Properties executor/event-loop teardown and recreation.

Only the noninstalled fixture accepts the worker controls.
No user files or permission bits are modified; scans use a temporary fixture.
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process


def run_mode(binary: Path, mode: str, cycles: int = 12) -> None:
    with tempfile.TemporaryDirectory(prefix=f"rediwm-properties-{mode}-") as directory:
        tmp = Path(directory)
        for name in ("home", "cache", "config", "data", "state", "Desktop"):
            (tmp / name).mkdir()

        fixture = tmp / "fixture"
        fixture.mkdir()
        for i in range(64):
            sub = fixture / str(i)
            sub.mkdir()
            (sub / "payload").write_bytes(b"fixture")

        # Stage the fixture like an install. A wallpaper outside this directory
        # needs the image worker, which is absent beside a Zig cache artifact.
        (tmp / "bin").mkdir()
        binary = Path(shutil.copy2(binary, tmp / "bin"))
        wallpaper = tmp / "share/rediwm/wallpapers/default.png"
        wallpaper.parent.mkdir(parents=True)
        wallpaper.symlink_to(Path(__file__).resolve().parents[1] / "assets/wallpapers/default.png")

        def config(enabled: bool) -> str:
            return (
                "[compositor]\nxwayland = false\n"
                "[desktop]\nenabled = " + str(enabled).lower() + "\n"
            )

        process, log = spawn_compositor(
            tmp,
            binary=binary,
            config_content=config(False),
            env_extra={
                "HOME": str(tmp / "home"),
                "XDG_CONFIG_HOME": str(tmp / "config"),
                "XDG_CACHE_HOME": str(tmp / "cache"),
                "XDG_DATA_HOME": str(tmp / "data"),
                "DBUS_SESSION_BUS_ADDRESS": "",
                "REDIWM_FILES_DEVICES": "0",
                "REDIWM_DESKTOP_DIR": str(tmp / "Desktop"),
                "REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE": mode,
                "REDIWM_TEST_DESKTOP_PROPERTIES_FIXTURE": str(fixture),
                "WLR_RENDERER_ALLOW_SOFTWARE": "1",
            },
        )
        log_path = Path(log.name)
        fd_dir = Path(f"/proc/{process.pid}/fd")
        task_dir = Path(f"/proc/{process.pid}/task")

        def counts():
            if fd_dir.exists() and task_dir.exists():
                return len(list(fd_dir.iterdir())), len(list(task_dir.iterdir()))
            return None

        def assert_alive():
            assert process.poll() is None, f"compositor exited: {process.returncode}"

        def set_desktop(ipc: IPCClient, enabled: bool) -> None:
            (tmp / "rediwm-config.toml").write_text(config(enabled))
            ipc.reload_config()
            assert_alive()

        try:
            with IPCClient(tmp, timeout=20) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                disabled_baseline = None
                for i in range(cycles):
                    before = log_path.read_text().count("properties lifecycle: scanner worker held")
                    set_desktop(ipc, True)
                    # Alternate immediate teardown with delivery opportunities.
                    if i % 2 and mode == "active":
                        deadline = time.monotonic() + 5
                        while log_path.read_text().count("properties lifecycle: scanner worker held") <= before:
                            assert_alive()
                            assert time.monotonic() < deadline, "scanner did not start"
                            time.sleep(0.01)
                    elif i % 2:
                        time.sleep(0.05)
                    set_desktop(ipc, False)
                    assert_alive()
                    if i == 0:
                        time.sleep(0.25)
                        disabled_baseline = counts()
                    else:
                        if disabled_baseline is not None:
                            fd_limit = disabled_baseline[0] + 6
                            thread_limit = disabled_baseline[1] + 3
                            deadline = time.monotonic() + 2
                            while True:
                                measured = counts()
                                if measured is None or (
                                    measured[0] <= fd_limit and measured[1] <= thread_limit
                                ):
                                    break
                                assert_alive()
                                assert time.monotonic() < deadline, (
                                    f"resources not retired after {i + 1} cycles: "
                                    f"FDs {measured[0]} > {fd_limit} or "
                                    f"threads {measured[1]} > {thread_limit}"
                                )
                                time.sleep(0.05)

                # Teardown with an executor still attached to the actual Desktop.
                # In paused mode its queued metadata read has not executed.
                before = log_path.read_text().count("properties lifecycle: scanner worker held")
                set_desktop(ipc, True)
                assert_alive()
                if mode == "active":
                    deadline = time.monotonic() + 5
                    while log_path.read_text().count("properties lifecycle: scanner worker held") <= before:
                        assert_alive()
                        assert time.monotonic() < deadline, "scanner never started on final Desktop instance"
                        time.sleep(0.05)

            process.terminate()  # RediWM's SIGTERM handler requests clean exit.
            process.wait(timeout=15)
            assert process.returncode == 0, (
                f"compositor did not shut down cleanly: {process.returncode}"
            )
            result = log_path.read_text()
            if mode == "paused":
                assert "properties lifecycle: metadata ready" not in result, (
                    "paused metadata unexpectedly executed"
                )
            held = result.count("properties lifecycle: scanner worker held")
            canceled = result.count("properties lifecycle: held scanner canceled")
            if mode == "active":
                assert held >= cycles // 2 + 1, "insufficient outstanding scanner jobs"
                assert canceled == held, f"held scanner jobs not canceled: {canceled}/{held}"
            else:
                assert held == canceled == 0, "paused metadata started a scanner"
            expected = cycles + 1
            for event, number in (
                ("properties lifecycle: reaper created", 1),
                ("properties lifecycle: event source registered", expected),
                ("properties lifecycle: event source removed and executor retired", expected),
                ("compositor session teardown complete", 1),
            ):
                actual = result.count(event)
                assert actual == number, (
                    f"{mode}: expected {number} '{event}' entries, got {actual}"
                )
            print(f"PASS: Desktop Properties {mode}: {cycles} reload cycles, shutdown drain")
        except Exception:
            print(f"=== {mode} compositor log ===")
            if log_path.exists():
                print(log_path.read_text()[-12000:])
            raise
        finally:
            if process.poll() is None:
                stop_process(process)
            log.close()


def run():
    if len(sys.argv) == 1:
        subprocess.run(["zig", "build", "test-desktop-properties-lifecycle"],
                       cwd=Path(__file__).resolve().parents[1], check=True)
        return
    for mode in ("active", "paused"):
        run_mode(Path(sys.argv[1]), mode)
    print("PASS: Desktop Properties compositor lifecycle and event-source teardown")


if __name__ == "__main__":
    run()
