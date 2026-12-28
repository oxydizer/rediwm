"""Verify Clint's live wallpaper provenance through private KMS, config and files."""
import os
from pathlib import Path
import tempfile

from PIL import Image
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def main():
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    with tempfile.TemporaryDirectory(prefix="clint-wallpaper-ipc-") as directory:
        root = Path(directory)
        dirs = {key: str(root / name) for key, name in (
            ("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
            ("XDG_CACHE_HOME", "cache"), ("XDG_STATE_HOME", "state"))}
        for path in dirs.values():
            Path(path).mkdir()
        wallpapers = Path(dirs["XDG_DATA_HOME"]) / "rediwm/wallpapers"
        wallpapers.mkdir(parents=True)
        fallback = wallpapers / "default.png"
        first = root / "first.png"
        different_name_same_pixels = root / "different-name.png"
        invalid = root / "invalid.png"
        Image.new("RGB", (17, 19), "#102030").save(fallback)
        Image.new("RGB", (31, 23), "#a0c0ef").save(first)
        different_name_same_pixels.write_bytes(first.read_bytes())
        invalid.write_bytes(b"not an image")

        def config(path):
            return f'[compositor]\nxwayland = false\nwallpaper = "{path}"\n'

        proc, log = spawn_compositor(root, renderer="pixman", config_content=config(first),
                                     env_extra=dict(dirs, REDIWM_IPC_AUTOMATION="0"))
        try:
            with IPCClient(root, timeout=15) as ipc:
                assert "get_wallpaper" in ipc.query("capabilities")

                def expect(configured, displayed, width, height, failed):
                    def matches():
                        data = ipc.query("get_wallpaper")
                        return data if data == {
                            "configured": str(configured), "resolved_path": str(configured),
                            "displayed_path": str(displayed), "width": width, "height": height,
                            "loading": False, "failed": failed,
                        } else None
                    return wait_for(matches, f"wallpaper provenance not observed: {configured} => {displayed}", timeout=15)

                def replace(path):
                    target = root / "rediwm-config.toml"
                    temp = target.with_suffix(".new")
                    temp.write_text(config(path))
                    temp.replace(target)

                expect(first, first, 31, 23, False)
                replace(different_name_same_pixels)
                expect(different_name_same_pixels, different_name_same_pixels, 31, 23, False)
                replace(invalid)
                expect(invalid, fallback, 17, 19, True)
                replace(first)
                expect(first, first, 31, 23, False)
                print("PASS: live wallpaper source, identical-pixel path replacement, failed decode/fallback provenance and recovery")
        finally:
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    main()
