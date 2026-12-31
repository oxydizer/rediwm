#!/usr/bin/env python3
"""Check RediFonts preview and installation in an isolated desktop."""
import os
import shlex
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

from PIL import Image, ImageChops

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from xwayland_support import wait_for

BIN = Path(os.environ.get("REDIWM_TEST_BIN_DIR", ROOT / "zig-out/bin")).resolve()


def private_env(root):
    return dict(HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
                XDG_STATE_HOME=str(root / "state"), XDG_DATA_HOME=str(root / "data"),
                XDG_CACHE_HOME=str(root / "cache"), XDG_RUNTIME_DIR=str(root),
                TZ="UTC", REDIWM_APP_SCOPES="0",
                DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"],
                PATH=f"{BIN}:{os.environ['PATH']}",
                DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-system",
                PULSE_SERVER="unix:/nonexistent-rediwm-pulse", REDIWM_FILES_DEVICES="0",
                REDIWM_FILES_THUMBNAILS="0", WLR_RENDERER_ALLOW_SOFTWARE="1", GIO_USE_VFS="local", REDIWM_FORCE_DBUS="1",
                LANG="C.UTF-8", LC_ALL="C.UTF-8")


class Session:
    def __init__(self, root, ipc, env):
        self.root = root
        self.ipc = ipc
        self.ui = UIDriver(ipc)
        self.env = dict(os.environ, **env, REDIWM_CONFIG=str(root / "rediwm-config.toml"),
                        REDIWM_SOCKET=str(ipc.socket_path),
                        WAYLAND_DISPLAY=next(p.name for p in root.glob("wayland-*")
                                             if not p.name.endswith(".lock")))
        self.env.pop("REDIWM_THEME", None)

    @contextmanager
    def app(self, name, *args, extra=None):
        binary = f"rediwm-{name}"
        path = self.root / f"{name}.log"
        before = {w["id"] for w in self.ipc.get_windows()}
        with path.open("a") as log:
            proc = subprocess.Popen([BIN / binary, *args], env=dict(self.env, **(extra or {})),
                                    stdout=log, stderr=log)
        try:
            def opened():
                assert proc.poll() is None, path.read_text()
                return next((w for w in self.ipc.get_windows() if w["app_id"] == binary
                             and w["id"] not in before), None)
            window = wait_for(opened, lambda: f"{binary} did not map\n{path.read_text()}")
            self.ui.client_focus(window)
            self.ipc.wait_for("window_geometry_settled", window_id=window["id"])
            yield window
            self.ipc.close_window(window["id"])
            assert proc.wait(timeout=10) == 0, path.read_text()
        finally:
            if proc.poll() is None:
                stop_process(proc)
            errors = path.read_text()
            assert "panic" not in errors and "error(gpa)" not in errors, errors[-6000:]

    def capture(self, window):
        self.ipc.wait_for("window_geometry_settled", window_id=window["id"])
        box = self.ipc.get_window_debug(window["id"])["client_box"]
        self.ipc.wait_for_frame()
        path = self.root / "screen.png"
        path.unlink(missing_ok=True)
        self.ipc.screenshot(path=str(path))
        with Image.open(path) as image:
            scale = image.width / self.ipc.get_outputs()[0]["logical_width"]
            crop = (box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])
            result = image.convert("RGB").crop(tuple(round(v * scale) for v in crop))
            if out := os.environ.get("REDIWM_TEST_CAPTURE_DIR"):
                result.save(Path(out) / f"{window['app_id']}.png")
            return result

    def cli(self, name, *args, ok=True):
        result = subprocess.run([BIN / f"rediwm-{name}", *args], env=self.env,
                                capture_output=True, text=True, timeout=12)
        assert (result.returncode == 0) == ok, (args, result)
        assert "panic" not in result.stderr, result.stderr
        return result.stdout


def fonts(session):
    fixture = ROOT / "assets/fonts/JetBrainsMono-Regular.ttf"
    source = session.root / "A private font.ttf"
    source.write_bytes(fixture.read_bytes())
    destination = session.root / "data/fonts" / source.name
    lookup = session.root / "CatalogLookup.ttf"
    lookup.write_bytes((ROOT / "assets/fonts/JetBrainsMono-Bold.ttf").read_bytes())
    session.cli("fonts", "--install", lookup)
    with session.app("fonts", source) as window:
        ui = session.ui
        ui.client_locate(window, "install")
        assert not destination.exists()

        def matching_face():
            entries = [item["id"] for item in ui.client_snapshot(window)["toolbar"]
                       if item["id"].startswith("face-") and item.get("enabled", True)]
            assert len(entries) == 1, f"Expected one face for {lookup.name}, found {entries}"
            return entries[0]

        def can_install():
            buttons = [item for item in ui.client_snapshot(window)["toolbar"] if item["id"] == "install"]
            assert len(buttons) == 1, f"Expected one Install action, found {buttons}"
            return buttons[0].get("enabled", True)

        ui.client_click(window, "search")
        session.ipc.type_text(lookup.name)
        ui.client_click(window, "compare-b")
        ui.client_click(window, matching_face())
        assert can_install(), "changing the other specimen discarded the preview"
        ui.client_click(window, "compare-a")
        ui.client_click(window, matching_face())
        assert not can_install(), "Install still points to a replaced preview"
        ui.client_click(window, "preview")
        ui.client_locate(window, "install")
        source.write_bytes(b"changed after preview")
        ui.client_click(window, "install")
        wait_for(destination.is_file, "font not installed")
        assert destination.read_bytes() == fixture.read_bytes()
        assert destination.stat().st_mode & 0o777 == 0o600
        assert str(destination) in session.cli("fonts", "--list", "jetbrains regular")
        ui.client_click(window, "compare-b")
        ui.client_click(window, "sample")
        session.ipc.key(29, True)
        session.ipc.key_down_up(30)  # Ctrl+A
        session.ipc.key(29, False)
        before = session.capture(window)
        session.ipc.type_text("Different sample")
        # Only the specimen area counts. Derive it from the live field bounds.
        snap = ui.client_snapshot(window)
        top = ui.client_locate(window, "compare-a", snapshot=snap)["rect"]
        bottom = ui.client_locate(window, "compare-b", snapshot=snap)["rect"]
        scale = before.width / snap["width"]
        region = tuple(round(v * scale) for v in
                       (top["x"], top["y"] + top["h"], snap["width"], bottom["y"]))
        wait_for(lambda: ImageChops.difference(before.crop(region), session.capture(window).crop(region)).getbbox(),
                 "typing did not update the font preview")
        # Measure the painted specimen against its own blank background.
        # The second row must wrap rather than being clipped at the right.
        short = session.capture(window).crop(region)
        session.ipc.key(29, True)
        session.ipc.key_down_up(30)
        session.ipc.key(29, False)
        session.ipc.key_press("BackSpace")
        def cleared():
            img = session.capture(window).crop(region)
            return img if ImageChops.difference(short, img).getbbox() else None

        blank = wait_for(cleared, "specimen did not clear")

        def height(img):
            bounds = ImageChops.difference(blank, img).getbbox()
            return bounds[3] - bounds[1] if bounds else 0
        session.ipc.type_text("Sphinx of black quartz, judge my vow. Pack my box with five dozen jugs.")
        wait_for(lambda: height(session.capture(window).crop(region)) > 1.5 * height(short),
                 "long text did not wrap using the selected face")
        ui.client_click(window, "larger")
        ui.client_click(window, "refresh")
    session.cli("fonts", "--install", source, ok=False)
    source.write_bytes((ROOT / "assets/fonts/JetBrainsMono-Bold.ttf").read_bytes())
    session.cli("fonts", "--install", source, ok=False)
    assert destination.read_bytes() == fixture.read_bytes()
    bad = session.root / "bad.otf"
    bad.write_bytes(b"this is not a real font")
    session.cli("fonts", "--install", bad, ok=False)
    assert not (destination.parent / bad.name).exists()
    pipe = session.root / "blocking.ttf"
    os.mkfifo(pipe)
    session.cli("fonts", "--install", pipe, ok=False)
    linked = session.root / "linked.ttf"
    linked.symlink_to(fixture)
    session.cli("fonts", "--install", linked, ok=False)
    assert not (destination.parent / linked.name).exists()
    oversized = session.root / "oversized.ttf"
    with oversized.open("wb") as file:
        file.truncate(64 * 1024**2 + 1)
    session.cli("fonts", "--install", oversized, ok=False)
    assert not (destination.parent / oversized.name).exists()
    session.cli("fonts", "--install", fixture)
    assert (destination.parent / fixture.name).read_bytes() == fixture.read_bytes()
    # A symlink with the chosen name must not be followed or replaced.
    alias = session.root / "other.ttf"
    alias.write_bytes(fixture.read_bytes())
    target = destination.parent / alias.name
    target.symlink_to(source)
    original = source.read_bytes()
    session.cli("fonts", "--install", alias, ok=False)
    assert target.is_symlink() and source.read_bytes() == original
    try:
        from fontTools.ttLib import TTCollection, TTFont
    except ImportError:
        print("Collection fixture skipped (install fontTools to include it)")
    else:
        # FreeType recognizes compressed web fonts despite a misleading filename.
        web = session.root / "renamed.ttf"
        with TTFont(fixture) as font:
            font.flavor = "woff"
            font.save(web)
        session.cli("fonts", "--install", web, ok=False)
        assert not (destination.parent / web.name).exists()
        collection = TTCollection()
        collection.fonts = [TTFont(fixture), TTFont(ROOT / "assets/fonts/JetBrainsMono-Bold.ttf")]
        combined = session.root / "pair.ttc"
        collection.save(combined)
        collection.close()
        # The first face is valid, but the second directory offset is invalid.
        broken = session.root / "broken.ttc"
        data = bytearray(combined.read_bytes())
        data[16:20] = (len(data) + 1).to_bytes(4, "big")
        broken.write_bytes(data)
        session.cli("fonts", "--install", broken, ok=False)
        assert not (destination.parent / broken.name).exists()
        session.cli("fonts", "--install", combined)
        names = session.cli("fonts", "--list", "pair.ttc").splitlines()
        assert {line.split("\t")[-1] for line in names} == {"0", "1"}, names
    print("RediFonts browsing, live specimens, validated installs and conflicts passed")


def preview_renderer(root):
    binary = root / "preview-test"
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "pangocairo",
                                     "harfbuzz", "freetype2"], text=True)
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", ROOT / "tests/redifonts_preview.c",
                    *shlex.split(flags), "-lm", "-o", binary], check=True)
    font = subprocess.check_output(["fc-match", "-f", "%{file}", "DejaVu Sans"], text=True)
    subprocess.run([binary, font], check=True)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-fonts-") as directory:
        root = Path(directory)
        preview_renderer(root)
        env = private_env(root)
        theme = ('base = "rediwm-light"\napp_bg = "#fcf4e9"\nwindow_fg = "#141a26"\n'
                 if os.environ.get("REDIWM_TEST_LIGHT") == "1"
                 else 'app_bg = "#193151"\nwindow_fg = "#f0d86a"\n')
        compositor, log = spawn_compositor(
            root, env_extra=env, binary=BIN / "rediwm",
            scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
            config_content='[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                           'focus_zoom = "keep"\n[animations]\nenabled = false\n'
                           '[theme]\n' + theme)
        try:
            with IPCClient(root, timeout=20) as ipc:
                session = Session(root, ipc, env)
                fonts(session)
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    os.umask(0o077)
    if "--session" not in sys.argv:
        for key in ("DISPLAY", "WAYLAND_DISPLAY", "REDIWM_SOCKET", "REDIWM_THEME", "REDIWM_CONFIG"):
            os.environ.pop(key, None)
        os.environ["GIO_USE_VFS"] = "local"
        os.execvp("dbus-run-session", ["dbus-run-session", "--", sys.executable, __file__, "--session", *sys.argv[1:]])
    run()
