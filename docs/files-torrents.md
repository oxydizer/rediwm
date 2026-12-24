# Files transfers

Files opens `.torrent` files directly. Magnet handlers use the installed
`rediwm-transfers.desktop` entry, which invokes `rediwm-files --torrent URI`.
It advertises support without replacing an existing default application.
Downloads, like copies, are followed in the shell's Transfers panel; Files has
no list of its own.

Folder listings also show transfer status beside the name, a circular progress
indicator and a play/pause button. Hover the circle for percentage, download and
upload speeds, connected peers, seeds, known peers and ETA. A stalled or paused
download has no ETA until data is arriving again. Space toggles the focused
transfer; clicking its circle opens its files. A visible `.torrent` source gets
these controls too. Before publication, the destination folder shows a transfer
entry for the staged download; it opens as a folder and is excluded from
copy, rename, trash and drag operations. Completion replaces it with the real
published folder. No files are renamed to encode progress.

## A torrent is a folder

Opening a `.torrent` file enters it like a folder or an archive: its files
are ghosts, each with a checkbox, and browsing starts inside the folder the
torrent keeps its files in. Looking adds nothing (the helper reads the file,
`inspect`). Ticking means downloading: the first tick adds the torrent and
downloads what is ticked into the folder the `.torrent` file is in. A folder's
checkbox ticks or unticks everything in it and shows a dash while only part of
it is ticked. Space ticks the selected rows (or unticks them, when all are
ticked); clicking a row selects it without ticking it. An unticked file is
faint and shows its size; a ticked one fills with its progress; a finished
one is a real file that opens. Unticking keeps what has arrived, and ticking
more files of a finished download fetches them into its published folder.
The status bar counts the ticks and the bytes they hold.

New → New Torrent… takes a pasted magnet link and downloads into the folder
shown (a pasted `.torrent` path opens that file instead). A magnet opened from
elsewhere asks for its destination folder. Either way the folder then shows the
download as a ghost folder; it reads "Fetching file list…" until the metadata arrives, then
its files can be ticked the same way. The download's row in its destination
folder, its circle and the shell panel's Choose files… all open the same
folder view. Downloads start with ratio 1 seeding and a 1 MiB/s upload limit.
The session upload ceiling is 1 MiB/s. Peers come from trackers, the DHT and local peer
discovery; UPnP and NAT-PMP stay off, so no router ports are opened.

Downloads and seeding continue after the last Files window closes: Files stays
up without a window while the helper downloads or seeds, mirroring each
torrent as a job, so the shell's Transfers panel shows them (with their speed,
share ratio and Stop seeding) beside copies and extractions. The helper has no
tray icon of its own. A completion notification is sent when
a notification service is already running. Transfers recover when Files next
starts after logout or a helper crash; there is no new login autostart service.

## Resuming a failed download

The Transfers panel shows the error beside the failed download. Fix the
problem, then click **Resume** on that row. The row stays available even
after the last Files window closes. In Files you can also click the play
button or press Space on the transfer in its destination folder.

Resume keeps the same download, its selected files and the pieces already
on disk. If the destination folder already exists, rename that folder
before resuming. Files can then finish moving the staged download into
place. A torrent awaiting its first file selection still needs files
chosen, and a torrent being deleted cannot be resumed.

## Build

Install development packages for **libtorrent-rasterbar**, **gio-unix-2.0**
and **json-glib-1.0**, plus a system C++17 compiler and pkg-config. The helper
is compiled with the system compiler to match the distribution's C++ ABI;
it is a native Linux helper. The tested libtorrent version is 2.1.2. Files
itself does not link C++ or libtorrent. `zig build` and `zig build files`
build and install `rediwm-transfers` beside `rediwm-files`.

## Storage and lifetime

The per-user helper listens on `$XDG_RUNTIME_DIR/files-transfers.sock`, mode
0600, with a singleton flock and same-user credential checks. The socket name
must not match the compositor's `rediwm-*.sock` discovery pattern. Files uses
nonblocking messages and a bounded connection-start deadline, not idle polling.
The helper sends bounded snapshots, disconnecting stalled subscribers rather
than blocking its engine. It permits up to 64 transfers and 512 files per
torrent; local torrent metadata is limited to 8 MiB.

Resume data and transfer settings live under
`$XDG_STATE_HOME/rediwm/transfers`, or `~/.local/state/rediwm/transfers`. Writes
use temporary files, fsync and rename. Active sessions checkpoint every 30
seconds and on state changes. SIGTERM requests final resume data with a bounded
shutdown deadline. The helper releases libtorrent entirely once all transfers
are paused and outstanding save alerts have drained; attached Files windows
then require no torrent worker timers. With no clients and no active transfers,
the helper exits. A later command restores the engine from saved state.

Incomplete data lives in the selected folder's private
`.rediwm-partials/INFOHASH/` directory. Completion pauses disk activity and
atomically publishes that whole directory as `TORRENT-NAME.download/`, retaining
the torrent's internal paths. Existing destination folders are never replaced.
The storage path is then updated and seeding resumes if allowed. A collision
pauses the transfer and preserves its partial data; rename the conflicting
folder and Resume to retry. This staging scheme keeps incomplete files out of
the normal folder view and thumbnail pipeline.

Remove (cancel in the panel) always keeps payloads, including partials. Adding the same torrent to the same folder again takes up its partial data. Moving or editing files outside the transfer
engine can interrupt seeding; pause/remove the transfer before reorganizing
its data. This version does not include tracker editing, torrent creation,
streaming previews or automatic move tracking.

## Validation

`zig build test-files-torrents` runs real engine and headless UI tests
without contacting public peers, trackers or the user's session bus. Set
`REDIWM_TEST_BIN_DIR` to an alternate build's `bin` directory to exercise it. The
fixture network shim is never installed or linked into production binaries.

Two of its suites pin the helper's contract, so that another helper can be held
to it. They need neither peers nor Python's libtorrent module:

* `tests/files_torrent_contract.py`: startup, packets, limits, error texts and
  saved files.
* `tests/files_torrent_recovery.py`: what a deletion removes, resumes after a
  crash and refuses.

`zig build test-files-torrents-deletion` runs everything that deletes: that
suite and `tests/files_torrent_deletion.py`, which deletes real downloads. The
other suites never ask the helper to delete, apart from checking that
`probe_delete` is unknown outside tests.

Each of the Python suites takes case names as arguments. The files in
`tests/fixtures/torrents` were recorded from the C++ helper with `--record` of the
contract and recovery suites; do not record them again to make a different helper
pass.

### The helper in Zig

`-Dtransfers-impl=zig` builds the replacement for the C++ helper instead of it. It
does everything the C++ helper does. **Do not install it** until it is the default:
it deletes users' files, and people must have tried it first. To hold it to the
contract, give it a prefix of its own and name that in the tests:

```sh
zig build files -Dtransfers-impl=zig --prefix ~/.cache/rediwm-zig-helper
REDIWM_TEST_BIN_DIR=~/.cache/rediwm-zig-helper/bin python3 tests/files_torrent_contract.py
REDIWM_TEST_BIN_DIR=~/.cache/rediwm-zig-helper/bin python3 tests/files_torrents.py
REDIWM_TEST_BIN_DIR=~/.cache/rediwm-zig-helper/bin python3 tests/files_torrent_recovery.py
REDIWM_TEST_BIN_DIR=~/.cache/rediwm-zig-helper/bin python3 tests/files_torrent_deletion.py
```

Deletion is in three files. `helper.zig` takes the torrent out of libtorrent step by
step, `deletion.zig` writes and checks the manifest, and `cleanup.zig` touches files,
on a thread of its own. If you change `cleanup.zig`, take out the check you changed
and see that `files_torrent_recovery.py` fails: a safety check that no test needs
will be lost one day.

`zig build test-files-torrents-bridge` runs its unit tests and those of `bridge.h`,
its C interface to libtorrent. They stay on loopback. Run it as a normal user: one
case is skipped for root.

Both helpers read each other's saved files. Two things to keep in mind:

* `storage_device` is `st_dev`. `platform.fs.stat` encodes a device differently, so
  comparing with it would refuse every transfer that is already there.
* GLib writes a space at the end of a value as it is, and `src/key_file`'s reader
  trims it. `state_file.zig` has its own reader for that reason.

See `TESTING.md` for dependencies and isolation rules.
