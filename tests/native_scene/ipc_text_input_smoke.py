"""Real text-input-v3 / IME-v2 clients on the native private KMS seat.

The production binary's IPC reads only the real committed relay metadata;
no actual login IME, input devices, text, or configuration are accessed.
"""
import os
from pathlib import Path
import tempfile

from desktop_zoom import wait_for
from input_protocols import compile_client, Peer
from ipc_client import IPCClient, stop_process
from xwayland_support import wayland_display_name


def main():
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    with tempfile.TemporaryDirectory(prefix="clint-text-read-") as directory:
        root = Path(directory)
        env = {key: str(root / name) for key, name in (
            ("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
            ("XDG_CACHE_HOME", "cache"), ("XDG_STATE_HOME", "state"))}
        for path in env.values():
            Path(path).mkdir()
        env.update(REDIWM_IPC_AUTOMATION="0", REDIWM_THEME=str(root / "no-theme.toml"))
        from ipc_client import spawn_compositor
        proc, log = spawn_compositor(root, renderer="pixman",
                                     config_content='[compositor]\nxwayland = false\n', env_extra=env)
        clients = []
        try:
            compile_client(root)
            env = dict(os.environ, **env, XDG_RUNTIME_DIR=str(root),
                       WAYLAND_DISPLAY=wayland_display_name(root))
            env.pop("DISPLAY", None)
            with IPCClient(root, timeout=15) as ipc:
                assert "get_text_input" in ipc.query("capabilities")

                def state():
                    found = ipc.query("get_text_input")
                    assert "fixture-private-value" not in str(found)
                    assert "hello" not in str(found)
                    assert "updated" not in str(found)
                    return found

                def focus(app_id):
                    window = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == app_id), None),
                                      f"{app_id} did not map")
                    ipc.action("focus_window", {"id": window["id"]})
                    ipc.wait_for("window_focused", window_id=window["id"])
                    return window["id"]

                initial = state()
                assert initial["focused"] is None and not initial["input_method"]["connected"], initial
                app = Peer(root, env, clients, "app", "rediwm.native-ime-fixture")
                wid = focus("rediwm.native-ime-fixture")
                app.expect("text-enter\n")
                def committed(length, rectangle):
                    current = state()
                    field = current["focused"]
                    return current if field and field["window_id"] == wid and field["enabled"] and                         field["surrounding_bytes"] == length and field["cursor_rectangle"] == rectangle else None
                first_rect = {"x": 40, "y": 30, "width": 2, "height": 20}
                before = wait_for(lambda: committed(5, first_rect), "committed direct text metadata missing")
                assert before["focused"]["pending"] and before["focused"]["features"] == 7, before
                assert before["focused"]["content_hint"] == 1 and before["focused"]["content_purpose"] == 0

                ime = Peer(root, env, clients, "ime", "ime")
                ime.send("method")
                ime.expect("surround hello 3 1\n")
                active = wait_for(lambda: state()["input_method"]["active"] and state(),
                                  "actual method activation not observed")
                assert active["input_method"]["connected"] and not active["focused"]["pending"], active
                ime.send("grab")
                ime.expect("grab-keymap\n")
                assert state()["input_method"]["keyboard_grab"]

                app.send("update")
                ime.expect("surround updated 7 7\n")
                updated = wait_for(lambda: committed(7, {"x": 100, "y": 70, "width": 3, "height": 25}),
                                   "committed caret update not observed")
                assert not updated["focused"]["pending"], updated
                ime.send("popup")
                ime.expect("rectangle ")
                def candidate():
                    result = state()
                    return result if result["input_method"]["popup_count"] == 1 and                         any(p["mapped"] and p["visible"] for p in result["popups"]) else None
                popup_state = wait_for(candidate, "native candidate popup not observed")
                popup, = popup_state["popups"]
                assert popup["width"] == 120 and popup["height"] == 50 and popup["output"] == "NATIVE-1", popup

                # An actual password-field commit retires the method and
                # candidate. Even its fixture secret's byte count is hidden.
                for kind, purpose, hint in (("password", 8, 0), ("hidden", 0, 64),
                                            ("data", 0, 128), ("pin", 9, 0)):
                    app.send("sensitive-" + kind)
                    def sensitive_state():
                        result = state()
                        field = result["focused"]
                        return result if field and field["content_purpose"] == purpose and field["content_hint"] == hint else None
                    secret = wait_for(sensitive_state, "sensitive " + kind + " metadata not observed")
                    assert secret["focused"]["surrounding_bytes"] == 0
                    assert not secret["input_method"]["active"] and not any(p["visible"] for p in secret["popups"])
                    app.send("enable")
                    wait_for(lambda: committed(5, first_rect) and state()["input_method"]["active"],
                             "normal text activation did not recover")

                # A real focus change must not leak the old field's
                # surrounding length or candidate state to the next client.
                other = Peer(root, env, clients, "other", "rediwm.native-ime-other", "plain")
                other_id = focus("rediwm.native-ime-other")
                def other_state():
                    result = state()
                    field = result["focused"]
                    return result if field and field["window_id"] == other_id and not field["enabled"] else None
                inactive = wait_for(other_state, "readback did not follow focus")
                assert not inactive["input_method"]["active"] and inactive["focused"]["surrounding_bytes"] == 0
                assert not any(p["visible"] for p in inactive["popups"])
                focus("rediwm.native-ime-fixture")
                wait_for(lambda: committed(5, first_rect) and state()["input_method"]["active"],
                         "refocus failed to publish real enabled field")
                # Explicit disable, not merely an idle client. A later
                # enable must use actual new committed state.
                app.send("disable")
                def disabled():
                    result = state()
                    return result if result["focused"] and not result["focused"]["enabled"] and not result["input_method"]["active"] else None
                inactive = wait_for(disabled, "explicit text-input disable not observed")
                assert inactive["focused"]["features"] == 0 and inactive["focused"]["surrounding_bytes"] == 0
                assert not inactive["focused"]["pending"], inactive
                assert not any(p["visible"] for p in inactive["popups"])
                app.send("enable")
                wait_for(lambda: committed(5, first_rect) and state()["input_method"]["active"],
                         "explicit enable did not recover")

                # The shell owns a real field token. Click the actual
                # taskbar widget on the private interposed seat, not a
                # fabricated state or absolute hardcoded screen position.
                start = wait_for(lambda: next((w for w in ipc.get_widget_tree("taskbar")["widgets"]
                                               if w["path"] == "taskbar/start"), None), "start widget missing")
                box = start["global_box"]
                proc.inject_input("p", box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                proc.inject_input("b", 272, 1)
                proc.inject_input("b", 272, 0)
                shell = wait_for(lambda: state()["shell_field"] == "start_menu" and state(),
                                 "actual start-menu IME token missing", timeout=5)
                assert shell["input_method"]["active"] and shell["focused"] is None
                ipc.action("close_panel", {"panel": "start_menu"})
                focus("rediwm.native-ime-fixture")
                wait_for(lambda: committed(5, first_rect) and state()["input_method"]["active"],
                         "shell field did not release to app")
                assert state()["shell_field"] is None
                stop_process(ime.process)
                gone = wait_for(lambda: not state()["input_method"]["connected"] and state(),
                                "IME disconnect did not retire state")
                assert gone["focused"]["pending"] and gone["input_method"]["popup_count"] == 0
                assert gone["popups"] == []
                print("PASS: real native direct text-input state, method/grab, committed caret, actual popup geometry, password/hidden/data/PIN redaction, disable/re-enable, shell field, focus and disconnect")
        finally:
            for client in reversed(clients):
                if client.poll() is None:
                    stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    main()
