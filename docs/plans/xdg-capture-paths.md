# XDG capture destinations and human-readable filenames

Status: implemented and qualified (Debug), 2026-12-12. Branch
`fix/xdg-capture-paths`, based on `origin/master` (`897e65a8`); one commit per
batch (A1 plan, A2 shared infrastructure, B1 screenshots, B2 recordings, C1
consumers). Physical-display manual verification and the ReleaseSafe build
wait for PR preparation, per the development procedure.

Qualification record (headless, nested sessions, Debug builds):
`zig build test` green (838 passed, 2 skipped — the pre-existing skips);
`test-platform` (resolver + `fs.removeEmptyFile`) and
`test-capture-destination` (timestamps, default destinations, reservation
suffixes, atomic publish, six-thread same-second publish) green;
`tests/recording.py` (picker, fractional crop, targeted stop, lock
finalize, configured XDG destination, failed-capture placeholder cleanup),
`tests/screenshot_tool.py` (scales 1/1.5/dual, clipboard equality, configured
XDG destination), `tests/screenshot_regressions.py` (atomic publication in
every fault mode, publish-race suffix) and `tests/terminal_tabs.py` (paste
path) all pass against the rebuilt compositor and recorder.

Default screenshot and recording destinations follow the XDG user directories,
and both capture types get one shared, human-readable filename policy:

| Property | Screenshots | Video recordings |
| --- | --- | --- |
| XDG directory | `XDG_PICTURES_DIR` | `XDG_VIDEOS_DIR` |
| Subdirectory | `Screenshots` | `Recordings` |
| Default destination | `~/Pictures/Screenshots` | `~/Videos/Recordings` |
| Filename prefix | `Screenshot-` | `Recording-` |

Filenames are `Prefix-YYYY-MM-DD_HH-MM-SS` plus the capture format's extension
(`Screenshot-2026-12-12_16-46-00.png`, `Recording-2026-12-12_16-46-00.mp4`):
local time, zero-padded numeric fields, no locale-dependent formatting, no
Unix timestamps. Explicit output paths supplied by callers keep their exact
current behavior. Existing captures are never moved, renamed or overwritten.

## A1 — source audit

### Capture entry points

| Entry point | Path today | Notes |
| --- | --- | --- |
| `src/config_runtime/actions.zig:414` `screenshot(server, region)` | — | Shortcut dispatch. Region opens the picker; full output calls `selector.save(server, output, null)`. Never passes an output path. |
| `src/screenshot/selector.zig:336` `capture()` | — | Picker toolbar: screenshot mode → `save()`; recording mode → `recording.start()`. |
| `src/screenshot/selector.zig:350` `saveInner` | **builds the default screenshot destination** | `$HOME/Screenshots` (line 354) and `Screenshot-{sec}-{nsec}-{job}.png` from raw `CLOCK_REALTIME` plus `next_job_id` (lines 357–359). Creates the directory with `createDirPath` (line 356). The only screenshot filename construction site. |
| `src/capture/recording.zig:30` `launch` | **builds the default recording destination** | `$HOME/Videos` (line 36) and `Recording-{ns}.mp4` from `std.Io.Clock.real` nanoseconds (lines 39–40). Creates the directory, passes the path to the `rediwm-recorder` child in `argv` (line 55), keeps it in `self.path` for the completion notification. The only recording filename construction site. |
| `src/capture/recording.zig:110` `toggle` | — | `record_screen` shortcut → picker in recording mode; stop while recording. |
| IPC `screenshot` action | explicit | `ScreenshotParams.path` (`src/ipc/protocol_data.zig:271`): optional absolute path, ≤4096 chars (`protocol_params.zig:444`). Unchanged by this work. |
| `rediwm-msg action screenshot --save <file>` | explicit | Client-side base64 decode written with `O_EXCL` (`src/msg/main.zig:271`). Unchanged. |

Recording has no IPC entry point; only `stop_all_capture` touches capture
clients. Taskbar capture controls are stop-only. The greeter never captures:
`launch`/`toggle` refuse `greeter_mode` explicitly, and screenshots are
refused by the greeter's permanent lock (`queueRequest` returns
`SessionLocked`; the greeter has no IPC and no notifications manager).

### Output file creation and overwrite behavior

The two backends do **not** have identical file creation semantics:

* **Screenshot** (`src/screenshot/save.zig`): the worker thread encodes the
  PNG in memory, writes it to a `mkostemp` staging file in the destination
  directory (`.rediwm-screenshot-XXXXXX`), fsyncs, closes, then publishes with
  `platform.fs.renameNoReplace` (atomic no-replace on Linux). A collision
  fails the capture (`PublishFailed`); a failure leaves no file behind.
  Publication is atomic: file browsers only ever see a complete PNG.
* **Recording** (`src/recorder/encoder.zig`): the `rediwm-recorder` child
  writes MP4 bytes to `{path}.part-XXXXXX` and only at `finish()` fsyncs and
  `renameNoReplace`s onto the destination (line 171). A collision is
  discovered **at the end of the recording** and fails it. `deinit`/failure
  paths unlink the staging file (verified by `tests/recording.py`).
* `queueRequest` pre-checks explicit destination paths
  (`src/screenshot/capture.zig:223–235`): absolute required, an existing file
  means `FileExists`. The final publish still relies on `renameNoReplace`,
  which preserves the guarantee against races and symlinks.

`platform.fs.renameNoReplace` is atomic on Linux; on FreeBSD it is a
link/unlink pair (file) and check-then-rename (directory) — see
`src/platform/AGENTS.md`. Both OSes are supported by every mechanism this
plan uses; no new platform calls are required except a plain `rename` for the
recorder's final publish (below).

### Existing XDG user-directory infrastructure

There is no shared resolver. Two purpose-specific parsers exist:

* `src/icon_theme.zig:629` `folderName` — reads
  `$XDG_CONFIG_HOME/user-dirs.dirs` (fallback `$HOME/.config`) to map a path
  to a folder icon name. Unquotes with `ui.theme.unquote`, expands a
  `$HOME/` prefix. Scan-time only.
* `src/files/pins_store.zig` — sidebar bookmarks resolve
  `XDG_PICTURES_DIR`/`XDG_VIDEOS_DIR` etc. from the same file
  (`defaultPath`, lines 277–288, with its own unquote import).

Both are prior art for the parsing rules, but neither is shaped for reuse
(one returns icon names, the other feeds a bookmarks table). This plan adds a
shared resolver instead of forking either; migrating `icon_theme.folderName`
and `pins_store.defaultPath` onto it is a follow-up, out of scope here.

### Existing local-time infrastructure

`platform/clock.zig` is monotonic-only. Wall-clock reading is ad hoc at both
capture sites (raw `clock_gettime(CLOCK_REALTIME)` in `saveInner`;
`std.Io.Clock.real` — its only user in `src/` — in `launch`). Local-time
conversion elsewhere in the compositor goes through libc `localtime_r` with
the `src/c` bindings (`src/calendar.zig:262`, `src/taskbar/clock.zig:75`,
`src/ui/value_format.zig:27`). Zig's std has no timezone support; `localtime_r`
(respecting `/etc/localtime` and `TZ`, numeric fields unaffected by locale)
is the codebase's established mechanism and adds no dependency.

### Consumers of the saved path

* **Notifications carry the path as body text, and nothing else consumes it.**
  `onWorkerComplete` (`src/screenshot/capture.zig:498`) posts
  "Screenshot saved and copied" with `res.path` (and copies the PNG to the
  clipboard, unchanged); `recording.zig:161` posts "Recording saved" with
  `self.path`. No open-file or show-in-folder action exists anywhere
  (`src/reveal.zig` is the session fade veil; notification actions
  (`&.{}` at both call sites) are D-Bus/IPC-only and never touch files).
  Consumers therefore stay correct if and only if `res.path` and
  `self.path` are the **actual final path, collision suffix included** —
  which this plan makes exact at allocation time. No consumer reconstructs
  a capture filename (verified by grep).
* **Documentation**: `docs/wiki/Apps-and-Services.md:152` is the only text
  stating a destination ("a silent MP4 in `~/Videos`"). README and wiki
  shortcut tables name no destination. The IPC wiki pages describe `--path`
  / `--save` behavior, which does not change.
* **Settings**: no Control Center text describes capture save locations
  (only shortcut names/descriptions in
  `control_center/sections/shortcut_catalogue.zig`).
* **Translations**: the path is passed untranslated as the notification
  body; no msgid changes are needed for the destination change.

### Tests that depend on old paths or formats

| Test | Dependency |
| --- | --- |
| `tests/screenshot_tool.py:81` | globs `tmp/Screenshots/*.png`; line 135 asserts `tmp/Videos` does not exist |
| `tests/screenshot_regressions.py:89` | `folder = tmp / "Screenshots"`; also asserts atomic publication and no staging leftovers |
| `tests/recording.py:340` | `shots = tmp / "Videos"`; `.part-*` staging assertions stay valid |
| `tests/terminal_tabs.py:72` | globs `$HOME/Screenshots/*.png` |
| `tests/screenshot_save_hook.c:19` | keys on the `.rediwm-screenshot-` staging name — unchanged by this plan |
| `tests/recorder_failpoints.c` | recorder fault injection — unchanged, extended use for placeholder cleanup |

No Zig unit test asserts the old filename format (suites glob `*.png`/`*.mp4`),
and no `*_tests.zig` exists under `src/screenshot/` or `src/capture/`. The
compositor unit-test root is `src/ui_tests.zig`; platform-file tests need
dedicated `addTest` steps importing `platform_mod`
(`build/tests.zig:121–123` pattern), because a dependency module's file tests
are not collected by executable test roots.

## Design

### Shared infrastructure (A2)

Two layers; screenshot and recording code never duplicates either.

**1. `src/platform/user_dirs.zig`** — XDG user-directory resolution, std-only
plus libc, in the module every artifact can import:

```
pub fn resolve(a, io, env, key) ![]u8   // key: "XDG_PICTURES_DIR" | "XDG_VIDEOS_DIR"
```

* Read `$XDG_CONFIG_HOME/user-dirs.dirs`; when `XDG_CONFIG_HOME` is unset or
  empty, `$HOME/.config/user-dirs.dirs`.
* Parse the shell-style assignments `KEY="value"` line by line: trim
  whitespace/comments, require double quotes, strip them, no evaluation —
  the file is never sourced or executed, and no external command runs.
* Accept absolute values and the standard `$HOME`/`$HOME/...` substitution;
  `$HOME` alone is a valid directory. Localized names and spaces pass through
  verbatim.
* An entry that is missing, relative, unquoted or empty is invalid.
* `HOME` unset/empty is an explicit error (`NoHomeDirectory`, matching the
  existing call sites).
* Fallback for a missing or invalid entry: `$HOME/Pictures` /
  `$HOME/Videos` — reported by the caller, never silently redirected to
  another directory by the resolver.
* The function takes `env` and `io` parameters, so tests control `HOME`,
  `XDG_CONFIG_HOME` and the config file contents explicitly and never depend
  on the developer's real XDG configuration.

**2. Time** — the wall clock keeps its one existing reader: callers pass
  `std.Io.Clock.real` seconds into the shared naming policy, ending the
  private `clock_gettime(CLOCK_REALTIME)` use; `platform/clock.zig` stays
  monotonic-only, as its contract says. Local conversion goes through
  the compositor's existing translated libc bindings (`c.localtime_r`, the
  `calendar.zig`/`taskbar/clock.zig` pattern), which numeric-fields use
  keeps locale-free. `platform/fs.zig` gains `Stat.size` and
  `removeEmptyFile` (stat, then unlink only an empty regular file): both the
  compositor and the recorder child import `platform`, so the reservation
  cleanup is one function on both sides of the process boundary.

**3. `src/capture/destination.zig`** — capture naming policy shared by
  `screenshot/selector.zig` and `capture/recording.zig` (imports `platform`
  and std only, never `Server`, so it unit-tests standalone):

* `formatTimestamp(fields, buf) []const u8` — `YYYY-MM-DD_HH-MM-SS`,
  zero-padded, pure, fed by `clock.localFields`.
* `screenshotBase(a, io, env, now) ![]u8` — resolve `XDG_PICTURES_DIR`, join
  `Screenshots`, build `Screenshot-<timestamp>.png`.
* `recordingBase(...)` — same with `XDG_VIDEOS_DIR`, `Recordings`,
  `Recording-<timestamp>.mp4`.
* `claimExclusive(dir, base, ext, a) ![]u8` — reserve a destination name:
  try `base.ext`, then `base-001.ext` … `base-999.ext`, each with an
  `O_EXCL` `openat` create (mode 0600); the first success closes the fd and
  returns the path. A taken name (existing capture, concurrent capture,
  external file) advances the suffix; the existing file is never touched.
  Exhausting the suffixes or a creation failure is an error — the caller
  reports it through the existing notification path.
* `publishWithSuffix(temp, dir, base, ext, a) ![]u8` — screenshot-side
  atomic publish: `renameNoReplace(temp, candidate)` per candidate in the
  same suffix order; the first success is the final path. Atomic on Linux,
  and on FreeBSD the link/unlink form still never overwrites; a race loser
  gets the next suffix. No placeholder ever exists.

Directory creation stays at the call sites (`createDirPath`, existing
permission-failure reporting); `destination.zig` only names and reserves.

### Screenshot integration (B1)

`saveInner` builds the base destination via `screenshotBase` and marks the
queued job `auto_path: true` (`PendingJob`/`Job` gain the flag; `path`
carries the base). `queueRequest`'s existence pre-check applies to explicit
paths only — an auto path has no final name until publication. The worker, on
publish, calls `publishWithSuffix` and puts the **actual** path in
`Result.path`; the notification (and IPC reply, which for shell captures is
not used, and for explicit captures is unchanged) therefore names the file
that exists, suffix included. Failure modes keep today's staging-file
cleanup and error strings. Explicit-path captures (`params.path` given)
take none of the new code: pre-check, `writePngFile`, `renameNoReplace` and
the `FileExists` reply are byte-identical. Clipboard behavior is untouched.

### Recording integration (B2)

`launch` builds the base via `recordingBase`, then **reserves** it with
`claimExclusive` — an empty 0600 placeholder at the final path, created at
recording start, passed to the child unchanged through `argv`. This is the
one place a placeholder exists, and it is the mechanism that makes
start-time naming safe: the name is exclusively owned before the first frame,
so concurrent or same-second captures cannot collide, and the notification
path is exact. The child records into its `.part-*` staging file as today;
`encoder.finish` publishes with a plain `rename` (atomic replace) onto
**our own placeholder** instead of `renameNoReplace` — the only writer that
can be replaced is the reservation itself. Failed or cancelled recordings
must not leave the placeholder:

* The compositor unlinks it in `exited` when the child did not exit
  successfully (stop-and-save is a *successful* exit; `RecordingInProgress`
  still means one recording at a time, so the reservation's owner is
  unambiguous).
* The child unlinks the placeholder itself on any path that returns/errs
  before the final rename (only when the destination is still a 0-byte
  file), so a compositor death does not orphan it either.

The staging-file assertions in `tests/recording.py` are unaffected: a
recording in progress still shows only `.part-*`; the placeholder differs
from a published capture in that it is 0 bytes, which the updated suites
assert. Filename generation stays at start (already the case for the
lifecycle: `self.path` is set in `launch` and used by `exited`).

### Consumer integration (C1)

* Notifications already print `res.path`/`self.path`; with exact allocation
  they now always name the actual file. No wording change is required; the
  path remains the untranslated body.
* Open-file / show-in-folder actions: audited, none exist; nothing to wire.
* Settings text: audited, none describes a save location; nothing to change.
* `docs/wiki/Apps-and-Services.md:152` — replace the `~/Videos` destination
  with the XDG-aware wording for both capture types.
* Update the four Python suites listed above to the new default folders
  (`$HOME/Pictures/Screenshots`, `$HOME/Videos/Recordings`) and add
  fixtures that exercise a customized `user-dirs.dirs` (custom
  `XDG_CONFIG_HOME`, localized/spaced/absolute/`$HOME` entries) against the
  running compositor, plus a same-second suffix case. Existing captures in
  test fixtures are only ever appended to.

### Qualification (C2)

`zig build` (Debug), `zig build test`, the dedicated new unit-test steps, and
the updated suites: `tests/screenshot_tool.py`,
`tests/screenshot_regressions.py`, `tests/recording.py`, and
`tests/terminal_tabs.py` (paste path). Manual verification: default
screenshot (region and full output) lands in the XDG destination with the new
name and reaches the clipboard; a same-second repeat suffixes correctly; an
explicit `--path` behaves exactly as before; a recording started, stopped
and cancelled behaves as specified; a failed recording (failpoints) leaves
no placeholder; a user-created file at the base name stays untouched.
ReleaseSafe qualification is deferred to PR preparation.

## Ownership rules

* `claimExclusive` closes its fd before returning; only the path string is
  owned thereafter, by `recording.path` (freed and unlinked in `exited`) or
  by the worker `Job.path` → `Result.path` chain, whose existing free rules
  are unchanged.
* The screenshot staging file is owned by `save.zig`'s existing
  errdefer-`unlink` flow; `publishWithSuffix` moves the name, not the bytes,
  and its caller frees the returned path with the result.
* No empty file survives a failed or cancelled capture on either side; the
  placeholder is removed by the compositor on abnormal child exit and by the
  child on its own failure paths, and never exists at all for screenshots.
* Existing captures are never renamed, moved or overwritten; the suffix
  candidates probe with `O_EXCL`/`renameNoReplace` and leave a taken name
  untouched.

## Test targets

* **`src/platform/user_dirs.zig` tests** (collected by the platform module's
  test root, `test-platform`): every resolver row of the matrix below except
  the live compositor rows — custom `XDG_CONFIG_HOME`, missing file, invalid
  entry, absolute value, `$HOME` value, localized and spaced names, missing
  `HOME`.
* **`src/capture/destination.zig` tests** (dedicated
  `test-capture-destination` build step importing `platform_mod` and the
  translated libc): timestamp formatting with fixed fields and epochs under a
  pinned `TZ` (including a midnight/year transition), default-destination
  resolution against a fixture `user-dirs.dirs`, suffix sequence order,
  `O_EXCL` reservation against pre-created files (existing file unchanged,
  next suffix claimed; empty and mode 0600; suffix exhaustion), staged
  publish against an occupied name, and a multi-thread same-second publish
  (`std.Thread`) proving concurrent captures get unique names with no
  overwrite and no lost bytes.
* **`src/platform/fs.zig` tests** (in the platform module's test root):
  `removeEmptyFile` removes only an empty regular file.
* **Python suites**: folder updates plus the XDG-config fixtures and
  same-second case described in C1; `recording.py` failpoints extended with
  a placeholder-cleanup assertion.

Deterministic clock inputs everywhere a timestamp or suffix is tested;
automated tests never read the developer's real XDG configuration.

## Regression matrix

| Scenario | Covered by |
| --- | --- |
| No XDG configuration → default destination | unit (resolver fallback), `screenshot_tool.py`, `recording.py` |
| Custom / localized / spaced / absolute / `$HOME` XDG value | unit resolver tests, Python fixture |
| Custom `XDG_CONFIG_HOME` / missing file / invalid entry | unit resolver tests |
| Missing destination subdirectory → created | `saveInner`/`launch` `createDirPath` (unchanged), suites |
| Unwritable destination → explicit failure, no redirect | suites (failure notification), manual |
| Same-second captures → unique names | unit suffix + concurrency tests, manual |
| Concurrent captures → no overwrite / ownership conflict | unit threaded test (`renameNoReplace`/`O_EXCL`) |
| Existing filename → unchanged, suffix used | unit, manual |
| Midnight / year transition → correct local date | unit fixed-epoch test |
| Explicit output path → caller behavior preserved | `screenshot_regressions.py` IPC path cases, msg CLI |
| Failed capture → no orphaned placeholder | `recording.py` failpoints, unit |
| Cancelled recording → correct cleanup | `recording.py` cancel case |
| Notification names the actual capture | exact-path design, suites' notification text |
| Existing captures → untouched | by construction (no-replace probing), manual check |
