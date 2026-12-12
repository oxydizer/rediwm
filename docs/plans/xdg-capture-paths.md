# XDG capture destinations and human-readable filenames

Status: implemented and qualified (Debug), 2026-12-12. Branch
`fix/xdg-capture-paths`, based on `origin/master` (`897e65a8`); one commit per
batch (A1 plan, A2 shared infrastructure, B1 screenshots, B2 recordings, C1
consumers). **C3** supersedes B2's reservation design after review: an
`O_EXCL` placeholder proves exclusive *creation*, not continued *ownership* of
the pathname — a file that replaces the placeholder mid-recording would be
overwritten by the final plain rename, and an empty-file cleanup cannot prove
ownership before deleting. Recordings now publish exactly like screenshots:
exclusive staging, no-replace suffix-retry publication, and the actual path
reported back over the recorder's stdout. Physical-display manual
verification and the ReleaseSafe build wait for PR preparation, per the
development procedure.

Qualification record, after C3 (headless, nested sessions, Debug builds):
`zig build test` green (838 passed, 2 skipped — the pre-existing skips);
`test-platform` (resolver) and `test-capture-destination` (timestamps,
default destinations, staged publish, suffix exhaustion, six-thread
same-second publish) green; `tests/recording.py` (picker, fractional crop,
targeted stop, lock finalize, configured XDG destination, intervening
writers suffixed past — content and empty — with the notification naming
the actual path, concurrent recordings racing one timestamp, and
failed-capture cleanup that removes only its staging file while
destination-name squatters survive byte for byte),
`tests/screenshot_tool.py` (scales 1/1.5/dual, clipboard equality, configured
XDG destination), `tests/screenshot_regressions.py` (atomic publication in
every fault mode, publish-race suffix) and `tests/terminal_tabs.py` (paste
path) all pass against the rebuilt compositor and recorder. The
pre-C3 qualification ran the same suites green against the B2 design;
C3 reopened only the recording publication path and its tests.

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
| `tests/recorder_failpoints.c` | recorder fault injection — unchanged, extended use for failed-capture cleanup |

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
  keeps locale-free.

**3. `src/capture/destination.zig`** — capture naming policy shared by
  `screenshot/selector.zig`, `capture/recording.zig` and the recorder child
  (imports `platform`, the translated libc and std only, never `Server`, so
  it unit-tests standalone and links in both processes):

* `formatTimestamp(fields, buf) []const u8` — `YYYY-MM-DD_HH-MM-SS`,
  zero-padded, pure, fed by `localFields`.
* `prepareDirectory` / `defaultDestination(a, io, env, kind, epoch_sec)` —
  resolve `XDG_PICTURES_DIR`/`XDG_VIDEOS_DIR`, join `Screenshots`/
  `Recordings`, create the directory, and name the capture from the given
  wall-clock instant. This *base* freezes the directory and timestamp at
  capture start; it is a starting candidate, never a created file.
* `publishStaged(a, staging, base) ![]u8` — the one publication primitive
  both capture types share: an atomic no-replace rename of the fully
  written staging file onto the first free candidate of `base` (plain name,
  then `-001` … `-999` before the extension), returning the actual
  destination. Atomic on Linux; on FreeBSD the link/unlink form still
  never overwrites, and a race loser moves to the next suffix. A taken
  name — an existing capture, a concurrent capture, or an unrelated file
  that appeared mid-capture — is never overwritten, and exhaustion fails
  the publication without touching anything.

No file is ever created at a destination name before publication, for
either capture type.

### Screenshot integration (B1)

`saveInner` builds the base destination via `defaultDestination` and marks the
queued job `auto_path: true` (`PendingJob`/`Job` gain the flag; `path`
carries the base). `queueRequest`'s existence pre-check applies to explicit
paths only — an auto path has no final name until publication. The worker, on
publish, calls `publishStaged` (through `save.zig`'s `writePngAuto`) and puts
the **actual** path in
`Result.path`; the notification (and IPC reply, which for shell captures is
not used, and for explicit captures is unchanged) therefore names the file
that exists, suffix included. Failure modes keep today's staging-file
cleanup and error strings. Explicit-path captures (`params.path` given)
take none of the new code: pre-check, `writePngFile`, `renameNoReplace` and
the `FileExists` reply are byte-identical. Clipboard behavior is untouched.

### Recording integration (B2, corrected by C3)

Recordings follow the screenshot publication model exactly. At recording
start, `launch` freezes the destination: the created XDG videos directory
plus the `Recording-<timestamp>.mp4` base built from the start instant —
only a candidate, never a created file. The child records into its own
exclusively owned `.part-*` staging file (mkstemp, 0600) as it always has.

At finalization the child publishes with the shared `publishStaged`:
no-replace onto the base, suffixing past collisions, and *reports the
actual published path back to the compositor*. The compositor–recorder
boundary audit found one usable return channel: `stdin` carries the private
Wayland connection and `stderr` the log, but `stdout` — previously
discarded — is free. The compositor passes a pipe as the child's stdout;
the child writes one line (the published path) before exiting, and the
compositor reads it after reaping the exit. The child is trusted with
pixels, not names: the reported path must stay inside the frozen
destination directory and keep the recording's extension, or the
compositor falls back to the frozen base with a warning.

Ownership follows from this structure rather than from any identity check:

* The only file any capture owns is its staging file. Failure and
  cancellation cleanup (the encoder's existing errdefer `unlink`) touches
  staging alone — never a destination pathname, so it cannot remove an
  unrelated file, however empty.
* A destination name taken between freeze and publish — by an existing
  capture, a concurrent recording, or an unrelated writer, empty or not —
  is suffix-past, never overwritten; exhaustion fails the recording safely.
* The completion notification reports the child's actual published path,
  collision suffix included.

Direct `rediwm-recorder` invocations without `--auto-destination` keep the
exact-name contract: one no-replace publish, and a collision fails the
recording instead of overwriting it. Screenshot `--path` and
`rediwm-msg --save` behavior is untouched by any of this.

The pure atomic-publication invariant returns for recordings as well: a
recording in progress shows only `.part-*`; no file exists at a final name
until it is complete.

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
no destination file and its staging file is gone; a user-created file at
the base name stays untouched. ReleaseSafe qualification is deferred to PR
preparation.

## Ownership rules

* A capture owns exactly one file: its staging file (the screenshot's
  `.rediwm-screenshot-XXXXXX`, the recorder's `.part-XXXXXX`), created
  exclusively and removed by the existing errdefer-`unlink` flows on every
  failure and cancellation path. No cleanup ever removes a destination
  pathname, so no cleanup can remove an unrelated file.
* The destination directory is created (and permission failures reported)
  at capture start; the timestamped base is frozen with it. Nothing is
  created at a destination name until publication.
* `publishStaged` moves the staging file's name, not bytes it does not own:
  every candidate is probed with an atomic no-replace rename, so existing
  captures, concurrent captures and intervening writers are untouched, and
  suffix exhaustion fails the publication.
* The recorder reports the actual published path on stdout; the compositor
  validates it against the frozen destination and reports it verbatim in
  the completion notification. `Job.path` → `Result.path` and
  `recording.path` ownership and free rules are otherwise unchanged.
* Existing captures are never renamed, moved or overwritten.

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
  resolution against a fixture `user-dirs.dirs`, staged publish against an
  occupied name, suffix exhaustion with every candidate pre-created (nothing
  overwritten, staging left for its owner), and a multi-thread same-second
  publish (`std.Thread`) proving concurrent captures get unique names with
  no overwrite and no lost bytes.
* **`tests/recording.py`**: the picker/fractional/lock flow (pure atomic
  publication restored — no final name while `.part-*` holds the bytes); a
  configured `user-dirs.dirs` destination; an intervening writer that takes
  the intended destination mid-recording, with content and empty variants
  (the recording publishes past it with a suffix, the intervening file keeps
  its exact bytes, and the completion notification reports the actual
  suffixed path); two recorder processes racing for one timestamp through
  `--auto-destination` (distinct names, both reporting their own published
  path); and a failed capture (failpoint through the compositor) that
  removes nothing it does not own — pre-created files at the destination
  names, empty and not, survive byte for byte.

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
| Same-second captures → unique names | unit suffix + concurrency tests, `recording.py` race, manual |
| Concurrent captures → no overwrite / ownership conflict | unit threaded publish, `recording.py` concurrent recordings |
| Existing or intervening filename → unchanged, suffix used | unit, `recording.py` intervening writers (content and empty) |
| Midnight / year transition → correct local date | unit fixed-epoch test |
| Explicit output path → caller behavior preserved | `screenshot_regressions.py` IPC path cases, msg CLI, direct recorder spawns |
| Failed capture → removes only its staging file | `recording.py` failed-capture cleanup (squatters survive), unit |
| Cancelled recording → correct cleanup | `recording.py` cancel case |
| Notification names the actual capture | `recording.py` intervening-writer notification assert, unit publish return |
| Suffix exhaustion → safe failure, nothing overwritten | unit exhaustion test |
| Existing captures → untouched | by construction (no-replace publication), `recording.py` squatters |
