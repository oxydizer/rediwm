# Clint window-parity acceptance (#799)

This is a test driver, not a compositor feature or installer. It runs existing
native fixtures against one exact clean checkout and reports each lane in a TSV.
Use a **disposable worktree**. It never changes the selected login session,
display-manager configuration, installed RediWM, or real desktop preferences.

## One automated batch

Fetch and check out the exact qualification commit supplied with the PR. Replace
`<full-commit-sha>` in both commands with that same 40-character SHA. Do not
derive the pin from whatever happens to be checked out.

```bash
git worktree add --detach ~/Projects/rediwm-clint-window-acceptance <full-commit-sha>
cd ~/Projects/rediwm-clint-window-acceptance
python3 tests/native_scene/window_acceptance.py --head <full-commit-sha> --live --prepare-physical --jobs 2
```

The last command runs all automated lanes, including the real isolated nested
desktop, and prepares a separate app-inclusive private prefix for a later
physical test. It does **not** start a physical session. The normal RediWM
development dependencies are required (see the repository build instructions
and native packaging recipe), plus Python/Pillow, Wayland development tools,
the existing headless GLES2 renderer dependencies, grim for the cursor capture,
and the D-Bus command-line tools used by the private portal fixture. The
physical idle harness separately requires working accelerated rootless Xwayland.

Without `--live`, run only the compiled replay/model/simulated-KMS lanes.
Omit `--prepare-physical` if no later physical run is planned. The optional
`--optimize Debug` tests the Debug build; ReleaseSafe is the default.
Use `--list --live --prepare-physical` to inspect the lane names, or for
example `--live --only nested-gles-input` to rerun just one lane and its
prerequisites. For a clean runner-only check:

```bash
python3 tests/native_scene/window_acceptance.py --self-test
```

Builds and fixtures use checkout-local output directories. The established
outer.py harness builds a Classic headless parent in `zig-out/bin`; do not
point this at your production worktree. The driver refuses an existing outer
binary unless a local marker indicates this batch created its build. It uses a
fresh fixture-only Pixman prefix for simulated KMS, another fixture-only GLES
prefix for nested rendering, and an independent app-inclusive prefix only
when requested. In particular, the KMS rotation fixture must not share the
app-inclusive prefix; embedded/autostart applications can change its startup
frame count. Build caches may be reused, but application tests have a
disposable temporary profile and cannot inherit your graphical session or
secret-service socket. They never request sudo or stop a display manager.

## What each gate proves

| Lane/evidence | Verified by existing fixture | Not established |
|---|---|---|
| replay-seat, replay-serial, replay-pointer | Real native event handlers: trusted pointer serial, consumed opener/release, work-area/focus/seat/lock retirement, move/resize and preview/drop, MRU list, held Alt/Ctrl and release/escape, minimized restore | A live physical keyboard, cursor or display |
| replay-shell, replay-transactions, replay-protocols, replay-server | Actual compiled scene/seat/protocol replay: secondary logical placement, fullscreen/lock behavior, exact preview pixels and damage, stable connector/restore geometry, nested logical identity, original scene ordering | Full desktop painter or user-visible physical preview |
| model-switcher, model-window-rules, model-input | Linked native module tests for card raster/shared viewport, rules, shared snap geometry, pointer defaults, strict DWT filtering and sequence lifetime | Real nested MRU Alt-Tab interactions or physical palm/finger suppression |
| portal-private-bus | Disposable private bus Settings appearance change/read | Ownership of the real session portal, or an external app obeying the color scheme |
| kms-input, kms-mixed-scale, kms-rotations | The existing fake-KMS fixture with an isolated fixture-only prefix, including scripted input/scale/orientation | Actual DRM connector, hardware input/cursor, latency, monitor hotplug or a visual pass |
| wallpaper-* (`--live`) | Actual Pixman nested framebuffer, absolute/tilde/name/default/unset/invalid/corrupt/theme/override path fixtures | Real user wallpaper or physical renderer |
| nested-{pixman,gles}-input (`--live`) | Existing Classic-host/native-child density test: real taskbar and XDG window menu requests/actions, invalid serial, keyboard/pointer focus, cursor hotspot/shape, resize, constrained edge refusal, preview/drop/Escape, launcher/clipboard/IME | Real nested MRU switcher sequence; secondary/fullscreen menu visuals are only covered by the replay/model tests here |
| nested-{pixman,gles}-idle (`--live`) | Existing nested quiet desktop/calendar idle behavior | Physical KMS idle or real login |
| physical-bundle-build | Exact private app-inclusive build stamp | Physical launch, or installation of a standalone Settings app not yet in the selected source |

A lane is PASS only if its actual command exits successfully. A failing or
timed-out lane is logged; only dependent lanes are skipped, and independent
lanes continue. The driver's final exit is nonzero for failures or prerequisite
skips. Existing fixture-specific skips remain visible in the full log; this
does not reinterpret their own test exit status. The live-fixtures make target
runs the upstream baseline replay and smoke as part of building the raw
client and nested executables; some focused replay tests run again there
by design. No extra fixed sleep is introduced by the driver.

Share the printed `summary.tsv` and any failing lane logs. Each row includes
the evidence type, status, exit code, elapsed seconds, build prefix and log
path. The full logs are in a fresh directory outside the checkout. Build and
test timeouts are upper bounds, not delays. The driver stops only its own
child group on an automated timeout/interruption.

## Optional physical idle (separate local text VT)

If `physical-bundle-build` passed, copy its exact prefix from the TSV. Select
the actual DRM card driving this laptop's connected display. On a spare
**local text VT**, log in as your normal user (never sudo), record your existing
session's VT number, and run:

```bash
cd ~/Projects/rediwm-clint-window-acceptance
python3 tests/native_scene/window_acceptance.py --head <full-commit-sha> --physical-card /dev/dri/card1 --physical-prefix <exact-prefix-from-summary>
```

Use your actual card rather than assuming card1. The existing supervised
hardware smoke verifies the exact private build stamp, requires a spare VT,
one connected output for this workload, and bounds the idle session to the
minimum supported 140 seconds. It runs the scripted quiet desktop/calendar
workload without human pointer activity. It will not stop the existing display
manager or try to take a busy card by force. If it refuses the card/session,
stop and return to the known-good VT; do not bypass seat ownership. The TSV
labels this **physical-supervised-idle**, not a manual visual pass. No
real-session configuration or package files are installed by this command.

## Remaining manual physical / real-login checks

A separate explicitly selected alternate staging login (not your installed
classic default) is needed for these visual and real-input checks. The batch
does not create that login entry, alter PAM, or install packages.

- On a real native session, hold Alt while cycling the MRU list. Verify that
  focus changes only on release, Escape retains the previous focus, and a
  minimized selection restores. Test the switcher/card on another output.
- Open taskbar and XDG menus, including secondary and fullscreen windows when
  available. Check correct placement, focus, outside dismissal and graceful
  close. Test edge preview, cancellation, ordinary-drop restore and drag
  from a fixed window; an internal monitor seam must not snap.
- Verify physical cursor visibility and stable movement at the screen edge,
  including under resize/load. Enable strict DWT (default off), type while
  brushing the touchpad, then check that it resumes and an external mouse
  remains usable. Restore changed preferences afterward.
- Check wallpaper/default/theme selection in the actual session, and test
  real portal dark/light reads from the backend and frontend. Verify lock
  and unlock separately; the private portal fixture is not a login password
  or real-session test.

No PASS in the automated TSV substitutes for these checks. A blocked local
Wayland socket or unavailable render device is an environment failure of the
affected lane, not permission to bypass isolation or call it a pass.
