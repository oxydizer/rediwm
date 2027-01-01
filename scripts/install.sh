#!/bin/sh
# One-command installer for RediWM:
#
#   curl -fsSL https://rediwm.redios.org/install.sh | sh
#
# Detects the distro and installs the prebuilt release for it: a tarball with
# the compositor, the apps and the exact wlroots they were tested with, made by
# scripts/make-release.sh. Only runtime libraries come from the package
# manager; nothing is compiled. The tarball's checksum is verified before
# anything is installed, then scripts/install-session.sh does the atomic
# root-install and the restart.
#
# --build compiles from source instead, and so does any system the release
# doesn't cover (other distros or CPUs, or a distro whose libraries don't match
# the release). That path installs build dependencies, bootstraps a pinned Zig
# from ziglang.org, gets the source (the current checkout if run from inside
# one, otherwise a clone) and hands off to scripts/install-session.sh.
# --prebuilt-only fails instead of building from source (release checks use it).
# Arguments are forwarded (`curl ... | sh -s -- --dm`).
#
# This never replaces the login manager: RediWM is added as a session entry,
# and the optional rediwm-dm (--dm) is installed but never enabled.
#
# Environment: REDIWM_VERSION=<tag> picks a release other than the latest;
# REDIWM_RELEASE_URL=<dir url> reads a mirror or a local directory (file://).
set -eu

REPO_URL="${REDIWM_REPO_URL:-https://github.com/oxydizer/rediwm.git}"
# Empty means the repository's default branch (resolved when it is needed).
REPO_REF="${REDIWM_REF:-}"
SRC_DIR="${REDIWM_SRC_DIR:-$HOME/.local/share/rediwm/src}"
RELEASE_DIR="${REDIWM_RELEASE_DIR:-$HOME/.local/share/rediwm/release}"
if [ -n "${REDIWM_RELEASE_URL:-}" ]; then
    RELEASE_URL="$REDIWM_RELEASE_URL"
elif [ -n "${REDIWM_VERSION:-}" ]; then
    RELEASE_URL="${REPO_URL%.git}/releases/download/$REDIWM_VERSION"
else
    RELEASE_URL="${REPO_URL%.git}/releases/latest/download"
fi

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# A friendly reply to the internet. Never reach install or uninstall.
for arg in "$@"; do
    case "$arg" in
        --ai-slop|--ai-slop=wide|--ai-slop=ascii)
            [ "$#" -eq 1 ] || die "--ai-slop is a standalone command"
            wide=no
            if [ "$arg" = --ai-slop=wide ]; then
                wide=yes
            elif [ "$arg" = --ai-slop ]; then
                width=${COLUMNS:-}
                if [ -z "$width" ] && [ -t 1 ] && command -v tput >/dev/null 2>&1; then
                    width=$(tput cols 2>/dev/null || true)
                fi
                case "$width" in ''|*[!0-9]*) width=0 ;; esac
                case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
                    *UTF-8*|*utf-8*|*UTF8*|*utf8*)
                        if [ "$width" -ge 104 ] 2>/dev/null; then wide=yes; fi ;;
                esac
            fi
            if [ "$wide" = yes ]; then
                cat <<'REDIWM_AI_SLOP_WIDE'
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡠⠔⠒⠚⠉⠓⠒⠒⠤⠄⣀
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡠⠔⠊⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠒⠢⣀
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⠔⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢣⡀
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢠⠃⠀⠀⠀⠀⠀⠀⢀⣀⡠⠤⠤⣖⢒⣉⣉⣉⡠⠤⠄⠀⠀⠀⢣
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣠⠃⠀⠀⣀⡠⠔⣂⡩⠥⠤⠔⠊⣉⣀⠤⠔⠒⠉⠙⠒⠀⠀⠀⠀⢸⡆
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡿⠀⠒⠙⣿⠽⠟⠐⠒⠂⠈⠉⠁⠀⠀⢀⣀⣀⣀⣀⣀⣀⠀⠀⠀⠘⡃
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣀⣀⣀⣀⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣷⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠀⠀⠀⠀⠀⠈⠁⠀⠀⠀⡇
⠀⠀⠀⠀⠀⠀⢀⡠⠒⠈⠉⠀⠀⠀⠀⠀⠉⠁⠒⠤⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⠀⠀⢀⡤⠔⠒⠐⠒⠦⠀⠀⠀⠀⢀⣴⢂⣀⣤⡄⠀⠀⠀⠀⠀⠀⣗
⠀⠀⠀⢀⡤⠒⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⠑⠢⢄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⡆⠀⠁⠀⣀⣤⣴⡗⣒⣧⠀⠀⡇⠘⢏⠽⠿⠗⠃⠀⠀⠀⠀⠀⠀⢸
⠀⠀⣰⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠑⢦⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢣⠀⠀⠀⠱⠾⠿⠧⠜⢹⠀⠀⣇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⠆
⣠⠟⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠑⢄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣄⣀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠘⡄⠀⠀⠀⠀⠀⠀⠀⠀⡇⠀⠈⡆⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⠆
⠃⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠳⡄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢳⣌⠑⠒⠒⠶⣄⡀⠀⠀⠀⠀⠀⠀⢧⠀⠀⠀⠀⠀⠀⠀⡴⠁⠀⠀⠈⢦⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣾⠁
⠀⠈⠉⠉⠉⣉⡉⠍⣉⢉⣉⠉⠒⠒⠒⠒⠢⠄⠤⠄⠤⠠⠄⠤⠀⣀⡀⠀⠀⠘⢆⠀⠀⠀⠀⠀⠀⠀⠀+-----------+⠀⠀⠀⠀⠀⠀⠀⠀⠀⡿⠀⠀⠀⠀⠉⠉⠒⠢⠤⠤⢤⣼⡇⠀⠀⠀⠀⠀⠀⠣⣀⠤⠤⠤⠏⠀⠀⠀⠀⠀⠀⠀⠀⢀⣰⠛⣆
⠀⢀⢤⣚⠽⠛⠒⠒⠠⠤⠄⢈⡑⠢⠤⠄⠤⠤⠤⠐⠒⢒⡐⠒⠒⠤⢈⠑⠄⠀⠈⣇⠀⠀⠀⠀⠀⠀⠀|  AI SLOP  |⠀⠀⠀⠀⠀⠀⠀⠀⡸⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠱⣶⡀⠀⠀⠀⠀⡠⢀⣤⣄⠀⡄⢀⠀⠀⠀⠀⠀⣠⣞⣿⣾⡧⠘⠦⠄⣀
⠀⠴⠉⢀⡠⠄⠄⣀⠀⠀⠀⠀⠈⠁⠀⠀⠀⠒⠂⠉⠁⠀⠀⠉⠉⠒⠢⡙⠀⠀⠀⠸⡆⠀⠀⠀⠀⠀⠀+-----------+⠀⠀⠀⠀⠀⠀⠀⠐⠗⠒⠒⠒⢤⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠙⢏⠀⠀⢀⡾⠁⣼⣧⣤⣷⣅⠈⢷⡀⣦⡀⣸⣿⣿⣿⠹⣇⠀⠀⠀⠀⠉⠓
⠀⠀⠀⠁⠀⠀⠀⠀⠙⢆⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡠⠔⠒⠒⠦⠀⠀⠀⠀⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠳⣀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢻⡂⣾⣇⢸⣿⣿⣿⣿⣿⣿⡆⠑⠻⣏⣷⡉⣿⡻⠛⠛
⣀⡤⡴⠶⢦⣤⣄⣄⣀⣀⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣀⣀⣀⣀⠀⠉⠀⠀⠀⠀⢻⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠙⠦⡀⠀⠀⠀⠀⠀⠀⠉⢳⣿⣿⠀⢿⣿⣿⣿⠟⡽⠁⠀⠀⠉⢠⢿⡿⠁
⠉⠀⢠⣔⣉⣁⣀⠈⠑⠢⡈⠉⠛⢄⠁⠈⠀⢉⠝⠋⠉⣉⠭⠝⠻⠯⡉⠛⠳⠶⡒⠤⣼⣧⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠐⢄⠀⠀⠀⠀⠀⠀⠉⠙⢾⣄⠈⠓⠒⠒⠈⠀⠀⠀⢀⣿⡿⠚⠁
⠀⠀⠀⠹⣤⣿⣿⣿⠐⠢⣜⠆⠀⡜⣠⡖⠲⣼⡄⠀⣈⣼⣿⣿⡀⢢⡌⠀⠀⠀⠘⡄⣼⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠑⣄⠀⠀⠀⠀⠀⠀⠘⢿⢴⣆⣀⠀⢀⡤⡄⣠⣟⣹⠛
⠀⠀⠀⠠⣄⠁⠉⠉⣈⠝⠁⢀⠜⣡⠋⠀⠀⠹⡷⡌⢑⠚⠟⠛⠋⠉⣀⡀⠀⠀⢠⠗⡿⠟⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⠰⢄⠀⠀⠀⠀⠀⠈⠀⠈⢛⣾⠻⡗⠟⠻⠄
⠑⠤⣀⣀⣀⡉⡉⢉⣀⣀⣤⡮⠐⡻⠀⠀⠀⠀⢡⣈⠢⣉⡀⠂⠉⠉⢀⣀⣤⢴⡎⠀⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠳⡀
⠉⠉⠉⠉⠉⠁⠉⠉⠀⠀⠀⠀⢀⠇⠀⠀⠀⠀⠸⡆⠈⠉⠉⠉⠉⠉⠉⠀⠀⠉⠀⢠⠇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣇
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡼⠀⠀⠀⠀⠀⠀⢧⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠐⢇⠀⠀⠀⠀⠀⣀⠜⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣸⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢣
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣉⠉⠒⠒⠊⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⣿⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢆
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡴⠁⡀⣄⠀⢠⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣸⣿⣷⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠘⡄
⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⠜⠋⠀⢘⣙⣃⣀⡼⢇⠀⡄⠀⠀⠀⠀⠀⠀⠀⠀⣤⣿⡟⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢳
⠀⠀⠀⠀⠀⠀⠀⠀⢠⡿⠀⢀⣞⣯⣤⣤⣀⡉⠲⡝⣿⡄⠀⠀⠀⠀⠀⠀⢚⣹⣿⠇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸
⠀⠀⠀⠀⠀⠀⠀⢀⣾⠃⣠⣾⣿⣿⣿⣿⣿⣿⡀⢸⡇⣿⠀⠀⡀⢠⢰⡇⢸⣿⡏⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⡇
⢠⠶⣄⠀⠀⠀⠀⢸⡉⠐⡏⠻⣿⣿⣿⣿⣿⣿⡧⡏⠉⠉⡇⠀⢳⠾⣆⣿⣿⣿⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢃
⡟⠀⠼⠀⢠⠀⠀⣸⡇⠄⠱⡀⠙⣿⣿⣿⣿⡿⢘⠇⠀⢰⠛⣶⢛⢲⣿⣿⣿⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸
⡄⡀⡄⣇⢨⠇⢤⠟⠁⢸⡀⢱⠀⠈⠛⠋⠁⠀⢨⠇⠀⣸⡌⠁⢹⠾⣥⡟⠃⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⠄
⢤⣇⣧⠘⡎⠰⡘⠄⢆⠛⡇⠀⠣⣀⣀⣀⣠⠤⠊⢸⣼⢄⣧⣠⣿⡄⢩⡇⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢠⡇
⡄⢉⡷⣄⠹⣄⢳⠀⢸⠀⣩⠱⡀⢠⠀⠀⡃⡆⢀⣸⣯⡈⣿⣿⠁⠱⢸⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢰⠇
⡇⠈⠙⠀⠓⢤⠾⣇⢸⠀⡇⢸⢱⡸⠄⣴⣷⣇⠀⣏⣹⣿⡟⠉⠂⢀⣸⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸⠂
⡇⠀⠀⠀⠀⠀⢹⡿⣼⡘⣿⠀⣿⡀⠜⡇⣸⣿⡆⣸⡟⠛⠃⠀⠀⡼⠘⡄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢸
⠇⠀⠀⠀⠀⠀⡸⠉⠋⠙⠻⣄⢘⣿⡌⣰⢿⣿⠏⠛⢹⡀⠀⠀⠀⡇⠀⢳⡄⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⡇
REDIWM_AI_SLOP_WIDE
            else
                cat <<'REDIWM_AI_SLOP'
       .-""""-.                             .-""""-.
     .'  _  _  '.                         .'  _  _  '.
    /   /o\/o\   \                       /   /o\/o\   \
   |    \_/\_/    |                     |    \_/\_/    |
   |      /\      |                     |      /\      |
   |    .----.    |                     |    .----.    |
    \  /      \  /                       \  /      \  /
     '.\______\/.'                         '.\______\/.'
       '------'                             '------'
     ___/    \_________               _________/    \___
    /                 \__          __/                 \
   /  /|          _______> AI SLOP <_______          |\  \
   \_/ |_________/                         \_________| \_/
REDIWM_AI_SLOP
            fi
            exit 0
            ;;
    esac
done

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

# The curl entry point is standalone, including uninstall: no downloads,
# dependencies, builds, cache replacement, or session restart on this path.
uninstall=no
for arg in "$@"; do
    [ "$arg" != --uninstall ] || uninstall=yes
done
if [ "$uninstall" = yes ]; then
    mode=confirm
    for arg in "$@"; do
        case "$arg" in
            --uninstall) ;;
            --dry-run) [ "$mode" = confirm ] || die "conflicting uninstall options"; mode=dry-run ;;
            --yes) [ "$mode" = confirm ] || die "conflicting uninstall options"; mode=yes ;;
            *) die "usage: install.sh --uninstall [--dry-run | --yes]" ;;
        esac
    done
    command -v python3 >/dev/null 2>&1 || die "python3 is required for uninstall; no packages were installed"
    uninstall_code=$(cat <<'REDIWM_UNINSTALL_PY'
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

PREFIX = "/usr/local"
ANCHOR = PREFIX + "/bin/rediwm"
DM_UNIT = "/usr/lib/systemd/system/rediwm-dm.service"
DM_CONFIGS = {
    "/etc/rediwm/dm.conf", "/etc/pam.d/rediwm-greeter",
    "/etc/pam.d/rediwm-dm", "/etc/pam.d/rediwm-dm-autologin",
}
DM_FILES = DM_CONFIGS | {DM_UNIT, "/usr/lib/sysusers.d/rediwm-dm.conf",
                         "/usr/lib/tmpfiles.d/rediwm-dm.conf"}
CURSORS = {
    "phinger-cursors-dark", "phinger-cursors-dark-left",
    "phinger-cursors-light", "phinger-cursors-light-left",
    "phinger-cursors-neumorph-dark", "phinger-cursors-neumorph-light",
    "phinger-cursors-neumorph-light-left", "phinger-neumorph-dark-left-inverted-hybrid",
}
SOUND_THEMES = {"enterprise-lcars", "glass-marbles", "machined-steel-asmr", "walnut-felt"}
FIXED = DM_FILES | {
    PREFIX + "/share/mime/packages/rediwm-theme.xml",
    PREFIX + "/share/xdg-desktop-portal/rediwm-portals.conf",
    PREFIX + "/share/xdg-desktop-portal-wlr/config",
    "/usr/share/xdg-desktop-portal/portals/rediwm.portal",
    "/usr/share/polkit-1/actions/org.rediwm.accounts.policy",
    "/usr/share/polkit-1/actions/org.rediwm.firewall.policy",
    "/usr/share/wayland-sessions/rediwm-release-safe.desktop",
    "/usr/share/wayland-sessions/rediwm-clint-experimental.desktop",
}
LIMIT = 16 * 1024 * 1024
# Official v0.4.3 and v0.4.4 use the same installer (Git blob 6c13d686).
# Retain earlier trusted digests and include this checkout's exact root
# installer. A legacy
# user-owned cache must never be able to run arbitrary shell code, even in
# the unprivileged dry-run. Update this pin with future root installer edits.
INSTALLERS = {
    "0239f844e1d8c9293e940c4f26b74331926d00dd5d2fc3e251bb6893e8ea6d7e",
    "6ac39165227cab26c843556fc35a28fefc3f45c04a978e7e75f9fd7d0c575e7e",
    "56deb35574094a2fa6de4c88b1a54745c0b8724b8f6e36d91ea8f628c8c18f09",
    "8d7d824112e9bc83369a48587e54385015a8d1bb2eadfcf7ae5c78a67d0f9cff",
    "b879af07b020306ddeffb54e40bebd9887a50dc82774abb1e7c2b5cebfa7b272",
    "4a57159ea30753856443eb10580f6f0c553af4b559f0d2b78d4d6d810deeae7d",
    "98fbbf655c6bb3d61384e50eb7ab1be3b62da17285bb9e22cd035d0a6d6ab289",
    "6cc3128cc7a8d4dfc60df1f8c65c18f7022593142af04daeb8b6f1c1a3b54427",
    "5855acdc0c7cff1300502a0955dfc26b431af4f1878d1a522efa8387561bab32",
    "3afa404ff82aefd190a08bc51e7b7ada92d383cbeea42e355a72e76480565231",
    "b8fe48aeb30082fc3b11f234349323d24b71f745144eae501190118a2f58c2df",
    "7e222b3e1483abd400ab776e22e1b8b90f8f255559c91e64af11ba6b9231a3ee",
}


def fail(message):
    raise RuntimeError(message)


def allowed(path):
    # Never accept directory entries or path expressions from the cache.
    # No '..', empty components, glob characters or shell metacharacters.
    if not isinstance(path, str) or len(path) > 4096 or not path.startswith("/"):
        return False
    if any(p in ("", ".", "..") or not re.fullmatch(r"[A-Za-z0-9_.+@ (),=-]+", p)
           for p in path[1:].split("/")):
        return False
    if path in FIXED:
        return True
    for pattern in (
        r"/usr/local/bin/rediwm(?:-[a-z0-9-]+)?",
        r"/usr/local/share/applications/rediwm-[a-z0-9-]+\.(?:desktop|list)",
        r"/usr/local/share/icons/hicolor/(?:[0-9]+x[0-9]+|scalable)/apps/redi(?:wm)?-[a-z0-9-]+\.(?:png|svg)",
    ):
        if re.fullmatch(pattern, path):
            return True
    sound_root = PREFIX + "/share/sounds/"
    if path.startswith(sound_root):
        theme, sep, entry = path[len(sound_root):].partition("/")
        return bool(sep and theme in SOUND_THEMES and
                    (entry in ("index.theme", "LICENSE", "README.md") or
                     re.fullmatch(r"stereo/[a-z0-9-]+\.wav", entry)))
    trees = [PREFIX + "/lib/rediwm/", PREFIX + "/share/licenses/rediwm/"]
    trees += [PREFIX + "/share/rediwm/" + d + "/" for d in
              ("wallpapers", "shell-integration", "themes")]
    trees += [PREFIX + "/share/icons/" + d + "/" for d in CURSORS]
    return (any(path.startswith(tree) for tree in trees) or
            re.fullmatch(r"/usr/share/plymouth/themes/rediwm-[a-z0-9-]+/.+", path) is not None)


def signature(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_uid, st.st_gid, st.st_size,
            st.st_mtime_ns, st.st_ctime_ns)


def fingerprint(path):
    before = path.lstat()
    if stat.S_ISLNK(before.st_mode):
        result = ["link", os.readlink(path)]
    elif stat.S_ISREG(before.st_mode):
        h = hashlib.sha256()
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
            if signature(os.fstat(f.fileno())) != signature(before):
                fail("file changed during inspection: " + str(path))
            for part in iter(lambda: f.read(1024 * 1024), b""):
                h.update(part)
        result = ["file", h.hexdigest()]
    else:
        fail("not a regular file or link: " + str(path))
    if signature(path.lstat()) != signature(before):
        fail("file changed during inspection: " + str(path))
    return result


def trusted_path(root, relative, uid=0):
    # All ancestors must be real, trusted directories. No symlink traversal
    # (including merged-/usr aliases), no user-writable parent components.
    current = root
    parts = relative[1:].split("/")
    for part in parts:
        st = current.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid or st.st_mode & 0o022:
            fail("unsafe or writable directory: " + str(current))
        current = current / part
    return current


def existing(root, relative, uid):
    try:
        path = trusted_path(root, relative, uid)
        st = path.lstat()
    except FileNotFoundError:
        return None
    if st.st_uid != uid or (not stat.S_ISLNK(st.st_mode) and st.st_mode & 0o022):
        fail("untrusted installed file: " + relative)
    return path


def check_manifest(entries):
    if not isinstance(entries, dict) or not entries or len(entries) > 50000:
        fail("invalid staged inventory")
    for name, record in entries.items():
        if (not allowed(name) or not isinstance(record, list) or len(record) != 2
                or record[0] not in ("file", "link") or not isinstance(record[1], str)
                or (record[0] == "file" and not re.fullmatch(r"[0-9a-f]{64}", record[1]))
                or (record[0] == "link" and not 0 < len(record[1]) <= 4096)):
            fail("unsafe staged entry: " + str(name))
    if ANCHOR not in entries or entries[ANCHOR][0] != "file":
        fail("missing staged compositor")
    return entries


def inventory(root):
    result = {}
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in list(dirs):
            if (Path(directory) / name).is_symlink():
                dirs.remove(name)
                files.append(name)
        for name in files:
            path = Path(directory) / name
            relative = "/" + str(path.relative_to(root))
            result[relative] = fingerprint(path)
    return check_manifest(result)


def command(argv):
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    return subprocess.run(argv, text=True, capture_output=True, env=env, check=False)


def arch_db_stamp():
    local = trusted_path(Path("/"), "/var/lib/pacman/local/placeholder").parent
    st = local.lstat()
    if (local.parent / "db.lck").exists() or (local.parent / "db.lck").is_symlink():
        fail("a package transaction is running; wait and retry")
    return signature(st)


def owners():
    info = {}
    for line in Path("/etc/os-release").read_text().splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            info[key] = value.strip('"')
    families = set((info.get("ID", "") + " " + info.get("ID_LIKE", "")).split())
    if families & {"arch", "artix", "cachyos"}:
        # One complete read of the local package database, not thousands of
        # separate pacman invocations for the bundled cursor aliases.
        dbpath = command(["/usr/bin/pacman-conf", "DBPath"])
        if dbpath.returncode != 0 or dbpath.stderr or dbpath.stdout.strip().rstrip("/") != "/var/lib/pacman":
            fail("nonstandard pacman database path cannot safely be audited")
        paths = set()
        stamp = None
        def refresh():
            nonlocal stamp
            before = arch_db_stamp()
            if stamp is not None and before != stamp:
                fail("pacman database changed; restart uninstall")
            result = command(["/usr/bin/pacman", "-Qlq"])
            lines = result.stdout.splitlines()
            if result.returncode != 0 or result.stderr or not lines or any(not p.startswith("/") for p in lines):
                fail("cannot read the package ownership database")
            if arch_db_stamp() != before:
                fail("pacman database changed during ownership check")
            stamp = before
            paths.clear()
            paths.update(p.rstrip("/") for p in lines)
        refresh()
        def arch_owned(path):
            if arch_db_stamp() != stamp:
                fail("pacman database changed; restart uninstall")
            return path in paths or (path.startswith("/usr/lib/") and path[4:] in paths)
        arch_owned.refresh = refresh
        return arch_owned
    elif families & {"debian", "ubuntu"}:
        probe = ["/usr/bin/dpkg-query", "-W", "-f=${binary:Package}\n"]
        query = ["/usr/bin/dpkg-query", "-S", "--"]
        missing = "no path found matching pattern"
    elif families & {"fedora", "rhel", "suse", "opensuse", "opensuse-tumbleweed", "opensuse-leap"}:
        probe = ["/usr/bin/rpm", "-qa"]
        query = ["/usr/bin/rpm", "-qf", "--"]
        missing = "is not owned by any package"
    else:
        fail("cannot safely establish package ownership on this distribution")
    db = command(probe)
    if db.returncode != 0 or not db.stdout.strip() or db.stderr:
        fail("cannot read the package ownership database")
    def owned(path):
        paths = [path]
        # dpkg can record /lib rather than /usr/lib on merged-/usr systems.
        if query[0].endswith("dpkg-query") and path.startswith("/usr/lib/"):
            paths.append(path[4:])
        for candidate in paths:
            reply = command(query + [candidate])
            if reply.returncode == 0:
                return True
            if reply.returncode != 1 or missing not in reply.stdout + reply.stderr:
                fail("ambiguous package ownership: " + candidate)
        return False
    return owned


def inactive():
    alias = Path("/etc/systemd/system/display-manager.service")
    if alias.is_symlink() and Path(os.readlink(alias)).name == "rediwm-dm.service":
        fail("rediwm-dm is selected; stop/disable it from a TTY and select your replacement display manager first")
    if Path("/run/systemd/system").is_dir():
        active = command(["/usr/bin/systemctl", "is-active", "rediwm-dm.service"])
        enabled = command(["/usr/bin/systemctl", "is-enabled", "rediwm-dm.service"])
        absent = (enabled.returncode != 0 and "No such file or directory" in enabled.stderr
                  and not enabled.stdout.strip())
        if (active.stdout.strip() not in ("inactive", "failed", "unknown")
                or (enabled.stdout.strip() not in ("disabled", "static", "masked", "not-found") and not absent)):
            fail("rediwm-dm is active, enabled or its state is unknown; stop/disable it from a TTY first")
    running = command(["/usr/bin/pgrep", "-x", "rediwm|rediwm-dm|rediwm-native-d"])
    if running.returncode != 1:
        fail("close RediWM and its display manager before uninstalling; run this from a TTY or another desktop")


def plan(root, entries, owned, uid=0):
    check_manifest(entries)
    anchor = None if owned(ANCHOR) else existing(root, ANCHOR, uid)
    if anchor is None or fingerprint(anchor) != entries[ANCHOR]:
        fail("installed /usr/local/bin/rediwm is missing, package-owned or does not match the exact cache")
    unit = existing(root, DM_UNIT, uid) if DM_UNIT in entries and not owned(DM_UNIT) else None
    dm_proven = unit is not None and fingerprint(unit) == entries[DM_UNIT]
    remove, skip = {}, {}
    for name, record in sorted(entries.items()):
        if owned(name):
            skip[name] = "package-owned"
            continue
        path = existing(root, name, uid)
        if path is None:
            continue
        if name in DM_FILES and not dm_proven:
            skip[name] = "no matching manually installed DM unit"
            continue
        actual = fingerprint(path)
        if actual != record and name not in DM_CONFIGS:
            skip[name] = "differs from cache"
            continue
        if name in DM_CONFIGS and actual[0] != "file":
            skip[name] = "DM config is not a regular file"
            continue
        remove[name] = actual
    return remove, skip


def copy_leaf(src, dst):
    st = src.lstat()
    dst.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if stat.S_ISLNK(st.st_mode):
        dst.symlink_to(os.readlink(src))
        os.lchown(dst, st.st_uid, st.st_gid)
        shutil.copystat(src, dst, follow_symlinks=False)
    elif stat.S_ISREG(st.st_mode):
        # O_EXCL also prevents rollback from overwriting a newly installed file.
        # Keep newly created private config private until its metadata is copied.
        with os.fdopen(os.open(src, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f, \
                os.fdopen(os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "wb") as out:
            shutil.copyfileobj(f, out)
            out.flush()
            os.fchown(out.fileno(), st.st_uid, st.st_gid)
            shutil.copystat(src, dst, follow_symlinks=False)
            os.fsync(out.fileno())
    else:
        fail("refusing special file: " + str(src))


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def apply(root, backup, remove, owned, uid=0, unlink=lambda path: path.unlink(), ready=lambda: None):
    # Backup everyone before unlinking anyone. Keep the recovery tree even
    # after interrupted removal or rollback failure.
    backed = {}
    removed = []
    for name, record in remove.items():
        src = existing(root, name, uid)
        if src is None or owned(name) or fingerprint(src) != record:
            fail("installation changed before backup: " + name)
        dst = backup / name[1:]
        copy_leaf(src, dst)
        if fingerprint(dst) != record or fingerprint(src) != record:
            fail("backup verification failed: " + name)
        # Unlinking one cursor alias changes ctime on its other hardlinks.
        # The rest of the identity and content must still match.
        backed[name] = signature(src.lstat())[:-1]
    with (backup / "inventory.json").open("x") as manifest:
        manifest.write(json.dumps(remove, indent=2) + "\n")
        manifest.flush()
        os.fsync(manifest.fileno())
    for directory, _, _ in os.walk(backup, topdown=False, followlinks=False):
        sync_dir(directory)
    sync_dir(backup.parent)
    ready()
    try:
        # The anchor is last: an interrupted job retains its exact-cache
        # identity for recovery for as long as possible.
        for name in sorted(remove, key=lambda value: value == ANCHOR):
            record = remove[name]
            src = existing(root, name, uid)
            if (src is None or owned(name) or signature(src.lstat())[:-1] != backed[name]
                    or fingerprint(src) != record):
                fail("installation changed before removal: " + name)
            # Record intent first: even a signal just after unlink is reversible.
            removed.append(name)
            unlink(src)
            print("Removed (backed up): " + name, flush=True)
    except BaseException:
        for name in reversed(removed):
            try:
                dst = trusted_path(root, name, uid)
                if dst.exists() or dst.is_symlink():
                    if signature(dst.lstat())[:-1] == backed[name] and fingerprint(dst) == remove[name]:
                        continue  # unlink failed before touching this leaf
                    fail("a replacement appeared at " + name)
                copy_leaf(backup / name[1:], dst)
                print("Restored: " + name, file=sys.stderr)
            except Exception as error:
                print("Restore failed: " + str(error), file=sys.stderr)
        raise


def read_cache():
    requested = os.environ.get("REDIWM_UNINSTALL_CACHE")
    base = Path.home() / ".local/share/rediwm"
    caches = [Path(requested)] if requested else [
        Path(os.environ.get("REDIWM_RELEASE_DIR", str(base / "release"))),
        Path(os.environ.get("REDIWM_SRC_DIR", str(base / "src")))]
    if os.environ.get("REDIWM_INSTALL_PREFIX", PREFIX).rstrip("/") != PREFIX:
        fail("only the legacy /usr/local prefix is supported")
    anchor = existing(Path("/"), ANCHOR, 0)
    if anchor is None:
        fail("no manual /usr/local/bin/rediwm installation")
    actual = fingerprint(anchor)
    choices = []
    for repo in caches:
        release = repo / "zig-out/release-safe"
        if (release / "install-prefix").is_file() and (release / "bin/rediwm").is_file():
            if ((release / "install-prefix").read_text().strip() == PREFIX
                    and fingerprint(release / "bin/rediwm") == actual):
                choices.append((repo.resolve(), release.resolve()))
    if len(set(choices)) != 1:
        fail("no unique matching cached /usr/local build; set REDIWM_UNINSTALL_CACHE to the exact cache directory")
    repo, release = choices[0]
    if not (repo / "scripts/install-session-root.sh").is_file() or not (release / "programs").is_file():
        fail("exact cached installer or program inventory is missing")
    return stage_cache(repo, release)


def validate_cache_tree(path):
    # The trusted staging script copies directories then normalizes modes.
    # A symlink *directory* could redirect that chmod outside DESTDIR.
    # Permit only relative leaf links whose resolved target remains inside
    # this tree (cursor and library aliases); no arbitrary cache traversal.
    root = path.resolve()
    if root != path or not path.is_dir():
        fail("unsafe cached directory: " + str(path))
    for directory, dirs, files in os.walk(path, followlinks=False):
        for name in dirs:
            child = Path(directory) / name
            if child.is_symlink():
                fail("unsafe cached directory link: " + str(child))
        for name in files:
            child = Path(directory) / name
            if child.is_symlink():
                target = Path(os.readlink(child))
                if target.is_absolute() or not child.resolve().is_relative_to(root):
                    fail("unsafe cached file link: " + str(child))
            elif not child.is_file():
                fail("unsafe cached special file: " + str(child))


def stage_cache(repo, release):
    if os.geteuid() == 0:
        fail("never run the cached installer as root")
    if repo.resolve() != repo or release != repo / "zig-out/release-safe" or release.resolve() != release:
        fail("unsafe cached build path")
    if (repo / "scripts").is_symlink() or (repo / "scripts/install-session-root.sh").is_symlink():
        fail("unsafe cached installer path")
    # Hash the exact bytes we will execute, then feed those same bytes to sh.
    # Do not check a mutable file and subsequently execute its pathname.
    with (repo / "scripts/install-session-root.sh").open("rb") as f:
        installer = f.read(256 * 1024 + 1)
    if len(installer) > 256 * 1024 or hashlib.sha256(installer).hexdigest() not in INSTALLERS:
        fail("unknown or modified cached root installer; refusing to execute it")
    validate_cache_tree(release)
    validate_cache_tree(repo / "data")
    with tempfile.TemporaryDirectory(prefix="rediwm-uninstall-stage-") as temp:
        stage = Path(temp)
        env = {"PATH": "/usr/bin:/bin", "HOME": str(Path.home()), "LC_ALL": "C",
               "DESTDIR": str(stage), "REDIWM_PAM_PROFILE":
                   "arch" if Path("/etc/pam.d/system-local-login").is_file() else "debian"}
        # The cache is the login user's data. Never execute it as root.
        subprocess.run(["/bin/sh", "-s", "--", str(repo), str(release), "yes"],
                       input=installer, check=True, env=env)
        return inventory(stage)


def report(remove, skip, entries):
    for name, record in remove.items():
        reason = " (modified DM config; backup retained)" if record != entries[name] else ""
        print("Remove: " + name + reason)
    for name, reason in skip.items():
        print("Keep: " + name + " (" + reason + ")")
    print(f"{len(remove)} files/links to back up and remove, {len(skip)} kept.")


def main():
    root = Path("/")
    if sys.argv[1:] == ["--apply"]:
        if os.geteuid() != 0:
            fail("root required for the apply phase")
        data = sys.stdin.buffer.read(LIMIT + 1)
        if len(data) > LIMIT:
            fail("inventory too large")
        request = json.loads(data)
        entries = check_manifest(request["entries"])
        inactive()
        owned = owners()
        remove, skip = plan(root, entries, owned)
        if remove != request["remove"] or skip != request["skip"]:
            fail("installation changed since confirmation; run dry-run and confirm again")
        parent = trusted_path(root, "/var/lib/backup-placeholder").parent
        st = parent.lstat()
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o022:
            fail("unsafe backup parent")
        backup = Path(tempfile.mkdtemp(prefix="rediwm-uninstall-backup-", dir=parent))
        print("Recovery copy: " + str(backup), flush=True)
        def recheck():
            inactive()
            if hasattr(owned, "refresh"):
                owned.refresh()
        apply(root, backup, remove, owned, ready=recheck)
        print("Removed the confirmed paths. Kept paths are unchanged. Backup: " + str(backup))
        return
    if os.geteuid() == 0:
        fail("run uninstall as the login user, not sudo or root")
    code, mode = sys.argv[1:]
    if mode == "dry-run":
        try:
            inactive()
        except RuntimeError as error:
            print("Apply would refuse: " + str(error), file=sys.stderr)
    else:
        inactive()
    owned = owners()
    if owned(ANCHOR):
        fail("the /usr/local compositor is package-owned; use that package manager instead")
    entries = read_cache()
    remove, skip = plan(root, entries, owned)
    report(remove, skip, entries)
    if mode == "dry-run":
        print("Dry run: nothing removed or backed up.")
        return
    if mode != "yes":
        try:
            with open("/dev/tty", "r+") as tty:
                tty.write("Back up and remove these exact files? Type yes: ")
                tty.flush()
                if tty.readline().strip() != "yes":
                    fail("uninstall cancelled")
        except OSError:
            fail("confirmation requires a TTY, or explicitly pass --yes")
    data = json.dumps({"entries": entries, "remove": remove, "skip": skip}).encode()
    if len(data) > LIMIT:
        fail("inventory too large")
    subprocess.run(["/usr/bin/sudo", "--", "/usr/bin/python3", "-I", "-c", code, "--apply"],
                   input=data, check=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print("uninstall error: " + str(error), file=sys.stderr)
        sys.exit(1)
REDIWM_UNINSTALL_PY
)
    exec python3 -I -c "$uninstall_code" "$uninstall_code" "$mode"
fi
for arg in "$@"; do
    case "$arg" in --dry-run|--yes) die "$arg requires --uninstall" ;; esac
done

# Our own flags are consumed here; everything else goes to install-session.sh.
BUILD=no
PREBUILT_ONLY=no
DEPS_ONLY=no
DM=no
n=$#
while [ "$n" -gt 0 ]; do
    arg=$1; shift; n=$((n - 1))
    case "$arg" in
        --build) BUILD=yes ;;
        --prefix=*) BUILD=yes; set -- "$@" "$arg" ;;
        --prebuilt-only) PREBUILT_ONLY=yes ;;
        # For scripts/release-build.sh: install what a release build needs.
        --build-deps-only) BUILD=yes; DEPS_ONLY=yes ;;
        --dm) DM=yes; set -- "$@" "$arg" ;;
        *) set -- "$@" "$arg" ;;
    esac
done
# Build the working files, including uncommitted edits and new files. Also
# recognize an installer invoked by path from outside the checkout.
is_source_dir() {
    [ -f "$1/build.zig.zon" ] && grep -q '\.name = \.rediwm,' "$1/build.zig.zon" 2>/dev/null
}
LOCAL_SRC_DIR=""
if is_source_dir .; then
    LOCAL_SRC_DIR=$(pwd)
elif [ -f "$0" ]; then
    script_repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
    if is_source_dir "$script_repo"; then
        LOCAL_SRC_DIR=$script_repo
    fi
fi
if [ -n "${REDIWM_INSTALL_PREFIX:-}" ] && [ "$REDIWM_INSTALL_PREFIX" != /usr/local ]; then BUILD=yes; fi
if [ -n "$LOCAL_SRC_DIR" ]; then
    BUILD=yes
fi

# ---------------------------------------------------------------------------
# 1. Distro detection
# ---------------------------------------------------------------------------
[ -r /etc/os-release ] || die "cannot detect distro: /etc/os-release is missing"
. /etc/os-release

# Artix leaves ID_LIKE unset; CachyOS sets it, but is named in case that changes.
case " ${ID:-} ${ID_LIKE:-} " in
    *' arch '*|*' artix '*|*' cachyos '*) FAMILY=arch ;;
    *' fedora '*)              FAMILY=fedora ;;
    *' debian '*|*' ubuntu '*) FAMILY=debian ;;
    *' opensuse'*|*' suse '*)  FAMILY=opensuse ;;
    *' gentoo '*)              FAMILY=gentoo ;;
    *) die "unsupported distro '${PRETTY_NAME:-${ID:-unknown}}' (supported: Arch and derivatives such as Artix and CachyOS, Fedora, openSUSE, Gentoo, Debian, Ubuntu). Install the packages listed in README.md's Requirements section by hand, then run scripts/install-session.sh directly." ;;
esac
log "Detected ${PRETTY_NAME:-$ID} -> $FAMILY"
if [ "$DM" = yes ] && [ ! -d /run/systemd/system ]; then
    log "rediwm-dm is a systemd service and this system doesn't run systemd: it is installed but can't be enabled here"
fi

# Releases are built per distro because the libraries differ in ways one binary
# can't span (libjpeg is libjpeg.so.8 on Arch and Ubuntu, .so.62 on Debian and
# Fedora, with a different struct layout). A derivative uses its parent's.
RELEASE_ID=""
for id in ${ID:-} ${ID_LIKE:-}; do
    case "$id" in
        arch|artix|cachyos) RELEASE_ID=arch; break ;;
        debian|ubuntu|fedora) RELEASE_ID=$id; break ;;
    esac
done

# Installs packages with the distro's package manager. Returns non-zero on
# failure so a caller can fall back; the source build dies on it.
pkg_install() {
    case "$FAMILY" in
        arch)
            # Artix is Arch without systemd: libudev.so.1 comes from its
            # `libudev`, and the name `systemd-libs` is provided only by
            # artix-archlinux-support, which enables the Arch repositories
            # instead of installing the library.
            if [ "${ID:-}" = artix ]; then
                # shellcheck disable=SC2046 # word-split the package list
                set -- $(printf '%s\n' "$@" | sed 's/^systemd-libs$/libudev/')
            fi
            # Install only what is missing and never refresh the sync databases:
            # `-Sy pkg` is a partial upgrade, which breaks exact-version split
            # packages (e.g. a newer pipewire vs installed pipewire-pulse).
            # Upgrading the system is left to the user's `pacman -Syu`.
            missing=$(pacman -T "$@" || true)
            if [ -n "$missing" ]; then
                # shellcheck disable=SC2086 # word-split the package list
                $SUDO pacman -S --needed --noconfirm $missing || {
                    log "pacman could not install: $missing. If the package databases are stale, run 'sudo pacman -Syu' and re-run this script."
                    return 1
                }
            fi
            ;;
        debian)
            $SUDO apt-get update || return 1
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" || return 1
            ;;
        fedora) $SUDO dnf install -y "$@" || return 1 ;;
        opensuse) $SUDO zypper --non-interactive install "$@" || return 1 ;;
        gentoo) $SUDO emerge --ask=n --noreplace "$@" || return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 2. Prebuilt release
# ---------------------------------------------------------------------------
# Downloads, verifies and unpacks this distro's release into $RELEASE_DIR.
# Returns 1 (after saying why) when there is none to use. Written without
# relying on `set -e`, which doesn't apply inside a function used as a condition.
fetch_release() {
    [ -n "$RELEASE_ID" ] || { log "No prebuilt release for $FAMILY"; return 1; }
    [ "$(uname -m)" = x86_64 ] || { log "No prebuilt release for $(uname -m)"; return 1; }
    command -v curl >/dev/null 2>&1 || { log "curl is required to download the release"; return 1; }
    name="rediwm-$RELEASE_ID-$(uname -m).tar.gz"
    dl=$(mktemp -d) || return 1
    trap 'rm -rf -- "$dl"' EXIT HUP INT TERM
    if ! curl -fsSL --retry 3 "$RELEASE_URL/SHA256SUMS" -o "$dl/SHA256SUMS"; then
        log "Could not fetch $RELEASE_URL/SHA256SUMS"
        return 1
    fi
    sum=$(grep -F "  $name" "$dl/SHA256SUMS" | head -n 1)
    [ -n "$sum" ] || { log "The release has no $name"; return 1; }
    log "Downloading $name"
    if ! curl -fSL --retry 3 "$RELEASE_URL/$name" -o "$dl/$name"; then
        log "Could not download $RELEASE_URL/$name"
        return 1
    fi
    # A mismatch is corruption or tampering, not "no release": never fall back
    # silently.
    (cd "$dl" && echo "$sum" | sha256sum -c - >/dev/null 2>&1) \
        || die "checksum mismatch for $name; refusing to install it (use --build to compile instead)"
    mkdir -p "$dl/unpacked" && tar -C "$dl/unpacked" --strip-components=1 -xzf "$dl/$name" || die "could not unpack $name"
    [ -f "$dl/unpacked/DEPENDS" ] && [ -x "$dl/unpacked/zig-out/release-safe/bin/rediwm" ] \
        || die "$name is not a RediWM release"
    mkdir -p "$(dirname "$RELEASE_DIR")"
    rm -rf -- "$RELEASE_DIR"
    mv "$dl/unpacked" "$RELEASE_DIR" || die "could not move the release into $RELEASE_DIR"
    rm -rf -- "$dl"
    trap - EXIT HUP INT TERM
    log "Release $(cat "$RELEASE_DIR/VERSION") for $RELEASE_ID"
}

# Prints what keeps the release's binaries from loading on this system: shared
# libraries that are missing, and symbol versions too new for the installed
# glibc or libstdc++ (the release is built on a recent distro). Its bundled
# libraries resolve through their RUNPATH.
unresolved_libs() {
    for bin in "$RELEASE_DIR"/zig-out/release-safe/bin/*; do
        ldd "$bin" 2>&1 | sed -n "s/^[[:space:]]*\(.*\) => not found.*/\1/p; s/.*: version \`\(.*\)' not found.*/\1/p"
    done | sort -u | tr '\n' ' '
}

if [ "$BUILD" = no ] && fetch_release; then
    log "Installing runtime dependencies (needs sudo)..."
    # shellcheck disable=SC2046 # word-split the package list
    if pkg_install $(grep -v '^#' "$RELEASE_DIR/DEPENDS"); then
        missing=$(unresolved_libs)
        if [ -z "$missing" ]; then
            log "Handing off to the release's install-session.sh"
            exec sh "$RELEASE_DIR/scripts/install-session.sh" --prebuilt "$@"
        fi
        log "The prebuilt release can't load here: $missing"
    else
        log "This system doesn't have the packages the prebuilt release needs"
    fi
    [ "$PREBUILT_ONLY" = no ] || die "the prebuilt release can't be used here (see above); --prebuilt-only forbids building from source"
    log "Falling back to building from source"
fi
[ "$PREBUILT_ONLY" = no ] || [ "$BUILD" = no ] || die "--prebuilt-only conflicts with --build"
[ "$PREBUILT_ONLY" = no ] || die "no prebuilt release could be fetched (see above); --prebuilt-only forbids building from source"

# ---------------------------------------------------------------------------
# 3. Source build: build dependencies
# ---------------------------------------------------------------------------
# Debian and Ubuntu don't package wlroots 0.20 (verified 2026-09-23: Debian 13
# has 0.18, Ubuntu 26.04 has 0.19), so there scripts/build-wlroots.sh builds it,
# plus whichever of its dependencies are too old, into a private prefix. A
# release is always built that way, on every distro, so it carries the exact
# wlroots (and patches) the compositor was tested with. REDIWM_PRIVATE_WLROOTS=1
# does the same for a source build elsewhere.
WLROOTS_PREFIX=""
PRIVATE_WLROOTS=no
if [ "$FAMILY" = debian ] || [ "$DEPS_ONLY" = yes ] || [ "${REDIWM_PRIVATE_WLROOTS:-}" = 1 ]; then
    PRIVATE_WLROOTS=yes
fi

log "Installing dependencies (needs sudo)..."
# Use the FFmpeg provider configured in the RPM repositories.
video_deps_rpm="pkgconfig(libavformat) pkgconfig(libavcodec) pkgconfig(libavutil) \
    pkgconfig(libswscale) pkgconfig(libswresample) libva-devel"
# Match rediwm-portals.conf: wlr provides ScreenCast; gtk handles fallback portals.
case "$FAMILY" in
    arch)
        deps="python vulkan-headers vulkan-icd-loader wayland wayland-protocols pixman libxkbcommon \
            freetype2 harfbuzz fontconfig cargo cairo pango libinput poppler-glib \
            libarchive libwebp giflib libtiff lcms2 libpng libjpeg-turbo gnutls libmicrohttpd qrencode libpulse pipewire pam libcups mesa pkgconf git readline gcc boost libtorrent-rasterbar \
            ffmpeg libva \
            xorg-xwayland xdg-desktop-portal xdg-desktop-portal-wlr xdg-desktop-portal-gtk"
        if [ "$PRIVATE_WLROOTS" = no ]; then
            deps="wlroots0.20 $deps"
        else
            # What scripts/build-wlroots.sh needs: wlroots's backends, bundling
            # wayland/libdrm/xkbcommon/pixman/libdisplay-info only if the
            # system's are too old. Not the system wlroots: the build must use
            # the private one.
            deps="$deps base-devel meson ninja glslang patchelf libdrm libglvnd \
                seatd hwdata libxcb xcb-util-wm xcb-util-renderutil xcb-util-errors \
                curl"
        fi
        ;;
    debian)
        # Ubuntu 24.04's unversioned Cargo predates the v4 lock file.
        rust_deps="cargo rustc"
        if [ "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}" = noble ]; then
            rust_deps="cargo-1.85 rustc-1.85"
            export PATH="/usr/lib/rust-1.85/bin:$PATH"
        fi
        deps="python3 libvulkan-dev glslang-tools build-essential meson ninja-build pkg-config git curl ca-certificates xz-utils \
            bison libexpat1-dev libffi-dev hwdata patchelf \
            libwayland-dev wayland-protocols libdrm-dev libxkbcommon-dev xkb-data libpixman-1-dev \
            libdisplay-info-dev libegl-dev libgles-dev libgbm-dev libinput-dev libseat-dev libudev-dev liblcms2-dev \
            libxcb1-dev libxcb-composite0-dev libxcb-ewmh-dev libxcb-icccm4-dev libxcb-render0-dev \
            libxcb-res0-dev libxcb-xfixes0-dev libxcb-dri3-dev libxcb-present-dev \
            libxcb-render-util0-dev libxcb-shm0-dev libxcb-xinput-dev xwayland \
            libfreetype-dev libharfbuzz-dev libfontconfig-dev $rust_deps libcairo2-dev libpango1.0-dev \
            libglib2.0-dev libarchive-dev libwebp-dev libgif-dev libtiff-dev libpng-dev libjpeg-dev libpulse-dev libpipewire-0.3-dev libpam0g-dev libaudit-dev libcups2-dev libgnutls28-dev libmicrohttpd-dev libqrencode-dev libavahi-client-dev libpoppler-glib-dev libreadline-dev libtorrent-rasterbar-dev \
            libavformat-dev libavcodec-dev libavutil-dev libswscale-dev libswresample-dev libva-dev \
            xdg-desktop-portal xdg-desktop-portal-wlr xdg-desktop-portal-gtk"
        ;;
    fedora)
        deps="python3 vulkan-loader-devel vulkan-headers wayland-devel wayland-protocols-devel pixman-devel libxkbcommon-devel \
            freetype-devel harfbuzz-devel fontconfig-devel cargo rust cairo-devel pango-devel libinput-devel \
            libarchive-devel libwebp-devel giflib-devel libtiff-devel lcms2-devel libpng-devel libjpeg-turbo-devel pulseaudio-libs-devel pipewire-devel pam-devel cups-devel poppler-glib-devel \
            mesa-libEGL-devel mesa-libGLES-devel glibc-devel readline-devel gcc-c++ \
            pkgconf-pkg-config git rb_libtorrent-devel pkgconfig(gnutls) pkgconfig(libmicrohttpd) pkgconfig(libqrencode) $video_deps_rpm \
            xorg-x11-server-Xwayland \
            xdg-desktop-portal xdg-desktop-portal-wlr xdg-desktop-portal-gtk"
        if [ "$PRIVATE_WLROOTS" = no ]; then
            deps="wlroots-devel $deps"
        else
            deps="$deps gcc meson ninja-build glslang patchelf patch binutils curl \
                libdrm-devel mesa-libgbm-devel libseat-devel systemd-devel hwdata-devel \
                libxcb-devel xcb-util-wm-devel xcb-util-renderutil-devel xcb-util-errors-devel \
                expat-devel libffi-devel xorg-x11-server-Xwayland-devel"
        fi
        ;;
    opensuse)
        deps="python3 vulkan-devel wlroots-devel wayland-devel wayland-protocols-devel libpixman-1-0-devel libxkbcommon-devel \
            freetype2-devel harfbuzz-devel fontconfig-devel cargo rust cairo-devel pango-devel libinput-devel \
            libarchive-devel libwebp-devel giflib-devel libtiff-devel liblcms2-devel libpng16-devel libjpeg8-devel libpulse-devel pipewire-devel pam-devel cups-devel libpoppler-glib-devel \
            Mesa-libEGL-devel Mesa-libGLESv2-devel glibc-devel readline-devel gcc-c++ \
            pkg-config git libtorrent-rasterbar-devel pkgconfig(gnutls) pkgconfig(libmicrohttpd) pkgconfig(libqrencode) $video_deps_rpm \
            xwayland \
            xdg-desktop-portal xdg-desktop-portal-wlr xdg-desktop-portal-gtk"
        ;;
    gentoo)
        deps="dev-lang/python media-libs/vulkan-loader dev-util/vulkan-headers gui-libs/wlroots dev-libs/wayland dev-libs/wayland-protocols x11-libs/pixman x11-libs/libxkbcommon \
            media-libs/freetype media-libs/harfbuzz media-libs/fontconfig dev-lang/rust x11-libs/cairo x11-libs/pango dev-libs/libinput \
            app-arch/libarchive media-libs/libwebp media-libs/giflib media-libs/tiff media-libs/lcms media-libs/libpng media-libs/libjpeg-turbo media-libs/libpulse media-video/pipewire sys-libs/pam net-print/cups \
            media-libs/mesa sys-libs/readline net-libs/gnutls net-libs/libmicrohttpd media-gfx/qrencode net-libs/libtorrent-rasterbar sys-devel/gcc \
            virtual/pkgconfig dev-vcs/git media-video/ffmpeg media-libs/libva \
            x11-base/xwayland \
            sys-apps/xdg-desktop-portal gui-libs/xdg-desktop-portal-wlr sys-apps/xdg-desktop-portal-gtk"
        ;;
esac
case "$FAMILY" in
    gentoo) deps="$deps sys-fs/squashfs-tools" ;;
    opensuse) deps="$deps squashfs" ;;
    *) deps="$deps squashfs-tools" ;;
esac
if [ "$PRIVATE_WLROOTS" = yes ] && [ "$FAMILY" != arch ] && [ "$FAMILY" != debian ] && [ "$FAMILY" != fedora ]; then
    die "building the private wlroots isn't supported on $FAMILY yet; unset REDIWM_PRIVATE_WLROOTS to use the system wlroots 0.20"
fi
# shellcheck disable=SC2086 # word-split the package list
pkg_install $deps || die "could not install the build dependencies"
[ "$DEPS_ONLY" = no ] || exit 0

# ---------------------------------------------------------------------------
# 4. Get the source
# ---------------------------------------------------------------------------
default_ref() {
    ref=$(git ls-remote --symref "$REPO_URL" HEAD | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD$|\1|p')
    [ -n "$ref" ] || die "could not find the default branch of $REPO_URL; set REDIWM_REF"
    echo "$ref"
}

if [ -n "$LOCAL_SRC_DIR" ]; then
    SRC_DIR=$LOCAL_SRC_DIR
    log "Building working files at $SRC_DIR (including local changes)"
elif is_source_dir "$SRC_DIR"; then
    log "Building working files at $SRC_DIR (including local changes; update this source manually if needed)"
elif [ -e "$SRC_DIR" ]; then
    die "$SRC_DIR exists but isn't a RediWM source directory; move it aside or set REDIWM_SRC_DIR and re-run"
else
    [ -n "$REPO_REF" ] || REPO_REF=$(default_ref)
    log "Cloning $REPO_URL ($REPO_REF) into $SRC_DIR"
    mkdir -p "$(dirname "$SRC_DIR")"
    git clone --branch "$REPO_REF" --depth 1 "$REPO_URL" "$SRC_DIR"
fi

if [ "$PRIVATE_WLROOTS" = yes ]; then
    WLROOTS_PREFIX="${REDIWM_WLROOTS_PREFIX:-$HOME/.local/share/rediwm/wlroots}"
    log "Building wlroots 0.20 into $WLROOTS_PREFIX"
    sh "$SRC_DIR/scripts/build-wlroots.sh" "$WLROOTS_PREFIX"
fi

# ---------------------------------------------------------------------------
# 5. Pinned Zig toolchain
# ---------------------------------------------------------------------------
ZIG_BIN=$(sh "$SRC_DIR/scripts/zig-bootstrap.sh")

# ---------------------------------------------------------------------------
# 6. Build + install via the project's own script
# ---------------------------------------------------------------------------
export PATH="$(dirname "$ZIG_BIN"):$PATH"
export REDIWM_WLROOTS_PREFIX="$WLROOTS_PREFIX"
cd "$SRC_DIR"
log "Handing off to scripts/install-session.sh"
exec sh scripts/install-session.sh "$@"
