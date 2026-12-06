#!/usr/bin/env bash
# cht - cheat.sh TUI
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail
shopt -s nullglob globstar

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

readonly CHT_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/cht_list" CHT_URL="cheat.sh"
HTTP="" FZF="" search=0 insens="" bound="" recur=""

usage() {
  cat << 'EOF'
cht - cheat.sh TUI
USAGE: cht [-sibru] [lang] [topic]
FLAGS: -s(search) -i(insensitive) -b(boundary) -r(recursive) -u(update) -h(help)
EXAMPLES:
  cht               # Interactive
  cht python        # Browse Python
  cht -s bash array # Search
EOF
}
init() {
  local s=${BASH_SOURCE[0]} c
  export LC_ALL=C
  IFS=$'\n\t'
  [[ $s != /* ]] && s=$PWD/$s
  cd -P -- "${s%/*}"
  for c in curl wget2 wget; do has "$c" && HTTP="$c" && break; done
  [[ -z $HTTP ]] && die "curl/wget required"
  for c in sk fzf; do has "$c" && FZF="$c" && break; done
  [[ -z $FZF ]] && die "sk/fzf required"
  return 0
}
get() { case "$HTTP" in curl) curl -fsL "$@" ;; wget*) "$HTTP" -qO- "$@" ;; esac; }
cache() {
  [[ -f $CHT_CACHE && -n "$(find "$CHT_CACHE" -mtime -7 2> /dev/null)" ]] && return
  mkdir -p "${CHT_CACHE%/*}"
  get "${CHT_URL}/:list" > "$CHT_CACHE" || die "Failed to fetch list"
}
browse() {
  local sel q qlist url
  cache
  sel=$("$FZF" --ansi --reverse --cycle --prompt='cht> ' --preview="curl -fsL ${CHT_URL}/{} 2>/dev/null|head -50" --preview-window=right:70% < "$CHT_CACHE") || return 1
  qlist=$(get "${CHT_URL}/${sel}/:list" 2> /dev/null || :)
  if [[ -n $qlist ]]; then
    q=$(printf '%s' "$qlist" | "$FZF" --print-query --ansi --reverse --prompt="cht/${sel}> " --preview="curl -fsL ${CHT_URL}/${sel}/{1} 2>/dev/null||curl -fsL ${CHT_URL}/${sel}/{q} 2>/dev/null" --preview-window=right:70% | tail -1)
  else
    read -rp "Query [${sel}]: " q
  fi
  q="${q// /+}"
  url="${CHT_URL}/${sel}${q:+/${q}}"
  printf '\n-> %s\n\n' "$url"
  get "$url"
}
query() {
  local lang="${1:-}" topic="${2:-}" flags="" url
  [[ -z $lang ]] && die "Language/topic required"
  [[ $search -eq 1 ]] && lang="~${lang}" && topic="~${topic}"
  url="${CHT_URL}/${lang}${topic:+/${topic}}"
  [[ -n $insens ]] && flags+="i"
  [[ -n $bound ]] && flags+="b"
  [[ -n $recur ]] && flags+="r"
  [[ -n $flags ]] && url+="/${flags}"
  get "$url"
}

main() {
  local o
  init
  while getopts "sibruh" o; do
    case "$o" in
      s) search=1 ;;
      i)
        insens=1
        search=1
        ;;
      b)
        bound=1
        search=1
        ;;
      r)
        recur=1
        search=1
        ;;
      u)
        rm -f "$CHT_CACHE"
        cache
        printf 'Cache updated\n'
        exit 0
        ;;
      h | *)
        usage
        exit 0
        ;;
    esac
  done
  shift $((OPTIND - 1))
  [[ $# -eq 0 ]] && browse || query "$@"
}

main "$@"
