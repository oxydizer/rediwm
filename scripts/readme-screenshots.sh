#!/usr/bin/env bash
# Capture the README screenshots (docs/screenshots/*.png) with rediwm-msg.
#
# Run it against a dedicated session: it opens, arranges and closes windows
# and moves the pointer. Use a nested session at REDIWM_SCALE=1 sized to the
# shot (1920x1080 is a good default) or a spare account on real hardware.
# The session's config needs `[ipc] automation = true` (screenshots and
# synthetic input). Look changes are session-only; the script reloads the
# config when it is done.
#
# Before running, set up what IPC cannot: a wallpaper you like, two or three
# sticky notes on the desktop, a mounted USB drive (for the desktop shot),
# and pinned apps in Start.
#
#   REDIWM_SOCKET=... ./scripts/readme-screenshots.sh            # every shot
#   REDIWM_SOCKET=... ./scripts/readme-screenshots.sh tabs media # retakes
#
# Optional: SHOT_DIR (a folder Files opens, default $HOME), SHOT_FILE (a text
# or source file for the Editor), SHOT_IMAGE (an image for the viewer),
# SHOT_TRACK (an audio file for the media shot), OUT (default
# docs/screenshots).
#
# Shots: hero start-menu launcher tabs window-grid media desktop files
#        settings editor clock system-monitor viewer theme-editor themes
set -euo pipefail

if [[ -z "${REDIWM_SOCKET:-}" && -z "${SHOT_ALLOW_ANY_SESSION:-}" ]]; then
  echo "Set REDIWM_SOCKET to the screenshot session's socket." >&2
  echo "(SHOT_ALLOW_ANY_SESSION=1 drives whichever session rediwm-msg finds.)" >&2
  exit 2
fi
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

OUT=$(realpath -m "${OUT:-docs/screenshots}")
mkdir -p "$OUT"
SHOT_DIR=${SHOT_DIR:-$HOME}

# --- IPC helpers -------------------------------------------------------------
q()   { rediwm-msg --json "$@"; }
act() { rediwm-msg --json --raw "{\"version\":1,\"command\":\"$1\",\"params\":${2:-{\}}}" >/dev/null; }
ok()  { jq '(.Ok // .) | if type=="object" and (keys|length)==1 and (keys[0]|test("^[A-Z]")) then .[keys[0]] else . end'; }
settle() { sleep "${1:-0.8}"; }   # let animations and projection finish

wait_cond() {
  rediwm-msg -t $(( ${2:-8000} + 2000 )) --json --raw \
    "{\"version\":1,\"command\":\"wait_for\",\"params\":{\"condition\":$1,\"timeout_ms\":${2:-8000}}}" >/dev/null || true
}
win_id() { q windows | ok | jq -r --arg a "$1" 'map(select(.app_id==$a)) | last | .id // empty'; }
shell()  { q shell-state | ok; }
center() { jq -r '"\(.x + (.width/2|floor)) \(.y + (.height/2|floor))"'; }
move()   { act move_cursor "{\"x\":$1,\"y\":$2}"; }
key()    { act key_press "{\"key\":\"$1\"}"; }

launch() {   # launch <app-id> [args...]: prints the window id
  local app=$1; shift
  if [[ $# -gt 0 ]]; then
    act spawn "$(jq -n --arg a "$app" '$ARGS.positional as $p | {argv: ([$a] + $p)}' --args "$@")"
  else
    act launch_app "{\"desktop_id\":\"$app.desktop\"}"
  fi
  wait_cond "{\"window_mapped\":{\"app_id\":\"$app\"}}"
  local id; id=$(win_id "$app")
  wait_cond "{\"window_geometry_settled\":{\"id\":${id:-0}}}" 3000
  echo "$id"
}
ensure() {   # ensure <app-id> [args...]: reuse an open window or launch one
  local id; id=$(win_id "$1"); [[ -n $id ]] && echo "$id" || launch "$@"
}
place() {    # place <id> x y w h
  act set_window_size "{\"id\":$1,\"width\":$4,\"height\":$5}"
  act move_window_to "{\"id\":$1,\"x\":$2,\"y\":$3}"
  wait_cond "{\"window_geometry_settled\":{\"id\":$1}}" 3000
}
close_all() {
  local id
  for id in $(q windows | ok | jq -r '.[] | select(.app_id|test("^rediwm-")) | .id'); do
    act close_window "{\"id\":$id}"
  done
  settle 0.6
}
output_size() { q outputs | ok | jq -r '(.[0].logical_width // .[0].width) as $w | (.[0].logical_height // .[0].height) as $h | "\($w) \($h)"'; }

shot() {     # shot <name> [window-id]
  local path="$OUT/$1.png"
  if [[ -n "${2:-}" ]]; then
    act screenshot "{\"window_id\":$2,\"path\":\"$path\"}"
  else
    act screenshot "{\"path\":\"$path\"}"
  fi
  echo "  $path"
}

# A two-window arrangement used by several shots.
arrange() {
  read -r W H < <(output_size)
  FILES=$(ensure rediwm-files "$SHOT_DIR")
  EDITOR=$(ensure rediwm-editor ${SHOT_FILE:+"$SHOT_FILE"})
  place "$FILES"  $((W * 6 / 100)) $((H * 8 / 100)) $((W * 52 / 100)) $((H * 70 / 100))
  place "$EDITOR" $((W * 42 / 100)) $((H * 18 / 100)) $((W * 50 / 100)) $((H * 62 / 100))
}

# --- Shots -------------------------------------------------------------------
shot_hero() {      # tab group + Start projected over it
  arrange
  TERM_ID=$(ensure rediwm-terminal)
  act tab_group_join "{\"id\":$TERM_ID,\"into\":$EDITOR}"; settle
  act open_start_menu; wait_cond '{"menu_opened":{}}'; settle 1.2
  local xy; xy=$(rediwm-msg --json widget-tree start_menu | ok |
    jq -r '[(.widgets // [])[] | select(.global_box and ((.role // "")|test("tile|button")))][1].global_box // empty | "\(.x + (.width/2|floor)) \(.y + (.height/2|floor))"')
  [[ -n $xy ]] && { move $xy; settle 0.8; }   # one projected tile
  shot hero
  key escape; settle
  act tab_group_leave "{\"id\":$TERM_ID}"; act close_window "{\"id\":$TERM_ID}"; settle
}

shot_start-menu() {
  arrange
  act open_start_menu; wait_cond '{"menu_opened":{}}'; settle 1.2
  shot start-menu
  key escape; settle
}

shot_launcher() {
  arrange
  rediwm-msg open-launcher >/dev/null; settle
  act type_text '{"text":"term"}'; settle 1.2
  shot launcher
  key escape; settle
}

shot_tabs() {
  read -r W H < <(output_size)
  FILES=$(ensure rediwm-files "$SHOT_DIR")
  EDITOR=$(ensure rediwm-editor ${SHOT_FILE:+"$SHOT_FILE"})
  TERM_ID=$(ensure rediwm-terminal)
  place "$FILES" $((W * 15 / 100)) $((H * 10 / 100)) $((W * 70 / 100)) $((H * 75 / 100))
  act tab_group_join "{\"id\":$EDITOR,\"into\":$FILES}"; settle
  act tab_group_join "{\"id\":$TERM_ID,\"into\":$FILES}"; settle
  rediwm-msg restore "$EDITOR" >/dev/null; settle   # Editor in front, Files and Terminal tabs beside it
  shot tabs
  act tab_group_leave "{\"id\":$TERM_ID}"; act tab_group_leave "{\"id\":$EDITOR}"; settle
}

shot_window-grid() {
  arrange
  local xy; xy=$(q windows | ok | jq -r --argjson i "$EDITOR" '.[] | select(.id==$i) | "\(.x + (.width/2|floor)) \(.y + (.height/2|floor))"')
  move $xy; settle 0.4
  key super+g; settle 1
  move $(awk '{print $1+40, $2-40}' <<<"$xy"); settle 0.8   # hover a cell: its landing preview shows
  shot window-grid
  key escape; settle
}

shot_media() {
  arrange
  if [[ -n "${SHOT_TRACK:-}" ]]; then
    act spawn "$(jq -n --arg f "$SHOT_TRACK" '{argv:["rediwm-player",$f]}')"; settle 2.5
  fi
  local xy; xy=$(shell | jq -r '.taskbars[0].right_items[] | select(.name=="volume" and .visible) | .box' | center | head -1)
  [[ -n $xy ]] || { echo "  no volume item on the taskbar; skipped" >&2; return; }
  move $xy; act click '{}'; settle 1.5
  shot media
  key escape; settle
}

shot_desktop() {   # sticky notes and drives, with the Clock kept on top
  close_all
  read -r W H < <(output_size)
  CLOCK=$(ensure rediwm-clock)
  rediwm-msg set-always-on-top "$CLOCK" on >/dev/null
  place "$CLOCK" $((W * 62 / 100)) $((H * 12 / 100)) $((W * 30 / 100)) $((H * 50 / 100))
  move $((W - 40)) $((H / 2)); settle
  shot desktop
  rediwm-msg set-always-on-top "$CLOCK" off >/dev/null
}

app_shot() {       # app_shot <name> <app-id> [args...]
  local name=$1; shift
  read -r W H < <(output_size)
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
  [[ -n "${SHOT_IMAGE:-}" ]] || { echo "  set SHOT_IMAGE for the viewer shot; skipped" >&2; return; }
  app_shot viewer rediwm-images "$SHOT_IMAGE"
}
shot_settings() {
  act open_appearance
  wait_cond '{"window_mapped":{"app_id":"rediwm-settings"}}'; settle 1
  shot settings "$(win_id rediwm-settings)"
}

shot_themes() {    # themes are switched by hand in Settings → Appearance
  local i=1 theme
  for theme in "Amber Dusk" "Graphite Scarlet" "Arctic Blue" "Classic 95"; do
    read -rp "  Switch to $theme in Settings → Appearance, then press Enter " _
    arrange; act focus_window "{\"id\":$EDITOR}"; settle 1.5
    shot "theme-$i"; i=$((i + 1))
  done
}

# --- Run -----------------------------------------------------------------------
rediwm-msg version >/dev/null || { echo "cannot reach the session; try: rediwm-msg doctor" >&2; exit 1; }
act move_cursor '{"x":10,"y":10}' || { echo "automation is off: set [ipc] automation = true and restart the session" >&2; exit 1; }
act set_dnd '{"enabled":true}'
act set_night_light '{"enabled":false,"persist":false}'

shots=("$@")
[[ ${#shots[@]} -gt 0 ]] || shots=(hero start-menu launcher tabs window-grid media desktop files settings editor clock system-monitor viewer theme-editor themes)
for s in "${shots[@]}"; do echo ">> $s"; "shot_$s"; done

rediwm-msg reload >/dev/null
act set_dnd '{"enabled":false}'
echo "Done. Check the images, then: git add docs/screenshots"
