#!/bin/sh
# Build a third-party Fedora RPM from a ReleaseSafe tree compiled for /usr.
# The normal release archive remains unchanged. Never install to the host.
# Usage: scripts/make-rpm.sh [OUTDIR]
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
release="$repo/zig-out/release-safe"
out=${1:-$repo/zig-out}
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ -x "$release/bin/rediwm" ] && [ -f "$release/programs" ] || die 'Build ReleaseSafe first.'
[ "$(cat "$release/install-prefix")" = /usr ] || die 'Rebuild with -Dinstall-prefix=/usr; never relocate the /usr/local release.'
command -v rpmbuild >/dev/null || die 'Install rpm-build in a Fedora build environment.'
command -v readelf >/dev/null || die 'readelf is required.'
[ -n "$(rpm --eval '%{?fedora}')" ] || die 'Build on Fedora, not a different distribution.'
[ "$(uname -m)" = x86_64 ] || die 'Only x86_64 is qualified by the current release build.'
version=$(sed -n 's/.*\.version = "\(.*\)".*/\1/p' "$repo/build.zig.zon" | head -n 1)
case "$version" in ''|*[!0-9.]*) die 'Unsupported release version' ;; esac
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT HUP INT TERM
stage="$work/payload"
top="$work/rpmbuild"
mkdir -p "$stage" "$top/SOURCES" "$top/SPECS"
DESTDIR="$stage" sh "$repo/scripts/install-session-root.sh" "$repo" "$release" no
install -Dm644 "$repo/LICENSE-MIT" "$stage/usr/share/licenses/rediwm/LICENSE-MIT"
install -Dm644 "$repo/LICENSE-APACHE" "$stage/usr/share/licenses/rediwm/LICENSE-APACHE"
# Only the staged payload becomes package content; the installer in DESTDIR
# mode never activates a service, creates users, or modifies PAM.
python3 "$repo/packaging/fedora/payload.py" "$stage" "$top/SOURCES/rediwm-files" "$top/SOURCES/rediwm-private-sonames"
tar -C "$stage" -czf "$top/SOURCES/rediwm-payload.tar.gz" usr
cp "$repo/packaging/fedora/rediwm.spec" "$top/SPECS/rediwm.spec"
regex=$(python3 "$repo/packaging/fedora/payload.py" --requires-regex "$top/SOURCES/rediwm-private-sonames")
rpmbuild -bb "$top/SPECS/rediwm.spec" \
    --define "_topdir $top" --define "rediwm_version $version" \
    --define "rediwm_private_requires $regex"
set -- "$top"/RPMS/x86_64/rediwm-*.rpm
[ "$#" -eq 1 ] && [ -f "$1" ] || die 'Expected exactly one x86_64 RPM.'
package=$1
# Check that the private bundled library capabilities are not published or
# accidentally required from other packages. Keep all other automatic deps.
rpm -qp --provides "$package" > "$work/provides"
rpm -qp --requires "$package" > "$work/requires"
if grep -Eq "$regex" "$work/provides" "$work/requires"; then die 'A private library escaped the RPM dependency filter.'; fi
mkdir -p "$out"
cp "$package" "$out/"
(cd "$out" && sha256sum "$(basename "$package")" > "$(basename "$package").sha256")
printf '%s\n' "$out/$(basename "$package")"
