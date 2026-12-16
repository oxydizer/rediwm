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
  worker reports `session_vt`, and the daemon activates the VT it allocated
  (a session cannot `SwitchTo` while inactive). On its first presented frame
  it writes `R`, reported as `session_ready`. Only then
  does the daemon close the greeter's connection and stop it. A session that
  ends before that brings `config.vt` back and replaces the greeter; no
  report within `overlap_timeout_ms` activates the session's VT and stops the
  greeter. Other sessions, and `--test`, keep the old order (greeter exits,
  then the session starts on `config.vt`). Never make a VT foreground while it
  is in text mode.
