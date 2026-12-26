# Audio player

`rediwm-player` is a native Zig background player. It plays one file at a
time from a queue it owns (`queue_model.zig`). Its narrow C engine adapter
uses miniaudio for decoding and output. Files starts and follows it through
`files/player_link.zig` and `files/app_audio.zig`; the volume popup and media
keys reach it as any MPRIS player. It has no tray item of its own.

* **One instance per session, owned by the bus name `org.mpris.MediaPlayer2.rediwm`.**
  A second `rediwm-player FILE` forwards `OpenUri` and exits; losing the name
  race forwards too. MPRIS (`mpris_service.zig`) is the only control surface:
  Files, `playerctl`, the volume popup and media keys all go through
  `controller.zig`. Keep MPRIS standard (no extra interfaces
  or properties). Repeat is `LoopStatus` (None plays through the queue and
  stops after the last track, Track replays, Playlist wraps round),
  remembered in `$XDG_STATE_HOME/rediwm/player.ini`. Files reads `Position`
  on `PropertiesChanged`/`Seeked` and extrapolates.
* **The queue is the folder, live.** Sorted by path; native filesystem
  notifications trigger relisting in `directory_worker.zig` (never block
  the main loop on the folder).
  An entry keeps its track ID (`/org/rediwm/Player/Track/N`, never reused)
  while its file stays; the current track stays queued after its file goes,
  until playback moves on. Exposed as the TrackList interface
  (`CanEditTracks` false); any change is one `TrackListReplaced`. Capped at
  `queue_limit` entries around the playing track.
* **Capabilities are signaled.** `mpris_signals.Publisher` diffs every
  signaled property against what it last announced; the controller marks
  changes for the runtime. Never emit `PropertiesChanged` by hand. Next/Previous keep a
  paused player paused; `SetPosition` with another track ID or outside the
  track is ignored; `Seek` past the end acts like Next.
* **Idle makes no wakeups.** The miniaudio device runs only while playing
  (`rp_engine_pause` stops it), there are no timers, and the process exits
  when playback stops: the last track ends (LoopStatus None), or
  `Stop`/`Quit` arrives. `PlaybackStatus` `Stopped` is flushed first. Nothing
  may poll `Position`.
* **The audio callback never blocks or allocates.** Seeks while playing are an
  atomic request applied by the callback; while paused the decoder is touched
  directly (the device is stopped). New tracks reopen decoder and device; the
  new file is decoded into the spare decoder slot first, so one that cannot
  be read leaves the current track playing.
* **Formats:** miniaudio's built-in WAV, FLAC and MP3 only, listed in
  `formats.zig` (shared by Files and the directory worker; add an extension
  there only with a decoder behind it). Vorbis/Opus/AAC need extra decoding backends.
* **Backends** are dlopen'd at run time and the null device is deliberately not
  in the list. `-DRP_TEST_NULL_DEVICE` (build/player.zig) builds the noninstalled
  `rediwm-player-test` fixture for `tests/files_audio.py` (`zig build
  test-files-audio`) and `tests/player_mpris.py` (`zig build
  test-player-mpris`, the protocol tests), whose paced null device reaches no host audio; never use
  it in the installed binary, and never add an environment switch for it.
* **App scope:** `--scope` (passed by Files per `terminalScopes()`) makes the
  player place itself in its own `app.slice` scope when it wins the name
  (`runtime.zig`, shared session scope request encoder).
* miniaudio is vendored in `third_party/miniaudio/` (v0.11.22, public domain /
  MIT-0) and compiled only in `miniaudio_impl.c`, as its own library with
  UBSan off and no `-Werror`.

* **No direct GIO, GObject or GLib linkage in the player.** At qualification,
  run `python3 tests/native_player_dependencies.py` after the normal build.
  `zig build test-player-mpris` and `zig build test-files-audio` now test the
  same native runtime using the paced null device on private buses.
