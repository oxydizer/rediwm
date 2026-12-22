"""Private-bus qualification for a noninstalled, synthetic-only vault daemon."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

SERVICE = "org.rediwm.SecretService.VaultFixture"
ROOT = "/org/freedesktop/secrets"
COLLECTION = ROOT + "/collection/redi_vault"
ALIAS = ROOT + "/aliases/default"
IFACE = "org.freedesktop.Secret.Service"
PROPS = "org.freedesktop.DBus.Properties"
COLLECTION_IFACE = "org.freedesktop.Secret.Collection"


def run(binary):
    with tempfile.TemporaryDirectory(prefix="rediwm-vault-daemon-") as directory:
        root = Path(directory)
        vault = root / "vault"
        vault.mkdir(mode=0o700)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
                   XDG_CACHE_HOME=str(root / "cache"), XDG_STATE_HOME=str(root / "state"))
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        address = f"unix:path={root / 'bus'}"
        conf = root / "bus.conf"
        conf.write_text(f"""<busconfig>
<type>session</type><listen>{address}</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>""")
        def call(path, iface, member, *args):
            return subprocess.run(
                ["gdbus", "call", "--address", address, "--dest", SERVICE,
                 "--object-path", path, "--method", f"{iface}.{member}", "--timeout", "2", *args],
                capture_output=True, text=True, timeout=4,
            )
        def good(result, expected):
            assert result.returncode == 0 and expected in result.stdout, (result.stdout, result.stderr)
        def bad(result, expected):
            assert result.returncode != 0 and expected in result.stderr, (result.stdout, result.stderr)
        def readiness(daemon):
            for _ in range(100):
                assert daemon.poll() is None, "fixture exited before acquiring its name"
                reply = call(ROOT, IFACE, "ReadAlias", "default")
                if reply.returncode == 0:
                    good(reply, COLLECTION)
                    return
                time.sleep(.025)
            raise AssertionError("fixture name never became ready")
        def search():
            return call(ROOT, IFACE, "SearchItems", "{'fixture': 'durable'}")
        def locked(value):
            good(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Locked"), f"<{str(value).lower()}>")
        def no_transfer():
            bad(call(ROOT, IFACE, "OpenSession", "plain", "<''>"), "NotSupported")
            bad(call(ROOT, IFACE, "OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7", "<@ay []>"), "NotSupported")
        def stop(process):
            process.terminate()
            process.wait(timeout=5)
        with subprocess.Popen(["dbus-daemon", "--nofork", f"--config-file={conf}"], env=env) as bus:
            try:
                for _ in range(100):
                    if (root / "bus").exists():
                        break
                    assert bus.poll() is None, "private bus exited"
                    time.sleep(.025)
                assert (root / "bus").exists()
                for mode in ("--seed", "--locked", "--reopen"):
                    with subprocess.Popen([binary, "--fixture-bus", address, "--fixture-dir", vault, mode], env=env) as daemon:
                        try:
                            readiness(daemon)
                            no_transfer()
                            if mode == "--seed":
                                contender = subprocess.run([binary, "--fixture-bus", address,
                                                            "--fixture-dir", vault, "--locked"],
                                                           env=env, capture_output=True, timeout=5)
                                assert contender.returncode != 0, "a second fixture must not replace the owner"
                                locked(False)
                            if mode == "--locked":
                                locked(True)
                                bad(search(), "IsLocked")
                                bad(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), "IsLocked")
                            else:
                                locked(False)
                                good(search(), COLLECTION + "/1")
                                good(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), COLLECTION + "/1")
                                assert b"synthetic private-bus test value" not in (vault / "vault.bin").read_bytes()
                                good(call(ROOT, IFACE, "Lock", f"[objectpath '{ALIAS}']"), COLLECTION)
                                locked(True)
                                bad(search(), "IsLocked")
                        finally:
                            stop(daemon)
            finally:
                stop(bus)
    print("PASS: durable vault metadata, locked startup, authenticated reopen, collection lock, and no plain transfer")


if __name__ == "__main__":
    run(sys.argv[1])
