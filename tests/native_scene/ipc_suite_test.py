"""Device-free checks of the optional native fixture's launch contract."""
import sys
from pathlib import Path
import tomllib
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_scene.ipc_suite import prepare_config


class ConfigTest(unittest.TestCase):
    def test_private_automation_and_scale(self):
        config = tomllib.loads(prepare_config("[compositor]\nxwayland = false\n", "1.25", "2"))
        self.assertFalse(config["compositor"]["xwayland"])
        self.assertTrue(config["ipc"]["automation"])
        self.assertEqual(config["outputs"], [
            {"name": "NATIVE-1", "scale": 1.25}, {"name": "NATIVE-2", "scale": 1.25}])

    def test_respect_explicit_automation_off(self):
        config = tomllib.loads(prepare_config("[ipc]\nautomation = false\n", "1", "1", False))
        self.assertFalse(config["ipc"]["automation"])
        self.assertTrue(tomllib.loads(prepare_config("[ipc]\nautomation = false\n", "1", "1"))["ipc"]["automation"])
        self.assertFalse(tomllib.loads(prepare_config("", "1", "1", False))["ipc"]["automation"])
        self.assertTrue(tomllib.loads(prepare_config("[ipc]\n", "1", "1"))["ipc"]["automation"])

    def test_refuse_incompatible_geometry_and_ambiguous_config(self):
        for content, scale, outputs in (
            ("", "1", "3"),
            ("", "0.5", "1"),
            ("ipc = { automation = false }\n", "1", "1"),
            ('[[outputs]]\nname = "NATIVE-1"\n', "1.25", "1"),
        ):
            with self.subTest(content=content, scale=scale, outputs=outputs):
                with self.assertRaises(ValueError):
                    prepare_config(content, scale, outputs)


if __name__ == "__main__":
    unittest.main()
