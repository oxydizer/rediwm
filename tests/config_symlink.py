#!/usr/bin/env python3
"""A `config.toml` that is a link, in the usual dotfiles way.

A save by the desktop changes the file at the end and keeps the links; a change
of that file, of a link on the way or of a missing target reaches the desktop.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint.
"""
import os
from pathlib import Path
import stat
import sys
import tempfile
import time

sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

CONFIG = """[ipc]
automation = true
[compositor]
xwayland = false
desktop_mode = "scrolling"
[night_light]
enabled = true
schedule = "always"
temperature = {}
# mine
"""


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-config-link-") as directory:
        tmp = Path(directory)
        config = tmp / "rediwm-config.toml"
        dotfiles, other = tmp / "dotfiles", tmp / "other"
        for folder in (dotfiles, other, dotfiles / "desk"):
            folder.mkdir()
        target = dotfiles / "desk/config.toml"
        # Two links: a relative one, then one within the dotfiles.
        (dotfiles / "current").symlink_to("desk/config.toml")
        config.symlink_to("dotfiles/current")
        target.write_text("")
        target.chmod(0o640)
        process, log = spawn_compositor(tmp, config_content=CONFIG.format(4000))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                def generation():
                    return ipc.get_config()["generation"]

                def warmth():
                    return ipc.get_night_light()["temperature"]

                def links():
                    return os.readlink(config), os.readlink(dotfiles / "current")

                def follows(change, expected, what):
                    change()
                    wait_for(lambda: warmth() == expected, f"{what}: {expected}, not {warmth()}, {ipc.get_config()}")

                def replace(path, text):
                    fresh = path.with_name("editor.new")
                    fresh.write_text(text)
                    os.replace(fresh, path)

                assert warmth() == 4000, ipc.get_night_light()
                assert links() == ("dotfiles/current", "desk/config.toml")
                before = generation()

                # Settings saves, as for anyone who flips a switch there.
                ipc.open_control_center()
                ui = UIDriver(ipc)
                ui.click("control_center/settings_sidebar/nav/audio")
                wait_for(lambda: any(w.get("name") == "sound_enabled" for w in ui.widgets()), "the page is shown")

                def flip():
                    ui.scroll_into_view("sound_enabled")
                    ui.click(ui.find("sound_enabled", panel="control_center"))

                flip()
                wait_for(lambda: "sound_enabled = false" in target.read_text(), f"the target takes the save: {target.read_text()}")
                assert links() == ("dotfiles/current", "desk/config.toml"), "the save replaced a link"
                assert not target.is_symlink() and stat.S_IMODE(target.stat().st_mode) == 0o640
                assert "# mine" in target.read_text() and "temperature = 4000" in target.read_text()
                wait_for(lambda: generation() > before, "the desktop reads its own save back")

                # Someone else saves, in place and by a move.
                follows(lambda: target.write_text(CONFIG.format(4100)), 4100, "written in place")
                follows(lambda: replace(target, CONFIG.format(4200)), 4200, "replaced")

                # The link in the middle, then the first one, lead elsewhere.
                (other / "config.toml").write_text(CONFIG.format(4300))

                def lead(link, to):
                    fresh = link.with_name("link.new")
                    fresh.symlink_to(to)
                    os.replace(fresh, link)

                follows(lambda: lead(dotfiles / "current", "../other/config.toml"), 4300, "the middle link moved")
                follows(lambda: replace(other / "config.toml", CONFIG.format(4400)), 4400, "the new target is watched")
                follows(lambda: lead(config, target), 4200, "the first link moved")
                follows(lambda: replace(target, CONFIG.format(4500)), 4500, "and its target")

                # To nothing: the desktop keeps what it has, and makes no file.
                lead(config, "later/config.toml")
                flip()
                time.sleep(0.5)
                assert not (tmp / "later").exists() and warmth() == 4500 and config.is_symlink()
                assert "sound_enabled" not in target.read_text()
                (tmp / "later").mkdir()
                follows(lambda: (tmp / "later/config.toml").write_text(CONFIG.format(4600)), 4600, "the target appears")
                left = [path.name for path in tmp.rglob("*.tmp")]
                assert not left, left
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-1500:])
            raise
        finally:
            stop_process(process)
            log.close()
    print("PASS: a linked config keeps its links when saved and is followed wherever they lead", flush=True)


if __name__ == "__main__":
    run()
