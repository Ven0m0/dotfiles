#!/usr/bin/env bash
# neko - fetch and display anime images in the terminal (nekos.best, waifu.im)
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

api="" cat="" json_tool="" img_tool="" nsfw=""
jsont="" imgt="" api_base="" json_path="" img_url="" tmp_file=""

usage() {
  cat << 'EOF'
nekofetch - Fetch and display anime images in terminal

USAGE:
  nekofetch [OPTIONS] <category>
  nekofetch --api waifu <tag>[,tag2,...]

OPTIONS:
  -a, --api <name>   API to use: nekos (default), waifu
  -i, --img <tool>   Force image viewer: chafa, viu, cat
  -j, --json <tool>  Force JSON parser: jaq, jq
  --nsfw             Enable NSFW content (waifu.im only)

EXAMPLES:
  nekofetch neko              # Random neko from nekos.best
  nekofetch --api nekos       # List all nekos.best categories
  nekofetch --api waifu       # List all waifu.im tags
  nekofetch -a waifu maid     # Maid images from waifu.im
  nekofetch -a waifu waifu,maid --nsfw

APIS:
  nekos.best  - Anime images/GIFs (neko, kitsune, hug, pat, etc.)
  waifu.im    - Anime waifus with tag filtering (maid, waifu, etc.)
EOF
}

cleanup() { [[ -f ${tmp_file:-} ]] && rm -f "$tmp_file"; }

parse_args() {
  api="${NEKO_API:-nekos}"
  while [[ $# -gt 0 ]]; do
    case $1 in
      -h | --help)
        usage
        exit 0
        ;;
      -a | --api)
        api="${2,,}"
        shift 2
        ;;
      -j | --json)
        json_tool="$2"
        shift 2
        ;;
      -i | --img)
        img_tool="$2"
        shift 2
        ;;
      --nsfw)
        nsfw="true"
        shift
        ;;
      -*) die "Unknown option: $1 (try: nekofetch --help)" ;;
      *)
        cat="$1"
        shift
        ;;
    esac
  done
}

pick_tools() {
  # JSON parser
  if [[ -n $json_tool ]] && has "$json_tool"; then
    jsont="$json_tool"
  elif has jaq; then
    jsont="jaq"
  elif has jq; then
    jsont="jq"
  else
    die "install jaq or jq"
  fi
  # Image renderer
  if [[ -n $img_tool ]] && has "$img_tool"; then
    imgt="$img_tool"
  elif has chafa; then
    imgt="chafa"
  elif has viu; then
    imgt="viu"
  else
    imgt="cat"
  fi
}

select_api() {
  case $api in
    nekos | nekos.best)
      api="nekos"
      api_base="https://nekos.best/api/v2"
      json_path='.results[0].url'
      ;;
    waifu | waifu.im)
      api="waifu"
      api_base="https://api.waifu.im"
      json_path='.images[0].url'
      ;;
    *) die "unknown api '$api' (use: nekos, waifu)" ;;
  esac
}

list_categories() {
  local response
  if [[ $api == nekos ]]; then
    printf 'nekos.best categories:\n\n'
    response="$(curl -fsSL "${api_base}/endpoints")" || die "failed to fetch endpoints" 2
    if has column; then
      printf '%s' "$response" | "$jsont" -r 'to_entries[]|"\(.key)\t\(.value.format)"' | column -t -s $'\t'
    else
      printf '%s' "$response" | "$jsont" -r 'keys[]'
    fi
    printf '\nUsage: nekofetch <category>\n'
  else
    printf 'waifu.im tags:\n\n'
    response="$(curl -fsSL "$api_base/tags")" || die "failed to fetch tags" 2
    printf 'SFW: '
    printf '%s' "$response" | "$jsont" -r '.versatile|join(", ")'
    printf '\nNSFW: '
    printf '%s' "$response" | "$jsont" -r '.nsfw|join(", ")'
    printf '\n\nUsage: nekofetch -a waifu <tag>[,tag2] [--nsfw]\n'
  fi
}

# Sets img_url for $cat on the selected API.
fetch_img_url() {
  local query_str="$cat" response
  local -a hdr=()
  if [[ $api == waifu ]]; then
    local sep='&included_tags=' # quoted below: bash 5.2 treats a bare & in the replacement as the match
    query_str="search?included_tags=${cat//,/"$sep"}&"
    [[ -n $nsfw ]] && query_str+="is_nsfw=true" || query_str+="is_nsfw=false"
    hdr=(-H 'Content-Type: application/json')
  fi
  response="$(curl -fsSL "${hdr[@]}" "$api_base/$query_str")" || die "fetch failed" 3
  img_url="$(printf '%s' "$response" | "$jsont" -r "$json_path")"
  [[ -n $img_url && $img_url != null ]] || die "no image URL in response" 4
}

render_gif() {
  local img_url=$1
  tmp_file="$(mktemp "${TMPDIR:-/tmp}/neko_XXXXXX.gif")" || die "mktemp failed" 5
  curl -fsSL "$img_url" -o "$tmp_file" || die "download failed" 6
  case $imgt in
    chafa) chafa --animate on --duration inf -w 9 "$tmp_file" ;;
    viu) viu -w 80 "$tmp_file" ;;
    *)
      printf 'GIF saved: %s\n' "$tmp_file"
      trap - EXIT
      ;;
  esac
}

render_static() {
  local img_url=$1
  case $imgt in
    chafa) curl -fsSL "$img_url" | chafa -O 6 -w 9 - ;;
    viu) curl -fsSL "$img_url" | viu -w 80 - ;;
    *)
      tmp_file="$(mktemp "${TMPDIR:-/tmp}/neko_XXXXXX")" || die "mktemp failed" 5
      curl -fsSL "$img_url" -o "$tmp_file" || die "download failed" 6
      printf 'Saved: %s\n' "$tmp_file"
      trap - EXIT
      ;;
  esac
}

main() {
  shopt -s nullglob globstar
  IFS=$'\n\t'
  LC_ALL=C
  trap cleanup EXIT
  parse_args "$@"
  pick_tools
  select_api
  if [[ -z $cat ]]; then
    list_categories
    return 0
  fi
  fetch_img_url
  if [[ ${img_url,,} == *.gif ]]; then
    render_gif "$img_url"
  else
    render_static "$img_url"
  fi
}

main "$@"
