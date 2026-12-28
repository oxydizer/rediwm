#!/usr/bin/env python3
"""Integration tests for ext-idle-notify-v1, idle-inhibit-v1, and display blanking/wake."""
from wayland_test_socket import wayland_display_name
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import time

from desktop_zoom import ROOT, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def wake_failure_environment(tmp):
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "wlroots-0.20"], text=True))
    hook = tmp / "idle_output.so"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC",
                    str(ROOT / "tests/idle_output_hook.c"), "-o", str(hook), *flags, "-ldl"], check=True)
    return {"LD_PRELOAD": str(hook), "REDIWM_TEST_REJECT_WAKE": str(tmp / "reject-wake")}


def check_blanked_batches(ipc, compositor, label, submit):
    from memory_retention import drm_memory

    ipc.require_renderer()
    samples = []
    proc = Path(f"/proc/{compositor.pid}")
    for batch in range(3):
        submit(batch)
        assert get_idle_state(ipc)["state"] == "blanked"
        if (proc / "fdinfo").is_dir():
            clients = drm_memory(proc) or {}
            samples.append(sum(value for counters in clients.values() for key, value in counters.items()
                               if key.startswith("drm-total-")))
    if samples and all(samples):
        assert samples[-1] - samples[0] < 32 * 1024, (label, "GPU memory grew while blanked (KiB)", samples)
        print(f"Vulkan {label} allocations after each batch (KiB): {samples}")
    else:
        print(f"{label} GPU measurement skipped because the driver exposes no DRM total")


def check_blanked_uploads(ipc, compositor, send, client_log):
    from PIL import Image

    def repaint(batch):
        send("repaint")
        wait_for(lambda: client_log.read_text().count("repainted\n") == batch + 1,
                 "blanked client stopped submitting buffers")

    check_blanked_batches(ipc, compositor, "client upload", repaint)

    paths = [client_log.parent / f"{color}.png" for color in ("red", "green")]
    for path in paths:
        Image.new("RGB", (1024, 1024), path.stem).save(path)

    def replace_wallpapers(_batch):
        for _ in range(16):
            for path in paths:
                ipc.action("set_wallpaper", {"path": str(path), "persist": False})
                wait_for(lambda: ipc.query("get_wallpaper")["displayed_path"] == str(path),
                         "wallpaper upload did not complete")

    check_blanked_batches(ipc, compositor, "wallpaper upload", replace_wallpapers)


def build_client(tmp):
    protocol_dir = Path(subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    sources = []
    for name, path in (
        ("xdg-shell", "stable/xdg-shell/xdg-shell.xml"),
        ("ext-idle-notify-v1", "staging/ext-idle-notify/ext-idle-notify-v1.xml"),
        ("idle-inhibit-unstable-v1", "unstable/idle-inhibit/idle-inhibit-unstable-v1.xml"),
    ):
        for mode, suffix in (("client-header", "client-protocol.h"), ("private-code", "protocol.c")):
            subprocess.run(["wayland-scanner", mode, str(protocol_dir / path),
                            str(tmp / f"{name}-{suffix}")], check=True)
        sources.append(str(tmp / f"{name}-protocol.c"))
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{tmp}",
                    str(ROOT / "tests/idle_client.c"), *sources,
                    "-lwayland-client", "-o", str(tmp / "client")], check=True)


def get_idle_state(ipc):
    return ipc.request(query="get_idle_state")


def set_idle_config(ipc, enabled=None, blank_after_seconds=None, suspend_after_seconds=None):
    params = {}
    if enabled is not None:
        params["enabled"] = enabled
    if blank_after_seconds is not None:
        params["blank_after_seconds"] = blank_after_seconds
    if suspend_after_seconds is not None:
        params["suspend_after_seconds"] = suspend_after_seconds
    return ipc.action("set_idle_config", params)


def advance_idle_time(ipc, seconds):
    return ipc.action("advance_idle_time", {"seconds": seconds})


def check_wake_retry(ipc, marker):
    marker.touch()
    ipc.action("key", {"keycode": 30, "pressed": True})
    assert not marker.exists(), "wake did not attempt an enable commit"
    assert get_idle_state(ipc)["state"] == "blanked"
    assert not ipc.get_outputs()[0]["enabled"]
    ipc.action("key", {"keycode": 30, "pressed": False})
    assert get_idle_state(ipc)["state"] == "blanked", "wake key release was forwarded"
    ipc.move_cursor_relative(1, 1)
    assert get_idle_state(ipc)["state"] == "active"
    assert ipc.get_outputs()[0]["enabled"]
    ipc.wait_for_frame(output="HEADLESS-1")
    assert not ipc.get_input_state()["held_keys"]


def run():
    scale = float(os.environ.get("REDIWM_TEST_SCALE", "1"))
    renderer = os.environ.get("REDIWM_TEST_RENDERER", "gles2")
    with tempfile.TemporaryDirectory(prefix="rediwm-idle-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(
            tmp, scale=str(scale), renderer=renderer,
            config_content="[compositor]\nxwayland = false\n\n[idle]\nenabled = true\nblank_after_seconds = 600\nsuspend_after_seconds = 0\n",
            env_extra={**wake_failure_environment(tmp), "XDG_CACHE_HOME": str(tmp / "cache"),
                       "WLR_RENDERER_ALLOW_SOFTWARE": "1"})
        client = None
        client_log = tmp / "client.log"
        try:
            socket_path = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            display = wayland_display_name(tmp)
            with client_log.open("w") as output:
                client = subprocess.Popen([str(tmp / "client")], stdin=subprocess.PIPE,
                                          stdout=output, stderr=output, text=True,
                                          env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display))
            with IPCClient(socket_path) as ipc:
                win = wait_for(lambda: next((w for w in ipc.get_windows()
                                             if w["app_id"] == "rediwm.idle-fixture"), None),
                               "idle fixture toplevel did not map")
                wait_for(lambda: "ready\n" in client_log.read_text(), "client not ready")

                def send(cmd):
                    client.stdin.write(cmd + "\n")
                    client.stdin.flush()

                # 1. Inspect initial idle state
                state = get_idle_state(ipc)
                assert state["enabled"] is True, state
                assert state["state"] == "active", state
                assert state["blank_after_seconds"] == 600, state
                assert state["is_inhibited"] is False, state
                assert state["inhibitor_count"] == 0, state

                # 2. Test Wayland idle inhibitor lifecycle
                send("inhibit")
                wait_for(lambda: "inhibited\n" in client_log.read_text(), "inhibit confirmation missing")

                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibitor not active in IPC")
                assert state["inhibitor_count"] == 1, state
                assert len(state["inhibitors"]) == 1, state
                inh = state["inhibitors"][0]
                assert inh["app_id"] == "rediwm.idle-fixture", inh
                assert inh["is_active"] is True, inh

                # Move window off-canvas: inhibitor should become inactive
                ipc.action("move_window_to", {"id": win["id"], "x": 10000, "y": 10000})
                state = wait_for(lambda: get_idle_state(ipc) if not get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibitor did not deactivate off-canvas")
                assert state["inhibitor_count"] == 1, state
                inh = state["inhibitors"][0]
                assert inh["is_active"] is False, inh
                assert inh["reason"] == "off-canvas", inh

                # Move window back onscreen: inhibitor reactivates
                ipc.action("move_window_to", {"id": win["id"], "x": 100, "y": 100})
                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibitor did not reactivate onscreen")
                assert state["is_inhibited"] is True, state
                assert state["inhibitors"][0]["is_active"] is True, state

                # Minimize window: inhibitor deactivates
                ipc.action("minimize_window", {"id": win["id"]})
                state = wait_for(lambda: get_idle_state(ipc) if not get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibitor did not deactivate on minimize")
                assert state["inhibitors"][0]["is_active"] is False, state
                assert state["inhibitors"][0]["reason"] == "minimized", state

                # Restore window: inhibitor reactivates
                ipc.action("restore_window", {"id": win["id"]})
                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibitor did not reactivate on restore")
                assert state["is_inhibited"] is True, state

                # Uninhibit from client
                send("uninhibit")
                wait_for(lambda: "uninhibited\n" in client_log.read_text(), "uninhibit confirmation missing")
                state = wait_for(lambda: get_idle_state(ipc) if not get_idle_state(ipc)["is_inhibited"] else None,
                                 "inhibition not cleared")
                assert state["inhibitor_count"] == 0, state

                # 3. Test display blanking and wake input absorption
                set_idle_config(ipc, blank_after_seconds=10)
                state = get_idle_state(ipc)
                assert state["blank_after_seconds"] == 10, state

                # Advance idle time past blank deadline
                advance_idle_time(ipc, 15)
                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["state"] == "blanked" else None,
                                 "state did not transition to blanked")
                assert state["state"] == "blanked", state

                # Verify camera bounds did not collapse to zero
                cam = ipc.action("get_camera")
                assert cam["max_x"] > 0 and cam["max_y"] > 0, cam

                assert not ipc.get_outputs()[0]["enabled"], "blanked output still enabled"
                if renderer in ("vulkan", "owned-vulkan"):
                    check_blanked_uploads(ipc, compositor, send, client_log)

                check_wake_retry(ipc, tmp / "reject-wake")

                # Blank again
                advance_idle_time(ipc, 15)
                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["state"] == "blanked" else None,
                                 "state did not transition to blanked")

                # Test wake mouse button absorption
                ipc.action("pointer_button", {"button": 0x110, "pressed": True})
                state = wait_for(lambda: get_idle_state(ipc) if get_idle_state(ipc)["state"] == "active" else None,
                                 "pointer button did not wake displays")
                assert state["state"] == "active", state

                ipc.action("pointer_button", {"button": 0x110, "pressed": False})
                input_state = ipc.get_input_state()
                assert len(input_state["held_buttons"]) == 0, input_state

                # 4. Test ext-idle-notify protocol notifications
                send("watch 100")
                wait_for(lambda: "watching\n" in client_log.read_text(), "ext-idle-notify watch missing")

                # Wait for idle event on client (100ms timeout)
                wait_for(lambda: "idled\n" in client_log.read_text(), "idled event not received by client")

                # Move cursor via IPC: user activity should trigger resumed event
                ipc.move_cursor(50, 50)
                wait_for(lambda: "resumed\n" in client_log.read_text(), "resumed event not received by client")

                send("unwatch")
                send("quit")
                print("Idle integration tests passed successfully!")
        finally:
            if client:
                stop_process(client)
            stop_process(compositor)
            if log:
                log.close()


def check_partial_wake():
    with tempfile.TemporaryDirectory(prefix="rediwm-idle-multi-") as directory:
        tmp = Path(directory)
        compositor, log = spawn_compositor(tmp, outputs="2", env_extra=wake_failure_environment(tmp),
                                           config_content="[idle]\nenabled = true\nblank_after_seconds = 600\n")
        try:
            with IPCClient(tmp) as ipc:
                def displays():
                    return {out["name"]: out["enabled"] for out in ipc.get_outputs()}

                wait_for(lambda: len(displays()) == 2, "headless outputs missing")
                advance_idle_time(ipc, 601)
                assert displays() == {"HEADLESS-1": False, "HEADLESS-2": False}
                (tmp / "reject-wake").touch()
                ipc.move_cursor_relative(1, 1)
                assert displays() == {"HEADLESS-1": False, "HEADLESS-2": True}
                assert get_idle_state(ipc)["state"] == "active"
                ipc.move_cursor_relative(1, 1)
                assert displays() == {"HEADLESS-1": True, "HEADLESS-2": True}
                ipc.wait_for_frame(output="HEADLESS-1")
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
    check_partial_wake()
