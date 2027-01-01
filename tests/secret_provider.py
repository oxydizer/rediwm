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


def summary(result):
    # Never echo client streams, including libsecret errors with item metadata.
    errors = ("IsLocked", "NoSession", "AccessDenied", "UnknownMethod", "NoSuchObject",
              "ServiceUnknown", "NoReply", "InvalidArgs", "NotSupported", "LimitsExceeded",
              "OutOfMemory", "Failed", "decrypt", "timed out")
    category = next((name for name in errors if name.lower().encode() in result.stderr.lower()),
                    "other" if result.stderr else "none")
    return f"rc={result.returncode} bytes={len(result.stdout)} error={category}"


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
            if expected == b"R":
                existing = (root / "rediwm/app-secrets/vault.bin").exists()
                assert parent.recv(32) == (b"V" if existing else b"A")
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
            if cmd not in (b"w", b"c"):
                assert control.recv(32) == b"V" and vault.exists()

        def client(verb, *args, data=None):
            return subprocess.run(["secret-tool", verb, *args, *ATTRS], input=data,
                                  capture_output=True, env=env, timeout=10)

        def call(member, *args, path=PATH, interface=IFACE):
            return subprocess.run(["gdbus", "call", "--address", address, "--dest", SERVICE,
                                   "--object-path", path, "--method", f"{interface}.{member}", *args],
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
            # GnuTLS exports a sign octet for a full-width public MPI. The
            # synthetic 2^1023 is a valid member of the same DH subgroup.
            canonical = ["0x80"] + ["0x00"] * 127
            for peer in (canonical, ["0x00"] + canonical):
                opened = call("OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                              "<@ay [" + ", ".join(peer) + "]>")
                assert opened.returncode == 0, ("DH sign-octet compatibility", summary(opened))
            invalid = call("OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                           "<@ay [" + ", ".join(["0x01"] + canonical) + "]>")
            assert invalid.returncode != 0, "oversized nonzero public MPI accepted"
            assert b"IsLocked" in call("SearchItems", "{}").stderr
            command(b"c")
            assert not vault.exists()
            command(b"s")
            stored = client("store", "--label=Private test", data=VALUE)
            assert stored.returncode == 0, ("initial store", summary(stored))
            found = client("lookup")
            assert found.returncode == 0 and found.stdout == VALUE, ("initial lookup", summary(found))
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
            lookup = client("lookup")
            if lookup.returncode or lookup.stdout != VALUE:
                # Probe only after the original failure. Never retry the lookup.
                print("restart lookup:", summary(lookup), "worker_exit=", app.poll(),
                      "snapshot_unchanged=", vault.exists() and vault.read_bytes() == encrypted,
                      file=sys.stderr, flush=True)
                if app.poll() is None:
                    try:
                        collection = PATH + "/collection/redi_vault"
                        item = collection + "/1"  # first and only synthetic record
                        props = "org.freedesktop.DBus.Properties"
                        locked = call("Get", "org.freedesktop.Secret.Collection", "Locked",
                                      path=collection, interface=props)
                        matches = call("SearchItems", repr({ATTRS[0]: ATTRS[1]}))
                        route = call("GetAll", "org.freedesktop.Secret.Item", path=item, interface=props)
                        session = call("OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7", "<@ay [0x02]>")
                        print("restart probes:", "collection", summary(locked),
                              "unlocked=", b"<false>" in locked.stdout, "search", summary(matches),
                              "item_found=", item.encode() in matches.stdout, "item_route", summary(route),
                              "session", summary(session), file=sys.stderr, flush=True)
                    except (OSError, subprocess.TimeoutExpired) as err:
                        print("restart probe unavailable:", type(err).__name__, file=sys.stderr)
            assert lookup.stdout == VALUE
            assert lookup.returncode == 0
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
