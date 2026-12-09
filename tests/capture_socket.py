#!/usr/bin/env python3
"""Capture the full physical panel and either monitor on a split, linear output."""
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import tempfile

from PIL import Image

import capture
from desktop_zoom import ROOT, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from virtual_monitors import GREEN, MAGENTA, SPLIT, WHOLE, near
from wlr_protocols import compile_fixture, expect_line

PANEL = "HEADLESS-1"
LEFT, RIGHT = PANEL + ".1", PANEL + ".2"


def displays(tmp, ipc):
    listing = wait_for(lambda: ipc.query("output_heads") or None, "output heads registered")
    main = next(p.name for p in tmp.glob("wayland-*") if p.is_socket())
    return main, listing[0]["capture_display"]


def check_registry(env, expected, panel_only):
    if not shutil.which("wayland-info"):
        return
    result = subprocess.run(["wayland-info"], env=env, text=True, capture_output=True, timeout=8, check=True)
    interfaces = re.findall(r"^interface: '([^']+)'", result.stdout, re.M)
    names = re.findall(r"^\s+name: '([^']+)'", result.stdout, re.M)
    assert sorted(names) == sorted(expected), (names, expected)
    assert interfaces.count("zxdg_output_manager_v1") == 1, interfaces
    assert ("wl_compositor" in interfaces) != panel_only, interfaces
    assert ("wl_seat" in interfaces) != panel_only, interfaces
    assert ("xdg_wm_base" in interfaces) != panel_only, interfaces
    if panel_only and LEFT in expected:
        assert result.stdout.count("description: 'Whole display") == 1, result.stdout


def start_reader(tmp, env, name, log_path):
    with log_path.open("w") as stream:
        return subprocess.Popen([str(tmp / "capture-reader")],
                                env={**env, "CAPTURE_OUTPUT": name, "CAPTURE_NO_WINDOW": "1"},
                                stdin=subprocess.PIPE, stdout=stream, stderr=stream, text=True)


def send(reader, command):
    reader.stdin.write(command + "\n")
    reader.stdin.flush()


def capture_pixels(tmp, env, name, width, points):
    log_path = tmp / "reader.log"
    reader = start_reader(tmp, env, name, log_path)
    try:
        send(reader, "capture")
        ready = wait_for(lambda: re.search(r"^ready (\d+) (\d+) (\d+)", log_path.read_text(), re.M), f"capture of {name}")
        w, h, fmt = map(int, ready.groups())
        assert (w, h) == (width, 720), (name, w, h)
        for x, colour in points:
            send(reader, f"sample {x} 100")
            sample = wait_for(lambda: re.search(rf"^pixel {x} 100 (\d+) (\d+) (\d+) (\d+)", log_path.read_text(), re.M),
                              f"pixel in {name}")
            rgb = capture.rgba(fmt, *map(int, sample.groups()))[:3]
            assert near(rgb, colour), (name, x, rgb)
    finally:
        stop_process(reader)


def launch_colour(tmp, env, ipc, app_id, colour, x, clients):
    live = tmp / (app_id + ".live")
    live.write_text(f"{colour:08x} 0 0\n")
    child = subprocess.Popen([str(tmp / "client"), "--app-id", app_id],
                             env={**env, "REDIWM_TEST_LIVE_FILE": str(live), "REDIWM_TEST_NO_CHILD": "1"},
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    clients.append(child)
    wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == app_id), None), f"map {app_id}")
    ipc.action("move_window_to", {"id": wid, "x": x, "y": 50})
    ipc.fullscreen(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)


def check_recorder(tmp, env):
    if not (shutil.which("wf-recorder") and shutil.which("ffprobe")):
        return
    path = tmp / "panel.mkv"
    log_path = tmp / "recorder.log"
    with log_path.open("w") as log:
        child = subprocess.Popen(["wf-recorder", "--no-dmabuf", "--no-damage", "-c", "ffv1",
                                  "-o", PANEL, "-f", str(path)], env=env, stdout=log, stderr=log)
    try:
        wait_for(lambda: child.poll() is not None or (path.exists() and path.stat().st_size > 4096),
                 "whole-panel recording")
        assert child.poll() is None, log_path.read_text()
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=8) == 0, log_path.read_text()
        dimensions = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                              "-show_entries", "stream=width,height", "-of", "csv=p=0", str(path)],
                                             text=True, timeout=8)
        assert dimensions.strip() == "1280,720", dimensions
        print("PASS: wf-recorder captures the physical panel through wlr-screencopy")
    finally:
        if child.poll() is None:
            stop_process(child)


def open_panel_stream(tmp, env, clients, label):
    log_path = tmp / (label + ".log")
    reader = start_reader(tmp, env, PANEL, log_path)
    clients.append(reader)
    send(reader, "capture")
    wait_for(lambda: "ready " in log_path.read_text(), f"panel stream active before {label}")
    return reader


def check_lock(tmp, env, desktop_env, clients):
    reader = open_panel_stream(tmp, env, clients, "lock")
    lock = subprocess.Popen([str(tmp / "fixture"), "lock"], env=desktop_env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    clients.append(lock)
    expect_line(lock, "locked")
    reader.wait(timeout=8)

    denied_log = tmp / "locked.log"
    denied = start_reader(tmp, env, PANEL, denied_log)
    clients.append(denied)
    send(denied, "capture")
    assert denied.wait(timeout=8) == 2, denied_log.read_text()
    assert "capture unavailable during authentication or lock" in denied_log.read_text(), denied_log.read_text()
    print("PASS: locking ends the panel stream and denies new frames")


def run(bin_dir=ROOT / "zig-out/bin"):
    with tempfile.TemporaryDirectory(prefix="rediwm-panel-capture-") as directory:
        tmp = Path(directory)
        capture.build_client(tmp)
        (tmp / "client").rename(tmp / "capture-reader")
        compile_fixture(tmp)
        cfg = tmp / "rediwm-config.toml"
        compositor, log = spawn_compositor(tmp, config_content=WHOLE, binary=bin_dir / "rediwm")
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                main_display, capture_display = displays(tmp, ipc)
                assert stat.S_IMODE((tmp / capture_display).stat().st_mode) == 0o600
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=main_display)
                capture_env = {**env, "WAYLAND_DISPLAY": capture_display}
                check_registry(capture_env, (PANEL,), panel_only=True)

                # An old capture-source object is not authorized to turn into
                # a whole-panel stream when its physical wl_output is withdrawn.
                old_log = tmp / "retained.log"
                old_source = start_reader(tmp, env, PANEL, old_log)
                clients.append(old_source)
                send(old_source, "prepare")
                wait_for(lambda: "prepared" in old_log.read_text(), "retained output source ready")
                cfg.write_text(SPLIT + 'hdr = "on"\n')
                ipc.reload_config()
                wait_for(lambda: len(ipc.get_outputs()) == 2, "display split")
                send(old_source, "capture_prepared")
                assert old_source.wait(timeout=8) == 2, old_log.read_text()
                assert "capture output is unavailable on this connection" in old_log.read_text(), old_log.read_text()
                check_registry(env, (LEFT, RIGHT), panel_only=False)
                check_registry(capture_env, (PANEL, LEFT, RIGHT), panel_only=True)
                assert all(o["hdr_linear"] for o in ipc.get_outputs())
                print("PASS: only capture clients see the whole panel, including across topology changes")

                launch_colour(tmp, env, ipc, "panel-left", MAGENTA, 70, clients)
                launch_colour(tmp, env, ipc, "panel-right", GREEN, 740, clients)
                capture_pixels(tmp, capture_env, PANEL, 1280, ((320, MAGENTA), (960, GREEN)))
                capture_pixels(tmp, capture_env, LEFT, 640, ((320, MAGENTA),))
                capture_pixels(tmp, capture_env, RIGHT, 640, ((320, GREEN),))
                capture_pixels(tmp, env, RIGHT, 640, ((320, GREEN),))
                print("PASS: ext-image-copy-capture isolates monitors and captures both views of the linear panel")

                if shutil.which("grim"):
                    path = tmp / "panel.png"
                    subprocess.run(["grim", "-o", PANEL, str(path)], env=capture_env, check=True, timeout=9)
                    with Image.open(path) as image:
                        assert image.size == (1280, 720), image.size
                        rgb = image.convert("RGB")
                        assert near(rgb.getpixel((320, 100)), MAGENTA) and near(rgb.getpixel((960, 100)), GREEN)
                    print("PASS: grim captures the full panel by connector name")
                check_recorder(tmp, capture_env)

                reader = open_panel_stream(tmp, capture_env, clients, "merge")
                cfg.write_text(WHOLE)
                ipc.reload_config()
                wait_for(lambda: len(ipc.get_outputs()) == 1, "display merged")
                reader.wait(timeout=8)
                check_registry(capture_env, (PANEL,), panel_only=True)
                check_registry(env, (PANEL,), panel_only=False)
                cfg.write_text(SPLIT)
                ipc.reload_config()
                wait_for(lambda: len(ipc.get_outputs()) == 2, "display split for lock case")
                check_lock(tmp, capture_env, env, clients)
        except Exception:
            print((tmp / "compositor.log").read_text()[-6500:])
            raise
        finally:
            for client in clients:
                if client.poll() is None:
                    stop_process(client)
            stop_process(compositor)
            log.close()
        assert not (tmp / capture_display).exists()


def disabled():
    with tempfile.TemporaryDirectory(prefix="rediwm-panel-disabled-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, config_content=SPLIT + "\n[capture]\ncapture_socket = false\n")
        try:
            with IPCClient(tmp) as ipc:
                _, capture_display = displays(tmp, ipc)
                assert capture_display is None
                assert len(ipc.get_outputs()) == 2
                assert not list(tmp.glob("rediwm-capture-*"))
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
    disabled()
