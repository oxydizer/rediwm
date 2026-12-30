# Clint-only Arch package (experimental, build-only proof)

This package contains the native compositor and shared desktop applications, not
Classic. It is **not a replacement for an installed RediWM display manager**.
Build and inspect the archive first. Do not install it on a session that is
using rediwm-dm. The package conflicts with rediwm and rediwm-git because the
shared application paths are identical. Replacing either package would remove
its Classic binary and display-manager files; rediwm-dm currently starts the
Classic `rediwm --greeter`, and a native greeter is not yet qualified.

## Build without changing the installed desktop

Use the exact reviewed Git commit as REDIWM_CLINT_SOURCE_PIN. Download
PKGBUILD.clint-only at that same commit, and run makepkg as your ordinary user,
without `-i`, `-s` or `sudo`. The existing full package build/cache can be reused.
Use a separate PKGDEST to keep rollback archives untouched.

The recipe builds a new native-only prefix with GLES, KMS, Xwayland, shared
apps, recorder and the native supervisor. It does not reuse a Classic or fast
package payload. The program manifest, directories, desktop entry, assets, and
all ELF dynamic dependencies are checked before staging. Only bin/, lib/, and
share/ are copied under the temporary package root's /usr. A focused fake-prefix
test is run by makepkg's check() step; it does not launch a real desktop.

After makepkg, verify the resulting archive (from the checkout at the reviewed
pin):
```sh
python3 src/rediwm/packaging/arch/clint-only-stage.py archive "$pkg" --pin "$REDIWM_CLINT_SOURCE_PIN"
```

No package installation, service change, PAM change, configuration write,
authorization change or default-session selection is done by this build.
There is no .install hook. Do not publish this proof to AUR.

## Scope

Included: native desktop/supervisor, rediwm-msg, Settings and key/firewall
helpers, Files and its terminal helper, Terminal, Editor, Images, PDF, Monitor,
Calculator, Clock, Widget Factory, Theme Editor and pack installer, Player,
Video, share picker, recorder, isolated image decoder, GSettings integration,
both Qt style plugins, bundled cursor themes, wallpapers and themes.

The native portal descriptor and preference file allow Settings/FileChooser
with GTK fallback; no wlroots screen-cast backend is configured. Native
recording is a separate application; it does not qualify third-party ScreenCast
portal support.

Excluded: Classic binary/session, wlroots libraries/dependency, rediwm-dm,
Classic greeter, display-manager account helper/policy and PAM/sysusers/tmpfiles
config, Plymouth handoff, transfers/torrent helper, Secret Service provider.
Native authentication is deliberately disabled in this proof because no PAM
configuration is installed; do not rely on a lock screen. Theme Editor's
Classic nested preview and any features requiring omitted helpers are not
qualified. External portal, GTK/Qt behaviour and other application integration
still need runtime testing.

## Future hardware test, after agreeing on a recovery path

The package has an experimental login entry, not a default session. Its wrapper
refuses root and requires an explicit existing DRM card in the single-line file
`~/.config/rediwm/clint-seat-card` (or under XDG_CONFIG_HOME). There is no automatic
card selection. Use the verified connector/card for the hardware, preferably a
stable `/dev/dri/by-path/...-card` name. This does not configure rediwm-dm.

Before any replacement, retain and verify an offline full rediwm-git rollback
archive, confirm ordinary-user login on a VT (e.g. Ctrl+Alt+F3), and agree on an
already available and tested alternative display manager or a clean TTY/seat
launch path. Only after that separate decision, from the appropriate free VT as
the logged-in user, the supervisor accepts an explicit selector:
```sh
rediwm-native-session --xwayland-gl --seat-card /dev/dri/cardN
```
Replace cardN with the verified card. Do not run this against a device that is
owned by another active compositor. It does not stop the current manager.
A TTY run may not qualify login publication; do not override the supervisor's
login/session security checks. Full DM handoff and PAM are later qualification.
