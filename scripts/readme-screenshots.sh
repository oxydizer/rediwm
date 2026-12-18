#!/usr/bin/env bash
# Capture the README screenshots (docs/screenshots/*.png) with rediwm-msg.
#
# Run it against a dedicated session: it opens, arranges and closes windows
# and moves the pointer. Use a nested session at REDIWM_SCALE=1 sized to the
# shot (1920x1080 is a good default) or a spare account on real hardware.
# The session's config needs `[ipc] automation = true` (screenshots and
# synthetic input). Use one output at (0,0), scale 1, Classic desktop mode,
# and the default Super+G shortcut. Close open menus before starting.
# Configure the look, notifications and Night Light in that session first.
# The script does not change those settings or reload the configuration.
#
# Before running, set up what IPC cannot: a wallpaper you like, two or three
# sticky notes on the desktop, a mounted USB drive (for the desktop shot),
# and pinned apps in Start.
#
#   REDIWM_SOCKET=... SHOT_IMAGE=... SHOT_TRACK=... ./scripts/readme-screenshots.sh
#   REDIWM_SOCKET=... ./scripts/readme-screenshots.sh tabs settings theme-editor
#
# Optional: SHOT_DIR (a folder Files opens, default $HOME), SHOT_FILE (a text
# or source file for the Editor), OUT (default docs/screenshots).
# SHOT_IMAGE is required for viewer. Media generates a quiet demo track if
# SHOT_TRACK is unset. Use --hide-terminal as the first argument when running
# inside the focused RediWM Terminal of a dedicated nested session.
#
# Shots: hero start-menu launcher tabs window-grid media desktop files
#        settings editor clock system-monitor viewer theme-editor themes
set -Eeuo pipefail
shopt -s inherit_errexit

die() { printf 'Screenshot: %s\n' "$*" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
[[ "${REDIWM_SOCKET:-}" == /* ]] ||
  die "Set REDIWM_SOCKET to the absolute socket path of your dedicated capture session."
export REDIWM_SOCKET
for bin in rediwm-msg jq python3; do
  command -v "$bin" >/dev/null || die "$bin is required."
done

control_terminal=
terminal_hidden=false
hide_terminal=false
if [[ ${1:-} == --hide-terminal ]]; then
  hide_terminal=true
  shift
fi
demo_track=false
shots=("$@")
[[ ${#shots[@]} -gt 0 ]] || shots=(hero start-menu launcher tabs window-grid media desktop files settings editor clock system-monitor viewer theme-editor themes)
for scene in "${shots[@]}"; do
  case "$scene" in
    media)
      if [[ -z "${SHOT_TRACK:-}" ]]; then
        command -v ffmpeg >/dev/null || die "Install ffmpeg or set SHOT_TRACK."
        demo_track=true
      else
        [[ -f "$SHOT_TRACK" && -r "$SHOT_TRACK" ]] || die "media needs a readable SHOT_TRACK."
      fi
      ;;
    viewer) [[ -n "${SHOT_IMAGE:-}" && -f "$SHOT_IMAGE" && -r "$SHOT_IMAGE" ]] || die "viewer needs a readable SHOT_IMAGE." ;;
    themes) [[ -t 0 ]] || die "themes needs a terminal so you can switch themes between shots." ;;
    hero|start-menu|launcher|tabs|window-grid|desktop|files|settings|editor|clock|system-monitor|theme-editor) ;;
    *) die "Unknown shot: $scene." ;;
  esac
done
SHOT_DIR=${SHOT_DIR:-$HOME}
[[ -d "$SHOT_DIR" ]] || die "SHOT_DIR must be a directory."
if [[ -n "${SHOT_FILE:-}" ]]; then
  [[ -f "$SHOT_FILE" && -r "$SHOT_FILE" ]] || die "SHOT_FILE must be readable."
  SHOT_FILE=$(realpath -- "$SHOT_FILE")
fi
SHOT_DIR=$(realpath -- "$SHOT_DIR")
[[ -z "${SHOT_TRACK:-}" ]] || SHOT_TRACK=$(realpath -- "$SHOT_TRACK")
[[ -z "${SHOT_IMAGE:-}" ]] || SHOT_IMAGE=$(realpath -- "$SHOT_IMAGE")

OUT=${OUT:-"$ROOT/docs/screenshots"}
mkdir -p -- "$OUT"
OUT=$(cd -- "$OUT" && pwd -P)
STAGE=$(mktemp -d "$OUT/.readme-shots.XXXXXXXX")
scene=preflight
open_panel=
escape_ui=false
joined_tabs=()
cleanup() {
  if [[ -n "$open_panel" ]]; then
    act close_panel "{\"panel\":\"$open_panel\"}" >/dev/null 2>&1 || :
  fi
  if [[ "$escape_ui" == true ]]; then
    key Escape >/dev/null 2>&1 || :
  fi
  local id
  for id in "${joined_tabs[@]}"; do
    act tab_group_leave "{\"id\":$id}" >/dev/null 2>&1 || :
  done
  if ! show_terminal; then
    printf 'Screenshot: Restore the capture terminal from the taskbar.\n' >&2
  fi
  rm -rf -- "$STAGE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Screenshot: %s failed (line %s): %s\n" "$scene" "$LINENO" "$BASH_COMMAND" >&2' ERR

# --- IPC helpers -------------------------------------------------------------
q()   { rediwm-msg --json "$@"; }
request() {
  local cmd=$1 params=${2-'{}'}
  rediwm-msg -t 20000 --json --raw "$(jq -cn --arg cmd "$cmd" --argjson params "$params" '{version:1,command:$cmd,params:$params}')"
}
act() { request "$@" >/dev/null; }
# Named rediwm-msg JSON queries normally print the payload directly.
# Check the type before looking for an envelope: outputs/windows are arrays.
ok() {
  jq '
    (if type == "object" then (.Ok // .) else . end) |
    if type == "object" then
      if (keys|length) == 1 and (keys[0]|test("^[A-Z]")) then .[keys[0]] else . end
    else . end'
}
settle() { sleep "${1:-0.8}"; }   # let animations and projection finish

wait_cond() {
  act wait_for "$(jq -cn --argjson condition "$1" --argjson ms "${2:-10000}" '{condition:$condition,timeout_ms:$ms}')"
}
win_id() { q windows | ok | jq -r --arg a "$1" --arg keep "$control_terminal" 'map(select(.app_id==$a and (.is_minimized|not) and (.id|tostring)!=$keep)) | if length > 1 then error("multiple visible windows for " + $a) else .[0].id // empty end'; }
pick_terminal() {
  local pair owner pid=$$ parent
  q outputs | ok | jq -e 'map(select(.enabled == true)) | length == 1 and (.[0].name | startswith("WL-"))' >/dev/null ||
    die "--hide-terminal requires the dedicated nested RediWM session."
  pair=$(q windows | ok | jq -er '.[] | select(.is_focused and .app_id == "rediwm-terminal" and (.pid | type == "number")) | "\(.id) \(.pid)"') ||
    die "Run this command from the focused nested RediWM Terminal."
  read -r control_terminal owner <<<"$pair"
  [[ "$control_terminal" =~ ^[0-9]+$ && "$owner" =~ ^[1-9][0-9]*$ ]] || die "Invalid capture terminal identity."
  while (( pid > 1 )); do
    [[ "$pid" == "$owner" ]] && return 0
    parent=$(ps -o ppid= -p "$pid") || break
    read -r pid <<<"$parent"
    [[ "$pid" =~ ^[0-9]+$ ]] || break
  done
  die "The focused terminal did not launch this script. Use its own shell."
}
hide_control_terminal() {
  [[ -n "$control_terminal" ]] || return 0
  terminal_hidden=true
  act minimize_window "{\"id\":$control_terminal}"
  q windows | ok | jq -e --arg id "$control_terminal" 'any(.[]; (.id|tostring)==$id and .is_minimized)' >/dev/null ||
    die "Could not minimize the capture terminal."
}
show_terminal() {
  [[ "$terminal_hidden" == true ]] || return 0
  act restore_window "{\"id\":$control_terminal}" || return 1
  terminal_hidden=false
}
shell()  { q shell-state | ok; }
move()   { act move_cursor "{\"x\":$1,\"y\":$2}"; }
key()    { act key_press "{\"key\":\"$1\"}"; }

launch() {   # launch <app-id> [args...]: prints the window id
  local app=$1; shift
  if [[ "$app" == rediwm-terminal && -n "$control_terminal" && $# -eq 0 ]]; then
    act spawn '{"argv":["rediwm-terminal"]}'
  elif [[ $# -gt 0 ]]; then
    act spawn "$(jq -n --arg a "$app" '$ARGS.positional as $p | {argv: ([$a] + $p)}' --args "$@")"
  else
    act launch_app "{\"desktop_id\":\"$app.desktop\"}"
  fi
  wait_cond "{\"window_mapped\":{\"app_id\":\"$app\"}}"
  local id= attempt
  for ((attempt=0; attempt<100; attempt++)); do
    id=$(win_id "$app")
    [[ -n "$id" ]] && break
    sleep 0.1
  done
  [[ "$id" =~ ^[0-9]+$ ]] || die "No visible $app window after launch."
  wait_cond "{\"window_geometry_settled\":{\"id\":$id}}"
  echo "$id"
}
ensure() {   # ensure <app-id> [args...]: reuse an open window or launch one
  local id; id=$(win_id "$1"); [[ -n $id ]] && echo "$id" || launch "$@"
}
place() {    # place <id> x y w h
  act move_window_to "{\"id\":$1,\"x\":$2,\"y\":$3}"
  act set_window_size "{\"id\":$1,\"width\":$4,\"height\":$5}"
  wait_cond "{\"window_geometry_settled\":{\"id\":$1}}"
}
close_all() {
  local id
  local windows
  windows=$(q windows | ok | jq -r --arg keep "$control_terminal" '.[] | select((.id|tostring)!=$keep and ((.app_id // "")|test("^rediwm-"))) | .id')
  while read -r id; do
    [[ -n "$id" ]] || continue
    act close_window "{\"id\":$id}"
    wait_cond "{\"window_closed\":{\"id\":$id}}"
  done <<<"$windows"
}
output_size() {
  q outputs | ok | jq -er '
    map(select(.enabled == true)) |
    if length == 1 and .[0].x == 0 and .[0].y == 0 and .[0].scale == 1
    then .[0] | "\(.logical_width) \(.logical_height)"
    else error("need exactly one enabled scale-1 output at (0,0)") end'
}
get_output_size() {
  local dimensions
  dimensions=$(output_size)
  read -r W H <<<"$dimensions"
  [[ "$W" =~ ^[1-9][0-9]*$ && "$H" =~ ^[1-9][0-9]*$ ]] || die "Invalid output dimensions."
}

shot() {     # shot <name> [window-id] [logical crop JSON]
  local path="$STAGE/$1.png" params
  params=$(jq -cn --arg path "$path" --arg id "${2:-}" --argjson crop "${3:-null}" '
    {path:$path} + (if $id == "" then {} else {window_id:($id|tonumber)} end)
    + (if $crop == null then {} else {crop:$crop,crop_space:"logical"} end)')
  act screenshot "$params"
  python3 - "$path" <<'PNG'
from pathlib import Path
import struct
import sys
p = Path(sys.argv[1])
with p.open("rb") as f:
    head = f.read(24)
    if len(head) != 24 or head[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" or not all(struct.unpack(">II", head[16:])):
        raise SystemExit(f"Not a PNG with positive dimensions: {p}")
    f.seek(-12, 2)
    if f.read() != b"\x00\x00\x00\x00IEND\xae\x42\x60\x82":
        raise SystemExit(f"Incomplete PNG: {p}")
PNG
  printf '  captured %s.png\n' "$1"
}

# A two-window arrangement used by several shots.
arrange() {
  get_output_size
  FILES=$(ensure rediwm-files "$SHOT_DIR")
  EDITOR=$(ensure rediwm-editor ${SHOT_FILE:+"$SHOT_FILE"})
  place "$FILES"  $((W * 6 / 100)) $((H * 8 / 100)) $((W * 52 / 100)) $((H * 70 / 100))
  place "$EDITOR" $((W * 42 / 100)) $((H * 18 / 100)) $((W * 50 / 100)) $((H * 62 / 100))
}

# --- Shots -------------------------------------------------------------------
join_demo_tab() {
  act tab_group_join "{\"id\":$1,\"into\":$2}"
  joined_tabs+=("$1")
}
focus_demo_editor() {
  # Restore selects a hidden member, but is a no-op on a visible front.
  # Focus works in both cases without toggling fullscreen or maximization.
  act focus_window "{\"id\":$EDITOR}"
  wait_cond "{\"window_focused\":{\"id\":$EDITOR}}"
  wait_cond "{\"window_geometry_settled\":{\"id\":$EDITOR}}"
}
shot_hero() {      # tab group + Start projected over it
  arrange
  TERM_ID=$(ensure rediwm-terminal)
  join_demo_tab "$FILES" "$EDITOR"
  join_demo_tab "$TERM_ID" "$EDITOR"
  focus_demo_editor
  open_panel=start_menu
  act open_start_menu
  wait_cond '{"panel_settled":{"panel":"start_menu"}}'
  shot hero
  act close_panel '{"panel":"start_menu"}'
  wait_cond '"menu_closed"'
  open_panel=
  act tab_group_leave "{\"id\":$FILES}"
  act tab_group_leave "{\"id\":$TERM_ID}"
  joined_tabs=()
  act close_window "{\"id\":$TERM_ID}"
  wait_cond "{\"window_closed\":{\"id\":$TERM_ID}}"
}

shot_start-menu() {
  arrange
  open_panel=start_menu
  act open_start_menu; wait_cond '{"panel_settled":{"panel":"start_menu"}}'
  shot start-menu
  act close_panel '{"panel":"start_menu"}'
  wait_cond '"menu_closed"'
  open_panel=
}

shot_launcher() {
  arrange
  open_panel=start_menu
  act open_launcher
  wait_cond '{"panel_settled":{"panel":"start_menu"}}'
  act type_text '{"text":"term"}'
  local found=false
  for ((i=0; i<40; i++)); do
    if shell | jq -e '.start_menu | .search_text == "term" and .result_count > 0' >/dev/null; then
      found=true
      break
    fi
    sleep 0.1
  done
  [[ "$found" == true ]] || die "Launcher did not show results for term."
  wait_cond '{"panel_settled":{"panel":"start_menu"}}'
  shot launcher
  act close_panel '{"panel":"start_menu"}'
  wait_cond '"menu_closed"'
  open_panel=
}

shot_tabs() {
  get_output_size
  FILES=$(ensure rediwm-files "$SHOT_DIR")
  EDITOR=$(ensure rediwm-editor ${SHOT_FILE:+"$SHOT_FILE"})
  TERM_ID=$(ensure rediwm-terminal)
  place "$FILES" $((W * 15 / 100)) $((H * 10 / 100)) $((W * 70 / 100)) $((H * 75 / 100))
  join_demo_tab "$EDITOR" "$FILES"; settle
  join_demo_tab "$TERM_ID" "$FILES"; settle
  focus_demo_editor
  shot tabs
  act tab_group_leave "{\"id\":$TERM_ID}"; act tab_group_leave "{\"id\":$EDITOR}"
  joined_tabs=()
  settle
}

shot_window-grid() {
  arrange
  act focus_window "{\"id\":$EDITOR}"
  wait_cond "{\"window_focused\":{\"id\":$EDITOR}}"
  local xy x y
  xy=$(q windows | ok | jq -er --argjson i "$EDITOR" '.[] | select(.id==$i) | "\(.x + (.width/2|floor)) \(.y + (.height/2|floor))"')
  read -r x y <<<"$xy"
  escape_ui=true
  PYTHONPATH="$ROOT/tests" python3 - "$EDITOR" "$x" "$y" <<'GRID'
import os
import sys
from ipc_client import IPCClient

win, x, y = map(int, sys.argv[1:])
with IPCClient(os.environ["REDIWM_SOCKET"]).connect() as ipc:
    if ipc.hit_test(x, y).get("window_id") != win:
        raise SystemExit("Window grid: pointer does not target Editor.")
    ipc.move_cursor(x, y)
    if ipc.query("get_input_state").get("pointer_focused_window_id") != win:
        raise SystemExit("Window grid: Editor did not receive pointer focus.")
    ipc.key(125, True)  # KEY_LEFTMETA
    try:
        ipc.key_down_up(34)  # KEY_G
    finally:
        ipc.key(125, False)
    if ipc.query("get_input_state").get("pointer_focused_window_id") is not None:
        raise SystemExit("Window grid did not take pointer focus. Check the Super+G binding.")
GRID
  settle 0.4
  shot window-grid
  key Escape; settle
  escape_ui=false
}

shot_media() {
  arrange
  act spawn "$(jq -cn --arg f "$SHOT_TRACK" '{argv:["rediwm-player",$f]}')"
  escape_ui=true
  act click_widget '{"path":"taskbar/tray/volume"}'
  settle 1.5
  shot media
  key Escape; settle
  escape_ui=false
}

shot_desktop() {   # sticky notes and drives, with Clock on the desktop
  close_all
  get_output_size
  CLOCK=$(ensure rediwm-clock)
  place "$CLOCK" $((W * 62 / 100)) $((H * 12 / 100)) $((W * 30 / 100)) $((H * 50 / 100))
  move $((W - 40)) $((H / 2)); settle
  shot desktop
}

app_shot() {       # app_shot <name> <app-id> [args...]
  local name=$1; shift
  get_output_size
  local id; id=$(ensure "$@")
  place "$id" $((W * 10 / 100)) $((H * 8 / 100)) $((W * 64 / 100)) $((H * 72 / 100))
  act focus_window "{\"id\":$id}"; move $((W - 20)) $((H - 200)); settle 1
  shot "$name" "$id"
}
shot_files()          { app_shot files rediwm-files "$SHOT_DIR"; }
shot_editor()         { app_shot editor rediwm-editor ${SHOT_FILE:+"$SHOT_FILE"}; }
shot_clock()          { app_shot clock rediwm-clock; }
shot_theme-editor()   { app_shot theme-editor rediwm-theme-editor; }
shot_system-monitor() { app_shot system-monitor rediwm-monitor; }
shot_viewer() {
  app_shot viewer rediwm-images "$SHOT_IMAGE"
}
shot_settings() {
  open_panel=control_center
  act open_appearance
  wait_cond '{"panel_settled":{"panel":"control_center"}}'
  local bounds
  bounds=$(shell | jq -ce '.control_center | select(.category == "appearance" and .state == "open" and .is_settled) |
    .box | select(.width > 0 and .height > 0)')
  shot settings "" "$bounds"
  act close_panel '{"panel":"control_center"}'
  wait_cond '"control_center_closed"'
  open_panel=
}

shot_themes() {    # themes are switched by hand in Settings → Appearance
  local i=1 theme
  for theme in "Amber Dusk" "Graphite Scarlet" "Arctic Blue" "Classic 95"; do
    show_terminal
    read -rp "  Switch to $theme in Settings → Appearance, then press Enter " _
    hide_control_terminal
    arrange; act focus_window "{\"id\":$EDITOR}"; settle 1.5
    shot "theme-$i"; i=$((i + 1))
  done
}

# --- Run -----------------------------------------------------------------------
rediwm-msg version >/dev/null || die "Cannot reach the dedicated session."
get_output_size
# Validate that automation is enabled without moving the pointer.
act move_cursor_relative '{"dx":0,"dy":0}' || die "Enable [ipc] automation in the capture session."
if [[ "$demo_track" == true ]]; then
  SHOT_TRACK="$STAGE/rediwm-demo.flac"
  ffmpeg -nostdin -hide_banner -loglevel error -f lavfi \
    -i 'sine=frequency=440:duration=30' -af 'volume=0.08' -c:a flac \
    -metadata title='RediWM Demo' "$SHOT_TRACK"
fi
if [[ "$hide_terminal" == true ]]; then
  pick_terminal
  hide_control_terminal
fi
for scene in "${shots[@]}"; do
  printf '>> %s\n' "$scene"
  "shot_$scene"
done

# Publish only after every scene succeeds. Retakes can replace old images;
# the compositor itself never writes over an existing file.
python3 - "$STAGE" "$OUT" <<'PUBLISH'
from pathlib import Path
import os
import sys

stage, out = map(Path, sys.argv[1:])
images = sorted(stage.glob("*.png"))
if not images:
    raise SystemExit("No screenshots were captured.")
for image in images:
    if (out / image.name).is_dir():
        raise SystemExit(f"Cannot replace a directory: {out / image.name}")
for image in images:
    os.replace(image, out / image.name)
PUBLISH
printf 'Done. Review the screenshots in %s before committing them.\n' "$OUT"
