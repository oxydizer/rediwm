#!/usr/bin/env python3
"""Prove both native apps use the isolated decoder, not a silent fallback."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

from PIL import Image

from files_browser import wait_for
from files_thumbnails import ROOT, blob, file_uri, size_of
from ipc_client import IPCClient


# Replace pixels only after the real helper decodes a valid fixture. The app
# cannot get this color from the original file or from the old loader.
MARKER = (206, 31, 203)
SOURCE = (222, 117, 42)
WRAPPER = r"""
import os, struct, subprocess, sys

kind = sys.argv[4]
expected = os.environ["REDIWM_WORKER_WITNESS_KIND"]
def record(state):
    with open(os.environ["REDIWM_WORKER_WITNESS_LOG"], "a") as log:
        print(f"{kind} {sys.argv[1]} {sys.argv[2]} {state}", file=log)

if kind == expected and os.environ["REDIWM_WORKER_WITNESS_WARM"] == "1":
    record("unexpected")
    sys.exit(1)
result = subprocess.run([REAL, *sys.argv[1:]], capture_output=True, timeout=6)
payload = result.stdout
if kind == expected:
    if result.returncode == 0 and len(payload) >= 20:
        signature, sw, sh, w, h = struct.unpack_from("<4sIIII", payload)
        assert signature == b"RSV1" and len(payload) == 20 + 4*w*h
        payload = payload[:20] + struct.pack("=I", PIXEL) * (w*h)
        record("marked")
    else:
        record(f"exit-{result.returncode}")
sys.stdout.buffer.write(payload)
sys.exit(result.returncode)
"""


def prepare_shim(prefix, stage):
    (stage / "bin").mkdir(parents=True)
    for name in ("share", "lib", "libexec"):
        if (prefix / name).exists():
            (stage / name).symlink_to((prefix / name).resolve(), target_is_directory=True)
    for name in ("rediwm-files", "rediwm-images"):
        source = prefix / "bin" / name
        with source.open("rb") as binary:
            assert binary.read(4) == b"\x7fELF", f"Use a Linux build prefix with the real {name} binary"
        shutil.copy2(source, stage / "bin" / name)
    real = (prefix / "bin" / "rediwm-image-decode").resolve(strict=True)
    pixel = 0xff000000 | MARKER[0] << 16 | MARKER[1] << 8 | MARKER[2]
    shim = stage / "bin" / "rediwm-image-decode"
    shim.write_text(f"#!{sys.executable}\nREAL = {str(real)!r}\nPIXEL = {pixel}\n" + WRAPPER)
    shim.chmod(0o755)


def fixture(tmp, kind):
    directory = tmp / kind
    directory.mkdir()
    extension = {"tiff": "tif", "pnm": "ppm", "heif": "avif"}.get(kind, kind)
    path = directory / f"source.{extension}"
    # Phones take JPEGs of 48 megapixels; the viewer opens them whole.
    image = Image.new("RGB", (9600, 4800) if kind == "jpeg" else (384, 192), SOURCE)
    other = Image.new("RGB", image.size, (40, 180, 65))
    if kind == "svg":
        path.write_text('<svg xmlns="http://www.w3.org/2000/svg" width="384" height="192">'
                        '<rect width="384" height="192" fill="#de752a"/></svg>')
    elif kind in ("gif", "tiff"):
        image.save(path, save_all=True, append_images=[other])
    elif kind == "webp":
        image.save(path, lossless=True)
    elif kind == "heif":
        # Pillow writes AVIF only since 11.3.
        png = directory.parent / "heif-source.png"
        image.save(png)
        if not shutil.which("heif-enc") or subprocess.run(["heif-enc", "-A", "-q", "95", "-o", path, png], capture_output=True).returncode:
            path.write_bytes(b"")
    elif kind == "ico":
        image.resize((256, 128)).save(path, sizes=[(256, 128)])
    else:
        image.save(path)
    return path


def have_heif(source, real):
    with source.open("rb") as stream:
        return subprocess.run([real, "0", "0", "1000000", "heif"], stdin=stream,
                              capture_output=True, timeout=30).returncode == 0


def wait_display(tmp):
    return wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                 if not p.name.endswith(".lock")), None), "Wayland socket unavailable")


def run(prefix, allow_old_tiff):
    with tempfile.TemporaryDirectory(prefix="rediwm-worker-apps-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        cache = tmp / "cache"
        config = tmp / "rediwm.toml"
        config.write_text("[compositor]\nxwayland = false\n")
        stage = tmp / "stage"
        prepare_shim(prefix, stage)
        real = prefix / "bin" / "rediwm-image-decode"
        env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(tmp / "data"),
                   XDG_CACHE_HOME=str(cache), XDG_STATE_HOME=str(tmp / "state"),
                   WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="1", REDIWM_SCALE="1",
                   WLR_RENDERER=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                   REDIWM_CONFIG=str(config), REDIWM_FILES_DEVICES="0",
                   REDIWM_IPC_AUTOMATION="1", DBUS_SESSION_BUS_ADDRESS="")
        for key in ("WAYLAND_DISPLAY", "REDIWM_SOCKET", "REDIWM_FILES_THUMBNAILS"):
            env.pop(key, None)
        processes = []
        app_env = {}

        def start(name, *args, **overrides):
            binary = (prefix if name == "rediwm" else stage) / "bin" / name
            with (tmp / f"{name}-{len(processes)}.log").open("wb") as log:
                proc = subprocess.Popen([binary, *args], env=dict(env, **(app_env | overrides)),
                                        stdout=log, stderr=log)
            processes.append(proc)
            return proc

        try:
            start("rediwm")
            socket = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            env["WAYLAND_DISPLAY"] = wait_display(tmp)
            shot = tmp / "shot.png"
            with IPCClient(socket) as ipc:
                def window(name):
                    return next((w for w in ipc.get_windows() if w["app_id"] == name), None)

                def check_pixel(name, minimum, thumbnail=False):
                    w = window(name)
                    if w is None:
                        return False
                    box = ipc.get_window_debug(w["id"])["client_box"]
                    shot.unlink(missing_ok=True)
                    ipc.screenshot(path=str(shot))
                    if not shot.exists():
                        return False
                    with Image.open(shot) as image:
                        color_box, count = blob(image.crop((box["x"], box["y"], box["x"] + box["width"],
                                                           box["y"] + box["height"])), MARKER)
                    if thumbnail and color_box:
                        width, height = size_of(color_box)
                        return count >= minimum and abs(width - 54) <= 4 and abs(height - 27) <= 4
                    return count >= minimum

                def stop(proc, name):
                    proc.terminate()
                    proc.wait(timeout=5)
                    wait_for(lambda: window(name) is None, f"{name} still mapped")

                for kind in ("jpeg", "png", "svg", "webp", "bmp", "gif", "tiff", "ico", "pnm", "heif"):
                    source = fixture(tmp, kind)
                    if kind == "tiff" and allow_old_tiff:
                        with source.open("rb") as stream:
                            check = subprocess.run([real, "128", "128", "1000000", kind],
                                                   stdin=stream, capture_output=True, timeout=7)
                        if check.returncode == 5:
                            print("SKIP TIFF: old or unsupported libtiff")
                            continue
                    if kind == "heif" and not have_heif(source, real):
                        print("SKIP HEIC and AVIF: needs libheif and heif-enc with AV1")
                        continue
                    witness = tmp / f"{kind}.witness"
                    app_env = {"REDIWM_WORKER_WITNESS_KIND": kind,
                               "REDIWM_WORKER_WITNESS_LOG": str(witness),
                               "REDIWM_WORKER_WITNESS_WARM": "0"}

                    images = start("rediwm-images", source)
                    wait_for(lambda: check_pixel("rediwm-images", 1000), f"{kind}: Images missed worker pixels", timeout=15)
                    assert f"{kind} 0 0 marked" in witness.read_text(), kind
                    stop(images, "rediwm-images")
                    witness.unlink()

                    uri = file_uri(source)
                    entry = cache / "thumbnails" / "normal" / (hashlib.md5(uri.encode()).hexdigest() + ".png")
                    assert not entry.exists(), f"{kind}: fixture must start cold"
                    files = start("rediwm-files", source.parent)
                    wait_for(lambda: check_pixel("rediwm-files", 300, True), f"{kind}: Files missed cold worker pixels", timeout=15)
                    wait_for(entry.exists, f"{kind}: thumbnail was not cached", timeout=15)
                    with Image.open(entry) as image:
                        assert image.size == (128, 64), image.size
                        assert image.convert("RGB").getpixel((64, 32)) == MARKER
                        assert image.info["Thumb::URI"] == uri
                        stat = source.stat()
                        assert int(image.info["Thumb::MTime"]) == int(stat.st_mtime)
                        assert int(image.info["Thumb::Size"]) == stat.st_size
                    stop(files, "rediwm-files")
                    cold = witness.read_text()
                    assert any(line.startswith(f"{kind} ") and line.endswith(" marked")
                               for line in cold.splitlines()), cold

                    files = start("rediwm-files", source.parent, REDIWM_WORKER_WITNESS_WARM="1")
                    wait_for(lambda: check_pixel("rediwm-files", 300, True), f"{kind}: Files missed warm cache pixels", timeout=15)
                    stop(files, "rediwm-files")
                    assert witness.read_text() == cold, f"{kind}: warm visit invoked the worker"
                    print(f"PASS {kind}: Images used worker; Files used worker cold and disk cache warm", flush=True)
        except Exception:
            for log in sorted(tmp.glob("*.log")):
                print(log.name, log.read_text(errors="replace")[-3000:])
            raise
        finally:
            for proc in reversed(processes):
                if proc.poll() is None:
                    proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, default=ROOT / "zig-out")
    parser.add_argument("--allow-old-tiff", action="store_true")
    args = parser.parse_args()
    run(args.prefix.resolve(), args.allow_old_tiff)
