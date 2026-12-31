"""Live Xcursor theme and size changes on the native desktop.

The cursor files are real Xcursor images on a private search path. The
compositor log line is emitted only after the seat refresh installs that
image. A refused request must leave the config file and the live theme
alone. Hyprcursor is not loaded here.
"""
import os
from pathlib import Path
import struct
import sys
import tempfile
import tomllib

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


def cursor_file(nominal, width, height, hotspot_x, hotspot_y, pixel):
    pixels = struct.pack("<I", pixel) * (width * height)
    header = struct.pack("<4I", 0x72756358, 16, 0x10000, 1)
    toc = struct.pack("<3I", 0xFFFD0002, nominal, 16 + 12)
    image = struct.pack("<9I", 36, 0xFFFD0002, nominal, 1, width, height, hotspot_x, hotspot_y, 0)
    return header + toc + image + pixels


def install(root, name, payload):
    directory = root / name / "cursors"
    directory.mkdir(parents=True)
    (directory / "default").write_bytes(payload)


def main():
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    with tempfile.TemporaryDirectory(prefix="clint-cursor-theme-ipc-") as directory:
        root = Path(directory)
        icons = root / "icons"
        red = cursor_file(32, 4, 2, 1, 0, 0xFFFF0000)
        blue = cursor_file(24, 6, 3, 2, 1, 0xFF0000FF)
        install(icons, "default", cursor_file(32, 3, 3, 0, 0, 0xFF00FF00))
        install(icons, "red-cursor", red)
        install(icons, "blue-cursor", blue)
        install(icons, "broken-cursor", b"not an xcursor")
        config_text = '[compositor]\nxwayland = false\n[input]\ncursor_theme = "default"\ncursor_size = 32\n'
        env = {
            "XCURSOR_PATH": str(icons),
            "XCURSOR_THEME": "",
            "REDIWM_IPC_AUTOMATION": "0",
            "REDIWM_THEME": str(root / "no-theme.toml"),
        }
        proc, log = spawn_compositor(root, renderer="pixman", config_content=config_text, env_extra=env)
        config = root / "rediwm-config.toml"
        try:
            with IPCClient(root, timeout=15) as ipc:
                assert "set_cursor_theme" in ipc.query("capabilities")
                reasons = " ".join(ipc.query("describe_ipc")["unavailable_reasons"])
                assert "Hyprcursor is refused" in reasons, reasons
                before = config.read_bytes()
                assert tomllib.loads(before.decode())["input"]["cursor_theme"] == "default"

                def live():
                    state = ipc.get_input_state()
                    return state["cursor_theme"], state["cursor_size"]

                def saved_theme():
                    return ipc.query("get_settings_state")["cursor_theme"]

                assert live() == ("default", 32), live()
                assert saved_theme() == "default"

                def loads():
                    return (root / "compositor.log").read_text(errors="replace")

                def count(needle):
                    return loads().count(needle)

                red_line = "loaded cursor theme 'red-cursor' size 32 image 4x2 hotspot 1,0 pixel ffff0000"
                red_large = "loaded cursor theme 'red-cursor' size 48 image 4x2 hotspot 1,0 pixel ffff0000"
                blue_line = "loaded cursor theme 'blue-cursor' size 24 image 6x3 hotspot 2,1 pixel ff0000ff"

                def refuse(params, diagnostic):
                    file_bytes = config.read_bytes()
                    shown = live()
                    settings = saved_theme()
                    marks = count("loaded cursor theme")
                    try:
                        ipc.action("set_cursor_theme", params)
                    except IPCError as error:
                        assert diagnostic in str(error), (diagnostic, error)
                    else:
                        raise AssertionError(f"did not reject {params}")
                    assert config.read_bytes() == file_bytes
                    assert live() == shown, (params, live(), shown)
                    assert saved_theme() == settings
                    assert count("loaded cursor theme") == marks

                ipc.action("set_cursor_theme", {"xcursor": "red-cursor", "size": 32})
                assert live() == ("red-cursor", 32), live()
                assert red_line in loads(), loads()[-2000:]
                assert saved_theme() == "default"
                assert config.read_bytes() == before

                # The same selection does not reload.
                marks = count(red_line)
                ipc.action("set_cursor_theme", {"xcursor": "red-cursor", "size": 32, "hyprcursor": ""})
                assert count(red_line) == marks
                # A forced reload reads the theme again.
                ipc.action("set_cursor_theme", {"xcursor": "red-cursor", "size": 32, "force": True, "picker": True})
                assert count(red_line) == marks + 1
                assert live() == ("red-cursor", 32)

                ipc.action("set_cursor_theme", {"xcursor": "red-cursor", "size": 48, "picker": False})
                assert live() == ("red-cursor", 48), live()
                assert red_large in loads(), loads()[-2000:]
                assert config.read_bytes() == before

                ipc.action("set_cursor_theme", {"xcursor": "blue-cursor", "size": 24})
                assert live() == ("blue-cursor", 24), live()
                assert blue_line in loads(), loads()[-2000:]

                refuse({"xcursor": "broken-cursor", "size": 24}, "CursorThemeNotLoaded")
                refuse({"xcursor": "missing-cursor", "size": 24}, "CursorThemeNotLoaded")
                refuse({"xcursor": "z" * 130}, "CursorThemeNotLoaded")
                refuse({"xcursor": "bad/name", "size": 24}, "CursorThemeNotLoaded")
                refuse({"xcursor": "blue-cursor", "size": 0}, "InvalidRequest")
                refuse({"xcursor": "blue-cursor", "size": 257}, "InvalidRequest")
                refuse({"xcursor": "blue-cursor", "hyprcursor": "not-loaded", "picker": True}, "Unsupported")
                refuse({"xcursor": "red-cursor", "hyprcursor": "not-loaded", "picker": False, "size": 32}, "Unsupported")
                assert live() == ("blue-cursor", 24), live()
                assert saved_theme() == "default"
                assert config.read_bytes() == before

                # A real synthetic-hardware keydown blocks the native seat
                # refresh; an uncommitted theme must not change the selection.
                proc.inject_input("k", 42, 1)
                wait_for(lambda: 42 in ipc.get_input_state()["held_keys"], "fixture keydown")
                try:
                    refuse({"xcursor": "red-cursor", "size": 32}, "Busy")
                finally:
                    proc.inject_input("k", 42, 0)
                wait_for(lambda: 42 not in ipc.get_input_state()["held_keys"], "fixture keyup")
                assert live() == ("blue-cursor", 24), live()

                # The saved configuration remains authoritative on change.
                config.write_text(config_text.replace('cursor_theme = "default"', 'cursor_theme = "red-cursor"'))
                ipc.reload_config()
                wait_for(lambda: live() == ("red-cursor", 32), "saved cursor reload")
                assert saved_theme() == "red-cursor"
                print("PASS: live Xcursor theme and size, refused themes keep the previous cursor, Hyprcursor stays unsupported")
        finally:
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    main()
