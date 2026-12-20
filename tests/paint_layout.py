#!/usr/bin/env python3
"""Check Paint's semantic hit geometry across tools, inspectors and resize."""
import itertools
import os
from pathlib import Path
import subprocess
import tempfile

from files_browser import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver


CONTEXT = {
    "select": set(), "pan": set(), "pencil": set(), "brush": {"brush_smooth"},
    "calligraphy": {"brush_angle"}, "airbrush": {"airbrush_density"},
    "eraser": set(), "fill": {"fill_tolerance", "fill_contiguous", "sample_all_layers"},
    "picker": set(), "text": {"text_font", "text_bold", "text_italic"}, "line": {"shape_dashed"}, "arrow": {"shape_dashed"},
    "rect": {"shape_mode", "shape_dashed"},
    "rounded_rect": {"shape_mode", "shape_dashed", "shape_detail"},
    "ellipse": {"shape_mode", "shape_dashed"},
    "polygon": {"shape_mode", "shape_dashed", "shape_detail", "star_mode"},
    "zoom": set(),
}
ALL_CONTEXT = set().union(*CONTEXT.values())
TABS = {
    "color_tab": {"picker_square", "picker_hue", "picker_alpha", "hex_color"}
                 | {f"swatch_{i}" for i in range(16)},
    "layers_tab": {"active_layer", "add_layer", "duplicate_layer", "delete_layer",
                   "merge_layer_down", "move_layer_up", "move_layer_down",
                   "clear_layer", "layer_visible", "layer_locked", "layer_blend",
                   "layer_opacity"},
    "history_tab": {"history_0"},
}
COMMON = set(CONTEXT) | set(TABS) | {
    "canvas", "canvas_viewport", "size", "opacity", "undo", "redo",
    "foreground", "background", "swap_colors",
}


def verify(snapshot, tool, tab):
    entries = snapshot["toolbar"]
    controls = {e["id"]: e["rect"] for e in entries}
    assert len(controls) == len(entries), "duplicate semantic ID"
    assert COMMON | TABS[tab] | CONTEXT[tool] <= controls.keys(), controls.keys()
    assert ALL_CONTEXT & controls.keys() == CONTEXT[tool], tool
    for other, ids in TABS.items():
        if other != tab:
            assert not ids & controls.keys(), (other, controls.keys())
    for key, r in controls.items():
        assert r["w"] > 0 and r["h"] > 0, (key, r)
        assert r["x"] >= 0 and r["y"] >= 0, (key, r)
        assert r["x"] + r["w"] <= snapshot["width"] + 1, (key, r)
        assert r["y"] + r["h"] <= snapshot["height"] + 1, (key, r)
    # The viewport contains the canvas; active_layer aliases its layer row.
    # Fallback tab close targets also occupy the corresponding tab body.
    actionable = {k: v for k, v in controls.items()
                  if k not in ("canvas_viewport", "active_layer")
                  and not k.startswith("tab_close_")}
    for (key, a), (other, b) in itertools.combinations(actionable.items(), 2):
        overlap_x = min(a["x"] + a["w"], b["x"] + b["w"]) - max(a["x"], b["x"])
        overlap_y = min(a["y"] + a["h"], b["y"] + b["h"]) - max(a["y"], b["y"])
        assert overlap_x <= 0.01 or overlap_y <= 0.01, (key, other, a, b)


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-paint-layout-") as directory:
        tmp = Path(directory)
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"),
                   XDG_DATA_HOME=str(tmp / "data"), XDG_CACHE_HOME=str(tmp / "cache"),
                   XDG_STATE_HOME=str(tmp / "state"), DBUS_SESSION_BUS_ADDRESS="",
                   WLR_RENDERER_ALLOW_SOFTWARE="1", LANG="C", LC_ALL="C")
        compositor, log = spawn_compositor(
            tmp, scale=str(scale), env_extra=env,
            config_content=('[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                            '[animations]\nenabled = false\n'),
            binary=os.environ.get("REDIWM_TEST_BINARY"))
        app = None
        try:
            with IPCClient(tmp, timeout=20) as ipc, (tmp / "paint.log").open("w") as app_log:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if p.is_socket())
                app_env = dict(os.environ, **env, XDG_RUNTIME_DIR=directory,
                               WAYLAND_DISPLAY=display, REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
                binary = os.environ.get("REDIWM_TEST_PAINT", str(ROOT / "zig-out/bin/rediwm-paint"))
                app = subprocess.Popen([binary], env=app_env, cwd=tmp, stdout=app_log, stderr=app_log)
                win = ui.client_window("rediwm-paint")
                ui.client_focus(win)
                ipc.wait_for("window_geometry_settled", window_id=win["id"])

                def snapshot():
                    return ui.client_snapshot(win)

                def select(identity, expected, forbidden=frozenset()):
                    ui.client_click(win, identity)

                    def reached():
                        snap = snapshot()
                        ids = {x["id"] for x in snap["toolbar"]}
                        return snap if expected <= ids and not forbidden & ids else None
                    return wait_for(reached, f"did not expose the expected controls for {identity}")

                for width, height in [(640, 430), (1000, 680), (640, 430)]:
                    ipc.action("set_window_size", {"id": win["id"], "width": width, "height": height})
                    ipc.wait_for("window_geometry_settled", window_id=win["id"])
                    wait_for(lambda: snapshot()["width"] == width, "Paint resize did not settle")
                    for tool, expected in CONTEXT.items():
                        select(tool, expected, ALL_CONTEXT - expected)
                        for tab, required in TABS.items():
                            forbidden = set().union(*(v for k, v in TABS.items() if k != tab))
                            snap = select(tab, required, forbidden)
                            verify(snap, tool, tab)
                    print(f"PASS: Paint {width}x{height}, 17 tools, all three inspectors")
        finally:
            if app is not None:
                stop_process(app)
            stop_process(compositor)


if __name__ == "__main__":
    import sys
    run(float(sys.argv[1]) if len(sys.argv) > 1 else 1)
