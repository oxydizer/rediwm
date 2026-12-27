#!/usr/bin/env python3
"""Shared Python IPC client and test fixture helpers for rediwm.

Supports typed JSON request envelopes with request IDs, state queries,
deterministic wait barriers (WaitFor, WaitForFrame), inspection tools,
and lifecycle management.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import socket
import subprocess
import time
from typing import Any, Dict, List, Optional, Tuple, Union

ROOT = Path(__file__).resolve().parents[1]


# The compositor requires GLES2 (docs/plans/scene-graph.md). On a machine with
# several GPUs EGL needs to be pointed at one render node.
if "WLR_RENDER_DRM_DEVICE" not in os.environ and os.path.exists("/dev/dri/renderD128"):
    os.environ["WLR_RENDER_DRM_DEVICE"] = "/dev/dri/renderD128"

# Synthetic input, screenshots and pixel reads are off unless [ipc] automation
# is set. Tests drive the compositor through them, so every compositor started
# from a process that imports this module inherits the switch.
os.environ.setdefault("REDIWM_IPC_AUTOMATION", "1")
# The desktop's built-in Home and Trash icons would sit in every pixel check.
os.environ.setdefault("REDIWM_DESKTOP_BUILTINS", "0")


class IPCError(Exception):
    """Raised when the compositor returns an Err or error payload."""
    pass


def settings_process(compositor_pid: int) -> Optional[int]:
    """The rediwm-settings that compositor started, while it runs."""
    for entry in Path("/proc").iterdir():
        try:
            stat = (entry / "stat").read_text() if entry.name.isdigit() else ""
        except OSError:
            continue
        if "(rediwm-settings)" in stat:
            state, parent = stat.rsplit(")", 1)[1].split()[:2]
            if int(parent) == compositor_pid and state != "Z":
                return int(entry.name)
    return None


class IPCClient:
    """Synchronous IPC client for rediwm."""

    def __init__(self, socket_path: Optional[Union[str, Path]] = None, timeout: float = 10.0):
        self.socket_path: Optional[Path] = Path(socket_path) if socket_path else None
        self.timeout = timeout
        self.sock: Optional[socket.socket] = None
        self.reader = None
        self._request_id: int = 0

    def connect(self, socket_path: Optional[Union[str, Path]] = None, timeout: Optional[float] = None) -> IPCClient:
        if socket_path:
            self.socket_path = Path(socket_path)
        if timeout is not None:
            self.timeout = timeout

        if self.socket_path and self.socket_path.is_dir():
            search_dir = self.socket_path
            self.socket_path = None
        elif not self.socket_path:
            runtime_dir = os.environ.get("XDG_RUNTIME_DIR")
            search_dir = Path(runtime_dir) if runtime_dir else Path("/tmp")
        else:
            search_dir = None

        if search_dir:
            deadline = time.monotonic() + self.timeout
            found = None
            while time.monotonic() < deadline:
                socks = list(search_dir.glob("rediwm-*.sock"))
                if socks:
                    found = socks[0]
                    break
                time.sleep(0.05)
            if not found:
                raise FileNotFoundError(f"No rediwm-*.sock found in {search_dir}")
            self.socket_path = found

        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(str(self.socket_path))
        self.reader = self.sock.makefile("r", encoding="utf-8")
        return self

    def close(self):
        if self.reader:
            try:
                self.reader.close()
            except Exception:
                pass
            self.reader = None
        if self.sock:
            try:
                self.sock.close()
            except Exception:
                pass
            self.sock = None

    def __enter__(self) -> IPCClient:
        if not self.sock:
            self.connect()
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def _next_id(self) -> int:
        self._request_id += 1
        return self._request_id

    def send_raw(self, line: str, timeout: Optional[float] = None) -> Dict[str, Any]:
        """Send raw JSON line and read a single response line."""
        assert self.sock is not None, "Not connected"
        if not line.endswith("\n"):
            line += "\n"
        old_timeout = self.sock.gettimeout()
        if timeout is not None:
            self.sock.settimeout(timeout)
        try:
            self.sock.sendall(line.encode("utf-8"))
            resp_line = self.reader.readline()
            if not resp_line:
                raise EOFError("Compositor closed IPC connection")
            return json.loads(resp_line)
        finally:
            if timeout is not None:
                self.sock.settimeout(old_timeout)

    def request(
        self,
        query: Optional[str] = None,
        action: Optional[str] = None,
        params: Optional[Dict[str, Any]] = None,
        raw_cmd: Optional[Dict[str, Any]] = None,
        timeout: Optional[float] = None,
    ) -> Any:
        """Send a v1 command and return the unwrapped 'Ok' payload."""
        if raw_cmd is not None:
            payload = raw_cmd
        else:
            if (query is None) == (action is None):
                raise ValueError("Specify exactly one query or action")
            payload = {"version": 1, "id": self._next_id(), "command": query or action}
            if params is not None:
                payload["params"] = params

        line = json.dumps(payload)
        resp = self.send_raw(line, timeout=timeout)

        if "Err" in resp:
            raise IPCError(resp["Err"])
        if "error" in resp:
            raise IPCError(resp["error"])
        if "Ok" not in resp:
            raise IPCError(f"Malformed response missing Ok/Err: {resp}")

        ok_val = resp["Ok"]
        # Unwrap single-key dicts (e.g. {"Windows": [...]}) if matching query/action
        if isinstance(ok_val, dict) and len(ok_val) == 1:
            key = next(iter(ok_val.keys()))
            return ok_val[key]
        return ok_val

    def query(self, name: str, params: Optional[Dict[str, Any]] = None, timeout: Optional[float] = None) -> Any:
        return self.request(query=name, params=params, timeout=timeout)

    def action(self, name: str, params: Optional[Dict[str, Any]] = None, timeout: Optional[float] = None) -> Any:
        result = self.request(action=name, params=params, timeout=timeout)
        if name == "open_control_center":
            # It starts a program: the command returns before there is a window.
            # Not its opening animation, which a test may have stopped.
            self.wait_for("control_center_opened", timeout_ms=15000)
            self._wait_settings("settings drawn", lambda: self.settings_tree()["settled"], 10000)
        if name == "close_panel" and params == {"panel": "control_center"}:
            self.wait_for("control_center_closed", timeout_ms=10000)
        return result

    # --- Convenience Query Methods ---

    def get_version(self) -> str:
        return self.query("version")

    def get_capabilities(self) -> List[str]:
        return self.query("capabilities")

    def describe(self) -> Dict[str, Any]:
        return self.query('describe_ipc')

    def get_state(self) -> Dict[str, Any]:
        return self.query('get_state')

    def get_windows(self) -> List[Dict[str, Any]]:
        res = self.query("windows")
        return res if isinstance(res, list) else []

    def get_outputs(self) -> List[Dict[str, Any]]:
        res = self.query("outputs")
        return res if isinstance(res, list) else []

    def get_focused_window(self) -> Optional[Dict[str, Any]]:
        return self.query("focused_window")

    def get_workspaces(self) -> List[Dict[str, Any]]:
        res = self.query("workspaces")
        return res if isinstance(res, list) else []

    def get_window_debug(self, window_id: int) -> Dict[str, Any]:
        return self.query('get_window_debug', {"id": window_id})

    def get_shell_state(self, output: Optional[str] = None) -> Dict[str, Any]:
        params = {"output": output} if output else None
        state = self.query('get_shell_state', params)
        if isinstance(state.get("control_center"), dict):
            try:
                state["control_center"]["category"] = self.settings_tree()["page"]
            except (IPCError, OSError):
                pass
        return state

    def get_input_state(self) -> Dict[str, Any]:
        return self.query('get_input_state')

    def hit_test(self, x: int, y: int, output: Optional[str] = None) -> Dict[str, Any]:
        params: Dict[str, Any] = {"x": x, "y": y}
        if output:
            params["output"] = output
        return self.query("hit_test", params)

    def get_scene_tree(self, max_depth: Optional[int] = None) -> Dict[str, Any]:
        params = {"max_depth": max_depth} if max_depth is not None else None
        return self.query('get_scene_tree', params)

    def get_layer_surfaces(self) -> List[Dict[str, Any]]:
        res = self.query('get_layer_surfaces')
        if isinstance(res, dict) and "surfaces" in res:
            return res["surfaces"]
        return res if isinstance(res, list) else []

    # --- Settings ---
    #
    # rediwm-settings is a client of its own. Suites address it as the
    # "control_center" panel all the same: its widgets come from the window's
    # own read-only socket, moved to where the compositor shows it.

    def settings_tree(self) -> Dict[str, Any]:
        assert self.socket_path is not None
        name = "settings." + self.socket_path.name
        path = self.socket_path.with_name(name)
        state = self.query("get_shell_state").get("control_center")
        if not state:
            raise IPCError("PanelNotOpen")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(self.timeout)
            try:
                sock.connect(str(path))
                sock.sendall(b"inspect\n")
                data = b"".join(iter(lambda: sock.recv(1 << 20), b""))
            except (ConnectionError, FileNotFoundError) as exc:
                raise IPCError("PanelNotOpen") from exc
        if not data:
            raise IPCError("PanelNotOpen")
        tree = json.loads(data)
        shown = state["box"]
        # Panorama squeezes a window sideways only.
        zoom_x, zoom_y = shown["width"] / tree["width"], shown["height"] / tree["height"]
        for node in tree["widgets"]:
            box = node["box"]
            node["global_box"] = {
                "x": round(shown["x"] + box["x"] * zoom_x), "y": round(shown["y"] + box["y"] * zoom_y),
                "width": round(box["width"] * zoom_x), "height": round(box["height"] * zoom_y)}
        tree["is_settled"] = tree["settled"] and state["is_settled"]
        return tree

    def _settings_node(self, path: str) -> Dict[str, Any]:
        name = path.split("/", 1)[1]
        nodes = self.settings_tree()["widgets"]
        for key, wanted in (("path", path), ("name", name), ("label", name), ("semantic_id", name)):
            for node in nodes:
                if node.get(key) == wanted:
                    return node
        raise IPCError("NotFound")

    def _settings_point(self, path: str, at: Any) -> Dict[str, Any]:
        node = self._settings_node(path)
        if not node.get("visible"):
            raise IPCError("NotVisible")
        if node.get("is_disabled"):
            raise IPCError("Disabled")
        fx, fy = 0.5, 0.5
        if isinstance(at, dict):
            fx, fy = at.get("x", 0.5), at.get("y", 0.5)
        elif isinstance(at, (list, tuple)):
            fx, fy = at
        elif at is not None:
            fx = at
        box = node["global_box"]
        x, y = round(box["x"] + box["width"] * fx), round(box["y"] + box["height"] * fy)
        for output in self.get_outputs():
            left, top = x - output["x"], y - output["y"]
            if output["enabled"] and 0 <= left < output["logical_width"] and 0 <= top < output["logical_height"]:
                self.move_cursor(left, top, output["name"])
                break
        else:
            raise IPCError("InvalidCoordinates: out of bounds")
        return {"x": x, "y": y, "point": {"x": x, "y": y}}

    def _wait_settings(self, what: str, ready: Any, timeout_ms: int) -> Dict[str, Any]:
        start = time.monotonic()
        while True:
            try:
                if ready():
                    return {"condition": what, "elapsed_ms": round((time.monotonic() - start) * 1000)}
            except IPCError as exc:
                # A preview or a lock can close it for a moment.
                if str(exc) not in ("PanelNotOpen", "NotFound"):
                    raise
            if time.monotonic() - start > timeout_ms / 1000:
                raise TimeoutError(f"Wait condition '{what}' timed out after {timeout_ms}ms")
            time.sleep(.02)

    def _settings_settled(self) -> bool:
        """Settled twice, a moment apart: input sent just before may still be
        on its way to the window, and its answer on the way back."""
        for pause in (.06, 0):
            if not self.settings_tree()["is_settled"]:
                return False
            time.sleep(pause)
        return True

    def get_widget_tree(self, panel: str) -> Dict[str, Any]:
        if panel == "control_center":
            return self.settings_tree()
        return self.query('get_widget_tree', {"panel": panel})

    def get_client_tree(
        self,
        window_id: int,
        entry_offset: Optional[int] = None,
        entry_count: Optional[int] = None,
        timeout_ms: Optional[int] = None,
    ) -> Dict[str, Any]:
        """A window's client-published UI snapshot (needs [ipc] automation).

        Raises IPCError with 'ClientInspectionUnavailable' when the window's
        application publishes no inspection, and TimeoutError when the
        application does not answer within timeout_ms.
        """
        params: Dict[str, Any] = {"id": window_id}
        if entry_offset is not None:
            params["entry_offset"] = entry_offset
        if entry_count is not None:
            params["entry_count"] = entry_count
        if timeout_ms is not None:
            params["timeout_ms"] = timeout_ms
        sock_timeout = ((timeout_ms or 2000) / 1000.0) + 5.0
        return self.query("get_client_tree", params, timeout=sock_timeout)

    def list_panels(self) -> Dict[str, Any]:
        result = self.query("list_panels")
        result["panels"].append({"name": "control_center", "open": bool(self.get_shell_state().get("control_center"))})
        return result

    def get_config(self) -> Dict[str, Any]:
        return self.query('get_config_status')

    def get_runtime(self) -> Dict[str, Any]:
        return self.query('get_runtime_info')

    def require_renderer(self, requested=None):
        requested = requested or os.environ.get("REDIWM_TEST_RENDERER")
        if requested:
            active = self.get_runtime()["renderer"]
            assert active == requested, f"requested {requested} but compositor uses {active}"

    def get_perf(self) -> Dict[str, Any]:
        return self.query('get_performance_stats')

    def reset_perf(self) -> Any:
        return self.action('reset_performance_stats')

    def get_night_light(self) -> Dict[str, Any]:
        return self.query("get_night_light")

    def set_night_light_clock(self, unix_seconds: Optional[int] = None) -> Any:
        return self.action("set_night_light_clock", {"unix_seconds": unix_seconds})

    # --- Wait Barriers ---

    def wait_for(
        self,
        condition: Union[str, Dict[str, Any]],
        timeout_ms: int = 5000,
        window_id: Optional[int] = None,
        app_id: Optional[str] = None,
        title: Optional[str] = None,
        output: Optional[str] = None,
        path: Optional[str] = None,
        field: Optional[str] = None,
        equals: Any = None,
        panel: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Wait for a compositor condition.

        Raises TimeoutError if the condition was not met within timeout_ms.
        """
        cond_val: Any = condition
        if isinstance(condition, str):
            if condition == "window_mapped":
                cond_dict: Dict[str, Any] = {}
                if window_id is not None:
                    cond_dict["id"] = window_id
                if app_id is not None:
                    cond_dict["app_id"] = app_id
                if title is not None:
                    cond_dict["title"] = title
                cond_val = {"window_mapped": cond_dict}
            elif condition == "window_closed":
                assert window_id is not None, "window_closed requires window_id"
                cond_val = {"window_closed": {"id": window_id}}
            elif condition == "window_focused":
                cond_val = {"window_focused": {"id": window_id} if window_id else {}}
            elif condition == "window_geometry_settled":
                assert window_id is not None, "window_geometry_settled requires window_id"
                cond_val = {"window_geometry_settled": {"id": window_id}}
            elif condition == "output_frame":
                cond_val = {"output_frame": {"output": output} if output else {}}
            elif condition == "widget_present":
                assert path is not None, "widget_present requires path"
                cond_val = {"widget_present": {"path": path}}
            elif condition == "widget_absent":
                assert path is not None, "widget_absent requires path"
                cond_val = {"widget_absent": {"path": path}}
            elif condition == "widget_state":
                assert path is not None and field is not None, "widget_state requires path and field"
                cond_val = {"widget_state": {"path": path, "field": field, "equals": equals}}
            elif condition == "panel_settled":
                assert panel is not None, "panel_settled requires panel"
                cond_val = {"panel_settled": {"panel": panel}}
            else:
                cond_val = condition

        params: Dict[str, Any] = {
            "condition": cond_val,
            "timeout_ms": timeout_ms,
        }
        # socket read timeout should allow compositor timeout + 2s buffer
        sock_timeout = (timeout_ms / 1000.0) + 2.0
        res = self.action("wait_for", params, timeout=sock_timeout)
        if isinstance(res, dict) and res.get("timed_out"):
            elapsed = res.get("elapsed_ms", timeout_ms)
            raise TimeoutError(f"Wait condition '{condition}' timed out after {elapsed}ms")
        return res

    def wait_for_widget_present(self, path: str, timeout_ms: int = 5000) -> Dict[str, Any]:
        if path.startswith("control_center/"):
            return self._wait_settings(path, lambda: self._settings_node(path), timeout_ms)
        return self.wait_for("widget_present", timeout_ms=timeout_ms, path=path)

    def wait_for_widget_absent(self, path: str, timeout_ms: int = 5000) -> Dict[str, Any]:
        if path == "control_center":
            return self.wait_for("control_center_closed", timeout_ms=timeout_ms)
        if path.startswith("control_center/"):
            def absent() -> bool:
                try:
                    self._settings_node(path)
                    return False
                except IPCError:
                    return True
            return self._wait_settings(f"no {path}", absent, timeout_ms)
        return self.wait_for("widget_absent", timeout_ms=timeout_ms, path=path)

    def wait_for_widget_state(self, path: str, field: str, equals: Any, timeout_ms: int = 5000) -> Dict[str, Any]:
        if path.startswith("control_center/"):
            return self._wait_settings(f"{path} {field}", lambda: self._settings_node(path).get(field) == equals, timeout_ms)
        return self.wait_for("widget_state", timeout_ms=timeout_ms, path=path, field=field, equals=equals)

    def wait_for_panel_settled(self, panel: str, timeout_ms: int = 5000) -> Dict[str, Any]:
        if panel == "control_center":
            # A cold start loads fonts and themes before the first frame.
            return self._wait_settings("settings settled", self._settings_settled, max(timeout_ms, 10000))
        return self.wait_for("panel_settled", timeout_ms=timeout_ms, panel=panel)

    def wait_for_frame(self, timeout_ms: int = 5000, output: Optional[str] = None) -> Dict[str, Any]:
        """Wait for the next composited frame barrier."""
        params: Dict[str, Any] = {"timeout_ms": timeout_ms}
        if output:
            params["output"] = output
        sock_timeout = (timeout_ms / 1000.0) + 2.0
        res = self.action("wait_for_frame", params, timeout=sock_timeout)
        if isinstance(res, dict) and res.get("timed_out"):
            elapsed = res.get("elapsed_ms", timeout_ms)
            raise TimeoutError(f"Wait for frame timed out after {elapsed}ms")
        return res

    # --- Input Actions ---

    def move_cursor(self, x: int, y: int, output: Optional[str] = None) -> Any:
        params: Dict[str, Any] = {"x": x, "y": y}
        if output:
            params["output"] = output
        return self.action("move_cursor", params)

    def move_cursor_relative(self, dx: int, dy: int) -> Any:
        return self.action("move_cursor_relative", {"dx": dx, "dy": dy})

    def pointer_button(self, button: int, pressed: bool) -> Any:
        return self.action("pointer_button", {"button": button, "pressed": pressed})

    def click(self, button: int = 0x110) -> Any:
        return self.action("click", {"button": button})

    def click_at(self, x: int, y: int, button: int = 0x110, output: Optional[str] = None) -> Any:
        self.move_cursor(x, y, output)
        return self.click(button)

    def click_widget(
        self,
        path: str,
        button: Optional[int] = None,
        at: Optional[Union[float, List[float], Tuple[float, float], Dict[str, float]]] = None,
    ) -> Dict[str, Any]:
        if path.startswith("control_center/"):
            point = self._settings_point(path, at)
            self.click(button if button is not None else 0x110)
            return point
        params: Dict[str, Any] = {"path": path}
        if button is not None:
            params["button"] = button
        if at is not None:
            params["at"] = at
        return self.action("click_widget", params)

    def hover_widget(
        self,
        path: str,
        at: Optional[Union[float, List[float], Tuple[float, float], Dict[str, float]]] = None,
    ) -> Dict[str, Any]:
        if path.startswith("control_center/"):
            return self._settings_point(path, at)
        params: Dict[str, Any] = {"path": path}
        if at is not None:
            params["at"] = at
        return self.action("hover_widget", params)

    def scroll(self, dx: float, dy: float) -> Any:
        return self.action("scroll", {"dx": dx, "dy": dy})

    def key(self, keycode: int, pressed: bool) -> Any:
        return self.action("key", {"keycode": keycode, "pressed": pressed})

    def key_press(self, key: str) -> Any:
        return self.action("key_press", {"key": key})

    def key_down_up(self, keycode: int) -> None:
        self.key(keycode, True)
        self.key(keycode, False)

    def type_text(self, text: str) -> Any:
        return self.action("type_text", {"text": text})

    def drag(self, from_x: int, from_y: int, to_x: int, to_y: int, button: int = 0x110, output: Optional[str] = None) -> Any:
        params: Dict[str, Any] = {
            "from_x": from_x, "from_y": from_y,
            "to_x": to_x, "to_y": to_y,
            "button": button,
        }
        if output:
            params["output"] = output
        return self.action("drag", params)

    # --- Window & Panel Actions ---

    def maximize(self, window_id: int) -> Any:
        return self.action('maximize_window', {"id": window_id})

    def minimize(self, window_id: int) -> Any:
        return self.action('minimize_window', {"id": window_id})

    def restore(self, window_id: int) -> Any:
        return self.action('restore_window', {"id": window_id})

    def fullscreen(self, window_id: int, output: Optional[str] = None) -> Any:
        params: Dict[str, Any] = {"id": window_id}
        if output:
            params["output"] = output
        return self.action('fullscreen_window', params)

    def set_zoom(self, window_id: int, percent: int) -> Any:
        return self.action("set_window_zoom", {"id": window_id, "percent": percent})

    def focus_window(self, window_id: int) -> Any:
        return self.action("focus_window", {"id": window_id})

    def close_window(self, window_id: Optional[int] = None) -> Any:
        params = {"id": window_id} if window_id is not None else None
        return self.action("close_window", params)

    def open_start_menu(self) -> Any:
        return self.action("open_start_menu")

    def open_control_center(self) -> Any:
        return self.action("open_control_center")

    def open_power_menu(self) -> Any:
        return self.action("open_power_menu")

    def close_panel(self, panel: str) -> Any:
        return self.action("close_panel", {"panel": panel})

    def reload_config(self) -> Any:
        return self.action('reload_config')

    def launch(self, desktop_id: str) -> Any:
        return self.action('launch_app', {"desktop_id": desktop_id})

    # --- Captures & Buffers ---

    def screenshot(
        self,
        path: Optional[str] = None,
        output: Optional[str] = None,
        window_id: Optional[int] = None,
        mode: Optional[str] = None,
        include_cursor: bool = False,
        crop: Optional[Dict[str, int]] = None,
        crop_space: Optional[str] = None,
    ) -> Dict[str, Any]:
        params: Dict[str, Any] = {}
        if path:
            params["path"] = path
        if output:
            params["output"] = output
        if window_id is not None:
            params["window_id"] = window_id
        if mode:
            params["mode"] = mode
        if include_cursor:
            params["include_cursor"] = True
        if crop:
            params["crop"] = crop
        if crop_space:
            params["crop_space"] = crop_space
        return self.action("screenshot", params)

    def dump_buffer(self, target: str, window_id: Optional[int] = None, output: Optional[str] = None) -> Dict[str, Any]:
        params: Dict[str, Any] = {"target": target}
        if window_id is not None:
            params["window_id"] = window_id
        if output:
            params["output"] = output
        return self.action("dump_buffer", params)

    def sample_pixels(self, x: int, y: int, width: int = 1, height: int = 1, output: Optional[str] = None) -> Dict[str, Any]:
        params: Dict[str, Any] = {"x": x, "y": y, "width": width, "height": height}
        if output:
            params["output"] = output
        return self.action("sample_pixels", params)

    def get_notifications(self) -> Dict[str, Any]:
        return self.query("get_notifications")

    def dismiss_notification(self, notification_id: int) -> Any:
        return self.action("dismiss_notification", {"id": notification_id})

    def invoke_notification_action(self, notification_id: int, action_key: str = "default") -> Any:
        return self.action("invoke_notification_action", {"id": notification_id, "action_key": action_key})

    def set_dnd(self, enabled: bool) -> Any:
        return self.action("set_dnd", {"enabled": enabled})

    def clear_notifications(self, which: str = "all") -> Any:
        return self.action("clear_notifications", {"which": which})



def isolated_env(tmp):
    return {
        "HOME": str(tmp),
        "XDG_CONFIG_HOME": str(tmp / "config"),
        "XDG_DATA_HOME": str(tmp / "data"),
        "XDG_CACHE_HOME": str(tmp / "cache"),
        "XDG_STATE_HOME": str(tmp / "state"),
        "DBUS_SESSION_BUS_ADDRESS": "",
        "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/nonexistent-rediwm-test-system-bus",
        "PULSE_SERVER": "unix:/nonexistent-rediwm-test-audio",
        "REDIWM_TEST_NO_AUDIO": "1",
    }


def spawn_compositor(
    tmp_dir: Path,
    scale: str = "1",
    outputs: str = "1",
    config_content: str = "",
    renderer: Optional[str] = None,
    env_extra: Optional[Dict[str, str]] = None,
    binary: Optional[Union[str, Path]] = None,
    *, audio: bool = False,
) -> Tuple[subprocess.Popen, Any]:
    """Spawn a headless rediwm compositor instance (`binary` defaults to zig-out/bin/rediwm)."""
    env = dict(
        os.environ,
        XDG_RUNTIME_DIR=str(tmp_dir),
        WLR_BACKENDS="headless",
        WLR_HEADLESS_OUTPUTS=str(outputs),
        WLR_RENDERER=renderer or os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
        REDIWM_SCALE=str(scale),
        # Opening the power menu queries CanPowerOff/CanReboot/CanSuspend
        # (session/power.zig's Manager.probeCapabilities()). Without this,
        # a test compositor would reach *this machine's* real system bus and
        # logind, making test behavior depend on real host policy — exactly
        # what plan-power-session.md's tests are required to never do.
        # A test that wants a real (private, mocked) logind, like
        # tests/power.py, overrides this via env_extra below.
        DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
        REDIWM_IPC_AUTOMATION="1",
        REDIWM_DESKTOP_BUILTINS="0",
        # Autosaved layouts and remembered window sizes stay out of the
        # host's state (the autosave restore would also move test windows).
        XDG_STATE_HOME=str(tmp_dir / "state"),
    )
    # An explicitly empty value exercises compositor config precedence.
    if renderer == "":
        env.pop("WLR_RENDERER", None)
    config_path = tmp_dir / "rediwm-config.toml"
    config_path.write_text(config_content)
    env["REDIWM_CONFIG"] = str(config_path)
    env.pop("WAYLAND_DISPLAY", None)
    env.pop("REDIWM_SOCKET", None)
    if env_extra:
        env.update(env_extra)
    # The default fixture never measures a sound server. Audio tests opt
    # in explicitly, including the intentional unavailable/recovery tests.
    if audio:
        env.pop("REDIWM_TEST_NO_AUDIO", None)
    else:
        env["REDIWM_TEST_NO_AUDIO"] = "1"

    # REDIWM_TEST_LOG_DIR keeps every compositor log (the temporary directory is
    # removed when a test passes), e.g. for the `-Ddamage-audit` build.
    keep = os.environ.get("REDIWM_TEST_LOG_DIR")
    # Some catalog fixtures hide system desktop entries with XDG_DATA_DIRS.
    # Keep the host's Vulkan ICD directories discoverable independently.
    if (env.get("WLR_RENDERER") in ("vulkan", "owned-vulkan") and env_extra and "XDG_DATA_DIRS" in env_extra
            and not any(env.get(key) for key in ("VK_DRIVER_FILES", "VK_ICD_FILENAMES", "VK_ADD_DRIVER_FILES"))):
        directories = (Path(base) / "vulkan/icd.d" for base in
                       os.environ.get("XDG_DATA_DIRS", "/usr/local/share:/usr/share").split(":") if base)
        extra_drivers = os.pathsep.join(str(path) for path in directories if path.is_dir())
        if extra_drivers:
            env["VK_ADD_DRIVER_FILES"] = extra_drivers
    log_path = Path(keep) / f"compositor-{os.getpid()}-{time.monotonic_ns()}.log" if keep else tmp_dir / "compositor.log"
    log_file = log_path.open("w")
    backend = os.environ.get("REDIWM_TEST_BACKEND", "classic")
    if backend == "clint":
        from native_scene.ipc_suite import spawn
        try:
            return spawn(tmp_dir, env, log_file, scale=str(scale), outputs=str(outputs),
                         renderer=env.get("WLR_RENDERER"), binary=binary,
                         session_bus=(env_extra or {}).get("DBUS_SESSION_BUS_ADDRESS")), log_file
        except BaseException:
            log_file.close()
            raise
    if backend != "classic":
        log_file.close()
        raise ValueError(f"unknown test backend: {backend}")
    proc = subprocess.Popen(
        [str(binary or ROOT / "zig-out/bin/rediwm")],
        env=env,
        stdout=log_file,
        stderr=log_file,
    )
    return proc, log_file


def stop_process(process: subprocess.Popen) -> None:
    """Terminate and clean up compositor process."""
    process.terminate()
    try:
        process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()
