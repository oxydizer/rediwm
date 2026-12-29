# Issue #925: second, temporary Arch/CachyOS diagnostic package

This is a diagnostic, not a fix. It builds Classic at `b4548ab4f626d65165d766f408ea5ac65013aacd`,
a direct child of the exact previously tested `a1c6941bbfdaeeb4ea663bcffe23f7c5a1c16e59`.
The original custom-mode diagnostic remains unchanged. This increment suppresses only
the lazy temporary Vulkan availability probe while the active renderer is GLES2.

## Prepare rollback, then build

Use your working desktop. Run as a regular user.

```sh
pacman -Qo /usr/bin/rediwm
pacman -Q rediwm rediwm-git 2>/dev/null || true
ldd /usr/bin/rediwm | grep wlroots
find /var/cache/pacman/pkg "$HOME/.cache" -type f \
  \( -name 'rediwm-*.pkg.tar.zst' -o -name 'rediwm-*.pkg.tar.xz' \) \
  -print 2>/dev/null
```

Save the exact currently installed stable package archive (0.4.5 or 0.4.4,
whichever `pacman -Q` reports). Verify its name and version with
`pacman -Qp /absolute/path/to/archive` before copying it to a safe location.
If you cannot obtain the exact archive, stop. Back up your RediWM config.
Keep your installed LightDM, kernel, GPU drivers, GPU ordering and system
wlroots0.20 package unchanged. Do not run a partial Arch upgrade.

From this directory, inspect the PKGBUILD. It is the same build recipe as
the previously tested diagnostic with only the source pin and package
version changed. For the known system-wlroots stable RediWM installation,
keep `pkgname=rediwm` and `_private_wlroots=0`.

```sh
makepkg --syncdeps
makepkg --packagelist
```

If dependencies are missing or the build fails, stop; your original
package remains installed. Do not force dependencies or overwrite files.
Save work, log out of RediWM, sign in to the known working other desktop
or TTY, and verify no RediWM compositor remains running. Install only
the main diagnostic archive using its exact path from packagelist:

```sh
sudo pacman -U /absolute/path/to/the/diagnostic/package
```

Do not change the display manager. If installation fails, reinstall the
saved original package before doing anything else.

## Test

Use `sudoedit /etc/environment` to keep the first diagnostic switch
disabled and add the second. Preserve existing values for rollback.
There must be only one assignment per key:

```sh
REDIWM_DISABLE_CUSTOM_MODE_PROBING=1
REDIWM_DISABLE_VULKAN_AVAILABILITY_PROBE=1
```

Log out and into the RediWM Classic session. With both displays connected
and responsive, verify the real compositor environment:

```sh
pacman -Qo /usr/bin/rediwm
timeout 5s rediwm-msg runtime
for pid in $(pgrep -u "$(id -u)" -x rediwm); do
  printf 'rediwm PID %s\n' "$pid"
  tr '\0' '\n' < "/proc/$pid/environ" |
    grep -E '^REDIWM_DISABLE_(CUSTOM_MODE_PROBING|VULKAN_AVAILABILITY_PROBE)='
done
```

Both switches must be 1 and the active renderer must remain GLES2.
Open Settings > Displays on the Dell once. Observe whether the Dell
continues to update; select each monitor and rearrange them only if
both remain responsive. Stop at the first freeze. Do not repeat a
failing step or change the resolution. From the working screen collect:

```sh
log="${XDG_STATE_HOME:-$HOME/.local/state}/rediwm/session.log"
{
  date -Is
  pacman -Qo /usr/bin/rediwm
  pacman -Q wlroots0.20
  ldd /usr/bin/rediwm | grep wlroots
  timeout 5s rediwm-msg runtime
  timeout 5s rediwm-msg outputs
  grep -a 'issue #925' "$log" | tail -40
  grep -aiE 'eglMakeCurrent|EGL_NOT_INITIALIZED|multi-GPU|renderer modifiers|cursor plane|scene commit|frame retries|page.flip|atomic' "$log" | tail -160
} > "$HOME/rediwm-925-vulkan-disabled.txt" 2>&1
```

Expected markers: `custom mode probing disabled (issue #925)` and
`Vulkan availability probe disabled (issue #925); active renderer remains GLES2`.
The second marker is emitted once when an uncached query is suppressed.
If it is absent, the test did not establish whether that path ran; do
not report the diagnostic as valid. Share whether either display froze,
and the log. A surviving session supports the probe hypothesis but does
not yet prove the underlying driver defect. A continued freeze despite
both markers weakens the hypothesis. No forced repeat is required.

## Restore

Restore the original values of the two temporary environment keys
(or remove the added lines). Save your work, log out of RediWM and
use the other desktop or TTY. Reinstall the exact saved original
package archive using `sudo pacman -U /absolute/path/to/saved/archive`.
Reboot or log in again, and verify `pacman -Qo /usr/bin/rediwm`.
Keep LightDM and your normal configuration. Do not remove RediWM or use
`--overwrite`, `--nodeps` or `pacman -Rns`.
