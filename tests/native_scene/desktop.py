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


def picture(ipc, identity, root):
    ipc.wait_for_frame()
    path = root / "desktop.png"
    path.unlink(missing_ok=True)
    ipc.screenshot(path=str(path), window_id=identity)
    with Image.open(path) as image:
        return image.convert("RGB").tobytes()


def select_all(ipc):
    ipc.key(29, True)
    ipc.key_down_up(30)
    ipc.key(29, False)


def exercise_input(ipc, identity, client, root, launch, parent):
    # The sole SHM child covers a 4x3 rectangle near the top left plus
    # a one-pixel overhang. The desktop is empty. Verify focus on exposed
    # background using the center of the settled client area.
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
    assert not any((root / "Desktop").iterdir())
    ipc.move_cursor(x, y)
    ipc.click()
    client.expect("blur")

    blank = picture(ipc, identity, root)
    original = root / "Desktop/alpha"
    original.write_bytes(b"desktop input fixture")
    wait_for(lambda: picture(ipc, identity, root) != blank, "file did not appear after worker wake", timeout=5)

    select_all(ipc)
    ipc.key_down_up(60)  # F2
    select_all(ipc)
    ipc.key_down_up(48)  # b
    # Switch to the parent fixture's Latin American keymap. A dead acute
    # followed by A must arrive as one composed character on the desktop.
    from dead_keys import ACUTE, A, ENTER, compile_client
    from seat import Observer

    compile_client(root)
    keyboard = Observer(launch([root / "virtual-keyboard-client", "latam", ""], WAYLAND_DISPLAY=parent))
    keyboard.expect("ready")
    for key in (ACUTE, A, ENTER):
        for state in (1, 0):
            command = f"key {key} {state}"
            keyboard.process.stdin.write(command + "\n")
            keyboard.process.stdin.flush()
            keyboard.expect("ack " + command)
    keyboard.process.stdin.write("quit\n")
    keyboard.process.stdin.flush()
    assert keyboard.process.wait(timeout=5) == 0
    renamed = original.with_name("bá")
    wait_for(renamed.exists, "desktop did not rename its selected file", timeout=5)
    assert not original.exists() and renamed.read_bytes() == b"desktop input fixture"
    renamed.unlink()
    wait_for(lambda: picture(ipc, identity, root) == blank, "desktop did not recover after removing the file", timeout=5)
    print("Native desktop input passed: background focus, selection, composed F2 rename and rescan")


def launch_calculator(ipc, identity, root, binary):
    # Populate a private desktop with exactly one controlled application.
    # Publish the complete, executable entry atomically before selecting it.
    entry = root / "rediwm-calculator.desktop"
    entry.write_text('[Desktop Entry]\nType=Application\nName=Calculator\n'
                     f'Icon=accessories-calculator\nExec="{binary}"\n')
    entry.chmod(0o700)
    destination = root / "Desktop" / entry.name
    assert not any(destination.parent.iterdir())
    blank = picture(ipc, identity, root)
    entry.rename(destination)
    wait_for(lambda: picture(ipc, identity, root) != blank, "launcher did not appear", timeout=5)
    select_all(ipc)
    ipc.key_down_up(28)  # Enter opens the selected launcher.
    return destination
