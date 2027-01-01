#!/usr/bin/env python3
"""A pipe, socket or folder in place of `config.toml` or of an icon theme's
index holds nothing up in Clint: reloads fail and say so, other work goes on,
and an ordinary file is taken again. Disposable directories on a private
simulated display, no host session or files."""
import os
from pathlib import Path
import shutil
import socket
import stat
import sys
import tempfile
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process

CONFIG = '[ipc]\nautomation = false\n[compositor]\nxwayland = false\nwallpaper = "{}"\n{}'


def run():
    with tempfile.TemporaryDirectory(prefix="clint-files-") as directory:
        tmp = Path(directory)
        one, two = str(tmp / "one.png"), str(tmp / "two.png")
        Image.new("RGB", (40, 30), "navy").save(one)
        Image.new("RGB", (50, 30), "teal").save(two)
        icons = tmp / "data/icons"
        for name in ("Pipe", "Whole"):
            (icons / name).mkdir(parents=True)
        os.mkfifo(icons / "Pipe/index.theme")
        (icons / "Whole/index.theme").write_text("[Icon Theme]\nName=Whole\nDirectories=48x48/places\n[48x48/places]\nSize=48\n")
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(one, ""),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "0", "XDG_DATA_HOME": str(tmp / "data")})
        try:
            with IPCClient(tmp, timeout=6) as ipc:
                status = lambda: ipc.query("get_config_status")
                wallpaper = lambda: ipc.query("get_wallpaper")
                config = Path(status()["config_path"])
                base = config.read_text()
                shown = lambda path: wait_for(lambda: (wallpaper()["displayed_path"], wallpaper()["loading"]) == (path, False), f"{path}: {wallpaper()}", timeout=6)
                shown(one)

                def put(make):
                    """As a file manager or a sync tool does: made beside it, then moved over it."""
                    other = config.with_name("other")
                    make(other)
                    os.replace(other, config)

                def bad(make, kind):
                    config.unlink()  # a folder cannot be moved over a file
                    generation = status()["generation"]
                    started = time.monotonic()
                    put(make)
                    wait_for(lambda: status()["last_reload_result"] == "failed" and status()["last_reload_error"] == "NotRegular", f"refused: {status()}", timeout=6)
                    # The same worker looks for themes: it is free.
                    assert ipc.query("theme.list")["packs"] and wallpaper()["displayed_path"] == one
                    assert time.monotonic() - started < 6 and status()["generation"] == generation
                    assert kind(os.lstat(config).st_mode), "it was replaced"

                def good(path):
                    if config.is_dir() and not config.is_symlink():
                        config.rmdir()
                    put(lambda other: other.write_text(base.replace(one, path)))
                    wait_for(lambda: status()["last_reload_result"] == "ok", f"taken again: {status()}", timeout=6)
                    shown(path)

                bad(os.mkfifo, stat.S_ISFIFO)
                good(two)
                good(one)
                pipe = tmp / "pipe"
                os.mkfifo(pipe)
                bad(lambda other: other.symlink_to(pipe), stat.S_ISLNK)
                good(one)
                with socket.socket(socket.AF_UNIX) as listener:
                    bad(lambda other: listener.bind(str(other)), stat.S_ISSOCK)
                good(one)
                bad(lambda other: other.mkdir(), stat.S_ISDIR)
                good(one)
                # A link to an ordinary file is read as before.
                real = tmp / "real.toml"
                real.write_text(base.replace(one, two))
                put(lambda other: other.symlink_to(real))
                shown(two)
                good(one)

                # The desktop's worker looks for icons before the wallpaper.
                for theme in ("Pipe", "Whole"):
                    put(lambda other: other.write_text(base.replace(one, two).replace("[compositor]\n", f'[compositor]\nicon_theme = "{theme}"\n')))
                    shown(two)
                    good(one)
                assert stat.S_ISFIFO(os.lstat(icons / "Pipe/index.theme").st_mode)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(tmp / "data", ignore_errors=True)
            stop_process(compositor)
            log.close()
    print("PASS: no pipe, socket or folder holds up the config or the icons")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
