#!/usr/bin/env python3
"""Check strict shell targets without a compositor; use --live for layout coverage."""

import argparse
from pathlib import Path
import tempfile
import unittest

from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import PanelTargetError, UIDriver

START_PATH = "taskbar/start"
START_ID = "btn_Start"
SEARCH_PATH = "start_menu/search/search_input"


class PanelIPC:
    """Keep widget inspection and the pointer IPC endpoints separate."""

    def __init__(self):
        self.nodes = [{
            "path": START_PATH, "semantic_id": START_ID, "label": "Start",
            "visible": True, "clipped": False, "is_disabled": False,
            "global_box": {"x": 9, "y": 200, "width": 20, "height": 20},
        }]
        self.calls = []
        self.fail = False

    def get_widget_tree(self, panel):
        self.calls.append(("inspect", panel))
        return {"panel": panel, "widgets": self.nodes}

    def click_widget(self, *, path, **kwargs):
        self.calls.append(("click", path, kwargs))
        if self.fail:
            raise IPCError("NotVisible")
        return {"path": path}

    def hover_widget(self, *, path, **kwargs):
        self.calls.append(("hover", path, kwargs))
        return {"path": path}


class PanelTargets(unittest.TestCase):
    def setUp(self):
        self.ipc = PanelIPC()
        self.ui = UIDriver(self.ipc)

    def test_path_and_semantic_id_are_inspected_again_before_input(self):
        self.ui.panel_click("taskbar", START_ID, button=272)
        self.ipc.nodes[0]["global_box"]["x"] = 400
        self.ipc.nodes[0]["label"] = "Démarrer"
        self.ui.panel_hover("taskbar", START_PATH)
        self.assertEqual(self.ipc.calls, [
            ("inspect", "taskbar"), ("click", START_PATH, {"button": 272}),
            ("inspect", "taskbar"), ("hover", START_PATH, {}),
        ])

    def test_label_is_not_an_identity(self):
        with self.assertRaisesRegex(PanelTargetError, "target 'Start'.*not found"):
            self.ui.panel_click("taskbar", "Start")
        self.assertEqual(self.ipc.calls, [("inspect", "taskbar")])

    def test_duplicate_semantic_id_and_duplicate_ipc_path_are_both_rejected(self):
        node = self.ipc.nodes[0]
        self.ipc.nodes.append(dict(node, path="taskbar/other"))
        with self.assertRaisesRegex(PanelTargetError, "ambiguous"):
            self.ui.panel_click("taskbar", START_ID)
        self.ipc.nodes[1] = dict(node, semantic_id="different")
        with self.assertRaisesRegex(PanelTargetError, "no unique IPC path"):
            self.ui.panel_click("taskbar", START_ID)
        self.assertEqual(self.ipc.calls, [("inspect", "taskbar")] * 2)

    def test_hidden_clipped_disabled_and_empty_bounds_fail_without_input(self):
        original = self.ipc.nodes[0]
        cases = (
            ({"visible": False}, "hidden"),
            ({"clipped": True}, "clipped"),
            ({"is_disabled": True}, "disabled"),
            ({"global_box": None}, "no positive global bounds"),
        )
        for updating, expected in cases:
            with self.subTest(updating=updating):
                self.ipc.nodes[0] = dict(original, **updating)
                with self.assertRaisesRegex(PanelTargetError, expected):
                    self.ui.panel_click("taskbar", START_ID)
        self.assertEqual(self.ipc.calls, [("inspect", "taskbar")] * len(cases))

    def test_click_rejection_does_not_fall_back_to_coordinates(self):
        self.ipc.fail = True
        with self.assertRaisesRegex(PanelTargetError, "taskbar.*btn_Start.*NotVisible"):
            self.ui.panel_click("taskbar", START_ID)
        self.assertEqual(self.ipc.calls, [("inspect", "taskbar"), ("click", START_PATH, {})])


def run_live():
    """Open the same Start target over a bottom bar and a vertical left bar."""

    for edge, scale in (("bottom", "1"), ("left", "1.5")):
        with tempfile.TemporaryDirectory(prefix="rediwm-panel-targets-") as directory:
            tmp = Path(directory)
            config = (
                f'[compositor]\nxwayland = false\ntaskbar_position = "{edge}"\n'
                '[animations]\nenabled = false\n'
            )
            process, log = spawn_compositor(tmp, scale=scale, config_content=config)
            try:
                with IPCClient(tmp, timeout=15) as ipc:
                    ipc.wait_for("catalog_published", timeout_ms=10000)
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                    ui = UIDriver(ipc)
                    bar = ui.panel_target("taskbar", "taskbar")["global_box"]
                    assert (bar["width"] > bar["height"]) == (edge == "bottom"), (edge, bar)
                    start = ui.panel_target("taskbar", START_ID)
                    assert start["path"] == START_PATH, start
                    ui.panel_click("taskbar", START_ID)
                    ui.wait_settled("start_menu")
                    field = ui.panel_target("start_menu", SEARCH_PATH)
                    assert field["role"] == "text_input", field
                    ui.panel_click("start_menu", SEARCH_PATH)
                    ipc.type_text("semantic")
                    assert ipc.get_shell_state()["start_menu"]["search_text"] == "semantic"
                    ipc.close_panel("start_menu")
                    ipc.wait_for("menu_closed")
                    print(f"PASS: semantic Start and search clicks on {edge} taskbar at scale {scale}")
            except Exception:
                print((tmp / "compositor.log").read_text()[-5000:])
                raise
            finally:
                stop_process(process)
                log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    if args.live:
        run_live()
    else:
        unittest.main(argv=[__file__])
