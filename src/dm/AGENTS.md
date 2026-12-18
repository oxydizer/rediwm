# rediwm-dm

Runs as root. The greeter (`rediwm --greeter`) is untrusted input.

* The daemon never blocks; workers own one PAM handle each.
* Signal masks survive exec: clear them. `setuid` clears `PR_SET_PDEATHSIG`.
* Never format JSON with `{s}`.
* Only the daemon and workers are root. Don't sandbox `rediwm-dm.service`:
  user sessions inherit it.
* `--test`, `--confdir`, `--data-dir` and `--marker` are refused as root.
* Login appearance: provision only the numeric UID directory after PAM has
  opened a user session. Root never reads appearance files. The shared parent
  stays root-owned and not writable by users; never follow or chown an existing
  user-controlled entry. Test mode must not provision system directories.
* **Hand-off beside the greeter** (`daemon.zig` `beginOverlap`): a session
  whose `DesktopNames` starts with `rediwm` gets the first free VT
  (`vt.allocate`) and a ready pipe (`Start.vt`, `Start.ready`; the worker
  passes it as fd 3, `REDIWM_DM_READY_FD`). The greeter keeps its
  connection and its last frame on `config.vt`; the session gets its
  VT through the daemon: from inside wlroots' wait for an active seat (after
  TakeControl put its VT in graphics mode) it writes `V` on the pipe, the
  worker reports `session_vt`. The daemon activates only the VT it allocated
  once it has both that request and the greeter's one-way `quiet` message.
  `state.LoginSwitch` limits the wait for `quiet` to 700 ms from overlap
  start, keeping the original first-frame deadline. No other greeter request
  is valid during overlap. On its first presented frame
  it writes `R`, reported as `session_ready`. Only then
  does the daemon close the greeter's connection and stop it. A session that
  ends before that brings `config.vt` back, blanks it, and replaces the
  greeter; no
  report within `overlap_timeout_ms` activates the session's VT and stops the
  greeter. Other sessions, and `--test`, keep the old order (greeter exits,
  then the session starts on `config.vt`). Never make a VT foreground while it
  is in text mode.
* **Logout beside the greeter** (stage 6, `beginLeave`): the pipe stays open
  after `R`. At logout the session covers itself with its wallpaper alone
  and writes `L` (`session_leaving`). If it runs on a VT of its own
  (`session_vt`), the daemon starts a greeter on `config.vt` with a pipe of
  its own (fd 4; fd 3 is its connection) on which it asks for that VT (`V`)
  once in graphics mode; it inherits the session's frame, and on
  `greeter_ready` the session gets SIGTERM. A greeter that exits, a session
  that ends first, or `leave_timeout_ms` falls back to the old order. Any
  other session is stopped at once on `L`.
* **Plymouth at boot** (`plymouth.zig`; the unit conflicts with
  `plymouth-quit.service` like `gdm.service`): before the first greeter or
  autologin, the daemon runs `plymouth --ping`; if Plymouth runs without a
  graphical splash (`graphicalSplash` of the kernel command line: details
  mode over the console), a plain `plymouth quit` and the old order; else
  `plymouth deactivate`
  (Plymouth drops master, its frame stays up), then starts that owner with
  `Start.splash` (`REDIWM_DM_SPLASH=1`) and without `blankVt`. It runs
  `plymouth quit --retain-splash` on `greeter_ready`, an autologin
  session's `session_ready` (that session gets the ready pipe on
  `config.vt`), the owner's exit (then blanks), or `owner_timeout_ms`.
  Plymouth's own quit frees its FB with RMFB and turns the display off, so it
  must never quit while its frame is the one on a plane. Each command is a
  child reaped through `children`, bounded by its own timerfd; without
  Plymouth, or in `--test`, nothing changes. Only a greeter started while the
  splash is held gets the flag: never one that would inherit a console FB.
