#!/usr/bin/env python3
"""What happens around a config file while the desktop runs.

`folders`: a folder on the way to it is a link that moves, or is exchanged,
with nothing said in the folder it was before.
`saves`: another program's save is not disturbed, and a save opens the file to
nobody.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint.
"""
import fcntl
import os
from pathlib import Path
import stat
import struct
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
"""
LIST = "system.posix_acl_default"


def desktop(directory, config, check):
    process, log = spawn_compositor(directory, env_extra={"REDIWM_CONFIG": str(config)})
    try:
        with IPCClient(directory, timeout=15) as ipc:
            check(ipc, process.pid)
    except BaseException:
        log.flush()
        sys.stderr.write(Path(log.name).read_text()[-1500:])
        raise
    finally:
        stop_process(process)
        log.close()


def inotify_watches(pid):
    return sum(path.read_text().count("inotify wd:") for path in Path(f"/proc/{pid}/fdinfo").iterdir())


def folders(tmp):
    # `home/rediwm` leads to `dots/current/desk`, and `current` to a folder.
    for name, value in (("one", 4000), ("two", 4100), ("three", 4200)):
        (tmp / name / "desk").mkdir(parents=True)
        (tmp / name / "desk/config.toml").write_text(CONFIG.format(value))
    (tmp / "home").mkdir()
    (tmp / "dots").mkdir()
    (tmp / "dots/current").symlink_to("../one")
    (tmp / "home/rediwm").symlink_to("../dots/current/desk")

    def check(ipc, pid):
        def warmth():
            return ipc.get_night_light()["temperature"]

        def generation():
            return ipc.get_config()["generation"]

        def lead(to):
            fresh = tmp / "dots/new"
            fresh.symlink_to(to)
            os.replace(fresh, tmp / "dots/current")

        def follows(expected, what):
            wait_for(lambda: warmth() == expected, f"{what}: {expected}, not {warmth()}")

        def quiet(change, what):
            time.sleep(0.4)
            before = generation(), warmth()
            change()
            time.sleep(0.6)
            assert (generation(), warmth()) == before, f"{what}: {before}, now {generation(), warmth()}"

        assert warmth() == 4000, ipc.get_night_light()
        lead("../two")
        follows(4100, "a link to a folder moved")
        quiet(lambda: (tmp / "one/desk/config.toml").write_text(CONFIG.format(4900)), "the old folder is left alone")
        (tmp / "two/desk/config.toml").write_text(CONFIG.format(4150))
        follows(4150, "the new folder is watched")
        # The folder above the link's end, exchanged as a whole.
        (tmp / "two").rename(tmp / "old")
        (tmp / "three").rename(tmp / "two")
        follows(4200, "a folder exchanged")
        quiet(lambda: (tmp / "old/desk/config.toml").write_text(CONFIG.format(4900)), "the exchanged folder is left alone")

        # To nothing, which comes later and is written slowly.
        quiet(lambda: lead("../later"), "a link to nothing")
        quiet(lambda: (tmp / "later/desk").mkdir(parents=True), "a folder without the file")

        with (tmp / "later/desk/config.toml").open("w") as file:
            def half():
                file.write(CONFIG.format(4300).split("[night_light]")[0])
                file.flush()
            quiet(half, "half a file")
            file.write("[night_light]" + CONFIG.format(4300).split("[night_light]")[1])
        follows(4300, "the whole file")

        # There and back does not pile up watches.
        before = inotify_watches(pid)
        assert before > 0
        for _ in range(3):
            lead("../two")
            follows(4200, "back")
            lead("../later")
            follows(4300, "and forth")
        time.sleep(0.3)
        assert inotify_watches(pid) == before, (before, inotify_watches(pid))

    desktop(tmp, tmp / "home/rediwm/config.toml", check)


def saves(tmp):
    folder = tmp / "own"
    folder.mkdir()
    config = folder / "config.toml"
    config.write_text(CONFIG.format(4000))
    config.chmod(0o640)
    # New files in the folder let another user in, which this one never did.
    nobody = 0xffffffff
    entries = ((1, 7, nobody), (2, 6, 12345), (4, 5, nobody), (16, 7, nobody), (32, 0, nobody))
    os.setxattr(folder, LIST, struct.pack("<I", 2) + b"".join(struct.pack("<HHI", *entry) for entry in entries))
    temporary = config.with_name("config.toml.setting-save.tmp")

    def check(ipc, pid):
        ipc.open_control_center()
        ui = UIDriver(ipc)
        ui.click("control_center/settings_sidebar/nav/audio")
        wait_for(lambda: any(w.get("name") == "sound_enabled" for w in ui.widgets()), "the page is shown")

        def flip():
            ui.scroll_into_view("sound_enabled")
            ui.click(ui.find("sound_enabled", panel="control_center"))

        flip()
        wait_for(lambda: "sound_enabled" in config.read_text(), "the switch is saved")
        assert "system.posix_acl_access" not in os.listxattr(config), "the save let another user in"
        assert stat.S_IMODE(config.stat().st_mode) == 0o640
        time.sleep(0.5)

        # Another program has been saving for an hour, and is not done.
        with temporary.open("w") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            other.write("theirs")
            other.flush()
            os.utime(temporary, (time.time() - 3600,) * 2)
            before = config.read_text()
            flip()
            time.sleep(0.8)
            assert temporary.exists() and temporary.read_text() == "theirs", "their file is gone"
            assert config.read_text() == before
        # It was cut short: nobody holds the file now.
        flip()
        wait_for(lambda: config.read_text() != before, "the next save clears it away")
        wait_for(lambda: not temporary.exists(), "nothing is left")

    desktop(tmp, config, check)


if __name__ == "__main__":
    for part in sys.argv[1:] or ("folders", "saves"):
        with tempfile.TemporaryDirectory(prefix="rediwm-config-life-") as directory:
            {"folders": folders, "saves": saves}[part](Path(directory))
        print(f"PASS: {part}", flush=True)
