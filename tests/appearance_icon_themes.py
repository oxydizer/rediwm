#!/usr/bin/env python3
"""Appearance > Icon theme: the selector lists only themes whose index.theme
declares icon subdirectories. Cursor-only themes in the bundled cursor
generator's format, cursor inheritance aliases, hidden icon themes and
broken metadata stay out of the icon selector, while the cursor-only and
combined fixtures remain selectable in the cursor selector."""
from pathlib import Path
import tempfile
import time
import tomllib

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-icon-themes-") as directory:
        tmp = Path(directory)
        icons = tmp / "data/icons"

        def theme(name, index, *dirs):
            root = icons / name
            root.mkdir(parents=True)
            (root / "index.theme").write_text(index)
            for d in dirs:
                (root / d).mkdir(parents=True)
                (root / d / "icon.png").write_text("x")

        # Cursor-only artwork in the bundled generator's format: [Icon Theme]
        # metadata with a name and a comment, no icon subdirectories.
        theme("cursor-art",
              "[Icon Theme]\nName=Cursor Art\nComment=Cursor-only artwork\n",
              "cursors")
        # A cursor-only inheritance alias, as Xcursor "default" themes use.
        theme("alias-cursor", "[Icon Theme]\nInherits=cursor-art\n")
        # An icon-only theme; a combined icon and cursor theme; a theme
        # whose icons only live in scaled directories.
        theme("alpha-icons",
              "[Icon Theme]\nName=Alpha\nDirectories=48x48/apps\n"
              "[48x48/apps]\nSize=48\nType=Fixed\n", "48x48/apps")
        theme("combo-theme",
              "[Icon Theme]\nName=Mixed Combo\nDirectories=48x48/apps\n"
              "[48x48/apps]\nSize=48\n", "48x48/apps", "cursors")
        theme("scaled-icons",
              "[Icon Theme]\nName=Scaled\nScaledDirectories=48x48@2x/apps\n"
              "[48x48@2x/apps]\nSize=48\nScale=2\n", "48x48@2x/apps")
        # Hidden: usable through inheritance, never offered as a choice.
        theme("hidden-icons",
              "[Icon Theme]\nName=Hidden\nHidden=true\nDirectories=48x48/apps\n"
              "[48x48/apps]\nSize=48\n", "48x48/apps")
        # Malformed metadata and a directory without any.
        theme("broken-theme", "not an icon theme index\n")
        (icons / "no-metadata").mkdir(parents=True)
        for empty in ("home", "share", "xcursors"):
            (tmp / empty).mkdir()
        config_path = tmp / "rediwm-config.toml"
        proc, log = spawn_compositor(
            tmp, config_content="[compositor]\nxwayland = false\n",
            env_extra={"HOME": str(tmp / "home"), "XDG_DATA_HOME": str(tmp / "data"),
                       "XDG_DATA_DIRS": str(tmp / "share"), "XCURSOR_PATH": str(tmp / "xcursors"),
                       "XCURSOR_THEME": "", "DBUS_SESSION_BUS_ADDRESS": ""})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.action("open_control_center")
                time.sleep(.3)
                ui = UIDriver(ipc)

                def click(widget):
                    panel = ipc.get_shell_state()["control_center"]["box"]
                    box = widget["box"]
                    ipc.click_at(round(panel["x"] + box["x"] + box["width"] / 2),
                                 round(panel["y"] + box["y"] + box["height"] / 2))
                    time.sleep(.2)

                def pick(name, index):
                    click(ui.scroll_into_view(name))
                    ipc.key_press("Home")
                    for _ in range(index):
                        ipc.key_press("Down")
                    ipc.key_press("Return")
                    time.sleep(.4)

                def config():
                    return tomllib.loads(config_path.read_text())

                click(next(w for w in ui.widgets() if w["label"] == "Appearance"))

                # The icon selector's population: the system default, then
                # exactly the fixtures whose metadata declares icon
                # subdirectories. Cursor-only themes (bundled generator
                # format), the cursor alias, the hidden theme, the broken
                # index and the unrelated directory never appear.
                icon_select = ui.scroll_into_view("icon_theme")
                assert not icon_select["is_disabled"]
                assert icon_select["options"] == [
                    "System default", "alpha-icons", "combo-theme", "scaled-icons",
                ], icon_select["options"]

                # Picking commits through the real selector: the system
                # default stays available and a declared theme persists.
                assert icon_select["selected_index"] == 0
                pick("icon_theme", 2)
                assert config()["compositor"].get("icon_theme") == "combo-theme", config_path.read_text()
                pick("icon_theme", 0)
                assert config()["compositor"].get("icon_theme", "") == "", config_path.read_text()

                # The cursor-only and combined fixtures remain cursor
                # choices; the alias, the hidden, the broken and the
                # metadata-less directories never were cursor themes.
                cursor_select = ui.scroll_into_view("cursor_theme")
                assert cursor_select["options"][0] == "System default", cursor_select["options"]
                assert "Cursor Art" in cursor_select["options"], cursor_select["options"]
                assert "Mixed Combo" in cursor_select["options"], cursor_select["options"]
                pick("cursor_theme", cursor_select["options"].index("Cursor Art"))
                assert config()["input"].get("cursor_theme") == "cursor-art", config_path.read_text()
            stop_process(proc)
            assert proc.returncode == 0, (tmp / "compositor.log").read_text()
        except Exception:
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            if proc.poll() is None:
                stop_process(proc)
            log.close()
    print("PASS: icon theme selector lists only themes with declared icon subdirectories")


if __name__ == "__main__":
    run()
