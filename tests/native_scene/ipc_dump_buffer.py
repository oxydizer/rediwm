"""Private simulated-KMS metadata for real native taskbar and menu rasters."""
import os
import sys
import subprocess
from pathlib import Path
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from desktop_zoom import build_client, wait_for
from xwayland_support import wayland_display_name
from seat import Observer
from wlr_protocols import compile_fixture


def denied(op, reason):
    try:
        op()
    except IPCError as error:
        assert reason in str(error), error
    else:
        raise AssertionError(f"expected rejection: {reason}")


def meta(dump, box, scale):
    assert dump["data"] is None, dump
    assert "pixels" not in dump
    assert dump["format"] == "argb8888" and dump["premultiplied"] is True
    # The taskbar and Start use a physical raster, Power retains a logical one.
    density = 1 if dump["target"] == "power_menu" else scale
    for axis, extent in (("x", "width"), ("y", "height")):
        edge = lambda n: int(n * density + 0.5)
        assert dump[extent] == edge(box[axis] + box[extent]) - edge(box[axis]), (dump, box)
    assert dump["width"] > 0 and dump["height"] > 0
    assert dump["stride"] >= dump["width"] * 4
    assert abs(dump["scale"] - scale) < 0.001
    return dump


def run(automation, scale=1):
    with tempfile.TemporaryDirectory(prefix="clint-dump-buffer-") as dirname:
        tmp = Path(dirname)
        proc, log = spawn_compositor(
            tmp, outputs="2", renderer="pixman", scale=str(scale),
            config_content="[compositor]\nxwayland = false\n[ipc]\nautomation = %s\n" % str(automation).lower(),
            env_extra={"REDIWM_IPC_AUTOMATION": "1" if automation else "0"},
        )
        client = locker = None
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                caps = set(ipc.get_capabilities())
                assert ("dump_buffer" in caps) == automation
                names = [out["name"] for out in ipc.get_outputs()]
                assert len(names) == 2, names
                if not automation:
                    denied(lambda: ipc.dump_buffer("taskbar"), "Unsupported")
                    return
                shell = ipc.get_shell_state(output=names[0])
                assert shell["taskbars"], shell
                bar = meta(ipc.dump_buffer("taskbar", output=names[0]), shell["taskbars"][0]["box"], scale)
                assert bar["target"] == "taskbar"
                denied(lambda: ipc.dump_buffer("taskbar", output=names[1]), "NoTaskbar")
                denied(lambda: ipc.dump_buffer("taskbar", output="missing"), "NoOutput")
                denied(lambda: ipc.dump_buffer("skirt"), "UnknownTarget")
                denied(lambda: ipc.dump_buffer("titlebar"), "InvalidRequest")
                denied(lambda: ipc.dump_buffer("titlebar", window_id=1), "UnknownWindow")
                denied(lambda: ipc.dump_buffer("start_menu"), "StartMenuNotOpen")
                denied(lambda: ipc.dump_buffer("power_menu"), "PowerMenuNotOpen")
                ipc.action("open_start_menu")
                ipc.wait_for("menu_opened")
                def start_box():
                    state = ipc.get_shell_state(output=names[0])
                    menu = state.get("start_menu")
                    return menu["box"] if menu and menu["is_settled"] and menu["box"]["width"] > 0 else None
                start_bounds = wait_for(start_box, "settled start menu box")
                start = meta(ipc.dump_buffer("start_menu", output=names[0]), start_bounds, scale)
                assert start["target"] == "start_menu"
                denied(lambda: ipc.dump_buffer("power_menu"), "PowerMenuNotOpen")
                denied(lambda: ipc.dump_buffer("start_menu", output=names[1]), "StartMenuNotOpen")
                ipc.close_panel("start_menu")
                ipc.wait_for("menu_closed")
                denied(lambda: ipc.dump_buffer("start_menu"), "StartMenuNotOpen")
                ipc.action("open_power_menu")
                ipc.wait_for("power_menu_opened")
                def power_box():
                    state = ipc.get_shell_state(output=names[0])
                    menu = state.get("power_menu")
                    return menu["box"] if menu and menu["is_settled"] and menu["box"]["width"] > 0 else None
                power_bounds = wait_for(power_box, "settled power menu box")
                power = meta(ipc.dump_buffer("power_menu", output=names[0]), power_bounds, scale)
                assert power["target"] == "power_menu"
                ipc.close_panel("power_menu")
                ipc.wait_for("power_menu_closed")
                denied(lambda: ipc.dump_buffer("power_menu"), "PowerMenuNotOpen")
                still = ipc.dump_buffer("taskbar")
                assert still["width"] == bar["width"] and still["data"] is None
                # Real mapped client has no compositor-owned titlebar raster.
                build_client(tmp)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                client = subprocess.Popen([str(tmp / "client"), "--app-id", "buffer-client", "--title", "Buffer Client"], env=env, stdout=subprocess.DEVNULL)
                ipc.wait_for("window_mapped", app_id="buffer-client")
                window = next(w for w in ipc.get_windows() if w["app_id"] == "buffer-client")
                denied(lambda: ipc.dump_buffer("titlebar", window_id=window["id"]), "WindowHasNoServerDecorations")
                # Actual private Wayland lock, not fabricated authorization state.
                lock_dir = tmp / "lock-client"
                lock_dir.mkdir()
                compile_fixture(lock_dir)
                locker = subprocess.Popen([str(lock_dir / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
                Observer(locker).expect("locked")
                denied(lambda: ipc.dump_buffer("taskbar"), "SessionLocked")
                locker.stdin.write(b"unlock\n")
                locker.stdin.flush()
                assert locker.wait(timeout=5) == 0
                def unlocked():
                    try:
                        return ipc.dump_buffer("taskbar")
                    except IPCError as exc:
                        assert any(reason in str(exc) for reason in ("SessionLocked", "NoTaskbar", "Unavailable")), exc
                meta(wait_for(unlocked, "fresh buffer metadata after unlocking"), shell["taskbars"][0]["box"], scale)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            if locker is not None:
                stop_process(locker)
            if client is not None:
                stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run(False)
    run(True)
    run(True, 1.25)
    print("PASS: fixture dump_buffer metadata")
