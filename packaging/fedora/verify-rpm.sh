#!/bin/sh
# Run only in a fresh disposable Fedora container.
set -eu
pkg=$1
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die 'Run in a clean root container.'
if rpm -q rediwm >/dev/null 2>&1; then die 'RediWM already installed'; fi
dnf install -y "$pkg"
rpm -q rediwm
rpm -V rediwm
rpm -ql rediwm | grep -q '^/usr/bin/rediwm$'
rpm -ql rediwm | grep -q '^/usr/share/wayland-sessions/rediwm-release-safe.desktop$'
if rpm -ql rediwm | grep -Eq '^(/usr/local|/etc/pam.d|/usr/lib/systemd/system|/usr/lib/(sysusers|tmpfiles).d)(/|$)'; then
    die 'Unexpected prefix, PAM or service path in package.'
fi
[ ! -e /usr/lib/systemd/system/rediwm-dm.service ] || die 'Display manager unexpectedly installed.'
for path in /usr/bin/rediwm /usr/bin/rediwm-* /usr/lib/rediwm/*.so*; do
    [ -f "$path" ] || continue
    result=$(ldd "$path" 2>&1) || case "$result" in *'not a dynamic executable'*|*'statically linked'*) continue ;; *) die "$path: $result" ;; esac
    if printf '%s\n' "$result" | grep -q 'not found'; then die "$path: unresolved libraries"; fi
done
# CLI smoke from outside the source tree, as an ordinary user.
dnf install -y shadow-utils util-linux
useradd -m rediwmtest
cd /
runuser -u rediwmtest -- /usr/bin/rediwm-msg --help
runuser -u rediwmtest -- test -r /usr/share/licenses/rediwm/LICENSE-MIT
runuser -u rediwmtest -- test -r /usr/lib/rediwm/files-bash.so
runuser -u rediwmtest -- test -r /usr/share/rediwm/themes/gold/theme.toml
dnf remove -y rediwm
if rpm -q rediwm >/dev/null 2>&1 || [ -e /usr/bin/rediwm ] || [ -e /usr/share/wayland-sessions/rediwm-release-safe.desktop ]; then
    die 'RPM removal left installed session files.'
fi
printf 'FEDORA_RPM_INSTALL_REMOVE_OK\n'
