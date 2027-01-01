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
