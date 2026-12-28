"""Verify Clint's live wallpaper provenance through private KMS, config and files."""
import os
from pathlib import Path
import tempfile
import tomllib

from PIL import Image
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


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

        test_pack = Path(dirs["XDG_DATA_HOME"]) / "rediwm/themes/test-ipc-appearance"
        test_pack.mkdir(parents=True)
        (test_pack / "theme.toml").write_text(
            '[meta]\nformat = 1\nid = "test-ipc-appearance"\nname = "IPC Appearance Test"\n'
            '[theme]\naccent = "#3366cc"\napp_bg = "#426784"\n'
            '[assets]\ncolor_scheme = "light"\n'
        )
        env = dict(dirs, REDIWM_IPC_AUTOMATION="0")
        # Never read the login's external theme override.
        env["REDIWM_THEME"] = str(root / "private-theme-override.toml")
        (root / "private-theme-override.toml").write_text('[theme]\nwindow_fg = "#abcdef"\n')

        def config(path):
            # The preset must preserve this personally selected accent.
            return f'[compositor]\nxwayland = false\nwallpaper = "{path}"\n[theme]\naccent = "#115599"\n'

        proc, log = spawn_compositor(root, renderer="pixman", config_content=config(first),
                                     env_extra=env)
        try:
            with IPCClient(root, timeout=15) as ipc:
                assert {"get_wallpaper", "set_wallpaper", "theme.apply", "set_accent_color"} <= set(ipc.query("capabilities"))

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
                target = root / "rediwm-config.toml"

                def refuse(name, params, error):
                    before = target.read_bytes()
                    theme = ipc.query("get_theme")
                    wallpaper = ipc.query("get_wallpaper")
                    try:
                        ipc.action(name, params)
                    except IPCError as exc:
                        assert error in str(exc), (error, exc)
                    else:
                        raise AssertionError(f"{name} did not refuse {params}")
                    assert target.read_bytes() == before, "rejected change changed persisted preferences"
                    assert ipc.query("get_theme") == theme, "rejected change altered the live palette"
                    assert ipc.query("get_wallpaper") == wallpaper, "rejected change altered the live wallpaper"

                def assert_color(tokens, field, text):
                    want = [int(text[i:i+2], 16) / 255 for i in (0, 2, 4)] + [1]
                    assert all(abs(a-b) < .001 for a, b in zip(tokens[field], want)), (field, tokens[field], want)

                refuse("theme.apply", {"id": "../invalid"}, "ThemeNotFound")
                refuse("theme.apply", {"id": "not-a-real-theme"}, "ThemeNotFound")
                ipc.action("theme.apply", {"id": "test-ipc-appearance"})
                assert ipc.query("theme.list")["active"] == "test-ipc-appearance"
                assert tomllib.loads(target.read_text())["theme"] == {
                    "base": "test-ipc-appearance", "accent": "#115599",
                }
                look = ipc.query("get_theme")
                assert look["dark_mode"] is False
                assert_color(look["tokens"], "accent", "115599")
                assert_color(look["tokens"], "app_bg", "426784")
                assert_color(look["tokens"], "window_fg", "abcdef")
                expect(first, first, 31, 23, False)
                ipc.action("set_accent_color", {"color": "#224488"})
                assert_color(ipc.query("get_theme")["tokens"], "accent", "224488")
                assert tomllib.loads(target.read_text())["theme"]["accent"].startswith("rgba(34,68,136,")
                assert (root / "private-theme-override.toml").read_text() == '[theme]\nwindow_fg = "#abcdef"\n'
                refuse("set_accent_color", {"color": "#112233", "persist": False}, "Unsupported")
                # An external overlay takes precedence; reject a masked save
                # rather than silently changing a file without changing pixels.
                override = root / "private-theme-override.toml"
                override.write_text('[theme]\nwindow_fg = "#abcdef"\naccent = "#8899aa"\n')
                ipc.action("reload_config")
                assert_color(ipc.query("get_theme")["tokens"], "accent", "8899aa")
                refuse("set_accent_color", {"color": "#334455"}, "AccentOverridden")
                assert 'accent = "#8899aa"' in override.read_text()
                override.write_text('[theme]\nwindow_fg = "#abcdef"\n')
                ipc.action("reload_config")
                assert_color(ipc.query("get_theme")["tokens"], "accent", "224488")
                refuse("set_wallpaper", {"path": str(invalid)}, "InvalidWallpaper")
                refuse("set_wallpaper", {"path": str(root / "missing.png")}, "InvalidWallpaper")
                refuse("set_wallpaper", {"path": str(root)}, "InvalidWallpaper")
                # A concurrent checked writer owns this temporary reservation.
                # The appearance transaction must leave both config and live
                # state untouched, and must not delete the competing file.
                reservation = Path(str(target) + ".setting-save.tmp")
                reservation.write_bytes(b"reservation from another writer")
                try:
                    refuse("set_wallpaper", {"path": str(different_name_same_pixels)}, "PathAlreadyExists")
                    refuse("theme.apply", {"id": "redi-mocha"}, "PathAlreadyExists")
                    refuse("set_accent_color", {"color": "#556677"}, "PathAlreadyExists")
                    assert reservation.read_bytes() == b"reservation from another writer"
                finally:
                    reservation.unlink()
                refuse("set_wallpaper", {"path": str(different_name_same_pixels), "persist": False}, "Unsupported")
                ipc.action("set_wallpaper", {"path": str(different_name_same_pixels)})
                expect(different_name_same_pixels, different_name_same_pixels, 31, 23, False)
                assert tomllib.loads(target.read_text())["compositor"]["wallpaper"] == str(different_name_same_pixels)
                ipc.action("set_wallpaper", {"path": ""})
                wait_for(lambda: ipc.query("get_wallpaper")["displayed_path"] == str(fallback),
                         "empty wallpaper path did not select default", timeout=15)
                assert tomllib.loads(target.read_text())["compositor"]["wallpaper"] == ""
                ipc.action("set_wallpaper", {"path": str(first)})
                expect(first, first, 31, 23, False)
                # External writes remain observable independently of the IPC
                # validation, including deliberately malformed image fallback.
                replace(different_name_same_pixels)
                expect(different_name_same_pixels, different_name_same_pixels, 31, 23, False)
                replace(invalid)
                expect(invalid, fallback, 17, 19, True)
                replace(first)
                expect(first, first, 31, 23, False)
                print("PASS: persisted theme, accent and wallpaper mutations, personal/overlay preservation, unchanged config/appearance on rejected changes, and external wallpaper fallback")
        finally:
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    main()
