# Issue #925: temporary Arch/CachyOS diagnostic package

This is a diagnostic, not a fix. The package builds the exact source commit
`a1c6941bbfdaeeb4ea663bcffe23f7c5a1c16e59` from the classic compositor (master, after v0.4.4).
It does not include Clint. Install it only if you can reinstall the exact
package you have now. You need to be able to log into a text console (TTY).

## 1. Prepare rollback (before building or installing)

Run in your current session:

```sh
pacman -Qo /usr/bin/rediwm
pacman -Q rediwm rediwm-git
ldd /usr/bin/rediwm | grep wlroots
find /var/cache/pacman/pkg "$HOME/.cache" -type f \
  \( -name 'rediwm-*.pkg.tar.zst' -o -name 'rediwm-*.pkg.tar.xz' \) \
  -print 2>/dev/null
```

It is normal for one of the two `pacman -Q` names to be missing.
Find the original package archive in your package cache or AUR build
directory. Verify that `pacman -Qp /path/to/archive` reports exactly the
name and version currently installed. Copy that archive somewhere safe
(e.g. a dedicated directory in your home). If you cannot get the original
archive, **stop here** and tell us what package you installed.

Save any open work. Make a backup of your RediWM configuration directory
(usually `~/.config/rediwm`) if it exists, and save a copy of any modified
RediWM display-manager/PAM configuration in `/etc`. The package uses the
upstream pacman backup entries; do not overwrite local configuration with
.pacnew files. Keep your old package and config until testing is over.

## 2. Build

From this directory, read PKGBUILD. It uses the upstream Arch build and
staged session installer, and pins the Git commit rather than following a
moving branch. Change **only** `pkgname=rediwm` to `pkgname=rediwm-git` if
that was the installed package. This replaces it in place rather than
removing it as a conflicting package.

If the original `ldd` output resolves wlroots to /usr/lib/rediwm (a bundled
copy), change `_private_wlroots=0` to `_private_wlroots=1` so the upstream
pinned, patched wlroots build script is used. Otherwise leave it at 0 to
use the same system wlroots package. Record the original linked path and
version for us. The pinned wlroots option builds more dependencies and takes
longer. Do not change your NVIDIA driver, GPU ordering, rendering backend,
or kernel during the comparison.

```sh
makepkg --syncdeps
makepkg --packagelist
```

Build as your normal user, not root. If a required dependency is missing
from your configured repositories (for example the Zig toolchain or
wlroots0.20), stop and tell us rather than changing your kernel/driver or
forcing installation. Do not run a partial Arch upgrade. If the build fails,
the old RediWM package is still installed.

Log out of RediWM and switch to a text console (Ctrl+Alt+F3, for example).
Sign in there. Stop the display manager so the old session cannot restart
against the new files:

```sh
sudo systemctl stop rediwm-dm.service
```

In the build directory, run `sudo pacman -U /path/to/new/archive` using the
exact new path from `makepkg --packagelist`. Inspect the transaction; it
should replace the same package name. Do not use --overwrite, --nodeps or
a forced removal. If the transaction errors, reinstall the saved old
archive before proceeding. Reboot after a successful install.

## 3. Test the exact same binary with probing disabled first

With `sudoedit /etc/environment`, add this single line (replace any
existing value for that key):

```
REDIWM_DISABLE_CUSTOM_MODE_PROBING=1
```

This is a temporary PAM environment setting, not a shell export. Log out
and back in, or reboot. The RediWM DM uses PAM's session environment.
Verify that the new compositor actually received the setting from a terminal:

```sh
for pid in $(pgrep -u "$(id -u)" -x rediwm); do
  printf 'rediwm PID %s\n' "$pid"
  tr '\0' '\n' < "/proc/$pid/environ" |
    grep '^REDIWM_DISABLE_CUSTOM_MODE_PROBING=' || true
done
```

If it does not print =1, stop and report that: the test is not valid.

Start with both displays connected and updating. Open Settings > Displays
on the Dell. Check whether the mouse, clock, and a moving window on the Dell
still update. Select the other display and back. If all is well, move the
Dell from left to right and back using the arrangement control. Only if
that succeeds, try unplugging and reconnecting HDMI. Stop at the first
freeze. Don't repeat a failing step or change resolutions.

After each session, from the working laptop screen, save diagnostic output
before logging out. Use a different filename for each run.

```sh
log="${XDG_STATE_HOME:-$HOME/.local/state}/rediwm/session.log"
{
  date -Is
  pacman -Qo /usr/bin/rediwm
  ldd /usr/bin/rediwm | grep wlroots
  timeout 5s rediwm-msg runtime
  timeout 5s rediwm-msg outputs
  timeout 5s rediwm-msg perf
  grep -iE 'issue #925|eglMakeCurrent|EGL_NOT_INITIALIZED|multi-GPU|renderer modifiers|cursor plane|scene commit|frame retries|page.flip|atomic' "$log" | tail -n 160
} > "$HOME/rediwm-925-disabled.txt" 2>&1
```

The log should contain `custom mode probing disabled (issue #925)` for a
DRM output after opening the page. If it doesn't, tell us.

## 4. Optional comparison with probing enabled

If the disabled run worked, change the same line in /etc/environment to
`REDIWM_DISABLE_CUSTOM_MODE_PROBING=0`, then log out/in or reboot. Verify
the environment again. Do not install another package. Open Displays on
the Dell under the same conditions. If it freezes, stop at once; don't
repeat the arrangement or hotplug. Save the same diagnostics as
`rediwm-925-enabled.txt` (change the output filename above). The log now
marks the beginning and result of each candidate test. If you do not want
to risk another freeze, the disabled result alone is still helpful.

Please report which steps passed or failed, whether the clocks updated on
both screens, whether the disable marker appeared, and attach the log
files. Redact personal paths if needed.

## 5. Restore

Remove only the temporary line from /etc/environment (or restore its
previous value if one existed). Restore the original layout if it changed,
using the backed-up config with RediWM stopped. Save work, log out, switch
to a text console, and run:

```sh
sudo systemctl stop rediwm-dm.service
sudo pacman -U /absolute/path/to/the/saved/original/package
sudo reboot
```

Use the verified original archive, not a wildcard or an unrelated cache
file. If you previously had a modified PAM or DM configuration, verify it
after the transaction. Do not delete your normal config or use pacman -Rns.
Verify `pacman -Qo /usr/bin/rediwm` after reboot. The diagnostic package
is not an AUR update; avoid updating RediWM while testing.
