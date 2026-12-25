# Torrent helper in Zig: plan and handoff

**Target:** 0.5.0, base branch `next`. **Status:** steps 1
(#706, #710, #718), 2 (#721), 3 (#725) and 4 (#732) are done. Chat
Claude (CLAUDE-02) does the work since 2026-12-24.
**Written:** 2026-12-24, against `next` at `0a9e47ef`.

## Goal

Move our own code in `rediwm-transfers` (about 2,200 lines of C++) to Zig. Keep
libtorrent. Remove GLib, GIO and json-glib from the helper. Users should notice
nothing: same behavior, same socket, same saved files.

**Not the goal:** a torrent engine in Zig, new torrent features, or a different
protocol between Files and the helper. The helper stays a separate process, so a
crash in libtorrent cannot take Files down.

## Owner decisions

- Keep libtorrent, behind a small C++ bridge.
- Do it for 0.5.0, by Claude in the terminal.
- Merging is the owner's call. Do not merge without asking.
- Bugs found in the C++ helper are fixed there first, in their own PR, and not
  copied (#710: the publishing hang and the missing locale).

## Release safety

The C++ helper stays the shipped one until step 5. Steps 1 to 4 can be merged
into `next` without changing what users run. If step 5 is not ready when 0.5.0 is
cut, 0.5.0 ships the C++ helper and nothing is lost. Do not delete the C++ code
before step 5.

## Before starting

- #697 must be in `next`. It adds `build/transfers.sh`, which this plan
  builds on, and fixes #694 (libtorrent and Boost 1.93 on Arch).
- Run the existing tests on the unchanged C++ helper and keep the result as the
  baseline: `zig build test-files-torrents`, and `python3 tests/transfers_panel.py`.
- Read `docs/files-torrents.md`, `src/platform/AGENTS.md` and `TESTING.md`.

## Shape

| Part | Language | Notes |
| --- | --- | --- |
| `bridge.cpp`, `bridge.h` | C++, C ABI | The only file that includes libtorrent. No policy, no file handling of ours |
| Program, event loop, protocol, state, deletion | Zig | A static library that exports `main` |
| Final link | System `c++` | Through `build/transfers.sh`, so the libtorrent probe from #697 keeps working |

**Why the system compiler links.** libtorrent uses the distribution's libstdc++.
Zig's `linkLibCpp` is libc++, a different ABI. So Zig builds a static library with
compiler-rt bundled, and `c++` links it with the bridge.

**This link was tested** on 2026-12-24 (Zig 0.17.1, libtorrent 2.0.10, Ubuntu), in
Debug and ReleaseSafe: Zig `main` opened and closed a real `lt::session`, and a C++
exception came back as an error code with its text. In Debug, GNU ld warned that
`main.o` lacks `.note.GNU-stack` and implies an executable stack. Pass
`-Wl,-z,noexecstack` and confirm with `readelf -lW` that `GNU_STACK` is `RW`. Not
tested on Arch with libtorrent 2.1.3.

### Bridge rules

- Every function is `extern "C"` and `noexcept`, and catches everything. An
  exception that crosses into Zig is undefined behavior. Failures return a code and
  copy the message into a caller's buffer.
- Zig never sees a libtorrent type. Handles are opaque pointers with explicit free
  functions. Strings and arrays are copied out into caller buffers.
- `set_alert_notify` runs on a libtorrent thread. Keep that callback in C++. It
  gets the eventfd and writes to it, nothing else. Clear it before closing the
  session.
- Turn alerts into a flat struct with a kind enum, the torrent handle and the
  error text. Zig decides what they mean.
- Keep the diagnostic lines for tracker, peer and port-mapping alerts on stderr.

The bridge needs roughly: open and close a session with our settings; load a
torrent file; parse a magnet; read and write resume data; add and remove a torrent;
status; metadata (files, sizes, pad and symlink flags); progress and priorities;
pause, resume, upload mode and limit, clear error, clear peers, reannounce, flush,
request save, move storage; pop alerts.

## Steps

One PR each. Every step ends with the baseline tests passing.

**1. Pin the current behavior with tests.** Add what the Python tests do not
cover, and run it against the C++ helper first: saved `.ini` and `.delete` files
as golden fixtures, one recorded packet of each kind, and the edge cases below. The
tests must be able to run against either helper.

**2. Bridge.** Add `bridge.cpp` and `bridge.h`, with a small test program in Zig.
Check the link on Arch. The shipped helper does not change.

**3. Zig helper without deletion.** Event loop, socket, commands, publishing,
state, restore, notification and scope. Build it only with an option such as
`-Dtransfers-impl=zig` (default `cpp`), into its own prefix, and test it with
`REDIWM_TEST_BIN_DIR`. Deletion commands return an error. A saved deletion must be
left alone, never restarted as a download. The deletion tests
run alone with `zig build test-files-torrents-deletion` (#718); this helper must
pass all the others.

**4. Deletion.** Port `helper_deletion.cpp` last, function by function, in the
same order, with no "improvements" on the way. See the rules below. Ask for a
separate review of this PR.

**Before step 5, in its own PR (#740; #739 for C++):** close the gap DOT found in the review of #732. A
folder that is moved out of the storage while it is being deleted can lose its
contents before the next check notices. The C++ helper has the same gap. See the
removal in `src/platform/safe_fs.c`, and test it with a barrier between the system
calls.

**5. Switch.** Make Zig the default and only helper. Remove the C++ files except
the bridge, the option, and `gio-unix-2.0` and `json-glib-1.0` from
`build/transfers.sh`. On 2026-12-24 nothing else in the repository used
json-glib: check again, then drop it from `packaging/arch/PKGBUILD`,
`nix/package.nix` and `scripts/install.sh`. Update `docs/files-torrents.md`. The
owner tests a real download on their machine before the merge.

## What must stay exactly the same

**Process**

- Refuses root, `umask(0077)`, ignores SIGPIPE. The runtime and state directories
  must be ours and private, or it exits.
- A second instance exits with 0: `flock` on `files-transfers.sock.lock`.
- The socket is `SOCK_SEQPACKET` at `$XDG_RUNTIME_DIR/files-transfers.sock`. At most
  32 clients, same user only.
- Timers: a 1 s tick only while something is active; a save every 30 ticks; a 5 s
  grace period at startup; exit 250 ms after the last client and transfer; a 5 s
  deadline on SIGTERM, extended while a deletion is running.
- When everything is paused and saved, libtorrent is closed and no timer runs. A
  test checks that the threads sleep.

**Protocol**

- Packets up to 192 KiB. An add is refused when the snapshot would exceed that
  minus 4 KiB. Limits: 64 transfers, 512 files, 8 MiB torrent files, 16 MiB resume
  data.
- Commands: `list`, `inspect`, `files`, `add`, `start`, `select`, `pause`,
  `resume`, `pause_all`, `stop_seeding`, `remove`, `delete_trash`,
  `delete_permanent`, and `probe_delete` in tests only.
- Snapshots list transfers sorted by id (the C++ code uses `std::map`).
- `EPIPE` and `ECONNRESET` on send do not drop a client: a window may have queued
  a command just before it closed, and that command must still run.
- Error texts reach the user. Keep them word for word.

**Saved files** in `$XDG_STATE_HOME/rediwm/transfers`

- `ID.ini`, `ID.resume` and `ID.delete` (version 2) keep their names, groups and
  keys. The Zig helper must read what the C++ one wrote, and the other way round,
  so that a user can go back to 0.4.x. Test both directions.
- Writes stay: temporary file, fsync, rename, fsync the directory.
- `storage_device` and `storage_inode` are unsigned 64-bit.

**Order of operations**

- Files are chosen while the torrent is paused and in upload mode, and it resumes
  only after libtorrent confirms the choice. Otherwise unwanted files start to
  download.
- Publishing saves the target path before the rename. Restore depends on it after
  a crash.

## Deletion rules

This code removes users' files. A mistake here is worse than any other in this
plan.

- The manifest and the recorded device and inode decide which directory is ours.
  Permanent deletion then removes everything in that one directory and nothing
  outside it. Never find a directory to delete by searching or guessing.
- Keep the phases and their order: wait for storage, pause, flush, write the
  manifest, detach, authorize, isolate by rename, remove or trash, mark complete,
  remove the state.
- Keep every identity check before and after each rename, open and removal.
- Open directories from `/` one component at a time without following links. Inside
  the tree use `openat2` with `RESOLVE_BENEATH`, `RESOLVE_NO_SYMLINKS` and
  `RESOLVE_NO_XDEV`.
- Renames use `RENAME_NOREPLACE`. No fallback without it.
- Refuse when the storage contains the original `.torrent` file.
- A pending torrent loses only its registration. Its folder stays.
- After a crash, continue only from a valid manifest. If in doubt, stop with an
  error and keep the files.
- Cleanup runs on its own thread, on a copy of the transfer. The program waits for
  it before exiting.
- Keep the `REDIWM_TORRENT_TEST_*` hooks: the crash tests use them.

`std::filesystem` does a lot here (`lexically_normal`, `canonical`,
`weakly_canonical`, `lexically_relative`). Zig's path functions differ in details
such as trailing slashes, `..` and missing files. Write a unit test for each path
rule before replacing it.

## Traps already found

- **JSON:** `std.json` writes a `[]const u8` that is not valid UTF-8 as an array of
  numbers. json-glib writes the raw bytes. File names and folders on Linux need not
  be valid UTF-8. Decide on one safe form, test it with Files' parser, and never
  send an array where a string belongs.
- **Key files:** `src/key_file` writes a string slightly differently from GLib (it
  escapes a trailing space and inner tabs). GLib decodes both, but do not compare
  files byte for byte. A destination that is not valid UTF-8 never gets that far:
  json-glib refuses the request with `Invalid transfer request`. Keep that.
- **Locale:** libtorrent 2.0 converts paths by the locale. Zig does not call
  `setlocale`, so call `setlocale(LC_CTYPE, "")` before opening a session (#710).
  libtorrent 2.1.3 does not have the problem.
- **Pausing during a check:** libtorrent 2.1.3 can report `is_finished` while it
  checks files, and then does not always send `torrent_paused` for a pause. Do not
  publish in this state (#710).
- **Trailing spaces:** GLib writes a space at the end of a value as it is, and the
  reader in `src/key_file` trims it. `state_file.zig` has its own reader (#725). The
  deletion manifest needs it too: it holds paths.
- **Device numbers:** `storage_device` is `st_dev`. `platform.fs.stat` encodes a
  device differently. Use `storage.identify`.
- **Going to sleep too early:** a restored transfer changes between two looks at it.
  What `maintain` still has to start must also keep the engine awake (#730).
- **Restoring over a deletion:** a command wakes the engine, which restores the saved
  transfers. Leave one that is being deleted alone (#730).
- **A Zig object linked by `c++`** needs `.pic`, the LLVM backend in Debug, and
  compiler-rt and the UBSan runtime from a static library.
- **Names** are cut to 512 bytes, and folder names to 160, always at a full
  character.

## Zig code to reuse

- `src/key_file`: reading and writing the state files.
- `src/dbus` `NotifyClient`: the "Download complete" notification. Check that it
  starts nothing: the C++ call uses no auto-start.
- `src/terminal_scope.zig` and `src/session/scope_request.zig`: the systemd scope.
- `src/platform`: `peer.zig` (who is connected), `fs.zig` (rename without
  replacing), `dirwalk.zig`, `wake.zig`, `clock.zig`.
- `src/files/trash.zig`: read it for the Trash format. Keep the helper's own
  stricter checks.

`src/dbus` uses the Wayland event loop. `terminal_scope.zig` shows how a program
without a compositor uses it.

## Checks for each PR

- `zig build` and `zig build test`.
- `zig build test-files-torrents` against both helpers from step 3 on; without the
  deletion tests for the Zig helper until step 4.
- From step 4 on, also run the deletion tests in a loop, at least 20 times. The
  phases depend on timing.
- `readelf -d`: the Zig helper must not list `libglib`, `libgio` or `libjson-glib`.

## Done when

- The C++ helper is gone, and only `bridge.cpp` includes libtorrent.
- Both test suites pass on the owner's machine.
- A download started with the C++ helper finishes with the Zig helper after an
  update, and the other way round.
- The owner has tested by hand: add a torrent and a magnet link, pick files, pause
  and resume, restart in the middle of a download, finish, seed, remove, move to
  Trash and restore, and delete permanently.
