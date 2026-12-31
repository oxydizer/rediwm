"""Exercise the public touch mapping action against the simulated seat itself."""
import os
from pathlib import Path
import struct
import tempfile
import tomllib

from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


def main():
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    with tempfile.TemporaryDirectory(prefix="clint-touch-map-ipc-") as directory:
        root = Path(directory)
        env = {key: str(root / name) for key, name in (
            ("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
            ("XDG_CACHE_HOME", "cache"), ("XDG_STATE_HOME", "state"))}
        for path in env.values():
            Path(path).mkdir()
        env.update(REDIWM_IPC_AUTOMATION="0", REDIWM_THEME=str(root / "no-theme.toml"))
        proc, log = spawn_compositor(root, outputs="2", renderer="pixman",
                                     config_content='[compositor]\nxwayland = false\n', env_extra=env)
        try:
            with IPCClient(root, timeout=15) as ipc:
                assert "set_touch_mapping" in ipc.query("capabilities")
                # This fixture deliberately has no native audio manager.
                # Never spawn paplay into an inherited login sound server.
                try:
                    ipc.action("play_sound", {"event": "bell"})
                except IPCError as error:
                    assert "AudioUnavailable" in str(error), error
                else:
                    raise AssertionError("sound playback accepted without native audio admission")
                config = root / "rediwm-config.toml"
                # This is the existing fixture's actual touchscreen add event,
                # not a fake IPC response or test-only compositor command.
                proc.fixture_input.sendall(struct.pack("=iii", ord("a"), 3, 0))

                def screen():
                    rows = ipc.query("get_touchscreens")
                    return rows[0] if len(rows) == 1 else None
                initial = wait_for(screen, "simulated touchscreen was not enumerated", timeout=10)
                identity = initial["id"]
                assert identity, initial

                def refuse(params, diagnostic):
                    before = config.read_bytes()
                    live = screen()
                    try:
                        ipc.action("set_touch_mapping", params)
                    except IPCError as exception:
                        assert diagnostic in str(exception), (diagnostic, exception)
                    else:
                        raise AssertionError(f"did not reject {params}")
                    assert config.read_bytes() == before
                    assert screen() == live

                def mapping(name):
                    ipc.action("set_touch_mapping", {"id": identity, "output": name})

                refuse({"id": "not-a-touchscreen", "output": "NATIVE-1"}, "UnknownTouchscreen")
                refuse({"id": identity, "output": 'bad"connector'}, "InvalidValue")
                mapping("NATIVE-2")
                wait_for(lambda: screen() and screen()["mapping"] == "configured" and
                         screen()["effective_output"] == "NATIVE-2", "mapping did not reach the simulated seat")
                assert screen()["configured_output"] == "NATIVE-2"
                record, = tomllib.loads(config.read_text())["input_device"]
                assert record == {"id": identity, "output": "NATIVE-2"}, record

                reservation = Path(str(config) + ".setting-save.tmp")
                reservation.write_bytes(b"other writer")
                try:
                    refuse({"id": identity, "output": "auto"}, "PathAlreadyExists")
                    assert reservation.read_bytes() == b"other writer"
                finally:
                    reservation.unlink()
                # A known absent connector is a saved choice, not a move to
                # some fallback display. The real native mapper suspends it.
                mapping("ABSENT-TOUCH-OUTPUT")
                wait_for(lambda: screen() and screen()["mapping"] == "suspended" and
                         screen()["effective_output"] is None, "absent output did not suspend actual mapping")
                assert screen()["configured_output"] == "ABSENT-TOUCH-OUTPUT"
                mapping("auto")
                wait_for(lambda: screen() and screen()["configured_output"] is None and
                         screen()["mapping"] != "suspended", "auto mapping was not restored")
                records = tomllib.loads(config.read_text()).get("input_device", [])
                assert not any(r["id"] == identity and "output" in r for r in records)
                proc.fixture_input.sendall(struct.pack("=iii", ord("r"), 3, 0))
                wait_for(lambda: not ipc.query("get_touchscreens"), "touchscreen removal was not observed")
                refuse({"id": identity, "output": "NATIVE-1"}, "UnknownTouchscreen")
                print("PASS: actual synthetic touchscreen identity, persisted mapping, absent-output suspend, automatic recovery, competing-save rollback and unplug rejection")
        finally:
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    main()
