#!/usr/bin/env bash
# memclean.sh - Reclaim RAM: close idle background daemons, flush caches, compact, reset swap.
#               Also trims SSDs, prunes the pacman cache and cleans temporary files.
#               While a game runs, caches, compaction and swap are left alone (they cause stutter).
# Usage: memclean.sh [-n] [-k] [-c LEVEL] [-s] [-D] [-f] [-h]
# mem_kib and fmt cannot fail, so set -e being off inside $(...) does not matter.
# shellcheck disable=SC2311
set -euo pipefail

has() { command -v -- "$1" &> /dev/null; }
die() {
  printf '\e[31mERROR: %s\e[0m\n' "$*" >&2
  exit 1
}
log() { printf '\e[34mINFO: %s\e[0m\n' "$*"; }
warn() { printf '\e[33mWARN: %s\e[0m\n' "$*" >&2; }

# Idle helpers that are safe to close; most respawn on demand via D-Bus.
# Override with MEMCLEAN_KILL="a b c" or ~/.config/memclean/kill.list (one name per line).
DEFAULT_KILL=(
  DiscoverNotifier            # KDE update notifier
  baloorunner                 # KRunner file search helper
  baloo_file_extractor        # Baloo indexer worker
  kaccess                     # KDE accessibility daemon
  obexd                       # Bluetooth file transfer
  gvfs-mtp-volume-monitor     # MTP phone mounts
  gvfs-afc-volume-monitor     # iOS mounts
  gvfs-gphoto2-volume-monitor # camera mounts
  gvfs-goa-volume-monitor     # GNOME online accounts
  tracker-miner-fs-3          # GNOME indexer
  evolution-calendar-factory
  evolution-addressbook-factory
  evolution-source-registry
  geoclue-2.0/demos/agent
)

DRY=0 KILL_ONLY=0 CACHE_LEVEL=1 SWAP=0 DISK=1 FORCE=0
SUDO=()

usage() {
  cat << 'EOF'
memclean.sh - reclaim memory

  -n        Dry run (show what would happen)
  -k        Only close background daemons (no root needed)
  -c LEVEL  drop_caches level: 0=skip 1=pagecache 2=slab 3=both (default 1)
  -s        Also cycle swap (swapoff/swapon) if it fits in free RAM
  -D        Skip disk cleanup (fstrim, pacman cache, temp files)
  -f        Drop caches, compact and cycle swap even while a game runs
  -h        Help

Kill list: MEMCLEAN_KILL="name ..." or ~/.config/memclean/kill.list
EOF
}

parse_args() {
  local opt
  while getopts ':nkc:sDfh' opt; do
    case "${opt}" in
      n) DRY=1 ;;
      k) KILL_ONLY=1 ;;
      c)
        [[ "${OPTARG}" =~ ^[0-3]$ ]] || die "Invalid cache level: ${OPTARG}"
        CACHE_LEVEL="${OPTARG}"
        ;;
      s) SWAP=1 ;;
      D) DISK=0 ;;
      f) FORCE=1 ;;
      h)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 2
        ;;
    esac
  done
  shift $((OPTIND - 1))
  if (($#)); then
    usage >&2
    exit 2
  fi
}

run() {
  if ((DRY)); then printf '  [dry] %s\n' "$*"; else "$@"; fi
}

# Ask for the sudo password once, before any work starts.
init_sudo() {
  ((EUID != 0)) || return 0
  has sudo || return 0
  # Use sudo only if it needs no password or can prompt (tty). A dry run never prompts.
  if ((DRY)) || sudo -n true 2> /dev/null || { [[ -t 0 ]] && sudo -v; }; then
    SUDO=(sudo)
  fi
}
priv() {
  if ((EUID != 0)) && ((${#SUDO[@]} == 0)); then
    warn "Skipping (needs root): $*"
    return 0
  fi
  run "${SUDO[@]}" "$@"
}
priv_write() { # priv_write VALUE FILE
  if ((DRY)); then
    printf '  [dry] echo %s > %s\n' "$1" "$2"
    return 0
  fi
  if ((EUID == 0)); then
    printf '%s\n' "$1" > "$2"
  elif ((${#SUDO[@]})); then
    printf '%s\n' "$1" | "${SUDO[@]}" tee "$2" > /dev/null
  else
    warn "Skipping (needs root): write $2"
  fi
}

mem_kib() { # mem_kib FIELD -> value in KiB from /proc/meminfo
  local k v _
  while read -r k v _; do
    [[ "${k}" == "$1:" ]] && {
      printf '%s' "${v}"
      return 0
    }
  done < /proc/meminfo
  printf '0'
}

fmt() { printf '%d MiB' "$(($1 / 1024))"; }

report() {
  printf '  %-10s %s\n' "Available:" "$(fmt "$(mem_kib MemAvailable)")" \
    "Free:" "$(fmt "$(mem_kib MemFree)")" \
    "Cached:" "$(fmt "$(mem_kib Cached)")" \
    "Swap used:" "$(fmt "$(($(mem_kib SwapTotal) - $(mem_kib SwapFree)))")"
}

load_kill_list() {
  local cfg="${XDG_CONFIG_HOME:-${HOME}/.config}/memclean/kill.list"
  if [[ -n "${MEMCLEAN_KILL:-}" ]]; then
    read -ra KILL <<< "${MEMCLEAN_KILL}"
  elif [[ -r "${cfg}" ]]; then
    mapfile -t KILL < <(grep -Ev '^[[:space:]]*(#|$)' "${cfg}")
  else
    KILL=("${DEFAULT_KILL[@]}")
  fi
}

# gamemode covers registered games; wineserver and gamescope cover the rest.
game_running() {
  if has gamemoded && [[ "$(gamemoded -s 2> /dev/null)" == *"is active"* ]]; then
    return 0
  fi
  pgrep -x 'wineserver|gamescope|gamescope-wl' > /dev/null
}

kill_background() {
  log "Closing idle background daemons"
  local name regex pids pid freed=0 rss total=0 uid
  uid="$(id -u)"
  ((EUID == 0)) && [[ -n "${SUDO_UID:-}" ]] && uid="${SUDO_UID}"
  for name in "${KILL[@]}"; do
    # Match executable basename (comm is truncated to 15 chars, so use argv[0]).
    regex="$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<< "${name}")"
    mapfile -t pids < <(pgrep -u "${uid}" -f "^(/[^ ]*/)?${regex}( |$)" || true)
    ((${#pids[@]})) || continue
    for pid in "${pids[@]}"; do
      # The process may exit between pgrep and here.
      rss="$(awk '/^VmRSS:/{print $2}' "/proc/${pid}/status" 2> /dev/null)" || rss=0
      total=$((total + ${rss:-0}))
      printf '  %-32s pid %-7s %s\n' "${name}" "${pid}" "$(fmt "${rss:-0}")"
      run kill -TERM "${pid}" 2> /dev/null || true
      freed=$((freed + 1))
    done
  done
  if ((freed)); then
    log "Signalled ${freed} process(es), ~$(fmt "${total}") RSS"
  else
    log "Nothing to close"
  fi
}

flush_caches() {
  ((CACHE_LEVEL)) || return 0
  log "Syncing and dropping caches (level ${CACHE_LEVEL})"
  run sync
  priv_write "${CACHE_LEVEL}" /proc/sys/vm/drop_caches
}

compact() {
  [[ -e /proc/sys/vm/compact_memory ]] || return 0
  log "Compacting memory"
  priv_write 1 /proc/sys/vm/compact_memory
}

# One device at a time: `swapon -a` only reads fstab and would not bring zram back.
cycle_swap() {
  ((SWAP)) || return 0
  local swaps line dev used prio avail opts
  mapfile -t swaps < <(tail -n +2 /proc/swaps)
  for line in "${swaps[@]}"; do
    read -r dev _ _ used prio <<< "${line}"
    if ((used == 0)); then
      log "${dev} is empty, skipping"
      continue
    fi
    avail="$(mem_kib MemAvailable)"
    # Keep 512 MiB headroom.
    if ((used + 524288 > avail)); then
      warn "${dev} ($(fmt "${used}")) does not fit in available RAM ($(fmt "${avail}")), skipping"
      continue
    fi
    # Restore the priority (negative ones are assigned by the kernel) and zram's discard.
    opts=()
    ((prio >= 0)) && opts+=(-p "${prio}")
    [[ "${dev}" == /dev/zram* ]] && opts+=(--discard)
    log "Cycling ${dev} ($(fmt "${used}"))"
    if ! priv swapoff "${dev}"; then
      warn "swapoff ${dev} failed"
      continue
    fi
    priv swapon "${opts[@]}" "${dev}" || warn "${dev} is off, re-enable it: sudo swapon ${opts[*]} ${dev}"
  done
}

clean_disk() {
  ((DISK)) || return 0
  if has fstrim; then
    log "Trimming mounted filesystems"
    priv fstrim -av || warn "fstrim failed"
  fi
  if has paccache; then
    log "Pruning pacman cache (keep 2 installed, 0 uninstalled)"
    priv paccache -rk2 || warn "paccache -rk2 failed"
    priv paccache -ruk0 || warn "paccache -ruk0 failed"
  else
    warn "paccache not found (pacman-contrib), skipping package cache"
  fi
  if has systemd-tmpfiles; then
    log "Cleaning temporary files (tmpfiles.d age rules)"
    priv systemd-tmpfiles --clean || warn "systemd-tmpfiles --clean failed"
    run systemd-tmpfiles --user --clean || warn "systemd-tmpfiles --user --clean failed"
  fi
}

main() {
  local before after gaming=0
  parse_args "$@"
  load_kill_list
  if ((!KILL_ONLY)) && ((!FORCE)) && game_running; then
    gaming=1
    warn "A game is running: skipping cache drop, compaction and swap cycling (-f to override)"
  fi
  if ((!KILL_ONLY)) && ((DISK || !gaming)); then
    init_sudo
  fi
  before="$(mem_kib MemAvailable)"
  log "Before:"
  report
  kill_background
  if ((!KILL_ONLY)); then
    clean_disk
    if ((!gaming)); then
      flush_caches
      compact
      cycle_swap
    fi
  fi
  ((DRY)) || sleep 1
  after="$(mem_kib MemAvailable)"
  log "After:"
  report
  log "MemAvailable delta: $(fmt "$((after - before))")"
}

main "$@"
