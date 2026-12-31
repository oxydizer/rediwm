"""Run the installed worker with a synthetic local editor on private buses only."""
import os
from pathlib import Path
import select
import socket
import struct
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
    with tempfile.TemporaryDirectory(prefix="rediwm-provider-test-", dir=Path.home()) as tmp:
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

        endpoints = []

        def start(expected):
            parent, peer = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            endpoints.append(parent)
            parent.settimeout(10)
            parent.sendall(b"S")
            # Install only the child's endpoint on fd 3 after close_fds.
            trampoline = ("import os,sys; fd=int(sys.argv[1]); os.dup2(fd,3); fd!=3 and os.close(fd); "
                          "os.set_inheritable(3,True); os.execv(sys.argv[2],[sys.argv[2]])")
            with peer:
                child = subprocess.Popen([sys.executable, "-c", trampoline, str(peer.fileno()), binary],
                                         env=env, pass_fds=(peer.fileno(),), stdin=subprocess.DEVNULL)
            children.append(child)
            assert parent.recv(32) == expected
            if expected == b"X":
                assert child.wait(timeout=5) == 0
                parent.close()
            return child, parent

        def command(cmd):
            if cmd == b"q":
                control.close()
                return
            if cmd in (b"B", b"U"):
                control.sendall(cmd)
                assert control.recv(32) == cmd
                return
            control.sendall(b"M")
            offer = control.recv(32)
            assert len(offer) == 10 and offer[0:1] == b"P"
            mode = offer[1]
            assert mode == (0 if cmd == b"s" or not vault.exists() else 1)
            password = b"synthetic provider test passphrase"
            if cmd == b"w":
                password = b"synthetic wrong"
            if cmd == b"c":
                password = b""
            confirm = password if mode == 0 else b""
            header = struct.pack("<8sBB2xQHH", b"RDIPRM\x01\x00", int(cmd != b"c"),
                                 mode, int.from_bytes(offer[2:], "little"), len(password), len(confirm))
            control.sendall(header + password + confirm)
            assert control.recv(32) == (b"F" if cmd == b"w" else b"D")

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
                start(b"X")
                return
            app, control = start(b"R")
            start(b"X")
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
            command(b"B")
            assert call("SearchItems", "{}").returncode != 0
            command(b"U")
            assert b"IsLocked" in call("SearchItems", "{}").stderr
            command(b"w")
            command(b"c")
            assert vault.read_bytes() == encrypted
            command(b"q")
            assert app.wait(timeout=5) == 0
            app, control = start(b"R")
            command(b"u")
            assert client("lookup").stdout == VALUE
            assert client("clear").returncode == 0
            assert client("lookup").returncode != 0
            command(b"q")
            assert app.wait(timeout=5) == 0
        finally:
            for endpoint in endpoints:
                endpoint.close()
            for child in [*children, bus]:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=5)


if __name__ == "__main__":
    run(sys.argv[1], True)
    run(sys.argv[1], False)
    print("PASS private provider discovery, setup, lock, cancellation and encrypted libsecret round trip")
