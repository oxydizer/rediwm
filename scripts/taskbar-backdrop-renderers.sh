#!/bin/sh
set -eu

if [ "${XDG_SESSION_TYPE:-}" != tty ]; then
    printf '%s\n' 'Run this comparison from an active text VT (XDG_SESSION_TYPE=tty).' >&2
    exit 2
fi
if [ "$#" -ne 0 ]; then
    printf 'Usage: %s\n' "$0" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
umask 077
export WLR_RENDER_DRM_DEVICE="${WLR_RENDER_DRM_DEVICE:-/dev/dri/renderD128}"
prefix=${REDIWM_WLROOTS_PREFIX:-"$PWD/zig-out/bc5-native-wlroots"}
case "$prefix" in
    /*) ;;
    *) prefix="$PWD/$prefix" ;;
esac
regular="$PWD/zig-out/bc5-native-debug"
traced="$PWD/zig-out/bc5-native-trace"

scripts/build-wlroots.sh "$prefix"
scripts/with-wlroots.sh "$prefix" zig build -Dwlroots-prefix="$prefix" -Doptimize=Debug -Dframe-trace=false -p "$regular"
scripts/with-wlroots.sh "$prefix" zig build -Dwlroots-prefix="$prefix" -Doptimize=Debug -Dframe-trace=true -p "$traced"

mkdir -p zig-out/test-artifacts
work=$(mktemp -d "$PWD/zig-out/test-artifacts/bc5-native-renderers-$(date +%Y%m%d-%H%M%S)-XXXXXX")
run=${work##*/}
printf 'Raw results will be written under %s\n' "$work"
scripts/with-wlroots.sh "$prefix" python3 tests/taskbar_renderer_perf.py --screen \
    --binary "$regular/bin/rediwm" --trace-binary "$traced/bin/rediwm" --out "$work/$run"

archive="$HOME/$run.tar.gz"
partial=$(mktemp "$HOME/.$run.XXXXXX")
trap 'rm -f -- "$partial"' 0
tar -C "$work" -czf "$partial" "$run"
mv -- "$partial" "$archive"
printf 'Results archive: %s\n' "$archive"
