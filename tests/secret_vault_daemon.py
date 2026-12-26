"""Private-bus qualification for a noninstalled, synthetic-only vault daemon."""
import ctypes as C
import ctypes.util
import hashlib
import hmac
import os
import re
import shutil
import select
import signal
import socket
import struct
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


def synthetic_encrypt(key, value):
    # Only a disposable peer on the fixture bus uses this test helper.
    # Use an independent library call, never place a key on a command line.
    library = os.environ.get("REDIWM_TEST_LIBCRYPTO") or ctypes.util.find_library("crypto")
    assert library, "Independent OpenSSL test library is unavailable"
    crypto = C.CDLL(library)
    P = C.c_void_p
    def bind(name, result, *args):
        fn = getattr(crypto, name)
        fn.restype, fn.argtypes = result, args
        return fn
    create = bind("EVP_CIPHER_CTX_new", P)
    destroy = bind("EVP_CIPHER_CTX_free", None, P)
    aes = bind("EVP_aes_128_cbc", P)
    start = bind("EVP_EncryptInit_ex", C.c_int, P, P, P, C.c_char_p, C.c_char_p)
    update = bind("EVP_EncryptUpdate", C.c_int, P, P, C.POINTER(C.c_int), C.c_char_p, C.c_int)
    finish = bind("EVP_EncryptFinal_ex", C.c_int, P, P, C.POINTER(C.c_int))
    iv = os.urandom(16)
    result = C.create_string_buffer(len(value) + 16)
    first, last = C.c_int(), C.c_int()
    ctx = create()
    assert ctx
    try:
        assert start(ctx, aes(), None, key, iv) == 1
        assert update(ctx, result, C.byref(first), value, len(value)) == 1
        assert finish(ctx, C.byref(result, first.value), C.byref(last)) == 1
        return iv, result.raw[:first.value + last.value]
    finally:
        destroy(ctx)


def persistent_sessions(address, lock, prompt_accept=None, launch_ui=None, wait_reaped=None, lifecycle=None):
    gio = C.CDLL(os.environ.get("REDIWM_TEST_LIBGIO", "libgio-2.0.so.0"))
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
    child = bind("g_variant_get_child_value", P, P, C.c_size_t)
    unwrap = bind("g_variant_get_variant", P, P)
    fixed = bind("g_variant_get_fixed_array", P, P, C.POINTER(C.c_size_t), C.c_size_t)
    string = bind("g_variant_get_string", S, P, C.POINTER(C.c_size_t))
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
    def call(conn, path, iface, member, args="()", expected_error=None, decode=None):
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
            if decode:
                return decode(result)
            printed = render(result, 1)
            try:
                return C.string_at(printed).decode()
            finally:
                free(printed)
        finally:
            unref(result)
    def session_result(result):
        variant = child(result, 0)
        path = child(result, 1)
        public = unwrap(variant)
        try:
            count = C.c_size_t()
            data = fixed(public, C.byref(count), 1)
            assert data and count.value == 128
            public_bytes = C.string_at(data, count.value)
            # Deliberately non-secret test exponent 1: the server public
            # value equals the fixed-width shared value for this test peer.
            prk = hmac.new(bytes(32), public_bytes, hashlib.sha256).digest()
            key = hmac.new(prk, bytes([1]), hashlib.sha256).digest()[:16]
            return string(path, None).decode(), key
        finally:
            unref(public)
            unref(path)
            unref(variant)
    def open_session(conn):
        return call(conn, ROOT, IFACE, "OpenSession",
                    "('dh-ietf1024-sha256-aes128-cbc-pkcs7', <@ay [0x02]>)",
                    decode=session_result)
    def byte_array(value):
        return "[" + ", ".join(f"0x{byte:02x}" for byte in value) + "]"
    def secret_args(path, key, value):
        iv, ciphertext = synthetic_encrypt(key, value)
        return (f"(objectpath '{path}', @ay {byte_array(iv)},"
                f" @ay {byte_array(ciphertext)}, 'application/octet-stream')")
    def write_args(path, key, value, attribute="native-write"):
        properties = ("{'org.freedesktop.Secret.Item.Label': <'Synthetic native write'>,"
                      f" 'org.freedesktop.Secret.Item.Attributes': <{{'fixture': '{attribute}'}}>}}")
        return f"({properties}, {secret_args(path, key, value)}, true)"
    session_iface = "org.freedesktop.Secret.Session"
    a = peer()
    b = None
    try:
        b = peer()
        if lifecycle is not None:
            send, wait_child, reap, submit, submit_then_lock, close_control = lifecycle
            prompt_iface = "org.freedesktop.Secret.Prompt"
            def locked():
                return "<true>" in call(a, ALIAS, PROPS, "Get", f"('{COLLECTION_IFACE}', 'Locked')")
            def offer():
                response = call(a, ROOT, IFACE, "Unlock", f"([objectpath '{ALIAS}'],)")
                found = re.findall(re.escape(ROOT) + r"/prompt/[0-9]+", response)
                assert len(found) == 1, response
                call(a, found[0], prompt_iface, "Prompt", "('',)")
                return found[0], wait_child(found[0])
            def open_must_stay_locked():
                call(a, ROOT, IFACE, "OpenSession",
                     "('dh-ietf1024-sha256-aes128-cbc-pkcs7', <@ay [0x02]>)",
                     expected_error="IsLocked")
            def authenticate(previous):
                good_prompt, good_pid = offer()
                assert good_prompt != previous
                submit(good_prompt)
                deadline = time.monotonic() + 15
                while locked() and time.monotonic() < deadline:
                    time.sleep(.025)
                assert not locked(), "new local synthetic authentication did not unlock"
                reap(good_pid)
                return good_prompt
            assert locked()
            call(a, ROOT, IFACE, "Unlock", f"([objectpath '{ALIAS}'],)", expected_error="AccessDenied")
            send(1)  # verified desktop ready; not an unlock
            assert locked()
            open_must_stay_locked()
            retired_prompt, retired_pid = offer()
            submit_then_lock(retired_prompt)  # real prompt frame and trusted lock both queued before dispatch
            assert locked()
            reap(retired_pid)
            call(a, retired_prompt, prompt_iface, "Prompt", "('',)", expected_error="UnknownMethod")
            call(a, ROOT, IFACE, "Unlock", f"([objectpath '{ALIAS}'],)", expected_error="AccessDenied")
            send(1)
            assert locked()
            open_must_stay_locked()

            # The model deliberately refuses OpenSession on a locked vault.
            # Establish real session/item routes only after fresh local
            # authentication, then prove both lock and suspend retire them.
            previous_prompt = retired_prompt
            previous_session = None
            item_path = COLLECTION + "/1"
            for event in (2, 3):  # verified screen lock, then suspend
                previous_prompt = authenticate(previous_prompt)
                call(a, item_path, PROPS, "Get", "('org.freedesktop.Secret.Item', 'Label')")
                session, _ = open_session(a)
                assert session != previous_session
                previous_session = session
                send(event)
                assert locked()
                call(a, item_path, PROPS, "Get", "('org.freedesktop.Secret.Item', 'Label')", expected_error="UnknownMethod")
                call(a, session, session_iface, "Close", expected_error="UnknownMethod")
                send(1)
                assert locked(), "resume unlocked without local consent"
                open_must_stay_locked()
            _, final_pid = offer()
            close_control()  # supervisor EOF while a real child exists
            reap(final_pid)
            return
        if prompt_accept is not None:
            signal_type = C.CFUNCTYPE(None, P, S, S, S, S, P, P)
            subscribe = bind("g_dbus_connection_signal_subscribe", C.c_uint,
                             P, S, S, S, S, S, C.c_int, signal_type, P, P)
            unsubscribe = bind("g_dbus_connection_signal_unsubscribe", None, P, C.c_uint)
            iterate = bind("g_main_context_iteration", C.c_int, P, C.c_int)
            prompt_iface = "org.freedesktop.Secret.Prompt"
            received, foreign = [], []
            def callback_for(target):
                @signal_type
                def callback(_conn, _sender, _path, _iface, _member, params, _data):
                    printed = render(params, 1)
                    try:
                        target.append(C.string_at(printed).decode())
                    finally:
                        free(printed)
                return callback
            owner_cb = callback_for(received)
            foreign_cb = callback_for(foreign)

            def offer(owner=a):
                response = call(owner, ROOT, IFACE, "Unlock", f"([objectpath '{ALIAS}'],)")
                found = re.findall(re.escape(ROOT) + r"/prompt/[0-9]+", response)
                assert len(found) == 1, response
                return found[0]

            def completion(path, member, arguments, dismissed, cancel_after_start=None):
                first_sub = subscribe(a, SERVICE.encode(), prompt_iface.encode(), b"Completed", path.encode(), None, 0, owner_cb, None, None)
                second_sub = subscribe(b, SERVICE.encode(), prompt_iface.encode(), b"Completed", path.encode(), None, 0, foreign_cb, None, None)
                try:
                    call(a, path, prompt_iface, member, arguments)
                    if launch_ui is not None and member == "Prompt":
                        # Prompt() returns before input; the daemon remains
                        # responsive and the store stays locked.
                        assert "<true>" in call(a, ALIAS, PROPS, "Get", f"('{COLLECTION_IFACE}', 'Locked')")
                        call(a, path, prompt_iface, "Prompt", arguments, expected_error="LimitsExceeded")
                        if cancel_after_start == "dismiss":
                            call(a, path, prompt_iface, "Dismiss")
                        elif cancel_after_start == "lock":
                            call(b, ROOT, IFACE, "Lock", f"([objectpath '{ALIAS}'],)")
                        else:
                            launch_ui()
                    deadline = time.monotonic() + (65.0 if launch_ui is not None else 2.0)
                    while time.monotonic() < deadline and not received:
                        while iterate(None, 0):
                            pass
                        time.sleep(.01)
                    assert len(received) == 1, received
                    assert received[0].startswith("(true," if dismissed else "(false,"), received
                    if not dismissed:
                        assert COLLECTION in received[0], received
                    while iterate(None, 0):
                        pass
                    assert not foreign, foreign
                    received.clear()
                finally:
                    unsubscribe(a, first_sub)
                    unsubscribe(b, second_sub)

            if launch_ui is None:
                first_prompt = offer()
                call(b, first_prompt, prompt_iface, "Dismiss", expected_error="NoSuchObject")
                completion(first_prompt, "Dismiss", "()", True)
                call(a, first_prompt, prompt_iface, "Dismiss", expected_error="UnknownMethod")
                next_prompt = offer()
                assert next_prompt != first_prompt
            elif wait_reaped is not None:
                cancelled = offer()
                completion(cancelled, "Prompt", "('',)", True, cancel_after_start="dismiss")
                wait_reaped(1)
                locked_prompt = offer()
                assert locked_prompt != cancelled
                completion(locked_prompt, "Prompt", "('',)", True, cancel_after_start="lock")
                wait_reaped(2)

                # Disconnect the original requesting peer while the child
                # exists. Another peer must not inherit the retired request.
                departing = peer()
                try:
                    abandoned = offer(departing)
                    assert abandoned != locked_prompt
                    call(departing, abandoned, prompt_iface, "Prompt", "('',)")
                    call(b, abandoned, prompt_iface, "Dismiss", expected_error="NoSuchObject")
                    assert close(departing, None, None)
                    object_unref(departing)
                    departing = None
                    wait_reaped(3)
                    call(a, abandoned, prompt_iface, "Dismiss", expected_error="UnknownMethod")
                finally:
                    if departing:
                        close(departing, None, None)
                        object_unref(departing)
                next_prompt = offer()
                assert next_prompt not in (cancelled, locked_prompt, abandoned)
            else:
                # An inherited fixture pipe is one-shot, bound to generation 1.
                next_prompt = offer()
                assert next_prompt.endswith("/1"), next_prompt
            call(b, next_prompt, prompt_iface, "Prompt", "('',)", expected_error="NoSuchObject")
            completion(next_prompt, "Prompt", "('',)", not prompt_accept)
            call(a, next_prompt, prompt_iface, "Dismiss", expected_error="UnknownMethod")
            state_value = call(a, ALIAS, PROPS, "Get", f"('{COLLECTION_IFACE}', 'Locked')")
            assert ("<false>" if prompt_accept else "<true>") in state_value, state_value
            if prompt_accept:
                call(a, COLLECTION + "/1", PROPS, "Get", "('org.freedesktop.Secret.Item', 'Label')")
            return
        first, key = open_session(a)
        args = f"([objectpath '{COLLECTION}/1'], objectpath '{first}')"
        call(b, ROOT, IFACE, "GetSecrets", args, expected_error="NoSession")
        encrypted = call(a, ROOT, IFACE, "GetSecrets", args)
        assert COLLECTION + "/1" in encrypted
        assert "synthetic private-bus test value" not in encrypted
        first_write = write_args(first, key, b"synthetic native write 1")
        call(b, ALIAS, COLLECTION_IFACE, "CreateItem", first_write, expected_error="NoSession")
        created = call(a, ALIAS, COLLECTION_IFACE, "CreateItem", first_write)
        assert COLLECTION + "/2" in created, created
        replaced = call(a, ALIAS, COLLECTION_IFACE, "CreateItem",
                        write_args(first, key, b"synthetic native write 2"))
        assert COLLECTION + "/2" in replaced, replaced
        item_iface = "org.freedesktop.Secret.Item"
        item_path = COLLECTION + "/2"
        label = call(a, item_path, PROPS, "Get", f"('{item_iface}', 'Label')")
        assert "Synthetic native write" in label
        call(a, item_path, PROPS, "Set", f"('{item_iface}', 'Label', <'Renamed synthetic native item'>)")
        call(a, item_path, PROPS, "Set", f"('{item_iface}', 'Attributes', <{{'fixture': 'native-write', 'edited': 'yes'}}>)")
        properties = call(a, item_path, PROPS, "GetAll", f"('{item_iface}',)")
        assert "Renamed synthetic native item" in properties and "'edited': 'yes'" in properties, properties
        assert "'Created': <uint64 " in properties and "'Modified': <uint64 " in properties, properties
        xml = call(a, item_path, "org.freedesktop.DBus.Introspectable", "Introspect")
        assert "GetSecret" in xml and "Modified" in xml and "Renamed synthetic native item" not in xml, xml
        call(a, item_path, PROPS, "Set", f"('{item_iface}', 'Locked', <false>)", expected_error="PropertyReadOnly")
        call(b, item_path, item_iface, "GetSecret", f"(objectpath '{first}',)", expected_error="NoSession")
        item_reply = call(a, item_path, item_iface, "GetSecret", f"(objectpath '{first}',)")
        assert first in item_reply
        update_args = f"({secret_args(first, key, b'synthetic individual update')},)"
        call(b, item_path, item_iface, "SetSecret", update_args, expected_error="NoSession")
        call(a, item_path, item_iface, "SetSecret", update_args)
        props = call(a, item_path, PROPS, "GetAll", f"('{item_iface}',)")
        assert "Renamed synthetic native item" in props and "'edited': 'yes'" in props, props
        call(a, item_path, PROPS, "Set", f"('{item_iface}', 'Attributes', <{{'fixture': 'native-write'}}>)")
        temporary = call(a, ALIAS, COLLECTION_IFACE, "CreateItem",
                         write_args(first, key, b"synthetic temporary item", "native-delete"))
        ids = re.findall(re.escape(COLLECTION) + r"/[0-9]+", temporary)
        assert len(ids) == 1
        call(a, ids[0], item_iface, "Delete")
        call(a, ids[0], item_iface, "GetSecret", f"(objectpath '{first}',)", expected_error="UnknownMethod")
        call(b, first, session_iface, "Close", expected_error="NoSession")
        call(a, first, session_iface, "Close")
        call(a, first, session_iface, "Close", expected_error="UnknownMethod")
        second, _ = open_session(a)
        assert second != first
        lock()
        call(a, second, session_iface, "Close", expected_error="UnknownMethod")
        call(a, item_path, PROPS, "Get", f"('{item_iface}', 'Label')", expected_error="UnknownMethod")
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
                for mode in ("--seed", "--locked", "--locked-prompt-accept", "--reopen"):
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
                            if mode in ("--locked", "--locked-prompt-accept"):
                                locked(True)
                                all_props = call(ALIAS, PROPS, "GetAll", COLLECTION_IFACE)
                                good(all_props, "Locked")
                                assert "Items" not in all_props.stdout, all_props.stdout
                                bad(call(ROOT, IFACE, "OpenSession",
                                         "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                                         "<@ay [0x02]>"), "IsLocked")
                                bad(search(), "IsLocked")
                                bad(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), "IsLocked")
                                persistent_sessions(address, None, prompt_accept=mode == "--locked-prompt-accept")
                                locked(mode == "--locked")
                            else:
                                locked(False)
                                dates = call(ALIAS, PROPS, "GetAll", COLLECTION_IFACE)
                                good(dates, "'Created': <uint64 ")
                                good(dates, "'Modified': <uint64 ")
                                # Sequential, independent peers exceed the entire
                                # session quota only if disconnect retirement works.
                                for _ in range(20):
                                    good(call(ROOT, IFACE, "OpenSession",
                                              "dh-ietf1024-sha256-aes128-cbc-pkcs7",
                                              "<@ay [0x02]>"), ROOT + "/session/")
                                good(search(), COLLECTION + "/1")
                                good(call(ALIAS, PROPS, "Get", COLLECTION_IFACE, "Items"), COLLECTION + "/1")
                                assert b"synthetic private-bus test value" not in (vault / "vault.bin").read_bytes()
                                if mode == "--reopen":
                                    good(call(ROOT, IFACE, "SearchItems", "{'fixture': 'native-write'}"), COLLECTION + "/2")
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
    print("PASS: durable vault metadata, locked startup, authenticated reopen, collection lock, connection-owned Close, and encrypted synthetic reads, writes, item metadata edits, individual item retirement and owner-scoped prompt completion")


def run_graphical(binary, ui):
    """Connect a real test dialog to the private fixture's owner-bound prompt."""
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
        def stop(child):
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        def ready(child):
            for _ in range(100):
                assert child.poll() is None, "private fixture exited"
                result = subprocess.run(
                    ["gdbus", "call", "--address", address, "--dest", SERVICE,
                     "--object-path", ROOT, "--method", IFACE + ".ReadAlias", "default",
                     "--timeout", "2"], capture_output=True, text=True, timeout=4)
                if result.returncode == 0:
                    assert COLLECTION in result.stdout
                    return
                time.sleep(.025)
            raise AssertionError("private fixture was not ready")
        read_fd, write_fd = os.pipe()
        status_r, status_w = os.pipe()
        for fd in (read_fd, write_fd, status_r, status_w):
            os.set_blocking(fd, False)
        seed = daemon = dialog = bus = None
        try:
            bus = subprocess.Popen(["dbus-daemon", "--nofork", f"--config-file={conf}"], env=env)
            for _ in range(100):
                if (root / "bus").exists():
                    break
                assert bus.poll() is None
                time.sleep(.025)
            assert (root / "bus").exists()
            base = [binary, "--fixture-bus", address, "--fixture-dir", vault]
            seed = subprocess.Popen(base + ["--seed"], env=env)
            ready(seed)
            stop(seed)
            daemon = subprocess.Popen(base + ["--locked-prompt-pipe", "--input-fd", str(read_fd),
                                              "--status-fd", str(status_w)],
                                      env=env, pass_fds=(read_fd, status_w))
            os.close(read_fd)
            read_fd = -1
            os.close(status_w)
            status_w = -1
            ready(daemon)

            def launch_ui():
                nonlocal dialog, write_fd, status_r
                print("Use only the disposable passphrase 'synthetic private-bus vault password'.", flush=True)
                dialog = subprocess.Popen(
                    [ui, "--synthetic-prompt-pipe", str(write_fd), "--unlock", "--status-fd", str(status_r)],
                    pass_fds=(write_fd, status_r), stdin=subprocess.DEVNULL)
                os.close(write_fd)
                write_fd = -1
                os.close(status_r)
                status_r = -1
            persistent_sessions(address, None, prompt_accept=True, launch_ui=launch_ui)
            assert dialog is not None
            print("Close the dialog after the confirmed result.", flush=True)
            assert dialog.wait(timeout=15) == 0
            print("PASS: graphical unlock completed by the private daemon for its original request owner")
        finally:
            for fd in (read_fd, write_fd, status_r, status_w):
                if fd >= 0:
                    os.close(fd)
            for child in (dialog, daemon, seed, bus):
                stop(child)


def run_owned_graphical(binary, ui):
    """Dismissal, lock and disconnect before a new real graphical unlock."""
    with tempfile.TemporaryDirectory(prefix="rediwm-vault-daemon-") as directory:
        root = Path(directory)
        vault = root / "vault"
        vault.mkdir(mode=0o700)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
                   XDG_CACHE_HOME=str(root / "cache"), XDG_STATE_HOME=str(root / "state"))
        display = Path(os.environ["WAYLAND_DISPLAY"])
        if not display.is_absolute():
            display = Path(os.environ["XDG_RUNTIME_DIR"]) / display
        env["WAYLAND_DISPLAY"] = str(display)
        env.pop("WAYLAND_SOCKET", None)
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        address = f"unix:path={root / 'bus'}"
        conf = root / "bus.conf"
        conf.write_text(f"""<busconfig>
<type>session</type><listen>{address}</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>""")
        def stop(child):
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        def ready(child):
            for _ in range(100):
                assert child.poll() is None, "private fixture exited"
                reply = subprocess.run(
                    ["gdbus", "call", "--address", address, "--dest", SERVICE,
                     "--object-path", ROOT, "--method", IFACE + ".ReadAlias", "default",
                     "--timeout", "2"], capture_output=True, text=True, timeout=4)
                if reply.returncode == 0:
                    assert COLLECTION in reply.stdout
                    return
                time.sleep(.025)
            raise AssertionError("private fixture was not ready")
        seed = daemon = bus = None
        log = root / "owned.log"
        try:
            bus = subprocess.Popen(["dbus-daemon", "--nofork", f"--config-file={conf}"], env=env)
            for _ in range(100):
                if (root / "bus").exists():
                    break
                assert bus.poll() is None
                time.sleep(.025)
            assert (root / "bus").exists()
            base = [binary, "--fixture-bus", address, "--fixture-dir", vault]
            seed = subprocess.Popen(base + ["--seed"], env=env)
            ready(seed)
            stop(seed)
            with log.open("wb") as output:
                daemon = subprocess.Popen(base + ["--locked-prompt-child", str(Path(ui).resolve())],
                                          env=env, stdout=output, stderr=subprocess.STDOUT)
            ready(daemon)

            def wait_reaped(count):
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    assert daemon.poll() is None, "fixture exited before reaping child"
                    if log.read_text().count("synthetic prompt child reaped (collected)") >= count:
                        return
                    time.sleep(.025)
                raise AssertionError("daemon did not collect its prompt child")

            def announce():
                print("Use only the disposable passphrase 'synthetic private-bus vault password'.", flush=True)
                print("Wait for the confirmed result, then close the dialog.", flush=True)
            persistent_sessions(address, None, prompt_accept=True, launch_ui=announce,
                                wait_reaped=wait_reaped)
            wait_reaped(4)
            print("PASS: daemon-owned dismiss, lock, disconnect, reaping and graphical unlock on a new generation")
        finally:
            for child in (daemon, seed, bus):
                stop(child)
            if log.exists():
                print(log.read_text(), end="")


def run_libsecret(binary):
    """Real libsecret, encrypted sessions, and durable synthetic records."""
    if shutil.which("secret-tool") is None:
        raise SystemExit("Install libsecret (secret-tool) to qualify the encrypted fixture.")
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
        # No activation entries, ordinary session bus, real account or real secrets.
        client_env = dict(env, DBUS_SESSION_BUS_ADDRESS=address,
                          SECRET_BACKEND="service", SECRET_SERVICE_BUS_NAME=SERVICE)
        attrs = ["rediwm-fixture", "encrypted-libsecret"]
        first = b"synthetic libsecret record one"
        second = b"synthetic libsecret record two"
        def client(args, value=None):
            return subprocess.run(["secret-tool", *args], env=client_env,
                                  input=value, capture_output=True, timeout=10)
        def success(result, label):
            assert result.returncode == 0, f"{label} failed: {result.stderr.decode(errors='replace')}"
        def lookup(expected):
            result = client(["lookup", *attrs])
            success(result, "lookup")
            assert result.stdout == expected, "libsecret returned the wrong synthetic value"
        def call(path, interface, member, *args):
            return subprocess.run(["gdbus", "call", "--address", address, "--dest", SERVICE,
                                   "--object-path", path, "--method", f"{interface}.{member}",
                                   "--timeout", "2", *args], capture_output=True, text=True, timeout=4)
        def stop(child):
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        def start(mode):
            child = subprocess.Popen([binary, "--fixture-bus", address, "--fixture-dir", vault, mode], env=env)
            try:
                for _ in range(100):
                    assert child.poll() is None, "private encrypted fixture exited"
                    result = call(ROOT, IFACE, "ReadAlias", "default")
                    if result.returncode == 0:
                        assert COLLECTION in result.stdout
                        return child
                    time.sleep(.025)
                raise AssertionError("private fixture was not ready")
            except BaseException:
                stop(child)
                raise
        daemon = bus = None
        try:
            bus = subprocess.Popen(["dbus-daemon", "--nofork", f"--config-file={conf}"], env=env)
            for _ in range(100):
                if (root / "bus").exists():
                    break
                assert bus.poll() is None
                time.sleep(.025)
            assert (root / "bus").exists()
            daemon = start("--seed")
            rejected = call(ROOT, IFACE, "OpenSession", "plain", "<''>")
            assert rejected.returncode != 0 and "NotSupported" in rejected.stderr
            absent = client(["lookup", *attrs])
            assert absent.returncode != 0 and not absent.stdout, "unexpected pre-existing synthetic record"
            success(client(["store", "--label=Synthetic encrypted fixture", *attrs], first), "store")
            lookup(first)
            success(client(["store", "--label=Synthetic encrypted replacement", *attrs], second), "replace")
            lookup(second)
            encrypted = (vault / "vault.bin").read_bytes()
            assert first not in encrypted and second not in encrypted, "fixture plaintext present on disk"
            stop(daemon)
            daemon = start("--reopen")
            lookup(second)
            success(client(["clear", *attrs]), "clear")
            missing = client(["lookup", *attrs])
            assert missing.returncode != 0 and not missing.stdout, "cleared fixture record still returned"
            stop(daemon)
            daemon = start("--reopen")
            missing = client(["lookup", *attrs])
            assert missing.returncode != 0 and not missing.stdout, "deleted fixture record reappeared after reopen"
            print("PASS: encrypted real libsecret store, lookup, replacement, restart, clear and durable deletion")
        finally:
            stop(daemon)
            stop(bus)


def run_controlled(binary, supervisor=None, session_loop=False):
    """Actual fixture exec + owned headless prompt on an isolated private bus."""
    if not Path("/proc/self/fd").exists():
        raise SystemExit("Controlled fixture FD custody test needs procfs.")
    with tempfile.TemporaryDirectory(prefix="rediwm-vault-daemon-") as directory:
        root = Path(directory)
        vault = root / "vault"
        vault.mkdir(mode=0o700)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
                   XDG_CACHE_HOME=str(root / "cache"), XDG_STATE_HOME=str(root / "state"))
        for name in ("WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY", "DBUS_SESSION_BUS_ADDRESS"):
            env.pop(name, None)
        address = f"unix:path={root / 'bus'}"
        conf = root / "bus.conf"
        services = root / "services"
        services.mkdir()
        conf.write_text(f"""<busconfig>
<type>session</type><listen>{address}</listen><auth>EXTERNAL</auth><servicedir>{services}</servicedir>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>""")
        # Existing fixture spawn adapter allows exactly this basename. This
        # executable is disposable, headless, and knows only the seeded test
        # password; it is never installed or used for a live prompt.
        prompt = root / "rediwm-secret-prompt-ui-fixture"
        prompt.write_text(f"#!{sys.executable}\n" + r'''
import os, stat, struct, sys, time
from pathlib import Path
root = Path(os.environ["XDG_RUNTIME_DIR"])
generation = int(sys.argv[-1])
assert sys.argv[1:-1] == ["--synthetic-prompt-pipe", "3", "--unlock", "--status-fd", "4", "--managed-generation"]
assert stat.S_ISFIFO(os.fstat(3).st_mode) and stat.S_ISFIFO(os.fstat(4).st_mode)
extra = []
for value in os.listdir("/proc/self/fd"):
    fd = int(value)
    if fd <= 4:
        continue
    try:
        os.fstat(fd)
    except OSError:
        continue
    extra.append(fd)
assert not extra, extra
marker = root / ("child-" + str(generation))
tmp = marker.with_suffix(".tmp")
tmp.write_text(str(os.getpid()))
tmp.replace(marker)
trigger = root / ("submit-" + str(generation))
deadline = time.monotonic() + 30
while not trigger.exists() and time.monotonic() < deadline:
    time.sleep(.01)
if not trigger.exists():
    raise SystemExit(2)
password = b"synthetic private-bus vault password"
frame = struct.pack("<8sBB2xQHH", b"RDIPRM\x01\x00", 1, 1, generation, len(password), 0) + password
assert os.write(3, frame) == len(frame)
os.close(3)
(root / ("sent-" + str(generation))).touch()
while time.monotonic() < deadline:
    try:
        if os.read(4, 128):
            break
        raise SystemExit(3)
    except BlockingIOError:
        time.sleep(.01)
os.close(4)
''')
        prompt.chmod(0o700)
        compositor = root / "rediwm-secret-compositor-fixture"
        if session_loop:
            compositor.write_text(f"#!{sys.executable}\n" + r'''
import os, resource, signal, socket, struct
from pathlib import Path
root = Path(os.environ["XDG_RUNTIME_DIR"])
fd = int(os.environ["REDIWM_SESSION_FD"])
assert fd >= 3
channel = socket.socket(fileno=fd)
assert channel.type == socket.SOCK_SEQPACKET
if (root / "restart-expected").exists():
    # A fresh child, not a new authority source; provider must stay retired.
    assert os.environ.get("REDIWM_SECRET_LIFECYCLE") is None
    assert channel.recv(32) == b"lock", "replacement compositor received no lock fence"
    ready = b'{"WAYLAND_DISPLAY":"synthetic-only","XDG_CURRENT_DESKTOP":"rediwm"}'
    assert channel.send(ready) == len(ready)
    assert channel.recv(32) == b"ready"
    (root / "restart-observed").touch()
    assert os.read(0, 1) == b""
    channel.close()
    raise SystemExit(0)
assert os.environ.get("REDIWM_SECRET_LIFECYCLE") == "1"
# Emulate exactly the private compositor readiness exchange, not a public
# command or logind identity. Before authority, even an explicit unlock
# report must not make a prompt possible.
def report(packet):
    assert channel.send(packet) == len(packet)
def fresh_response():
    report(b"secret-authority-request")
    packet = channel.recv(64)
    magic, version, kind, lease, publication, serial, nonce = struct.unpack("<4sBB2xQQQ16s", packet)
    assert magic == b"RDAU" and version == 1 and kind == 1
    assert lease and publication and serial and any(nonce)
    return struct.pack("<4sBB2xQQQ16s", magic, version, 2, lease, publication, serial, nonce)

def establish_authority():
    response = fresh_response()
    report(response)
    return response

report(b'{"WAYLAND_DISPLAY":"synthetic-only","XDG_CURRENT_DESKTOP":"rediwm"}')
assert channel.recv(32) == b"ready"
report(b"unlocked")
if os.environ.get("REDIWM_FIXTURE_DELAY_AUTHORITY") == "1":
    assert os.read(0, 1) == b"\x16"
last_response = establish_authority()
authorized = True
while True:
    value = os.read(0, 1)
    if not value or value == b"\x04":
        break
    if value == b"\x07":
        channel.shutdown(socket.SHUT_WR)
        continue
    if value == b"\x08":
        report(b"x" * 16385)  # one byte beyond supervisor packet buffer
        continue
    if value == b"\x0b":
        report(b'{"WAYLAND_DISPLAY":"synthetic-only","XDG_CURRENT_DESKTOP":"rediwm"}')
        assert channel.recv(32) == b"ready"
        report(b"unlocked")
        authorized = False
        (root / "republished").touch()
        continue
    if value == b"\x0c":
        last_response = establish_authority()
        authorized = True
        continue
    if value == b"\x0d":
        # A stale response from a previous publication cannot pay the new
        # challenge, even with the same selected login and same lease.
        old = last_response
        report(b'{"WAYLAND_DISPLAY":"synthetic-only","XDG_CURRENT_DESKTOP":"rediwm"}')
        assert channel.recv(32) == b"ready"
        response = fresh_response()
        assert response != old
        report(old)
        continue
    if value == b"\x0e":
        report(last_response)  # one-use replay
        continue
    if value in (b"\x0f", b"\x10", b"\x12"):
        report(b"locked")
        report(b"unlocked")  # bare unlock cannot authorize an old grant
        response = bytearray(fresh_response())
        if value == b"\x0f":
            response[8] ^= 1  # wrong lease generation
        elif value == b"\x10":
            response[32] ^= 1  # wrong nonce
        else:
            response = response[:-1]  # short positive packet
        report(response)
        continue
    if value == b"\x11":
        report(b"secret-authority-ready")  # retired generationless protocol
        continue
    if value == b"\x13":
        report(b"locked")
        report(last_response)  # proof was revoked by lock
        continue
    if value in (b"\x14", b"\x15"):
        report(b"locked")
        report(b"unlocked")
        response = fresh_response()
        # Revoke a pending challenge before the independent observation
        # could arrive: delayed positive work cannot resurrect authority.
        report(b"locked" if value == b"\x14" else b"secret-suspended")
        report(b"unlocked")
        report(response)
        continue
    if value == b"\x0a":
        # Leave a stale unlocked report queued, lose the channel as the
        # actual failed lock-report path does, then crash without a lock.
        report(b"unlocked")
        (root / "restart-expected").touch()
        channel.shutdown(socket.SHUT_WR)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        os.kill(os.getpid(), signal.SIGABRT)
        raise AssertionError("SIGABRT did not terminate fixture")
    if value == b"\x09":
        report(b"secret-retire-barrier")
        channel.settimeout(8)
        reply = channel.recv(128)
        channel.settimeout(None)
        if reply == b"secret-retired":
            provider, prompt = map(int, (root / "barrier-processes").read_text().split())
            # Check at receipt, not later after an eventual cleanup wait.
            assert not Path(f"/proc/{provider}").exists()
            assert not Path(f"/proc/{prompt}").exists()
            try:
                os.killpg(provider, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError("provider group survived positive retirement receipt")
        temporary = root / "barrier-reply.tmp"
        temporary.write_bytes(reply)
        temporary.replace(root / "barrier-reply")
        continue
    packets = {1: b"unlocked", 2: b"locked", 3: b"secret-suspended",
               5: b"secret-authority-lost", 6: b"secret-session-ended"}
    if value == b"\x01" and not authorized:
        # Start a fresh independent synthetic observation only after an
        # explicit unlock report; this first report cannot grant access.
        report(b"unlocked")
        last_response = establish_authority()
        authorized = True
    report(packets[value[0]])
    if value in (b"\x02", b"\x03"):
        authorized = False
    if value == b"\x06":
        break
channel.close()
''')
            compositor.chmod(0o700)
        def stop(child):
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        def ready(child):
            for _ in range(100):
                assert child.poll() is None, "controlled fixture exited before ready"
                reply = subprocess.run(
                    ["gdbus", "call", "--address", address, "--dest", SERVICE,
                     "--object-path", ROOT, "--method", IFACE + ".ReadAlias", "default", "--timeout", "2"],
                    capture_output=True, text=True, timeout=4)
                if reply.returncode == 0:
                    assert COLLECTION in reply.stdout
                    return
                time.sleep(.025)
            raise AssertionError("controlled fixture was not ready")
        bus = seed = daemon = None
        parent = inherited = None
        log = root / "controlled.log"
        supervisor_args = None
        if supervisor is not None:
            supervisor_args = [supervisor, "--fixture-bus", address, "--fixture-dir", str(vault),
                               "--provider", str(Path(binary).resolve()), "--prompt", str(prompt)]
        def assert_disabled(mode):
            result = subprocess.run(supervisor_args + ["--mode", mode], env=env,
                                    capture_output=True, text=True, timeout=20)
            assert result.returncode == 0 and result.stdout.strip() == "SUPERVISOR_DISABLED", result
        def assert_child_refused():
            # Independently exercise the child's fresh negative-probe gate,
            # not just the parent's earlier absence check.
            sender, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            try:
                result = subprocess.run([binary, "--fixture-bus", address, "--fixture-dir", str(vault),
                                         "--locked-prompt-controlled", str(prompt), "--lifecycle-fd", str(endpoint.fileno())],
                                        env=env, pass_fds=(endpoint.fileno(),), capture_output=True, text=True, timeout=35)
                assert result.returncode != 0 and "ProviderUnavailable" in result.stderr, result
            finally:
                sender.close()
                endpoint.close()
        def reload_services():
            reply = subprocess.run(["gdbus", "call", "--address", address, "--dest", "org.freedesktop.DBus",
                                    "--object-path", "/org/freedesktop/DBus",
                                    "--method", "org.freedesktop.DBus.ReloadConfig"],
                                   capture_output=True, text=True, timeout=5)
            assert reply.returncode == 0, reply
        def activatable():
            reply = subprocess.run(["gdbus", "call", "--address", address, "--dest", "org.freedesktop.DBus",
                                    "--object-path", "/org/freedesktop/DBus",
                                    "--method", "org.freedesktop.DBus.ListActivatableNames"],
                                   capture_output=True, text=True, timeout=5)
            assert reply.returncode == 0, reply
            return SERVICE in reply.stdout
        def receipt(child, timeout=5):
            # A dedicated pipe is owned solely by the supervisor. Do not
            # infer packet delivery from a shared seekable diagnostic file.
            deadline = time.monotonic() + timeout
            line = bytearray()
            while len(line) < 128:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([child.stdout], [], [], remaining)[0]:
                    raise AssertionError(f"supervisor receipt timed out: {bytes(line)!r}")
                byte = os.read(child.stdout.fileno(), 1)
                if not byte:
                    raise AssertionError(f"supervisor closed receipt pipe: {bytes(line)!r}")
                if byte == b"\n":
                    return line.decode("ascii")
                line.extend(byte)
            raise AssertionError("oversized supervisor receipt")
        def start_supervised():
            with log.open("wb") as output:
                mode_args = ["--mode", "session_loop", "--compositor", str(compositor)] if session_loop else ["--mode", "enabled"]
                child = subprocess.Popen(supervisor_args + mode_args, env=env,
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=output,
                                         bufsize=0)
            try:
                found = re.fullmatch(r"SUPERVISED ([0-9]+)", receipt(child, timeout=20))
                ready(child)
                if session_loop:
                    authority = receipt(child, timeout=10)
                    assert authority == "AUTHORITY_READY", authority
                assert found, "supervisor did not report its owned child"
                pid = int(found[1])
                reply = subprocess.run(["gdbus", "call", "--address", address, "--dest", "org.freedesktop.DBus",
                                        "--object-path", "/org/freedesktop/DBus",
                                        "--method", "org.freedesktop.DBus.GetConnectionUnixProcessID", SERVICE],
                                       capture_output=True, text=True, timeout=5)
                assert reply.returncode == 0 and re.search(r"\b" + str(pid) + r"\b", reply.stdout), reply
                return child, pid
            except BaseException:
                child.stdin.close()
                stop(child)
                child.stdout.close()
                raise
        try:
            if supervisor is not None:
                # Missing explicit bus is unknown, not provider absence.
                assert_disabled("enabled")
            bus = subprocess.Popen(["dbus-daemon", "--nofork", f"--config-file={conf}"], env=env)
            for _ in range(100):
                if (root / "bus").exists():
                    break
                assert bus.poll() is None
                time.sleep(.025)
            assert (root / "bus").exists()
            base = [binary, "--fixture-bus", address, "--fixture-dir", vault]
            if supervisor is not None:
                for mode in ("disabled", "unverified", "unqualified", "conflict"):
                    assert_disabled(mode)
            seed = subprocess.Popen(base + ["--seed"], env=env)
            ready(seed)
            if supervisor is not None:
                assert_disabled("enabled")  # preserve the running owner
                assert_child_refused()
                ready(seed)
            stop(seed)
            if supervisor is None:
                parent, inherited = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
                with log.open("wb") as output:
                    daemon = subprocess.Popen(base + ["--locked-prompt-controlled", str(prompt),
                                              "--lifecycle-fd", str(inherited.fileno())],
                                              env=env, pass_fds=(inherited.fileno(),), stdout=output,
                                              stderr=subprocess.STDOUT)
                inherited.close()
                inherited = None
                ready(daemon)
                provider_pid = daemon.pid
            else:
                # An activatable provider is not missing. Never call it.
                activation_marker = root / "unexpected-activation"
                activation_program = root / "activation-sentinel"
                activation_program.write_text(f"#!{sys.executable}\nfrom pathlib import Path\nPath({str(activation_marker)!r}).touch()\n")
                activation_program.chmod(0o700)
                service = services / (SERVICE + ".service")
                service.write_text(f"[D-BUS Service]\nName={SERVICE}\nExec={activation_program}\n")
                reload_services()
                assert activatable()
                assert_disabled("enabled")
                assert_child_refused()
                assert not activation_marker.exists()
                service.unlink()
                reload_services()
                assert not activatable()
                daemon, provider_pid = start_supervised()
                assert_disabled("enabled")  # real primary lease contention
            sequence = 0
            def send(event):
                nonlocal sequence
                sequence += 1
                if supervisor is None:
                    packet = struct.pack("<4sBB2xQ", b"RDSL", 1, event, sequence)
                    assert parent.send(packet) == len(packet)
                else:
                    daemon.stdin.write(bytes([event]))
                    daemon.stdin.flush()
                    actual = receipt(daemon)
                    if session_loop and event == 1 and actual == "AUTHORITY_READY":
                        actual = receipt(daemon)
                    assert actual == f"REPORTED {sequence} {event}", actual
            def wait_child(path):
                marker = root / ("child-" + path.rsplit("/", 1)[-1])
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    assert daemon.poll() is None, "daemon exited while starting child"
                    if marker.exists():
                        pid = int(marker.read_text())
                        assert Path(f"/proc/{pid}").exists(), "child already exited"
                        return pid
                    time.sleep(.025)
                raise AssertionError("owned child did not establish private-only descriptor custody")
            def reap(pid):
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and Path(f"/proc/{pid}").exists():
                    time.sleep(.025)
                assert not Path(f"/proc/{pid}").exists(), "owned child still running or unreaped"
            def submit(path):
                (root / ("submit-" + path.rsplit("/", 1)[-1])).touch()
            def submit_then_lock(path):
                # Suspend just this disposable daemon, not the compositor or
                # the user session. Queue a complete correct prompt frame and
                # trusted lock before it can dispatch either event.
                os.kill(provider_pid, signal.SIGSTOP)
                try:
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        status = Path(f"/proc/{provider_pid}/status").read_text()
                        if re.search(r"^State:\s+T", status, re.MULTILINE):
                            break
                        time.sleep(.01)
                    else:
                        raise AssertionError("fixture did not stop")
                    submit(path)
                    sent = root / ("sent-" + path.rsplit("/", 1)[-1])
                    while time.monotonic() < deadline and not sent.exists():
                        time.sleep(.01)
                    assert sent.exists(), "child did not queue synthetic frame"
                    send(2)
                finally:
                    os.kill(provider_pid, signal.SIGCONT)
            close_control = parent.close if supervisor is None else daemon.stdin.close
            persistent_sessions(address, None, lifecycle=(send, wait_child, reap, submit, submit_then_lock, close_control))
            assert daemon.wait(timeout=10) == 0
            reply = subprocess.run(
                ["gdbus", "call", "--address", address, "--dest", SERVICE,
                 "--object-path", ROOT, "--method", IFACE + ".ReadAlias", "default", "--timeout", "2"],
                capture_output=True, text=True, timeout=4)
            assert reply.returncode != 0, "fixture bus name survived supervisor EOF"
            assert log.read_text().count("synthetic prompt child reaped (collected)") >= 2
            print("PASS: lifecycle exec custody; actual session, item and prompt route retirement; child kill/reap; fresh synthetic auth only; suspend/resume locked; supervisor EOF drops private name")
            if supervisor is not None:
                daemon.stdout.close()
                reap(provider_pid)
                # Distinct terminal reports and real bus loss must also stop
                # and reap the exact owned provider without a replacement.
                for event in (4, 6):
                    daemon, provider_pid = start_supervised()
                    daemon.stdin.write(bytes([event]))
                    daemon.stdin.flush()
                    assert daemon.wait(timeout=10) == 0
                    daemon.stdin.close()
                    daemon.stdout.close()
                    reap(provider_pid)
                if session_loop:
                    # Preserve the preceding active-prompt EOF lane. Run a
                    # separate actual-supervisor barrier with a fresh actor
                    # and its final prompt child still running.
                    for pattern in ("child-*", "submit-*", "sent-*"):
                        for marker in root.glob(pattern):
                            marker.unlink()
                    daemon, provider_pid = start_supervised()
                    sequence = 0
                    last_prompt_pid = None
                    def track_child(path):
                        nonlocal last_prompt_pid
                        last_prompt_pid = wait_child(path)
                        return last_prompt_pid
                    def barrier(expected):
                        reply_path = root / "barrier-reply"
                        reply_path.unlink(missing_ok=True)
                        daemon.stdin.write(bytes([9]))
                        daemon.stdin.flush()
                        deadline = time.monotonic() + 10
                        while not reply_path.exists() and time.monotonic() < deadline:
                            assert daemon.poll() is None, "desktop stopped before retirement reply"
                            time.sleep(.025)
                        assert reply_path.exists(), "no retirement reply"
                        assert reply_path.read_bytes() == expected
                    def retire_barrier():
                        assert last_prompt_pid is not None
                        (root / "barrier-processes").write_text(f"{provider_pid} {last_prompt_pid}")
                        barrier(b"secret-retired")
                        assert daemon.poll() is None
                        # The provider is gone at acknowledgement. The actual
                        # private bus must independently confirm no owner.
                        reply = subprocess.run(["gdbus", "call", "--address", address, "--dest", "org.freedesktop.DBus",
                                                "--object-path", "/org/freedesktop/DBus",
                                                "--method", "org.freedesktop.DBus.NameHasOwner", SERVICE],
                                               capture_output=True, text=True, timeout=5)
                        assert reply.returncode == 0 and "false" in reply.stdout, reply
                        barrier(b"secret-retire-refused")  # one-shot, cannot reuse
                    persistent_sessions(address, None, lifecycle=(send, track_child, reap, submit, submit_then_lock, retire_barrier))
                    assert daemon.poll() is None
                    daemon.stdin.close()
                    assert daemon.wait(timeout=10) == 0
                    daemon.stdout.close()
                    # A stopped provider cannot supply a clean retirement.
                    # Escalated kill is not a positive acknowledgement.
                    daemon, provider_pid = start_supervised()
                    os.kill(provider_pid, signal.SIGSTOP)
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        status = Path(f"/proc/{provider_pid}/status").read_text()
                        if re.search(r"^State:\s+T", status, re.MULTILINE):
                            break
                        time.sleep(.01)
                    else:
                        raise AssertionError("fixture provider did not stop before barrier")
                    barrier(b"secret-retire-refused")
                    reap(provider_pid)
                    assert daemon.poll() is None
                    daemon.stdin.close()
                    assert daemon.wait(timeout=10) == 0
                    daemon.stdout.close()
                    print("PASS: actual supervisor terminal retirement barrier; provider and prompt reaped, group absent at receipt; replay and forced kill refused")
                    # Exercise the real custody/retirement code with four
                    # non-serving synthetic children. All exit status zero;
                    # only the genuinely voluntary isolated exit may qualify.
                    for mode, evidence in (
                        ("barrier_term", "BARRIER refused delivered=1 escalated=1 group_leader_only=0 group_cleanup=1 status=0"),
                        ("barrier_send_failed", "BARRIER refused delivered=0 escalated=0 group_leader_only=0 group_cleanup=1 status=0"),
                        ("barrier_group_member", "BARRIER refused delivered=1 escalated=0 group_leader_only=0 group_cleanup=1 status=0"),
                        ("barrier_voluntary", "BARRIER ack delivered=1 escalated=0 group_leader_only=1 group_cleanup=0 status=0"),
                    ):
                        child_dir = root / mode
                        child_dir.mkdir()
                        probe = child_dir / "rediwm-secret-vault-daemon-fixture"
                        probe.write_text(f"#!{sys.executable}\n" + r'''
import os, signal, sys, time
from pathlib import Path
root = Path(os.environ["XDG_RUNTIME_DIR"])
mode = Path(sys.argv[0]).parent.name
assert root.name.startswith("rediwm-vault-daemon-")
assert sys.argv[1:] == ["--fixture-bus", "unix:path=" + str(root / "bus"),
                        "--fixture-dir", str(root / "vault"),
                        "--locked-prompt-controlled", str(root / "rediwm-secret-prompt-ui-fixture"),
                        "--lifecycle-fd", "3"]
if mode == "barrier_term":
    # Do not consume a terminal packet; terminate cleanly only after
    # supervisor escalation. Installing the handler precedes readiness.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
elif mode == "barrier_send_failed":
    os.close(3)
elif mode == "barrier_group_member":
    orphan = os.fork()
    if orphan == 0:
        os.close(3)
        (root / (mode + "-orphan")).write_text(str(os.getpid()))
        while True:
            signal.pause()
    deadline = time.monotonic() + 5
    while not (root / (mode + "-orphan")).exists():
        if time.monotonic() >= deadline:
            raise SystemExit(3)
        time.sleep(.005)
else:
    assert mode == "barrier_voluntary"
(root / (mode + "-ready")).touch()
if mode == "barrier_term":
    while True:
        signal.pause()
elif mode in ("barrier_group_member", "barrier_voluntary"):
    os.set_blocking(3, True)
    packet = os.read(3, 16)
    assert packet[:6] == b"RDSL\x01\x06" and len(packet) == 16
    raise SystemExit(0)
else:
    deadline = time.monotonic() + 15
    while not (root / (mode + "-exit")).exists():
        if time.monotonic() >= deadline:
            raise SystemExit(3)
        time.sleep(.005)
    raise SystemExit(0)
''')
                        probe.chmod(0o700)
                        args = list(supervisor_args)
                        args[args.index("--provider") + 1] = str(probe)
                        with log.open("wb") as output:
                            daemon = subprocess.Popen(args + ["--mode", mode], env=env,
                                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                      stderr=output, bufsize=0)
                        found = re.fullmatch(r"SUPERVISED ([0-9]+)", receipt(daemon, timeout=20))
                        assert found
                        provider_pid = int(found[1])
                        deadline = time.monotonic() + 10
                        while not (root / (mode + "-ready")).exists() and time.monotonic() < deadline:
                            assert daemon.poll() is None
                            time.sleep(.01)
                        assert (root / (mode + "-ready")).exists()
                        daemon.stdin.write(bytes([1]))
                        daemon.stdin.flush()
                        if mode == "barrier_send_failed":
                            (root / (mode + "-exit")).touch()
                        assert receipt(daemon, timeout=10) == evidence
                        assert daemon.wait(timeout=10) == 0
                        daemon.stdin.close()
                        daemon.stdout.close()
                        reap(provider_pid)
                        if mode == "barrier_group_member":
                            reap(int((root / (mode + "-orphan")).read_text()))
                    print("PASS: terminal send failure, SIGTERM escalation or surviving group member refuses ACK even with exit status zero; voluntary ACK without group cleanup")
                    # A failed lock delivery followed by a crash must restart
                    # locked even when stale unlocked data won the poll race.
                    daemon, provider_pid = start_supervised()
                    # Ordinary publication creates a new lease generation;
                    # even an unlock report cannot inherit old authority.
                    daemon.stdin.write(bytes([11]))
                    daemon.stdin.flush()
                    assert receipt(daemon, timeout=10) == "REPORTED 1 2"
                    deadline = time.monotonic() + 10
                    while not (root / "republished").exists() and time.monotonic() < deadline:
                        assert daemon.poll() is None
                        time.sleep(.025)
                    assert (root / "republished").exists()
                    denied = subprocess.run(["gdbus", "call", "--address", address, "--dest", SERVICE,
                                             "--object-path", ROOT, "--method", IFACE + ".Unlock",
                                             f"[objectpath '{ALIAS}']", "--timeout", "2"],
                                            capture_output=True, text=True, timeout=4)
                    assert denied.returncode != 0 and "AccessDenied" in denied.stderr, denied
                    # No ready_unlocked receipt may arrive from republishing.
                    assert not select.select([daemon.stdout], [], [], .1)[0]
                    daemon.stdin.write(bytes([12]))
                    daemon.stdin.flush()
                    assert receipt(daemon, timeout=10) == "AUTHORITY_READY"
                    daemon.stdin.write(bytes([1]))
                    daemon.stdin.flush()
                    assert receipt(daemon, timeout=10) == "REPORTED 2 1"
                    (root / "republished").unlink()
                    print("PASS: re-publication retires prior authority; only separately confirmed synthetic generation permits interaction")
                    daemon.stdin.write(bytes([10]))
                    daemon.stdin.flush()
                    deadline = time.monotonic() + 15
                    while not (root / "restart-observed").exists() and time.monotonic() < deadline:
                        assert daemon.poll() is None, "supervisor stopped instead of locked replacement"
                        time.sleep(.025)
                    assert (root / "restart-observed").exists(), "replacement never demonstrated lock-before-ready"
                    reap(provider_pid)
                    assert daemon.poll() is None
                    daemon.stdin.close()
                    assert daemon.wait(timeout=10) == 0
                    daemon.stdout.close()
                    (root / "restart-expected").unlink()
                    (root / "restart-observed").unlink()
                    print("PASS: lifecycle EOF/crash with stale unlock restarts locked; no provider restart")
                    # Stale, replayed, wrong-lease/nonce and malformed grants
                    # all retire the provider, never granting the new scope.
                    for event in (13, 14, 15, 16, 17, 18, 19, 20, 21):
                        daemon, provider_pid = start_supervised()
                        daemon.stdin.write(bytes([event]))
                        daemon.stdin.flush()
                        reap(provider_pid)
                        assert daemon.poll() is None, "desktop stopped after refused authority grant"
                        daemon.stdin.close()
                        assert daemon.wait(timeout=10) == 0
                        daemon.stdout.close()
                    print("PASS: actual supervisor refuses stale publication, replay, wrong lease/nonce, short/static and pending lock/suspend-revoked authority packets")
                    # The same actual supervisor and private actor reject a
                    # correct echo if the independent synthetic observation
                    # has any missing, stale or negative prerequisite.
                    for fault in ("stale_callback", "stale_observation", "failed_subscription", "wrong_owner", "wrong_path",
                                  "inactive", "remote", "locked", "wrong_identity", "wrong_uid", "missing_input"):
                        with log.open("wb") as output:
                            daemon = subprocess.Popen(supervisor_args + ["--mode", "session_loop",
                                                      "--compositor", str(compositor), "--authority-fault", fault],
                                                      env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                      stderr=output, bufsize=0)
                        found = re.fullmatch(r"SUPERVISED ([0-9]+)", receipt(daemon, timeout=20))
                        assert found
                        provider_pid = int(found[1])
                        ready(daemon)
                        daemon.stdin.write(bytes([22]))
                        daemon.stdin.flush()
                        reap(provider_pid)
                        # Refused evidence must never produce a positive
                        # authority receipt even though the echo was exact.
                        assert daemon.poll() is None, fault
                        assert not select.select([daemon.stdout], [], [], .1)[0], fault
                        daemon.stdin.close()
                        assert daemon.wait(timeout=10) == 0
                        daemon.stdout.close()
                    print("PASS: actual supervisor rejects all eleven negative synthetic observation prerequisites")
                    # Defensive authority loss, EOF while the compositor is
                    # still alive, and an oversized private packet each retire
                    # provider custody without restarting the desktop.
                    for event in (5, 7, 8):
                        daemon, provider_pid = start_supervised()
                        daemon.stdin.write(bytes([event]))
                        daemon.stdin.flush()
                        reap(provider_pid)
                        assert daemon.poll() is None, "desktop stopped after defensive retirement"
                        daemon.stdin.close()
                        assert daemon.wait(timeout=10) == 0
                        daemon.stdout.close()
                daemon, provider_pid = start_supervised()
                stop(bus)
                bus = None
                if session_loop:
                    # A provider bus disconnect must retire the actual owned
                    # child without killing the compositor/session supervisor.
                    reap(provider_pid)
                    assert daemon.poll() is None, "desktop stopped with provider bus loss"
                    daemon.stdin.close()
                    assert daemon.wait(timeout=10) == 0
                else:
                    assert daemon.wait(timeout=10) == 0
                    daemon.stdin.close()
                    reap(provider_pid)
                daemon.stdout.close()
                print("PASS: acquired synthetic lease, disabled/unverified/unqualified/conflicting admission, missing/running/activatable bus refusal without activation, exact child owner PID, terminal and real bus-loss reaping")
        finally:
            for endpoint in (parent, inherited):
                if endpoint is not None:
                    endpoint.close()
            if supervisor is not None and daemon is not None and daemon.stdin is not None:
                daemon.stdin.close()
            for child in (daemon, seed, bus):
                stop(child)
            if supervisor is not None and daemon is not None and daemon.stdout is not None:
                daemon.stdout.close()
            if log.exists():
                print(log.read_text())


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[2] == "--session-loop":
        run_controlled(sys.argv[1], sys.argv[3], session_loop=True)
    elif len(sys.argv) == 4 and sys.argv[2] == "--supervised":
        run_controlled(sys.argv[1], sys.argv[3])
    elif len(sys.argv) == 3 and sys.argv[2] == "--controlled":
        run_controlled(sys.argv[1])
    elif len(sys.argv) == 3 and sys.argv[2] == "--libsecret":
        run_libsecret(sys.argv[1])
    elif len(sys.argv) == 4 and sys.argv[3] == "--owned":
        run_owned_graphical(sys.argv[1], sys.argv[2])
    elif len(sys.argv) == 3:
        run_graphical(sys.argv[1], sys.argv[2])
    else:
        run(sys.argv[1])
