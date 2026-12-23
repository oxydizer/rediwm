# Native desktop integration qualification

The opt-in native compositor and its owned rendering backends use the
production desktop App, widget toolkit, and shared service presentation.
The integration stack preserves the normal wlroots session. It is not a
change to the default backend and is not an instruction to replace the
installed package or display-manager entry.

Qualify an exact clean commit from the integration branch. A build or test
of a different revision is not evidence for the pinned commit.

## 1. Automated qualification

From the integration checkout, substitute the exact 40-character commit
provided for qualification:

```sh
python3 tests/native_scene/qualification_batch.py --head COMMIT
```

The runner builds the GLES, managed KMS, Xwayland, native PAM-support,
native application and supervisor variants in `zig-out/native-hardware`.
It does not install anything into the running system. It runs the shell,
service, input, workspace, screenshot, recording, supervisor, translation
and independent protocol/device/renderer/X11 replay lanes. The real
recorder fixture uses a private connection and the built recorder; the
direct ELF dependency check is not a claim about transitive dependencies.

Each lane reports its own exit status. The full output and a
`summary.tsv` are in the printed directory under
`~/rediwm-native-qualification-logs/`. The batch continues independent
lanes after a failure. A PASS means that lane exited zero; individual
tests can still report skips in their log. Share the summary and the
relevant failed log, rather than pasting a large build transcript.

Use `--jobs 2` on a memory-constrained laptop. Use `--list` to see the lane
names; `--only LANE` can be repeated for targeted retests. The optional
`--live` also builds a checkout-local ordinary compositor and runs the
existing isolated nested fixtures, including Xwayland, fake-PAM lock
recovery, and capture. That is a separate qualification lane from the
mock replays and it requires the normal nested-test dependencies. No
actual DRM hardware is opened by the default batch.

## 2. First physical test: direct desktop

Record the VT number of your regular graphical login before leaving it:

```sh
loginctl show-session "$XDG_SESSION_ID" -p VTNr
```

Switch to a different local text VT. Log in as your regular user. Do not
use sudo or stop the running display manager. Select the card that
drives your display. For example, use `/dev/dri/card1` if that is still
the connected card, or its stable `/dev/dri/by-path/...-card` name.

Run the time-limited smoke test from the same pinned checkout:

```sh
python3 tests/native_scene/hardware_smoke.py --head COMMIT --card /dev/dri/card1 --duration 120
```

It requires the successful build stamp from step 1 and refuses a
graphical-terminal, remote, root, invalid-card or mismatched-revision
launch. It creates new private Home/runtime/config/data/state/cache
directories. Activation publication is explicitly disabled, even if the
supervisor were to recognize a login. The smoke environment is not a
filesystem sandbox: use the private folders for file and capture tests.
It exits automatically after the selected duration. If the output stays
black, wait for the timeout, then return to your original VT. Do not
reboot or kill the regular session. The helper prints the actual process
exit, readiness status, and location of the retained logs. Readiness is
not a substitute for visual verification.

For a longer interactive test, use `--duration 300` after the first
short test succeeds.

### Visual checklist for the direct desktop

1. Confirm the intended display lights up. Look for the expected GLES
   renderer and no unexpected Pixman fallback in the log.
2. Move the pointer, open Start and launch Files, Clock, Editor or
   Terminal. Check keyboard focus, native window movement, resize,
   minimize/restore and taskbar selection.
3. Switch numbered workspaces. Move a window between them. Select
   Classic and Tiling, try half/quarter snap and float a window. Do
   not assume Canvas/Scrolling behavior is implemented.
4. Open Settings → Input. Change a supported default such as pointer
   speed, then restore it. Confirm the new value settles after the
   checked save and the pointer remains responsive. Existing per-device
   overrides take precedence. The private configuration can be discarded.
5. Try the native emoji picker, Start search, and notification deck.
   Use a native screenshot notification for a local event. Check
   fullscreen/region/window screenshots, the remembered clipboard-only
   versus disk option, folder reveal, dismissal and tooltips. If testing
   recording, use a short disposable clip and inspect its published
   file in the private Home directory.

The isolated test does not establish access to the real login's D-Bus
session, NetworkManager authorization, power actions, keyring, or
external portal services. Do not trigger poweroff, suspend, or real
locking in this first test.

## 3. Second physical test: supervisor and Xwayland

After the direct smoke test succeeds, repeat from the spare text VT:

```sh
python3 tests/native_scene/hardware_smoke.py --head COMMIT --card /dev/dri/card1 --supervised --xwayland --duration 180
```

This adds the native login supervisor's private child/readiness channel
and private rootless Xwayland. It still does not publish global
activation; the real graphical login path is a later qualification.
If an X11 test application is installed, verify mapping and focus,
fullscreen/maximize/restore and manual snap together with native
Wayland windows in Classic and Tiling. Accelerated Xwayland
(`--xwayland-gl`) is a separate follow-up on appropriate hardware.

## 4. Before enabling this backend for a regular login

The integration branch is an experimental, testable candidate, not a
claim of full desktop parity. Remaining or separately qualified areas:

- Canvas/scrolling/panning and the complete production Settings and
  compositor automation/IPC surface.
- Advanced X11 interactive move/resize, resize increments, aspect hints,
  application-specific behavior and real GLX/game coverage.
- Actual graphical login-manager verification, activation publication,
  application autostart, secret service/portal integration and real
  lock/PAM recovery.
- Physical multi-output/hotplug, suspend/resume, HDR, monitor changes,
  GPU performance and long-running stability.
- Real session-bus services, locale/font/IME and accessibility behavior
  across devices and applications.

Use the actual hardware and real login tests for these qualification
steps. No default change should be made solely because a headless,
mocked-driver, nested or private-VT test passes.
