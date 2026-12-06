#!/usr/bin/env bash
# dotfiles-autocommit.sh - sync $HOME to the repo, commit, and push (post-boot, periodic, pre-shutdown)
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
warn() { printf '\e[33mWARN:\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

# Locate the repo: yadm worktree first, else walk up from this script's deploy location.
get_repo_dir() {
  if has yadm && yadm rev-parse --show-toplevel &> /dev/null; then
    yadm rev-parse --show-toplevel
    return
  fi
  if has git; then
    local script_dir candidate d
    script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    for candidate in "$script_dir" "$script_dir/.." "$script_dir/../.." "$script_dir/../../.."; do
      if [[ -d "$candidate/.git" || -f "$candidate/.git" ]] && d="$(git -C "$candidate" rev-parse --show-toplevel 2> /dev/null)"; then
        if [[ -n $d && -d $d/Home ]]; then
          printf '%s\n' "$d"
          return
        fi
      fi
    done
  fi
  printf '%s\n' ""
}

# Reverse-sync live $HOME into <repo>/Home/ via yadm-sync.sh push (non-fatal).
sync_home() {
  local repo_dir=$1 sync_script=$2
  if [[ -x $sync_script ]]; then
    log "Syncing \$HOME → $repo_dir/Home/ ..."
    "$sync_script" push 2>&1 | logger -t dotfiles-autocommit \
      || warn "yadm-sync push had errors (non-fatal)"
  else
    warn "yadm-sync.sh not found at $sync_script; skipping rsync step."
  fi
}

# Stage tracked changes and commit; exit 0 when there is nothing to commit.
commit_changes() {
  local label=$1 timestamp host
  git add -u
  if git diff --cached --quiet; then
    log "No changes to commit ($label)."
    exit 0
  fi
  timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
  host="$(hostname -s 2> /dev/null || printf 'unknown')"
  git commit -m "[${label}] ${host} ${timestamp}"
  log "Committed: [${label}] ${host} ${timestamp}"
}

# Best-effort push; never blocks the caller.
push_changes() {
  if git remote get-url origin &> /dev/null; then
    if timeout 30 git push --quiet 2>&1 | logger -t dotfiles-autocommit; then
      log "Pushed to remote."
    else
      warn "Push failed or timed out — will retry next run (offline?)."
    fi
  else
    warn "No git remote configured; skipping push."
  fi
}

main() {
  export LC_ALL=C
  IFS=$'\n\t'
  local label="${1:-auto-commit}" repo_dir sync_script
  sync_script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/yadm-sync.sh"
  repo_dir="$(get_repo_dir)"
  if [[ -z $repo_dir || ! -d $repo_dir/Home ]]; then
    die "Cannot determine repo dir; aborting."
  fi
  sync_home "$repo_dir" "$sync_script"
  cd "$repo_dir" || exit 1
  commit_changes "$label"
  push_changes
}
main "$@"
