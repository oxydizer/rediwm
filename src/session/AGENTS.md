# Lock internals

Cross-cutting lock rules (greeter, crash handling, IPC refusal, client
ext-session-lock) are in the root `AGENTS.md`.

* Login-service calls go through `login_manager.zig`; its backend owns method
  signatures, service names, signal descriptors and login identity checks.
  `power_*` retains policy and owner generations: pin session/inhibitor calls
  to that owner, ignore stale replies, and follow only this session's `Lock`.
  The recording transport tests live in `login_manager/tests.zig`; private-bus
  coverage is `tests/power.py`, `polkit.py` and `session_bus.py`.
  FreeBSD selects ConsoleKit2. Its session cookie and connection belong to
  the supervisor, survive compositor restarts and close on rejection/exit.
  Failed verification exports no login identity or inherited cookie. Its
  noninstalled private-bus fixture is `tests/consolekit.py` (`test-login-manager`).
* The supervisor's process and signal calls go through `platform.login_*`;
  descendant enumeration goes through `system_monitor/proc.zig`. Recheck
  FreeBSD start stamps after opening handles. `user_bus.zig` starts a missing
  user bus before the supervisor snapshots preexisting children, and stops it
  only after the session. `private_publication.zig` updates that bus without
  systemd's shared-manager lease.
* Vulkan startup has a separate first-frame deadline. `startup.zig` sends
  `frame-pending` after the publication request and `frame-idle` on visible
  presentation, blanking or seat deactivation. The supervisor can recover
  even if the compositor blocks in a driver. Direct starts use a one-shot
  Wayland timer. Both paths preserve the lock and retry on GLES2 once.
  A failed modeset can leave no usable output. Distinguish that failure
  from an intentionally outputless session.

* Login appearance is a flattened snapshot in
  `/var/lib/rediwm-appearance/<uid>/`, provisioned by the DM and written by
  that account's real desktop session. `login_appearance.zig` reads only
  bounded regular files with matching ownership and no symlinks. Never load
  a user's config or discover packs in the greeter. Account changes reset
  the palette and wallpaper before loading the next snapshot.
* The snapshot's `hdr` file (v3) records the last successful lit mode,
  scale and HDR state for both SDR and HDR displays (`output/hdr_login.zig`).
  Blanking, disabling and client power-off leave that evidence untouched.
  `login_hdr.zig` captures owned evidence at idle. Only the login appearance
  worker writes to disk and advances the last published evidence after a
  successful replacement. It carries unobserved connectors and clears HDR
  if the account no longer requests it. Version 2 remains HDR-only.
* The greeter borrows `Server.greeter_outputs` from the shown account.
  Clear the pointer before freeing the snapshot. Match both connector and
  monitor, resolve the mode through Settings' supported choices before the
  first commit and on account changes, and use the scale and HDR evidence
  only at the matching resolution and refresh. Fall back to `greeter.toml`
  or the preferred mode. A valid list turns HDR off for missing or mismatched
  entries. A missing or invalid file leaves the greeter's HDR policy intact.

* **Idle inhibitors** come from two places: idle-inhibit-v1 surfaces count
  only while visible (re-checked on map, move, minimize, camera and output
  changes); `org.freedesktop.ScreenSaver` (`screensaver_service.zig`, on the
  notifications bus connection, so never in the greeter) counts regardless of
  visibility until UnInhibit or its sender leaves the bus. Chromium makes its
  surface inhibitor only on a window with pointer or keyboard focus and never
  retries, so the bus path is what keeps videos awake.

* **The greeter leaves on a quiet frame** (`greeter_leave.zig`): after
  rediwm-dm accepts a session, the login UI fades out over the account
  wallpaper (raised to full strength) over 320 ms from the first draw.
  Reuse the final status raster and keep the cursor hidden. Report `quiet`
  once all lit outputs present the wallpaper, then wait for the daemon to
  release the greeter. A timeout allows exit without reporting presentation.
  Nothing on the way out may commit a disabled output or draw black:
  that frame stays on screen for the session to rise out of
  (`plans/greeter-handover.md`). `Reveal.cover` (fade to black) is only for
  a greeter that is replaced (`.disconnected`).
* **Logout from a rediwm-dm session** (`logout.zig`, stage 6) is that way
  out in reverse: a lock covers the desktop at once (no input to apps, no
  window in the handed-over frame, which the greeter can read back), its
  wallpaper fades in with no lock background or UI (`from_desktop`), night
  light eases off, and `dm_handoff.leaving` tells rediwm-dm, which starts
  the greeter beside the session and stops it with SIGTERM. After the frame
  is ready, allow pending appearance writes up to one second to finish
  without blocking the event loop. The lock takes
  no input on the way out. Without rediwm-dm's pipe, logout terminates at
  once.

* `power_link.zig` shares the pinned login-manager connection, inhibitor
  lifetime and lock reports. The production host owns its lid policy and
  power commands. Native seats opt in only with local PAM and libseat.
  A nested native supervisor never publishes login state or takes a sleep
  inhibitor. Check both hosts against private buses (`TESTING.md`).
* `Lock.covered()` releases the lock-before-sleep inhibitor; the builtin lock
  also sets `Output.lock_commit_pending`.

* A failed idle wake stays pending until input can enable the output. If
  another output woke successfully, input there remains usable. The
  single- and two-output failure cases run in `tests/idle.py`.

* **The lock never polls.** Its one timer redraws the clock at the next minute
  boundary; the PAM worker (`auth.c`) signals an eventfd that `lock_auth.zig`
  watches only while an attempt runs. Don't add a periodic tick (a 100 ms one
  cost ~10 wakeups/s for as long as the session stayed locked).
* **Brightness** (`src/brightness.zig`): the power manager wakes pending
  startup writes after GetSession. Keep SetBrightness pinned to that session
  and owner generation. Read sysfs on a worker, including readback of the
  same device before showing an OSD. The helper fallback uses the selected
  device and an absolute value when discovery succeeded. Never retry a denied
  or timed-out write. `tests/power_settings.py` covers both backends on a
  private bus and redirected sysfs.
* **Lock volume/brightness** (`lock_controls.zig`): sliders at the bottom
  center of the built-in lock, the pointer/touch way to what the hardware keys
  already do behind it. Never in the greeter (no audio, no external tools) and
  hidden under an ext-session-lock client's surface. They are their own small
  raster (`View.controls_node`), so a drag never re-rasters the clock, avatar
  and field. A row exists only while its backend reports
  (`Lock.controlsChanged` from the audio wake and confirmed brightness
  readback); a drag shows its own value until release. Only the row selected by
  pointer use or hardware feedback is painted; both pointer regions retain
  their positions. Hardware volume/brightness OSDs use `Lock.showControl`
  rather than drawing another overlay. Backend reports alone don't reveal
  controls. The clock timer also handles their idle timeout; no polling.

## Workspace autosave

* The compositor snapshots live window state before leaving tiled mode or
  destroying clients. Only owned JSON and a path go to the single writer in
  `layout_autosave.zig`. It replaces pending work with the newest snapshot,
  keeps the queue mutex out of filesystem calls and drains on teardown.
  Named saves still complete synchronously. Run
  `python3 tests/workspaces.py --persistence-only` for blocked sync, shutdown
  and restart coverage.

## Managed session logs

* Keep compositor stdout and stderr off the regular log file. The supervisor
  owns one nonblocking socket relay across compositor restarts. Only its
  worker writes to disk, including output from native libraries. The bounded
  socket can drop or truncate log output under pressure. Do not make the
  producer wait for room. Logout only waits briefly for the worker to drain.

## Desktop state writes

* Load remembered sizes and Launcher history at startup. During the live session,
  use the in-memory values and enqueue owned data for the desktop-state worker.
  Keep the latest pending size for each app and the latest complete Launcher
  snapshot. Do not hold the queue lock during file I/O or wait for queue space.
  The worker skips unchanged data and drains after client teardown.
