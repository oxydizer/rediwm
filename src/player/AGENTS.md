# Audio player

`rediwm-player` is a background player, written in C with GIO (like
`files/volumes.c`, no Zig). It plays one file at a time from a queue it owns:
the playable files of that file's folder (`queue.c`). Files starts it and
follows it (`files/player_link.c`, `files/app_audio.zig`); the taskbar sees
only its StatusNotifier item.

* **One instance per session, owned by the bus name `org.mpris.MediaPlayer2.rediwm`.**
  A second `rediwm-player FILE` forwards `OpenUri` and exits; losing the name
  race forwards too. MPRIS (`mpris.c`) is the only control surface: Files,
  `playerctl`, the volume popup, media keys and the tray menu all go through
  the same `player_*` functions in `main.c`. Keep the MPRIS interfaces standard
  (no extra properties); a setting MPRIS has no word for goes on
  `org.rediwm.Player1` (today only `Continuous`, persisted in
  `$XDG_STATE_HOME/rediwm/player.ini`). Files reads `Position` on
  `PropertiesChanged`/`Seeked` and extrapolates.
* **The queue is the folder, live.** Sorted by path; a `GFileMonitor` triggers
  a relisting on a worker thread (never block the main loop on the folder).
  An entry keeps its track ID (`/org/rediwm/Player/Track/N`, never reused)
  while its file stays; the current track stays queued after its file goes,
  until playback moves on. Exposed as the TrackList interface
  (`CanEditTracks` false); any change is one `TrackListReplaced`. Capped at
  `QUEUE_LIMIT` entries around the playing track.
* **Capabilities are signalled.** `mpris_changed` diffs every signalled
  property against what it last announced; call `player_changed` after any
  state change, never emit `PropertiesChanged` by hand. Next/Previous keep a
  paused player paused; `SetPosition` with another track ID or outside the
  track is ignored; `Seek` past the end acts like Next.
* **Idle makes no wakeups.** The miniaudio device runs only while playing
  (`rp_engine_pause` stops it), there are no timers, and the process exits
  when playback stops: a track ends (the last one, when continuous), or
  `Stop`/`Quit` arrives. `PlaybackStatus` `Stopped` is flushed first. Nothing
  may poll `Position`.
* **The audio callback never blocks or allocates.** Seeks while playing are an
  atomic request applied by the callback; while paused the decoder is touched
  directly (the device is stopped). New tracks reopen decoder and device; the
  new file is decoded into the spare decoder slot first, so one that cannot
  be read leaves the current track playing.
* **Formats:** miniaudio's built-in WAV, FLAC and MP3 only, listed in
  `formats.zig` (Files imports it: add an extension there only with a decoder
  behind it) and, for the queue, in `queue.c`'s `candidate`: keep both in step. Vorbis/Opus/AAC need extra decoding backends.
* **Backends** are dlopen'd at run time and the null device is deliberately not
  in the list. `-DRP_TEST_NULL_DEVICE` (build/player.zig) builds the noninstalled
  `rediwm-player-test` fixture for `tests/files_audio.py` (`zig build
  test-files-audio`) and `tests/player_mpris.py` (`zig build
  test-player-mpris`, the protocol tests), whose paced null device reaches no host audio; never use
  it in the installed binary, and never add an environment switch for it.
* **App scope:** `--scope` (passed by Files per `terminalScopes()`) makes the
  player place itself in its own `app.slice` scope when it wins the name
  (`tray_place_scope`).
* **The tray icon is drawn in `tray.c`** (straight, not premultiplied, network
  ARGB) so no icon theme is needed; `ItemIsMenu` makes a click open the menu.
  Menu labels are English: this C program has no i18n yet.
* miniaudio is vendored in `third_party/miniaudio/` (v0.11.22, public domain /
  MIT-0) and compiled only in `miniaudio_impl.c`, as its own library with
  UBSan off and no `-Werror`.
