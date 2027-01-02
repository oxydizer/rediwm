"""Desktop launch, command-line options and composited opacity for RediTerm."""
from configparser import ConfigParser

from PIL import Image

from ipc_client import ROOT
from xwayland_support import wait_for

CTRL, SHIFT, KEY_T, KEY_W, SUPER = 29, 42, 20, 17, 125


def check_desktop_integration(ipc, tmp, work, launch, windows, chord, app_config):
    # The built-in keyboard shortcut and Terminal=true launch share the default.
    chord(SUPER, KEY_T)
    shortcut = wait_for(lambda: next(iter(windows()), None), "shortcut did not open RediTerm")
    ipc.close_window(shortcut["id"])
    wait_for(lambda: not windows(), "default terminal did not close")

    ipc.launch("terminal-command-fixture.desktop")
    marker = work / "desktop-command.txt"
    wait_for(marker.exists, "desktop command did not run inside a PTY")
    assert marker.read_text() == "xterm-256color\n", marker.read_text()
    wait_for(lambda: not windows(), "terminal command did not close after exit")

    # Use the desktop entry's xdg-terminal-exec argument spellings.
    desktop_file = ROOT / "zig-out/share/applications/rediwm-terminal.desktop"
    desktop = ConfigParser(interpolation=None)
    assert desktop.read(desktop_file), desktop_file
    entry = desktop["Desktop Entry"]
    directory = work / "directory with spaces"
    directory.mkdir()
    config = tmp / "transparent-terminal.toml"
    config.write_text(app_config.read_text().replace("[compositor]", "[compositor]\nterminal_opacity = 0.5"))
    before = tmp / "desktop.png"
    ipc.screenshot(path=str(before))

    app_id = "org.rediwm.TerminalFixture"
    title = "Build output"
    app = launch(
        entry["X-TerminalArgHold"], entry["X-TerminalArgDir"] + str(directory),
        entry["X-TerminalArgTitle"] + title, entry["X-TerminalArgAppId"] + app_id,
        entry["X-TerminalArgExec"], "/bin/sh", "-c",
        r"""printf '%s' "$1" > arg.txt; printf '\033]2;Ignored OSC title\007'
printf '\033[48;2;230;30;50m            \033[0m\nBuild failed\n'; exit 17""",
        "sh", "--hold",
        extra_env={"REDIWM_CONFIG": str(config)},
    )
    win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == app_id), None),
                   "custom Wayland app ID did not map")
    wid = win["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)

    marker = directory / "arg.txt"
    wait_for(marker.exists, "command did not run in its requested directory")
    assert marker.read_text() == "--hold", marker.read_text()
    shot = tmp / "held.png"

    def capture_held():
        shot.unlink(missing_ok=True)
        ipc.screenshot(path=str(shot))
        with Image.open(shot) as image:
            image = image.convert("RGB")
        colors = image.getcolors(image.width * image.height)
        return image if any(rgb == (230, 30, 50) for _, rgb in colors) else None

    image = wait_for(capture_held, "held terminal lost the command's final output")
    assert app.poll() is None
    wait_for(lambda: any(w["id"] == wid and w["title"] == f"Exited (17) · {title}"
                         for w in ipc.get_windows()), "held command lost the supplied title or exit status")
    box = ipc.get_window_debug(wid)["client_box"]
    scale = image.width / ipc.get_outputs()[0]["logical_width"]
    point = (round((box["x"] + box["width"] // 2) * scale),
             round((box["y"] + box["height"] // 2) * scale))
    with Image.open(before) as desktop_image:
        backdrop = desktop_image.convert("RGB").getpixel(point)
    expected = tuple(round((fg + bg) / 2) for fg, bg in zip((40, 25, 42), backdrop))
    pixel = image.getpixel(point)
    assert all(abs(a - b) <= 4 for a, b in zip(pixel, expected)), (point, pixel, expected)

    chord(CTRL, SHIFT, KEY_W)
    wait_for(lambda: app.poll() is not None, "held terminal did not close")
    assert app.returncode == 0
    wait_for(lambda: not any(w["id"] == wid for w in ipc.get_windows()), "held window did not unmap")

    # Space-separated option values work too, and ordinary commands still exit.
    app = launch("--working-directory", str(directory), "--title", "Short command",
                 "--app-id", app_id, "-e", "/bin/sh", "-c", "pwd > cwd.txt; exit 17")
    assert app.wait(timeout=5) == 0
    assert (directory / "cwd.txt").read_text() == f"{directory}\n"
