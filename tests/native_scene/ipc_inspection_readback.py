"""Private presentation sample and ordinary native rule/capture/panel readback."""
import os
import sys
import subprocess
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from capture_fixture import build_client
from desktop_zoom import wait_for
from xwayland_support import wayland_display_name
from PIL import Image


def denied(op, reason):
    try:
        op()
    except IPCError as error:
        assert reason in str(error), error
    else:
        raise AssertionError(f"expected rejection: {reason}")


def run(automation, outputs="1", only_samples=False):
    with tempfile.TemporaryDirectory(prefix="clint-readback-") as dirname:
        tmp = Path(dirname)
        wallpaper = tmp / "wallpaper.png"
        color = (42, 83, 129)
        Image.new("RGB", (16, 16), color).save(wallpaper)
        config = f'''[compositor]
xwayland = false
wallpaper = "{wallpaper}"
[ipc]
automation = {str(automation).lower()}
[[window_rules]]
app_id = "rule-fixture"
width = 570
floating = true
always_on_top = true
opacity = 0.8
'''
        proc, log = spawn_compositor(tmp, outputs=outputs, renderer="pixman",
                                     config_content=config, env_extra={"REDIWM_IPC_AUTOMATION": str(int(automation))})
        client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                caps = set(ipc.get_capabilities())
                assert {"get_window_rules", "match_window_rules", "get_capture_state",
                        "get_panel_stats", "reset_panel_stats"} <= caps
                assert ("sample_pixels" in caps) == automation
                result = ipc.query("match_window_rules", {"app_id": "rule-fixture", "backend": "xdg"})
                assert result["matched_rules"] == [1], result
                assert result["open"]["width"] == 570
                assert result["live"]["floating"] and result["live"]["always_on_top"]
                assert abs(result["live"]["opacity"] - .8) < .0001
                denied(lambda: ipc.query("match_window_rules", {"backend": "invalid"}), "InvalidBackend")
                denied(lambda: ipc.query("get_window_rules", {"id": 999}), "UnknownWindow")
                assert ipc.query("get_capture_state")["active_sessions"] == 0
                if automation:
                    ipc.wait_for("wallpaper_presented")
                    expected = 0xff000000 | color[0] << 16 | color[1] << 8 | color[2]
                    for head in ipc.get_outputs():
                        sample = ipc.sample_pixels(640, 360, 2, 2, output=head["name"])
                        assert sample["output"] == head["name"] and sample["width"] == sample["height"] == 2
                        assert sample["pixels"] == [expected] * 4, sample
                        assert not sample["gpu_readback"]
                    denied(lambda: ipc.sample_pixels(-1, 0), "InvalidCoordinates")
                    denied(lambda: ipc.sample_pixels(1279, 719, 2, 2), "InvalidCoordinates")
                    denied(lambda: ipc.sample_pixels(0, 0, 128, 129), "InvalidCoordinates")
                    denied(lambda: ipc.sample_pixels(1, 1, output="missing"), "UnknownOutput")
                    denied(lambda: ipc.action("sample_pixels", {"x": 0, "y": 0, "raw": True}), "Unsupported")
                else:
                    denied(lambda: ipc.sample_pixels(1, 1), "Unsupported")
                if only_samples:
                    return
                ipc.action("reset_panel_stats")
                assert ipc.action("get_panel_stats") == {"paints": 0, "allocated_bytes": 0, "reused_bytes": 0, "paint_ns": 0}
                ipc.open_start_menu()
                stats = wait_for(lambda: (s if (s := ipc.action("get_panel_stats"))["paints"] else None), "native Start raster")
                assert stats["allocated_bytes"] > 0 and stats["paint_ns"] > 0 and stats["reused_bytes"] == 0, stats
                ipc.close_panel("start_menu")
                ipc.wait_for("start_menu_closed")
                ipc.action("reset_panel_stats")
                assert ipc.action("get_panel_stats")["paints"] == 0

                directory = tmp / "capture-client"
                directory.mkdir()
                build_client(directory, shm_only=True)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp),
                           CAPTURE_APP_ID="rule-fixture", CAPTURE_GREEN="1")
                with (tmp / "capture.log").open("w") as output:
                    client = subprocess.Popen([str(directory / "client")], env=env, stdin=subprocess.PIPE,
                                              stdout=output, stderr=output, text=True)
                    ipc.wait_for("window_mapped", app_id="rule-fixture")
                    win = next(w for w in ipc.get_windows() if w["app_id"] == "rule-fixture")
                    rules = ipc.query("get_window_rules", {"id": win["id"]})
                    assert rules["matched_rules"] == [1], rules
                    assert rules["open"]["width"] is None and rules["live"]["opacity"] is None
                    assert rules["live"]["floating"] and rules["live"]["always_on_top"], rules
                    ipc.action("set_always_on_top", {"id": win["id"], "enabled": False})
                    assert not ipc.query("get_window_rules", {"id": win["id"]})["live"]["always_on_top"]
                    if automation:
                        box = ipc.get_window_debug(win["id"])["client_box"]
                        sample = ipc.sample_pixels(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                        assert sample["pixels"] == [0xff00ff00], sample
                    # Actual authorized ext-image-copy-capture client keeps session
                    # active after first frame. Metadata survives until role retirement.
                    for command, window in (("window_capture", win["id"]), ("capture", None)):
                        client.stdin.write(command + "\n")
                        client.stdin.flush()
                        state = wait_for(lambda: (s if (s := ipc.query("get_capture_state"))["active_sessions"] == 1 else None), "capture session listed")
                        assert state["supported"] and len(state["sessions"]) == 1, state
                        session = state["sessions"][0]
                        assert session["window_id"] == window, session
                        assert session["output"] is None if window else session["output"] in {"NATIVE-1", "NATIVE-2"}
                        wait_for(lambda: (tmp / "capture.log").read_text().count("ready ") >= (1 if window else 2), "capture client completed real frame")
                        indicator = wait_for(lambda: ipc.query("get_capture_state")["indicator"], "actual capture indicator painted")
                        assert indicator["output"] == "NATIVE-1" and indicator["box"]["width"] > 0
                        if window:
                            client.stdin.write("end_window_capture\n")
                            client.stdin.flush()
                            wait_for(lambda: not ipc.query("get_capture_state")["active_sessions"], "capture role destroyed")
                    stop_process(client)
                    client = None
                    wait_for(lambda: not ipc.query("get_capture_state")["active_sessions"], "capture client disconnected")
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            if (tmp / "capture.log").exists():
                print((tmp / "capture.log").read_text(errors="replace"))
            raise
        finally:
            if client is not None:
                stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run(True, outputs="2", only_samples=True)
    for automation in (True, False):
        run(automation)
    print("PASS: real presented ARGB samples, native rule and capture metadata, measured panel raster counters")
