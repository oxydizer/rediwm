#!/usr/bin/env python3
"""A Settings request cannot collect credentials or rotate a missing vault."""
import json
import os
from pathlib import Path
import tempfile

from xwayland_support import ipc_connect, request, start_compositor


def run():
    native = os.environ.get("REDIWM_TEST_BACKEND", "classic") == "clint"
    with tempfile.TemporaryDirectory(prefix="rediwm-vault-settings-") as directory:
        tmp = Path(directory)
        process, log = start_compositor(tmp, "[compositor]\nxwayland = false\n[services]\nsecret_service_enabled = false\n")
        try:
            sock, reader = ipc_connect(tmp)
            with sock:
                state = request(sock, reader, {"version": 1, "command": "get_settings_state"})["SettingsState"]
                assert state["vault_password_change_available"] is False, state
                for payload in (1, {"serial": 1, "password": "not-a-real-password"}):
                    sock.sendall((json.dumps({"version": 1, "command": "settings_action",
                                               "params": {"action": {"vault_password_change": payload}}}) + "\n").encode())
                    answer = json.loads(reader.readline())
                    assert "Err" in answer, answer
                    if isinstance(payload, dict):
                        assert "InvalidRequest" in answer["Err"], answer
                    else:
                        assert answer["Err"] in ("Unavailable", "Unsupported", "PermissionDenied"), answer
                print(f"PASS: {'Clint' if native else 'Classic'} refuses password change with no owned vault; no password IPC")
        finally:
            process.terminate()
            process.wait(timeout=10)
            log.close()


if __name__ == "__main__":
    run()
