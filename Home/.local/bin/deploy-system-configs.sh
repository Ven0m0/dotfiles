#!/usr/bin/env bash
# deploy-system-configs - Deploy system configs using stow or tuckr
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
warn() { printf '\e[33mWARN:\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

# Get repository directory
get_repo_dir() {
  if yadm rev-parse --show-toplevel &> /dev/null; then
    yadm rev-parse --show-toplevel
  elif [[ -d "${HOME}/.local/share/yadm/repo.git" ]]; then
    echo "${HOME}"
  elif git rev-parse --show-toplevel &> /dev/null; then
    git rev-parse --show-toplevel
  else
    die "Cannot determine repository location"
  fi
}

usage() {
  cat << 'EOF'
deploy-system-configs - Deploy system configs using stow or tuckr

Usage: deploy-system-configs [OPTIONS] [PACKAGES...]

Options:
  -h, --help     Show this help
  -d, --dir DIR  Repository directory (auto-detected if omitted)
  -u, --unlink   Unlink/unstow packages instead of linking

Packages:
  etc            Deploy /etc configs
  usr            Deploy /usr configs
  (default: etc usr)

This script automatically uses stow if available, otherwise falls back to tuckr.

Examples:
  sudo deploy-system-configs           # Deploy both etc and usr
  sudo deploy-system-configs etc       # Deploy only etc
  sudo deploy-system-configs --unlink  # Unlink all packages
EOF
}

deploy_stow() {
  local repo_dir="$1" unlink="$2" pkgs_str="$3"
  shift 3
  if [[ $unlink == true ]]; then
    log "Unstowing ${pkgs_str}"
    (cd "$repo_dir" && stow -t / -d . -D "$@") || {
      warn "Failed to unstow ${pkgs_str}"
      return 1
    }
  else
    log "Stowing ${pkgs_str} → / (stow)"
    (cd "$repo_dir" && stow -t / -d . "$@") || {
      warn "Failed to stow ${pkgs_str}"
      return 1
    }
  fi
}

deploy_tuckr() {
  local repo_dir="$1" unlink="$2" pkgs_str="$3"
  shift 3
  local hooks_file="${repo_dir}/hooks.toml"
  if [[ $unlink == true ]]; then
    log "Unlinking ${pkgs_str}"
    tuckr unlink -d "$repo_dir" -t / "$@" || {
      warn "Failed to unlink ${pkgs_str}"
      return 1
    }
  else
    log "Linking ${pkgs_str} → / (tuckr)"
    local cmd=(tuckr link -d "$repo_dir" -t / "$@")
    [[ -f $hooks_file ]] && cmd+=(-H "$hooks_file")
    "${cmd[@]}" || {
      warn "Failed to link ${pkgs_str}"
      return 1
    }
  fi
}

deploy_configs() {
  local repo_dir="$1" unlink="$2"
  shift 2
  local valid_pkgs=() pkg pkgs_str use_stow=false

  for pkg in "$@"; do
    if [[ -d "${repo_dir}/${pkg}" ]]; then
      valid_pkgs+=("$pkg")
    else
      warn "Directory not found: ${repo_dir}/${pkg}"
    fi
  done

  if has stow; then
    use_stow=true
    log "Using stow for deployment"
  elif has tuckr; then
    log "Using tuckr for deployment (stow not available)"
  else
    die "Neither stow nor tuckr is installed. Install one of them:
  Arch: paru -S stow  OR  paru -S tuckr
  Debian: apt install stow"
  fi

  ((${#valid_pkgs[@]} == 0)) && return 0

  printf -v pkgs_str '%s ' "${valid_pkgs[@]}"
  pkgs_str="${pkgs_str% }"

  if [[ $use_stow == true ]]; then
    deploy_stow "$repo_dir" "$unlink" "$pkgs_str" "${valid_pkgs[@]}"
  else
    deploy_tuckr "$repo_dir" "$unlink" "$pkgs_str" "${valid_pkgs[@]}"
  fi
}

main() {
  shopt -s nullglob globstar
  export LC_ALL=C
  IFS=$'\n\t'
  local repo_dir="" unlink=false packages=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help)
        usage
        exit 0
        ;;
      -d | --dir)
        if [[ -z ${2:-} ]]; then die "Option '$1' requires an argument."; fi
        repo_dir="$2"
        shift
        ;;
      -u | --unlink) unlink=true ;;
      -*) die "Unknown option: $1" ;;
      *) packages+=("$1") ;;
    esac
    shift
  done

  # Auto-detect repo dir if not provided
  [[ -z $repo_dir ]] && repo_dir="$(get_repo_dir)"
  [[ -d $repo_dir ]] || die "Repository not found: $repo_dir"

  # Default to etc and usr if no packages specified
  ((${#packages[@]} == 0)) && packages=(etc usr)

  # Check if running as root
  [[ $EUID -eq 0 ]] || die "This script must be run as root (use sudo)"

  deploy_configs "$repo_dir" "$unlink" "${packages[@]}"

  log "Deployment complete"
}

main "$@"
