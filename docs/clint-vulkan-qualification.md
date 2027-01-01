# Clint supervised Vulkan qualification

On Linux in the pinned native Nix build environment, use the GLES and Vulkan
branches of `nix/native-check.nix` (checks `native-compositor-gles` and
`native-compositor-vulkan`). The staging directories are temporary build
inputs, not deployment outputs. With a built default GLES prefix the two
focused tests are:

```sh
python3 tests/native_scene/supervised_launch.py zig-out/native-ci-gles/bin/rediwm-native-session --with-xwayland --with-vulkan-sibling
zig test -O ReleaseSafe src/native_vulkan_match.zig
```

The first runs the linked supervisor with disposable child substitutes,
including loss, timeout and locked fallback. The second uses synthetic DRM
pairs. ELF dependencies establish linkage only. Neither proves GPU execution.

## Arch single-package candidate (build only)

Use the reviewed **combined** Classic + Clint package recipe in a disposable
build directory, with its normal package name and a unique candidate pkgrel.
Retain the previous signed package, checksum and original login command for
rollback. The two upstream examples cannot replace that recipe:

- `packaging/arch/PKGBUILD` builds Classic from a floating Git source and
  stages the program list via `scripts/install-session-root.sh`.
- `packaging/arch/native/PKGBUILD` builds GLES with apps under
  `/usr/lib/rediwm-native` and deliberately supplies no login entry.
  Its `programs` check rejects unlisted executables.

If the combined recipe or its canonical login files are unavailable, stop.
Do not concatenate packages or generate another session entry. Keep all its
normal dependencies, including Mesa/GBM, libdrm, seatd, PAM, FFmpeg and
libva. Ensure `vulkan-headers` is in makedepends and `vulkan-icd-loader` in
depends. Renoir qualification needs an operational AMD ICD (normally
`vulkan-radeon`), not a mandatory AMD dependency for all machines.

Pin **every** build to `e7a7b279c400dd5343690390842464ab21461475`.
For a makepkg Git source use `#commit=` with that full SHA. Verify the
clean checkout before building. Keep Classic and the normal GLES build
(including apps, recorder, session, KMS, auth and Xwayland) unchanged.
Append this inside Bash `build()` from the same checkout root. Set
`_clint_prefix` at PKGBUILD top level to the normal GLES runtime install-prefix,
never DESTDIR.
For the native preview layout it is `/usr/lib/rediwm-native`, for a unified
`/usr/bin` layout it is `/usr`. Match any explicit sysconfdir and CPU
flags used by GLES.

```bash
test "$(git rev-parse HEAD)" = e7a7b279c400dd5343690390842464ab21461475 || return 1
local vk="$srcdir/clint-vk-only"
test ! -e "$vk" || return 1
zig build --cache-dir "$srcdir/zig-cache" -Doptimize=ReleaseSafe \
  -Dnative-desktop=vulkan -Dnative-vulkan-sibling=true \
  -Dnative-kms=true -Dnative-auth=true -Dnative-xwayland=true \
  -Dnative-session=true -Dnative-recorder=true \
  -Dinstall-prefix="${_clint_prefix:?match the GLES runtime prefix}" \
  --prefix "$vk" native-vulkan-sibling || return 1
test "$(find "$vk" ! -type d -printf '%P\n')" = bin/rediwm-native-desktop-vulkan || return 1
```

After the normal `package()` staging and before final package validation,
add just this file. Keep the original program lists for the original
prefixes. If the combined recipe checks final inventory, add exactly the
sibling to its expected files. Never use a glob to copy the Vulkan prefix.

```bash
local bin="$pkgdir${_clint_prefix:?}/bin" name=rediwm-native-desktop-vulkan
local exe
for exe in rediwm-native-session rediwm-native-desktop rediwm-recorder; do
  test -x "$bin/$exe" && test ! -L "$bin/$exe" || return 1
done
test -x "$pkgdir/usr/bin/rediwm" && test -x "$pkgdir/usr/bin/rediwm-session" || return 1
test ! -e "$bin/$name" && test ! -L "$bin/$name" || return 1
install -m755 "$srcdir/clint-vk-only/bin/$name" "$bin/$name" || return 1
readelf -d "$bin/$name" | grep -E 'NEEDED.*libvulkan[.]so' || return 1
readelf -d "$bin/rediwm-native-desktop" | grep -E 'NEEDED.*libGLESv2[.]so' || return 1
```

Use `makepkg --cleanbuild` as the normal builder with dependencies already
available. Do not use install or sync-dependency flags. Compare
`pacman -Qlp` inventories against the same-pin combined build without the
addition. Require exactly one added executable, all apps retained and
byte-identical Wayland session entries, launchers, DM and PAM configuration
(compare extracted files with `bsdtar` in separate temporary directories).
Record the candidate package SHA-256 and verify the supervisor, default
compositor and recorder match the control build. Reject any unexpected diff.

The new executable belongs at **the real supervisor's directory** plus
`/rediwm-native-desktop-vulkan` (for example
`/usr/lib/rediwm-native/bin/rediwm-native-desktop-vulkan`).
`src/session_main.zig:102–131` resolves both binaries there. Packaging
does not select Vulkan. Use the approved one-shot procedure below only
after independent review. Roll back by omitting the opt-in, or restore the
previous verified combined package through the existing recovery procedure.

## Renoir, only after separate approval

1. Record the known-good GLES package revision, original canonical Clint
   login command and arguments, binary hashes, connector, mode, refresh and
   125% scale. Keep the rollback package available. Require a reviewed matching
   build with rediwm-native-session, rediwm-native-desktop (GLES) and
   rediwm-native-desktop-vulkan together in one bin directory. No new desktop
   entry or login configuration changes. If no approved one-shot argument
   override exists, stop.
2. Baseline the original physical login. For one login only, insert
   `--vulkan` immediately after `rediwm-native-session`, before existing
   Xwayland options and `--seat-card CARD`. Keep the same verified login,
   user bus and desktop identity. Match CARD and render node via their
   /sys/class/drm device links and dev numbers. Leave REDIWM_RENDER_DRM_DEVICE
   unset. Check the live child /proc/PID/exe and session.log under
   ${XDG_STATE_HOME:-$HOME/.local/state}/rediwm-native against the hashes,
   native Vulkan renderer name and DRM card/render numbers. Require a working
   desktop and verified activation. Record any locked GLES restart separately.
   Pixman, missing renderer evidence or an attempted launch cannot pass.
3. Compare a fullscreen opaque native client with a composited control at
   the same mode and scale. Require correlated client DMA-BUF to framebuffer
   identity, active primary-plane FB and completed KMS flip on this connector
   before crediting direct scanout. Eligibility, FPS and GPU rendering alone
   are insufficient. Record unknown if those receipts are unavailable.
4. Log out and repeat the original command with no Vulkan opt-in. Verify the
   default child hash and live GLES renderer, lock/unlock and normal logout.
   If the candidate fails, return through the approved recovery path to the
   recorded known-good package and original login command before retrying.

## Shared SHM recording and capture acceptance

Both the default GLES build and the physical Vulkan sibling need
`-Dnative-recorder=true`. The normal GLES prefix supplies the single
`bin/rediwm-recorder`. The sibling-only step contributes only
`bin/rediwm-native-desktop-vulkan`. Verify the helper hash and executable
beside both compositors. Leave `REDIWM_NATIVE_GPU_CAPTURE` unset for both
runs. Require SHM buffer negotiation on the managed recorder connection
from a test trace before crediting SHM. If unavailable, mark transport
unverified. Vulkan has no GLES capture-copy equivalent.

Repeat at 125% in each verified renderer session with disposable content.
Use a client showing large red/blue blocks, asymmetric corner marks and a
changing frame number. Hold each pattern through a confirmed presentation.
Use no private data or real authentication responses.

1. Start fullscreen without capture. Record whether direct scanout was
   independently confirmed as above. Change pattern and invoke the normal
   screenshot action, then the picker for output, region and window. Check
   current frame, upright orientation, scaled bounds and no picker pixels.
   Occlude part of the window with a second marker. The isolated window
   excludes it, the output includes it. Cancel the picker and expect no file.
2. Start recording from the picker. Confirm the private helper and play back
   the finalized MP4. Check both held patterns in order, correct region,
   cursor once when requested and no earlier frozen atlas. Repeat with a
   public SHM screen share. Stop, change pattern again and recapture. Check
   the first new frame. Credit a direct-to-composed transition only with
   independent evidence of both states.
3. Separately interrupt an open picker, a submitted but unpresented shot
   and an active stream with lock, a controlled Polkit prompt or VT loss.
   Verify picker dismissal and stream retirement, no protected pixels,
   no pending shot delivered and no stale clipboard or history publication.
   A pre-lock shot already encoding or pre-lock recording may finish on
   disk. Inspect its last frame. After return, require fresh requests with
   a new marker and no old-ticket delivery. Mark any unobserved timing
   window untested.

The fake Vulkan transfer check in `tests/native_scene/vulkan.zig` and
the SHM lock/late-flip replay in `tests/native_scene/capture.zig` exercise
separate boundaries. Neither renders physical pixels or proves KMS handoff.

## Paired Renoir measurements (after approval only)

Use one build, kernel, Mesa, card, 125% SDR head, fixed refresh, VRR off,
AC profile, cursor theme, client versions and placement. Disable sharing,
recording and screenshot tools. Keep the same Xwayland mode. Alternate
GLES / Vulkan / Vulkan / GLES with equal warm-up and cooldown. Use a fresh
login per workload. Record renderer and fallback evidence above. Do not
count Pixman or a restarted GLES child as Vulkan.

Apply only these diagnostics to the approved one-shot supervisor environment
for both variants. Use the original argv for GLES and the same argv with
`--vulkan` first for Vulkan. Keep overlay, damage repair, late scheduling,
adaptive, cursor-immediate, target and fence experiments unset. GLES live
overlay promotion would change the workload. Never set BENCH_FD in a real
login (src/native_desktop.zig rejects it).

```bash
export REDIWM_NATIVE_KMS_TIMING=1 REDIWM_NATIVE_SCANOUT_TRACE=1
export REDIWM_NATIVE_CURSOR_DIAGNOSTICS=1 REDIWM_NATIVE_CURSOR_PROBE=1
```

Build the *clients only* once from the same checkout, outside measurements.
Use Bash, the existing test dependencies and a private local directory.
Keep its absolute path as D across logins. Run the commands from the checkout root.

```bash
export D=$(mktemp -d)
PYTHONPATH=tests python3 -B - <<'PY'
import os, pathlib, presentation_time, wlr_protocols
root = pathlib.Path(os.environ["D"])
for name in ("shm", "egl", "game"):
    d = root / name
    d.mkdir()
    if name == "game":
        wlr_protocols.compile_fixture(d)
    else:
        presentation_time.build_client(d, scanout=name == "egl")
PY
```

For each run set R to a new absolute results directory, PID to the verified compositor
child, CARD to its sysfs card basename and OUT to its actual Wayland output
name. Record the PID/exe again afterward. Redirect output offscreen. Example
30-second cost window (sysstat, same sampling overhead on both sides):

```bash
mkdir -m700 "$R" || exit 1
readlink -e "/proc/$PID/exe" > "$R/exe"
LC_ALL=C pidstat -u -w -p "$PID" 1 30 > "$R/cpu" &
cpu=$!
busy="/sys/class/drm/$CARD/device/gpu_busy_percent"
if test -r "$busy"; then
  for i in {1..30}; do cat "$busy"; sleep 1; done > "$R/gpu" &
  gpu=$!
fi
wait "$cpu"
if test -r "$busy"; then wait "$gpu"; fi
```

Run the sampler concurrently with one row below after 15 s settling.
Report compositor CPU and context switches/s, plus median and peak device
busy if available. Device busy includes the client. Do not normalize a
30 s sample by a shorter burst. For fixed-count probes report timing
separately, or sample only whole seconds within the burst.

| Workload | Bounded action and receipt |
|---|---|
| Idle | 30 s static desktop, no pointer movement or terminal output. Compare CPU, switches and unexpected continuous flips. |
| Composed move, then separate resize | Same floating window and background, 30 s each. Repeat a horizontal out-and-back drag or right-edge resize between marked endpoints every 2 s. Require composed completions and unchanged cursor mode. Manual variation limits fine comparisons. |
| Upload | Windowed SHM command below, fresh full-damage 320×200 buffers. Check content changes and composed flips. Optional separate GLES diagnostic with REDIWM_NATIVE_SHM_UPLOAD_PROBE=1 reports clint-shm-actual. Vulkan has no equivalent byte counter. |
| Direct candidate | Fullscreen EGL command below, same client on both. Require flags bit 8 and completed_direct increments plus the independent plane evidence above. Logical-size buffers at 125% can be rejected. Record the admission reason and classify as composed if so. Never change scale on just one side. |
| Async | Separate game command below under identical approved tearing policy, first vsync then async. This SHM client tests tearing independently of direct scanout. |

Run **one** command per session. Each presentation client waits for feedback
before submitting again. These measure paced client intervals, not maximum
throughput. The game alternates fullscreen colors. Skip if flashing is unsafe.

```bash
set -eo pipefail
yes_present() { printf 'present\n%.0s' {1..600}; }
yes_present | timeout -k 2 45 "$D/shm/client" 2 > "$R/frames"
yes_present | EGL_PLATFORM=wayland timeout -k 2 45 "$D/egl/client" 2 --fullscreen-output "$OUT" > "$R/frames"
# Set HINT to vsync or async for separate runs.
{ echo "$HINT"; printf 'frame\n%.0s' {1..120}; } | timeout -k 2 30 "$D/game/fixture" game > "$R/game"
awk '$1=="shown" {n[$3]++} END {print "waited",n[1]+0,"immediate",n[0]+0}' "$R/game"
```

For SHM/EGL, retain raw output and reject discarded, mixed-output or
mixed-path samples. Exclude the first 30 single frames from percentiles.

```bash
PYTHONPATH=tests python3 -B - "$R/frames" <<'PY'
import sys, math
from presentation_time import parse_presented
lines = open(sys.argv[1]).read().splitlines()
assert not any(x.startswith("discarded") for x in lines)
rows = [parse_presented(x) for x in lines if x.startswith("presented single ")]
assert len(rows) == 600
rows = rows[30:]
paths = {(r["output"], r["flags"] & 9) for r in rows}
print(paths)
assert len(paths) == 1
t = [r["sec"]*10**9 + r["nsec"] for r in rows]
dt = sorted((b-a)/10**6 for a,b in zip(t,t[1:]))
assert dt[0] > 0
print("intervals, p50/p95/p99/max ms", len(dt),
      *(dt[math.ceil(p*len(dt))-1] for p in (.50,.95,.99,1)))
PY
```

After orderly logout, before another Clint login rotates session.log,
collect the same user's report from a separate shell:

```bash
grep -E 'native Vulkan|native compositor launch|clint-(kms|refresh-rate|scanout|async-flips|cursor|shm-|live-overlay)' \
  "${XDG_STATE_HOME:-$HOME/.local/state}/rediwm-native/session.log" > "$R/summary"
```

KMS reports span a timing segment including setup and teardown. Compare
completed, abandoned, failed, invalid clocks, queue and dispatch p95 upper
bounds with counts. Never use queued/bypass or async accepted as completions.
Require 122 shown callbacks for game, including initial and hint. Zero
immediate callbacks means async unproven. Cursor p95/p99 end at hardware
move acceptance. Private clint-move-latency requires the isolated harness.
Neither is photon latency. Reject fallback, stale frames, unexpected path
changes or unmatched samples. Flag repeatable worse tails, idle churn or
cost beyond paired run scatter for investigation. Report inconclusive
when path or sample quality differs. Keep optimization experiments separate.
