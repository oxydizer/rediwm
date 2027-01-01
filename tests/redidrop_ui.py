#!/usr/bin/env python3
"""Exercise RediDrop and Files through their real client trees."""
import os
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

from PIL import Image

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from xwayland_support import wait_for

BIN = Path(os.environ.get("REDIWM_TEST_BIN_DIR", ROOT / "zig-out/bin")).resolve()


def private_env(root):
    return dict(HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
                XDG_STATE_HOME=str(root / "state"), XDG_DATA_HOME=str(root / "data"),
                XDG_CACHE_HOME=str(root / "cache"), XDG_RUNTIME_DIR=str(root), REDIDROP_BIND="127.0.0.1",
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


def drop(session):
    import io
    import urllib.parse
    import time
    from redidrop import Device, https
    ui, ipc = session.ui, session.ipc
    folder = session.root / "outgoing"
    folder.mkdir()
    outgoing = folder / "Plan #1.txt"
    outgoing.write_text("from Files")
    local_pin = session.cli("drop", "--identity").strip()
    with Device(session.root, "Nearby") as receiver:
        receiver.run("--trust", local_pin)
        with session.app("files", folder) as files:
            entry = {"entry": {"name": outgoing.name}}
            wait_for(lambda: ui.client_snapshot(files)["entries_total"] > 0, "Files did not finish listing")
            ui.client_click(files, entry, button=0x111)
            ui.client_click(files, {"menu": "send_to_device"})
            ipc.wait_for("window_mapped", app_id="rediwm-drop")
            window = ui.client_window("rediwm-drop")
            ui.client_focus(window)
            ipc.wait_for("window_geometry_settled", window_id=window["id"])
            try:
                def unique(prefix):
                    candidates = [item["id"] for item in ui.client_snapshot(window)["toolbar"]
                                  if item["id"] == prefix and item.get("enabled", True)]
                    if len(candidates) > 1:
                        raise AssertionError(f"ambiguous {prefix} in RediDrop: {candidates}")
                    return candidates[0] if candidates else None

                # Other loopback sessions can be advertising at the same time.
                # Follow the known identity across pages in discovery order.
                def locate_peer():
                    peer = unique(f"device-{receiver.pin}-{receiver.target}")
                    if not peer and unique("peers-next"):
                        ui.client_click(window, "peers-next")
                    return peer

                peer = wait_for(locate_peer, "RediDrop did not discover the receiver", timeout=20)
                ui.client_click(window, peer)
                ui.client_click(window, "trust")
                ui.client_click(window, "trusted")
                ui.client_locate(window, "remove-trust-" + receiver.pin)
                ui.client_click(window, "done")
                ui.client_click(window, peer)
                received = receiver.inbox / outgoing.name
                assert unique("send") and not received.exists(), "selecting a computer should only arm Send"
                ui.client_click(window, "send")
                wait_for(received.is_file, "Files menu did not deliver the selected file")
                assert received.read_bytes() == outgoing.read_bytes()
                wait_for(lambda: unique("clear"), "first transfer did not finish")
                ui.client_click(window, "clear")

                # Place Files over the left part of RediDrop. Resolve both
                # endpoints from their actual visible client widgets.
                width = ipc.get_outputs()[0]["logical_width"]
                ipc.action("set_window_size", {"id": files["id"], "width": 570, "height": 440})
                ipc.action("move_window_to", {"id": files["id"], "x": 4, "y": 40})
                ipc.action("set_window_size", {"id": window["id"], "width": 780, "height": 540})
                ipc.action("move_window_to", {"id": window["id"], "x": max(0, width-790), "y": 20})
                ui.client_focus(files)
                for item in (files, window):
                    ipc.wait_for("window_geometry_settled", window_id=item["id"])
                start = ui.client_point(files, ui.client_locate(files, entry))
                end = ui.client_point(window, ui.client_locate(window, peer), at={"x": .8})
                ipc.move_cursor(*start)
                ipc.pointer_button(0x110, True)
                try:
                    for step in range(1, 17):
                        ipc.move_cursor(*(round(v + (to - v) * step / 16) for v, to in zip(start, end)))
                        time.sleep(.035)
                    ipc.wait_for_frame()
                finally:
                    ipc.pointer_button(0x110, False)
                again = receiver.inbox / f"1-{outgoing.name}"
                wait_for(again.is_file, "device-targeted Wayland file drop failed")
                assert again.read_bytes() == outgoing.read_bytes()
                ui.client_focus(window)
                wait_for(lambda: unique("clear"), "drop did not complete")
                ui.client_click(window, "clear")

                def clipboard(data, mime):
                    subprocess.run(["wl-copy", "--paste-once", "--type", mime], env=session.env,
                                   input=data, check=True, timeout=5)
                    ui.client_click(window, "clipboard")
                    wait_for(lambda: unique("clear"), f"{mime} did not enter the queue")

                png = io.BytesIO()
                Image.frombytes("RGB", (720, 600), os.urandom(720 * 600 * 3)).save(png, format="PNG")
                assert len(png.getvalue()) > 1024 * 1024
                clipboard(png.getvalue(), "image/png")
                ui.client_click(window, "send")
                picture = receiver.inbox / "Clipboard.png"
                wait_for(picture.is_file, "clipboard image did not arrive")
                assert picture.read_bytes() == png.getvalue()
                wait_for(lambda: unique("clear"), "clipboard transfer did not complete")
                ui.client_click(window, "clear")
                for extension, mime, image_format in (("jpg", "image/jpeg", "JPEG"), ("webp", "image/webp", "WEBP")):
                    encoded = io.BytesIO()
                    Image.new("RGB", (24, 28), (7, 118, 221)).save(encoded, format=image_format)
                    clipboard(encoded.getvalue(), mime)
                    ui.client_click(window, "send")
                    image_file = receiver.inbox / f"Clipboard.{extension}"
                    wait_for(image_file.is_file, f"{mime} did not arrive")
                    assert image_file.read_bytes() == encoded.getvalue()
                    wait_for(lambda: unique("clear"), "image transfer did not complete")
                    ui.client_click(window, "clear")
                link = b"https://example.invalid/clipboard"
                clipboard(link, "text/plain")
                ui.client_click(window, "phone")
                def read_code():
                    image = session.capture(window)
                    path = session.root / "code.png"
                    image.save(path)
                    result = subprocess.run(["ZXingReader", "-bytes", "-single", str(path)],
                                            capture_output=True, text=True, timeout=6)
                    return result.stdout.strip() if result.returncode == 0 else None
                url = wait_for(read_code, "RediDrop invitation could not be scanned", timeout=6)
                parsed = urllib.parse.urlparse(url)
                assert parsed.scheme == "https" and parsed.hostname == "127.0.0.1"
                endpoint = {"port": parsed.port, "fingerprint": local_pin}
                assert https(endpoint, "GET", "/file/0", key=parsed.fragment) == (200, link)
                ui.client_click(window, "clear")
                assert https(endpoint, "GET", "/files", key=parsed.fragment)[0] == 403
                ui.client_click(window, "history")
                ui.client_click(window, "done")
                ui.client_click(window, "settings")
                ui.client_click(window, "device-name")
                ipc.key(29, True)
                ipc.key_down_up(30)
                ipc.key(29, False)
                ipc.type_text("Test laptop")
                ui.client_click(window, "save-name")
                ui.client_click(window, "refresh")

                def renamed():
                    return next((d for d in receiver.command("status")["devices"]
                                 if d["name"] == "Test laptop" and d["fingerprint"] == local_pin), None)

                local = wait_for(renamed, "new name was not advertised")
                ui.client_click(window, "copy-address")
                copied = subprocess.check_output(["wl-paste", "--no-newline"], env=session.env, timeout=5)
                assert copied.decode() == f"{local['address']}:{local['port']}"
                ui.client_click(window, "enter-path")
                ui.client_locate(window, "path")
                ipc.type_text(str(outgoing))
                ipc.key_press("Return")
                wait_for(lambda: unique("unqueue-0"), "path did not enter the queue")
                ui.client_click(window, "enter-text")
                ui.client_locate(window, "text")
                ipc.type_text("https://example.invalid/")
                ui.client_click(window, "add-text")
                ui.client_click(window, "unqueue-1")
                ui.client_click(window, "clear")
                assert not unique("send")

                chosen = session.root / "Choose me.txt"
                chosen.write_text("from the chooser")
                ui.client_click(window, "browse")
                ipc.wait_for("window_mapped", app_id="rediwm-file-chooser")
                dialog = ui.client_window("rediwm-file-chooser")
                ui.client_focus(dialog)
                ipc.wait_for("window_geometry_settled", window_id=dialog["id"])
                wait_for(lambda: ui.client_snapshot(dialog)["entries_total"] > 0, "chooser did not finish listing")
                ui.client_click(dialog, {"entry": {"name": chosen.name}})
                ipc.key_press("Return")
                ipc.wait_for("window_closed", window_id=dialog["id"])
                ui.client_focus(window)
                wait_for(lambda: unique("send"), "chosen file did not enter the queue")
                ui.client_click(window, "send")
                wait_for((receiver.inbox / chosen.name).is_file, "chosen file did not arrive")
                wait_for(lambda: unique("trusted"), "chooser transfer did not complete")
                ui.client_click(window, "trusted")
                ui.client_click(window, "remove-trust-" + receiver.pin)
                assert not unique("remove-trust-" + receiver.pin)
                ui.client_click(window, "done")
                assert not unique("send")
                ui.client_click(window, "inbox")
                inbox = session.root / "Downloads/RediDrop"
                wait_for(lambda: any(w["app_id"] == "rediwm-files" and w["title"].startswith(inbox.name)
                                     for w in ipc.get_windows()), "Inbox did not open Files")
                other = ui.client_window("rediwm-files", title_prefix=inbox.name)
                ipc.close_window(other["id"])
                ipc.wait_for("window_closed", window_id=other["id"])
            finally:
                ipc.close_window(window["id"])
                ipc.wait_for("window_closed", window_id=window["id"])
    print("RediDrop queue, chooser, device selection, transfers, clipboard and scannable invitation passed")


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-drop-ui-") as directory:
        root = Path(directory)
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
                drop(session)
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
