#!/usr/bin/env bash
# media-toolkit - optimized media manipulation tools
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

usage() {
  cat << EOF
media-toolkit - Media Ops
Usage: ${0##*/} [COMMAND] [ARGS]
Commands:
  cd <iso>              Burn ISO to CD
  usb <iso> <dev>       Flash ISO to USB (alias: iso2sd)
  format <dev> <label>  Format device to ExFAT
  ripdvd [iso]          Rip DVD to ISO
  pngzip [opts] [path]  Optimize PNGs (Parallel)
  towebp [opts] [path]  Convert to WebP (Parallel)
  vid1080/vid4k <file>  Transcode Video
  jpg/png/jpgsmall <img> Image conversion
EOF
  exit 1
}

cmd_cd() {
  has cdrdao || die "missing: cdrdao"
  local iso=$1
  [[ -f $iso ]] || die "No ISO found: $iso"
  log "Burning $iso..."
  sudo cdrdao write --eject --driver generic-mmc-raw "$iso"
}

cmd_usb() {
  has dd || die "missing: dd"
  local iso=$1 dev=$2
  [[ -f $iso && -b $dev ]] || die "Usage: usb <iso> <dev>"
  log "Flashing $iso to $dev..."
  sudo dd if="$iso" of="$dev" bs=4M status=progress oflag=sync
}

cmd_format() {
  has mkfs.exfat || die "missing: mkfs.exfat"
  local dev=$1 label=$2
  [[ -b $dev ]] || die "Invalid device: $dev"
  log "Formatting $dev ($label)..."
  sudo mkfs.exfat -n "$label" "$dev"
}

cmd_ripdvd() {
  has dd || die "missing: dd"
  local iso=${1:-dvd.iso}
  log "Ripping /dev/sr0 to $iso..."
  sudo dd if=/dev/sr0 of="$iso" bs=2048 status=progress
}

cmd_pngzip() {
  has pngquant || die "missing: pngquant"
  local opts=()
  while getopts "gqtr:" opt; do
    case $opt in g) opts+=("--grayscale") ;; q) opts+=("--quiet") ;; r) opts+=("--posterize" "$OPTARG") ;; *) ;; esac
  done
  shift $((OPTIND - 1))
  local path="${1:-.}"
  log "Optimizing PNGs in $path (Jobs: $(nproc))..."
  find -- "$path" -type f -name "*.png" -print0 | xargs -0 -r -P"$(nproc)" -n 16 pngquant "${opts[@]}" --ext .png --force
}

cmd_towebp() {
  has cwebp || die "missing: cwebp"
  local q=80 m=4 opts=()
  while getopts "lq:z:f:" opt; do
    case $opt in l) opts+=("-lossless") ;; q) q=$OPTARG ;; z) m=$OPTARG ;; f) opts+=("-f" "$OPTARG") ;; *) ;; esac
  done
  shift $((OPTIND - 1))
  local path="${1:-.}"
  log "Converting to WebP in $path (Jobs: $(nproc))..."

  local cwebp_options=(-q "$q" -m "$m" "${opts[@]}")

  find -- "$path" -type f \( -iname "*.jpg" -o -iname "*.png" \) -print0 \
    | xargs -0 -r -P"$(nproc)" -n 16 bash -c '
      inner_cwebp_args=()
      while [[ "$1" != "--" ]]; do # Use a separator to distinguish options from files
        inner_cwebp_args+=("$1")
        shift
      done
      shift # Remove the separator "--"
      for file; do
        cwebp "${inner_cwebp_args[@]}" "$file" -o "${file%.*}.webp"
      done
    ' _ "${cwebp_options[@]}" --
}

cmd_vid() {
  has ffmpeg || die "missing: ffmpeg"
  local mode=$1 file=$2 opts
  [[ -f $file ]] || die "No file: $file"
  case $mode in
    1080) opts=(-c:v libx264 -preset medium -crf 23 -c:a copy) ;;
    4k) opts=(-c:v libx265 -preset medium -crf 28 -c:a copy) ;;
    *) die "Unknown mode: $mode" ;;
  esac
  log "Transcoding $file to $mode..."
  ffmpeg -i "$file" "${opts[@]}" "${file%.*}_${mode}.mp4"
}

cmd_img() {
  has convert || die "missing: convert"
  local mode=$1 img=$2 ext=$1
  shift 2
  [[ -f $img ]] || die "No image: $img"
  [[ $mode == jpgsmall ]] && ext=jpg
  local out="${img%.*}.$ext"
  # never overwrite the source
  [[ $out == "$img" ]] && out="${img%.*}_new.$ext"
  case $mode in
    jpg) convert "$img" -quality 85 "$out" ;;
    jpgsmall) convert "$img" -resize 1920x1080 -quality 85 "$out" ;;
    png) convert "$img" "$out" ;;
    *) die "Unknown mode: $mode" ;;
  esac
}

main() {
  shopt -s nullglob globstar
  IFS=$'\n\t'
  export LC_ALL=C
  if [[ -n ${SUDO_USER:-} ]]; then
    HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    export HOME
  fi
  [[ $# -eq 0 ]] && usage
  local cmd=$1
  shift
  case $cmd in
    cd) cmd_cd "$@" ;;
    usb | iso2sd) cmd_usb "$@" ;;
    format) cmd_format "$@" ;;
    ripdvd) cmd_ripdvd "$@" ;;
    pngzip) cmd_pngzip "$@" ;;
    towebp) cmd_towebp "$@" ;;
    vid1080) cmd_vid "1080" "$@" ;;
    vid4k) cmd_vid "4k" "$@" ;;
    jpg | jpgsmall | png) cmd_img "$cmd" "$@" ;;
    *) usage ;;
  esac
}

main "$@"
