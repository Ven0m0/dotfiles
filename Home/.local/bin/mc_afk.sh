#!/usr/bin/env bash
# mc_afk - Minecraft AFK helper: auto-fishing and periodic eating via kdotool/ydotool/wtype
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
# shellcheck disable=SC2311 # helpers in $(...) never fail under set -e
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

# Config (tweak if needed)
FISH_CLICK_DOWN_S=0.10
FISH_RECAST_WAIT_S=9.50
FISH_POST_CAST_S=0.50
EAT_INTERVAL_S=60
EAT_PRE_SWAP_S=0.15
EAT_SWAP_TO_FOOD_KEY=6
EAT_SWAP_BACK_KEY=1
EAT_HOLD_S=3.50
STATE_DIR="${XDG_RUNTIME_DIR:-/tmp}/mc_afk"
PID_FISH="$STATE_DIR/fish.pid"
PID_EAT="$STATE_DIR/eat.pid"
click_backend=""
key_backend=""

usage() {
  cat << EOF
Usage: $0 [fish-start|fish-stop|fish-toggle|eat-start|eat-stop|eat-toggle|stop-all|status]
Bind via xbindkeys/sxhkd:
  F7 -> bash -lc '$0 fish-toggle'
  F6 -> bash -lc '$0 eat-toggle'
EOF
  exit 1
}

# Prefer kdotool, then ydotool. Keys fallback to wtype only if a click backend exists.
detect_backends() {
  if has kdotool; then
    click_backend="kdotool"
    key_backend="kdotool"
  elif has ydotool; then
    click_backend="ydotool"
    key_backend="ydotool"
  elif has wtype; then
    key_backend="wtype"
  fi
  [[ -n $click_backend ]] || die "Need kdotool or ydotool for clicks."
  [[ -n $key_backend ]] || die "Need kdotool, ydotool, or wtype for keys."
}

is_running() {
  local p=$1
  [[ -n ${p:-} && -d /proc/$p ]]
}

read_pid() {
  [[ -f $1 ]] && cat "$1" || :
}

key_name() {
  local k=$1
  if [[ $k =~ ^[0-9]$ ]]; then
    printf 'KEY_%s' "$k"
  else
    printf '%s' "$k"
  fi
}

press_key() {
  local kname
  kname=$(key_name "$1")
  case "$key_backend" in
    kdotool) kdotool key --delay 0 --clearmodifiers "$kname" ;;
    ydotool) ydotool key "$kname" ;;
    wtype) wtype -k "$kname" ;;
    *) ;;
  esac
}

click_right_once() {
  case "$click_backend" in
    kdotool) kdotool click 3 ;;
    ydotool) ydotool click 0x111 ;; # BTN_RIGHT
    *) ;;
  esac
}

fish_loop() {
  while :; do
    click_right_once
    sleep "$FISH_CLICK_DOWN_S"
    sleep "$FISH_RECAST_WAIT_S"
    click_right_once
    sleep "$FISH_CLICK_DOWN_S"
    sleep "$FISH_POST_CAST_S"
  done
}

eat_loop() {
  while :; do
    sleep "$EAT_INTERVAL_S"
    sleep "$EAT_PRE_SWAP_S"
    press_key "$EAT_SWAP_TO_FOOD_KEY"
    sleep 0.2
    click_right_once
    sleep "$EAT_HOLD_S"
    sleep 0.2
    press_key "$EAT_SWAP_BACK_KEY"
    sleep 0.2
  done
}

start_fish() {
  local pid
  pid=$(read_pid "$PID_FISH")
  if is_running "$pid"; then
    log "Fishing already running (pid ${pid})."
    return
  fi
  set -m # own process group so stop can kill the loop and its sleep/click children
  (fish_loop) &
  set +m
  echo $! > "$PID_FISH"
  log "Fishing started (pid $!)."
}

stop_fish() {
  local p
  p=$(read_pid "$PID_FISH")
  if is_running "$p"; then
    kill -- "-$p" 2> /dev/null || kill "$p"
    rm -f "$PID_FISH"
    log "Fishing stopped."
  else
    rm -f "$PID_FISH"
    log "Fishing not running."
  fi
}

start_eat() {
  local pid
  pid=$(read_pid "$PID_EAT")
  if is_running "$pid"; then
    log "Eating timer already running (pid ${pid})."
    return
  fi
  set -m
  (eat_loop) &
  set +m
  echo $! > "$PID_EAT"
  log "Eating timer started (pid $!)."
}

stop_eat() {
  local p
  p=$(read_pid "$PID_EAT")
  if is_running "$p"; then
    kill -- "-$p" 2> /dev/null || kill "$p"
    rm -f "$PID_EAT"
    log "Eating timer stopped."
  else
    rm -f "$PID_EAT"
    log "Eating timer not running."
  fi
}

status() {
  local pf pe
  pf=$(read_pid "$PID_FISH")
  pe=$(read_pid "$PID_EAT")
  if is_running "$pf"; then log "Fishing: running (pid $pf)"; else log "Fishing: stopped"; fi
  if is_running "$pe"; then log "Eating: running (pid $pe)"; else log "Eating: stopped"; fi
}

main() {
  shopt -s nullglob globstar
  IFS=$'\n\t'
  export LC_ALL=C
  mkdir -p "$STATE_DIR"
  case "${1:-}" in
    fish-start | fish-toggle | eat-start | eat-toggle) detect_backends ;;
    *) ;;
  esac
  case "${1:-}" in
    fish-start) start_fish ;;
    fish-stop) stop_fish ;;
    fish-toggle)
      if is_running "$(read_pid "$PID_FISH")"; then stop_fish; else start_fish; fi
      ;;
    eat-start) start_eat ;;
    eat-stop) stop_eat ;;
    eat-toggle)
      if is_running "$(read_pid "$PID_EAT")"; then stop_eat; else start_eat; fi
      ;;
    stop-all)
      stop_fish
      stop_eat
      ;;
    status) status ;;
    *) usage ;;
  esac
}

main "$@"
