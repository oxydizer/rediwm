#!/usr/bin/env python3
"""Run the optional capture module against synthetic Linux-PAM stacks."""
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-pam-vault-") as work:
        work = pathlib.Path(work)
        adapter = work / "pam_rediwm_vault.so"
        fixture = work / "pam_synthetic.so"
        harness = work / "test-pam-vault"
        flags = ["cc", "-std=c11", "-Wall", "-Wextra", "-Werror"]
        subprocess.run(flags + ["-fPIC", "-shared",
                               str(ROOT / "src/dm/pam_vault_capture.c"),
                               "-lpam", "-o", str(adapter)], check=True)
        subprocess.run(flags + ["-DFIXTURE_MODULE", "-fPIC", "-shared",
                               str(ROOT / "tests/pam_vault_capture.c"),
                               "-lpam", "-o", str(fixture)], check=True)
        subprocess.run(flags + [str(ROOT / "tests/pam_vault_capture.c"),
                               "-lpam", "-o", str(harness)], check=True)
        for mode, service in (
            ("matching", "rediwm-dm"), ("no-token", "rediwm-dm"),
            ("no-fd", "rediwm-dm"), ("auth-fail", "rediwm-dm"),
            ("account-fail", "rediwm-dm"), ("cancel", "rediwm-dm"),
            ("wrong-user", "rediwm-dm"), ("wrong-channel", "rediwm-dm"),
            ("closed-peer", "rediwm-dm"), ("autologin", "rediwm-dm-autologin"),
            ("greeter", "rediwm-greeter"),
        ):
            auth = "none" if mode == "no-token" else ("fail" if mode == "auth-fail" else "token")
            account = "fail" if mode == "account-fail" else "ok"
            (work / service).write_text(
                f"auth required {fixture} {auth}\n"
                f"auth optional {adapter}\n"
                f"account required {fixture} {account}\n"
                f"session required {fixture}\n"
                f"session optional {adapter}\n"
            )
            subprocess.run([str(harness), str(work), service, mode], check=True)


if __name__ == "__main__":
    run()
