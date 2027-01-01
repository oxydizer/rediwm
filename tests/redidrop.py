#!/usr/bin/env python3
"""Loopback-only RediDrop qualification with independent user identities."""
import concurrent.futures
import hashlib
import http.client
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.parse

from ipc_client import ROOT
from xwayland_support import wait_for

BINARY = Path(os.environ.get("REDIWM_TEST_BIN_DIR", ROOT / "zig-out/bin")).resolve() / "rediwm-drop"


def https(peer, method, path, body=None, name=None, key=None):
    # Inspect the actual leaf before sending a capability or any user data.
    connection = http.client.HTTPSConnection("127.0.0.1", port=peer["port"],
                                             context=ssl._create_unverified_context(), timeout=8)
    try:
        connection.connect()
        assert hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest() == peer["fingerprint"]
        assert connection.sock.version() in ("TLSv1.2", "TLSv1.3")
        headers = {}
        if key is not None:
            headers["X-RediDrop-Key"] = key
        if name is not None:
            headers["X-RediDrop-Name"] = name
        connection.request(method, path, body=body, headers=headers)
        response = connection.getresponse()
        data = response.read()
        assert response.getheader("Cache-Control") == "no-store"
        return response.status, data
    finally:
        connection.close()


class Device:
    def __init__(self, root, name, *files, phone=False):
        self.name = name
        self.home = root / name
        self.home.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.env = dict(os.environ, REDIDROP_BIND="127.0.0.1", HOME=str(self.home),
                        XDG_STATE_HOME=str(self.home / "state"),
                        XDG_DATA_HOME=str(self.home / "data"),
                        XDG_CACHE_HOME=str(self.home / "cache"),
                        XDG_CONFIG_HOME=str(self.home / "config"))
        self.inbox = self.home / "Downloads/RediDrop"
        self.pin = self.run("--identity").stdout.strip()
        assert len(self.pin) == 64 and self.pin == self.run("--identity").stdout.strip()
        identity = self.home / "state/rediwm/drop/identity.pem"
        assert identity.stat().st_mode & 0o777 == 0o600
        self.args = ["--name", name, "--serve", *(["--phone"] if phone else []), "--", *files]

    def run(self, *args, ok=True):
        result = subprocess.run([BINARY, *args], env=self.env, capture_output=True, text=True, timeout=18)
        assert "panic" not in result.stderr and "runtime error" not in result.stderr, result.stderr
        assert (result.returncode == 0) == ok, (args, result.returncode, result.stderr)
        return result

    def __enter__(self):
        self.proc = subprocess.Popen([BINARY, *self.args], env=self.env, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, text=True)
        self.status = self.command(None)
        assert self.status["address"] == "127.0.0.1" and self.status["fingerprint"] == self.pin
        self.target = f"127.0.0.1:{self.status['port']}"
        return self

    def command(self, command):
        if command:
            self.proc.stdin.write(command + "\n")
            self.proc.stdin.flush()
        assert select.select([self.proc.stdout], [], [], 7)[0], f"No reply to {command}"
        line = self.proc.stdout.readline()
        assert line, f"{self.name} exited unexpectedly"
        return json.loads(line)

    def __exit__(self, *unused):
        if self.proc.poll() is None:
            self.proc.stdin.write("quit\n")
            self.proc.stdin.flush()
        try:
            assert self.proc.wait(timeout=8) == 0
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait()
            self.proc.stdin.close()
            self.proc.stdout.close()

    def discovered(self, device):
        matches = [entry for entry in self.command("status")["devices"]
                   if entry["fingerprint"] == device.pin and entry["name"] == device.name]
        return len(matches) == 1 and matches[0]["port"] == device.status["port"]


def commit_races(root):
    work = root / "commit"
    work.mkdir()
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "gnutls",
                                     "libmicrohttpd", "libqrencode"], text=True)
    binary = work / "commit-test"
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-pthread",
                    ROOT / "tests/redidrop_commit.c", ROOT / "src/drop/identity.c",
                    ROOT / "src/drop/network.c", *shlex.split(flags), "-o", binary], check=True)
    subprocess.run([binary], cwd=work, check=True, timeout=15)


def shared_identity(root):
    with Device(root, "Observer") as observer, Device(root, "Shared") as first:
        observer.run("--trust", first.pin)
        first.run("--trust", observer.pin)
        wait_for(lambda: observer.discovered(first), "first listener missing", timeout=6)

        def endpoints():
            return {f"{item['address']}:{item['port']}" for item in observer.command("status")["devices"]
                    if item["fingerprint"] == first.pin and item["trusted"]}

        # Another launch in the same home reads the same certificate.
        with Device(root, "Shared") as second:
            assert first.pin == second.pin and first.target != second.target
            wait_for(lambda: endpoints() == {first.target, second.target},
                     "listeners sharing a certificate collapsed into one", timeout=6)
        # No wait for the next periodic announcement.
        remaining, = endpoints() - {second.target}
        assert remaining == first.target
        observer.run("--text", "remaining listener", "--send", remaining, first.pin)
        assert (first.inbox / "Clipboard.txt").read_text() == "remaining listener"


def native(root):
    source = root / "Mixed space 💧.bin"
    source.write_bytes(os.urandom(580000))
    empty = root / "empty"
    empty.touch()
    with Device(root, "First") as sender, Device(root, "Second") as receiver:
        assert sender.pin != receiver.pin
        wait_for(lambda: sender.discovered(receiver) and receiver.discovered(sender),
                 "same-subnet multicast discovery failed", timeout=6)
        assert not receiver.status["invitation"]
        assert https(receiver.status, "GET", "/files")[0] == 403
        assert https(receiver.status, "POST", "/native", b"test", name="unknown")[0] == 403
        sender.run("--send", receiver.target, receiver.pin, empty, ok=False)
        sender.run("--trust", receiver.pin)
        sender.run("--send", receiver.target, receiver.pin, empty, ok=False)
        assert not list(receiver.inbox.iterdir())
        receiver.run("--trust", sender.pin)
        assert next(d for d in sender.command("status")["devices"] if d["fingerprint"] == receiver.pin)["trusted"]
        # A valid but different pinned identity at the selected address is refused.
        stranger = Device(root, "Third")
        sender.run("--trust", stranger.pin)
        wrong = sender.run("--send", receiver.target, stranger.pin, empty, ok=False)
        assert "CertificateMismatch" in wrong.stderr and not list(receiver.inbox.iterdir())
        sender.run("--text", "https://example.invalid/desk", "--send", receiver.target, receiver.pin, source, empty)
        assert (receiver.inbox / source.name).read_bytes() == source.read_bytes()
        assert (receiver.inbox / empty.name).read_bytes() == b""
        assert (receiver.inbox / "Link.txt").read_bytes() == b"https://example.invalid/desk"
        assert all(p.stat().st_mode & 0o777 == 0o600 for p in receiver.inbox.iterdir())
        receiver.run("--text", "plain clipboard", "--send", sender.target, sender.pin)
        assert (sender.inbox / "Clipboard.txt").read_bytes() == b"plain clipboard"
        large = root / "large.bin"
        with large.open("wb") as stream:
            for _ in range(16):
                stream.write(os.urandom(1024 * 1024))
        sender.run("--send", receiver.target, receiver.pin, large)
        with large.open("rb") as source_file, (receiver.inbox / large.name).open("rb") as received_file:
            assert hashlib.file_digest(source_file, "sha256").digest() == hashlib.file_digest(received_file, "sha256").digest()
        receiver.run("--forget", sender.pin)
        sender.run("--send", receiver.target, receiver.pin, empty, ok=False)
        assert not (receiver.inbox / "1-empty").exists()
        oversize = root / "oversize.bin"
        with oversize.open("wb") as f:
            f.truncate(4 * 1024**3 + 1)
        oversized = sender.run("--send", receiver.target, receiver.pin, oversize, ok=False)
        assert "FileExceeds4GiB" in oversized.stderr
        assert "QueueFull" in sender.run("--send", receiver.target, receiver.pin, *([empty] * 65), ok=False).stderr
        symlink = root / "symlink"
        symlink.symlink_to(source)
        pipe = root / "pipe"
        os.mkfifo(pipe)
        for bad in (symlink, pipe, root):
            sender.run("--send", receiver.target, receiver.pin, bad, ok=False)
        sender.run("--trust", "../bad", ok=False)
    print("RediDrop discovery, mutual TLS, peer pinning, revocation and binary transfers passed")


def phone(root):
    source = root / "Résumé & 100%.txt"
    source.write_text("browser download")
    empty = root / "empty download"
    empty.touch()
    with Device(root, "Phone host", source, empty, phone=True) as receiver:
        peer = receiver.status
        invitation = urllib.parse.urlparse(peer["invitation"])
        key = invitation.fragment
        assert invitation.scheme == "https" and invitation.netloc == receiver.target and len(key) == 64
        status, html = https(peer, "GET", "/")
        assert status == 200 and b"RediDrop" in html and key.encode() not in html
        assert https(peer, "GET", "/files")[0] == 403
        assert https(peer, "GET", "/file/0", key="f"*64)[0] == 403
        assert https(peer, "POST", "/upload", b"denied", name="untrusted")[0] == 403
        assert https(peer, "POST", "/native", b"denied", name="untrusted", key=key)[0] == 403
        status, listing = https(peer, "GET", "/files", key=key)
        assert status == 200
        names = [urllib.parse.unquote(line.split("\t")[1]) for line in listing.decode().splitlines()]
        assert names == [source.name, empty.name], names
        assert https(peer, "GET", "/file/0", key=key) == (200, source.read_bytes())
        assert https(peer, "GET", "/file/1", key=key) == (200, b"")
        assert https(peer, "GET", "/file/99", key=key)[0] == 404
        source.write_text("changed since queued")
        assert https(peer, "GET", "/file/0", key=key)[0] == 409
        for invalid in ("..", "%2fetc", "..%2Fevil", "x%00y", "%zz", "a%5Cb", "bad%0aname", "x"*256):
            assert https(peer, "POST", "/upload", b"blocked", invalid, key)[0] == 400, invalid
        assert not list(receiver.inbox.iterdir())
        symlink = receiver.inbox / "Document.txt"
        symlink.symlink_to(source)
        payloads = [os.urandom(40000 + i) for i in range(4)]
        def upload(data):
            return https(peer, "POST", "/upload", data, symlink.name, key)[0]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            assert list(pool.map(upload, payloads)) == [201] * len(payloads)
        assert symlink.is_symlink() and source.read_text() == "changed since queued"
        assert {p.read_bytes() for p in receiver.inbox.glob("*-Document.txt")} == set(payloads)
        # Abort mid-body. The staging name must disappear without a partial
        # final file. This also checks the request cleanup callback.
        conn = http.client.HTTPSConnection("127.0.0.1", peer["port"], context=ssl._create_unverified_context(), timeout=6)
        conn.connect()
        assert hashlib.sha256(conn.sock.getpeercert(binary_form=True)).hexdigest() == receiver.pin
        conn.request("POST", "/upload", b"begin", {"Content-Length": "1000000",
                                                 "X-RediDrop-Name": "interrupted", "X-RediDrop-Key": key})
        wait_for(lambda: list(receiver.inbox.glob(".*")), "upload was not staged", timeout=4)
        conn.close()
        wait_for(lambda: not list(receiver.inbox.glob(".*")), "aborted upload not removed", timeout=4)
        assert not (receiver.inbox / "interrupted").exists()
        replacement = urllib.parse.urlparse(receiver.command("phone")["invitation"]).fragment
        assert replacement != key and https(peer, "GET", "/files", key=key)[0] == 403
        assert https(peer, "GET", "/files", key=replacement)[0] == 200
        assert not receiver.command("revoke")["invitation"]
        assert https(peer, "GET", "/files", key=replacement)[0] == 403
    print("RediDrop phone invitations, upload cleanup, collision handling and revocation passed")


def browser(root):
    from playwright.sync_api import sync_playwright
    source = root / "browser-test 📁.bin"
    source.write_bytes(os.urandom(200000))
    with Device(root, "Browser", source, phone=True) as device, sync_playwright() as playwright:
        url = device.status["invitation"]
        engine = playwright.chromium
        chrome = shutil.which("chromium") or shutil.which("google-chrome-stable")
        browser = engine.launch(headless=True, executable_path=chrome,
                                args=["--disable-background-networking", "--no-proxy-server"])
        try:
            context = browser.new_context(ignore_https_errors=True, is_mobile=True,
                                          viewport={"width": 390, "height": 840}, accept_downloads=True)
            page = context.new_page()
            page.set_default_timeout(7500)
            page.goto(url)
            page.locator("main").wait_for(state="visible")
            assert "#" not in page.url
            with page.expect_download() as download:
                page.locator("#items button").click()
            received = download.value
            assert received.suggested_filename == source.name
            assert Path(received.path()).read_bytes() == source.read_bytes()
            page.locator("#files").set_input_files(source)
            page.locator("#upload").click()
            wait_for(lambda: (device.inbox / source.name).is_file(), "browser upload missing", timeout=6)
            assert (device.inbox / source.name).read_bytes() == source.read_bytes()
            page.locator("#note").fill("https://example.invalid/path")
            page.locator("#send").click()
            wait_for(lambda: (device.inbox / "Link.txt").is_file(), "browser URL missing", timeout=6)
            assert (device.inbox / "Link.txt").read_text() == "https://example.invalid/path"
            context.close()
        finally:
            browser.close()
    print("RediDrop mobile-size Chromium page uploaded a file and URL and downloaded the exact bytes")


def expiry(root):
    with Device(root, "Ten minutes", phone=True) as device:
        peer = device.status
        key = urllib.parse.urlparse(peer["invitation"]).fragment
        assert https(peer, "GET", "/files", key=key)[0] == 200
        time.sleep(601)
        assert https(peer, "GET", "/files", key=key)[0] == 403
        assert not device.command("status")["invitation"]
        print("RediDrop revoked an idle invitation at its real ten-minute deadline")


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="redidrop-") as directory:
        root = Path(directory)
        commit_races(root)
        shared_identity(root)
        native(root)
        phone(root)
        if "--browser" in sys.argv:
            browser(root)
        if "--expiry" in sys.argv:
            expiry(root)
