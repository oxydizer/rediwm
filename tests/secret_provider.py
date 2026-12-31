"""Run the production App with a synthetic local editor on private buses only."""
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile

SERVICE = "org.freedesktop.secrets"
PATH = "/org/freedesktop/secrets"
IFACE = "org.freedesktop.Secret.Service"
ATTRS = ["rediwm-private", "provider-check"]
VALUE = b"synthetic private provider value"


def line(child):
    assert select.select([child.stdout], [], [], 10)[0], "provider timeout"
    return child.stdout.readline().strip()


def run(binary, activatable):
    with tempfile.TemporaryDirectory(prefix="rediwm-provider-test-") as tmp:
        root = Path(tmp)
        address = f"unix:path={root}/bus"
        env = dict(os.environ, HOME=tmp, XDG_RUNTIME_DIR=tmp, XDG_DATA_HOME=tmp,
                   XDG_CONFIG_HOME=tmp, XDG_CACHE_HOME=tmp, DBUS_SESSION_BUS_ADDRESS=address,
                   SECRET_BACKEND="service")
        env.pop("SECRET_SERVICE_BUS_NAME", None)
        services = root / "services"
        services.mkdir()
        if activatable:
            (services / f"{SERVICE}.service").write_text(
                f"[D-BUS Service]\nName={SERVICE}\nExec=/does/not/exist\n")
        config = root / "bus.conf"
        config.write_text(f"""<busconfig><type>session</type>
<listen>{address}</listen><auth>EXTERNAL</auth><servicedir>{services}</servicedir>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>
<allow own="*"/></policy></busconfig>""")
        bus = subprocess.Popen(["dbus-daemon", "--nofork", "--print-address=1",
                                f"--config-file={config}"], stdout=subprocess.PIPE, env=env)
        children = []

        def start(expected):
            child = subprocess.Popen([binary], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            children.append(child)
            assert line(child) == expected
            if expected == b"refused":
                assert child.wait(timeout=5) == 0
            return child

        def command(cmd):
            app.stdin.write(cmd)
            app.stdin.flush()
            assert line(app) == b"ok"

        def client(verb, *args, data=None):
            return subprocess.run(["secret-tool", verb, *args, *ATTRS], input=data,
                                  capture_output=True, env=env, timeout=10)

        def call(member, *args):
            return subprocess.run(["gdbus", "call", "--address", address, "--dest", SERVICE,
                                   "--object-path", PATH, "--method", f"{IFACE}.{member}", *args],
                                  capture_output=True, env=env, timeout=5)

        try:
            assert line(bus).startswith(address.encode())
            if activatable:
                start(b"refused")
                return
            app = start(b"ready")
            start(b"refused")
            vault = root / "rediwm/app-secrets/vault.bin"
            assert call("OpenSession", "plain", "<''>").returncode != 0
            assert call("OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7", "<@ay [0x02]>").returncode == 0
            assert b"IsLocked" in call("SearchItems", "{}").stderr
            command(b"c")
            assert not vault.exists()
            command(b"s")
            assert client("store", "--label=Private test", data=VALUE).returncode == 0
            assert client("lookup").stdout == VALUE
            encrypted = vault.read_bytes()
            assert VALUE not in encrypted and b"synthetic provider test passphrase" not in encrypted
            command(b"l")
            assert call("SearchItems", "{}").returncode != 0
            command(b"r")
            assert b"IsLocked" in call("SearchItems", "{}").stderr
            command(b"w")
            command(b"c")
            assert vault.read_bytes() == encrypted
            command(b"q")
            assert app.wait(timeout=5) == 0
            app = start(b"ready")
            command(b"u")
            assert client("lookup").stdout == VALUE
            assert client("clear").returncode == 0
            assert client("lookup").returncode != 0
            command(b"q")
            assert app.wait(timeout=5) == 0
        finally:
            for child in [*children, bus]:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=5)


if __name__ == "__main__":
    run(sys.argv[1], True)
    run(sys.argv[1], False)
    print("PASS private provider discovery, setup, lock, cancellation and encrypted libsecret round trip")
