#!/usr/bin/env python3
"""Appearance > Cursor theme: lists installed Xcursor and Hyprcursor themes,
switches live, persists, and falls back when a Hyprcursor id is missing."""
from pathlib import Path
import io
import tempfile
import time
import tomllib
import zipfile

from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

# 2×2 red/transparent PNG. The theme only has to load; pixels are checked in unit tests.
PNG = bytes((
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x06, 0x00, 0x00, 0x00, 0x72, 0xb6, 0x0d,
    0x24, 0x00, 0x00, 0x00, 0x14, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
    0x44, 0x60, 0xf0, 0xbf, 0x01, 0xc8, 0xfc, 0x0f, 0x00, 0x2b, 0x69, 0x05, 0x7c, 0x8e, 0xd3, 0x80,
    0xea, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
))


def packed_shape(image=PNG):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as archive:
        archive.writestr("meta.hl", "hotspot_x = 0.0\nhotspot_y = 0.0\ndefine_override = default\ndefine_size = 2, dot.png\n")
        archive.writestr("dot.png", image)
    return buf.getvalue()


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-cursor-themes-") as directory:
        tmp = Path(directory)
        # A user theme whose index.theme name sorts before the bundled ones;
        # a directory without cursors/ is not a cursor theme.
        (tmp / "icons/aardvark/cursors").mkdir(parents=True)
        (tmp / "icons/aardvark/index.theme").write_text("[Icon Theme]\nName=Aardvark\n")
        (tmp / "icons/not-cursors").mkdir()
        (tmp / "home").mkdir()
        (tmp / "share").mkdir()
        hypr = tmp / "data/icons/zebra-hypr"
        (hypr / "hyprcursors").mkdir(parents=True)
        (hypr / "manifest.hl").write_text("name = Zebra\ndescription = test\nversion = 1\ncursors_directory = hyprcursors\n")
        (hypr / "hyprcursors/left_ptr.hlc").write_bytes(packed_shape())
        broken = tmp / "data/icons/zulu-broken"
        (broken / "hyprcursors").mkdir(parents=True)
        (broken / "manifest.hl").write_text("name = Zulu Broken\ncursors_directory = hyprcursors\n")
        (broken / "hyprcursors/left_ptr.hlc").write_bytes(packed_shape(b"not a PNG"))
        config_path = tmp / "rediwm-config.toml"
        proc, log = spawn_compositor(
            tmp, config_content='[input]\npointer_speed = 0.4\ncursor_theme = "default"\n[compositor]\nxwayland = false\n',
            env_extra={"HOME": str(tmp / "home"), "XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "share"),
                       "XCURSOR_PATH": str(tmp / "icons"), "XCURSOR_THEME": "", "DBUS_SESSION_BUS_ADDRESS": ""})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.action('open_control_center')
                time.sleep(.3)

                def widgets():
                    return ipc.get_widget_tree("control_center")["widgets"]

                def click(widget):
                    panel = ipc.get_shell_state()["control_center"]["box"]
                    box = widget["box"]
                    ipc.click_at(round(panel["x"] + box["x"] + box["width"] / 2),
                                 round(panel["y"] + box["y"] + box["height"] / 2))
                    time.sleep(.2)

                def cursor_select():
                    return UIDriver(ipc).scroll_into_view("cursor_theme")

                def saved(key="cursor_theme"):
                    return tomllib.loads(config_path.read_text())["input"].get(key, "")

                def pick(downs):
                    click(cursor_select())
                    ipc.key_press("Home")
                    for _ in range(downs):
                        ipc.key_press("Down")
                    ipc.key_press("Return")
                    time.sleep(.4)

                def loaded(name):
                    return f"Loaded cursor theme '{name}'" in (tmp / "compositor.log").read_text()

                click(next(w for w in widgets() if w["label"] == "Appearance"))
                assert not cursor_select()["is_disabled"]
                # System default, then the bundled Dark and Light, then Aardvark.
                pick(1)
                assert saved() == "phinger-cursors-dark", config_path.read_text()
                wait_for(lambda: loaded("phinger-cursors-dark"), "dark theme did not load live")
                pick(2)
                assert saved() == "phinger-cursors-light"
                wait_for(lambda: loaded("phinger-cursors-light"), "light theme did not load live")
                pick(3)
                assert saved() == "aardvark"
                # Hyprcursor keeps the Xcursor companion and selects by directory id.
                pick(4)
                assert saved("hyprcursor_theme") == "zebra-hypr", config_path.read_text()
                assert saved() == "aardvark"
                wait_for(lambda: "Loaded Hyprcursor theme 'zebra-hypr'" in (tmp / "compositor.log").read_text(),
                         "hyprcursor theme did not load live")
                pick(5)
                wait_for(lambda: "Hyprcursor theme 'zulu-broken' did not load" in (tmp / "compositor.log").read_text(),
                         "broken hyprcursor theme was accepted")
                assert cursor_select()["selected_index"] == 4
                assert saved("hyprcursor_theme") == "zebra-hypr"
                assert saved() == "aardvark"
                pick(0)
                assert saved() == "default"
                assert saved("hyprcursor_theme") == ""
                assert tomllib.loads(config_path.read_text())["input"]["pointer_speed"] == .4
                assert ipc.get_input_state()["cursor_name"] == "default"
                # A missing id stays in the file and the companion keeps drawing.
                text = config_path.read_text()
                if 'hyprcursor_theme = ""' in text:
                    text = text.replace('hyprcursor_theme = ""', 'hyprcursor_theme = "missing-hypr"', 1)
                else:
                    text = text.replace('cursor_theme = "default"',
                                        'cursor_theme = "default"\nhyprcursor_theme = "missing-hypr"', 1)
                config_path.write_text(text)
                wait_for(lambda: "Hyprcursor theme 'missing-hypr' did not load" in (tmp / "compositor.log").read_text(),
                         "missing hyprcursor theme was not reported")
                assert saved("hyprcursor_theme") == "missing-hypr"
                assert ipc.get_input_state()["cursor_name"] == "default"
            stop_process(proc)
            assert proc.returncode == 0, (tmp / "compositor.log").read_text()
        finally:
            if proc.poll() is None:
                stop_process(proc)
            log.close()
    print("PASS: cursor theme discovery, Hyprcursor switch, persistence and invalid-theme fallback")


if __name__ == "__main__":
    run()
