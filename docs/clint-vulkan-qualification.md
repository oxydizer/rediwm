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
