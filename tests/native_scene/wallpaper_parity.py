#!/usr/bin/env python3
"""Clint's wallpaper as Classic treats it: the last good picture stays when no
other can be shown, Settings knows the chosen file, and a preview is shown but
never saved. Real pixels of two simulated displays, its own plain pictures, a
copy of the desktop that has no bundled ones, no host session."""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, ROOT, spawn_compositor, stop_process

CONFIG = '[ipc]\nautomation = true\n[compositor]\nxwayland = false\nwallpaper = "{}"\n'
COLORS = {"red": 0xffff0000, "green": 0xff00ff00, "blue": 0xff0000ff, "white": 0xffffffff, "yellow": 0xffffff00}


def run():
    with tempfile.TemporaryDirectory(prefix="clint-wallpaper-parity-") as directory:
        tmp = Path(directory)
        built = Path(os.environ.get("REDIWM_TEST_CLINT_BINARY", ROOT / "zig-out/bin/rediwm-native-desktop")).parent
        (tmp / "bin").mkdir()
        for name in ("rediwm-native-desktop", "rediwm-image-decode"):
            shutil.copy(built / name, tmp / "bin")
        own = tmp / "data/rediwm/wallpapers"
        pack = tmp / "data/rediwm/themes/parity"
        own.mkdir(parents=True)
        (pack / "wallpapers").mkdir(parents=True)

        def picture(path, color):
            Image.new("RGB", (64, 40), "#%06x" % (COLORS[color] & 0xffffff)).save(path)
            return str(path)

        default = picture(own / "default.png", "white")
        red, green, blue = (picture(tmp / f"{color}.png", color) for color in ("red", "green", "blue"))
        packed = picture(pack / "wallpapers/pack.png", "yellow")
        (pack / "theme.toml").write_text('[meta]\nname = "Parity"\n[assets]\nwallpaper = "pack.png"\n')
        absent = str(tmp / "absent.png")
        held = tmp / "held.png"  # opening it waits for its other end
        os.mkfifo(held)
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs="2", binary=tmp / "bin/rediwm-native-desktop", config_content=CONFIG.format(red),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "1", "XDG_DATA_HOME": str(tmp / "data")})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                config = Path(ipc.query("get_config_status")["config_path"])
                base = config.read_text()
                with_wallpaper = lambda value, more="": base.replace(f'"{red}"', f'"{value}"') + more
                save = lambda value, more="": config.write_text(with_wallpaper(value, more))
                state = lambda: ipc.query("get_wallpaper")
                source = lambda: ipc.request(raw_cmd={"version": 1, "id": 2, "command": "get_settings_state"})["wallpaper_source"]

                def ask(action, client=ipc):
                    reply = client.send_raw(json.dumps({"version": 1, "id": 7, "command": "settings_action", "params": {"action": action}}))
                    assert "Ok" in reply, (action, reply)

                def shows(color):
                    try:
                        return all(ipc.sample_pixels(300, 300, output=name)["pixels"] == [COLORS[color]] for name in ("NATIVE-1", "NATIVE-2"))
                    except IPCError as error:
                        # The frame with the change is still on its way.
                        assert str(error) == "CaptureUnavailable", error
                        return False

                def says(configured, displayed, color, failed=False, chosen=None):
                    def settled():
                        now = state()
                        return (now["configured"], now["displayed_path"], now["loading"], now["failed"]) == (configured, displayed, False, failed)
                    wait_for(settled, f"{configured}: {state()}")
                    try:
                        wait_for(lambda: shows(color), f"{color} on both displays")
                    except AssertionError:
                        print([ipc.sample_pixels(300, 300, output=name) for name in ("NATIVE-1", "NATIVE-2")])
                        raise
                    assert source() == chosen, (source(), chosen)

                says(red, red, "red", chosen=red)
                # A default in its place: still the chosen file for Settings.
                save(absent)
                says(absent, default, "white", failed=True, chosen=absent)
                save(red)
                says(red, red, "red", chosen=red)
                # Not even a default: the picture stays.
                Path(default).unlink()
                save(absent)
                says(absent, red, "red", failed=True)
                assert (state()["width"], state()["height"], state()["resolved_path"]) == (64, 40, absent)
                save(green)
                says(green, green, "green", chosen=green)
                save("", '[theme]\nbase = "parity"\n')
                says("", packed, "yellow", chosen=packed)
                save(red)
                says(red, red, "red", chosen=red)

                # Settings hears of a load that ends by itself.
                with IPCClient(tmp, timeout=15) as stream:
                    stream.sock.sendall(b'{"version":1,"command":"event_stream","params":{"events":["settings_changed"]}}\n')
                    save(held)
                    wait_for(lambda: state()["loading"], "loading")
                    time.sleep(0.3)
                    stream.sock.setblocking(False)
                    try:
                        while stream.sock.recv(65536):
                            pass
                    except BlockingIOError:
                        pass
                    stream.sock.settimeout(5)
                    held.open("wb").close()
                    assert b"SettingsChanged" in stream.sock.recv(65536)
                says(str(held), red, "red", failed=True)
                save(red)
                says(red, red, "red", chosen=red)

                # A preview is shown, step by step, and nothing is written.
                saved = (config.read_bytes(), config.stat().st_mtime_ns)
                unsaved = lambda: (config.read_bytes(), config.stat().st_mtime_ns) == saved
                ask({"preview": with_wallpaper(green)})
                says(green, green, "green", chosen=green)
                ask({"preview": with_wallpaper(blue)})
                says(blue, blue, "blue", chosen=blue)
                ask({"preview": with_wallpaper("", '[theme]\nbase = "parity"\n')})
                says("", packed, "yellow", chosen=packed)
                ask({"end_preview": {}})
                says(red, red, "red", chosen=red)
                # Ended while it still loads: what comes of it later counts for nothing.
                ask({"preview": with_wallpaper(held)})
                wait_for(lambda: state()["configured"] == str(held) and state()["loading"], "the preview loads")
                ask({"end_preview": {}})
                wait_for(lambda: state()["configured"] == red, "the saved one")
                assert state()["loading"] and state()["displayed_path"] == red, state()
                held.open("wb").close()
                says(red, red, "red", chosen=red)
                # Another client takes over, and its leaving ends the preview.
                ask({"preview": with_wallpaper(green)})
                with IPCClient(tmp, timeout=15) as other:
                    ask({"preview": with_wallpaper(blue)}, other)
                    says(blue, blue, "blue", chosen=blue)
                    ask({"end_preview": {}})  # no longer its own
                    time.sleep(0.2)
                    says(blue, blue, "blue", chosen=blue)
                says(red, red, "red", chosen=red)
                assert unsaved(), "a preview was saved"
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            stop_process(compositor)
            log.close()
    print("PASS: wallpaper retention, Settings source and previews on two displays")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
