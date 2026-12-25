"""High-level UI automation test driver for RediWM integration tests.

Provides helper methods for finding widgets, clicking, hovering, and waiting
deterministically for widget state changes and panel settlement barriers.

The `client_*` methods at the bottom are the strict semantic helpers for
application windows (issue #338): targets are resolved by identity inside a
named window through the client inspection snapshot, geometry is fresh at
every interaction, ambiguity and obstruction are errors (never first-match,
never a coordinate fallback), and input goes through the real compositor
pointer path. The earlier methods drive compositor panels and keep their
documented lenient behavior for the existing shell suites.
"""
import time
from typing import Any, Callable, Dict, List, Optional, Tuple, Union
from ipc_client import IPCClient, IPCError


class UIDriver:
    def __init__(self, ipc: IPCClient):
        self.ipc = ipc

    def widgets(self, panel: str = "control_center") -> List[Dict[str, Any]]:
        """Return the list of widgets in the given panel."""
        try:
            res = self.ipc.get_widget_tree(panel)
            return res.get("widgets", [])
        except Exception:
            return []

    def panel_target(self, panel: str, identity: str) -> Dict[str, Any]:
        """Resolve one enabled, unclipped shell widget by exact path or semantic ID.

        Unlike find(), this never matches labels, chooses the first of
        several nodes, or reuses a previously observed coordinate.
        """
        where = f"panel {panel!r}, target {identity!r}"
        try:
            nodes = self.ipc.get_widget_tree(panel)["widgets"]
        except IPCError as exc:
            raise PanelTargetError(f"{where}: could not inspect widget tree: {exc}") from exc
        matches = [
            node for node in nodes
            if identity in (node.get("path"), node.get("semantic_id"))
        ]
        if not matches:
            raise PanelTargetError(f"{where}: not found by path or semantic ID")
        if len(matches) != 1:
            raise PanelTargetError(f"{where}: ambiguous ({len(matches)} matches)")
        node = matches[0]
        path = node.get("path")
        if not path or sum(other.get("path") == path for other in nodes) != 1:
            raise PanelTargetError(f"{where}: widget has no unique IPC path ({path!r})")
        if not node.get("visible") or node.get("clipped"):
            raise PanelTargetError(f"{where}: widget is hidden or clipped")
        if node.get("is_disabled"):
            raise PanelTargetError(f"{where}: widget is disabled")
        box = node.get("global_box") or {}
        if box.get("width", 0) <= 0 or box.get("height", 0) <= 0:
            raise PanelTargetError(f"{where}: widget has no positive global bounds")
        return node

    def panel_click(self, panel: str, identity: str, **kwargs: Any) -> Dict[str, Any]:
        """Send a real pointer click to a freshly resolved shell widget."""
        path = self.panel_target(panel, identity)["path"]
        try:
            return self.ipc.click_widget(path=path, **kwargs)
        except IPCError as exc:
            raise PanelTargetError(f"panel {panel!r}, target {identity!r}: click failed: {exc}") from exc

    def panel_hover(self, panel: str, identity: str, **kwargs: Any) -> Dict[str, Any]:
        """Move the pointer to a freshly resolved shell widget."""
        path = self.panel_target(panel, identity)["path"]
        try:
            return self.ipc.hover_widget(path=path, **kwargs)
        except IPCError as exc:
            raise PanelTargetError(f"panel {panel!r}, target {identity!r}: hover failed: {exc}") from exc

    def scroll_into_view(self, name: str, panel: str = "control_center", attempts: int = 60) -> Dict[str, Any]:
        """Scroll the panel's content until the widget named `name` is fully
        visible, and return it with its new box."""
        # The wheel direction depends on scroll settings, so learn it: flip
        # whenever a step moves the widget away from the viewport. A step that
        # carries the widget across the viewport top is too coarse for a tall
        # widget (the visible window is only viewport minus widget height), so
        # halve it instead; otherwise the loop bounces over the window forever.
        step = -130
        last_distance = None
        last_below = None
        for _ in range(attempts):
            tree = self.widgets(panel)
            widget = next(w for w in tree if w["name"] == name)
            if widget["visible"] and not widget["clipped"]:
                if panel == "control_center":
                    # Its scrolling glides in another process: where the
                    # widget stops is what counts.
                    self.wait_settled(panel)
                    widget = next(w for w in self.widgets(panel) if w["name"] == name)
                    if not widget["visible"] or widget["clipped"]:
                        continue
                return widget
            ancestors = []
            ancestor = widget["parent_index"]
            while ancestor is not None:
                parent = tree[ancestor]
                if parent["role"] == "scroll_container":
                    ancestors.append(parent)
                ancestor = parent["parent_index"]
            if not ancestors:
                raise AssertionError(f"{name} has no scroll viewport")
            # Reveal a nested list in the outer viewport before scrolling it.
            bounds = widget["box"]
            viewport = next((parent for parent in reversed(ancestors)
                             if bounds["y"] < parent["box"]["y"]
                             or bounds["y"] + bounds["height"] > parent["box"]["y"] + parent["box"]["height"]),
                            ancestors[0])
            below = widget["box"]["y"] > viewport["box"]["y"]
            distance = abs(widget["box"]["y"] - viewport["box"]["y"])
            if last_distance is not None:
                if below != last_below:
                    step = (1 if step > 0 else -1) * max(10, abs(step) // 2)
                elif distance >= last_distance:
                    step = -step
            last_distance = distance
            last_below = below
            area = viewport["global_box"]
            # The viewport center may be over a nested scroll container
            # (Appearance's wallpaper strip). Its trailing gutter belongs
            # to this container, so the wheel reaches the intended scroll.
            self.ipc.move_cursor(area["x"] + area["width"] - 8, area["y"] + area["height"] // 2)
            self.ipc.scroll(0, step if below else -step)
            time.sleep(.3)
        raise AssertionError(f"could not scroll {name} into view")

    def open_disclosure(self, name: str) -> None:
        """Open a Settings disclosure if its body is still collapsed."""
        self.wait_settled("control_center")
        tree = self.widgets()
        header = next(w for w in tree if w["name"] == name and w["role"] == "button")
        if sum(w["parent_index"] == header["parent_index"] for w in tree) == 1:
            self.click(self.scroll_into_view(name))
            self.wait_settled("control_center")

    def find(
        self,
        target: str,
        panel: Optional[str] = None,
        role: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Find a widget by path, label, name, or semantic_id.

        If panel is not specified and target has no slash, queries open panels
        from list_panels and searches each one.
        Raises LookupError if the widget is not found.
        """
        candidate_panels: List[str] = []
        if panel is not None:
            candidate_panels = [panel]
        elif "/" in target:
            prefix, _ = target.split("/", 1)
            candidate_panels = [prefix]
        else:
            try:
                panels_res = self.ipc.list_panels()
                plist = panels_res.get("panels", panels_res) if isinstance(panels_res, dict) else panels_res
                candidate_panels = [p["name"] for p in plist if isinstance(p, dict) and p.get("open", False)]
            except Exception:
                candidate_panels = ["control_center", "start_menu", "power_menu"]

        subpath = target.split("/", 1)[1] if "/" in target else target

        # 1. Match full path
        for p_name in candidate_panels:
            for w in self.widgets(p_name):
                if role is not None and w.get("role") != role:
                    continue
                if w.get("path") == target:
                    return w

        # 2. Match name
        for p_name in candidate_panels:
            for w in self.widgets(p_name):
                if role is not None and w.get("role") != role:
                    continue
                if w.get("name") in (target, subpath):
                    return w

        # 3. Match label
        for p_name in candidate_panels:
            for w in self.widgets(p_name):
                if role is not None and w.get("role") != role:
                    continue
                if w.get("label") in (target, subpath):
                    return w

        # 4. Match semantic_id
        for p_name in candidate_panels:
            for w in self.widgets(p_name):
                if role is not None and w.get("role") != role:
                    continue
                if w.get("semantic_id") in (target, subpath):
                    return w

        raise LookupError(f"Widget '{target}' not found in panels {candidate_panels}")

    def resolve_path(self, target: Union[str, Dict[str, Any]], panel: Optional[str] = None) -> str:
        """Resolve a target to a full widget path string."""
        if isinstance(target, dict):
            if "path" in target and target["path"]:
                return target["path"]
            if "name" in target and target["name"]:
                target_str = target["name"]
            elif "label" in target and target["label"]:
                target_str = target["label"]
            elif "semantic_id" in target and target["semantic_id"]:
                target_str = target["semantic_id"]
            else:
                raise ValueError(f"Widget dict has no path, name, label, or semantic_id: {target}")
        else:
            target_str = target

        if "/" in target_str or target_str in ("control_center", "start_menu", "power_menu", "taskbar", "polkit_dialog"):
            return target_str

        # If panel is specified, we can try finding it or prepend panel name
        if panel is not None:
            try:
                node = self.find(target_str, panel=panel)
                if node.get("path"):
                    return node["path"]
            except LookupError:
                pass
            return f"{panel}/{target_str}"

        # Otherwise find across open panels
        try:
            node = self.find(target_str)
            if node.get("path"):
                return node["path"]
        except LookupError:
            pass

        return target_str

    def click(
        self,
        target: Union[str, Dict[str, Any]],
        panel: Optional[str] = None,
        at: Optional[Dict[str, float]] = None,
        fraction: Optional[float] = None,
        button: Optional[int] = None,
    ) -> Dict[str, Any]:
        """Click a widget by path, name, or node dict with fractional positioning."""
        at_coord = at
        if at_coord is None and fraction is not None:
            at_coord = {"x": fraction, "y": 0.5}

        try:
            path = self.resolve_path(target, panel=panel)
            # Settings navigation keeps its own scrollbar. Other controls
            # still use explicit scroll_into_view where the test needs it.
            if path.startswith("control_center/settings_sidebar/nav/"):
                item = self.find(path, panel="control_center")
                if item["clipped"]:
                    self.scroll_into_view(item["name"])
            return self.ipc.click_widget(path=path, at=at_coord, button=button)
        except Exception:
            if isinstance(target, dict):
                fx = at_coord["x"] if at_coord and "x" in at_coord else 0.5
                fy = at_coord["y"] if at_coord and "y" in at_coord else 0.5
                gx, gy = None, None
                if target.get("global_box"):
                    b = target["global_box"]
                    gx = round(b["x"] + b["width"] * fx)
                    gy = round(b["y"] + b["height"] * fy)
                elif target.get("box"):
                    p_name = panel or (target.get("path", "").split("/")[0] if "/" in target.get("path", "") else "control_center")
                    shell_st = self.ipc.get_shell_state()
                    p_box = shell_st.get(p_name, {}).get("box", {"x": 0, "y": 0})
                    b = target["box"]
                    gx = round(p_box.get("x", 0) + b["x"] + b["width"] * fx)
                    gy = round(p_box.get("y", 0) + b["y"] + b["height"] * fy)
                if gx is not None and gy is not None:
                    self.ipc.move_cursor(gx, gy)
                    btn = button if button is not None else 272
                    self.ipc.pointer_button(btn, True)
                    self.ipc.pointer_button(btn, False)
                    return {"status": "ok", "fallback_simulated": True}
            raise

    def hover(
        self,
        target: Union[str, Dict[str, Any]],
        panel: Optional[str] = None,
        at: Optional[Dict[str, float]] = None,
        fraction: Optional[float] = None,
    ) -> Dict[str, Any]:
        """Hover over a widget by path, name, or node dict."""
        at_coord = at
        if at_coord is None and fraction is not None:
            at_coord = {"x": fraction, "y": 0.5}

        try:
            path = self.resolve_path(target, panel=panel)
            return self.ipc.hover_widget(path=path, at=at_coord)
        except Exception:
            if isinstance(target, dict):
                fx = at_coord["x"] if at_coord and "x" in at_coord else 0.5
                fy = at_coord["y"] if at_coord and "y" in at_coord else 0.5
                gx, gy = None, None
                if target.get("global_box"):
                    b = target["global_box"]
                    gx = round(b["x"] + b["width"] * fx)
                    gy = round(b["y"] + b["height"] * fy)
                elif target.get("box"):
                    p_name = panel or (target.get("path", "").split("/")[0] if "/" in target.get("path", "") else "control_center")
                    shell_st = self.ipc.get_shell_state()
                    p_box = shell_st.get(p_name, {}).get("box", {"x": 0, "y": 0})
                    b = target["box"]
                    gx = round(p_box.get("x", 0) + b["x"] + b["width"] * fx)
                    gy = round(p_box.get("y", 0) + b["y"] + b["height"] * fy)
                if gx is not None and gy is not None:
                    self.ipc.move_cursor(gx, gy)
                    return {"status": "ok", "fallback_simulated": True}
            raise

    def wait_state(
        self,
        target: Union[str, Dict[str, Any]],
        field: str,
        equals: Any,
        panel: Optional[str] = None,
        timeout_ms: int = 5000,
    ) -> Dict[str, Any]:
        """Wait until the widget specified by target has field == equals."""
        path = self.resolve_path(target, panel=panel)
        return self.ipc.wait_for_widget_state(path=path, field=field, equals=equals, timeout_ms=timeout_ms)

    def wait_present(
        self,
        target: Union[str, Dict[str, Any]],
        panel: Optional[str] = None,
        timeout_ms: int = 5000,
    ) -> Dict[str, Any]:
        """Wait until the widget specified by target is present in an open panel."""
        path = self.resolve_path(target, panel=panel)
        return self.ipc.wait_for_widget_present(path=path, timeout_ms=timeout_ms)

    def wait_absent(
        self,
        target: Union[str, Dict[str, Any]],
        panel: Optional[str] = None,
        timeout_ms: int = 5000,
    ) -> Dict[str, Any]:
        """Wait until the widget specified by target is absent."""
        path = self.resolve_path(target, panel=panel)
        return self.ipc.wait_for_widget_absent(path=path, timeout_ms=timeout_ms)

    def wait_settled(self, panel: str, timeout_ms: int = 5000) -> Dict[str, Any]:
        """Wait until the specified panel has settled."""
        return self.ipc.wait_for_panel_settled(panel=panel, timeout_ms=timeout_ms)

    # ------------------------------------------------------------------
    # Strict semantic helpers for application windows (issue #338).
    #
    # A target names a region and an identity: `"back"` is the toolbar
    # control with that id; `{"sidebar": {"kind": "builtin", "id": "Home"}}`
    # is that place row; `{"entry": {"name": "song.wav"}}` is that file;
    # `{"audio_button": {"name": "song.wav"}}` is the play overlay on that
    # file's row; `{"menu": "rename"}`, `{"dialog": "cancel"}`,
    # `{"player": "play"}`, `{"playlist": {"path": "..."}}`,
    # `{"playlist_close": "close"}`, `{"crumb": 2}`, `{"chooser": "accept"}`,
    # `{"status": "playlist_media"}`, `{"terminal": "terminal_toggle"}`.
    # Resolution is strict: zero matches, several matches, a disabled,
    # clipped or obscured target, and a window that stops answering are
    # all errors that say what was tried and what was found instead.
    # ------------------------------------------------------------------

    def client_window(self, app_id: Optional[str] = None, title_prefix: Optional[str] = None,
                      timeout_ms: int = 10000) -> Dict[str, Any]:
        """The toplevel to drive. Strict: ambiguity is an error, never the
        first match. Bounded: a window that is still mapping gets the
        deadline, one that never appears or stays ambiguous does not."""
        deadline = time.monotonic() + timeout_ms / 1000.0
        ambiguous: List[Dict[str, Any]] = []
        while True:
            windows = self.ipc.get_windows()
            if app_id is not None:
                windows = [w for w in windows if w.get("app_id") == app_id]
            if title_prefix is not None:
                windows = [w for w in windows if str(w.get("title", "")).startswith(title_prefix)]
            if not windows:
                if time.monotonic() >= deadline:
                    raise ClientTargetError(
                        f"no window for app_id={app_id!r} title_prefix={title_prefix!r} "
                        f"within {timeout_ms}ms: open windows are {self._window_names(self.ipc.get_windows())}")
            elif len(windows) > 1:
                ambiguous = windows
                if time.monotonic() >= deadline:
                    raise ClientTargetError(
                        f"ambiguous window for app_id={app_id!r} title_prefix={title_prefix!r}: "
                        f"{self._window_names(ambiguous)}; pass a title_prefix or an id")
            else:
                return windows[0]
            time.sleep(.05)

    def client_snapshot(
        self,
        window: Union[int, Dict[str, Any]],
        entry_offset: int = 0,
        entry_count: int = 0,
        timeout_ms: int = 4000,
    ) -> Dict[str, Any]:
        """A fresh snapshot of the window's actionable regions. Never
        cached: every interaction re-reads its geometry through this."""
        window_id = window["id"] if isinstance(window, dict) else window
        return self.ipc.get_client_tree(
            window_id, entry_offset=entry_offset, entry_count=entry_count, timeout_ms=timeout_ms
        )["snapshot"]

    def client_locate(
        self,
        window: Union[int, Dict[str, Any]],
        target: Union[str, Dict[str, Any]],
        snapshot: Optional[Dict[str, Any]] = None,
        reveal: bool = True,
    ) -> Dict[str, Any]:
        """Resolve `target` to exactly one described item, or explain.

        The returned item is a snapshot region entry (with its `rect`);
        the geometry is as fresh as the snapshot passed in, and
        interactions always fetch their own.
        """
        window_id = window["id"] if isinstance(window, dict) else window
        region, identity = self._client_target_parts(target)
        snap = snapshot if snapshot is not None else self.client_snapshot(window)
        items = self._client_region(snap, region)
        if items is None:
            raise ClientTargetError(
                f"unknown target region {region!r} in {self._window_where(window_id, snap)}; "
                f"target was {target!r}")
        matches = [i for i in items if self._identity_matches(region, i, identity)]
        where = f"{self._window_where(window_id, snap)} target={target!r}"
        if not matches:
            # An entry outside the described window is not missing from the
            # folder: locate it by bounded explicit ranges and scroll it
            # into view, unless the caller asked for strict visibility.
            if region == "entry" and reveal and snap.get("entries_total", 0) > len(items) \
                    and (isinstance(identity, str) or "name" in identity):
                return self._client_reveal_entry(window, snap, identity)
            raise ClientTargetError(f"missing target in region '{region}': {where}; "
                                     f"present: {self._item_summaries(region, items)}")
        if len(matches) > 1:
            raise ClientTargetError(f"ambiguous target in region '{region}': {where}; "
                                     f"matched {self._item_summaries(region, matches)}")
        item = matches[0]
        if not item.get("enabled", True):
            raise ClientTargetError(f"disabled target in region '{region}': {where}; "
                                    f"matched {self._item_summaries(region, [item])}")
        if not item.get("visible", True):
            if region == "entry" and reveal:
                return self._client_reveal_entry(window, snap, identity)
            raise ClientTargetError(f"target not visible in region '{region}': {where}; "
                                    f"matched {self._item_summaries(region, [item])}")
        return item

    def client_point(
        self,
        window: Union[int, Dict[str, Any]],
        item: Dict[str, Any],
        at: Optional[Dict[str, float]] = None,
    ) -> Tuple[int, int]:
        """The item's interaction point in compositor coordinates, verified
        to belong to the intended window. An obscured target is an error
        that names the occluder, not a click into another window."""
        window_id = window["id"] if isinstance(window, dict) else window
        box = self.ipc.get_window_debug(window_id)["client_box"]
        rect = item["rect"]
        fx = at["x"] if at and "x" in at else 0.5
        fy = at["y"] if at and "y" in at else 0.5
        x = int(round(box["x"] + rect["x"] + rect["w"] * fx))
        y = int(round(box["y"] + rect["y"] + rect["h"] * fy))
        hit = self.ipc.hit_test(x, y)
        occluder = hit.get("occluded_by")
        if hit.get("window_id") != window_id or occluder is not None:
            raise ClientTargetError(
                f"obscured target: the resolved point ({x},{y}) belongs to window "
                f"{hit.get('window_id')} (occluded_by={occluder}), not {window_id}; "
                f"window {window_id} is at client_box={box}, the target's rect is {rect}")
        return x, y

    def client_click(
        self,
        window: Union[int, Dict[str, Any]],
        target: Union[str, Dict[str, Any]],
        times: int = 1,
        button: int = 0x110,
        at: Optional[Dict[str, float]] = None,
    ) -> Dict[str, Any]:
        """Click a target by identity: fresh geometry, verified ownership,
        real compositor button events. A double click is `times=2`."""
        window_id = window["id"] if isinstance(window, dict) else window
        item = self.client_locate(window, target)
        x, y = self.client_point(window, item, at=at)
        self.ipc.move_cursor(x, y)
        time.sleep(.15)
        for _ in range(times):
            self.ipc.pointer_button(button, True)
            time.sleep(.08)
            self.ipc.pointer_button(button, False)
            time.sleep(.08)
        time.sleep(.1)
        return item

    def client_double_click(self, window: Union[int, Dict[str, Any]], target: Union[str, Dict[str, Any]]) -> Dict[str, Any]:
        return self.client_click(window, target, times=2)

    def client_hover(
        self,
        window: Union[int, Dict[str, Any]],
        target: Union[str, Dict[str, Any]],
        at: Optional[Dict[str, float]] = None,
    ) -> Dict[str, Any]:
        """Hover a target by identity (real compositor motion)."""
        item = self.client_locate(window, target)
        x, y = self.client_point(window, item, at=at)
        self.ipc.move_cursor(x, y)
        time.sleep(.1)
        return item

    def client_drag(
        self,
        window: Union[int, Dict[str, Any]],
        from_target: Union[str, Dict[str, Any]],
        to_target: Union[str, Dict[str, Any]],
        button: int = 0x110,
    ) -> Tuple[Dict[str, Any], Dict[str, Any]]:
        """Drag one target onto another through the compositor's real drag
        path. Both endpoints are resolved semantically and verified before
        any button goes down."""
        from_item = self.client_locate(window, from_target)
        to_item = self.client_locate(window, to_target)
        x0, y0 = self.client_point(window, from_item)
        x1, y1 = self.client_point(window, to_item)
        self.ipc.drag(x0, y0, x1, y1, button=button)
        time.sleep(.2)
        return from_item, to_item

    def client_scroll(
        self,
        window: Union[int, Dict[str, Any]],
        target: Optional[Union[str, Dict[str, Any]]] = None,
        dy: float = 120,
        steps: int = 1,
    ) -> None:
        """Wheel input over a target (the content viewport by default)."""
        if target is not None:
            item = self.client_locate(window, target)
            x, y = self.client_point(window, item)
        else:
            snap = self.client_snapshot(window)
            viewport = snap["viewport"]
            x, y = self.client_point(window, {"rect": viewport})
        for _ in range(steps):
            self.ipc.move_cursor(x, y)
            time.sleep(.05)
            self.ipc.scroll(0, dy)
            time.sleep(.15)

    def client_focus(self, window: Union[int, Dict[str, Any]], timeout_ms: int = 5000) -> None:
        """Give the window the keyboard, and wait until it has it."""
        window_id = window["id"] if isinstance(window, dict) else window
        self.ipc.focus_window(window_id)
        deadline = time.monotonic() + timeout_ms / 1000.0
        while time.monotonic() < deadline:
            for w in self.ipc.get_windows():
                if w["id"] == window_id and w.get("is_focused"):
                    return
            time.sleep(.05)
        raise TimeoutError(f"window {window_id} never received keyboard focus")

    def wait_client(
        self,
        window: Union[int, Dict[str, Any]],
        predicate: Callable[[Dict[str, Any]], Any],
        timeout_ms: int = 10000,
        what: str = "client state",
        poll_ms: int = 100,
    ) -> Dict[str, Any]:
        """Wait, bounded, until the window's snapshot satisfies `predicate`.

        Unlike a sleep this is a deadline-bounded poll of fresh snapshots;
        a window that closes (or whose application stops answering) during
        the wait raises immediately instead of spinning to the timeout.
        """
        window_id = window["id"] if isinstance(window, dict) else window
        deadline = time.monotonic() + timeout_ms / 1000.0
        last: Dict[str, Any] = {}
        while True:
            try:
                last = self.client_snapshot(window)
            except IPCError as err:
                text = str(err)
                if "UnknownWindow" in text:
                    raise ClientTargetError(f"window {window_id} closed while waiting for {what}") from err
                if "ClientInspectionUnavailable" in text:
                    raise ClientTargetError(
                        f"window {window_id}'s application stopped answering while waiting for {what}") from err
                if "ClientInspectionTimeout" in text and time.monotonic() < deadline:
                    time.sleep(poll_ms / 1000.0)
                    continue
                raise
            if predicate(last):
                return last
            if time.monotonic() >= deadline:
                raise TimeoutError(
                    f"timed out after {timeout_ms}ms waiting for {what} in window {window_id}; "
                    f"last snapshot: {self._client_state_summary(last)}")
            time.sleep(poll_ms / 1000.0)

    # --- target parsing and matching -----------------------------------

    def _client_target_parts(self, target: Union[str, Dict[str, Any]]) -> Tuple[str, Any]:
        if isinstance(target, str):
            return "toolbar", target
        if isinstance(target, dict) and len(target) == 1:
            region, identity = next(iter(target.items()))
            return str(region), identity
        raise ClientTargetError(f"a target is either a string (a toolbar control id) "
                                 f"or a one-key dict like {{'entry': {{'name': 'a.txt'}}}}: got {target!r}")

    # Region name -> snapshot key (see ui/client_inspection.zig's Snapshot).
    _client_region_keys = {
        "toolbar": "toolbar",
        "sidebar": "sidebar_rows",
        "entry": "entries",
        "audio_button": "audio_buttons",
        "crumb": "breadcrumbs",
        "player": "player_controls",
        "playlist": "playlist",
        "status": "status_segments",
        "terminal": "terminal_controls",
    }

    def _client_region(self, snapshot: Dict[str, Any], region: str) -> Optional[List[Dict[str, Any]]]:
        if region == "menu":
            return snapshot.get("menu", {}).get("rows") if snapshot.get("menu") else None
        if region == "dialog":
            return snapshot.get("dialog", {}).get("buttons") if snapshot.get("dialog") else None
        if region == "chooser":
            return snapshot.get("chooser", {}).get("controls") if snapshot.get("chooser") else None
        if region == "playlist_close":
            # The queue's close button is one rect, not a row list; it is a
            # target like any other once it wears an identity.
            rect = snapshot.get("playlist_close")
            return [{"id": "close", "rect": rect}] if rect else None
        key = self._client_region_keys.get(region)
        return snapshot.get(key) if key is not None else None

    def _identity_matches(self, region: str, item: Dict[str, Any], identity: Any) -> bool:
        if isinstance(identity, dict):
            return all(item.get(k) == v for k, v in identity.items())
        if region in ("entry", "audio_button"):
            return item.get("name") == identity
        if region == "crumb":
            return item.get("index") == identity
        return item.get("id") == identity

    def _item_summaries(self, region: str, items: List[Dict[str, Any]]) -> str:
        shown = []
        for i in items[:12]:
            label = i.get("id") or i.get("name") or i.get("path") or "?"
            state = "" if i.get("enabled", True) else " (disabled)"
            if not i.get("visible", True):
                state += " (not visible)"
            shown.append(f"{region}:{label}{state}")
        if len(items) > 12:
            shown.append(f"… and {len(items) - 12} more")
        return "[" + ", ".join(shown) + "]" if shown else "[]"

    def _window_where(self, window_id: int, snapshot: Dict[str, Any]) -> str:
        return f"window {window_id} (folder={snapshot.get('folder', '?')})"

    def _window_names(self, windows: List[Dict[str, Any]]) -> str:
        return str([(w["id"], w.get("app_id"), w.get("title")) for w in windows[:8]])

    def _client_state_summary(self, snapshot: Dict[str, Any]) -> str:
        parts = [f"folder={snapshot.get('folder')}"]
        if snapshot.get("list_view") is not None:
            parts.append(f"view={'list' if snapshot.get('list_view') else 'grid'}")
        parts.append(f"entries={snapshot.get('entries_total')}")
        selected = [e["name"] for e in snapshot.get("entries", []) if e.get("selected")]
        if selected:
            parts.append(f"selected={selected[:4]}")
        if snapshot.get("menu"):
            parts.append(f"menu={snapshot['menu'].get('kind')}")
        if snapshot.get("dialog"):
            parts.append(f"dialog={snapshot['dialog'].get('kind')}")
        return ", ".join(parts)

    def _client_reveal_entry(
        self,
        window: Union[int, Dict[str, Any]],
        snapshot: Dict[str, Any],
        identity: Any,
    ) -> Dict[str, Any]:
        """Scroll the entry into view, then return its fresh description.

        The index is located by bounded explicit-range queries (never a
        scan of an unbounded listing), the viewport is scrolled with real
        wheel input until the snapshot shows the entry, and a scroll that
        stops making progress is an error, not a loop."""
        window_id = window["id"] if isinstance(window, dict) else window
        total = snapshot["entries_total"]
        index: Optional[int] = None
        step = 256
        for offset in range(0, total, step):
            window_snap = self.client_snapshot(window, entry_offset=offset, entry_count=step)
            for i, entry in enumerate(window_snap["entries"]):
                if self._identity_matches("entry", entry, identity):
                    index = offset + i
                    break
            if index is not None:
                break
        if index is None:
            raise ClientTargetError(
                f"entry {identity!r} vanished from the folder while scrolling "
                f"(total={total}) in window {window_id}")
        # Wheel direction is learned, not assumed: a step that moves the
        # listing away from the target flips the sign once; a clamped edge
        # with no movement flips it too. Correctness is measured as the
        # distance from the window offset to the target index.
        toward_end = index >= snapshot["entries_offset"] + len(snapshot["entries"])
        dy = 2400 if toward_end else -2400
        probe = self.client_snapshot(window)
        x, y = self.client_point(window, {"rect": probe["viewport"]})
        self.ipc.move_cursor(x, y)
        time.sleep(.1)
        flipped = False
        stall = 0
        last_offset = snapshot["entries_offset"]
        for _ in range(120):
            self.ipc.scroll(0, dy)
            time.sleep(.1)
            fresh = self.client_snapshot(window)
            for entry in fresh["entries"]:
                if self._identity_matches("entry", entry, identity):
                    if entry.get("visible", False):
                        return entry
                    break
            moved = fresh["entries_offset"] - last_offset
            closer = abs(index - fresh["entries_offset"]) < abs(index - last_offset)
            last_offset = fresh["entries_offset"]
            if moved != 0 and not closer:
                if flipped:
                    raise ClientTargetError(
                        f"entry {identity!r} (index {index}) cannot be revealed in window "
                        f"{window_id}: scrolling moved the listing away from it in both directions")
                dy = -dy
                flipped = True
                continue
            if moved == 0:
                stall += 1
                if stall >= 2:
                    # Clamped at an edge: the wheel's sign may be wrong for
                    # this surface; one flip before giving up.
                    if not flipped:
                        dy = -dy
                        flipped = True
                        stall = 0
                        continue
                    raise ClientTargetError(
                        f"entry {identity!r} (index {index}) cannot be scrolled into view "
                        f"in window {window_id}: the listing did not move past offset {last_offset}")
            else:
                stall = 0
            snapshot = fresh
        raise ClientTargetError(
            f"entry {identity!r} (index {index}) was not revealed within the "
            f"bounded scroll budget in window {window_id}")


class ClientTargetError(Exception):
    """A semantic target could not be resolved or interacted with.

    The message always names the window, the target that was tried, the
    failure mode and what was found instead, so a failing test can be
    acted on without opening a debugger.
    """


class PanelTargetError(LookupError):
    """A shell widget could not be safely resolved or interacted with."""
