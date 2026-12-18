# RediWM qualification baseline

Source revision `007faa96a5543f14fce10c1f50cfe633916a44e1` was verified
in the clean `test/qualification-modernization` worktree at
`~/Projects/rediwm-qualification-modernization` on December 17, 2026.
All baseline commands use that revision's production code and tests.

The host runs Arch Linux x86_64, kernel `7.3.9-zen1-1-zen`, Zig 0.17.1,
wlroots 0.20.3, Python 3.14.10 and Pillow 13.0.0. The AMD Navi 22
(`1002:73df`) render node is `/dev/dri/renderD128`, with amdgpu and
Mesa/RADV 26.3.2. The available UTF-8 locales are C, en_IE and en_US.
Integration runs use private headless compositors, with temporary HOME and
XDG paths and private or disabled D-Bus connections.

## Handoff evidence

The six original logs are under `~/rediwm-qualification-baseline/`.
The handoff reports a successful Debug build and supplies a unit summary
and four integration tracebacks. The original commands piped output through
`tee`, so their wrapper exit status cannot establish any result. The Debug
log is empty. The unit summaries and tracebacks establish these failures.

| Unit suite | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Files | 1119 | 6 | 1 |
| UI | 960 | 2 | 1 |

The unit build reported 125/128 successful steps and two failed steps.
Both suites skipped German and Russian collation because `de_DE.UTF-8`
and `ru_RU.UTF-8` are missing. Files also skipped the opt-in archive FD,
I/O responsiveness, size-tree publication latency and copy-path benchmarks.

| ID | First failing check | Observed failure | Initial disposition |
| --- | --- | --- | --- |
| QF-001 | `src/files/app_tests.zig`, address/search/dialog editing | Text-area x expected 118, got 166 | Obsolete geometry assertion suspected |
| QF-002 | `src/desktop/app_tests.zig`, shortcut picker | Expected eight menu entries, got seven | Obsolete menu membership suspected |
| QF-003 | `tests/popup_constraint.py`, zoomed 55% case | `set_zoom` returned `InvalidRequest` before popup creation, on GLES2 and Vulkan | Fixture or IPC mismatch suspected |
| QF-004 | `tests/desktop_zoom.py`, taskbar crop | `taskbar scaled or moved` during full-crop byte comparison, on GLES2 and Vulkan | Visual failure unresolved |

Reproduce with `zig build`, then `zig build test --summary failures`.
Run the two scripts with `REDIWM_TEST_RENDERER=gles2` and again with
`REDIWM_TEST_RENDERER=vulkan`. Preserve status directly, for example:

```sh
umask 077
evidence="$HOME/rediwm-qualification-baseline"
mkdir -p "$evidence"
REDIWM_TEST_RENDERER=gles2 python3 tests/popup_constraint.py \
  > "$evidence/popup-gles2-repro.log" 2>&1
status=$?
printf 'popup_constraint (GLES2) exit %s\n' "$status"
```

## Qualification inventory

- [The build graph](../../build.zig) and [test targets](../../build/tests.zig)
  define the aggregate unit run and focused targets. Several private-bus,
  native GPU and app integration targets require explicit invocation.
- [TESTING.md](../../TESTING.md) and [tests/](../../tests/) define the
  standalone headless suites and their variants. C sources and imported
  Python helpers are exercised by their owning runner. Python headless
  qualification requires Pillow, a C compiler, Wayland development tools
  and a renderer. Private-bus tests also use PyGObject, `dbus-run-session`
  and `busctl`. Extra prerequisites include Xwayland and GTK for legacy
  clients, PipeWire/PulseAudio for audio, FFmpeg for media, namespace
  support for firewall fixtures, and package-specific assets or libraries.
- [CI](../../.github/workflows/nix.yml) checks shader reproducibility with
  a pinned compiler, evaluates the NixOS module and package through
  `nix flake check`, builds the Nix package and probes the packaged
  `rediwm-msg --help`. The workflow does not run the local Python matrix.
- Physical DRM/HDR, real login and hardware, browser/OBS sharing, toolkit
  IME and native FreeBSD procedures require their documented hosts or
  manual setup. Headless runs exercise the applicable fixture paths.
- Standalone performance measurements, trace experiments and opt-in
  Files benchmarks are excluded from functional qualification.

## Clean-source rerun

Detailed rerun evidence is under
`~/rediwm-qualification-baseline/unchanged/`. Each TSV ledger pairs a
suite or variant with its directly observed exit status and runtime.
The corresponding log contains the command and output. The renderer
columns name the requested profile. Some legacy fixtures elect their own
backend internally. The standalone matrix uses disposable HOME and XDG
directories, an isolated session bus and an unreachable system bus by
default. Build targets use the isolation provided by their own fixtures.

| Reproduction | Exit | Result |
| --- | ---: | --- |
| `zig build` | 0 | Debug install completed |
| `zig build -Doptimize=ReleaseSafe --prefix zig-out/release-safe` | 0 | ReleaseSafe install completed |
| `zig build test --summary failures` | 1 | Reproduced QF-001 and QF-002 with identical unit totals and build-step summary |
| `zig build test-files-terminal --summary failures` | 1 | PTY and Files integration completed. The target also depends on the Files unit suite and inherited QF-001 |
| `python3 tests/popup_constraint.py` | 1 on each renderer | Reproduced QF-003 before popup creation |
| `python3 tests/desktop_zoom.py` | 1 on each renderer | Reproduced QF-004 at output scales 1 and 1.5 |
| `zig build -Dinstall-prefix=/usr --prefix zig-out/package` | 0 | Package-prefix build completed |
| `python3 tests/install_layout.py zig-out/package /usr` | 0 | Staged installer paths, policy and update preservation passed |

Nix was unavailable. The host `scripts/shaders.sh check` run exited 1
with glslang 16.7.0 and reported different SPIR-V. That run did not use
the workflow's pinned compiler. The aggregate build's shader validation
on committed binaries passed.

## Additional failure inventory

The entries below are baseline observations. An exit of 1 and the same
failure on both requested renderer profiles establish reproduction on this
host. A failing assertion alone leaves the production disposition open.

| Suite | Observed failure |
| --- | --- |
| `animations` | Canvas pan reports a duration curve where the test expects a spring. |
| `app_colors`, `appearance_settings` | Qt 6 uses the Fusion palette rather than the exported palette. Qt 6 development files and the built style are present, but the runtime `qt6ct` platform theme is missing. The GTK 4, libadwaita and Qt 5 probes also reported setup skips. |
| `audio_mute_fade` | The player's stream did not appear on the filter. |
| `blackout` | The configured decoration border pixel is darker than the fixed expected RGB. |
| `calculator` | Clear did not reset the displayed readout. |
| `calendar_popup` | The selected locale value did not match `C`. |
| `client_cursor` | The last cursor-shape event after the probe differed from the expected shape. |
| `desktop_damage` | Retained rename-editor pixels differed after a hover repaint. The texture-update probe supports GLES2. |
| `desktop_selection` | The Blackout selection pixel was black on Vulkan. The GLES2 run passed. |
| `dock` | The shortcut menu did not close Settings. |
| `editor` | The line-number capture found no matching columns. |
| `editor_visuals` | The two caret-phase captures were identical. |
| `fifo` | The Vulkan explicit-sync fixture did not finish. The GLES2 run passed. |
| `files_associations` | The dialog title bar drag failed its image check. |
| `files_controls` | Empty Trash did not invoke the fixture's `gio trash --empty`. |
| `files_decoration` | IPC rejected automation as disabled. |
| `files_fixes` | Clicking the path bar folder did not navigate at either scale. |
| `files_folder_sizes` | The test timed out waiting for the disabled preference to persist. |
| `files_relaunch_input` | With the required null-audio player fixture, the first window did not start playback. |
| `files_torrent_browse`, `test-files-torrents` | Files did not reach the expected torrent-folder title. The loopback transfer engine checks passed before the browse check. |
| `files_trash` | Restore did not put `a.txt` back. |
| `hdr_linear` | Damage-only rendering differed from a full redraw, at both scales. |
| `images_viewer` | The viewer did not reach the expected title for a quoted filename, at both scales. |
| `keyboard_shortcuts` | Cancel did not preserve the original config-file bytes. |
| `layout_autosave`, `test-layout-autosave` | The expected periodic autosave did not appear. |
| `layout_ipc` | Layout load and status disagreed about success or generation. |
| `mini_map_canvas` | The click helper indexed an empty window list. |
| `mini_map_lifecycle` | The hidden mini map exceeded its wakeup limit. |
| `mini_map_windows` | The captured outline edge did not match the expected brightness. |
| `panel_damage` | The Settings hover animation moved toward a different row than expected, at both scales. |
| `panorama` | Semantic widget click returned `NotVisible`. Both fractional runs failed. The dedicated X11 variants passed. |
| `recording` | The recorder received no frames. The GLES2 explicit GPU capture variant also received no frames. |
| `screencast` | The nested session log did not contain the expected host-bus publication message. |
| `screenshot_tool` | The screenshot was not published to the configured XDG directory. |
| `scrolling` | At scale 1 a new window did not resize the previous workspace tile as expected. Both fractional runs passed. |
| `scrolling_direction` | The Vulkan vertical strip did not preserve stacking and window sizes after the move. GLES2 passed. |
| `single_pixel` | Sampled pixels differed from known client colors, including fractional and no-glass runs. |
| `start_menu` | The suite saw two paint calls where it expected one. |
| `startup_warmup` | The icon-decode byte count differed from the expected workload. |
| `switcher_live` | The Vulkan run and recheck found a different selection crop after hover ended. GLES2 passed. |
| `system_monitor` | A selected-row pixel differed from a fixed expected RGB. |
| `taskbar_shape` | The slider probe could not find `taskbar_edge_gap`. |
| `terminal` | The detached tab window remained open past the closure deadline. |
| `test-notifications` | A fullscreen game notification appeared as a toast during the DND check. |
| `test-polkit` | Terminal authentication completion reported a different error outcome than expected. |
| `test-power` | The privately owned helper did not terminate by the deadline. |
| `test-power-profiles` | The startup red-pixel count did not match a whole number of segments. |
| `undo` | The test window did not change position after the drag. |
| `volume_popup` | The fixture did not observe the stream adjustment and mute. |
| `window_ribbons` | Reduced-motion move glow still produced idle output commits. |
| `wifi_popup` | The suite could not reveal the second network widget. |
| `window_titles` | The compositor disconnected the fixture for an invalid UTF-8 title. |
| `wlr_protocols` | The workspace protocol's metadata differed from the fixture expectation. |
| `xwayland_fractional` | The X11 display probe reported dimensions different from the expected scaled values. |
| `zoom_osd` | The corner-marker crop contained unexpected ink. |

The Files semantic migration branch `test/files-semantic-stage4-resume`
at `7fb863d1` overlaps the Files integration scripts, the shared UI driver
and IPC inspection helpers. Its client-inspection changes are outside this
baseline. The separate XDG popup worktree was at `179efc6a`, following
the reported regression and implementation checkpoints. The current
baseline does not contain its `popup_cross_window.py` suite.

### Intermittent outcomes

Three commands failed and then passed with the same arguments and fixture
profile. The first failure remains part of the baseline.

| Command | Failing assertion | Exits |
| --- | --- | --- |
| `files_thumbnails.py` on GLES2 | Two idle Files context switches exceeded the limit of one. | 1, 0 |
| `scrolling_gestures.py` on GLES2 | One tile did not grow and the other shrink as expected during resize. | 1, 0 |
| `tab_groups.py` on GLES2 | Maximized handoff focus and minimized state differed from the expectation. | 1, 0 |

The Vulkan `scrolling_gestures.py` run failed at the same resize assertion.

The `test-power` target failed twice. The second run timed out in a different
part of the fake logind flow. These observations establish a failing target
on this host and leave the failing mechanism unresolved.

### Environment and invocation outcomes

- The Files and UI German and Russian locale skips remain environmental.
  The firewall Settings target exited 0 after a full skip because this
  account has no subordinate UID range. Native HDR, scene-pass and Vulkan
  targets passed their executed checks and skipped NV12 and P010 allocation
  on this GBM device.
- `pdf_viewer.py` and `pdf_sandbox.py` exited 1 during import because
  Pycairo is missing. The PDF integration assertions were unexecuted.
- The Brave probe's default executable was missing. Explicitly selecting
  the installed Brave Origin executable reached its startup window but
  never got the fixture page title on either attempt. The browser input
  assertions were unexecuted.
- `files_layout_visual.py` and `files_relaunch_input.py` require the
  `rediwm-player-test` artifact from `zig build test-files-audio`.
  The initial direct invocations exited 1 at argument validation. With
  the fixture path, layout passed on both renderers and relaunch exited
  1 on both. The initial fixture-less `player_mpris.py` invocation also
  exited 1 and the build-managed `test-player-mpris` run passed.
- `session_restart.py` requires the ReleaseSafe installation. Attempts
  before that build completed exited 1 at fixture setup. The run against
  the completed build exited 0 and verified two hot replacements.
- `control_center_services.py`, `nm_fake.py` and the two
  `xwayland_gtk*_client.py` scripts are imported or launched by owning
  suites. Direct invocation results for these helpers carry no suite
  verdict. The standalone `nm_fake.py` invocation was stopped.
- Headless Vulkan DRM scanout, capture, windowed return and wake passed.
  Physical reconnect was intentionally excluded from that command.
- The Nix workflow and portable SteamOS package were unexecuted.
  Independent cursor parity needs separately built pre/post-optimization
  cursor trees. Asset generation scripts have no qualification verdict.
  Manual physical display, login, toolkit IME and browser/OBS workflows
  were unexecuted. Performance and endurance modes were excluded.

### Command ledger

The totals below count commands, including some alternate invocations of
the same suite. Setup failures, helpers, and partial skips are explained
above. The zero-exit column excludes commands that reported an explicit
skip. Each nonzero row in a ledger retains its exact status. Fixture and
benchmark inventory entries list the reason without recording an exit.

| Ledger | Exit 0 | Exit 0 with skips | Nonzero exit | Inventory entries without invocation |
| --- | ---: | ---: | ---: | ---: |
| Build targets and ReleaseSafe build | 34 | 4 | 6 | 0 |
| Supplemental build targets and packaging | 7 | 0 | 3 | 0 |
| Default standalone inventory, GLES2 requested | 121 | 2 | 62 | 77 |
| Standalone matrix, Vulkan requested | 96 | 1 | 52 | 28 |
| GLES2 fractional and feature variants | 18 | 0 | 11 | 0 |
| Vulkan fractional and feature variants | 15 | 0 | 9 | 0 |
| Vulkan inherited-renderer checks | 9 | 0 | 4 | 0 |
| Files fixture reruns, two per renderer | 2 | 0 | 2 | 0 |
| Selected repeat attempts | 3 | 0 | 17 | 0 |
| Session restart with ReleaseSafe binaries | 1 | 0 | 0 | 0 |

The default inventory accounts for all 262 tracked Python entries. The
Vulkan matrix targets fixtures that accept a renderer request, with
separate inherited-renderer checks for fixtures using a shared launcher.
Some scripts explicitly require their own renderer. The ledger records the
requested profile even for those scripts. See the logged command for the
specific variant and prerequisites. These are the baseline runs for
comparison during modernization. Optional manual and unexecuted variants
remain open.

## Contract audit

### QF-001 · Files text editing

The address, search and dialog editors share UTF-8 selection editing and
clipboard routing. The header changed in `28268099`. Text and breadcrumbs
now share the layout after an embedded Search control. The former fixed
10-pixel inset places the text under that control. The replacement checks
layout containment and nonoverlap at two widths, places the caret through
the pointer handler, then checks selection ranges, clipboard behavior,
active editor identity and file shortcut isolation.
[Header layout](../../src/files/header.zig),
[editor routing](../../src/files/app_keyboard.zig)

`zig build test-files --summary failures` exited 0 with 1,120 passed and
six prior skips. A temporary location text area that returned the whole
header field made the new assertion fail with exit 1. The mutation was
removed. The other Files worktree adds a test import and semantic
integration coverage. This change replaces one existing unit test without
changing that workstream's inspection interface.

### QF-002 · Desktop shortcut picker

The removal in `0da7c58d` intentionally dropped Refresh. A background
menu entry still opens the shortcut picker by requesting the app catalog.
Search filters catalog entries and selection alone does not copy a launcher.
Confirmation queues one Desktop copy, while an empty result or dismissal
queues no copy. The unit test can exercise this through the App's real
menu layout and input dispatch, observing the worker queue before any
filesystem work. [Menu and confirmation](../../src/desktop/app_actions.zig),
[picker input](../../src/desktop/app_keyboard.zig)

The rewritten test uses the background menu's icon identities and laid-out
row bounds at two desktop sizes, selects a catalog result by pointer, and
checks actual catalog and copy commands. The full unit target exited 0.
The UI runner reported 961 passed and two existing locale skips.

### QF-003 · Canvas popup constraints

`set_zoom` accepts a configured Canvas zoom step. The default floor is
60%, so the fixture's 55% request was rejected before any popup operation.
After lowering the floor, placing the zoom anchor at the output edge
also introduced unrelated edge pan. A diagnostic with an explicit Canvas
fixture, smaller floor and interior anchor reproduced all four intended
placement cases on both backends. The screenshots independently located
the zoomed edge popup in pixels `[1225, 1280)` and the panned edge popup
in `[1180, 1280)` on a 1280-pixel output. Both unobstructed cases
preserved the requested client offset and produced their full raster.
[Zoom action](../../src/ipc/handlers.zig),
[visible output constraint](../../src/Popup.zig)

The replacement verified all four cases on GLES2 and Vulkan at scales
1 and 1.5, using 400×260 and 520×330 clients. Each of the four runs exited
0. The popup-material and hybrid-zone suites also exited 0 on both
renderers. Removing the fixture's right-slide capability made the
constrained case exit 1 at the placement assertion, after the free case
passed. The mutation only changed the probe's local client environment.

### QF-004 · Desktop zoom and taskbar

Camera transforms apply to world windows and input mapping. The taskbar
lives in output layout coordinates. The original crop check included
pixels altered by the transient zoom feedback. At scale 1, the immediate
difference was confined to the top ten rows near the bar's center on
both renderers. The original crop became byte-identical after the
transient. The no-glass probe also showed a transient difference and
settled to equality. This establishes timing sensitivity in the visual
assertion. The taskbar's geometry and real pointer action can be observed
through its widget tree and the separate Start menu state.
[Camera transform](../../src/camera.zig),
[taskbar geometry](../../src/ipc/handlers_widgets.zig),
[zoom feedback](../../src/osd.zig)

The desktop zoom suite also checks wheel routing and clamping, animation,
independent and combined window zoom, input coordinates for a client and
subsurface, move and resize deltas, popup input and focus, keyboard input,
pan and drag release, fullscreen gesture and edge-pan gates, cleanup,
and visible undo feedback. The diagnostic that waited for the original
taskbar crop to settle reached the end of those checks on GLES2.

The replacement keeps the camera and per-window transforms, gesture, drag,
resize, subsurface, popup and undo checks. It uses a private static
wallpaper, an isolated state directory and a taskbar configuration without
a changing clock or tray. Window controls come from the live widget
tree. The taskbar is checked through stable layout bounds, Start input
and output pixels as independent observations. All four runs at scales 1
and 1.5 on GLES2 and Vulkan exited 0.

In the GLES2 probe, setting a 64-pixel taskbar height before the run
preserved targeting and exited 0. Applying the same size only after zoom
made the bounds assertion fail with exit 1. Changing the taskbar fill
after zoom preserved its layout and failed the raster assertion with
exit 1. These probes used private configuration and ran without editing
the committed test.

## Replacement qualification

The implementation changes are limited to the four tests and their
fixtures. The audit did not establish a production defect for QF-001
through QF-004. The broader baseline failures remain separately tracked.
Except where the baseline identifies a prerequisite or invocation problem,
their production dispositions are unresolved. Files integration failures
that intersect the issue #338 migration require coordination with the
owner of that branch before editing shared inspection or test code.

- `zig build --summary failures` and
  `zig build -Doptimize=ReleaseSafe --prefix zig-out/release-safe --summary failures`
  each exited 0. `zig build test --summary failures` exited 0 with the
  previously recorded opt-in and locale skips.
- `zig build test-files-terminal --summary failures` exited 0. Its
  aggregate Files unit dependency inherited QF-001 on the baseline.
- `tests/desktop_zoom.py` and `tests/popup_constraint.py` each exited 0
  on GLES2 and Vulkan at scales 1 and 1.5. Reproduce with
  `REDIWM_TEST_RENDERER=gles2 REDIWM_TEST_SCALE=1.5 python3 tests/desktop_zoom.py`
  and vary the renderer, scale and script.
- Qualification and mutation logs are under
  `~/rediwm-qualification-results/`. Early investigation logs and the
  Files editor mutation are under the unchanged baseline evidence path.

## Continuation on master

The recovered four-test batch and its audit were replayed on
`8e7f1b6086231f0614affc032c1b4c305cb30db5`. The original baseline and
native evidence above keep their original revision. The XDG popup patch
is part of that new base, not a change in this test branch.

### QF-005 · Canvas animation curves

The original integration test expected `spring` for both the IPC pan
and middle-button overscroll release. The default `camera_pan` has a
160 ms duration curve, and both paths use that target. The default
`camera_zoom` remains a spring. A duration trace is not a production
failure in these two pan paths.
[Animation defaults](../../src/ui/anim.zig),
[pan and release](../../src/world/pan.zig),
[IPC camera action](../../src/ipc/handlers.zig)

The replacement separates the default-duration and explicit-spring
cases. Both check that the pan starts at the current camera position,
advances through intermediate values, and settles at the target. Both
also use real middle-button input to check bounded overscroll and return
to the same boundary. The drag is relative to the output geometry. The
other panel, window, zoom, pinch and swipe checks remain in the suite.
A simulated trace passed for each declared curve. The assertion rejected
a trace with the wrong curve and one that jumped to the target
immediately. This simulation checks the assertions, not the compositor.
Native GLES2 and Vulkan qualification of QF-005 remains pending.

### Remaining triage boundaries

- Rerun the four recovered cases and QF-005 on the new base before
  treating their old results as current. Include the new XDG
  cross-window regression as an adjacent check.
- Recheck layout and config-persistence failures on the new base before
  classifying them, since persistent config and named layout I/O changed
  after the baseline.
- Keep the Files semantic migration separate. Do not edit shared
  inspection or overlapping Files integration tests as part of this batch.
- Do not rewrite a suspected production failure as a fixture failure.
  Renderer-only pixel/HDR failures and intermittent failures still need
  independent reproduction. Runs that do not reach the assertions are
  prerequisites or blocked runs, not passes.

### QF-006 · Workspace autosave entry point

The old standalone test waited for `autosave-layout.toml` in the
default Canvas session. The current autosave writes
`workspace-layout.json` only after workspace edits in tiled modes.
The old timeout cannot establish a failure of the current writer.
[Autosave implementation](../../src/session/layout_autosave.zig)

The standalone entry point and `zig build test-layout-autosave` now
run the workspace suite's existing persistence checks. These cover a
blocked write without a blocked input loop, the latest queued snapshot,
periodic autosave, startup restore and matching, and a user transfer
that takes priority over pending restore. This does not add a periodic
write to Canvas. The updated entry point needs native verification.

## Pinned verification batch

The seven recovered commits were replayed without changes to their
patches on `5dbeb9951a16955ab6c4f35ae25c03cab371a21b`. Use the full PR
head SHA to run the batch from a clean checkout:

```sh
python3 tests/qualification_batch.py --expect-head <full-commit-sha>
```

This runs Debug and ReleaseSafe builds, unit and Files terminal tests,
and the changed and adjacent integration tests on GLES2 and Vulkan.
Popup constraints and desktop zoom run at scales 1 and 1.5.
Layout IPC, shortcut persistence and Files folder sizes are comparison
runs, not declared fixes. The runner records each command's exit
status and log in a separate evidence directory. It continues after
individual test failures and skips dependent tests if Debug fails.
An exit of zero with skips does not establish coverage for the skipped
cases. The wider inventory above is not part of this batch.
