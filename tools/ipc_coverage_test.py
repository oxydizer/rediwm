"""Focused checks for the qualification dependency matrix."""
import ast
import json
import tempfile
import unittest
from pathlib import Path

import ipc_coverage


PROFILE = {
    "scope": "qualification",
    "source_checkpoint": "test",
    "commands": {"windows": "present", "wait_for": "partial", "screenshot": "partial"},
    "wait_predicates": ["window_mapped"],
    "screenshot_modes": ["output"],
    "screenshot_options_unsupported": ["window_id", "crop", "crop_space", "include_cursor"],
}


class CoverageTest(unittest.TestCase):
    def test_profile_uses_wire_names_once(self):
        def unique(entries):
            self.assertEqual(len(entries), len(dict(entries)), "duplicate key in Clint IPC profile")
            return dict(entries)

        profile = Path(__file__).with_name("clint_ipc_contracts.json")
        commands = json.loads(profile.read_text(), object_pairs_hook=unique)["commands"]
        self.assertFalse(set(commands) - set(ipc_coverage.commands()))
        self.assertIn("event_stream", commands)

    def test_partial_forms(self):
        forms = ipc_coverage.literal_forms(ast.parse("""
ipc.wait_for("window_mapped")
ipc.wait_for("wallpaper_presented")
ipc.wait_for(dynamic)
ipc.action("wait_for", {"condition": {"window_focused": {}}})
ipc.screenshot("/tmp/probe.png", mode="output")
ipc.screenshot(window_id=5)
ipc.screenshot(include_cursor=False)
ipc.screenshot(mode=dynamic)
"""), PROFILE)
        self.assertEqual(forms["wait_predicates"], ["wallpaper_presented", "window_focused", "window_mapped"])
        self.assertEqual(forms["missing_wait_predicates"], ["wallpaper_presented", "window_focused"])
        self.assertTrue(forms["unresolved_wait_predicate"])
        self.assertEqual(forms["unsupported_screenshot_options"], ["window_id"])
        self.assertTrue(forms["unresolved_screenshot_form"])

    def test_candidate_is_not_qualified(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "simple.py").write_text('ipc.query("windows")\n')
            (directory / "blocked.py").write_text('ipc.wait_for("wallpaper_presented")\n')
            (directory / "shot.py").write_text('ipc.screenshot("/tmp/probe.png")\n')
            (directory / "none.py").write_text('print("no IPC")\n')
            report = ipc_coverage.matrix(directory, {"wait_for": {"wait_for"}, "screenshot": {"screenshot"}},
                                         {"windows", "wait_for", "screenshot"}, PROFILE)
            rows = {row["file"]: row for row in report["tests"]}
            self.assertEqual(rows["simple.py"]["classification"], "candidate")
            self.assertEqual(rows["shot.py"]["classification"], "candidate")
            self.assertEqual(rows["blocked.py"]["classification"], "blocked")
            self.assertEqual(rows["none.py"]["classification"], "no_detected_ipc")
            self.assertTrue(all(row["end_to_end"] == "not_verified" for row in rows.values()))


if __name__ == "__main__":
    unittest.main()
