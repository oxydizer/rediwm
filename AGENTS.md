# Notes for agents working on RediWM

Cross-cutting rules only. Before changing an area, read its notes:

* the `AGENTS.md` beside the code: `src/files`, `src/editor`, `src/desktop`,
  `src/input`, `src/control_center`, `src/ui`, `src/session`, `src/dm`,
  `src/accounts_helper`, `src/firewall`, `src/printing`, `src/player`,
  `src/video`, `src/system_monitor`, `src/wlr`, `src/platform`, `scripts`;
* in `docs/agent-notes/`: [rendering](docs/agent-notes/rendering.md),
  [windows, focus and Xwayland](docs/agent-notes/windows.md),
  [dock](docs/agent-notes/dock.md), [build](docs/agent-notes/build.md).

Translations in `po/` are machine drafts without a native review. Before
changing one, answering a report about one, or writing release notes, read
[the translation notice](po/README.md#notice-for-users).

Tests: `TESTING.md`. Where code lives: [source map](docs/agent-notes/map.md).

## Working rules

* Use American English consistently in user-facing text, documentation, comments and internal identifiers. Preserve external names, protocol identifiers, third-party content and compatibility keys. See [spelling exceptions](docs/american-english.md).
* Create development worktrees under ~/Projects/rediwm-<feature> on
  permanent storage. Never use /tmp, /var/tmp or other temporary storage
  for development worktrees. On the development machine, /tmp is tmpfs.
  Temporary storage is only for disposable fixtures and experiments.
* Use dedicated worktrees for concurrent development tasks. Do not
  disturb existing worktrees.
* Keep this file to cross-cutting rules and pointers; put detailed subsystem
  notes in the linked documents or the area’s `AGENTS.md`.
* Tool use is costly: no tight polling (wait 15–30 s between checks of long
  operations), batch checks, don't re-read unchanged files.
* Add tests only when really needed or asked; prefer extending existing ones.
* **Target widgets by identity in UI tests.** When adding or changing a test
  that clicks, hovers or drags a widget, resolve it from the current widget
  tree. Use a stable widget ID or name and scope it to its panel, window or
  parent. Do not use a fixed screen position, row index or translated label
  as the target. Use the semantic click helper if it covers the interaction.
  When real pointer input matters, take the point from the widget's current
  visible bounds. Read the tree again after an action that can change layout.
  A missing, hidden or ambiguous target should fail the test with a useful
  message. If the required widget or bounds are missing from the tree, expose
  them instead of adding a coordinate fallback. For tests of geometry itself,
  such as a window edge or empty desktop space, derive points from the live
  geometry and state what the test is checking.
* Before finishing: build Debug and `-Doptimize=ReleaseSafe`, run
  `zig build test` and the integration tests for what you touched. Some
  suites fail on HEAD: compare with a `git worktree` of HEAD before calling a
  failure a regression.
* New detail goes in the area notes, not here. Add to this file only a rule
  that code outside the area can break.

## Reuse and cleanup

A [cleanup](docs/plans/code-cleanup.md) removed copies, vague names and
forwarding files. Keep them out.

* **Search before writing** a helper, widget or piece of app plumbing. If the
  shared one almost fits, extend it; don't fork it.

  | Need | Use |
  |---|---|
  | monotonic time | `platform.clock.monotonicMs`/`monotonicNs`, never a private `clock_gettime` |
  | rounded-rectangle Cairo path | `ui.cairo.roundedPath` |
  | an app window | `app_kit.window.run` |
  | cursor shapes, resize edges | `ui/client_cursor.zig` |
  | output scale tracking | `app_kit.Outputs` |
  | shm frame buffers | `app_kit.window_buffer.Pool` |
  | controls and menus | see Shared UI |
  | window or output lookup | `Server.findToplevelById`, `findOutputByName` |

* Editor, PDF, Files and Video still have window hosts of their own: never
  copy one into a new app.
* **Lay out once.** Drawing, hit testing and sizing read the same computed
  boxes; none of them repeats the layout rules.
* **No forwarding files or dead code:** import the real module and delete what
  has no callers (check first: a "duplicate" may simply be unused). Expected
  tiny files: C header roots (`src/c/`), build and test roots, wlroots
  bindings, the miniaudio implementation unit.
* **Names say what a thing is.** Short names allowed: `i j k x y w h`, color
  channels, `a` (allocator), `c` (C), `cr` (cairo), `cc` (control center), `sn`
  (scene nodes), `wl`, `ev`; words and units (`id fd ok ui io os ip up at on to
  by in ms us ns px dx dy`); coordinates and sizes (`sx`, `bw`, `x0`, `py`) and
  color pairs (`sr`, `da`, `a8`); type parameters (`T`, `V`, `C`), `v4`/`v6`,
  `db`, and `b` for `*std.Build`. Name magic numbers (poll slots, program bits),
  and name test values by their role, not `a`, `b`, `p1`.
* **Refactor in steps** that can be reviewed and reverted alone. Keep
  behavior, and list any visible difference in the commit message. Compare
  with binaries built before the change (screenshots, protocol traffic), after
  checking that the comparison agrees with itself on one build. For a pure
  rename, check that ReleaseSafe code and data sections stay byte-identical.
* **Run `zig fmt` only on files that were already clean:** many are not, and
  formatting them rewrites unrelated lines.

## Split files

* When a file you touch grows past ~800 lines or a function past ~150, split it
  by concern, moving code verbatim (C and C++ too). Exempt: generated or table
  files (`ui/fold_data.zig`, `ipc/commands.zig`). `tools/split/` moves Zig
  declarations from a spec and checks C splits; read its README first.
* A split type's host keeps the fields, `init`/`deinit` and one
  `pub const name = group.name;` alias per method, so `self.name()` is
  unchanged; the bodies are free functions taking the struct pointer. A new
  method goes in its group file plus an alias line. The
  [source map](docs/agent-notes/map.md) lists the hosts.
* Tests go in a `*_tests.zig` beside the code once they outgrow a screen,
  reached by a `test { _ = @import(...); }` block: a file nothing imports
  contributes no tests.
* State (`var`) stays in the file that uses it; an alias would copy it.

## Rendering and damage

Read [rendering details](docs/agent-notes/rendering.md) before changing scene
nodes, projection, the output pass, glass, window shapes, chrome, capture, late
rendering or retained panel painting. Easy to break from outside:

* **Use the active theme for UI colors.** Get each color from the resolved
  theme token or palette for the surface and state being drawn. This includes
  text, borders, hover and focus states, and effects such as projected rims
  and moving focus indicators. Reuse the appropriate token and honor app or
  widget overrides. If no token fits, add a named token with defaults in the
  theme, not a literal RGB, RGBA or hex value in a painter or shader. Pass
  theme colors to shaders as parameters. Test theme-dependent changes with
  contrasting themes or accents so a fixed color cannot pass unnoticed.
* **Colors are premultiplied** in wlroots/Cairo buffers (`ARGB32` is
  `0xAARRGGBB`); theme colors are `col.Straight`. Use
  `col.createRect`/`setRect` and `Straight.argb()`/`Premul.argb()`. White
  border edges suggest a mix-up.
* **A reused buffer still holds an earlier frame:** paint every pixel, and
  replace a translucent background (`CAIRO_OPERATOR_SOURCE`) instead of
  blending over it.
* **Damage:** never write a busy shm buffer. Use `markDirty`/`markPaintDirty`,
  damage old and new bounds on a move, and report owned-buffer damage through
  `Projection.damageBuffer` or `presentOwned`. Cache keys include visual state,
  text, geometry and the Cairo transform. A scene change the node setters
  cannot see calls `Node.touch`.
* **Commit only through `Output.commitFrameState`**, and build output state
  through `Server.buildOutputState`, capture included.
* Restore GL state you changed, especially `GL_ARRAY_BUFFER`, before wlroots
  draws, and never unbind the renderer's EGL context.
* **The world's source tree is disabled:** pick with
  `rediwm_projection_node_at` and send frame callbacks with
  `Server.sendFrameDone`, not wlroots' scene calls.
* A node that hangs outside its window (shadow, popup, resize grab) needs
  `setTreeUnclipped`.
* **Idle makes no wakeups:** deadline-only timers and eventfd worker wakes.
  Read `/sys/class/power_supply/*/uevent` only on uevents and the minute tick.
* **Nested sessions never set buffer scale:** judge at `REDIWM_SCALE=1` with
  IPC screenshots or buffer dumps, not host `grim`.

## Windows and focus

Read [window notes](docs/agent-notes/windows.md) before changing window
lifecycle, focus, tiling, workspaces, dialogs, output placement, drags or
Xwayland, and [dock notes](docs/agent-notes/dock.md) before the dock. Easy to
break from outside:

* **Unmapped ≠ destroyed:** `focusSurface`/`minimize`/`restore` need
  `in_world`.
* Anything picking a window to focus checks `window_visibility.visible`:
  focusing a hidden modal dialog restores its owner.
* **Geometry animates** and input follows what is drawn: tests
  `wait_for("window_geometry_settled")` before pointer input or geometry
  snapshots.
* Every client motion path calls `clientMotion` then `sync`.

## Security, lock and login

* **Greeter** (`rediwm --greeter`) never unlocks (only `rediwm-dm` decides),
  writes nothing under `$HOME` (it disables the GLES2 shader cache), and runs no Xwayland, autostart, IPC,
  notifications, tray, portal, polkit, services, audio, desktop or
  external-tool globals: skip anything new that owns a bus name, spawns or
  writes (`tests/greeter.py`). Secrets stay in mlocked, wiped buffers. Boot
  waits for it: every program it builds is an uncached compile, so it builds
  only those it draws with ([readiness](docs/greeter-readiness.md)).
* **A crash never unlocks.** `Lock.announce` reports state on
  `REDIWM_SESSION_FD` first thing in `engage`; `rediwm-session` queues `lock`
  for a compositor that died locked, and `main.zig` locks before the backend
  starts. Lock-before-sleep holds a logind delay inhibitor until
  `Lock.covered()`. Only `REDIWM_LOGIN_SESSION`'s logind `Lock` is followed;
  `Unlock` is ignored on purpose. The lock never polls.
* **Only rediwm-dm, the accounts helper and the firewall helper run as
  root** (see their `AGENTS.md`); never the compositor.
* **No test hooks in production:** `REDIWM_*_PREVIEW` only in `test` blocks,
  `REDIWM_TEST_*` only in noninstalled fixtures; only `polkit_test_service`
  reads `REDIWM_POLKIT_HELPER_SOCKET` (it decides where passwords go).
  `strings` a ReleaseSafe `rediwm` after touching env handling.
* **App scopes:** every user-app launch calls `app_scope.place` (own scope in
  app.slice, since systemd-oomd kills whole cgroups); workers hand pids to the
  main thread first. Off nested/headless unless `REDIWM_APP_SCOPES=1`; never
  in the greeter.
* **IPC** fails with `SessionLocked` while `locker != null` (subscriptions
  re-check). Synthetic input and pixel reads need `[ipc] automation`. Socket
  only in a private directory, umask 0177. Sandboxed callers need an explicit
  `[[sandbox_allow]]` `ipc` allowance, fail closed and are re-checked on
  reload; a connector that has exited or whose pid is not visible is refused
  (a child may hold its socket).
* **Security context** (`global_filter.zig`) hides privileged globals from
  `wp_security_context_v1` clients (guess-binds are protocol errors) unless
  `[[sandbox_allow]]` grants the group; nested contexts are fatal.
* **Protocols:** a client ext-session-lock is a `Lock` with
  `origin = .client`, so `locker` guards apply and its death keeps the session
  locked. Screencopy policy is `guardScreencopy`; foreign-toplevel sync sits
  beside every `onWindowChanged`/`onWindowMoved`; output management goes
  through `Output.applyAndPersist`; only a client `on` clears
  `Output.power_off`.

## Shared UI

Widget internals are in `src/ui/AGENTS.md`.

* Widget callbacks carry `owner` + `id`: a stable host pointer that outlives
  the tree, never a global. Finish state updates before calling back, reset
  the dispatcher on rebuild, defer host destruction until dispatch returns.
* `ui/widgets/` owns every control's look (fields, buttons, dialogs,
  checkboxes, toggles, scrollbars, sliders, list rows, tooltips, battery
  badge) and `ui/context_menu.zig` the menus: never hand-draw or hand-hit-test
  one (`src/ui/AGENTS.md`).
* **A new widget** goes in `ui/widgets/` as a model and a painter with no state
  (plus a widget-tree adapter if a tree holds it), so compositor panels and
  Cairo apps can both use it.
* **Tabs are one strip everywhere:** apps publish them with `ui.client_tabs`
  for the compositor's titlebar, and draw `ui.tab_strip` when it cannot. Never
  hand-draw a tab strip or give one app its own titlebar layout.
* App clients (Files, Images, PDF) draw through `ui/cairo.zig` with theme
  tokens (`app_*`, `shellPalette().accent`) and shell icons. Text is
  the effective `window_fg` (placeholder at half alpha) at `text_size`,
  `heading_size` or `status_size`, never hardcoded sizes. Load the theme with
  `app_kit.settings` before the first frame (PDF: before its sandbox).
  That loader resolves `Theme.forApp()` so `app_fg`, menu and field overrides
  can differ from compositor chrome; sidebar text uses `sidebarForeground()`.
* **`app_kit`** (`src/app_kit/`) is public, like `ui`: apps in other
  repositories build against it, so keep the App contract in
  `window.zig`'s header, `Options` and `mod.zig` compatible
  ([app kit](docs/app-kit.md)).
* Secrets live in `secret_input.Input` over caller-owned mlocked storage;
  hand-laid secret fields draw the caret with `CaretOverlay`.
* **Typing:** key presses become text through `ui.compose.Compose` (dead
  keys), and app text-input-v3 clients send `disable` + `commit` on `leave`.
  Read "Text entry" in `src/ui/AGENTS.md` before taking text input.

## Build and platform

Details: [build notes](docs/agent-notes/build.md).

* `ui`, `dbus` and `config` are named modules with one-way dependencies (no
  compositor imports). Parsing/persistence is `config/`, applying and reloads
  `config_runtime/`, shared raster code (`text`, `anim`, `sdf`, icons) `ui/`.
  `memory` owns the process allocator; executables own its shutdown.
* **System paths come from `install_paths`:** `sysconfdir` (`/etc`; `/usr/local/etc`
  targeting FreeBSD) for our own configuration and `rundir` for run state, never a
  literal `/etc/rediwm` or `/run/...` (C gets `-DREDIWM_SYSCONFDIR`). Third-party
  locations (`/etc/xdg`, `/etc/login.defs`) stay literal.
* **Other processes** (list, stat, parent, uids, exe) are read through
  `system_monitor/proc.zig`; only its Linux backend touches `/proc`.
* **OS calls go through `src/platform/`:** use it, not `pidfd_*`, `inotify_*`,
  `SO_PEERCRED`, `prctl`, `eventfd` flags, `renameat2`, `statx` or
  `/proc/self/exe`. Elsewhere call libc or `std.posix`, not `std.os.linux` (its
  `AGENTS.md` lists the exceptions).
* Zig 0.17 has no `@cImport`: headers are translated from the roots in
  `src/c/`, and a module links nothing, so artifacts link their libraries.
  Never translate glib/gobject/gio/librsvg; hand-declare the ABI. No runtime
  `parseColor()` in comptime defaults.
* **The compositor decodes no foreign image files and never calls GdkPixbuf**
  (`images/full_client.zig` asks the sandboxed worker;
  see build notes).
* **wlroots bindings** are in `src/wlr/`; read `src/wlr/AGENTS.md` before
  extending them.
* **Never mix allocators.** Free process-lifetime caches in `main.start`'s
  defers; state workers read during shutdown comes from
  `std.heap.c_allocator`.

## Zig 0.17.0 rules

* **No `@cImport`:** removed in 0.17. Use the existing C header roots (`src/c/`) and build-system C translations (`docs/agent-notes/build.md`).
* **No `errdefer |err|` captures** and **no `void{}`** (use `{}`).
* **Array fill:** replace `[N]T ** M` with `@splat(...)`.
* **Allocators & builtins:** use `std.heap.SafeAllocator` (replaces `DebugAllocator`), `std.lang` (replaces `std.builtin`), and `@backingInt` / `@fromBackingInt` (replaces `@intFromEnum` / `@enumFromInt`). `@hasDecl` only sees `pub` declarations.
* **`build.zig`:** use `b.root`, `run_cmd.addPassthruArgs()`, `b.pathList(&.{ ... })`, and `findProgramLazy()`.
