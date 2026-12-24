#!/usr/bin/env python3
"""What the torrent helper deletes, and what it refuses to delete. Each case starts
from the recorded state of a deletion whose helper died, at a chosen point, and
checks every file afterwards. Without peers or Python libtorrent:

    python3 tests/files_torrent_recovery.py [case...]

files_torrents.py deletes running downloads and crashes the helper on purpose.
"""
import os
import re
import shutil

from torrent_harness import Sandbox, edit, keyfile, run_cases, wait

INTERRUPTED = 'Torrent deletion interrupted; cleanup status unknown'
RECOVERY = 'Torrent deletion recovery failed: '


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
            ({'cleanup_authorized': 'perhaps'}, invalid + ' boolean'),
            ({'storage_inode': 'many'}, invalid + ' integer'),
            ({'storage_isolated': 'true'}, RECOVERY + 'Invalid torrent isolation state'),
            ({'cleanup_completed': 'true'}, RECOVERY + 'Invalid torrent cleanup completion'),
            ({'trash_name': 'other'}, RECOVERY + 'Invalid torrent Trash destination')):
        with Deletion() as box:
            edit(box.manifest(box.torrent), **changes)
            box.refuses(message, box.storage)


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


CASES = [finishes_permanent_deletion, removed_but_not_recorded,
         finishes_moving_to_trash, completed_deletion_only_forgets, pending_deletion_only_forgets,
         refuses_without_a_valid_manifest, refuses_other_storage_paths, path_spelling,
         refuses_replaced_storage, refuses_to_delete_the_torrent_file, refuses_an_unsafe_trash,
         stops_at_an_undeletable_entry, deletes_live_transfers]

if __name__ == '__main__':
    os.umask(0o077)
    run_cases(CASES)
