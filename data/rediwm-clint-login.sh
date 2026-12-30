#!/bin/sh
# A login entry cannot safely guess which DRM device owns the user's display.
set -eu
if [ "$(id -u)" = 0 ]; then
    echo 'Clint must run as the logged-in user, not root.' >&2
    exit 1
fi
config="${XDG_CONFIG_HOME:-$HOME/.config}/rediwm/clint-seat-card"
if [ ! -r "$config" ]; then
    printf 'Select the DRM card in %s before using this session.\n' "$config" >&2
    exit 1
fi
card=$(cat "$config")
case "$card" in
    /dev/dri/card[0-9]*|/dev/dri/by-path/*-card) ;;
    *) echo 'Invalid Clint DRM card path.' >&2; exit 1 ;;
esac
if [ ! -c "$card" ]; then
    printf 'Not a DRM character device: %s\n' "$card" >&2
    exit 1
fi
# The supervisor independently validates the complete selector.
exec @BINDIR@/rediwm-native-session --xwayland-gl --seat-card "$card"
