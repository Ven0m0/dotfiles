#!/usr/bin/env bash
# pkgui - unified Arch package manager TUI (pacman/paru/yay + fzf/sk)
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail
shopt -s nullglob globstar
IFS=$'\n\t'

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
warn() { printf '\e[33mWARN:\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

readonly Y=$'\e[33m' B=$'\e[34m' C=$'\e[36m' BD=$'\e[1m' D=$'\e[0m'
declare -A _pkgui_cmd_cache _CI _CQ _CL _CLO _CUPD
_CUPD_TIME=0

# Memoized command lookup (exported functions and hot paths call it repeatedly).
_pkgui_has() {
  [[ -n ${_pkgui_cmd_cache[$1]:-} ]] && return "${_pkgui_cmd_cache[$1]}"
  command -v "$1" &> /dev/null && _pkgui_cmd_cache["$1"]=0 || _pkgui_cmd_cache["$1"]=1
  return "${_pkgui_cmd_cache[$1]}"
}

# --- Init ---
_pkgui_detect() {
  local IFS=' ' p f
  for p in ${PARUZ:-paru yay pacman}; do _pkgui_has "$p" && PAC="$p" && break; done
  [[ -z ${PAC:-} ]] && die "No pkg mgr (pacman/paru/yay)"
  for f in ${FINDER:-sk fzf}; do _pkgui_has "$f" && FND="$f" && break; done
  [[ -z ${FND:-} ]] && die "No fuzzy finder (sk/fzf)"
  FZF_THEME="${FZF_THEME:-hl:italic:#FFFF00,hl+:bold:underline:#FF0000,fg:#98A0C5,fg+:bold:#FFFFFF,bg:#13172A,bg+:#0F1222,border:#75A2F7,label:bold:#75A2F7,preview-fg:#C0CAF5,preview-bg:#0F1222,marker:bold:#FF0000,pointer:bold:#FF0000,prompt:bold:#75A2F7,spinner:#FF0000,header:italic:#75A2F7,info:#FFFF00,scrollbar:#75A2F7,separator:#75A2F7,gutter:#13172A}"
}
_pkgui_init() {
  local s=${BASH_SOURCE[0]}
  [[ $s != /* ]] && s=$PWD/$s
  cd -P -- "${s%/*}"
  export LC_ALL=C
  [[ -n ${SUDO_USER:-} ]] && HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  export HOME SHELL="$(command -v bash)"
  # Paths derive from HOME, so they are fixed here rather than at load time.
  readonly CFG="${XDG_CONFIG_HOME:-$HOME/.config}/pkgui" CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/pkgui"
  readonly HIST="${PKGUI_HISTORY:-$CACHE/history}" PKGLIST="${PKGUI_PKGLIST:-$CFG/packagelist}"
  readonly FILE_NATIVE="$CFG/native.txt" FILE_AUR="$CFG/aur.txt"
  mkdir -p "$CFG" "$CACHE" "${HIST%/*}"
  _pkgui_detect
}

_pkgui_ver() { printf '%b%s%b v5.3.0 - Unified Arch Package Manager TUI\n' "$BD" "${0##*/}" "$D"; }
usage() {
  cat << 'EOF'
USAGE:  pkgui [CMD|FLAG] [ARGS]
FLAGS:  -s TERM (search) -S TERM (install) -l (list) -R (remove) -u (update) -i (info) -h (help) -v (version)
CMDS:  
  PACKAGE:   s/S/l/R/A/O/U/u/F/b/a
  SYSTEM:   M/C/m/f/k  
  LISTS:    P/B/T/L/X/I  
  CONFIG:   i/n/h/v
  ORPHAN:   orphan [-l|-a] (list/auto-remove orphaned packages)
FZF:  Tab(select) Ctrl-i(install) Ctrl-r(remove) Ctrl-s(info) Ctrl-p(PKGBUILD) Ctrl-/(layout) ?(help)
EOF
}

_pkgui_fzf() {
  local -a o=(--ansi --cycle --reverse --inline-info --no-scrollbar --color="$FZF_THEME" --history="$HIST")
  [[ $FND == sk ]] && o+=(--no-hscroll)
  while (($#)); do
    case $1 in
      -m)
        o+=(-m)
        shift
        ;;
      -h)
        o+=(--header "$2")
        shift 2
        ;;
      -p)
        o+=(--preview "$2" --preview-window='down:60%:wrap')
        shift 2
        ;;
      -l)
        o+=(--preview-label "$2")
        shift 2
        ;;
      -b)
        o+=(--bind "$2")
        shift 2
        ;;
      *) shift ;;
    esac
  done
  "$FND" "${o[@]}"
}

# --- Info & Cache ---
_pkgui_info() {
  [[ -n ${_CI[$1]:-} ]] && printf '%s\n' "${_CI[$1]}" && return
  local r
  r=$("$PAC" --color=always -Si "$1" 2> /dev/null | grep -v '^ ')
  _CI[$1]=$r
  printf '%s\n' "$r"
}
_pkgui_infoq() {
  [[ -n ${_CQ[$1]:-} ]] && printf '%s\n' "${_CQ[$1]}" && return
  local r
  r=$("$PAC" -Qi --color=always "$1" 2> /dev/null)
  _CQ[$1]=$r
  printf '%s\n' "$r"
}
_pkgui_list() {
  [[ -n ${_CL[$*]:-} ]] && printf '%s\n' "${_CL[$*]}" && return
  local r
  r=$("$PAC" -Ss --quiet "$@" 2> /dev/null || :)
  _CL[$*]=$r
  printf '%s\n' "$r"
}
_pkgui_listq() {
  [[ -n ${_CLO[$*]:-} ]] && printf '%s\n' "${_CLO[$*]}" && return
  local r
  r=$("$PAC" -Qs --quiet "$@" 2> /dev/null || :)
  _CLO[$*]=$r
  printf '%s\n' "$r"
}
_pkgui_prev_pkg() {
  local pkg=$1 mode=${2:-repo}
  if [[ $mode == aur ]]; then
    printf "=== Info ===\n"
    "$PAC" --color=always -Si "$pkg" 2> /dev/null || echo "N/A"
    printf "\n=== PKGBUILD ===\n"
    _pkgui_has curl && curl -fsSL "https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h=$pkg" 2> /dev/null || :
    printf "\n=== Tree ===\n"
    _pkgui_has curl && curl -fsSL "https://aur.archlinux.org/cgit/aur.git/tree/?h=$pkg" 2> /dev/null | sed -n 's|.*href=.*/tree/\([^?'\''"]\{1,\}\)?.*|  - \1|p' | sort -u || :
  else
    _pkgui_info "$pkg"
  fi
}

# --- AUR RPC Search Integration ---
# Batch fetch full info for all search results into the preview cache (avoids N curls in preview).
_pkgui_aur_cache() {
  local raw=$1 cache_dir="$CACHE/aur_rpc" i n
  mkdir -p "$cache_dir"
  local -a names
  mapfile -t names < <(jq -r '.results[].Name' <<< "$raw")

  for ((i = 0; i < ${#names[@]}; i += 50)); do
    local batch=("${names[@]:i:50}")
    local url="https://aur.archlinux.org/rpc/?v=5&type=info"
    for n in "${batch[@]}"; do url+="&arg[]=$n"; done
    local info_raw
    info_raw=$(curl -fsSL "$url" 2> /dev/null)
    [[ -z "$info_raw" ]] && continue

    jq -j '.results[] | .Name, "\u0000",
      ("Name:         " + (.Name // "N/A") + "\n" +
       "Version:      " + (.Version // "N/A") + "\n" +
       "Maintainer:   " + (.Maintainer // "orphan") + "\n" +
       "Votes:        " + (.NumVotes // 0 | tostring) + "\n" +
       "Popularity:   " + (.Popularity // 0.0 | tostring) + "\n" +
       "Out-of-date:  " + (if .OutOfDate then "YES" else "no" end) + "\n" +
       "Description:  " + (.Description // "N/A") + "\n" +
       "URL:          " + (.URL // "N/A") + "\n" +
       "License:      " + (.License // [] | join(", ")) + "\n" +
       "Depends:      " + (.Depends // [] | join(", ")) + "\n" +
       "MakeDeps:     " + (.MakeDepends // [] | join(", ")) + "\n" +
       "OptDeps:      " + (.OptDepends // [] | join(", ")) + "\n"
      ), "\u0000"' <<< "$info_raw" \
      | while IFS= read -r -d '' name && IFS= read -r -d '' content; do
        if [[ "$name" =~ ^[a-zA-Z0-9@._+-]+$ ]] && [[ "$name" != "." ]] && [[ "$name" != ".." ]]; then
          printf '%s' "$content" > "$cache_dir/$name"
        fi
      done
  done
}
_pkgui_aur_render() {
  local raw=$1 count=$2 preview_fn
  preview_fn='
    pkg=$(cut -f1 <<<{})
    cache_dir="$CACHE/aur_rpc"
    mkdir -p "$cache_dir"
    cache_file="$cache_dir/$pkg"
    if [[ -s "$cache_file" ]]; then
      cat "$cache_file"
    else
      out=$(curl -fsSL "https://aur.archlinux.org/rpc/?v=5&type=info&arg[]=$pkg" 2>/dev/null | jq -r ".results[0] | \"Name:         \(.Name // \"N/A\")\nVersion:      \(.Version // \"N/A\")\nMaintainer:   \(.Maintainer // \"orphan\")\nVotes:        \(.NumVotes // 0)\nPopularity:   \(.Popularity // 0.0)\nOut-of-date:  \(if .OutOfDate then \"YES\" else \"no\" end)\nDescription:  \(.Description // \"N/A\")\nURL:          \(.URL // \"N/A\")\nLicense:      \(.License // [] | join(\", \"))\nDepends:      \(.Depends // [] | join(\", \"))\nMakeDeps:     \(.MakeDepends // [] | join(\", \"))\nOptDeps:      \(.OptDepends // [] | join(\", \"))\"")
      if [[ -n "$out" && "$out" != "null" ]]; then
         echo "$out" | tee "$cache_file"
      else
         echo "No info found for $pkg"
      fi
    fi
  '

  export -f _pkgui_fzf
  export FND FZF_THEME HIST PAC CACHE
  local selected
  selected=$(jq -r '.results[] | "\(.Name)\t\(.Version)\t\(.Maintainer//"-")\t\(.Description//"-")"' <<< "$raw" \
    | _pkgui_fzf -m \
      -h $'Ctrl-i: install Ctrl-p:PKGBUILD Ctrl-s:info' \
      -l "[AUR:  $count results]" \
      -p "bash -c '$preview_fn'" \
      -b "ctrl-i:execute($PAC -S {1} </dev/tty >/dev/tty 2>&1)+abort" \
      -b "ctrl-p:execute(curl -fsSL 'https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h={1}' | less)+abort" | cut -f1)

  [[ -z $selected ]] && return 0
  printf '%s\n' "$selected"
}
_pkgui_search_aur_rpc() {
  _pkgui_has curl || die "curl required for AUR search"
  _pkgui_has jq || die "jq required for AUR search"
  local query=${1:-}
  [[ -z $query ]] && {
    read -rp "AUR search term: " query
    [[ -z $query ]] && return 1
  }

  log "Searching AUR for '$query'..."
  local raw count
  raw=$(curl -fsSL "https://aur.archlinux.org/rpc/?v=5&type=search&arg=$query" 2> /dev/null)
  count=$(jq -r '.resultcount' <<< "$raw")
  ((count == 0)) && {
    warn "No results for '$query'"
    return 1
  }
  _pkgui_aur_cache "$raw"
  _pkgui_aur_render "$raw" "$count"
}

# --- Search & Local ---
_pkgui_search() {
  export -f _pkgui_info _pkgui_fzf _pkgui_prev_pkg
  export PAC FND FZF_THEME HIST
  declare -gA _CI
  _pkgui_list "$@" | _pkgui_fzf -m -h $'Ctrl-i: install Ctrl-r:remove Ctrl-s:info Ctrl-p:PKGBUILD' -l '[search]' -p "bash -c '_pkgui_info {}'" -b "ctrl-i:execute($PAC -S {} </dev/tty >/dev/tty 2>&1)+abort" -b "ctrl-r:execute($PAC -Rns {} </dev/tty >/dev/tty 2>&1)+abort"
}
_pkgui_local() {
  export -f _pkgui_infoq _pkgui_fzf
  export PAC FND FZF_THEME HIST
  declare -gA _CQ
  _pkgui_listq "$@" | _pkgui_fzf -m -h $'Ctrl-r:remove Ctrl-s:info' -l '[local]' -p "bash -c '_pkgui_infoq {}'" -b "ctrl-r:execute($PAC -Rns {} </dev/tty >/dev/tty 2>&1)+abort"
}
_pkgui_browse_aur() {
  export -f _pkgui_prev_pkg _pkgui_fzf
  export PAC FND FZF_THEME HIST
  log "Loading AUR..."
  "$PAC" -Slq 2> /dev/null | _pkgui_fzf -m -h $'Ctrl-i:install Ctrl-p: PKGBUILD' -l '[AUR]' -p "bash -c '_pkgui_prev_pkg {} aur'" -b "ctrl-i:execute($PAC -S {} </dev/tty >/dev/tty 2>&1)+abort" -b "ctrl-p:execute(curl -fsSL 'https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h={}' | less)+abort"
}

# --- Orphan Management ---
_pkgui_orphans() {
  local mode="${1:-interactive}"
  local -a orphans
  mapfile -t orphans < <("$PAC" -Qdttq 2> /dev/null)
  local count=${#orphans[@]}

  if ((count == 0)); then
    log "No orphaned packages found!"
    return 0
  fi

  case $mode in
    list)
      printf '%bFound %d orphaned packages:%b\n\n' "$Y" "$count" "$D"
      local -a data
      if _pkgui_has expac; then
        mapfile -t data < <(expac -Q -H '%n\t%m\t%d' "${orphans[@]}" 2> /dev/null)
      else
        mapfile -t data < <("$PAC" -Qi "${orphans[@]}" 2> /dev/null | awk -v RS= -v FS='\n' '{n="";s="";d="";for(i=1;i<=NF;i++){if($i~/^Name/){sub(/^Name +: +/,"",$i);n=$i}else if($i~/^Installed Size/){sub(/^Installed Size +: +/,"",$i);s=$i}else if($i~/^Description/){sub(/^Description +: +/,"",$i);d=$i}}if(n)printf "%s\t%s\t%s\n",n,s,d}')
      fi

      printf '%s\n' "${data[@]}" | while IFS=$'\t' read -r pkg size desc; do
        printf '%b▸ %s%b\n  Size: %s\n  %s\n\n' "$B" "$pkg" "$D" "$size" "$desc"
      done
      ;;
    auto)
      log "Auto-removing $count orphans..."
      [[ $PAC == pacman ]] && sudo pacman -Rns --noconfirm --nosave "${orphans[@]}" || "$PAC" -Rns --noconfirm --nosave "${orphans[@]}"
      log "Complete!"
      ;;
    interactive)
      export -f _pkgui_infoq _pkgui_fzf
      export PAC FND FZF_THEME HIST
      declare -gA _CQ
      printf '%s\n' "${orphans[@]}" | _pkgui_fzf -m -h $'Ctrl-r:remove Enter: remove' -l "[orphan:  $count]" -p "bash -c '_pkgui_infoq {}'" -b "ctrl-r:execute($PAC -Rns {} </dev/tty >/dev/tty 2>&1)+abort" -b "enter:execute($PAC -Rns {} </dev/tty >/dev/tty 2>&1)+abort"
      ;;
  esac
}

_pkgui_opt_deps() {
  export -f _pkgui_infoq _pkgui_fzf
  export PAC FND FZF_THEME HIST
  declare -gA _CQ
  "$PAC" -Qttdq 2> /dev/null | _pkgui_fzf -m -h 'Select optional deps' -l '[optional]' -p "bash -c '_pkgui_infoq {}'"
}

# --- Install/Remove ---
_pkgui_inst() {
  local -a p
  mapfile -t p
  ((${#p[@]} == 0)) && return
  [[ $PAC == pacman ]] && sudo pacman -S "${p[@]}" || "$PAC" -S "${p[@]}"
}
_pkgui_rm() {
  local -a p
  mapfile -t p
  ((${#p[@]} == 0)) && return
  [[ $PAC == pacman ]] && sudo pacman -Rns --nosave "${p[@]}" || "$PAC" -Rns --nosave "${p[@]}"
}

# --- Update ---
_pkgui_upd_check() {
  local now pac aur=0 flat=0
  now=$(printf '%(%s)T' -1)

  # Optimization: Load persistent cache
  local cache_file="$CACHE/updates_state"
  if [[ -z ${_CUPD[pac]:-} ]] && [[ -f "$cache_file" ]]; then
    local ts c_pac c_aur c_flat
    IFS=' ' read -r ts c_pac c_aur c_flat < "$cache_file" || true
    if [[ "$ts" =~ ^[0-9]+$ ]] && [[ "$c_pac" =~ ^[0-9]+$ ]] && [[ "$c_aur" =~ ^[0-9]+$ ]] && [[ "$c_flat" =~ ^[0-9]+$ ]] && ((now - ts < 300)); then
      _CUPD[pac]=$c_pac
      _CUPD[aur]=$c_aur
      _CUPD[flat]=$c_flat
      _CUPD_TIME=$ts
    fi
  fi

  if ((now - _CUPD_TIME < 300)) && [[ -n ${_CUPD[pac]:-} ]]; then
    pac=${_CUPD[pac]}
    aur=${_CUPD[aur]:-0}
    flat=${_CUPD[flat]:-0}
  else
    log "Checking updates... "
    pac=$(checkupdates 2> /dev/null | wc -l)
    [[ $PAC != pacman ]] && aur=$("$PAC" -Qua 2> /dev/null | wc -l)
    _pkgui_has flatpak && flat=$(flatpak remote-ls --updates 2> /dev/null | wc -l)
    _CUPD[pac]=$pac
    _CUPD[aur]=$aur
    _CUPD[flat]=$flat
    _CUPD_TIME=$now
    # Optimization: Save persistent cache
    echo "$now $pac $aur $flat" > "$cache_file" || warn "Failed to save update cache to $cache_file"
  fi
  printf '\n%bUpdate Summary:%b\nPacman: %b%d%b\n' "$BD" "$D" "$C" "$pac" "$D"
  ((aur > 0)) && printf 'AUR:      %b%d%b\n' "$C" "$aur" "$D"
  ((flat > 0)) && printf 'Flatpak:%b%d%b\n' "$C" "$flat" "$D"
  printf '\n'
}
_pkgui_upd_full() {
  log "Full update..."
  [[ $PAC == pacman ]] && sudo pacman -Syu || "$PAC" -Syu
  _pkgui_has flatpak && {
    log "Flatpak... "
    flatpak update -y --noninteractive
    sudo flatpak update -y --noninteractive &> /dev/null || :
  }
  log "Complete!"
}
_pkgui_upd_flat() {
  _pkgui_has flatpak || {
    warn "Flatpak not installed"
    return 1
  }
  log "Flatpak..."
  flatpak update -y --noninteractive
  sudo flatpak update -y --noninteractive
}

# --- System ---
_pkgui_mirrors() {
  if _pkgui_has reflector; then
    log "Reflector... "
    sudo reflector --verbose --protocol https --age 6 --sort rate --save /etc/pacman.d/mirrorlist
    sudo pacman -Syy
  elif _pkgui_has pacman-mirrors; then
    log "pacman-mirrors..."
    sudo pacman-mirrors -f 0 && sudo pacman -Syy
  else warn "Install reflector"; fi
}
_pkgui_clean() {
  log "Cleaning..."
  [[ $PAC == pacman ]] && sudo pacman -Sc || "$PAC" -Sc
  _pkgui_has paccache && sudo paccache -rk2
  [[ -d $HOME/.cache/yay ]] && paccache -rk1 --cachedir "$HOME/.cache/yay" &> /dev/null
  [[ -d $HOME/.cache/paru ]] && paccache -rk1 --cachedir "$HOME/.cache/paru" &> /dev/null
}
_pkgui_fw() {
  _pkgui_has fwupdmgr || {
    warn "Install fwupd"
    return 1
  }
  log "Firmware... "
  fwupdmgr refresh --force &> /dev/null
  if fwupdmgr get-updates 2> /dev/null | grep -qE 'No updatable|No updates'; then
    echo "None"
  else
    fwupdmgr get-updates
    read -rp "Update?  [y/N] " ans
    [[ ${ans,,} == y ]] && fwupdmgr update
  fi
}
_pkgui_svc() {
  log "Failed services..."
  local f
  f=$(systemctl --failed --no-pager --no-legend | wc -l)
  ((f > 0)) && systemctl --failed --no-pager || echo "None"
}
_pkgui_maint() {
  log "Maintenance scan..."
  printf '\n%b=== Orphans ===%b\n' "$BD" "$D"
  "$PAC" -Qdttq 2> /dev/null | wc -l | xargs printf '%d\n'
  printf '\n%b=== Optional ===%b\n' "$BD" "$D"
  "$PAC" -Qettq 2> /dev/null | wc -l | xargs printf '%d\n'
  printf '\n%b=== Cache ===%b\n' "$BD" "$D"
  du -sh /var/cache/pacman/pkg/ 2> /dev/null || echo "N/A"
  printf '\n%b=== Failed Svc ===%b\n' "$BD" "$D"
  systemctl --failed --no-pager --no-legend | wc -l | xargs printf '%d\n'
  printf '\n'
}

# --- Lists ---
_pkgui_gen_lists() {
  local d="$CFG/lists"
  mkdir -p "$d"
  log "Generating..."
  pacman -Qeq > "$d/explicit.txt"
  pacman -Qdq > "$d/deps.txt"
  pacman -Qnq > "$d/native.txt"
  pacman -Qmq > "$d/foreign.txt"
  pacman -Qdttq 2> /dev/null > "$d/orphans.txt" || :
  expac -H M '%m %n' | sort -h > "$d/by-size.txt"
  expac --timefmt='%Y-%m-%d %T' '%l %n' | sort > "$d/by-install.txt"
  _pkgui_has flatpak && flatpak list > "$d/flatpak.txt"
  log "Done:  $d"
  find "$d" -name '*.txt' -printf '%p %s\n'
}
_pkgui_backup() {
  local b="$PKGLIST.$(date +%Y%m%d-%H%M%S)"
  pacman -Qeq > "$b"
  log "Backup: $b"
}
_pkgui_restore() {
  export -f _pkgui_fzf
  export FND FZF_THEME HIST
  local b
  compgen -G "$PKGLIST.*" > /dev/null || {
    warn "No backups"
    return 1
  }
  b=$(find "${PKGLIST%/*}" -maxdepth 1 -name "${PKGLIST##*/}.*" -printf '%T@ %p\0' | sort -zrn | cut -zd' ' -f2- | tr '\0' '\n' | _pkgui_fzf -h "Backup" -p "cat {}")
  [[ -z $b ]] && return
  log "Restoring:  $b"
  [[ $PAC == pacman ]] && xargs -a "$b" sudo pacman -S --needed || xargs -a "$b" "$PAC" -S --needed
}
_pkgui_sync_list() {
  log "Syncing... "
  pacman -Qeq | sort > "$PKGLIST"
  log "Synced: $PKGLIST"
}
_pkgui_export() {
  log "Exporting native... "
  pacman -Qqne > "$FILE_NATIVE"
  log "Native: $FILE_NATIVE ($(wc -l < "$FILE_NATIVE"))"
  log "Exporting AUR..."
  pacman -Qqme > "$FILE_AUR"
  log "AUR: $FILE_AUR ($(wc -l < "$FILE_AUR"))"
  printf '\n%bExport:%b\nNative:  %s\nAUR: %s\n' "$BD" "$D" "$FILE_NATIVE" "$FILE_AUR"
}
_pkgui_import() {
  [[ -s $FILE_NATIVE ]] && {
    log "Importing native..."
    sudo pacman -S --needed - < "$FILE_NATIVE" || warn "Issues"
  } || warn "Skip native"
  if [[ -s $FILE_AUR ]]; then
    [[ $PAC == pacman ]] && warn "AUR needs paru/yay" || {
      log "Importing AUR..."
      "$PAC" -S --needed - < "$FILE_AUR" || warn "Issues"
    }
  else warn "Skip AUR"; fi
  log "Complete!"
}
_pkgui_info_sys() {
  local now total=0 explicit=0 deps=0 orphans=0 foreign=0 flatpak_count=0
  now=$(printf '%(%s)T' -1)
  if ((now - ${_CI[time]:-0} > 60)); then
    local -a pkg_all pkg_e pkg_d pkg_o pkg_m
    mapfile -t pkg_all < <(pacman -Qq 2> /dev/null)
    mapfile -t pkg_e < <(pacman -Qeq 2> /dev/null)
    mapfile -t pkg_d < <(pacman -Qdq 2> /dev/null)
    mapfile -t pkg_o < <(pacman -Qdttq 2> /dev/null)
    mapfile -t pkg_m < <(pacman -Qmq 2> /dev/null)
    _CI[total]=${#pkg_all[@]}
    _CI[explicit]=${#pkg_e[@]}
    _CI[deps]=${#pkg_d[@]}
    _CI[orphans]=${#pkg_o[@]}
    _CI[foreign]=${#pkg_m[@]}
    _CI[time]=$now
  fi
  total=${_CI[total]}
  explicit=${_CI[explicit]}
  deps=${_CI[deps]}
  orphans=${_CI[orphans]}
  foreign=${_CI[foreign]}
  _pkgui_has flatpak && flatpak_count=$(flatpak list 2> /dev/null | wc -l)
  printf '%b=== System ===%b\n%bHost:%b     %s\n%bKernel:%b   %s\n%bUptime:%b   %s\n%bPkgs:%b     %d\n%bExplicit:%b %d\n%bDeps:%b     %d\n%bOrphans:%b  %d\n%bForeign:%b  %d\n%bManager:%b  %s\n%bFinder:%b   %s\n' "$BD" "$D" "$BD" "$D" "$(hostname)" "$BD" "$D" "$(uname -r)" "$BD" "$D" "$(uptime -p)" "$BD" "$D" "$total" "$BD" "$D" "$explicit" "$BD" "$D" "$deps" "$BD" "$D" "$orphans" "$BD" "$D" "$foreign" "$BD" "$D" "$PAC" "$BD" "$D" "$FND"
  ((flatpak_count > 0)) && printf '%bFlatpak:%b %d\n' "$BD" "$D" "$flatpak_count"
  printf '\n'
}
_pkgui_notify() {
  _pkgui_has notify-send || {
    warn "Install libnotify"
    return 1
  }
  local pac aur=0
  pac=$(checkupdates 2> /dev/null | wc -l)
  [[ $PAC != pacman ]] && aur=$("$PAC" -Qua 2> /dev/null | wc -l)
  ((pac > 0 || aur > 0)) && {
    notify-send "pkgui:  Updates" "Pacman: $pac, AUR: $aur" --icon=dialog-information
    log "Notified:  Pacman=$pac, AUR=$aur"
  } || log "Up to date"
}

# --- Menu ---
_pkgui_menu_items() {
  cat << 'MENU'
s - Search packages
S - Search & install
l - List local
R - Remove packages
A - Remove orphans (interactive)
O - Remove optional deps
U - Check updates
u - System update
F - Update flatpak
b - Browse AUR
a - AUR search & install
M - Maintenance scan
C - Clean cache
m - Mirrors
f - Firmware
k - Failed services
P - Generate pkg lists
B - Backup list
T - Restore backup
L - Sync packagelist
X - Export (native+AUR)
I - Import (native+AUR)
i - System info
n - Desktop notify
h - Help
v - Version
MENU
}
_pkgui_menu_dispatch() {
  case $1 in
    s) _pkgui_search ;;
    S) _pkgui_search | _pkgui_inst ;;
    l) _pkgui_local ;;
    R) _pkgui_local | _pkgui_rm ;;
    A) _pkgui_orphans interactive ;;
    O) _pkgui_opt_deps | _pkgui_rm ;;
    U) _pkgui_upd_check ;;
    u) _pkgui_upd_full ;;
    F) _pkgui_upd_flat ;;
    b) _pkgui_browse_aur ;;
    a) _pkgui_search_aur_rpc | _pkgui_inst ;;
    M) _pkgui_maint ;;
    C) _pkgui_clean ;;
    m) _pkgui_mirrors ;;
    f) _pkgui_fw ;;
    k) _pkgui_svc ;;
    P) _pkgui_gen_lists ;;
    B) _pkgui_backup ;;
    T) _pkgui_restore ;;
    L) _pkgui_sync_list ;;
    X) _pkgui_export ;;
    I) _pkgui_import ;;
    i) _pkgui_info_sys ;;
    n) _pkgui_notify ;;
    h) usage ;;
    v) _pkgui_ver ;;
    *) ;;
  esac
}
_pkgui_menu() {
  local choice
  while :; do
    # No selection (Esc) gives no line, so read fails and the menu exits.
    IFS= read -r choice < <("$FND" --prompt='Action:  ' --height=40 --header="pkgui v5.3" < <(_pkgui_menu_items)) || return 0
    # A failed action returns to the menu instead of exiting the script.
    _pkgui_menu_dispatch "${choice%% *}" || :
  done
}

# --- Main ---
main() {
  _pkgui_init
  [[ $EUID -eq 0 ]] && die "Do not run as root.  Sudo will be requested when needed."

  case "${1:-}" in
    "") _pkgui_menu ;;
    -s)
      shift
      _pkgui_search "$@"
      ;;
    -S)
      shift
      _pkgui_search "$@" | _pkgui_inst
      ;;
    -l) _pkgui_local ;;
    -R) _pkgui_local | _pkgui_rm ;;
    -u) _pkgui_upd_full ;;
    -i) _pkgui_info_sys ;;
    -v | --version) _pkgui_ver ;;
    -h | --help) usage ;;
    orphan)
      shift
      case "${1:-interactive}" in
        -l | --list) _pkgui_orphans list ;;
        -a | --auto) _pkgui_orphans auto ;;
        -h | --help)
          cat << 'EOF'
pkgui orphan - Manage orphaned packages

Usage:  pkgui orphan [OPTIONS]
  -l, --list    List orphans without removal prompt
  -a, --auto    Auto-remove all orphans (no confirmation)
  (default)     Interactive fuzzy finder
EOF
          ;;
        *) _pkgui_orphans interactive ;;
      esac
      ;;
    *) ;;
  esac
}
main "$@"
