#!/usr/bin/env python3
"""What the torrent helper deletes, and what it refuses to delete. Each case starts
from the recorded state of a deletion whose helper died, at a chosen point, and
checks every file afterwards. Without peers or Python libtorrent:

    python3 tests/files_torrent_recovery.py [case...]
    python3 tests/files_torrent_recovery.py --record

files_torrent_deletion.py deletes running downloads and crashes the helper on purpose.
"""
import os
from pathlib import Path
import re
import shutil
import signal
import sys

from torrent_harness import Sandbox, check_recorded, edit, keyfile, record, run_cases, strace_missing, wait

INTERRUPTED = 'Torrent deletion interrupted; cleanup status unknown'
RECOVERY = 'Torrent deletion recovery failed: '


def scenarios():
    """Deletions stopped by the test probe once their manifest is complete."""
    for name, start in (('deleting', True), ('deleting-pending', False)):
        with Sandbox() as box:
            torrent = box.bundle()
            box.stage(torrent)
            client = box.start(REDIWM_TORRENT_TEST_DELETE='1')
            box.add(client, torrent)
            if start:
                client.send(op='start', id=torrent.id, files=[0])
                client.until(lambda r: r[0]['published'], 'published')
            client.send(op='probe_delete', id=torrent.id)
            client.until(lambda r: r[0]['deletion_phase'] == 'ready', 'ready')
            packets = {'snapshot': {'transfers': client.settled()}}
            client.close()
            box.stop(signal.SIGKILL)
            yield name, box, torrent, box.dest / 'bundle.download' if start else box.staging(torrent), packets


def writes_the_recorded_manifests():
    check_recorded(scenarios())


class Deletion(Sandbox):
    """A finished, published torrent whose permanent deletion was interrupted
    after its manifest was written. `trash` makes it a move to Trash."""

    def __init__(self, trash=False, pending=False):
        super().__init__()
        self.torrent = self.bundle()
        self.storage = self.stage(self.torrent)
        if not pending:
            self.storage = self.storage.rename(self.dest / 'bundle.download')
        self.install(self.torrent, 'deleting-pending' if pending else 'deleting', self.storage, resume=False)
        self.resume(self.torrent).write_bytes(b'de')
        self.isolated = self.storage.parent / f'.rediwm-delete-{self.torrent.id}'
        self.trashed = self.trash / 'files' / f'rediwm-{self.torrent.id}'
        self.trashinfo = self.trash / 'info' / f'rediwm-{self.torrent.id}.trashinfo'
        edit(self.ini(self.torrent), deletion_probe='false')
        if trash:
            edit(self.ini(self.torrent), deletion_mode=1)
            edit(self.manifest(self.torrent), mode=1)
        (self.dest / 'neighbour.txt').write_text('keep')
        self.outside = self.tmp / 'outside'
        self.outside.mkdir()
        (self.outside / 'keep.txt').write_text('keep')
        (self.storage / 'link').symlink_to(self.outside)
        (self.storage / 'unlisted.txt').write_text('not in the manifest')

    def files(self, directory):
        return {str(p.relative_to(directory)): p.read_bytes()
                for p in sorted(directory.rglob('*')) if p.is_file() and not p.is_symlink()}

    def completes(self):
        client = self.start()
        client.until(lambda r: not r and not list(self.state.iterdir()), 'the deletion was not finished')
        self.check_surroundings()

    def refuses(self, message, *kept):
        """The deletion stops with `message`; `kept` directories stay as they are
        and no command restarts the transfer."""
        before = [self.files(directory) for directory in kept]
        assert all(before), 'nothing to keep'
        client = self.start()
        row = client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', message)[0]
        assert row['error'] == message, row
        assert row['paused'] and not row['can_resume'], row
        for op in ('resume', 'start', 'remove', 'delete_permanent', 'delete_trash'):
            assert client.error(op=op, id=self.torrent.id, files=[0]) == 'Torrent deletion is in progress', op
        assert [self.files(directory) for directory in kept] == before
        assert self.ini(self.torrent).exists(), 'the failed deletion was forgotten'
        self.check_surroundings()
        # A restart does not try harder.
        client.close()
        self.stop()
        client = self.start()
        client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', message)
        assert [self.files(directory) for directory in kept] == before

    def check_surroundings(self):
        assert self.files(self.outside) == {'keep.txt': b'keep'}, 'followed a link out of the storage'
        assert (self.dest / 'neighbour.txt').read_text() == 'keep'
        assert self.torrent.path.exists()


    def unpublish(self):
        """Makes it a started download that was not published yet."""
        staging = self.staging(self.torrent)
        self.storage = self.storage.rename(staging)
        self.isolated = staging.parent / self.isolated.name
        edit(self.ini(self.torrent), published='false', publication='')
        edit(self.manifest(self.torrent), published='false', storage_root=staging, trash_original=staging)


def finishes_permanent_deletion():
    """From every point at which the helper can die, up to the last removal."""
    def nothing(box):
        pass

    def authorized(box):
        edit(box.manifest(box.torrent), cleanup_authorized='true')

    def renamed(box):
        authorized(box)
        box.storage.rename(box.isolated)

    def isolated(box):
        renamed(box)
        edit(box.manifest(box.torrent), storage_isolated='true')

    def partly_removed(box):
        isolated(box)
        shutil.rmtree(box.isolated / 'bundle/sub')

    for prepare in (nothing, authorized, renamed, isolated, partly_removed):
        with Deletion() as box:
            prepare(box)
            box.completes()
            assert not box.storage.exists() and not box.isolated.exists(), prepare.__name__
            assert not box.trash.exists()


def removed_but_not_recorded():
    """The helper died between the last removal and saving that. The C++ helper
    cannot tell this from storage that was moved away, and stops."""
    with Deletion() as box:
        edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated='true')
        shutil.rmtree(box.storage)
        client = box.start()
        row = client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', 'stopped')[0]
        assert row['error'] == 'Cannot safely open cleanup directory', row
        assert client.error(op='remove', id=box.torrent.id) == 'Torrent deletion is in progress'
        box.check_surroundings()


def finishes_moving_to_trash():
    def nothing(box):
        pass

    def renamed(box):
        edit(box.manifest(box.torrent), cleanup_authorized='true')
        box.storage.rename(box.isolated)

    def described(box):
        renamed(box)
        edit(box.manifest(box.torrent), storage_isolated='true')
        box.trashinfo.parent.mkdir(parents=True)
        box.trashinfo.write_text(f'[Trash Info]\nPath={box.storage}\nDeletionDate=2026-01-02T03:04:05\n')

    def moved(box):
        described(box)
        box.trashed.parent.mkdir()
        box.isolated.rename(box.trashed)

    for prepare in (nothing, renamed, described, moved):
        with Deletion(trash=True) as box:
            before, inode = box.files(box.storage), box.storage.stat().st_ino
            prepare(box)
            box.completes()
            assert not box.storage.exists() and not box.isolated.exists(), prepare.__name__
            assert box.files(box.trashed) == before and box.trashed.stat().st_ino == inode
            assert (box.trashed / 'link').is_symlink()
            info = box.trashinfo.read_text()
            assert re.fullmatch(rf'\[Trash Info\]\nPath={re.escape(str(box.storage))}\n'
                                r'DeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\n', info), info
            assert [p.name for p in box.trashinfo.parent.iterdir()] == [box.trashinfo.name]


def completed_deletion_only_forgets():
    """Whatever has the old name now is not ours any more."""
    with Deletion() as box:
        edit(box.manifest(box.torrent), cleanup_authorized='true', cleanup_completed='true')
        before = box.files(box.storage)
        box.completes()
        assert box.files(box.storage) == before


def pending_deletion_only_forgets():
    for trash in (False, True):
        with Deletion(trash=trash, pending=True) as box:
            before = box.files(box.storage)
            box.completes()
            assert box.files(box.storage) == before and not box.trash.exists()


def a_command_does_not_disturb_it():
    """A command wakes the engine, which restores the saved transfers. One that is
    being deleted at that moment must not start over: nothing would finish it, and
    the helper would wait for it for ever."""
    with Deletion() as box:
        client = box.start()
        wait(lambda: not box.storage.exists(), 'the deletion did not start')
        client.send(op='pause_all')
        client.until(lambda r: not r and not list(box.state.iterdir()), 'the deletion was not finished')
        box.check_surroundings()
        # Nor may it keep a later deletion waiting.
        later = box.bundle(name='later')
        box.add(client, later)
        client.send(op='delete_permanent', id=later.id)
        client.until(lambda r: not r and not list(box.state.iterdir()), 'a later deletion was not finished')
        client.close()
        wait(lambda: box.process.poll() is not None, 'the helper still waits for a deletion')


def refuses_without_a_valid_manifest():
    invalid = RECOVERY + 'Invalid torrent deletion manifest'
    with Deletion() as box:
        box.manifest(box.torrent).unlink()
        box.refuses(INTERRUPTED, box.storage)
    with Deletion() as box:
        box.manifest(box.torrent).write_text('not a key file')
        box.refuses(INTERRUPTED, box.storage)
    for changes, message in (
            ({'version': 1}, invalid), ({'torrent_id': 'a' * 40}, invalid), ({'mode': 1}, invalid),
            ({'pending': 'true'}, invalid), ({'published': 'false'}, invalid),
            ({'storage_device': 1}, invalid), ({'storage_inode': 1}, invalid),
            ({'trash_files': '/tmp'}, RECOVERY + 'Invalid torrent Trash destination'),
            ({'trash_info': '/tmp'}, RECOVERY + 'Invalid torrent Trash destination'),
            ({'cleanup_authorized': 'perhaps'}, invalid + ' boolean'),
            ({'storage_inode': 'many'}, invalid + ' integer'),
            ({'storage_isolated': 'true'}, RECOVERY + 'Invalid torrent isolation state'),
            ({'cleanup_completed': 'true'}, RECOVERY + 'Invalid torrent cleanup completion'),
            ({'trash_name': 'other'}, RECOVERY + 'Invalid torrent Trash destination')):
        with Deletion() as box:
            edit(box.manifest(box.torrent), **changes)
            box.refuses(message, box.storage)
    with Deletion() as box:
        # An identity that was never recorded matches nothing, not even itself.
        edit(box.ini(box.torrent), storage_inode=0)
        edit(box.manifest(box.torrent), storage_inode=0)
        box.refuses(invalid, box.storage)


def refuses_a_damaged_manifest():
    """One that would allow the last step, but for a single damaged place."""
    outside = RECOVERY + 'Torrent storage is outside its deletion boundary'
    for old, new, message in (
            (b'', b'', None),  # Undamaged, it finishes: the damage alone stops the others.
            (b'[deletion]\n', b' [deletion] \t\n', None),
            (b'[deletion]\n', b'[deletion]garbage\n', INTERRUPTED),
            (b'[deletion]\n', b'[deletion] # comment\n', INTERRUPTED),
            (b'[deletion]\n', b'[deletion]]\n', INTERRUPTED),
            (b'[file-0]\n', b'[file-0]garbage\n', INTERRUPTED),
            (b'\ntorrent_id=', b'\ngarbage\ntorrent_id=', INTERRUPTED),
            (b'odd;a', b'odd\\;a', outside),
            (b'a\\\\q', b'a\\q', outside)):
        with Deletion() as box:
            plain = str(box.dest)
            box.dest = box.dest.rename(box.tmp / 'odd;a\\q')
            for file in (box.ini(box.torrent), box.manifest(box.torrent)):
                file.write_text(file.read_text().replace(plain, str(box.dest).replace('\\', '\\\\')))
            isolated = (box.dest / box.storage.name).rename(box.dest / box.isolated.name)
            edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated='true')
            text = box.manifest(box.torrent).read_bytes()
            assert old in text, (old, text)
            box.manifest(box.torrent).write_bytes(text.replace(old, new) if old else text)
            if message is None:
                box.completes()
                assert not isolated.exists()
            else:
                box.refuses(message, isolated)
                assert b'cleanup_completed=false' in box.manifest(box.torrent).read_bytes()


def refuses_other_storage_paths():
    outside = RECOVERY + 'Torrent storage is outside its deletion boundary'
    for path, message in (('{dest}', outside), ('{dest}/..', RECOVERY + 'Unsafe parent directory component'),
                          ('{dest}/bundle.download/bundle', outside), ('{tmp}/outside', outside), ('/', outside),
                          ('bundle.download', outside), ('', outside)):
        with Deletion() as box:
            path = path.format(dest=box.dest, tmp=box.tmp)
            edit(box.manifest(box.torrent), storage_root=path, trash_original=path)
            box.refuses(message, box.storage)
    # The settings and the manifest agree, and are still outside.
    for publication in ('{tmp}/outside', '{dest}/neighbour', '{dest}/sub/x.download'):
        with Deletion() as box:
            path = publication.format(dest=box.dest, tmp=box.tmp)
            edit(box.ini(box.torrent), publication=path)
            edit(box.manifest(box.torrent), storage_root=path, trash_original=path)
            box.refuses(RECOVERY + 'Invalid torrent publication directory', box.storage)


def unpublished_download():
    """It is deleted from `.rediwm-partials` and nowhere else."""
    for trash in (False, True):
        with Deletion(trash) as box:
            box.unpublish()
            box.completes()
            assert not box.storage.exists() and not box.isolated.exists() and box.trashed.exists() == trash
        with Deletion(trash) as box:
            box.unpublish()
            moved = box.storage.rename(box.dest / 'moved')
            edit(box.manifest(box.torrent), storage_root=moved, trash_original=moved)
            box.refuses(RECOVERY + 'Torrent storage is outside its deletion boundary', moved)


def path_spelling():
    """Slashes and dots that change nothing are accepted for the storage root;
    its Trash original must be spelled the normal way."""
    for spelling in ('{dest}/bundle.download/', '{dest}//bundle.download', '{dest}/./bundle.download/.'):
        with Deletion() as box:
            edit(box.manifest(box.torrent), storage_root=spelling.format(dest=box.dest))
            box.completes()
            assert not box.storage.exists(), spelling
    with Deletion() as box:
        edit(box.manifest(box.torrent), trash_original=f'{box.storage}/')
        box.refuses(RECOVERY + 'Invalid torrent Trash destination', box.storage)


def refuses_replaced_storage():
    unopened = 'Cannot safely open torrent storage'
    for trash in (False, True):
        with Deletion(trash) as box:
            moved = box.storage.rename(box.dest / 'moved')
            shutil.copytree(moved, box.storage, symlinks=True)
            box.refuses('Torrent storage directory identity changed', box.storage, moved)
        with Deletion(trash) as box:
            moved = box.storage.rename(box.dest / 'moved')
            box.storage.symlink_to(moved)
            box.refuses(unopened, moved)
        with Deletion(trash) as box:
            moved = box.storage.rename(box.dest / 'moved')
            box.refuses(unopened, moved)
        with Deletion(trash) as box:
            # The storage is the same directory, reached through a link.
            real = box.dest.rename(box.tmp / 'real')
            box.dest.symlink_to(real)
            box.refuses(unopened, real / 'bundle.download')
        with Deletion(trash) as box:
            edit(box.manifest(box.torrent), cleanup_authorized='true')
            box.storage.rename(box.isolated)
            box.storage.mkdir()
            (box.storage / 'new.txt').write_text('new')
            box.refuses('Both original and isolated torrent storage exist', box.isolated, box.storage)


def refuses_a_stranger_after_the_rename():
    """Another folder, or a link, stands where the renamed storage was."""
    unopened = 'Cannot safely open torrent storage'
    for trash, isolated, folder, link in (
            (False, 'false', 'Torrent storage directory identity changed', unopened),
            (True, 'false', 'Torrent storage directory identity changed', unopened),
            (False, 'true', 'Isolated torrent storage identity changed', 'Cannot safely open cleanup directory'),
            (True, 'true', 'Trash directory identity changed', 'Trash directory identity changed')):
        with Deletion(trash) as box:
            edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated=isolated)
            moved = box.storage.rename(box.dest / 'moved')
            box.isolated.mkdir()
            (box.isolated / 'stranger.txt').write_text('keep')
            box.refuses(folder, moved, box.isolated)
        with Deletion(trash) as box:
            edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated=isolated)
            moved = box.storage.rename(box.dest / 'moved')
            box.isolated.symlink_to(moved)
            box.refuses(link, moved)
            assert box.isolated.is_symlink()
    with Deletion(trash=True) as box:
        # In Trash under our name, but not ours: this is not a finished move.
        edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated='true')
        moved = box.storage.rename(box.dest / 'moved')
        box.trashed.mkdir(parents=True)
        (box.trashed / 'stranger.txt').write_text('keep')
        box.refuses('Trash directory identity changed', moved, box.trashed)


def refuses_to_delete_the_torrent_file():
    message = 'Torrent storage contains the original torrent file'
    for trash in (False, True):
        with Deletion(trash) as box:
            source = box.storage / 'own.torrent'
            source.write_bytes(box.torrent.path.read_bytes())
            edit(box.ini(box.torrent), source=source)
            box.refuses(message, box.storage)
        with Deletion(trash) as box:
            # Named through a link into the storage.
            (box.storage / 'own.torrent').write_bytes(box.torrent.path.read_bytes())
            link = box.tmp / 'link.torrent'
            link.symlink_to(box.storage / 'own.torrent')
            edit(box.ini(box.torrent), source=link)
            box.refuses(message, box.storage)
        with Deletion(trash) as box:
            # The storage holds only a link to it.
            link = box.storage / 'own.torrent'
            link.symlink_to(box.torrent.path)
            edit(box.ini(box.torrent), source=link)
            box.refuses(message, box.storage)
        for isolated in ('false', 'true'):
            with Deletion(trash) as box:
                # Checked again once the storage has its new name.
                edit(box.manifest(box.torrent), cleanup_authorized='true', storage_isolated=isolated)
                box.storage.rename(box.isolated)
                source = box.isolated / 'own.torrent'
                source.write_bytes(box.torrent.path.read_bytes())
                edit(box.ini(box.torrent), source=source)
                box.refuses(message, box.isolated)
                # Refused before anything else was recorded.
                assert keyfile(box.manifest(box.torrent))['deletion']['storage_isolated'] == isolated


def refuses_an_unsafe_trash():
    def isolated_refusal(box, message):
        client = box.start()
        row = client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', message)[0]
        assert row['error'] == message, row
        # The storage was renamed by then, and waits there.
        assert (box.isolated / 'bundle/a.bin').read_bytes() == b'a' * 20000
        box.check_surroundings()

    with Deletion(trash=True) as box:
        box.trash.mkdir(parents=True)
        box.trash.chmod(0o755)
        isolated_refusal(box, 'Unsafe Trash directory')
    with Deletion(trash=True) as box:
        box.trash.mkdir(parents=True)
        (box.trash / 'files').symlink_to(box.outside)
        isolated_refusal(box, 'Unsafe Trash directory')
    with Deletion(trash=True) as box:
        box.trashinfo.parent.mkdir(parents=True)
        box.trashinfo.write_text('[Trash Info]\nPath=/another\n')
        isolated_refusal(box, 'Trash metadata belongs to another path')
        assert box.trashinfo.read_text() == '[Trash Info]\nPath=/another\n'
    with Deletion(trash=True) as box:
        box.trashinfo.parent.mkdir(parents=True)
        # It names the right path, but no Trash writes one this long.
        box.trashinfo.write_text(f'[Trash Info]\nPath={box.storage}\n' + '#' * 4096)
        isolated_refusal(box, 'Unsafe existing Trash metadata')
    with Deletion(trash=True) as box:
        box.trashed.mkdir(parents=True)
        (box.trashed / 'other.txt').write_text('other')
        isolated_refusal(box, 'Both isolated source and Trash destination exist')
        assert box.files(box.trashed) == {'other.txt': b'other'}


def stops_at_an_undeletable_entry():
    with Deletion() as box:
        locked = box.storage / 'bundle/sub'
        locked.chmod(0o500)
        client = box.start()
        row = client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', 'removal failed')[0]
        assert row['error'] == 'Cannot remove torrent directory entry', row
        manifest = keyfile(box.manifest(box.torrent))['deletion']
        assert (manifest['storage_isolated'], manifest['cleanup_completed']) == ('true', 'false'), manifest
        locked = box.isolated / 'bundle/sub'
        assert (locked / 'b.bin').exists()
        # Fixed, it finishes after a restart.
        locked.chmod(0o700)
        client.close()
        box.stop()
        box.completes()
        assert not box.isolated.exists()


def keeps_a_folder_that_was_moved_away():
    """Someone moves a folder while the storage is being emptied: one in it, the
    storage itself, or one that holds it. What is still in it then stays."""
    if missing := strace_missing():
        return missing
    inside = ('bundle/sub/deep', 'bundle/sub', 'bundle')
    for published, moved in (*((True, part) for part in (*inside, '.', '..')),
                             (False, '.'), (False, '..'), (False, '../..')):
        with Deletion() as box:
            if not published:
                box.unpublish()
            for part in ('bundle/a.bin', 'bundle/sub/b.bin', 'unlisted.txt', 'link'):
                (box.storage / part).unlink()
            deep = box.storage / 'bundle/sub/deep'
            deep.mkdir()
            for index in range(20):
                (deep / f'{index}.bin').write_text(str(index))
            deep = box.isolated / 'bundle/sub/deep'
            # Each removal takes a while to return: time to move the folder.
            client = box.start_traced('-e', 'inject=unlinkat:delay_exit=500000')
            wait(lambda: deep.exists() and len(list(deep.iterdir())) < 20, 'the deletion did not start')
            source = Path(os.path.normpath(box.isolated / moved))
            kept = source.rename(box.tmp / 'moved')
            before = box.files(kept)
            assert sum(Path(name).stem.isdigit() for name in before) == 19, 'moved too late'
            row = client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', 'the deletion went on')[0]
            assert box.files(kept) == before, (published, moved, len(before), len(box.files(kept)))
            assert row['error'].endswith(' was replaced'), row
            assert 'cleanup_completed=false' in box.manifest(box.torrent).read_text()
            client.close()
            box.process.wait(15)
            if moved in inside:
                # After a restart it finishes what is left, and only that.
                box.completes()
                assert not box.isolated.exists()
            else:
                # Nothing is left where the storage was, and it does not search.
                client = box.start()
                client.until(lambda r: r and r[0]['deletion_phase'] == 'failed', 'the deletion went on')
                assert 'cleanup_completed=false' in box.manifest(box.torrent).read_text()
            assert box.files(kept) == before
            assert box.files(box.outside) == {'keep.txt': b'keep'}


def deletion_order():
    """Each step is on the disk before the next one starts."""
    if missing := strace_missing():
        return missing
    for trash, renamed in ((False, False), (True, False), (False, True), (True, True)):
        with Deletion(trash) as box:
            if renamed:
                # Whether the rename reached the disk is not known: sync again.
                edit(box.manifest(box.torrent), cleanup_authorized='true')
                box.storage.rename(box.isolated)
            client = box.start_traced()
            client.until(lambda r: not r and not list(box.state.iterdir()), 'deleted')
            client.close()
            box.process.wait(15)
            manifest = str(box.manifest(box.torrent))
            storage, isolated, dest, state = map(str, (box.storage, box.isolated, box.dest, box.state))
            saved = [('sync', manifest + '.tmp'), ('rename', manifest + '.tmp', manifest), ('sync', state)]
            expected = [] if renamed else [*saved, ('rename', storage, isolated)]
            expected += [('sync', dest), *saved]
            info, trashed = str(box.trashinfo), str(box.trashed)
            temporary = f'{box.trashinfo.parent}/.{box.trashinfo.name}.tmp'
            if trash:
                expected += [('sync', temporary), ('rename', temporary, info), ('sync', str(box.trashinfo.parent)),
                             ('rename', isolated, trashed), ('sync', dest), ('sync', str(box.trashed.parent))]
            else:
                expected += [('remove', isolated + '/'), ('sync', isolated), ('remove', isolated), ('sync', dest)]
            expected += saved
            for path in (box.resume(box.torrent), box.ini(box.torrent), box.manifest(box.torrent)):
                expected += [('remove', str(path)), ('sync', state)]
            got = []
            for call in box.calls():
                if call[0] == 'write' or not call[1].startswith((state, dest, str(box.trash))):
                    continue
                if call[0] == 'rename' and call[2] in (isolated, info, trashed):
                    assert 'RENAME_NOREPLACE' in call[3], call
                # The temporary name ends in the process id. Which of the
                # contents goes first does not matter.
                event = tuple(re.sub(r'(\.trashinfo\.tmp)-\d+$', r'\1', part) for part in call[:3])
                if event[0] == 'remove' and event[1].startswith(isolated + '/'):
                    event = ('remove', isolated + '/')
                    if got[-1:] == [event]:
                        continue
                got.append(event)
            assert got == expected, '\n'.join(map(str, got))


def deletes_live_transfers():
    """The same rules when a window asks, with nothing interrupted."""
    for op in ('delete_permanent', 'delete_trash'):
        with Sandbox() as box:
            torrent = box.bundle()
            dest = box.tmp / 'a b%é;'
            dest.mkdir()
            staging = box.stage(torrent, dest)
            source = staging / 'own.torrent'
            source.write_bytes(torrent.path.read_bytes())
            client = box.start()
            client.send(op='add', source=str(source), destination=str(dest))
            client.send(op='start', id=torrent.id, files=[0, 2])
            storage = dest / 'bundle.download'
            client.until(lambda r: r and r[0]['published'], 'published')
            # The source path names the staging directory, which is gone now.
            client.send(op=op, id=torrent.id)
            client.until(lambda r: not r and not list(box.state.iterdir()), 'deleted')
            assert not storage.exists() and dest.is_dir()
            trashed = box.trash / 'files' / f'rediwm-{torrent.id}'
            assert trashed.exists() == (op == 'delete_trash')
            if trashed.exists():
                info = (box.trash / 'info' / f'rediwm-{torrent.id}.trashinfo').read_text().split('\n')
                assert info[1] == f'Path={box.tmp}/a%20b%25é%3B/bundle.download', info


CASES = [writes_the_recorded_manifests, finishes_permanent_deletion, removed_but_not_recorded,
         finishes_moving_to_trash, completed_deletion_only_forgets, pending_deletion_only_forgets,
         a_command_does_not_disturb_it,
         refuses_without_a_valid_manifest, refuses_a_damaged_manifest, refuses_other_storage_paths, unpublished_download, path_spelling,
         refuses_replaced_storage, refuses_a_stranger_after_the_rename, refuses_to_delete_the_torrent_file, refuses_an_unsafe_trash,
         stops_at_an_undeletable_entry, keeps_a_folder_that_was_moved_away, deletion_order, deletes_live_transfers]

if __name__ == '__main__':
    os.umask(0o077)
    if sys.argv[1:] == ['--record']:
        record(scenarios())
    else:
        run_cases(CASES)
