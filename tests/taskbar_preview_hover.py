#!/usr/bin/env python3
"""Taskbar preview deadlines, interaction and invalidation on private GLES2 outputs."""
from wayland_test_socket import wayland_display_name
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from output_reconnect import hotplug, hotplug_environment, outputs
from wlr_protocols import compile_fixture, expect_line, locked


def config(edge, enabled=True):
    text = (
        '[compositor]\nxwayland = false\ndesktop_mode = "canvas"\n'
        'dock_enabled = false\nmini_map_enabled = false\n'
        f'taskbar_position = "{edge}"\n'
        f'taskbar_previews = {str(enabled).lower()}\n'
        'projection_duration_ms = 360\nprojection_motion = "off"\n'
        '[desktop]\nenabled = false\n'
    )
    if edge == "left":
        text += '[animations]\nenabled = false\n'
    return text


class PreviewTest:
    def __init__(self, ipc, tmp, edge, primary, other):
        self.ipc = ipc
        self.tmp = tmp
        self.edge = edge
        self.animated = edge == "bottom"
        self.primary = primary
        self.other = other

    def chip(self, window_id, output=None, inward=0):
        output = output or self.primary
        bar = next(b for b in self.ipc.get_shell_state()["taskbars"] if b["output"] == output)
        box = next(c["box"] for c in bar["chips"] if c["window_id"] == window_id)
        bounds = outputs(self.ipc)[output]
        x = box["x"] + box["width"] // 2 - bounds["x"]
        y = box["y"] + box["height"] // 2 - bounds["y"]
        return (x, y - inward) if self.animated else (x + inward, y)

    def move(self, window_id, output=None, inward=0):
        output = output or self.primary
        point = self.chip(window_id, output, inward)
        if inward == 0:
            assert self.ipc.hit_test(*point, output=output).get("widget") == "chip", (window_id, output, point)
        self.ipc.move_cursor(*point, output=output)

    def away(self):
        self.ipc.move_cursor(500, 300, output=self.primary)

    def preview(self):
        return [
            node for node in self.ipc.get_scene_tree()["nodes"]
            if node["role"] == "taskbar_preview"
        ]

    def absent_for(self, seconds, reason):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            assert not self.preview(), reason
            time.sleep(.02)

    def picked(self, window_id, output=None):
        output = output or self.primary
        return self.ipc.hit_test(*self.chip(window_id, output, 85), output=output)["target_type"] == "taskbar_preview"

    def reload(self, enabled):
        (self.tmp / "rediwm-config.toml").write_text(config(self.edge, enabled))
        self.ipc.reload_config()

    def preview_pixel(self):
        frame, = self.preview()
        out = outputs(self.ipc)[self.primary]
        x = round((frame["x"] - out["x"]) * out["scale"]) + frame["box"]["width"] // 2
        y = round((frame["y"] - out["y"]) * out["scale"]) + frame["box"]["height"] // 2
        result = self.ipc.sample_pixels(x, y, output=self.primary)
        pixel = result.get("SamplePixels", result)["pixels"][0]
        return (pixel >> 8) & 255, pixel & 255

    def check_hover(self, windows):
        ipc, tmp, animated = self.ipc, self.tmp, self.animated
        first, second, _ = windows
        self.away()
        for window_id in windows * 2:
            self.move(window_id)
            self.absent_for(.04, "transient hover allocated a preview")
        self.away()
        self.absent_for(.44, "traversal left an opening timer armed")

        if animated:
            clock = time.monotonic_ns() // 1_000_000
            ipc.action("set_anim_time", {"ms": clock})

            def advance_projection():
                nonlocal clock
                clock += 400
                ipc.action("set_anim_time", {"ms": clock})

        self.move(first)
        self.absent_for(.20, "cold hover opened early")
        wait_for(self.preview, "cold dwell opened with a stationary animation clock", timeout=2)
        if animated:
            # The first preview is still at the start of its opening animation.
            self.move(second)
            advance_projection()
            wait_for(lambda: self.picked(second), "switch during opening was delayed", timeout=.30)
            self.move(second, inward=30)
            self.move(second, inward=85)
            time.sleep(.15)
            assert self.picked(second), "preview closed while crossing the gap"

            self.away()
            wait_for(lambda: not self.picked(second), "natural dismissal began", timeout=.25)
            assert self.preview(), "frozen closing animation lost its preview"
            self.move(first)
            advance_projection()
            wait_for(lambda: self.picked(first), "warm switch during closing waited", timeout=.30)

            other = self.other
            self.move(first, other)
            advance_projection()
            wait_for(lambda: self.picked(first, other), "cross-output switch waited", timeout=.30)
            self.away()
            wait_for(lambda: not self.picked(first, other), "other output preview dismissed", timeout=.25)
            time.sleep(.32)
            self.move(second)
            advance_projection()
            wait_for(lambda: not self.preview(), "previous close finished without an immediate replacement", timeout=.25)
            self.absent_for(.18, "closing preview made an expired warm interval immediate")
            wait_for(self.preview, "new cold deadline expired", timeout=2)
            advance_projection()
            wait_for(lambda: self.picked(second), "cold preview settled")
            self.away()
            time.sleep(.45)
            advance_projection()
            wait_for(lambda: not self.preview(), "closing animation completed")
            ipc.action("set_anim_time", {"ms": None})
        else:
            frame = wait_for(
                lambda: next((node for node in self.preview() if node["enabled"] and node["box"]["width"]), None),
                "zero-duration vertical preview", timeout=2,
            )
            out = outputs(ipc)[self.primary]
            bar = next(bar["box"] for bar in ipc.get_shell_state()["taskbars"] if bar["output"] == self.primary)
            x = frame["x"] - out["x"]
            center = (
                x + round(frame["box"]["width"] / (2 * out["scale"])),
                frame["y"] - out["y"] + round(frame["box"]["height"] / (2 * out["scale"])),
            )
            gap = (bar["x"] + bar["width"] - out["x"] + x) // 2, center[1]
            assert bar["x"] + bar["width"] - out["x"] < gap[0] < x, (bar, frame)
            assert ipc.hit_test(*center, output=self.primary)["target_type"] == "taskbar_preview", frame
            ipc.move_cursor(*gap, output=self.primary)
            ipc.move_cursor(*center, output=self.primary)
            time.sleep(.15)
            assert ipc.hit_test(*center, output=self.primary)["target_type"] == "taskbar_preview", "vertical preview closed across gap"

            ipc.minimize(first)
            wait_for(lambda: next(w for w in ipc.get_windows() if w["id"] == first)["is_minimized"],
                     "client minimized")
            frames = tmp / "client-0.log"
            before = frames.read_text().count("frame ")
            green, blue = self.preview_pixel()
            assert blue > green + 40, "initial thumbnail did not show the client buffer"
            (tmp / "color-0").write_text("ff22cc66 400 260")
            wait_for(lambda: frames.read_text().count("frame ") >= before + 3,
                     "minimized client kept receiving thumbnail frames", timeout=2)
            green, blue = self.preview_pixel()
            assert green > blue + 40, "thumbnail did not present the updated buffer"
            ipc.click()
            wait_for(lambda: not next(w for w in ipc.get_windows() if w["id"] == first)["is_minimized"],
                     "preview click restored the window")
            assert not self.preview(), "explicit activation retained a zero-duration preview"
            self.move(second)
            self.absent_for(.18, "explicit activation left a warm opening")
            self.away()

    def check_press_and_removal(self, windows, clients):
        ipc, primary, animated = self.ipc, self.primary, self.animated
        first, second, third = windows
        for drag in (False, True):
            self.move(first)
            ipc.pointer_button(0x110, True)
            if drag:
                x, y = self.chip(first)
                ipc.move_cursor(x + (0 if not animated else 30), y + (30 if not animated else 0), output=primary)
            self.absent_for(.44, "taskbar press or drag left a pending opening")
            ipc.pointer_button(0x110, False)
            self.away()

        self.move(third)
        stop_process(clients[-1])
        self.absent_for(.44, "removed chip opened a preview")
        self.away()
        self.move(second)
        ipc.click(0x111)
        self.absent_for(.44, "context menu left a pending opening")
        ipc.click_at(500, 300, output=primary)
        self.away()

    def check_invalidation(self, second, client_env, clients):
        ipc, tmp, other = self.ipc, self.tmp, self.other
        # Toggling these states back before the original deadline
        # must not make the old request valid again.
        ipc.action("move_window_to", {"id": second, "output": self.primary})
        ipc.action("focus_window", {"id": second})
        ipc.wait_for("window_geometry_settled", window_id=second)
        assert (ipc.get_focused_window() or {}).get("id") == second, "fullscreen fixture window did not receive focus"
        self.move(second)
        chip = self.chip(second)
        time.sleep(.22)
        ipc.fullscreen(second)
        assert ipc.hit_test(*chip, output=self.primary)["target_type"] != "taskbar", "fullscreen did not hide the hovered taskbar"
        ipc.fullscreen(second)
        self.absent_for(.24, "fullscreen transition revived the old deadline")
        self.away()
        self.move(second)
        time.sleep(.22)
        self.reload(False)
        self.reload(True)
        self.absent_for(.24, "config reload revived the old deadline")
        self.away()
        self.move(second)
        time.sleep(.22)
        (tmp / "rediwm-config.toml").write_text(config("left"))
        ipc.reload_config()
        self.reload(True)
        self.absent_for(.24, "taskbar relocation revived the old deadline")
        self.away()

        self.move(second, other)
        time.sleep(.22)
        hotplug(tmp / "hotplug", f"unplug {other}")
        hotplug(tmp / "hotplug", f"replug {other}")
        wait_for(lambda: other in outputs(ipc), "same connector name returned")
        self.absent_for(.24, "request survived destruction of its output")
        self.away()

        self.move(second)
        time.sleep(.22)
        ipc.open_start_menu()
        ipc.close_panel("start_menu")
        self.absent_for(.24, "Start menu left a pending opening")
        self.away()

        self.move(second)
        time.sleep(.22)
        ipc.key(56, True)  # Alt
        ipc.key_down_up(15)  # Tab
        ipc.key_down_up(1)  # Escape
        ipc.key(56, False)
        self.absent_for(.24, "switcher left a pending opening")
        self.away()

        self.move(second)
        time.sleep(.22)
        lock = subprocess.Popen(
            [str(tmp / "fixture"), "lock"], env=client_env, text=True,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        )
        clients.append(lock)
        expect_line(lock, "locked")
        assert locked(ipc)
        lock.stdin.write("unlock\n")
        lock.stdin.flush()
        expect_line(lock, "unlocked")
        wait_for(lambda: not locked(ipc), "client unlocked the session")
        self.absent_for(.24, "lock transition left a pending opening")
        self.away()

def run(binary, scale, edge):
    with tempfile.TemporaryDirectory(prefix="rediwm-preview-hover-") as directory:
        tmp = Path(directory)
        animated = edge == "bottom"
        if animated:
            compile_fixture(tmp)
        else:
            build_client(tmp)
        compositor, log = spawn_compositor(
            tmp, binary=binary, renderer="gles2", scale=scale,
            outputs="2" if animated else "1", config_content=config(edge),
            env_extra={
                "HOME": str(tmp), "XDG_CONFIG_HOME": str(tmp / "config"),
                "XDG_CACHE_HOME": str(tmp / "cache"), "XDG_DATA_HOME": str(tmp / "data"),
                "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent-rediwm-test-session-bus",
                **(hotplug_environment(tmp) if animated else {}),
            },
        )
        clients = []
        try:
            with IPCClient(tmp, timeout=10) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                primary, *others = sorted(outputs(ipc))
                display = wayland_display_name(tmp)
                client_env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                windows = []
                for index in range(3):
                    app_id = f"preview-hover-{index}"
                    color = tmp / f"color-{index}"
                    color.write_text("ff2255dd 400 260")
                    with (tmp / f"client-{index}.log").open("w") as out:
                        clients.append(subprocess.Popen(
                            [str(tmp / "client"), "--app-id", app_id],
                            env=dict(client_env, REDIWM_TEST_LIVE_FILE=str(color), REDIWM_TEST_NO_CHILD="1"),
                            stdout=out, stderr=out,
                        ))
                    window = wait_for(
                        lambda: next((w for w in ipc.get_windows() if w["app_id"] == app_id), None),
                        f"{app_id} mapped",
                    )
                    windows.append(window["id"])
                    ipc.wait_for("window_geometry_settled", window_id=window["id"])

                session = PreviewTest(ipc, tmp, edge, primary, others[0] if others else None)
                session.check_hover(windows)
                session.check_press_and_removal(windows, clients)
                if animated:
                    session.check_invalidation(windows[1], client_env, clients)
                session.move(windows[1])  # Leave an armed timer for compositor teardown.
                assert compositor.poll() is None
            compositor.terminate()
            compositor.wait(timeout=10)
        except Exception:
            print(Path(log.name).read_text()[-4000:])
            raise
        finally:
            stop_process(compositor)
            for client in clients:
                stop_process(client)
            log.close()
        assert compositor.returncode == 0, Path(log.name).read_text()[-4000:]
        print(f"PASS taskbar preview hover ({edge}, scale {scale})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default=os.environ.get("REDIWM_TEST_SCALE", "1"))
    args = parser.parse_args()
    for edge in ("bottom", "left"):
        run(args.binary, args.scale, edge)
