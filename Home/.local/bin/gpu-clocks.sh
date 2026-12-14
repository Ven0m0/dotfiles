#!/usr/bin/env bash
# gpu-clocks.sh - Lock/reset NVIDIA graphics clocks for steadier frame times in games.
# Usage: gpu-clocks.sh lock|reset   (or call via symlinks gpu-clocks-lock / gpu-clocks-reset,
#        which is how Heroic's before/after launch scripts use it: they take no arguments)
# Needs passwordless sudo for the exact commands: see etc/sudoers.d/nvidia-clocks.
# Never fails: a launch hook must not block the game.
set -uo pipefail

MIN=1900 MAX=2100 # keep in sync with etc/sudoers.d/nvidia-clocks

log() { printf '\e[34mINFO: %s\e[0m\n' "$*"; }
warn() { printf '\e[33mWARN: %s\e[0m\n' "$*" >&2; }

mode=${1:-}
if [[ -z ${mode} ]]; then
  case ${0##*/} in
    *-lock) mode=lock ;;
    *-reset) mode=reset ;;
  esac
fi

case ${mode} in
  lock) args=(-lgc "${MIN},${MAX}") ;;
  reset) args=(-rgc) ;;
  *)
    warn "usage: ${0##*/} lock|reset"
    exit 0
    ;;
esac

if sudo -n /usr/bin/nvidia-smi "${args[@]}" &> /dev/null; then
  log "GPU clocks: ${mode}"
else
  warn "GPU clocks ${mode} failed (sudoers rule missing?)"
fi
exit 0
