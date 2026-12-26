#!/usr/bin/env python3
"""Verify the exact child environment without opening a device or starting a process."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from ipc_client import spawn_compositor


class AudioFixturePolicyTest(unittest.TestCase):
    def environment(self, **kwargs):
        with tempfile.TemporaryDirectory() as directory:
            with patch("ipc_client.subprocess.Popen") as launch:
                _, log = spawn_compositor(Path(directory), **kwargs)
                try:
                    return launch.call_args.kwargs["env"]
                finally:
                    log.close()

    def test_headless_default_does_not_start_audio(self):
        env = self.environment()
        self.assertEqual(env["WLR_BACKENDS"], "headless")
        self.assertEqual(env["REDIWM_TEST_NO_AUDIO"], "1")

    def test_private_audio_and_failed_server_tests_can_opt_in(self):
        for endpoint in ("unix:/fixture/pulse/native", "unix:/fixture/not-running"):
            env = self.environment(audio=True, env_extra={
                "REDIWM_TEST_NO_AUDIO": "1", "PULSE_SERVER": endpoint})
            self.assertNotIn("REDIWM_TEST_NO_AUDIO", env)
            self.assertEqual(env["PULSE_SERVER"], endpoint)


if __name__ == "__main__":
    unittest.main()
