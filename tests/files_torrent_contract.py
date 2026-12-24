#!/usr/bin/env python3
"""The torrent helper's contract: how it starts and stops, its packets, limits,
error texts and saved files. No peers, trackers or Python libtorrent are needed.

    python3 tests/files_torrent_contract.py [case...]
    python3 tests/files_torrent_contract.py --record

The fixtures in tests/fixtures/torrents were recorded from the C++ helper. Do not
record them again to make another helper pass. Deletion is in
files_torrent_recovery.py.
"""
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import time

from torrent_harness import (FIXTURES, PACKET, Sandbox, Torrent, bdecode, bencode, edit, keyfile, run_cases, wait)

BIG = 18446744073709551615


# Recorded files and packets

def canonical(value):
    """JSON text, so that true and 1 differ; the order of keys does not matter."""
    return json.dumps(value, sort_keys=True, indent=1, ensure_ascii=False)


def scenarios():
    """Drives a helper through each recorded state. Yields the name, sandbox,
    torrent, storage directory and packets; the helper is stopped for the files."""
    with Sandbox() as box:
        torrent = box.bundle()
        box.stage(torrent)
        client = box.start()
        packets = {'error': {'error': client.error(op='files', id='none')}}
        client.send(op='inspect', source=str(torrent.path))
        packets['inspect'] = {'inspect': client.expect('inspect')}
        box.add(client, torrent)
        packets['snapshot'] = {'transfers': client.settled()}
        client.send(op='files', id=torrent.id)
        packets['detail'] = {'detail': client.expect('detail')}
        client.close()
        box.stop()
        yield 'pending', box, torrent, box.staging(torrent), packets

    with Sandbox() as box:
        torrent = box.bundle()
        box.stage(torrent)
        client = box.start()
        box.add(client, torrent)
        client.send(op='start', id=torrent.id, files=[0, 2], ratio=2, limit=65536)
        client.until(lambda r: r[0]['published'], 'published')
        client.send(op='pause', id=torrent.id)
        client.until(lambda r: r[0]['paused'], 'paused')
        packets = {'snapshot': {'transfers': client.settled()}}
        client.send(op='files', id=torrent.id)
        packets['detail'] = {'detail': client.expect('detail')}
        client.close()
        box.stop()
        yield 'published', box, torrent, box.dest / 'bundle.download', packets

    with Sandbox() as box:
        torrent = box.bundle()
        box.stage(torrent)
        (box.dest / 'bundle.download').mkdir()
        client = box.start()
        box.add(client, torrent)
        client.send(op='start', id=torrent.id, files=[0, 2])
        client.until(lambda r: r[0]['error'] and r[0]['paused'], 'collision')
        packets = {'snapshot': {'transfers': client.settled()}}
        client.close()
        box.stop()
        yield 'failed', box, torrent, box.staging(torrent), packets

    # The probe stops a deletion at the point where the manifest is complete.
    for name, start in (('deleting', True), ('deleting-pending', False)):
        with Sandbox() as box:
            torrent = box.bundle()
            box.stage(torrent)
            client = box.start(REDIWM_TORRENT_TEST_DELETE='1')
            box.add(client, torrent)
            if start:
                # Both files first. The C++ helper can hang publishing a part of
                # a torrent whose data is already there: libtorrent calls it
                # finished while still checking, and never confirms the pause.
                client.send(op='start', id=torrent.id, files=[0, 2])
                client.until(lambda r: r[0]['published'], 'published')
                client.send(op='select', id=torrent.id, files=[0])
                client.settled()
            client.send(op='probe_delete', id=torrent.id)
            client.until(lambda r: r[0]['deletion_phase'] == 'ready', 'ready')
            packets = {'snapshot': {'transfers': client.settled()}}
            client.close()
            box.stop(signal.SIGKILL)
            yield name, box, torrent, box.dest / 'bundle.download' if start else box.staging(torrent), packets


def record():
    FIXTURES.mkdir(parents=True, exist_ok=True)
    recorded = {}
    for name, box, torrent, storage, packets in scenarios():
        info = storage.stat()
        for suffix in ('ini', 'delete'):
            path = box.state / f'{torrent.id}.{suffix}'
            if path.exists():
                text = path.read_text().replace(str(box.tmp), '@ROOT@')
                text = text.replace(f'storage_device={info.st_dev}\n', 'storage_device=@DEVICE@\n')
                text = text.replace(f'storage_inode={info.st_ino}\n', 'storage_inode=@INODE@\n')
                (FIXTURES / f'{name}.{suffix}').write_text(text)
        if name in ('pending', 'published', 'failed'):
            data = bdecode(box.resume(torrent).read_bytes())
            data[b'save_path'] = data[b'save_path'].replace(os.fsencode(box.tmp), b'@ROOT@')
            (FIXTURES / f'{name}.resume').write_bytes(bencode(data))
        recorded[name] = json.loads(canonical(packets).replace(str(box.tmp), '@ROOT@'))
    (FIXTURES / 'packets.json').write_text(canonical(recorded) + '\n')


def writes_the_recorded_files_and_packets():
    recorded = json.loads((FIXTURES / 'packets.json').read_text())
    for name, box, torrent, storage, packets in scenarios():
        got = json.loads(canonical(packets).replace(str(box.tmp), '@ROOT@'))
        assert canonical(got) == canonical(recorded[name]), f'{name}: {canonical(got)}'
        for suffix in ('ini', 'delete'):
            path, fixture = box.state / f'{torrent.id}.{suffix}', FIXTURES / f'{name}.{suffix}'
            assert path.exists() == fixture.exists(), path
            if path.exists():
                expected = box.tmp / 'expected'
                expected.write_text(box.fixture(fixture.name, storage))
                assert keyfile(path) == keyfile(expected), f'{name}.{suffix}: {keyfile(path)}'
                assert stat.S_IMODE(path.stat().st_mode) == 0o600, path
        assert not list(box.state.glob('*.tmp')), 'a temporary file was left'


def reads_the_recorded_files():
    """What an earlier helper saved shows as the same transfer again."""
    recorded = json.loads((FIXTURES / 'packets.json').read_text())
    for name in ('pending', 'published', 'failed'):
        with Sandbox() as box:
            torrent = box.bundle()
            storage = box.stage(torrent)
            if name == 'published':
                storage = storage.rename(box.dest / 'bundle.download')
            box.install(torrent, name, storage)
            client = box.start()
            client.until(lambda r: r, name)
            rows = client.settled()
            got = json.loads(canonical({'transfers': rows}).replace(str(box.tmp), '@ROOT@'))
            assert canonical(got) == canonical(recorded[name]['snapshot']), f'{name}: {canonical(got)}'
            client.send(op='resume', id=torrent.id)
            if name == 'pending':
                assert client.expect('error') == 'Choose files and start the download first'
            else:
                client.until(lambda r: r[0]['published'] and not r[0]['paused'] and not r[0]['error'], 'resumed')
                assert (box.dest / 'bundle.download/bundle/sub/b.bin').read_bytes() == b'b' * 30000


def storage_identity_is_unsigned_64_bit():
    with Sandbox() as box:
        torrent = box.bundle()
        box.install(torrent, 'pending', box.stage(torrent))
        edit(box.ini(torrent), storage_device=BIG, storage_inode=BIG - 1)
        client = box.start()
        client.until(lambda r: r, 'restored')
        before = box.ini(torrent).stat().st_ino
        client.send(op='pause', id=torrent.id)
        wait(lambda: box.ini(torrent).stat().st_ino != before, 'saved again')
        saved = keyfile(box.ini(torrent))['transfer']
        assert (saved['storage_device'], saved['storage_inode']) == (str(BIG), str(BIG - 1)), saved


def paths_survive_a_restart():
    with Sandbox() as box:
        torrent = box.bundle()
        dest = box.tmp / ' a\ttab;semi\\back=eq#é%20 trail  '
        dest.mkdir()
        client = box.start()
        box.add(client, torrent, dest)
        assert keyfile(box.ini(torrent))['transfer']['destination'] == str(dest)
        client.close()
        box.stop()
        client = box.start()
        assert client.until(lambda r: r, 'restored')[0]['download_directory'] == str(dest)


def saved_file_selection():
    """`retry_files` is a choice libtorrent never confirmed: Resume applies it."""
    for value, valid in (('100', True), ('000', False), ('10', False), ('1x0', False)):
        with Sandbox() as box:
            torrent = box.bundle()
            box.install(torrent, 'failed', box.stage(torrent))
            with box.ini(torrent).open('a') as ini:
                ini.write(f'retry_files={value}\n')
            client = box.start()
            if not valid:
                time.sleep(.5)
                client.send(op='list')
                time.sleep(.2)
                assert client.packet() == {'transfers': []} and client.packet() == {'transfers': []}
                assert 'Invalid saved torrent file selection' in box.log.read_text()
                assert box.ini(torrent).exists() and box.resume(torrent).exists()
                continue
            row = client.until(lambda r: r, 'restored')[0]
            assert row['paused'] and row['can_resume'] and row['error'], row
            client.send(op='files', id=torrent.id)
            assert [f['wanted'] for f in client.expect('detail')['files']] == [True, False]
            client.send(op='resume', id=torrent.id)
            client.until(lambda r: r[0]['published'] and not r[0]['error'], 'published')
            client.send(op='files', id=torrent.id)
            assert [f['wanted'] for f in client.expect('detail')['files']] == [True, False]
            assert 'retry_files' not in keyfile(box.ini(torrent))['transfer']


def unusable_state_is_left_alone():
    with Sandbox() as box:
        torrent = box.bundle()
        box.install(torrent, 'pending', box.stage(torrent))
        with box.resume(torrent).open('ab') as resume:
            resume.truncate(16 * 1024 * 1024 + 1)
        others = {'short.ini': '[transfer]\n', 'a' * 40 + '.ini': 'not a key file', 'b' * 40 + '.ini': '[transfer]\n'}
        for name, text in others.items():
            (box.state / name).write_text(text)
        client = box.start()
        time.sleep(.5)
        assert client.packet() == {'transfers': []}
        assert box.ini(torrent).exists() and box.resume(torrent).stat().st_size == 16 * 1024 * 1024 + 1
        for name, text in others.items():
            assert (box.state / name).read_text() == text


# Publishing

def publication_survives_a_crash():
    """The target is saved before the rename, so either side of it recovers."""
    for renamed in (False, True):
        with Sandbox() as box:
            torrent = box.bundle()
            storage = box.stage(torrent)
            box.install(torrent, 'published', storage)
            edit(box.ini(torrent), published='false')
            resume = bdecode(box.resume(torrent).read_bytes())
            resume[b'save_path'] = os.fsencode(storage)
            box.resume(torrent).write_bytes(bencode(resume))
            published = box.dest / 'bundle.download'
            inode = storage.stat().st_ino
            if renamed:
                storage.rename(published)
            client = box.start()
            row = client.until(lambda r: r and r[0]['published'], 'published')[0]
            assert row['storage'] == row['destination'] == str(published), row
            assert published.stat().st_ino == inode and not storage.exists()


def saving_order():
    """Every state file is written aside, synced, renamed and its directory
    synced; and the target of a publication is saved before the rename."""
    if not shutil.which('strace') or subprocess.run(['strace', '-o', '/dev/null', 'true'], capture_output=True).returncode:
        return 'strace is missing or not allowed'
    with Sandbox() as box:
        torrent = box.bundle()
        box.stage(torrent)
        trace = box.tmp / 'trace'
        # strace takes LD_PRELOAD away from itself and gives it to the helper.
        shim = box.env.pop('LD_PRELOAD')
        box.process = box.spawn(prefix=('strace', '-f', '-y', '-s', '4096', '-o', str(trace), '-E', f'LD_PRELOAD={shim}',
                                        '-e', 'trace=write,pwrite64,writev,fsync,rename,renameat,renameat2'))
        client = box.connect()
        client.send(op='add', source=str(torrent.path), destination=str(box.dest), files=[0, 2], ratio=0)
        client.until(lambda r: r and r[0]['published'], 'published')
        client.close()
        box.process.wait(15)
        calls = [line.split(maxsplit=1)[1] for line in trace.read_text().split('\n') if ' = ' in line]
        ini, target = box.ini(torrent), box.dest / 'bundle.download'
        saved = next(i for i, c in enumerate(calls) if 'write' in c and f'{ini}.tmp>' in c and f'publication={target}' in c)
        renamed = next(i for i, c in enumerate(calls) if c.startswith('rename') and f'{target}"' in c)
        assert 'RENAME_NOREPLACE' in calls[renamed], calls[renamed]
        between = [c for c in calls[saved + 1:renamed] if str(box.state) in c]
        assert len(between) == 3, between
        assert between[0].startswith('fsync') and f'{ini}.tmp>' in between[0], between
        assert between[1].startswith('rename') and f'{ini.name}.tmp"' in between[1] and f'{ini.name}"' in between[1], between
        assert between[2].startswith('fsync') and f'{box.state}>' in between[2], between


def folder_names():
    """Cut to 160 bytes at a full character, like every name that is shown."""
    for name, folder in (('x' * 159 + 'é' * 20, 'x' * 159), ('é' * 100, 'é' * 80), ('../up', '..up')):
        with Sandbox() as box:
            torrent = Torrent(box.tmp / 't.torrent', {'a': b'a'}, name=name)
            staging = box.stage(torrent)
            shutil.rmtree(staging)
            staging.mkdir(mode=0o700)
            shown = name.replace('/', '')
            (staging / shown).mkdir()
            (staging / shown / 'a').write_bytes(b'a')
            client = box.start()
            assert box.add(client, torrent)['name'] == shown
            client.send(op='start', id=torrent.id, files=[0], ratio=0)
            # Ratio 0 does not seed.
            row = client.until(lambda r: r[0]['published'] and r[0]['paused'], 'published')[0]
            assert row['destination'] == str(box.dest / (folder + '.download')), row
    with Sandbox() as box:
        client = box.start()
        for i, dn in enumerate(('&dn=ab%FF%FEc', '&dn=' + '%C3%A9' * 300, '&dn=x' + '%C3%A9' * 300, '')):
            client.send(op='add', source=f'magnet:?xt=urn:btih:{i + 1:040x}{dn}', destination=str(box.dest))
        names = [r['name'] for r in client.until(lambda r: len(r) == 4, 'magnets')]
        assert names == ['ab', 'é' * 256, 'x' + 'é' * 255, 'Fetching file list…'], names


# Starting and stopping

def refuses_unsafe_directories():
    def open_runtime(box):
        box.runtime.chmod(0o755)

    def linked_runtime(box):
        box.runtime.symlink_to(box.runtime.rename(box.tmp / 'elsewhere'))

    def no_runtime(box):
        del box.env['XDG_RUNTIME_DIR']

    def open_state(box):
        box.state.mkdir(parents=True)
        box.state.chmod(0o755)

    def linked_state(box):
        (box.tmp / 'elsewhere').mkdir(mode=0o700)
        box.state.parent.mkdir(parents=True)
        box.state.symlink_to(box.tmp / 'elsewhere')

    for prepare, message in ((open_runtime, 'Runtime directory is not private'),
                             (linked_runtime, 'Runtime directory is not private'),
                             (no_runtime, 'Missing runtime directory'),
                             (open_state, 'Transfer state directory is not private'),
                             (linked_state, 'Transfer state directory is not private')):
        with Sandbox() as box:
            prepare(box)
            assert box.spawn().wait(5) == 1, prepare.__name__
            assert box.log.read_text() == f'Transfers: {message}\n', box.log.read_text()


def refuses_root():
    if subprocess.run(['unshare', '-r', 'true'], capture_output=True).returncode:
        return 'no unprivileged user namespaces here'
    with Sandbox() as box:
        assert box.spawn(prefix=('unshare', '-r')).wait(5) == 1
        assert box.log.read_text() == 'Transfers: Transfers must run as a user\n'


def one_instance_and_its_socket():
    with Sandbox() as box:
        path = box.runtime / 'files-transfers.sock'
        path.write_text('left by a crash')
        client = box.start()
        assert stat.S_ISSOCK(path.stat().st_mode) and not stat.S_IMODE(path.stat().st_mode) & 0o077
        assert stat.S_IMODE((box.runtime / 'files-transfers.sock.lock').stat().st_mode) == 0o600
        assert box.spawn().wait(5) == 0, 'a second helper must exit quietly'
        client.send(op='list')
        assert client.packet() == {'transfers': []}
        assert box.stop() == 0 and not path.exists()


def exits_when_unused():
    with Sandbox() as box:
        torrent = box.bundle()
        client = box.start()
        started = time.monotonic()
        box.add(client, torrent)
        client.close()
        # A window may still be connecting during the first 5 s; then 250 ms.
        assert box.process.wait(12) == 0
        assert 4 < time.monotonic() - started < 9, time.monotonic() - started
        client = box.start()
        assert client.until(lambda r: r, 'restored')[0]['id'] == torrent.id
        time.sleep(5.5)
        assert box.process.poll() is None, 'exited under a client'
        client.close()
        started = time.monotonic()
        assert box.process.wait(5) == 0 and time.monotonic() - started < 2


def saves_on_sigterm():
    with Sandbox() as box:
        torrent = box.bundle()
        del box.env['XDG_STATE_HOME']
        box.state = box.tmp / '.local/state/rediwm/transfers'
        client = box.start()
        box.add(client, torrent)
        client.send(op='start', id=torrent.id, files=[0])
        client.until(lambda r: not r[0]['pending'] and not r[0]['paused'], 'started')
        box.resume(torrent).unlink(missing_ok=True)
        started = time.monotonic()
        assert box.stop() == 0 and time.monotonic() - started < 6
        assert bdecode(box.resume(torrent).read_bytes())[b'file_priority'][0] == 4
        client = box.start()
        assert not client.until(lambda r: r, 'restored')[0]['paused'], 'a running download goes on'


# Packets and limits

def refused_requests():
    with Sandbox() as box:
        torrent, dest = box.bundle(), str(box.dest)
        client = box.start()
        box.add(client, torrent)
        known, source = {'id': torrent.id}, str(torrent.path)
        big = box.tmp / 'big.torrent'
        big.write_bytes(b'x' * (8 * 1024 * 1024 + 1))
        local = 'Choose a local torrent file (maximum 8 MiB)'
        folder = 'Choose an existing absolute destination folder'
        limits = 'Invalid seeding limits'
        for request, message in (
                ({}, 'Missing string field'), ({'op': 3}, 'Missing string field'), ({'op': 'nope'}, 'Missing string field'),
                ({'op': 'nope', **known}, 'Unknown command'), ({'op': 'probe_delete', **known}, 'Unknown command'),
                ({'op': 'pause', 'id': 'none'}, 'Transfer no longer exists'),
                ({'op': 'files', 'id': 'none'}, 'Transfer no longer exists'),
                ({'op': 'inspect', 'source': 'bundle.torrent'}, local), ({'op': 'inspect', 'source': dest}, local),
                ({'op': 'inspect', 'source': str(big)}, local), ({'op': 'inspect', 'source': ''}, local),
                ({'op': 'add', 'source': source, 'destination': 'relative'}, folder),
                ({'op': 'add', 'source': source, 'destination': dest + '/none'}, folder),
                ({'op': 'add', 'source': source, 'destination': [47]}, 'Missing string field'),
                ({'op': 'add', 'source': source, 'destination': dest}, 'This torrent is already in Transfers'),
                ({'op': 'resume', **known}, 'Choose files and start the download first'),
                ({'op': 'start', **known}, 'Choose at least one file'),
                ({'op': 'start', **known, 'files': []}, 'Choose at least one file'),
                ({'op': 'start', **known, 'files': [3]}, 'Invalid file index'),
                ({'op': 'start', **known, 'files': [-1]}, 'Invalid file index'),
                ({'op': 'start', **known, 'files': [0], 'ratio': -1}, limits),
                ({'op': 'start', **known, 'files': [0], 'ratio': 3}, limits),
                ({'op': 'start', **known, 'files': [0], 'limit': 16383}, limits),
                ({'op': 'start', **known, 'files': [0], 'limit': 10485761}, limits)):
            got = client.error(**request)
            assert got == message, (request, got)
        for data in (b'{', b'{"op":"add","source":"/a\xff","destination":"/"}',
                     b'{"op":"add","source":"/a\\udcff","destination":"/"}'):
            client.raw(data)
            assert client.expect('error') == 'Invalid transfer request', data
        for data in (b'[]', b'"list"', b'null'):
            client.raw(data)
            assert client.expect('error') == 'Invalid request', data
        assert client.error(op='add', source='magnet:?dn=x', destination=dest)
        client.send(op='start', id=torrent.id, files=[0], ratio=2, limit=10485760)
        client.until(lambda r: not r[0]['pending'], 'started')
        assert client.error(op='start', id=torrent.id, files=[0]) == 'Waiting for torrent metadata'
        assert client.error(op='select', id=torrent.id, files=[]) == 'Keep at least one file, or remove the download'


def packet_size():
    with Sandbox() as box:
        client = box.start()
        client.packet()
        for size, answer in ((PACKET - 1, {'transfers': []}), (PACKET, None)):
            client.raw(b'{"op":"list"}'.ljust(size))
            assert client.packet() == answer, size
        assert box.process.poll() is None


def client_limit():
    with Sandbox() as box:
        clients = [box.start()] + [box.connect() for _ in range(31)]
        for client in clients:
            assert client.packet() == {'transfers': []}
        assert box.connect().packet() is None, 'a 33rd client was served'
        clients.pop().close()
        time.sleep(.3)
        assert box.connect().packet() == {'transfers': []}


def stalled_client_is_dropped():
    with Sandbox() as box:
        client, stalled = box.start(), box.connect()
        for i in range(12):
            torrent = Torrent(box.tmp / f'{i}.torrent', {f'{"n" * 60}{j}': b'x' for j in range(100)}, name=f't{i}')
            box.add(client, torrent)
        for _ in range(40):
            client.send(op='list')
            client.expect('transfers')
        count = 0
        while stalled.packet(1) is not None:
            count += 1
        assert count and len(client.until(lambda r: r, 'the other client')) == 12


def closed_window_and_other_windows():
    with Sandbox() as box:
        torrent = box.bundle()
        client, other = box.start(), box.connect()
        assert other.packet() == {'transfers': []}
        for _ in range(20):
            client.send(op='list')
        client.send(op='add', source=str(torrent.path), destination=str(box.dest))
        client.close()
        # Nobody asks here: a change reaches every window by itself.
        while not other.expect('transfers'):
            pass
        assert other.rows[0]['id'] == torrent.id


def file_and_transfer_limits():
    with Sandbox() as box:
        client = box.start()
        dest = str(box.dest)
        full = Torrent(box.tmp / '512.torrent', {str(i): b'x' for i in range(512)})
        client.send(op='inspect', source=str(full.path))
        assert len(client.expect('inspect')['files']) == 512
        for files, message in (({str(i): b'x' for i in range(513)}, 'This torrent exceeds the 512 file limit'),
                               ({'b': b'x', 'a': (b'', {'attr': 'l', 'symlink path': ['b']})}, 'Unsafe torrent file path')):
            bad = Torrent(box.tmp / 'bad.torrent', files)
            assert client.error(op='inspect', source=str(bad.path)) == message
            assert client.error(op='add', source=str(bad.path), destination=dest) == message
        long = Torrent(box.tmp / 'long.torrent', {f'{i:03}/{"d" * 200}/{"e" * 200}': b'x' for i in range(512)})
        assert client.error(op='inspect', source=str(long.path)) == "This torrent's file list is too long to show"
        assert client.error(op='add', source=str(long.path), destination=dest) == \
            'Transfer metadata exceeds the session limit; remove an unused transfer first'
        assert not list(box.state.iterdir()), 'a refused torrent was saved'
        ids = []
        for i in range(64):
            torrent = Torrent(box.tmp / f'{i}.torrent', {'a': b'%d' % i})
            ids.append(torrent.id)
            client.send(op='add', source=str(torrent.path), destination=dest)
        client.until(lambda r: len(r) == 64, '64 transfers')
        assert [r['id'] for r in client.rows] == sorted(ids), 'transfers are not sorted by id'
        extra = Torrent(box.tmp / 'extra.torrent', {'a': b'extra'})
        assert client.error(op='add', source=str(extra.path), destination=dest) == 'Transfer limit reached (64)'


def unsafe_staging_directory():
    with Sandbox() as box:
        torrent = box.bundle()
        client = box.start()
        partials = box.dest / '.rediwm-partials'

        def refused(message, dest=box.dest):
            assert client.error(op='add', source=str(torrent.path), destination=str(dest)) == message

        partials.mkdir()
        partials.chmod(0o755)
        refused('Unsafe partial-download directory')
        partials.rmdir()
        partials.symlink_to(box.runtime)
        refused('Unsafe partial-download directory')
        partials.unlink()
        partials.mkdir(mode=0o700)
        (partials / torrent.id).symlink_to(box.runtime)
        refused('Cannot create partial-download directory')
        (partials / torrent.id).unlink()
        linked = box.tmp / 'linked'
        linked.symlink_to(box.dest)
        refused('Cannot safely open torrent storage', linked)


def add_with_files_and_stop_seeding():
    with Sandbox() as box:
        done = box.bundle()
        box.stage(done)
        waiting = Torrent(box.tmp / 'w.torrent', {'w': b'w' * 9}, name='w')
        client = box.start()
        box.add(client, done, files=[0, 2])
        box.add(client, waiting, files=[0])

        def rows():
            return {r['id']: r for r in client.rows}
        client.until(lambda _: rows()[done.id]['published'] and not rows()[done.id]['paused'] and
                     not rows()[waiting.id]['paused'], 'seeding and waiting')
        client.send(op='stop_seeding')
        client.until(lambda _: rows()[done.id]['paused'], 'seeding stopped')
        assert not rows()[waiting.id]['paused'], 'stop_seeding paused a download'
        client.send(op='pause_all')
        client.until(lambda r: all(x['paused'] for x in r), 'all paused')
        client.send(op='remove', id=waiting.id)
        client.until(lambda r: len(r) == 1, 'removed')
        assert not box.ini(waiting).exists() and not box.resume(waiting).exists()
        assert box.staging(waiting).is_dir(), 'remove deleted data'


# The session bus and the log

def bus_calls():
    """A finished download notifies, `--scope` asks systemd for a scope, and
    neither starts a service."""
    with Sandbox() as box:
        services = box.tmp / 'services'
        services.mkdir()
        started = box.tmp / 'service-started'
        for name in ('org.freedesktop.Notifications', 'org.freedesktop.systemd1'):
            (services / f'{name}.service').write_text(f'[D-BUS Service]\nName={name}\nExec=/usr/bin/touch {started}\n')
        config = box.tmp / 'bus.conf'
        config.write_text(f'''<busconfig><type>session</type><listen>unix:path={box.tmp}/bus</listen>
<servicedir>{services}</servicedir><policy context="default"><allow send_destination="*" eavesdrop="true"/>
<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>''')
        address = f'unix:path={box.tmp}/bus'
        log = box.tmp / 'bus.log'
        bus = subprocess.Popen(['dbus-daemon', f'--config-file={config}', '--nofork'], stderr=subprocess.DEVNULL)
        monitor = None
        try:
            wait(lambda: (box.tmp / 'bus').exists(), 'the private bus')
            with log.open('w') as out:
                monitor = subprocess.Popen(['dbus-monitor', '--address', address], stdout=out)
            wait(lambda: 'NameLost' in log.read_text() or 'NameAcquired' in log.read_text(), 'the monitor')
            for args in ((), ('--no-scope',), ('--scope',)):
                torrent = box.bundle()
                box.stage(torrent)
                client = box.start(*args, DBUS_SESSION_BUS_ADDRESS=address)
                if args == ('--scope',):
                    scope = f'"app-rediwm-transfers-{box.process.pid}.scope"'
                    wait(lambda: scope in log.read_text(), 'the scope request')
                    text = log.read_text()
                    for part in ('member=StartTransientUnit', '"fail"', '"PIDs"', f'uint32 {box.process.pid}',
                                 '"app.slice"', '"CollectMode"', '"inactive-or-failed"'):
                        assert part in text, part
                else:
                    assert 'StartTransientUnit' not in log.read_text()
                if not args:
                    box.add(client, torrent)
                    client.send(op='start', id=torrent.id, files=[0, 2], ratio=0)
                    wait(lambda: 'member=Notify' in log.read_text(), 'the notification')
                    time.sleep(.3)
                    call = log.read_text().split('member=Notify', 1)[1]
                    for part in ('"Files"', 'uint32 0', '"folder-download"', '"Download complete"', '"bundle"', 'int32 -1'):
                        assert part in call, call
                client.close()
                box.stop()
            assert not started.exists(), 'a bus call started a service'
        finally:
            for process in (monitor, bus):
                if process:
                    process.kill()
                    process.wait()


def logs_tracker_errors():
    with Sandbox() as box:
        client = box.start()
        client.send(op='add', source=f'magnet:?xt=urn:btih:{1:040x}&tr=http://127.0.0.1:1/announce',
                    destination=str(box.dest))
        wait(lambda: 'Transfers: [tracker error] ' in box.log.read_text(), 'the tracker error on stderr')
        assert 'Transfers: [tracker announce] ' in box.log.read_text()


CASES = [writes_the_recorded_files_and_packets, reads_the_recorded_files, storage_identity_is_unsigned_64_bit,
         paths_survive_a_restart, saved_file_selection, unusable_state_is_left_alone, publication_survives_a_crash,
         saving_order, folder_names, refuses_unsafe_directories, refuses_root, one_instance_and_its_socket, exits_when_unused,
         saves_on_sigterm, refused_requests, packet_size, client_limit, stalled_client_is_dropped,
         closed_window_and_other_windows, file_and_transfer_limits, unsafe_staging_directory,
         add_with_files_and_stop_seeding, bus_calls, logs_tracker_errors]

if __name__ == '__main__':
    os.umask(0o077)
    if sys.argv[1:] == ['--record']:
        record()
    else:
        run_cases(CASES)
