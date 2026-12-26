"""A torrent helper beside a real seed and tracker: libtorrent's Python module,
private D-Bus and state, loopback-only networking."""
from contextlib import contextmanager
import http.server
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import urllib.parse
import libtorrent as lt

ROOT = Path(__file__).resolve().parents[1]

def wait(predicate, label, timeout=25):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        result = predicate()
        if result:
            return result
        time.sleep(.05)
    raise AssertionError(label)

class Client:
    def __init__(self, runtime):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.socket.connect(str(runtime / 'files-transfers.sock'))
        self.socket.settimeout(.2)
        self.rows = []
        self.snapshot_count = 0
        self.error = ''
        self.replies = {}
    def send(self, **args):
        self.socket.send(json.dumps(args).encode())
    def read(self):
        try:
            data = self.socket.recv(192 * 1024)
        except socket.timeout:
            return self.rows
        assert data, 'helper disconnected'
        value = json.loads(data)
        if 'error' in value:
            self.error = value['error']
        elif 'transfers' in value:
            self.rows = value['transfers']
            self.snapshot_count += 1
        else:
            self.replies.update(value)
        return self.rows
    def reply(self, kind, timeout=10):
        self.replies.pop(kind, None)
        return wait(lambda: self.read() is not None and self.replies.get(kind), f'{kind} reply', timeout)
    def until(self, predicate, label, timeout=25):
        return wait(lambda: predicate(self.read()), label, timeout)
    def close(self):
        self.socket.close()

@contextmanager
def swarm():
    """`launch()` starts the helper; the last one is stopped at the end, and the
    log is shown after a failure. `env` is what the next launch gets."""
    with tempfile.TemporaryDirectory(prefix='rediwm-torrents-') as temporary:
        tmp = Path(temporary)
        runtime = tmp / 'runtime'; runtime.mkdir(mode=0o700)
        seed_dir = tmp / 'seed'; seed_dir.mkdir()
        dest = tmp / 'downloads'; dest.mkdir()
        payload = os.urandom(512 * 1024)
        (seed_dir / 'bundle').mkdir()
        (seed_dir / 'bundle' / 'wanted.bin').write_bytes(payload)
        extra = os.urandom(512 * 1024)
        (seed_dir / 'bundle' / 'skip.bin').write_bytes(extra)
        seed = lt.session({'listen_interfaces': '127.0.0.1:0', 'enable_dht': False,
                           'enable_lsd': False, 'enable_upnp': False, 'enable_natpmp': False,
                           'enable_outgoing_utp': False, 'enable_incoming_utp': False,
                           'upload_rate_limit': 65536, 'allow_multiple_connections_per_ip': True})
        class Tracker(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                port = int(urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get('port', ['0'])[0])
                if port and port != seed.listen_port():
                    seeding.connect_peer(('127.0.0.1', port))
                peers = b'' if port == seed.listen_port() else socket.inet_aton('127.0.0.1') + struct.pack('!H', seed.listen_port())
                reply = lt.bencode({'interval': 1, 'peers': peers})
                try:
                    self.send_response(200); self.end_headers(); self.wfile.write(reply)
                except (BrokenPipeError, ConnectionResetError): pass
            def log_message(self, *_): pass
        tracker = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Tracker)
        threading.Thread(target=tracker.serve_forever, daemon=True).start()
        files = lt.file_storage()
        files.add_file('bundle/wanted.bin', len(payload))
        files.add_file('bundle/skip.bin', len(payload))
        torrent = lt.create_torrent(files, 16384)
        torrent.add_tracker(f'http://127.0.0.1:{tracker.server_port}/announce')
        lt.set_piece_hashes(torrent, str(seed_dir))
        torrent_path = tmp / 'bundle.torrent'
        torrent_path.write_bytes(lt.bencode(torrent.generate()))
        seeding = seed.add_torrent({'ti': lt.torrent_info(str(torrent_path)), 'save_path': str(seed_dir)})
        wait(lambda: seeding.status().is_seeding, 'seed ready')
        shim = tmp / 'network.so'
        subprocess.run(['cc', '-shared', '-fPIC', str(ROOT / 'tests/torrent_network.c'), '-o', str(shim), '-ldl'], check=True)
        env = dict(os.environ, XDG_RUNTIME_DIR=str(runtime), XDG_STATE_HOME=str(tmp/'state'),
                   XDG_DATA_HOME=str(tmp/'data'), HOME=str(tmp), LD_PRELOAD=str(shim))
        binary = Path(os.environ.get('REDIWM_TEST_BIN_DIR', ROOT/'zig-out/bin'))/'rediwm-transfers'
        log = open(tmp/'helper.log', 'w+')
        launched = []
        def launch():
            process = subprocess.Popen([str(binary)], env=env, stdout=log, stderr=log)
            launched.append(process)
            def ready():
                if process.poll() is not None: return True
                try:
                    probe=Client(runtime); probe.close(); return True
                except (OSError,ConnectionError): return False
            wait(ready, 'helper startup')
            assert process.poll() is None, 'helper exited'
            return process
        try:
            yield SimpleNamespace(tmp=tmp, runtime=runtime, dest=dest, payload=payload, extra=extra, seeding=seeding,
                                  torrent_path=torrent_path, env=env, log=log, launch=launch)
        except Exception:
            log.flush(); log.seek(0); print(log.read(), file=sys.stderr)
            raise
        finally:
            helper = launched[-1] if launched else None
            if helper and helper.poll() is None:
                helper.terminate()
                try: helper.wait(timeout=8)
                except subprocess.TimeoutExpired: helper.kill(); helper.wait()
            tracker.shutdown(); log.close()

def main(run):
    """Runs a test under its own session bus."""
    if '--private-bus' not in sys.argv:
        raise SystemExit(subprocess.call(['dbus-run-session', '--', sys.executable, sys.argv[0], '--private-bus']))
    run()
