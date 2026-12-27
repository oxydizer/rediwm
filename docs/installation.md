# Installation layouts and packaging

The source installer defaults to `/usr/local`. Choose another runtime prefix
with `sh scripts/install-session.sh --prefix=/usr --no-restart` (also accepted
by `scripts/install.sh`, which builds from source for this option).

For packaging, configure the runtime prefix separately from Zig's output tree:

```sh
zig build -Doptimize=ReleaseSafe -Dinstall-prefix=/usr --prefix zig-out/package
DESTDIR="$pkgdir" sh scripts/install-session-root.sh "$PWD" "$PWD/zig-out/package" yes
```

The final `yes` includes the optional display manager's systemd, sysusers,
tmpfiles and PAM files; use `no` to omit them. Staging needs no root and runs no
system commands or cache updates. Select the appropriate PAM policy for your
distribution with `REDIWM_PAM_PROFILE=arch` or `debian` (the source installer
selects Arch when `/etc/pam.d/system-local-login` exists, otherwise Debian). Packaging may instead
copy files from the output tree directly. Generated DM configuration and service
files are in `share/rediwm/`; do not install the unexpanded templates from `data/`.
`scripts/make-deb.sh` uses the prefix recorded in `zig-out/release-safe`.

`-Dinstall-prefix` defaults to `/usr/local`; `--prefix` selects only the build
output directory and never changes runtime paths. Binaries, private libraries
and data retain the relative `bin`, `lib/rediwm` and `share` layout. Supported
prefixes are absolute paths containing letters, digits, `/`, `_`, `-`, `+` and
`.` (no `.` or `..` components). Prebuilt releases retain their recorded prefix
and cannot be relocated by the installer.

`-Dsysconfdir` (default `/etc`, `/usr/local/etc` when targeting FreeBSD) is where
RediWM looks for its own system configuration: `rediwm/dm.conf`,
`rediwm/greeter.toml`, the `pam.d/rediwm` lock-screen policy and CUPS's
`cups/client.conf`. `-Drundir` (default `/run`, `/var/run` on FreeBSD) holds the
display manager's marker directory. Both follow the prefix's character rules.
The installers, units and tmpfiles still write `/etc` and `/run` (FreeBSD
packaging is phase 4 of [docs/plans/freebsd.md](plans/freebsd.md)).

System integration remains in `/etc`, `/usr/lib/{systemd/system,sysusers.d,tmpfiles.d}`
and `/usr/share/{wayland-sessions,polkit-1/actions,xdg-desktop-portal/portals}`,
under `DESTDIR` when staging. Runtime discovery of sibling executables and assets
remains relative to the running binary; privileged helper paths are fixed at
build time and match their polkit policy. Standard XDG and third-party executable
search paths still include `/usr/local` where appropriate.

Check both layouts with [tests/install_layout.py](../tests/install_layout.py)
(commands in its docstring).

## Arch Linux package

[packaging/arch/PKGBUILD](../packaging/arch/PKGBUILD) builds a `rediwm-git`
package from the `master` branch, following the layout above (`/usr` prefix,
Arch PAM profile, display-manager files included). It was contributed by Petar
Margetić. Build and install it with:

```sh
cd packaging/arch
makepkg -si
```

The package ships the display manager's service and PAM files but does not
enable the service or change the selected display manager. It conflicts with
and provides `rediwm`.

## Uninstall a manual curl installation

Run the **current** installer as your usual login user. Review the exact
plan without sudo, even while RediWM is running:

```sh
curl -fsSL https://rediwm.redios.org/install.sh | sh -s -- --uninstall --dry-run
```

Before applying the plan, close RediWM and use another desktop or a text
console. If you enabled `rediwm-dm`, stop and disable it from a text
console and select your replacement display manager. The uninstaller
does not change that selection. The dry run warns if apply would refuse
because RediWM or its display manager is active or enabled.

Then run `--uninstall` without `--dry-run` to confirm on the terminal.
Use `--uninstall --yes` only if you have reviewed the plan and intend to
apply it non-interactively. The uninstall path needs Python 3 already
installed; it downloads no release, installs no dependencies, and does
not build or restart anything.

This conservative operation supports manual **/usr/local** installations
whose exact release or source-build cache remains available. The cached
compositor must match the installed one byte for byte. It checks the
default release and source-build caches, or you can specify one exact cache:

```sh
REDIWM_UNINSTALL_CACHE="$HOME/.local/share/rediwm/release" sh scripts/install.sh --uninstall --dry-run
```

The cached build's original root-install script must be a known trusted
revision. The v0.4.3 and v0.4.4 release scripts and this checkout's root
installer are recognized. Missing, changed, or ambiguous caches, symlinked cache directories,
other prefixes, and unsupported package ownership databases are refused
instead of guessing. The original releases did not record a system-wide
installed-file manifest; files absent from their cached inventory, such as
retired files from older releases, are deliberately not inferred or purged. Arch/CachyOS/Artix, Debian/Ubuntu, and RPM-based Fedora/openSUSE
use their local package database; Gentoo is not yet supported for uninstall.

Only files and links in the exact installer's staged inventory are
candidates; package-owned paths and differing non-configuration files
are kept and listed. Modified display-manager configuration is included
only when its exact manually installed service is identified, and its
original contents are kept in the backup. The installer does not remove
user configuration, home files, caches, data, dependencies, accounts,
or directories.

Before removing anything, the apply phase rechecks the plan as root, backs
up all selected files and links under a private
`/var/lib/rediwm-uninstall-backup-*` directory, and verifies the copies.
If removal fails, it attempts to restore the removed paths without replacing
anything newly created. The recovery copy remains available even after
success or failure. Do not run another installer or package manager while
uninstalling. Inspect any paths reported as kept before installing the
replacement package. Package hooks can refresh system caches; uninstall
does not modify service enablement or generate new cache contents.
