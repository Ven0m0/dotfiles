#!/usr/bin/env bash
# gh-tools - GitHub utilities: release assets, repo maintenance, PR combining
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

usage() {
  cat << EOF
gh-tools - GitHub Utilities
Usage: ${0##*/} [COMMAND] [ARGS]

Commands:
  asset OWNER/REPO PATTERN [-r TAG] [-o FILE]   Download asset
  install OWNER/REPO [-t TAG] [-p PATH]         Interactive install
  maint [clean|update|both] [-d] [-y]           Repo maintenance
  combine-prs PR_ID [PR_ID...]                  Combine Dependabot PRs
  submod-rm PATH [PATH...]                      Force remove submodules
EOF
  exit 1
}

cmd_asset() {
  local repo="${1:-}" pattern="${2:-}" tag="" out=""
  [[ -z $repo || -z $pattern ]] && die "Usage: $0 asset OWNER/REPO PATTERN [-r TAG] [-o FILE]"
  shift 2
  while getopts "r:o:s" opt; do
    case $opt in r) tag="$OPTARG" ;; o) out="$OPTARG" ;; s) exec > /dev/null ;; *) die "Invalid flag" ;; esac
  done
  local args=(release download)
  [[ -n $tag ]] && args+=("$tag")
  args+=(--repo "$repo" --pattern "$pattern" --clobber)
  [[ -n $out ]] && args+=("--output" "$out")
  gh "${args[@]}" || die "Download failed"
}

cmd_install() {
  local repo="${1:-}" tag="" path="$HOME/.local/bin"
  [[ -z $repo ]] && die "Usage: $0 install OWNER/REPO [-t TAG] [-p PATH]"
  shift 1
  while getopts "t:p:" opt; do
    case $opt in t) tag="$OPTARG" ;; p) path="$OPTARG" ;; *) die "Invalid flag" ;; esac
  done
  log "Fetching assets for $repo ${tag:+($tag)}..."
  local assets
  mapfile -t assets < <(gh release view "${tag:-}" --repo "$repo" --json assets -q ".assets[].name")
  ((${#assets[@]} == 0)) && die "No assets found"
  echo "Select asset to install:"
  local selected
  PS3="> "
  select selected in "${assets[@]}"; do
    [[ -n $selected ]] && break || echo "Invalid selection"
  done
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  gh release download "${tag:-}" --repo "$repo" --pattern "$selected" --output "$tmp/$selected" --clobber
  log "Installing to $path..."
  case "$selected" in
    *.tar.gz | *.tgz) tar -xzf "$tmp/$selected" -C "$path" ;;
    *.zip) unzip -q -o "$tmp/$selected" -d "$path" ;;
    *) install -m 755 "$tmp/$selected" "$path/" ;;
  esac
  log "Installed $selected"
}

cmd_maint() {
  local mode="both" dry=0 yes=0
  [[ ${1:-} =~ ^(clean|update|both)$ ]] && {
    mode=$1
    shift
  }
  while getopts "dyv" opt; do
    case $opt in d) dry=1 ;; y) yes=1 ;; v) ;; *) die "Invalid flag" ;; esac
  done
  if [[ $mode =~ update|both ]]; then
    log "Updating remotes..."
    ((dry)) || {
      git fetch --all -p
      git pull --autostash
    }
  fi
  if [[ $mode =~ clean|both ]]; then
    log "Cleaning merged branches..."
    local -a branches
    mapfile -t branches < <(git branch --merged | sed 's/^[[:space:]]*//' | grep -vE '^\*|^(master|main|dev)$')
    ((${#branches[@]} == 0)) && {
      echo "No branches to clean"
      return
    }
    printf 'Branches to delete:\n%s\n' "${branches[*]}"
    ((dry)) && return
    ((yes)) || {
      read -rp "Confirm deletion? [y/N] " -n1 c
      echo
      [[ $c =~ [yY] ]] || return
    }
    git branch -d "${branches[@]}"
  fi
}

cmd_combine() {
  (($# < 1)) && die "Usage: $0 combine-prs PR_NUMBER..."
  has awk || die "Missing dependency: awk"
  log "Preparing branch..."
  git fetch origin
  local base branch
  branch="dependabot-$(date +%Y%m%d)"
  base=$(git symbolic-ref refs/remotes/origin/HEAD 2> /dev/null | sed 's@^refs/remotes/origin/@@' || echo "main")
  git checkout -B "$branch" "origin/$base"
  for pr in "$@"; do
    log "Processing PR #$pr..."
    local sha
    sha=$(git ls-remote origin "refs/pull/$pr/head" | awk '{print $1}')
    [[ -n $sha ]] || die "Could not resolve PR #$pr"
    # Cherry-pick range from base to PR head
    if ! git rev-list --reverse "origin/$base..$sha" | git cherry-pick --stdin --allow-empty; then
      die "Conflict processing PR #$pr. Resolve manually or skip."
    fi
  done
  log "Success! Created branch: $branch"
  echo "To push: git push origin $branch --set-upstream"
}

cmd_submod_rm() {
  (($# < 1)) && die "Usage: $0 submod-rm PATH..."
  for path in "$@"; do
    [[ -e "$path" || -d ".git/modules/$path" ]] || {
      log "Skipping invalid path: $path"
      continue
    }
    log "Removing submodule: $path"
    # Allow deinit to fail (e.g. if already broken) but ensure rm continues
    git submodule deinit -f "$path" > /dev/null 2>&1 || :
    git rm -f -r "$path"
    rm -rf ".git/modules/$path" # Nuke the internal git metadata so it can be re-added cleanly later
    log "Cleaned $path"
  done
}

main() {
  shopt -s nullglob
  IFS=$'\n\t'
  has gh || die "Missing dependency: gh"
  has git || die "Missing dependency: git"
  [[ $# -eq 0 ]] && usage
  local cmd="$1"
  shift
  case "$cmd" in
    -h | --help) usage ;;
    asset) cmd_asset "$@" ;;
    install) cmd_install "$@" ;;
    maint) cmd_maint "$@" ;;
    combine-prs) cmd_combine "$@" ;;
    submod-rm) cmd_submod_rm "$@" ;;
    *) die "Unknown command: $cmd" ;;
  esac
}

main "$@"
