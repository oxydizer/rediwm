# rediwm-player: MPRIS compliance and queue navigation

Branch `fix/player-mpris-compliance`, from `master` at `4dbf7ad` (#206).
Stage 1 deliverable: audit, ownership, architecture, stages. No production
code changes in this commit.

Reference: MPRIS D-Bus Interface Specification, latest
(<https://specifications.freedesktop.org/mpris-spec/latest/>), Player and
TrackList interfaces.

## 1. What exists today

### Processes and ownership

| Piece | Where | Role |
|---|---|---|
| `rediwm-player` | `src/player/` (C, GIO) | Owns the audio device and **one** track. Sole owner of `org.mpris.MediaPlayer2.rediwm`. Exits when the track ends, on `Stop`, on `Quit`. |
| Files link | `src/files/player_link.c` | One GLib thread **per Files window** (`App.audio_link`). Watches the bus name, reads `GetAll` on `PropertiesChanged`/`Seeked`, sends `OpenUri`/`PlayPause`/`Stop`/`Seek`, spawns the player when the name has no owner. |
| Files playlist | `player_link.c` `folder_tracks`, `app_audio_playlist.zig` | **The only queue that exists.** Built in the link thread from the playing track's folder (`.wav .wave .flac .mp3`, sorted by path), frozen until a track from another folder plays. Each window builds its own copy. |
| Files Prev/Next | `app_audio_bar.zig`, `app_audio_playlist.zig` | `neighbour(±1)` in the local snapshot, then `OpenUri` of that path. Previous restarts the track (relative `Seek(-elapsed)`) when ≥ 3 s in or when there is no previous entry. |
| External controllers | `src/media/` (popup, native media keys in `keyboard/process.zig`), `playerctl` | Pure MPRIS consumers, capability-gated (`selection.zig` `eligible`, `presentation.zig` `canSetPosition`). Hardware keys and the popup share one client. |
| Tray | `src/player/tray.c` | Toggle, ±10 s, Stop; calls the same `player_*` functions. |

Other launchers: `data/rediwm-player.desktop` (`Exec=rediwm-player --scope -- %f`)
means the player also runs **without Files** (desktop icons, `xdg-open`).

### Consequences

* The queue lives in Files, not in the player. Each Files window has its own
  snapshot, taken at a different time; two windows can disagree, and none
  exists when the player was started from the desktop or `xdg-open`.
* Next/Previous from the popup, media keys or `playerctl` cannot work: the
  player has nothing to navigate. This is the confirmed defect, and the
  consumer is right to grey the buttons out.
* Track end exits the player, so there is no automatic advance anywhere today.
* The player outlives Files by design (`g_spawn_async`, own app scope), so a
  queue held by Files cannot serve the player once Files closes.

## 2. Compliance audit

Legend: **gap** = violates the spec or a handoff requirement; *ok* = compliant;
*note* = compliant but worth changing.

### Root interface `org.mpris.MediaPlayer2`

| Item | Today | Verdict |
|---|---|---|
| `Raise` / `CanRaise=false` | no-op | *ok* |
| `Quit` / `CanQuit=true` | exits | *ok* |
| `HasTrackList` | `false` | changes to `true` with the TrackList interface (§3) |
| `Identity`, `DesktopEntry` | "Audio Player", `rediwm-player` | *ok* (matches `data/rediwm-player.desktop`) |
| `SupportedUriSchemes` | `file` | *ok* |
| `SupportedMimeTypes` | mpeg, flac, wav variants | *ok*; keep in step with `formats.zig` |
| `Fullscreen`, `CanSetFullscreen` | absent | *ok* (optional, no window) |

### Player interface `org.mpris.MediaPlayer2.Player`

| Item | Today | Spec | Verdict |
|---|---|---|---|
| `CanGoNext` / `CanGoPrevious` | always `false` | reflect whether Next/Previous does something; signalled | **gap** |
| `Next` / `Previous` | silently ignored ("no queue") | move in the queue; at the end, stop; keep paused/stopped state | **gap** |
| `mpris:trackid` | constant `/org/rediwm/Player/Track/1` | unique per track; `NoTrack` when none | **gap** |
| `SetPosition` | compares against the constant; **clamps** out-of-range positions | stale ID → ignore; negative or > length → ignore | **gap** (stale check meaningless; clamping instead of ignoring) |
| `Seek` | clamps to the last frame, then the track ends and the player exits | past the end acts like `Next`; negative clamps to 0 | **gap** |
| `CanPlay` / `CanPause` / `CanSeek` | always `true` | depend on a current track (and seekability); signalled | **gap** (wrong between name acquisition and first open, and when no track) |
| `CanControl` | always `true` | constant, not signalled | *ok* — the handoff lists it, but a constant `true` is what the spec asks for |
| `PlaybackStatus` | signalled | — | *ok*; but `Stopped` is never emitted before exit (track end, `Stop`, `Quit`): observers only see the name vanish — *note* |
| `Metadata` | trackid, title, url, length; empty map with no track | trackid required while a track is current | *ok*; *note*: publish `NoTrack` trackid instead of an empty map (`presentation.zig` already understands it) |
| `Position` | from the engine cursor, µs; not signalled | not signalled | *ok* (seek while playing updates the cursor at once, so `Seeked` carries the new position) |
| `Rate` | declared **read-only**, 1.0 | **read/write**; 1.0 for fixed-rate players; setting 0.0 = Pause | **gap** (access mode) |
| `MinimumRate` / `MaximumRate` | 1.0 | ≤ 1 / ≥ 1 | *ok* |
| `Volume` | read/write, clamped to [0, 1.5] | negative → 0; signalled | **gap**: changes are not signalled. Upper clamp 1.5 is allowed (spec permits > 1) |
| `Stop` | exits the process | stops; later `Play` restarts the track | *note*: deliberate lifecycle (src/player/AGENTS.md). Keep (decision D4) |
| `Play` with no track | no-op | no-op | *ok* |
| `OpenUri` | plays; error `InvalidArgs` if unplayable | unsupported → no-op, may error | **gap**: on a decode failure `player_open` clears the track and **quits the process**, so a bad `OpenUri` kills the music already playing |
| `Seeked` | after Seek/SetPosition | when position jumps | *ok* |
| `PropertiesChanged` | only `PlaybackStatus` + `Metadata`, always both | every signalled property that changed | **gap** (capabilities never signalled; `Volume` never signalled) |
| `LoopStatus`, `Shuffle` | absent | optional | *ok*; no repeat/shuffle exists anywhere, so none to preserve. Do not add |

### Files side (consumer, but part of the consistency requirement)

* Identifies "the current track" by path (`State.isTrack`), not trackid.
* Previous-restart uses a relative `Seek(-elapsed)` computed from an
  extrapolated position: off by the extrapolation error. Should be
  `SetPosition(trackid, 0)`.
* `folder_tracks` duplicates `player/formats.zig`'s extension list in C.

## 3. Architecture

### Decision: the player owns the queue

Rejected: **Files owns the queue and the player asks Files for
Next/Previous.** The player outlives Files, runs without Files, and Files may
have several windows with different snapshots; there would be no single
authority, and a closed Files would silently disable navigation.

Rejected: **both keep a queue.** Explicitly ruled out by the handoff, and the
two snapshots would differ as soon as the folder changes between them.

Chosen: **`rediwm-player` holds the one queue and the one playback state.**
Every control surface — Files, tray, popup, media keys, `playerctl` — goes
through the same `player_*` operations in `main.c`, as the tray already does.
Files becomes a view of the player's queue.

### Queue model (preserves today's Files semantics)

* A queue is the sorted audio files of one folder, built when a track from a
  folder **not** covered by the current queue is opened — exactly what
  `folder_tracks` does now, moved into the player. Opening a path that is
  already in the queue moves to that entry and keeps the queue.
* Each entry gets a track ID `/org/rediwm/Player/Track/<n>` from a
  process-wide counter, assigned when the queue is built. IDs are unique for
  the life of the process, stable while the entry stays in the queue, and
  never reused, so a `SetPosition` aimed at a previous queue or track is
  always recognisably stale. (`/org/mpris` is reserved; `/org/rediwm` is not.)
* Bounded: at most `queue_limit` entries (16384 (D6)). A larger folder
  keeps a window of entries around the opened track. Paths over the existing
  1024-byte limit are skipped, as today.
* Built off the main loop (`GTask` thread or async enumeration), so a slow
  mount never stalls MPRIS replies; the opened track starts at once and the
  queue (and `CanGoNext/Previous`) is published when the scan finishes.
* The folder is watched (D3). An undecodable entry is passed over when it is
  reached; navigation continues in the same direction.
* No queue at all for a URI outside a readable folder: a one-entry queue.

### Exposing the queue: the standard TrackList interface

Files must display the queue (its playlist panel), and AGENTS.md says
"Keep MPRIS standard (no extra properties)". The standard way is the optional
`org.mpris.MediaPlayer2.TrackList` interface, which is justified here because
there is a real consumer:

* `Tracks` (`ao`), `CanEditTracks = false`.
* `GetTracksMetadata(ao)`: trackid, `xesam:url`, `xesam:title`, and
  `mpris:length` only for the current track (lengths of others need a decode;
  not worth it).
* `GoTo(o)`: play that entry (row activation in Files).
* `AddTrack`/`RemoveTrack`: return `NotSupported` (`CanEditTracks=false`).
* `TrackListReplaced(ao, o)` on a new queue; `TrackRemoved(o)` on a dropped
  entry. `Tracks` is announced by `TrackListReplaced`, per spec, not by
  `PropertiesChanged` values.
* `HasTrackList = true`.

The popup ignores TrackList; nothing changes for it.

### Navigation semantics (one implementation, in `main.c`)

* `player_next()` / `player_previous()` move one entry, skipping entries
  that fail to open. Per spec, a paused player stays paused on the new track
  (decision D5 for the Files button).
* Previous restarts the current track instead when it has played ≥ 3 s, the
  Files rule today, so every controller behaves the same. Proposed
  `CanGoPrevious` = a previous entry exists; on the first entry Files keeps
  its own "restart" affordance as `SetPosition(trackid, 0)`, which is a seek,
  not navigation (decision D2).
* `CanGoNext` = a later entry exists. `CanGoPrevious`/`CanGoNext` false at
  the boundaries; `Next` on the last entry and `Previous` on the first are
  no-ops, matching `CanGo*=false`.
* Track end: advance to the next entry; after the last, exit as today
  (decision D1). `Seek` past the end does the same.
* `GoTo(id)` and `OpenUri(uri in queue)` share one `player_go_to(index)`.

### Track identity and seeking

* `SetPosition(id, pos)`: ignore unless `id` is the current entry's ID; ignore
  `pos < 0` or `pos > length` (when length is known); otherwise seek and emit
  `Seeked`.
* `Seek(offset)`: clamp below at 0; past the end → as track end (Next).
* `CanSeek` = current track and the decoder can seek; `CanPlay`/`CanPause` =
  current track exists.
* No track (startup before the first open, a failed open with an empty queue)
  → `Metadata` with `mpris:trackid = /org/mpris/MediaPlayer2/TrackList/NoTrack`,
  `CanPlay/CanPause/CanSeek/CanGo* = false`.

### Notifications

* `mpris_changed()` keeps the last published value of each signalled property
  and emits one `PropertiesChanged` with only the ones that differ:
  `PlaybackStatus`, `Metadata`, `Volume`, `CanGoNext`, `CanGoPrevious`,
  `CanPlay`, `CanPause`, `CanSeek`. Emitted from the main loop only, after
  every state change (open, navigate, pause/resume, volume, queue ready).
* Before exiting on Stop/Quit/end of queue, publish `PlaybackStatus=Stopped`
  and flush the connection so observers see it before the name vanishes.
* No timers. The idle and no-polling rules in `src/player/AGENTS.md` stay.

### Other fixes in scope

* `OpenUri` of an unplayable file leaves the current track playing: try the
  new decoder before releasing the old one (engine: open into a second
  decoder, swap on success), and return the error. The player exits only when
  it has never played anything (first open from the command line fails).
* `Rate` becomes read/write: 1.0 accepted as no-op, 0.0 → Pause, anything else
  ignored (spec: out-of-range values must not be applied).
* Error on calls that must fail (`AddTrack`, `RemoveTrack`): standard
  `org.freedesktop.DBus.Error.NotSupported`. Malformed argument types are
  already rejected by GDBus introspection.

### Files changes (follow-on, same branch)

* `player_link.c`: drop `folder_tracks`; read `Tracks` and
  `GetTracksMetadata` on name appearance and `TrackListReplaced`/
  `TrackRemoved`; carry `mpris:trackid` and `CanGoNext/Previous` in
  `pl_state`; new commands `Next`, `Previous`, `GoTo(id)`, `SetPosition`.
* `app_audio_playlist.zig`: rows come from the player's track list; current
  row by trackid; activation → `GoTo`; files opened from the listing still
  use `OpenUri`.
* `app_audio_bar.zig`: Next/Previous enabled from `CanGoNext/Previous`
  (plus the first-entry restart affordance); buttons call MPRIS
  `Next`/`Previous`; restart uses `SetPosition(trackid, 0)`.
* One link thread per window remains (all read the same player state, so
  they cannot diverge). Folding them into one per process is out of scope.
* The C extension list moves to the player; Files keeps `formats.zig` for its
  play buttons. Both stay "keep in step" with a comment, or the player's list
  is generated from `formats.zig` at build time (decided in Stage 2 by
  whichever is less build plumbing).

### Files closing, lifecycle and resources

* The player never depends on Files: closing every Files window changes
  nothing; reopening Files reads the queue back from `Tracks`.
* One player per session (bus name) unchanged; a second `rediwm-player FILE`
  still forwards `OpenUri`, which now also rebuilds or reuses the queue.
* Memory: the queue is ≤ `queue_limit` paths; the engine holds one decoder
  (two briefly during a swap). Exits after the last track, `Stop`, `Quit`.

## 4. Decisions (owner, 2026-12-07)

| # | Question | Decision |
|---|---|---|
| D1 | Auto-advance at track end | **Superseded (owner, later the same day): a three-state Repeat button in Files' toolbar** (off, all, one), which is MPRIS `LoopStatus` (None, Playlist, Track), remembered in `$XDG_STATE_HOME/rediwm/player.ini`. None follows the spec: the queue plays through and stops after the last track. No custom D-Bus interface. |
| D2 | Where "Previous restarts after 3 s" lives | **A: strict MPRIS everywhere.** Previous always goes back a track and is disabled on the first; Files drops its restart rule. |
| D3 | Folder changes during playback | **Folders are dynamic playlists**: the queue follows the folder live (GFileMonitor, relisting off the main loop). |
| D4 | `Stop` exits the process | **Keep**; `Stopped` is announced first. The user can always click another file. |
| D5 | Files Next/Previous while paused | **MPRIS semantics**: the state is kept. |
| D6 | Queue size limit | **More than 2048**: 16384, windowed around the playing track. |
| D7 | The player's own tray item | **Removed** (owner): the volume popup's native MPRIS controls replace it. |

Consequences for §3: "Snapshot stays frozen" is replaced by D3 (the folder
is watched; files that come or go join or leave the queue; entries keep their
IDs; the current track stays queued after its file goes until playback moves
on). TrackList changes are announced as `TrackListReplaced` (the spec leaves
the choice to the implementation). `AddTrack`/`RemoveTrack` return
`NotSupported`, which the spec allows when `CanEditTracks` is false.

Testing: code here, qualification on the owner's machine. The sandbox has no
Zig toolchain; the player (plain C) is built with gcc and its protocol test
run here, the Files side is built and tested by the owner.

## 5. Implementation stages and commits

1. **Plan** (this commit).
2. **Engine and player state** — open-then-swap in `engine.c`; `player.h`
   gains the queue (entries, IDs, current index), `player_next/previous/
   go_to`; failed `OpenUri` no longer kills playback; end of track advances.
3. **Queue build** — folder scan off the main loop, bounded, sorted; queue
   reuse for paths already in it.
4. **MPRIS Player compliance** — track IDs, `NoTrack`, `SetPosition`/`Seek`
   rules, dynamic `Can*`, diffing `PropertiesChanged`, `Rate` writable,
   `Volume` signalled, `Stopped` before exit.
5. **TrackList interface** — properties, methods, signals.
6. **Files as a view** — link reads the track list and capabilities; bar and
   playlist use `Next`/`Previous`/`GoTo`/`SetPosition`; `folder_tracks`
   removed. Update `src/player/AGENTS.md` and `src/files/AGENTS.md`.
7. **Tests** — see §6.
8. **Reconcile with `master`**, PR (no merge without owner approval).

Each of 2–6 is one or two commits that build and keep Files working.

## 6. Tests

Protocol tests talk to the real player (`rediwm-player-test`, null device)
from an independent client on a private `dbus-daemon`, in a new
`tests/player_mpris.py` (`zig build test-player-mpris`), without the
compositor or Files. Uses `busctl`/`gdbus` like `tests/files_audio.py`, plus a
signal monitor for `PropertiesChanged`/`Seeked`/`TrackListReplaced`.

Cases: single track (no Next/Previous, `CanGo*` false); multi-track folder
(first, middle, last); external `Next`/`Previous` with signal transitions;
paused stays paused across `Next`; auto-advance and exit after the last;
`Seek` past the end; distinct IDs across entries and across queue rebuilds;
stale `SetPosition` (old ID, `NoTrack`, out of range, negative) leaves
position and track untouched; `OpenUri` of a bad file keeps the current track;
`OpenUri` inside vs outside the queue; missing entry skipped; `Rate` writes;
`Volume` signalled; `AddTrack` → `NotSupported`; `Stopped` seen before the
name vanishes.

Files integration: extend `tests/files_audio.py` — Next/Previous by
`playerctl`-style external calls update the Files bar; Files closed and
reopened shows the same queue; existing Prev/Next/playlist cases keep
passing.

Unit tests (C has none today): queue windowing and navigation as pure
functions if they end up non-trivial; otherwise covered by the protocol test.

Sandbox runs `zig build`, `zig build test` and the two Python suites above.
Runtime qualification (Files controls, `playerctl`, volume popup, hardware
keys) and ReleaseSafe builds happen on the owner's machine.

## 7. Out of scope

Popup visuals and timer alignment, browser integration, artwork, mixer
changes, unrelated Files features, repeat/shuffle (none exist), folder
monitoring, one link thread per Files process.
