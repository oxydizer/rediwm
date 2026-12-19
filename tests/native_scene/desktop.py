"""Exercise the shipped Desktop App in the independent nested process."""
from array import array
from pathlib import Path
import sys
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_zoom import wait_for


def check(binary, path, env, launch, send, expect):
    root = path.parent
    desktop = root / "Desktop"
    desktop.mkdir()
    config = root / "rediwm-desktop"
    config.mkdir()
    wallpaper = root / "background.png"
    width, height = 320, 240
    background = 0xff305070
    Image.new("RGB", (width, height), (48, 80, 112)).save(wallpaper)
    (config / "config.toml").write_text(f'wallpaper = "{wallpaper}"\nbottom_exclusion = 0\n')
    env.update(XDG_DATA_HOME=str(root / "data"), XDG_STATE_HOME=str(root / "state"),
               XDG_CACHE_HOME=str(root / "cache"), REDIWM_DESKTOP_BUILTINS="0")
    child = env["WAYLAND_DISPLAY"]
    server = launch(str(binary), "ready " + child, path.stem, child)
    empty = array("I", [background]) * (width * height)
    wait_for(lambda: path.read_bytes() == empty.tobytes(), "desktop wallpaper did not appear", timeout=5)
    entry = desktop / "Native desktop.txt"
    entry.write_text("Native scene integration\n")

    def painted():
        pixels = array("I", path.read_bytes())
        return sum(color != background for color in pixels) > 150

    wait_for(painted, "worker did not paint the new desktop entry", timeout=5)
    entry.unlink()
    wait_for(lambda: path.read_bytes() == empty.tobytes(), "removed desktop entry stayed visible", timeout=5)
    client = launch("client", "mapped", "base")
    expected = empty[:]
    for y in range(2):
        for x in range(3):
            expected[y * width + x] = 0xff000000 | ((y + 1) << 8) | (x + 1)
    wait_for(lambda: path.read_bytes() == expected.tobytes(), "client did not cover desktop", timeout=3)
    send(client, "u")
    expect(client, "unmapped")
    send(client, "q")
    assert client.wait(timeout=5) == 0
    wait_for(lambda: path.read_bytes() == empty.tobytes(), "desktop did not recover on unmap", timeout=3)
    before = path.stat()
    time.sleep(0.4)
    after = path.stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns), "idle desktop republished"
    server.terminate()
    assert server.wait(timeout=5) == 0
    print("Native desktop passed: wallpaper, worker rescan, client stacking, unmap and idle")
