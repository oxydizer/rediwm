"""Private-bus qualification for a noninstalled, synthetic-only vault daemon."""
import ctypes as C
import os
import re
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


# The test already uses gdbus. Its underlying GIO client lets two persistent
# connections prove Close ownership; it is not linked into the fixture.
class GError(C.Structure):
    _fields_ = [("domain", C.c_uint), ("code", C.c_int), ("message", C.c_char_p)]


def persistent_sessions(address, lock):
    gio = C.CDLL("libgio-2.0.so.0")
    P = C.c_void_p
    S = C.c_char_p
    E = C.POINTER(C.POINTER(GError))
    def bind(name, result, *args):
        fn = getattr(gio, name)
        fn.restype, fn.argtypes = result, args
        return fn
    connect = bind("g_dbus_connection_new_for_address_sync", P, S, C.c_int, P, P, E)
    request = bind("g_dbus_connection_call_sync", P, P, S, S, S, S, P, P, C.c_int, C.c_int, P, E)
    parse = bind("g_variant_parse", P, P, S, P, P, E)
    sink = bind("g_variant_ref_sink", P, P)
    unref = bind("g_variant_unref", None, P)
    render = bind("g_variant_print", P, P, C.c_int)
    free = bind("g_free", None, P)
    error_free = bind("g_error_free", None, C.POINTER(GError))
    close = bind("g_dbus_connection_close_sync", C.c_int, P, P, E)
    object_unref = bind("g_object_unref", None, P)
    def error_text(err):
        if not err:
            return "no GError"
        message = err.contents.message.decode()
        error_free(err)
        return message
    def peer():
        err = C.POINTER(GError)()
        # Explicit private bus address; never the current session bus.
        conn = connect(address.encode(), 1 | 8, None, None, C.byref(err))
        assert conn, error_text(err)
        return conn
    def call(conn, path, iface, member, args="()", expected_error=None):
        err = C.POINTER(GError)()
        parameters = parse(None, args.encode(), None, None, C.byref(err))
        assert parameters, error_text(err)
        parameters = sink(parameters)
        try:
            result = request(conn, SERVICE.encode(), path.encode(), iface.encode(),
                             member.encode(), parameters, None, 0, 2000, None, C.byref(err))
        finally:
            unref(parameters)
        if not result:
            message = error_text(err)
            assert expected_error and expected_error in message, message
            return None
        try:
            assert expected_error is None, "request unexpectedly succeeded"
            printed = render(result, 1)
            try:
                return C.string_at(printed).decode()
            finally:
                free(printed)
        finally:
            unref(result)
    def open_session(conn):
        result = call(conn, ROOT, IFACE, "OpenSession",
                      "('dh-ietf1024-sha256-aes128-cbc-pkcs7', <@ay [0x02]>)")
        matches = re.findall(re.escape(ROOT) + r"/session/[0-9]+", result)
        assert len(matches) == 1, result
        return matches[0]
    session_iface = "org.freedesktop.Secret.Session"
    a = peer()
    b = None
    try:
        b = peer()
        first = open_session(a)
        args = f"([objectpath '{COLLECTION}/1'], objectpath '{first}')"
        call(b, ROOT, IFACE, "GetSecrets", args, expected_error="NoSession")
        encrypted = call(a, ROOT, IFACE, "GetSecrets", args)
        assert COLLECTION + "/1" in encrypted
        assert "synthetic private-bus test value" not in encrypted
        call(b, first, session_iface, "Close", expected_error="NoSession")
        call(a, first, session_iface, "Close")
        call(a, first, session_iface, "Close", expected_error="UnknownMethod")
        second = open_session(a)
        assert second != first
        lock()
        call(a, second, session_iface, "Close", expected_error="UnknownMethod")
        call(b, ROOT, IFACE, "OpenSession",
             "('dh-ietf1024-sha256-aes128-cbc-pkcs7', <@ay [0x02]>)",
             expected_error="IsLocked")
    finally:
        for conn in (b, a):
            if conn:
                close(conn, None, None)
                object_unref(conn)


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
            bad(call(ROOT, IFACE, "OpenSession", "dh-ietf1024-sha256-aes128-cbc-pkcs7", "<@ay []>"), "InvalidArgs")
            bad(call(ROOT, IFACE, "GetSecrets", "@ao []", "objectpath '/'"), "NoSession")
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
                                bad(call(ROOT, IFACE, "OpenSession",
                                         "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                                         "<@ay [0x02]>"), "IsLocked")
                                bad(search(), "IsLocked")
                                bad(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), "IsLocked")
                            else:
                                locked(False)
                                # Sequential, independent peers exceed the entire
                                # session quota only if disconnect retirement works.
                                for _ in range(20):
                                    good(call(ROOT, IFACE, "OpenSession",
                                              "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                                              "<@ay [0x02]>"), ROOT + "/session/")
                                good(search(), COLLECTION + "/1")
                                good(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), COLLECTION + "/1")
                                assert b"synthetic private-bus test value" not in (vault / "vault.bin").read_bytes()
                                persistent_sessions(address, lambda: good(
                                    call(ROOT, IFACE, "Lock", f"[objectpath '{ALIAS}']"), COLLECTION))
                                locked(True)
                                bad(call(ROOT, IFACE, "OpenSession",
                                         "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                                         "<@ay [0x02]>"), "IsLocked")
                                bad(search(), "IsLocked")
                        finally:
                            stop(daemon)
            finally:
                stop(bus)
    print("PASS: durable vault metadata, locked startup, authenticated reopen, collection lock, connection-owned Close, and encrypted synthetic read replies")


if __name__ == "__main__":
    run(sys.argv[1])
