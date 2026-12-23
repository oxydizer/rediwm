#!/bin/sh
# Native Linux developer build. Keep the host libraries and other apps intact.
# The private libinput uses the distribution's udev rules and quirks database.
set -eu
cd "$(dirname "$0")/.."
prefix=$PWD/zig-out/glib-free
cache=$PWD/.zig-cache/glib-free-src
jobs=${JOBS:-4}
mkdir -p "$cache" "$prefix/lib/rediwm-core" "$prefix/share/licenses/rediwm-core"
(
    cd "$cache"
    unpack() {
        archive=$1
        url=$2
        checksum=$3
        source=$4
        if [ ! -f "$archive" ]; then
            curl --fail --location --show-error --silent "$url" -o "$archive.part"
            mv "$archive.part" "$archive"
        fi
        printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -
        if [ ! -d "$source" ]; then tar -xf "$archive"; fi
    }
    unpack harfbuzz.tar.xz \
        https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz \
        e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb harfbuzz-15.2.0
    unpack libinput.tar.gz \
        https://gitlab.freedesktop.org/libinput/libinput/-/archive/1.33.0/libinput-1.33.0.tar.gz \
        840de4bcad85d2b263ff54319cbcc7bd87447c1d0235ad48259e92a52aa1a7b5 libinput-1.33.0

    meson setup hb-build harfbuzz-15.2.0 --prefix=/usr --libdir=lib --buildtype=release --wrap-mode=nofallback \
        -Dauto_features=disabled -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled \
        -Dtests=disabled -Dutilities=disabled -Dsubset=disabled -Draster=disabled -Dvector=disabled -Dgpu=disabled
    ninja -C hb-build -j "$jobs"
    meson setup input-build libinput-1.33.0 --prefix=/usr --sysconfdir=/etc --libdir=lib --buildtype=release --wrap-mode=nofallback \
        -Dlibwacom=false -Dtests=false -Ddebug-gui=false -Ddocumentation=false -Dlua-plugins=disabled
    ninja -C input-build -j "$jobs" libinput.so.10.13.0
    install -m755 -s hb-build/src/libharfbuzz.so.0 "$prefix/lib/rediwm-core/"
    install -m755 -s input-build/libinput.so.10 "$prefix/lib/rediwm-core/"
    install -m644 harfbuzz-15.2.0/COPYING "$prefix/share/licenses/rediwm-core/harfbuzz"
    install -m644 libinput-1.33.0/COPYING "$prefix/share/licenses/rediwm-core/libinput"
)
zig build install-compositor -Dprivate-input-text=true -Dgsettings=false --prefix "$prefix" "$@"
binary=$prefix/bin/rediwm
libraries=$(env -u LD_LIBRARY_PATH -u LD_PRELOAD ldd "$binary")
if printf '%s\n' "$libraries" | grep -E 'not found|lib(glib|gobject|gio|gmodule|gthread)-2\.0|lib(rsvg|gdk_pixbuf)-'; then
    echo "The compositor still has missing or GLib-dependent runtime libraries." >&2
    exit 1
fi
printf 'Verified GLib-free compositor at %s\n' "$binary"
