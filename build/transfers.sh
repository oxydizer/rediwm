#!/bin/sh
# Links the torrent helper with the system's C++ compiler and libtorrent. Run by
# build/apps.zig, which passes the sources, options and output.
set -eu

packages="libtorrent-rasterbar gio-unix-2.0 json-glib-1.0"
cflags=$(pkg-config --cflags $packages)
libs=$(pkg-config --libs $packages)

# libtorrent built against Boost 1.93 uses Boost.Charconv without naming it as a
# dependency (arvidn/libtorrent#9340, boostorg/json#1233), so programs fail to
# link. Name it here, but only where an empty program needs it and has it.
probe=$(mktemp -d)
trap 'rm -rf "$probe"' EXIT
echo 'int main() { return 0; }' >"$probe/main.cpp"
links() { c++ "$probe/main.cpp" -o "$probe/main" -Wl,--no-as-needed $libs "$@" 2>/dev/null; }
if ! links && links -lboost_charconv; then
    libs="$libs -lboost_charconv"
fi

c++ -std=c++17 -Wall -Wextra -Werror -Wno-deprecated-declarations -Wno-missing-field-initializers $cflags "$@" $libs
