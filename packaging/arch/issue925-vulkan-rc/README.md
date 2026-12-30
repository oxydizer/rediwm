# RediWM issue #925: isolated Vulkan probe RC qualification on Arch/CachyOS

This candidate builds Classic from the exact source qualified by PR #949:
`81053456d02ed6fe4433ce4ebc252b4a9daffb2d` (0.4.5 maintenance source plus
the isolated probe and its test linkage). The intended qualification tag is
`v0.4.6-rc1`. This is not a final 0.4.6 release or an AUR update.

The Vulkan check now runs in its own unprivileged process, using a fresh
render-node descriptor and its own renderer/allocator. It does not disable
Vulkan availability or custom modes. We need one real dual-display check
before declaring this fixed.

## 1. Secure rollback first

Use the working desktop and run as your normal user.

```sh
pacman -Qo /usr/bin/rediwm
pacman -Q rediwm rediwm-git 2>/dev/null || true
ldd /usr/bin/rediwm | grep wlroots
find /var/cache/pacman/pkg "$HOME/.cache" -type f \
  \( -name 'rediwm-*.pkg.tar.zst' -o -name 'rediwm-*.pkg.tar.xz' \) \
  -print 2>/dev/null
```

Before installing anything, locate the normal stable package you had
before the issue #925 diagnostic packages (0.4.5 or 0.4.4 as applicable).
Do NOT use the probe-disabled diagnostic as the only rollback archive.
Inspect the selected archive with `pacman -Qp /absolute/path/to/archive`,
copy it to a safe location, and record its checksum with `sha256sum`.
If the exact stable rollback archive is not available, stop.

Note the original pre-diagnostic values of both temporary
`REDIWM_DISABLE_*` keys and any `WLR_RENDERER` override. Back up your
user config (normally `~/.config/rediwm/config.toml`) and leave the
backup private. Keep LightDM, kernel, GPU drivers, GPU order, displays
and the system wlroots0.20 package unchanged. Do not perform a partial
system upgrade or force dependencies.

## 2. Verify the tag and build

From this packaging directory, inspect both files. Keep `pkgname=rediwm`
for the normal stable package, and `_private_wlroots=0` for the known
system-wlroots build. Use the same package name and linkage as the original.
If the original is `rediwm-git`, set only `pkgname=rediwm-git`. If the
original bundles its private wlroots in `/usr/lib/rediwm`, set
`_private_wlroots=1`; do not otherwise change it.

Check the tag first (may be lightweight or annotated):

```sh
git ls-remote --exit-code https://github.com/oxydizer/rediwm.git \
  refs/tags/v0.4.6-rc1 'refs/tags/v0.4.6-rc1^{}'
```

The peeled commit (the `^{}` line for an annotated tag, otherwise the
single tag line) MUST equal `81053456d02ed6fe4433ce4ebc252b4a9daffb2d`.
Stop if it differs or the remote lookup fails unexpectedly. The recipe
independently checks the checkout and tag before building.

If the remote returns status 2 (tag does not exist), wait for us to
publish it. Only if you explicitly want the untagged exact source
instead, set `_allow_untagged=1` in the recipe. This switches the source
to the same exact commit and puts `untagged` in the package version.
Report it as an exact-source build, not a tagged RC. Never use this option
to bypass a mismatched tag or a network error.

```sh
makepkg --syncdeps --check
makepkg --packagelist
git -C src/rediwm rev-parse HEAD
```

The build must finish, and the focused helper checks must pass, including
the line **PASS actual executable refuses non-render node without
compositor startup**. The helper check uses a controlled mock and a
non-DRM device; it does not access a real GPU or start a session.
Do not disable the check. The final source hash must match above.
For the tagged normal package, the package version is
`0.4.6rc1.issue925.g81053456-1`; the fallback additionally contains
`untagged`. Check the full package name/version and SHA-256 using the
exact main archive path from the package list:

```sh
pacman -Qp /absolute/path/to/qualification/archive
sha256sum /absolute/path/to/qualification/archive
```

Stop if anything fails. Nothing has been installed at this point.

## 3. Test once, using Classic with GLES2

Save your work. Log out of RediWM and use your working alternate desktop
or TTY. Verify no RediWM compositor is still running; do not change the
display manager. Install only the exact main qualification package;
never a wildcard or debug archive:

```sh
sudo pacman -U /absolute/path/to/qualification/archive
```

If installation fails, reinstall the saved normal stable package before
doing anything else.

Remove both temporary diagnostic assignments from wherever they were
added (the earlier guide used `sudoedit /etc/environment`).
Do not replace them with other bypasses.

Set the existing renderer setting under the `[compositor]` section
of your backed-up user config to `renderer = "gles2"`. Edit the existing
key, or add it under that section if absent; do not duplicate the section
or key. If `WLR_RENDERER` is already set, it takes precedence. Leave
an existing GLES2 override alone; temporarily remove a different override
from its original location and preserve its old value. Do not add a
global renderer override just for this test.

Log into the ordinary RediWM **Classic** session, both displays connected
as before. Verify the actual running build, renderer, and absence of
the bypass switches. Only the relevant environment keys are printed:

```sh
pacman -Qo /usr/bin/rediwm
timeout 5s rediwm-msg runtime
timeout 5s rediwm-msg outputs
for pid in $(pgrep -u "$(id -u)" -x rediwm); do
  printf 'rediwm PID %s\n' "$pid"
  tr '\0' '\n' < "/proc/$pid/environ" |
    grep -E '^(WLR_RENDERER|REDIWM_DISABLE_(CUSTOM_MODE_PROBING|VULKAN_AVAILABILITY_PROBE))=' || true
done
```

If the compositor environment is not readable as your user, use the
following targeted read for the relevant variables only (no full dump):

```sh
for pid in $(pgrep -u "$(id -u)" -x rediwm); do
  printf 'rediwm PID %s\n' "$pid"
  sudo grep -zE '^(WLR_RENDERER|REDIWM_DISABLE_(CUSTOM_MODE_PROBING|VULKAN_AVAILABILITY_PROBE))=' "/proc/$pid/environ" | tr '\0' '\n'
done
```

If the real active renderer is not GLES2, or either diagnostic switch
remains set, stop before opening Displays. Do not run the hardware
test on an unverified package/session.

Open Settings > Displays **once** on the Dell. Wait up to ten seconds
for the capability check, and observe whether both displays continue to
update. If both remain responsive, select each monitor and perform one
normal position change. Do not change resolution or scale. Stop at the
first freeze: do not repeat any failing action or deliberately reboot.
If the other screen or a TTY is usable, save the following log there.
If neither is usable, recover as you normally would, then preserve
the previous session log instead of starting another test.

```sh
state="${XDG_STATE_HOME:-$HOME/.local/state}/rediwm"
log="$state/session.log"
# Only if recovering after the tested session ended, use session.previous.log.
{
  date -Is
  pacman -Qo /usr/bin/rediwm
  pacman -Q wlroots0.20
  ldd /usr/bin/rediwm | grep wlroots
  timeout 5s rediwm-msg runtime
  timeout 5s rediwm-msg outputs
  grep -aE 'renderer_probe|isolated Vulkan capability check|checking Vulkan support in isolated process' "$log" | tail -30
  grep -aiE 'eglMakeCurrent|EGL_NOT_INITIALIZED|multi-GPU|renderer modifiers|cursor plane|scene commit|frame retries|page.flip|atomic' "$log" | tail -120
} > "$HOME/rediwm-925-isolated-vulkan-rc.txt" 2>&1
```

Report whether each display remained responsive, whether the one position
change worked, the exact package version and checksum, and the relevant
log file. Inspect it before sharing; do not send unrelated session logs
or configuration files.

Expected evidence from the current session:

- `checking Vulkan support in isolated process ...` then
  `isolated Vulkan capability check: available` or `... unavailable`:
  the helper completed its capability test. Either outcome is possible
  for the selected GPU; it is not a requirement that Vulkan be supported.
- `... timed out`, `... inconclusive`, or `... could not start`:
  the helper check did not complete normally. The desktop should remain
  responsive, but this is not sufficient to qualify the new probe.
- No start/result marker: the targeted probe was not demonstrated.
  Report this as inconclusive, not a pass. No extra hardware run is
  requested.

## 4. Restore

Save work and log out of RediWM. Use the alternate desktop or TTY.
Reinstall the previously saved normal stable package, using its exact
archive path:

```sh
sudo pacman -U /absolute/path/to/saved/stable/archive
```

Restore the previous normal renderer preference and the original
pre-diagnostic environment values. Normally this means both diagnostic
keys stay removed. Restore only the relevant backed-up settings;
do not overwrite unrelated changes. Log in again and verify
`pacman -Qo /usr/bin/rediwm`. Keep LightDM and your normal configuration.
Do not remove RediWM, use `--overwrite`, `--nodeps`, or `pacman -Rns`.
