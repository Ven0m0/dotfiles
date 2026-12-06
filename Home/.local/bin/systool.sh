#!/usr/bin/env bash
# systool.sh - System Maintenance Utilities
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
warn() { printf '\e[33mWARN:\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

usage() {
  cat << EOF
systool - System Maintenance
Usage: ${0##*/} [COMMAND] [ARGS]

Commands:
  ln2 LINK > TARGET | TARGET < LINK   Smart symlink creation
  swap [SIZE] [PATH]                  Create/enable swap (default: 4G /swapfile)
  symclean [DIR]                      Delete broken symlinks recursively
  usb [DEV] [MOUNT]                   Mount USB device (interactive if no DEV)
  sysz [DIR]                          Show top disk usage in directory
  prsync SRC DST [JOBS]               Parallel rsync with load balancing
EOF
}

# --- Commands ---
cmd_ln2() {
  # Usage: systool ln2 LINK > TARGET  OR  systool ln2 TARGET < LINK
  local link="" target=""
  if [[ "${2:-}" == ">" ]]; then
    link="$1"
    target="$3"
  elif [[ "${2:-}" == "<" ]]; then
    target="$1"
    link="$3"
  else die "Usage: $0 ln2 LINK > TARGET | TARGET < LINK"; fi
  [[ -e "$target" ]] || die "Target '$target' not found"
  mkdir -p "$(dirname "$link")"
  ln -sffn "$target" "$link"
  log "Linked: $link -> $target"
}

cmd_swap() {
  local size="${1:-4G}" path="${2:-/swapfile}"
  [[ -f $path ]] && die "Swap file $path already exists"
  log "Creating ${size} swap at $path..."
  # Try fallocate (fast), failover to dd (compatible)
  if ! sudo fallocate -l "$size" "$path" 2> /dev/null; then
    warn "fallocate failed, using dd..."
    sudo dd if=/dev/zero of="$path" bs=1M count=$((${size%G} * 1024)) status=progress
  fi
  sudo chmod 600 "$path"
  sudo mkswap "$path"
  sudo swapon "$path"
  if ! grep -q "$path" /etc/fstab; then
    echo "$path none swap sw 0 0" | sudo tee -a /etc/fstab
    log "Added to /etc/fstab"
  fi
  log "Success: $(free -h | awk '/Swap/{print $2}') swap active"
}

cmd_symclean() {
  local dir="${1:-.}"
  log "Removing broken symlinks in $dir..."
  find "$dir" -xtype l -print -delete
}

cmd_usb() {
  local dev="${1:-}" mountpoint="${2:-/mnt/usb}"
  if [[ -z $dev ]]; then
    lsblk -o NAME,TRAN,SIZE,FSTYPE,LABEL,MOUNTPOINT | grep 'usb' || warn "No USB devices found"
    read -rp "Enter device (e.g. sdb1): " dev
  fi
  [[ $dev == /dev/* ]] || dev="/dev/$dev"
  [[ -b $dev ]] || die "Invalid device: $dev"
  sudo mkdir -p "$mountpoint"
  sudo mount "$dev" "$mountpoint"
  log "Mounted $dev at $mountpoint"
}

cmd_sysz() {
  local dir="${1:-.}"
  has du || die "Missing dependency: du"
  has sort || die "Missing dependency: sort"
  log "Calculating sizes in $dir (top 20)..."
  du -ah --max-depth=1 "$dir" 2> /dev/null | sort -rh | head -n 20
}

cmd_prsync() {
  local src="${1:-}" dst="${2:-}" jobs="${3:-$(nproc)}"
  [[ -z $src || -z $dst ]] && die "Usage: $0 prsync SRC DST [JOBS]"
  has rsync || die "Missing dependency: rsync"
  has find || die "Missing dependency: find"
  log "Scanning source: $src"
  local tmp i pids=() pid failed=0
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now: tmp is local, gone when the EXIT trap fires
  trap "rm -rf '$tmp'" EXIT
  # 1. List files with sizes and sort descending (LPT algorithm for better packing)
  find "$src" -type f -printf "%s %P\n" | sort -nr > "$tmp/files"
  log "Bin-packing files into $jobs chunks..."
  # 2. Initialize bucket sizes and distribute files (Greedy LPT)
  awk -v jobs="$jobs" -v tmp="$tmp" '
    BEGIN { for (i=0; i<jobs; i++) buckets[i]=0 }
    {
      size = $1
      # Extract filename (handle spaces correctly)
      # find output is "%s %P". First field is size, rest is filename.
      file = substr($0, length($1) + 2)

      # Find the emptiest bucket
      min_idx = 0
      min_val = buckets[0]
      for (i=1; i<jobs; i++) {
        if (buckets[i] < min_val) {
          min_val = buckets[i]
          min_idx = i
        }
      }
      buckets[min_idx] += size
      print file > (tmp "/chunk_" min_idx)
    }' "$tmp/files"

  log "Starting $jobs rsync workers..."
  for ((i = 0; i < jobs; i++)); do
    if [[ -f "$tmp/chunk_$i" ]]; then
      rsync -a --files-from="$tmp/chunk_$i" "$src" "$dst" &
      pids+=("$!")
    fi
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || failed=$((failed + 1))
  done
  ((failed == 0)) || die "$failed rsync worker(s) failed"
  log "Parallel sync complete."
}

main() {
  shopt -s nullglob
  IFS=$'\n\t'
  if (($# == 0)); then
    usage
    exit 1
  fi
  local cmd="$1"
  shift
  case "$cmd" in
    ln2 | swap | symclean | usb | sysz | prsync) "cmd_$cmd" "$@" ;;
    -h | --help)
      usage
      exit 1
      ;;
    *) die "Unknown command: $cmd" ;;
  esac
}

main "$@"
