#!/usr/bin/env python3
"""Deleting transfers that really download: running, paused, pending and finished,
to Trash and for good, with a crash after the move to Trash.
files_torrent_recovery.py covers what deletion refuses."""
import configparser
from pathlib import Path
import time
import urllib.parse

from torrent_swarm import Client, main, swarm, wait

def run():
    with swarm() as s:
        tmp, runtime, launch = s.tmp, s.runtime, s.launch
        payload, seeding, torrent_path, env, log = s.payload, s.seeding, s.torrent_path, s.env, s.log
        env['REDIWM_TORRENT_TEST_CRASH_AFTER_TRASH_MOVE'] = '1'
        # Production deletion must work without the integration-only
        # deletion flag. Use a pending torrent so its existing storage
        # contents are preserved by the deletion contract.
        helper = launch()
        client = Client(runtime)
        client.send(op='inspect', source=str(torrent_path))
        wanted = next(f['index'] for f in client.reply('inspect')['files']
                      if f['path'].endswith('wanted.bin'))
        production_dest = tmp/'delete-production'
        production_dest.mkdir()
        client.send(op='add', source=str(torrent_path),
                    destination=str(production_dest))
        rows = client.until(lambda r: r if r else None,
                            'production deletion fixture')
        production_id = rows[0]['id']
        production_storage = Path(rows[0]['storage'])
        production_marker = production_storage/'keep.txt'
        production_marker.write_bytes(b'preserve pending storage')
        client.error = ''
        client.send(op='delete_permanent', id=production_id)
        client.until(
            lambda r: not r and
            not (tmp/'state/rediwm/transfers'/
                 f'{production_id}.ini').exists(),
            'production deletion without test flag', 30)
        assert production_marker.read_bytes() == \
            b'preserve pending storage'
        assert not (tmp/'state/rediwm/transfers'/
                    f'{production_id}.delete').exists()
        assert not client.error, client.error
        print('PASS: production torrent deletion works without test flag')

        client.close()
        helper.kill(); helper.wait(timeout=5)
        env['REDIWM_TORRENT_TEST_DELETE'] = '1'
        helper = launch()
        client = Client(runtime)

        # Deleting an actively downloading torrent must stop writes,
        # preserve the partial payload and retain verified progress.
        seeding.set_upload_limit(16384)
        active_dest = tmp/'delete-active'
        active_dest.mkdir()
        client.send(op='add', source=str(torrent_path),
                    destination=str(active_dest))
        rows = client.until(lambda r: r if r else None,
                            'active deletion fixture')
        active_id = rows[0]['id']
        active_storage = Path(rows[0]['storage'])
        client.send(op='start', id=active_id, files=[wanted],
                    ratio=1, limit=131072)
        rows = client.until(
            lambda r: r if r and not r[0]['paused'] and
            0 < r[0]['done'] < r[0]['total'] else None,
            'partial active download', 50)
        assert rows[0]['deletion_phase'] == 'none', rows
        client.error = ''
        client.send(op='probe_delete', id=active_id)
        rows = client.until(
            lambda r: r if r and r[0]['deletion_phase'] in
            ('ready', 'failed') else None,
            'active deletion disk barrier', 25)
        assert rows[0]['deletion_phase'] == 'ready', rows
        assert rows[0]['paused'], rows
        manifest = tmp/'state/rediwm/transfers'/f'{active_id}.delete'
        assert manifest.is_file(), 'deletion ownership manifest missing'
        ownership = configparser.ConfigParser()
        ownership.read(manifest)
        assert ownership['deletion']['version'] == '2'
        assert ownership['deletion']['cleanup_authorized'] == 'false'
        assert ownership['deletion']['cleanup_completed'] == 'false'
        assert ownership['deletion']['storage_isolated'] == 'false'
        assert ownership['deletion']['torrent_id'] == active_id
        assert Path(ownership['deletion']['storage_root']) == active_storage
        assert int(ownership['deletion']['storage_device']) > 0
        assert int(ownership['deletion']['storage_inode']) > 0
        assert int(ownership['deletion']['file_count']) == 2
        manifest_files = {
            ownership[f'file-{i}']['path']:
            ownership[f'file-{i}']
            for i in range(2)
        }
        assert set(manifest_files) == {
            'bundle/wanted.bin', 'bundle/skip.bin'
        }, manifest_files
        assert manifest_files['bundle/wanted.bin']['wanted'] == 'true'
        assert manifest_files['bundle/skip.bin']['wanted'] == 'false'
        assert 0 < int(manifest_files['bundle/wanted.bin']['done']) < len(payload)
        assert int(manifest_files['bundle/skip.bin']['done']) == 0
        client.send(op='files', id=active_id)
        detail = client.reply('detail')
        progress = {f['path']: f['done'] for f in detail['files']}
        assert 0 < progress['bundle/wanted.bin'] < len(payload), detail
        before = {
            p.relative_to(active_storage): p.read_bytes()
            for p in active_storage.rglob('*') if p.is_file()
        }
        assert before, 'active download produced no payload'
        time.sleep(1)
        after = {
            p.relative_to(active_storage): p.read_bytes()
            for p in active_storage.rglob('*') if p.is_file()
        }
        assert before == after, 'payload changed after disk barrier'
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: active download deletion stops writes and preserves progress')

        # Restart clears the test fixture from libtorrent but must not
        # resurrect it. Remove its state files only after checking this.
        client.close()
        helper.kill(); helper.wait(timeout=5)
        helper = launch(); client = Client(runtime)
        rows = client.until(lambda r: r if r else None,
                            'active deletion recovery')
        assert rows[0]['id'] == active_id
        assert rows[0]['deletion_phase'] == 'failed', rows
        assert rows[0]['paused'], rows
        assert active_storage.exists(), 'recovery removed partial data'
        client.close()
        helper.kill(); helper.wait(timeout=5)
        state = tmp/'state/rediwm/transfers'
        (state/f'{active_id}.ini').unlink()
        (state/f'{active_id}.resume').unlink(missing_ok=True)
        helper = launch(); client = Client(runtime)
        client.send(op='list')
        client.until(
            lambda r: client.snapshot_count > 0 and not r,
            'active fixture cleared')

        # A user-paused torrent takes the flush path directly.
        paused_dest = tmp/'delete-paused'
        paused_dest.mkdir()
        client.send(op='add', source=str(torrent_path),
                    destination=str(paused_dest))
        rows = client.until(lambda r: r if r else None,
                            'paused deletion fixture')
        paused_id = rows[0]['id']
        paused_storage = Path(rows[0]['storage'])
        client.send(op='start', id=paused_id, files=[wanted],
                    ratio=1, limit=131072)
        client.until(lambda r: r if r and not r[0]['paused'] and
                     r[0]['done'] > 0 else None,
                     'paused fixture starts downloading', 50)
        client.send(op='pause', id=paused_id)
        client.until(lambda r: r if r and r[0]['paused'] else None,
                     'paused fixture stops')
        client.error = ''
        client.send(op='probe_delete', id=paused_id)
        rows = client.until(
            lambda r: r if r and r[0]['deletion_phase'] in
            ('ready', 'failed') else None,
            'paused deletion disk barrier')
        assert rows[0]['deletion_phase'] == 'ready', rows
        assert rows[0]['paused'], rows
        assert paused_storage.exists()
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: paused download deletion reaches disk barrier')

        client.close()
        helper.kill(); helper.wait(timeout=5)
        (state/f'{paused_id}.ini').unlink()
        (state/f'{paused_id}.resume').unlink(missing_ok=True)
        helper = launch(); client = Client(runtime)

        # Exercise deletion without removing any payload.
        probe_dest = tmp/'delete-probe'
        probe_dest.mkdir()
        client.send(op='add', source=str(torrent_path),
                    destination=str(probe_dest))
        rows = client.until(lambda r: r if r else None,
                            'pending deletion fixture')
        probe = rows[0]
        assert probe['pending'] and probe['paused'], probe
        probe_id = probe['id']
        probe_storage = Path(probe['storage'])
        marker = probe_storage/'preserve-me'
        marker.write_bytes(b'untouched')
        existing = probe_storage/'bundle/wanted.bin'
        existing.parent.mkdir(exist_ok=True)
        existing.write_bytes(b'pre-existing data')
        client.error = ''
        client.send(op='probe_delete', id=probe_id)
        rows = client.until(
            lambda r: r if r and r[0]['deletion_phase'] in
            ('ready', 'failed') else None,
            'pending deletion disk barrier')
        assert rows[0]['deletion_phase'] == 'ready', rows
        assert rows[0]['paused'], rows
        assert marker.read_bytes() == b'untouched'
        assert existing.read_bytes() == b'pre-existing data'
        pending_manifest = configparser.ConfigParser()
        pending_manifest.read(
            state/f'{probe_id}.delete'
        )
        assert pending_manifest['deletion']['pending'] == 'true'
        assert pending_manifest['deletion']['file_count'] == '0'
        assert pending_manifest.sections() == ['deletion']
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: pending torrent deletion disk barrier')

        # A durable deletion intent must prevent automatic restart.
        client.close()
        helper.kill()
        helper.wait(timeout=5)
        helper = launch()
        client = Client(runtime)
        rows = client.until(lambda r: r if r else None,
                            'interrupted deletion restored')
        assert rows[0]['id'] == probe_id, rows
        assert rows[0]['deletion_phase'] == 'failed', rows
        assert rows[0]['paused'], rows
        assert 'interrupted' in rows[0]['error'], rows
        assert not rows[0]['can_resume'], rows
        client.send(op='resume', id=probe_id)
        client.until(lambda _: 'deletion' in client.error,
                     'interrupted deletion cannot resume')
        assert marker.read_bytes() == b'untouched'
        assert torrent_path.exists()
        print('PASS: interrupted deletion cannot restart')

        # Actual pending deletion must remove registration only,
        # even when the staging directory contains existing data.
        client.close()
        helper.kill(); helper.wait(timeout=5)
        (state/f'{probe_id}.ini').unlink()
        (state/f'{probe_id}.resume').unlink(missing_ok=True)
        helper = launch(); client = Client(runtime)
        client.send(op='add', source=str(torrent_path),
                    destination=str(probe_dest))
        rows = client.until(lambda r: r if r else None,
                            'pending removal fixture')
        assert rows[0]['pending'], rows
        assert Path(rows[0]['storage']) == probe_storage, rows
        assert rows[0]['id'] == probe_id, rows
        client.error = ''
        client.send(op='delete_permanent', id=probe_id)
        client.until(
            lambda r: not r and not (state/f'{probe_id}.ini').exists(),
            'pending registration removed', 30)
        assert not (state/f'{probe_id}.resume').exists()
        assert not (state/f'{probe_id}.delete').exists()
        assert marker.read_bytes() == b'untouched'
        assert existing.read_bytes() == b'pre-existing data'
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: pending deletion removes registration and preserves existing data')

        # Permanent deletion removes the entire dedicated directory,
        # without touching its parent, siblings or symlink targets.
        permanent_dest = tmp/'delete-permanent'
        permanent_dest.mkdir()
        sibling = permanent_dest/'unrelated.txt'
        sibling.write_bytes(b'keep sibling')
        outside = tmp/'outside-storage'
        outside.mkdir()
        outside_marker = outside/'keep.txt'
        outside_marker.write_bytes(b'keep outside')

        client.send(op='add', source=str(torrent_path),
                    destination=str(permanent_dest))
        rows = client.until(lambda r: r if r else None,
                            'permanent deletion fixture')
        permanent_id = rows[0]['id']
        permanent_storage = Path(rows[0]['storage'])
        client.send(op='start', id=permanent_id, files=[wanted],
                    ratio=1, limit=131072)
        client.until(
            lambda r: r if r and not r[0]['paused'] and
            0 < r[0]['done'] < r[0]['total'] else None,
            'permanent deletion fixture downloading', 50)

        (permanent_storage/'extra.txt').write_bytes(b'remove me')
        (permanent_storage/'outside-link').symlink_to(
            outside, target_is_directory=True)
        client.error = ''
        client.send(op='delete_permanent', id=permanent_id)
        client.until(
            lambda r: not r and
            not (state/f'{permanent_id}.ini').exists(),
            'permanent deletion completed', 30)

        assert not permanent_storage.exists()
        assert not (permanent_storage.parent /
                    f'.rediwm-delete-{permanent_id}').exists()
        assert not (state/f'{permanent_id}.resume').exists()
        assert not (state/f'{permanent_id}.delete').exists()
        assert permanent_dest.is_dir()
        assert sibling.read_bytes() == b'keep sibling'
        assert outside_marker.read_bytes() == b'keep outside'
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: permanent deletion removes dedicated storage only')

        # Trash must preserve the entire torrent directory for recovery.
        trash_dest = tmp/'delete-trash'
        trash_dest.mkdir()
        trash_sibling = trash_dest/'keep.txt'
        trash_sibling.write_bytes(b'keep sibling')

        client.send(op='add', source=str(torrent_path),
                    destination=str(trash_dest))
        rows = client.until(lambda r: r if r else None,
                            'trash deletion fixture')
        trash_id = rows[0]['id']
        client.send(op='start', id=trash_id, files=[wanted],
                    ratio=1, limit=131072)
        rows = client.until(
            lambda r: r if r and r[0]['published'] else None,
            'trash fixture finishes and publishes', 50)
        trash_storage = Path(rows[0]['destination'])
        assert trash_storage == trash_dest/'bundle.download'
        assert (trash_storage/'bundle/wanted.bin').read_bytes() == payload

        trash_marker = trash_storage/'preserve-in-trash.txt'
        trash_marker.write_bytes(b'recoverable')
        trash_before = set((tmp/'data/Trash/files').iterdir()) \
            if (tmp/'data/Trash/files').exists() else set()
        client.error = ''
        client.send(op='delete_trash', id=trash_id)
        def trash_crash_or_error():
            if helper.poll() is not None:
                return True
            try:
                client.read()
            except AssertionError:
                if helper.poll() is not None:
                    return True
                return False
            if client.error:
                raise AssertionError(
                    f'Trash deletion failed before crash: {client.error}')
            return helper.poll() is not None

        try:
            wait(trash_crash_or_error,
                 'helper crashes after Trash move', 30)
        except AssertionError as error:
            log.flush()
            crash_marker = state/f'{trash_id}.trash-crash-injected'
            manifest = state/f'{trash_id}.delete'
            isolated = (
                trash_storage.parent /
                ('.rediwm-delete-' + trash_id)
            )
            trash_files = tmp/'data/Trash/files'
            trash_info = tmp/'data/Trash/info'
            trash_target = trash_files/f'rediwm-{trash_id}'
            trash_metadata = trash_info/f'rediwm-{trash_id}.trashinfo'
            helper_log = Path(log.name).read_text(
                errors='replace'
            )
            thread_states = []
            task_root = Path(f'/proc/{helper.pid}/task')
            if task_root.exists():
                for task in task_root.iterdir():
                    try:
                        thread_states.append((
                            task.name,
                            (task/'wchan').read_text().strip(),
                            (task/'comm').read_text().strip(),
                        ))
                    except OSError:
                        pass
            raise AssertionError(
                f'{error}\n'
                f'helper_pid={helper.pid}\n'
                f'helper_returncode={helper.poll()}\n'
                f'last_transfer_rows={client.rows!r}\n'
                f'crash_marker_exists={crash_marker.exists()}\n'
                f'deletion_manifest_exists={manifest.exists()}\n'
                f'deletion_manifest='
                f'{manifest.read_text(errors="replace") if manifest.exists() else "<missing>"}\n'
                f'isolated_storage_exists={isolated.exists()}\n'
                f'isolated_storage_entries='
                f'{list(isolated.iterdir()) if isolated.exists() else "<missing>"}\n'
                f'trash_target_exists={trash_target.exists()}\n'
                f'trash_metadata_exists={trash_metadata.exists()}\n'
                f'trash_files='
                f'{list(trash_files.iterdir()) if trash_files.exists() else "<missing>"}\n'
                f'trash_info='
                f'{list(trash_info.iterdir()) if trash_info.exists() else "<missing>"}\n'
                f'helper_threads={thread_states!r}\n'
                f'helper_log:\n{helper_log[-12000:]}'
            ) from error

        assert helper.returncode == 86, helper.returncode
        client.close()

        # The isolated directory has moved, but cleanup completion
        # and registration removal have not yet been persisted.
        assert not trash_storage.exists()
        assert len(set((tmp/'data/Trash/files').iterdir()) -
                      trash_before) == 1
        assert (state/f'{trash_id}.delete').exists()
        assert (state/f'{trash_id}.ini').exists()

        helper = launch()
        client = Client(runtime)
        client.until(
            lambda r: not r and
            not (state/f'{trash_id}.ini').exists(),
            'interrupted Trash deletion recovered', 30)

        trash_after = set((tmp/'data/Trash/files').iterdir())
        trashed = trash_after - trash_before
        assert len(trashed) == 1, trashed
        trashed_root = next(iter(trashed))
        trash_info = configparser.ConfigParser(interpolation=None)
        trash_info.read(
            tmp/'data/Trash/info'/f'{trashed_root.name}.trashinfo')
        assert Path(urllib.parse.unquote(
            trash_info['Trash Info']['Path'])) == trash_storage
        assert (trashed_root/'bundle/wanted.bin').read_bytes() == payload
        assert (trashed_root/'preserve-in-trash.txt').read_bytes() == \
            b'recoverable'
        assert not trash_storage.exists()
        assert not (state/f'{trash_id}.resume').exists()
        assert not (state/f'{trash_id}.delete').exists()
        assert (state/f'{trash_id}.trash-crash-injected').exists()
        assert trash_sibling.read_bytes() == b'keep sibling'
        assert torrent_path.exists()
        assert not client.error, client.error
        print('PASS: trash deletion preserves recoverable torrent directory')

        client.close()
        helper.wait(timeout=12)

if __name__ == '__main__':
    main(run)
