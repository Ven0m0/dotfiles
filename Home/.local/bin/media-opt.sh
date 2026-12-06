#!/usr/bin/env bash
# media-opt.sh - Optimized Parallel Media Converter
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
# --- end std helpers ---

usage() {
  cat << EOF
media-opt.sh - Parallel Media Optimizer
Usage: ${0##*/} [options] [path...]
Options:
  -j N        Jobs (default: $JOBS)
  -l/-L       Lossless (default) / Lossy
  -q N        Quality 1-100 (default: $QUAL)
  --crf N     Video CRF (default: $VCRF)
  --backup    Enable backups to ~/.cache/media-opt
  --dry-run   Simulate only
EOF
}

# --- Worker functions (exported for xargs) ---
# Write an optimized copy of $1 to $2; $3 is the file extension. Missing tools leave $2 absent/unchanged.
optimize_to() {
  local f="$1" tmp="$2" ext="$3"
  case "${ext,,}" in
    jpg | jpeg)
      cp -a "$f" "$tmp"
      if ((LOSSLESS)); then
        has jpegoptim && jpegoptim -q -s "$tmp"
      else has jpegoptim && jpegoptim -q -m"$QUAL" -s "$tmp"; fi
      ;;
    png)
      cp -a "$f" "$tmp"
      if ((LOSSLESS)); then
        has oxipng && oxipng -q -o4 --strip safe "$tmp"
      else has pngquant && pngquant --force --skip-if-larger --quality "0-$QUAL" --ext .png "$tmp"; fi
      ;;
    webp)
      local w_opts=(-q "$QUAL" -m 6 -mt)
      ((LOSSLESS)) && w_opts+=(-lossless)
      has cwebp && cwebp "${w_opts[@]}" "$f" -o "$tmp"
      ;;
    mp4 | mkv | mov)
      local v_opts=(-c:v "$VCODEC" -crf "$VCRF" -preset 6 -c:a copy)
      [[ $VCODEC == "libsvtav1" ]] && v_opts+=(-svtav1-params "tune=0")
      has ffmpeg && ffmpeg -y -i "$f" "${v_opts[@]}" "$tmp" < /dev/null > /dev/null 2>&1
      ;;
  esac
  return 0
}

optimize_file() {
  local f="$1" ext="${1##*.}" name="${1##*/}" dir=. tmp sz_orig sz_new pct
  [[ -f $f ]] || return 0
  if [[ $f == */* ]]; then
    dir="${f%/*}"
    dir="${dir:-/}"
  fi
  # All tools write to a temp file next to the original; it replaces the original only if smaller
  tmp="${dir}/.${name%.*}.opt.${ext}"
  sz_orig=$(stat -c%s "$f")
  if ((BACKUP)); then
    mkdir -p "${BACKUP_DIR}/${dir}"
    cp -a "$f" "${BACKUP_DIR}/${f}"
  fi
  if ((DRY)); then
    echo "[DRY] Processing $f"
    return 0
  fi
  optimize_to "$f" "$tmp" "$ext" || true
  sz_new=$(stat -c%s "$tmp" 2> /dev/null || echo "$sz_orig")
  if ((sz_new >= sz_orig)); then
    rm -f "$tmp"
    echo "  $f: Skipped (larger/same)"
  else
    # Timestamps come from the original, not from a backup
    ((MTIME)) && touch -r "$f" "$tmp"
    mv -f "$tmp" "$f"
    pct=$((100 - (sz_new * 100 / sz_orig)))
    printf '  %s: -%s%% (%s -> %s)\n' "$f" "$pct" "$(numfmt --to=iec "$sz_orig")" "$(numfmt --to=iec "$sz_new")"
  fi
  return 0
}

optimize_worker() {
  local f
  for f in "$@"; do
    optimize_file "$f"
  done
}

main() {
  shopt -s nullglob globstar
  IFS=$'\n\t'
  export LC_ALL=C
  : "${JOBS:=$(nproc 2> /dev/null || echo 4)}" "${DRY:=0}" "${BACKUP:=0}" "${MTIME:=1}"
  : "${QUAL:=95}" "${VCRF:=28}" "${VCODEC:=libsvtav1}" "${LOSSLESS:=1}"
  BACKUP_DIR="${HOME}/.cache/media-opt/$(date +%Y%m%d_%H%M%S)"

  local paths=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -j | --jobs)
        JOBS="$2"
        shift 2
        ;;
      -l | --lossless)
        LOSSLESS=1
        shift
        ;;
      -L | --lossy)
        LOSSLESS=0
        shift
        ;;
      -q | --quality)
        QUAL="$2"
        shift 2
        ;;
      --crf)
        VCRF="$2"
        shift 2
        ;;
      --backup)
        BACKUP=1
        shift
        ;;
      --dry-run)
        DRY=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        paths+=("$1")
        shift
        ;;
    esac
  done
  export JOBS DRY BACKUP BACKUP_DIR LOSSLESS QUAL VCRF VCODEC MTIME
  export -f optimize_worker optimize_file optimize_to has
  ((BACKUP)) && log "Backups enabled: $BACKUP_DIR"
  local search_paths="${paths[*]:-.}"
  log "Scanning $search_paths (Jobs: $JOBS)..."
  # Find files and pipe to xargs for parallel processing
  # Uses 'fd' if available for speed, falls back to 'find'
  if has fd; then
    fd -t f -0 -e jpg -e jpeg -e png -e webp -e mp4 -e mkv -e mov . "${paths[@]}"
  else
    find "${paths[@]}" -type f ! -name ".*.opt.*" \( -iname "*.jpg" -o -iname "*.png" -o -iname "*.webp" -o -iname "*.mp4" -o -iname "*.mkv" \) -print0
  fi | xargs -0 -P "$JOBS" -n "${BATCH_SIZE:-20}" bash -c 'optimize_worker "$@"' _

  log "Done."
}

main "$@"
