#!/usr/bin/env python3
"""Real libtorrent transfers, private D-Bus/state and loopback-only networking.
Deletion is in files_torrent_deletion.py."""
from pathlib import Path
import time
import libtorrent as lt

from torrent_swarm import Client, main, swarm, wait

def run():
    with swarm() as s:
        tmp, runtime, launch = s.tmp, s.runtime, s.launch
        dest, payload, extra, torrent_path = s.dest, s.payload, s.extra, s.torrent_path
        helper = launch(); client = Client(runtime)
        # Looking into a torrent file adds nothing.
        client.send(op='inspect', source=str(torrent_path))
        inspected = client.reply('inspect')
        assert sorted(f['path'] for f in inspected['files']) == ['bundle/skip.bin', 'bundle/wanted.bin'], inspected
        assert inspected['name'] == 'bundle' and inspected['source'] == str(torrent_path)
        time.sleep(.3); assert not client.read(), 'inspect added a transfer'
        client.send(op='add', source=str(torrent_path), destination=str(dest))
        rows = client.until(lambda r: r if r else None, 'metadata')
        row = rows[0]; tid = row['id']
        assert row['pending'] and row['metadata'] and row['paused'], row
        assert row['source'] == str(torrent_path) and row['download_directory'] == str(dest)
        assert all(isinstance(row[k], int) and row[k] >= 0 for k in ('peers', 'known_peers', 'seeds'))
        wanted = next(f['index'] for f in row['files'] if f['path'].endswith('wanted.bin'))
        skipped = next(f['path'] for f in row['files'] if f['path'].endswith('skip.bin'))
        client.send(op='add', source=str(torrent_path), destination=str(dest))
        client.until(lambda _: 'already' in client.error, 'duplicate rejected')
        client.send(op='start', id=tid, files=[wanted], ratio=1, limit=131072)
        client.until(lambda r: r and not r[0]['pending'] and not r[0]['paused'], 'download starts')
        client.close()  # Files exit must not own the session's lifetime.
        time.sleep(2)
        assert helper.poll() is None, 'closing Files stopped the torrent'
        # Recovery of an active transfer after abrupt process death.
        resume = tmp/'state/rediwm/transfers'/f'{tid}.resume'
        def saved_selection():
            if not resume.exists(): return False
            params = lt.read_resume_data(resume.read_bytes())
            return not (params.flags & lt.torrent_flags.paused) and params.file_priorities[wanted] > 0 and sum(p > 0 for p in params.file_priorities) == 1
        wait(saved_selection, 'running selected-file checkpoint')
        helper.kill(); helper.wait(timeout=5)
        helper = launch()
        client = Client(runtime)
        rows = client.until(lambda r: r if r and r[0]['published'] else None, 'selected download finishes', 50)
        completed = rows[0]
        assert (Path(completed['destination'])/'bundle/wanted.bin').read_bytes() == payload
        assert not (Path(completed['destination'])/skipped).exists(), 'unselected file downloaded'
        assert not completed['paused'], 'seeding should continue'
        client.send(op='files', id=tid)
        files = {f['path']: f for f in client.reply('detail')['files']}
        assert files['bundle/wanted.bin']['wanted'] and files['bundle/wanted.bin']['done'] == len(payload), files
        assert not files[skipped]['wanted'], files
        client.send(op='select', id=tid, files=[])
        client.until(lambda _: 'Keep at least one' in client.error, 'empty selection rejected')
        # Ticking another file of a finished download fetches it into place.
        extra_index = next(f['index'] for f in files.values() if f['path'] == skipped)
        client.send(op='select', id=tid, files=[wanted, extra_index])
        target = Path(completed['destination'])/skipped
        wait(lambda: target.exists() and target.read_bytes() == extra, 'newly ticked file downloads', 50)
        client.send(op='files', id=tid)
        files = {f['path']: f for f in client.reply('detail')['files']}
        assert files[skipped]['wanted'] and files[skipped]['done'] == len(extra), files
        client.send(op='list')
        client.send(op='pause', id=tid)
        client.close()  # A queued command must survive an immediate window close.
        client = Client(runtime)
        client.until(lambda r: r and r[0]['paused'], 'pause before disconnect')
        # Once saves and the final active timer drain, every surviving
        # helper thread sleeps; a visible idle Files window needs no ticks.
        time.sleep(2.5)
        def switches():
            result={}
            for task in Path(f'/proc/{helper.pid}/task').iterdir():
                try:
                    values=[int(line.split(':')[1]) for line in (task/'status').read_text().splitlines() if line.startswith(('voluntary_ctxt_switches:', 'nonvoluntary_ctxt_switches:'))]
                    result[task.name]=sum(values)
                except FileNotFoundError: pass
            return result
        before=switches(); time.sleep(1.2); after=switches()
        deltas={tid:after[tid]-count for tid,count in before.items() if tid in after}
        assert all(delta==0 for delta in deltas.values()), f'idle thread wakeups: {deltas}'
        print(f'PASS: idle per-thread context-switch deltas {deltas}')
        client.close()
        helper.wait(timeout=12)
        helper = launch(); client = Client(runtime)
        rows = client.until(lambda r: r if r else None, 'saved session restored')
        assert rows[0]['paused'] and rows[0]['published'] and not rows[0]['pending'], rows
        client.send(op='resume', id=tid)
        client.until(lambda r: r and not r[0]['paused'], 'resume')
        client.send(op='stop_seeding')
        client.until(lambda r: r and r[0]['paused'], 'stop seeding')
        client.send(op='remove', id=tid)
        client.until(lambda r: not r, 'remove transfer')
        assert (Path(completed['destination'])/'bundle/wanted.bin').read_bytes() == payload, 'remove deleted data'
        # Existing publication folder is never replaced.
        client.send(op='add', source=str(torrent_path), destination=str(dest))
        rows = client.until(lambda r: r if r else None, 're-add')
        storage = Path(rows[0]['storage']); (storage/'bundle').mkdir(exist_ok=True)
        (storage/'bundle/wanted.bin').write_bytes(payload)
        client.send(op='start', id=tid, files=[wanted], ratio=0, limit=131072)
        rows = client.until(lambda r: r if r and 'Destination' in r[0]['error'] else None, 'collision rejected', 50)
        assert (Path(completed['destination'])/'bundle/wanted.bin').read_bytes() == payload
        assert rows[0]['paused'] and rows[0]['can_resume']
        original = Path(completed['destination'])
        previous = dest/'previous'
        original.rename(previous)
        staged_inode = (storage/'bundle/wanted.bin').stat().st_ino
        client.send(op='resume', id=tid)
        rows = client.until(lambda r: r if r and r[0]['published'] else None,
                            'Resume publishes the staged download after a collision')
        assert rows[0]['id'] == tid and not rows[0]['error'], rows
        assert (original/'bundle/wanted.bin').stat().st_ino == staged_inode
        assert (original/'bundle/wanted.bin').read_bytes() == payload
        assert (previous/skipped).read_bytes() == extra
        assert not (original/skipped).exists()
        client.send(op='remove', id=tid)
        client.until(lambda r: not r, 'remove second transfer')

        # A disk failure can interrupt applying the file selection itself.
        retry_dest = tmp/'retry'
        retry_dest.mkdir()
        client.send(op='add', source=str(torrent_path), destination=str(retry_dest))
        rows = client.until(lambda r: r if r else None, 'add retry fixture')
        assert not rows[0]['can_resume'], rows
        storage = Path(rows[0]['storage'])
        storage.chmod(0o500)
        try:
            client.send(op='start', id=tid, files=[wanted], ratio=0, limit=131072)
            # libtorrent's own error shows a moment before the helper has
            # handled it and offers Resume.
            rows = client.until(lambda r: r if r and r[0]['error'] and r[0]['paused'] and
                                r[0]['can_resume'] else None, 'write failure surfaced')
            client.close()
            helper.wait(timeout=12)
        finally:
            storage.chmod(0o700)
        helper = launch(); client = Client(runtime)
        rows = client.until(lambda r: r if r else None, 'failed selection restored')
        assert rows[0]['error'] and rows[0]['can_resume'] and rows[0]['paused'], rows
        client.send(op='resume', id=tid)
        rows = client.until(lambda r: r if r and r[0]['published'] else None, 'retry after write failure', 50)
        assert rows[0]['id'] == tid and not rows[0]['error'], rows
        retried = Path(rows[0]['destination'])
        assert (retried/'bundle/wanted.bin').read_bytes() == payload
        assert not (retried/skipped).exists()
        client.send(op='remove', id=tid)
        client.until(lambda r: not r, 'remove retried transfer')
        print('PASS: Resume retries publication and a failed file selection without losing data')
        magnet_dest=tmp/'magnet'; magnet_dest.mkdir()
        client.send(op='add',source=lt.make_magnet_uri(lt.torrent_info(str(torrent_path))),destination=str(magnet_dest))
        rows=client.until(lambda r:r if r and r[0]['metadata'] else None,'magnet metadata',30)
        assert rows[0]['pending'] and rows[0]['done']==0, rows
        client.send(op='remove',id=rows[0]['id']); client.until(lambda r:not r,'remove magnet')
        # Added again, it takes up its partial-download folder.
        client.error = ''
        client.send(op='add',source=lt.make_magnet_uri(lt.torrent_info(str(torrent_path))),destination=str(magnet_dest))
        rows=client.until(lambda r:r if r else None,'magnet added again',30)
        assert not client.error, client.error
        client.send(op='remove',id=rows[0]['id']); client.until(lambda r:not r,'remove magnet again')

        client.close()
        helper.wait(timeout=12)
        print('PASS: inspection, file selection and reselection, real transfer, background lifetime, crash recovery, magnet metadata, seeding, persistence, pause/resume, removal and no-clobber publication')

if __name__ == '__main__':
    main(run)
