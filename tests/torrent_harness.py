"""What the torrent helper's contract tests share: a private helper process, a
client for its socket and torrents built by hand.

It does not import libtorrent's Python module, so these tests also run where that
module is missing or broken. REDIWM_TEST_BIN_DIR selects the helper to test, and
nothing here depends on how that helper is written.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import traceback

ROOT = Path(__file__).resolve().parents[1]
BINARY = Path(os.environ.get('REDIWM_TEST_BIN_DIR', ROOT / 'zig-out/bin')) / 'rediwm-transfers'
FIXTURES = ROOT / 'tests/fixtures/torrents'
PACKET = 192 * 1024
PIECE = 16384


def wait(predicate, label, timeout=20):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        result = predicate()
        if result:
            return result
        time.sleep(.05)
    raise AssertionError(label)


def bencode(value):
    if isinstance(value, int):
        return b'i%de' % value
    if isinstance(value, str):
        value = value.encode()
    if isinstance(value, bytes):
        return b'%d:' % len(value) + value
    if isinstance(value, list):
        return b'l' + b''.join(map(bencode, value)) + b'e'
    pairs = sorted((k.encode() if isinstance(k, str) else k, v) for k, v in value.items())
    return b'd' + b''.join(bencode(k) + bencode(v) for k, v in pairs) + b'e'


def bdecode(data):
    def item(i):
        kind = data[i:i + 1]
        if kind == b'i':
            end = data.index(b'e', i)
            return int(data[i + 1:end]), end + 1
        if kind in (b'l', b'd'):
            values, i = [], i + 1
            while data[i:i + 1] != b'e':
                value, i = item(i)
                values.append(value)
            return (values if kind == b'l' else dict(zip(values[::2], values[1::2]))), i + 1
        colon = data.index(b':', i)
        end = colon + 1 + int(data[i:colon])
        return data[colon + 1:end], end
    return item(0)[0]


class Torrent:
    """A v1 torrent. `files` maps a path below `name` to its content; a value of
    (content, attributes) sets BEP 47 flags such as `p` (padding)."""

    def __init__(self, path, files, name='bundle', extra=None):
        self.path, self.name, self.files = Path(path), name, {}
        entries, data = [], b''
        for relative, content in files.items():
            attributes = {}
            if isinstance(content, tuple):
                content, attributes = content
            else:
                self.files[relative] = content
            entries.append({'length': len(content), 'path': relative.split('/'), **attributes})
            data += content
        pieces = b''.join(hashlib.sha1(data[i:i + PIECE]).digest() for i in range(0, len(data), PIECE))
        info = {'name': name, 'piece length': PIECE, 'pieces': pieces, 'files': entries}
        self.path.write_bytes(bencode({'info': info, **(extra or {})}))
        self.id = hashlib.sha1(bencode(info)).hexdigest()

    def place(self, directory):
        """Writes the content below `directory`, as a finished download has it."""
        for relative, content in self.files.items():
            target = Path(directory) / self.name / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)


class Client:
    def __init__(self, runtime):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.socket.settimeout(5)
        self.socket.connect(str(Path(runtime) / 'files-transfers.sock'))
        self.rows = []

    def raw(self, data):
        self.socket.send(data)

    def send(self, **request):
        self.raw(json.dumps(request).encode())

    def packet(self, timeout=5):
        """The next packet, decoded. None when the helper hung up."""
        self.socket.settimeout(timeout)
        try:
            data = self.socket.recv(2 * PACKET)
        except ConnectionResetError:
            return None
        if not data:
            return None
        value = json.loads(data)
        if 'transfers' in value:
            self.rows = value['transfers']
        return value

    def expect(self, kind, timeout=10):
        """The next packet of `kind` (its first key), skipping others."""
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            value = self.packet(max(.01, until - time.monotonic()))
            assert value is not None, f'the helper hung up before {kind}'
            if kind in value:
                return value[kind]
        raise AssertionError(f'no {kind} packet')

    def until(self, predicate, label, timeout=20):
        """Reads snapshots until `predicate(rows)`; returns the rows. Asks with
        `list` while nothing arrives: an idle helper sends nothing."""
        until = time.monotonic() + timeout
        while time.monotonic() < until:
            try:
                value = self.packet(.2)
            except TimeoutError:
                self.send(op='list')
                continue
            assert value is not None, f'the helper hung up: {label}'
            if 'error' in value:
                raise AssertionError(f'{label}: {value["error"]}')
            if 'transfers' in value and predicate(self.rows):
                return self.rows
        raise AssertionError(f'{label}: {self.rows}')

    def settled(self, quiet=.6):
        """The rows once they stopped changing: libtorrent works for a moment
        after a torrent is added, restored or paused."""
        until, since, last = time.monotonic() + 20, time.monotonic(), None
        while time.monotonic() < until:
            time.sleep(.1)
            self.send(op='list')
            rows = self.expect('transfers')
            if rows != last:
                last, since = rows, time.monotonic()
            elif time.monotonic() - since > quiet:
                return rows
        raise AssertionError(f'still changing: {last}')

    def error(self, **request):
        """The error text this request is answered with."""
        self.send(**request)
        return self.expect('error')

    def close(self):
        self.socket.close()


def keyfile(path):
    """A state file as {group: {key: value}}, with the escapes decoded. Compared
    this way because writers may escape the same value differently."""
    escapes = {'s': ' ', 'n': '\n', 't': '\t', 'r': '\r', '\\': '\\'}
    groups = {}
    for line in Path(path).read_text().split('\n'):
        if line.startswith('['):
            group = groups[line[1:line.index(']')]] = {}
        elif line and not line.startswith('#'):
            key, value = line.split('=', 1)
            group[key] = re.sub(r'\\(.)', lambda m: escapes[m[1]], value)
    return groups


def edit(path, **values):
    """Changes keys of a state file, which must all be there."""
    lines = Path(path).read_text().split('\n')
    for key, value in values.items():
        at = [i for i, line in enumerate(lines) if line.startswith(key + '=')]
        assert len(at) == 1, f'{key} in {path}'
        lines[at[0]] = f'{key}={value}'
    Path(path).write_text('\n'.join(lines))


def canonical(value):
    """JSON text, so that true and 1 differ; the order of keys does not matter."""
    return json.dumps(value, sort_keys=True, indent=1, ensure_ascii=False)


def record(scenarios):
    """Writes what a helper sent and saved in each of `scenarios` as fixtures.
    They yield a name, sandbox, torrent, storage directory and packets."""
    FIXTURES.mkdir(parents=True, exist_ok=True)
    packets_path = FIXTURES / 'packets.json'
    recorded = json.loads(packets_path.read_text()) if packets_path.exists() else {}
    for name, box, torrent, storage, packets in scenarios:
        info = storage.stat()
        for path, suffix in ((box.ini(torrent), 'ini'), (box.manifest(torrent), 'delete')):
            if path.exists():
                text = path.read_text().replace(str(box.tmp), '@ROOT@')
                text = text.replace(f'storage_device={info.st_dev}\n', 'storage_device=@DEVICE@\n')
                text = text.replace(f'storage_inode={info.st_ino}\n', 'storage_inode=@INODE@\n')
                (FIXTURES / f'{name}.{suffix}').write_text(text)
        if not box.manifest(torrent).exists():
            data = bdecode(box.resume(torrent).read_bytes())
            data[b'save_path'] = data[b'save_path'].replace(os.fsencode(box.tmp), b'@ROOT@')
            (FIXTURES / f'{name}.resume').write_bytes(bencode(data))
        recorded[name] = json.loads(canonical(packets).replace(str(box.tmp), '@ROOT@'))
    packets_path.write_text(canonical(recorded) + '\n')


def check_recorded(scenarios):
    """Holds a helper to the fixtures in each of `scenarios`."""
    recorded = json.loads((FIXTURES / 'packets.json').read_text())
    for name, box, torrent, storage, packets in scenarios:
        got = json.loads(canonical(packets).replace(str(box.tmp), '@ROOT@'))
        assert canonical(got) == canonical(recorded[name]), f'{name}: {canonical(got)}'
        for path, suffix in ((box.ini(torrent), 'ini'), (box.manifest(torrent), 'delete')):
            fixture = FIXTURES / f'{name}.{suffix}'
            assert path.exists() == fixture.exists(), path
            if path.exists():
                expected = box.tmp / 'expected'
                expected.write_text(box.fixture(fixture.name, storage))
                assert keyfile(path) == keyfile(expected), f'{name}.{suffix}: {keyfile(path)}'
                assert stat.S_IMODE(path.stat().st_mode) == 0o600, path
        assert not list(box.state.glob('*.tmp')), 'a temporary file was left'


def strace_missing():
    """Why calls cannot be traced here, or None."""
    if not shutil.which('strace') or subprocess.run(['strace', '-o', '/dev/null', 'true'], capture_output=True).returncode:
        return 'strace is missing or not allowed'
    return None


def run_cases(cases):
    """Runs the cases named on the command line, or all; exits 1 on a failure."""
    wanted = sys.argv[1:]
    failed = []
    for case in cases:
        name = case.__name__
        if wanted and name not in wanted:
            continue
        try:
            note = case()
            print(f'{"SKIP" if note else "PASS"}: {name}{": " + note if note else ""}', flush=True)
        except Exception:
            traceback.print_exc()
            print(f'FAIL: {name}', flush=True)
            failed.append(name)
    sys.exit(f'{len(failed)} failed: {", ".join(failed)}' if failed else 0)


class Sandbox:
    """One helper with its own runtime, state, data and home directories."""

    shim = None

    def __init__(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='rediwm-torrent-contract-')
        self.tmp = Path(self.temporary.name)
        self.runtime = self.tmp / 'runtime'
        self.runtime.mkdir(mode=0o700)
        self.state = self.tmp / 'state/rediwm/transfers'
        self.dest = self.tmp / 'downloads'
        self.dest.mkdir()
        self.trash = self.tmp / 'data/Trash'
        self.log = self.tmp / 'helper.log'
        self.process = None
        self.clients = []
        shim = self.tmp / 'network.so'
        if Sandbox.shim is None:
            subprocess.run(['cc', '-shared', '-fPIC', str(ROOT / 'tests/torrent_network.c'), '-o', str(shim), '-ldl'],
                           check=True)
            Sandbox.shim = shim.read_bytes()
        shim.write_bytes(Sandbox.shim)
        self.env = dict(os.environ, XDG_RUNTIME_DIR=str(self.runtime), XDG_STATE_HOME=str(self.tmp / 'state'),
                        XDG_DATA_HOME=str(self.tmp / 'data'), HOME=str(self.tmp), LD_PRELOAD=str(shim),
                        DBUS_SESSION_BUS_ADDRESS='unix:path=/nonexistent',
                        LC_ALL='C.UTF-8')  # libtorrent may convert paths by the locale
        for name in list(self.env):
            if name.startswith('REDIWM_TORRENT_TEST_'):
                del self.env[name]

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        if kind and self.log.exists():
            print(self.log.read_text(errors='replace')[-6000:])
        for client in self.clients:
            client.close()
        if self.process and self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        self.temporary.cleanup()

    def spawn(self, *args, prefix=(), **env):
        with self.log.open('a') as log:
            return subprocess.Popen([*prefix, str(BINARY), *args], env={**self.env, **env}, stdout=log, stderr=log)

    def start(self, *args, **env):
        """Starts the helper and returns a connected client."""
        assert self.process is None or self.process.poll() is not None, 'a helper is already running'
        self.process = self.spawn(*args, **env)
        return self.connect()

    def start_traced(self, *options):
        """Starts the helper under strace; `calls` reads what it did."""
        # strace itself does not need the shim, only the helper does.
        env = dict(self.env)
        shim = env.pop('LD_PRELOAD')
        with self.log.open('a') as log:
            self.process = subprocess.Popen(
                ['strace', '-f', '-y', '-s', '4096', '-o', str(self.tmp / 'trace'), '-E', f'LD_PRELOAD={shim}', '-e',
                 'trace=write,pwrite64,writev,fsync,fdatasync,rename,renameat,renameat2,unlink,unlinkat,rmdir',
                 *options, str(BINARY)], env=env, stdout=log, stderr=log)
        return self.connect()

    def calls(self):
        """The successful calls of a traced helper that ended, in order: ('write',
        path, text), ('sync', path), ('rename', from, to, text), ('remove', path)."""
        result, unfinished = [], {}
        for line in (self.tmp / 'trace').read_text().split('\n'):
            thread, _, call = line.partition(' ')
            call = call.strip()
            if call.endswith('<unfinished ...>'):
                unfinished[thread] = call.removesuffix('<unfinished ...>')
                continue
            if call.startswith('<... '):
                call = unfinished.pop(thread) + call.split(' resumed>', 1)[1]
            if not re.search(r'\) += \d+$', call):
                continue
            name = call.split('(', 1)[0]
            if name in ('rename', 'unlink', 'rmdir'):
                paths = re.findall(r'"([^"]*)"', call)
            else:
                paths = [os.path.join(directory, path) for directory, path in
                         re.findall(r'(?:AT_FDCWD|\d+)<([^>]*)>(?:\(deleted\))?, "([^"]*)"', call)]
            if name.startswith('rename'):
                result.append(('rename', *paths, call))
            elif name in ('unlink', 'unlinkat', 'rmdir'):
                result.append(('remove', paths[0]))
            elif match := re.match(r'\w+\(\d+<([^>]*)>', call):
                result.append(('sync', match[1]) if name in ('fsync', 'fdatasync') else ('write', match[1], call))
        return result

    def connect(self):
        def attempt():
            assert self.process.poll() is None, f'the helper exited with {self.process.returncode}'
            try:
                return Client(self.runtime)
            except OSError:
                return None
        client = wait(attempt, 'the helper did not listen')
        self.clients.append(client)
        return client

    def stop(self, how=signal.SIGTERM, timeout=15):
        self.process.send_signal(how)
        return self.process.wait(timeout)

    def ini(self, torrent):
        return self.state / f'{torrent.id}.ini'

    def resume(self, torrent):
        return self.state / f'{torrent.id}.resume'

    def manifest(self, torrent):
        return self.state / f'{torrent.id}.delete'

    def staging(self, torrent, dest=None):
        return (dest or self.dest) / '.rediwm-partials' / torrent.id

    def stage(self, torrent, dest=None):
        """Puts the content where a transfer keeps it until it is published, so
        that adding the torrent finds it all and needs no peer."""
        staging = self.staging(torrent, dest)
        for directory in (staging.parent, staging):
            directory.mkdir(exist_ok=True)
            directory.chmod(0o700)
        torrent.place(staging)
        return staging

    def bundle(self, **options):
        """The torrent the fixtures were recorded with."""
        return Torrent(self.tmp / 'bundle.torrent',
                       {'a.bin': b'a' * 20000, '.pad/12768': (b'\0' * 12768, {'attr': 'p'}),
                        'sub/b.bin': b'b' * 30000}, **options)

    def add(self, client, torrent, dest=None, **more):
        """Adds a torrent and returns its row."""
        client.send(op='add', source=str(torrent.path), destination=str(dest or self.dest), **more)
        rows = client.until(lambda rows: any(r['id'] == torrent.id for r in rows), 'added')
        return next(r for r in rows if r['id'] == torrent.id)

    def fixture(self, name, storage):
        """A recorded state file's text, with this sandbox's paths and `storage`."""
        text = (FIXTURES / name).read_text()
        info = os.stat(storage)
        return (text.replace('@ROOT@', str(self.tmp)).replace('@DEVICE@', str(info.st_dev))
                .replace('@INODE@', str(info.st_ino)))

    def install(self, torrent, kind, storage, resume=True):
        """Writes the recorded state `kind` as an earlier helper left it."""
        self.state.mkdir(parents=True, exist_ok=True)
        for directory in (self.state, self.state.parent, self.state.parent.parent):
            directory.chmod(0o700)
        self.ini(torrent).write_text(self.fixture(f'{kind}.ini', storage))
        if (FIXTURES / f'{kind}.delete').exists():
            self.manifest(torrent).write_text(self.fixture(f'{kind}.delete', storage))
        if resume:
            data = bdecode((FIXTURES / f'{kind}.resume').read_bytes())
            data[b'save_path'] = data[b'save_path'].replace(b'@ROOT@', os.fsencode(self.tmp))
            self.resume(torrent).write_bytes(bencode(data))
