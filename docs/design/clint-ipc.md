# Clint desktop IPC v1

The canonical command table and parameter schemas live in
`src/ipc/commands.zig`. The two sockets use `protocol_parse.zig` and
`protocol_stringify.zig` for newline-delimited JSON. A request such as
`{"version":1,"id":"q","command":"windows"}` gets
`{"id":"q","Ok":{"Windows":[]}}` on a desktop without mapped toplevels.
Integer and string IDs are echoed. A recognized unsupported request gets
`Err: Unsupported` after authorization. Malformed envelopes can lack an ID.

Run `python3 tools/ipc_coverage.py` for the command-by-file index or append
wire names to select rows. Of 307 top-level Python modules at the base,
202 mention ipc_client. The following counts use static calls, wrapper
expansion and literal request dictionaries. They overlap and include some
helpers. They cannot establish which suites pass.

| Request (empty params) | Ok payload | Files |
| --- | --- | ---: |
| version | Version, Classic IPC version string 0.1.0 | 5 |
| windows | Windows, WindowData list | 157 |
| focused_window | FocusedWindow, WindowData or null | 27 |
| outputs | Outputs, OutputData list | 99 |
| workspaces | Workspaces, WorkspaceData list | 14 |
| get_state | State, GetStateResult | 7 |

Both hosts fill the same wire records synchronously on the compositor
thread. Clint uses live map IDs, includes dialogs and inactive workspaces,
and excludes unmanaged menus. App IDs and titles are client claims.
Wayland PID comes from peer credentials. Xwayland's bridge PID is omitted.
Output zero owns the bar. Workspaces switch together and use the primary
head name. Without that head no slot reports focus or visibility. The
fixed view has zero camera range. Classic-only fields such as tiling
trees, scrolling columns and scanout diagnostics keep schema defaults.
Start text is withheld. Session ID lasts for one IPC server. The sequence
counts emitted Settings changes and cannot fence window mutations.

The socket remains private to the session user. Sandbox IPC grants and
lock state are checked before snapshots. Lock revokes queued snapshots,
including partial writes, by closing the stream. No new input, pixel,
inspection or automation command is granted.

## Remaining contracts

Of 125 command specs, six are covered above. Existing get_settings_state,
settings_action, spawn and event_stream filtered to settings_changed retain
their previous scope. The remaining 115 are unsupported. In particular:

* Classic event_stream can send a StateSnapshot followed by filtered events.
  Reuse needs ordered map, unmap, focus and output notifications with
  session sequence and per-peer filters. A Settings notification is
  insufficient.
* wait_for (173 files) checks a condition immediately, then owns its request
  ID until satisfaction or timeout. Classic limits each peer to 16 waits.
  A future private adapter must cancel on disconnect, revocation and lock.
* wait_for_frame (104 files) correlates a named or any output with the next
  output callback, returns WaitForFrame with output, frame_seq and
  elapsed_ms, and rejects unknown outputs. A query cannot supply this
  evidence. Do not schedule extra Clint frames for it.
* get_shell_state (93 files) needs per-output panel, chip and widget
  geometry. The aggregate shell in get_state is insufficient.

## Qualification

Run `zig build -Dnative-desktop=pixman test-native-ipc-read` in Debug and
with `-Doptimize=ReleaseSafe`. The native suite also runs the real socket
test. On a socket-capable runner use the native Settings fixture in
`nix/native-check.nix` (`tests/native_scene/kms.py --settings-only` with
the native desktop and Settings installed together). It shares the empty
desktop contract with Classic's `tests/ipc_automation.py`, then checks
Settings identity, simultaneous connections, lock, disconnect and unmap.
