"""Normal Clint shell IPC on real native widgets and a private simulated KMS."""
import os
import json
import socket
from pathlib import Path
import tempfile
import tomllib
import subprocess
from concurrent.futures import ThreadPoolExecutor

from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from desktop_zoom import wait_for, build_client
from xwayland_support import wayland_display_name


def run():
    with tempfile.TemporaryDirectory(prefix="clint-shell-ipc-") as directory:
        tmp = Path(directory)
        data = tmp / "data"
        apps = data / "applications"
        apps.mkdir(parents=True)
        marker = tmp / "launch-proof"
        # A real worker launches the catalog entry, not a real user program.
        script = tmp / "launch-fixture"
        script.write_text(f"#!/bin/sh\nprintf launched > '{marker}'\n")
        script.chmod(0o700)
        (apps / "clint-test.desktop").write_text(
            f"[Desktop Entry]\nType=Application\nName=Clint Fixture\nExec={script}\n"
        )
        process, log = spawn_compositor(
            tmp, renderer="pixman", config_content="[compositor]\nxwayland = false\n",
            env_extra={"REDIWM_IPC_AUTOMATION": "0", "XDG_DATA_HOME": str(data),
                       "XDG_DATA_DIRS": str(tmp / "empty-data")},
        )
        clients = []
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                caps = set(ipc.get_capabilities())
                assert {"get_config_status", "reload_config", "open_start_menu",
                        "open_power_menu", "open_control_center", "open_appearance",
                        "close_panel", "launch_app"} <= caps, caps
                assert "open_launcher" in caps
                assert not {"click", "key", "move_cursor"} & caps
                def await_condition(condition):
                    with IPCClient(tmp, timeout=15) as other:
                        return other.wait_for(condition, timeout_ms=10000)
                def transition(before, command, params, after):
                    assert ipc.wait_for(before)["condition"] == before
                    # A second real peer waits while the first mutates state.
                    with ThreadPoolExecutor(max_workers=1) as jobs:
                        future = jobs.submit(await_condition, after)
                        ipc.request(action=command, params=params)
                        assert future.result()["condition"] == after
                transition("menu_closed", "open_start_menu", {}, "menu_opened")
                ipc.action("open_start_menu")
                assert ipc.wait_for("menu_opened")["condition"] == "menu_opened"
                assert ipc.wait_for("catalog_published")["condition"] == "catalog_published"
                transition("menu_opened", "close_panel", {"panel": "start_menu"}, "menu_closed")
                transition("power_menu_closed", "open_power_menu", {}, "power_menu_opened")
                transition("power_menu_opened", "close_panel", {"panel": "power_menu"}, "power_menu_closed")
                ipc.action("launch_app", {"desktop_id": "clint-test.desktop"})
                wait_for(marker.exists, "catalog entry did not launch")
                assert marker.read_text() == "launched"
                for command, params, expected in (
                    ("launch_app", {"desktop_id": "nonexistent.desktop"}, "UnknownDesktopId"),
                    ("launch_app", {"desktop_id": "clint-test.desktop", "uris": ["file:///tmp/a"]}, "Unsupported"),
                    ("close_panel", {"panel": "unknown"}, "UnknownPanel"),
                ):
                    try:
                        ipc.request(action=command, params=params)
                    except IPCError as error:
                        assert str(error) == expected, error
                    else:
                        raise AssertionError(f"{command} succeeded unexpectedly")
                transition("menu_closed", "open_launcher", {}, "menu_opened")
                transition("menu_opened", "close_panel", {"panel": "start_menu"}, "menu_closed")
                transition("control_center_closed", "open_control_center", {"page": "general"}, "control_center_opened")
                def settings_page():
                    # Read the actual Settings singleton's same-UID inspection
                    # socket, independent of Classic's compositor widget box.
                    try:
                        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                            sock.settimeout(2)
                            sock.connect(str(ipc.socket_path.with_name("settings." + ipc.socket_path.name)))
                            sock.sendall(b"inspect\n")
                            data = b"".join(iter(lambda: sock.recv(1 << 20), b""))
                            return json.loads(data)["page"] if data else None
                    except (OSError, json.JSONDecodeError):
                        return None
                wait_for(lambda: settings_page() == "general", "Settings did not select General")
                mapped_settings = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                ipc.action("open_appearance")
                wait_for(lambda: settings_page() == "appearance", "Settings did not switch to Appearance")
                ipc.request(action="open_control_center")
                assert ipc.wait_for("control_center_opened")["condition"] == "control_center_opened"
                assert settings_page() == "appearance"
                assert next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings") == mapped_settings
                window = next(w for w in ipc.get_windows() if w["id"] == mapped_settings)
                panel = ipc.query("get_shell_state")["control_center"]
                tree = ipc.settings_tree()
                header = window["height"] - tree["height"]
                assert header > 0
                assert panel["box"] == {"x": window["x"], "y": window["y"] + header,
                                        "width": tree["width"], "height": tree["height"]}, panel
                assert ipc.query("get_state")["shell"]["control_center"]["box"] == panel["box"]
                # A Classic suite's convenience wrapper now works against the
                # actual external window, not only an embedded fallback.
                ipc.action("open_control_center", {"page": "input"})
                wait_for(lambda: settings_page() == "input", "Classic wrapper did not select Input")
                assert ipc.settings_tree()["page"] == "input"
                transition("control_center_opened", "close_panel", {"panel": "control_center"}, "control_center_closed")
                status = ipc.query("get_config_status")
                config = Path(status["config_path"])
                assert config == tmp / "rediwm-config.toml"
                before = status["generation"]
                config.write_text(config.read_text() + "\n[input]\nxkb_layout = \"us,de\"\n")
                ipc.action("reload_config")
                status = ipc.query("get_config_status")
                assert status["generation"] > before and status["last_reload_result"] == "ok", status
                assert len(ipc.query("get_keyboard_layouts")["names"]) == 2
                content = config.read_text()
                config.unlink()
                # A completed read returns Handled. Its status carries the failure.
                assert ipc.reload_config() == "Handled"
                status = ipc.query("get_config_status")
                assert status["last_reload_result"] == "failed", status
                config.write_text(content)
                ipc.action("reload_config")
                assert ipc.query("get_config_status")["last_reload_result"] == "ok"
                # Persistent mode and gap share the existing config disk lane.
                ipc.action("set_desktop_mode", {"mode": "tiling"})
                ipc.action("set_window_gap", {"gap": 21})
                ipc.action("set_floating_apps", {"apps": ["clint-floating"]})
                parsed = tomllib.loads(config.read_text())["compositor"]
                assert parsed["desktop_mode"] == "tiling"
                assert parsed["window_gap"] == 21
                assert parsed["floating_apps"] == ["clint-floating"]
                wait_for(lambda: any(w["layout"] == "split" and w["window_gap"] == 21
                                     for w in ipc.get_workspaces()), "persistent mode and gap not live")
                build_client(tmp)
                client_env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                for name in ("clint-floating", "clint-tiled"):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                    env=client_env))
                    assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
                def placements():
                    return {w["app_id"]: w["placement"] for w in ipc.get_windows()}
                wait_for(lambda: placements().get("clint-floating") == "floating"
                         and placements().get("clint-tiled") == "automatic",
                         "persistent floating-app rule did not affect real mappings")
                # A temporary switch away and persistent same-mode command
                # must apply the saved mode to the running desktop again.
                ipc.action("set_desktop_mode", {"mode": "classic", "persist": False})
                ipc.action("set_desktop_mode", {"mode": "tiling"})
                assert any(w["layout"] == "split" for w in ipc.get_workspaces())
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    run()
