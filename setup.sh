#!/usr/bin/env bash
# setup.sh - CachyOS fresh install setup
set -euo pipefail
shopt -s nullglob globstar
IFS=$'\n\t'
export LC_ALL=C PYTHONOPTIMIZE=1

# When running via curl-pipe, package lists are fetched from REPO_RAW.
# Defaults to this repository's main branch; override for forks/branches:
#   curl -fsSL .../setup.sh | REPO_RAW=https://raw.githubusercontent.com/USER/REPO/main bash
DOTFILES_REPO="${DOTFILES_REPO:-https://github.com/Ven0m0/dotfiles.git}"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/Ven0m0/dotfiles/main}"

# --- Security Pinned Hashes ---
# Installer revisions are pinned to immutable commit SHAs and verified by
# checksum before execution. Override the *_SHA256 variables to upgrade.
# The e3b0c442… value is the SHA-256 of an empty file; treat it as "unknown".
PLACEHOLDER_SHA="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
AM_INSTALLER_COMMIT="${AM_INSTALLER_COMMIT:-757efa91aa50b96d1382c7003500005cfaf28d40}"
AM_INSTALLER_SHA256="${AM_INSTALLER_SHA256:-311196ed06e7581ca5c79dfadfda6ab6fcb1211c4e7e4a7364b17e95a14caac1}"
ZEROBREW_INSTALLER_URL="${ZEROBREW_INSTALLER_URL:-https://raw.githubusercontent.com/lucasgelfond/zerobrew/52094783e2cc45fc01a3bdcf417f7c4a28bf0813/install.sh}"
ZEROBREW_INSTALLER_SHA256="${ZEROBREW_INSTALLER_SHA256:-cea28cdf8589973d7ea7cf63bec7cd95dd8e342d6497bb4b4d6ac03a17fce788}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-/dev/null}")" 2> /dev/null && pwd || echo "")"

# --- Colors ---
RED=$'\e[31m' GRN=$'\e[32m' YLW=$'\e[33m' DEF=$'\e[0m'

# --- Helpers ---
has() { command -v "$1" &> /dev/null; }
try() { "$@" > /dev/null 2>&1 || true; }
log() { printf '%b\n' "${GRN}[+]${DEF} $*"; }
warn() { printf '%b\n' "${YLW}[!]${DEF} $*"; }
err() { printf '%b\n' "${RED}[!]${DEF} $*" >&2; }
die() {
  err "$*"
  exit "${2:-1}"
}
valid_sha() { [[ ${1:-} =~ ^[a-fA-F0-9]{64}$ && ${1:-} != "$PLACEHOLDER_SHA" ]]; }
is_cachyos() { [[ -r /etc/os-release ]] && grep -q '^ID=cachyos' /etc/os-release; }
is_arch_like() { [[ -f /etc/arch-release ]]; }

# Package manager is detected once, before any repo/package work.
# CachyOS ships Shelly, so it is preferred; paru/yay/pacman are fallbacks.
PKG_MGR=""
detect_pkg_mgr() {
  if [[ -n ${SETUP_PKG_MGR:-} ]]; then
    case "$SETUP_PKG_MGR" in
      shelly | paru | yay | pacman) ;;
      *) die "Invalid SETUP_PKG_MGR='$SETUP_PKG_MGR' (use shelly, paru, yay or pacman)." ;;
    esac
    has "$SETUP_PKG_MGR" || die "SETUP_PKG_MGR=$SETUP_PKG_MGR is not installed."
    PKG_MGR="$SETUP_PKG_MGR"
    return 0
  fi

  if has shelly; then
    PKG_MGR=shelly
  elif has paru; then
    PKG_MGR=paru
  elif has yay; then
    PKG_MGR=yay
  elif has pacman; then
    PKG_MGR=pacman
  else
    die "Unsupported system: neither shelly, paru, yay nor pacman found."
  fi
}

# Install packages with the selected manager.
# kind is "standard" (repos) or "aur"; paru/yay/pacman handle both alike.
pkg_install() {
  local kind="$1"
  shift
  case "$PKG_MGR" in
    shelly)
      if [[ $kind == aur ]]; then
        # Shelly cannot auto-accept the PKGBUILD security review. Without a
        # TTY it declines the review and cancels the whole transaction.
        if [[ ! -t 0 ]]; then
          warn "Shelly AUR install needs an interactive terminal for PKGBUILD review; skipping."
          return 1
        fi
        shelly install aur --needed "$@"
      else
        shelly install standard --needed --no-confirm "$@"
      fi
      ;;
    pacman) sudo pacman -S --needed --noconfirm "$@" ;;
    *) "$PKG_MGR" -S --needed --noconfirm "$@" ;;
  esac
}

# Full repository sync + system upgrade.
pkg_upgrade() {
  case "$PKG_MGR" in
    shelly) shelly upgrade standard --no-confirm ;;
    paru | yay) "$PKG_MGR" -Syu --noconfirm ;;
    pacman) sudo pacman -Syu --noconfirm ;;
    *) die "Unsupported package manager: $PKG_MGR" ;;
  esac
}

# Remove orphaned packages (and let Shelly check for corrupted archives).
pkg_purify() {
  if [[ $PKG_MGR == shelly ]]; then
    shelly purify standard --orphans --no-confirm
    return 0
  fi

  local -a orphans
  mapfile -t orphans < <(pacman -Qdtq 2> /dev/null || true)
  ((${#orphans[@]} == 0)) && return 0
  log "Removing ${#orphans[@]} orphans..."
  try sudo pacman -Rns --noconfirm "${orphans[@]}"
}

# --- Package database health ---

pkg_manager_running() {
  pgrep -x 'pacman|shelly|paru|yay' > /dev/null 2>&1
}

# A stale /var/lib/pacman/db.lck aborts every transaction. Only remove it when
# no package manager is actually running.
clear_stale_pkg_lock() {
  local lock=/var/lib/pacman/db.lck
  [[ -e $lock ]] || return 0

  local i
  for i in {1..15}; do
    pkg_manager_running || break
    sleep 2
  done
  if pkg_manager_running; then
    warn "A package manager is still running; not removing $lock."
    return 1
  fi

  warn "Removing stale pacman lock: $lock"
  sudo rm -f -- "$lock"
}

# Rebuild the sync databases. Deleting the sync DBs is safe: pacman downloads
# them again, while the local package database is left untouched.
refresh_pkg_db() {
  log "Refreshing package databases..."
  if sudo pacman -Syy --noconfirm; then
    return 0
  fi
  warn "Database refresh failed; removing sync databases and retrying..."
  sudo sh -c 'rm -f /var/lib/pacman/sync/*.db /var/lib/pacman/sync/*.db.sig'
  sudo pacman -Syy --noconfirm || warn "Package database refresh still failing."
}

# Verify the local and sync databases are readable before a batch; repair the
# sync databases if needed.
ensure_pkg_db() {
  clear_stale_pkg_lock || return 1

  local sync_ok=0 local_ok=0
  pacman -Slq > /dev/null 2>&1 && sync_ok=1
  pacman -Qq > /dev/null 2>&1 && local_ok=1

  if ((sync_ok && local_ok)); then
    return 0
  fi

  if ((! sync_ok)); then
    warn "Package sync database is unreadable; attempting repair..."
    refresh_pkg_db
  fi
  if ((! local_ok)); then
    warn "Local package database is unreadable."
    if sudo pacman -Dk > /dev/null 2>&1; then
      warn "Local database check passed after refresh; continuing."
    else
      warn "Local database check failed. Restore /var/lib/pacman/local from a backup or reinstall pacman."
      return 1
    fi
  fi

  pacman -Slq > /dev/null 2>&1 && pacman -Qq > /dev/null 2>&1
}

# Split requested repo packages into available and missing sets. Missing names
# are usually AUR-only packages that were placed in the repo list by mistake.
FILTER_OK=()
FILTER_MISSING=()
filter_repo_pkgs() {
  local -A available=()
  local pkg
  while IFS= read -r pkg; do
    available["$pkg"]=1
  done < <(pacman -Slq 2> /dev/null || true)

  FILTER_OK=()
  FILTER_MISSING=()
  for pkg in "$@"; do
    if [[ -n ${available[$pkg]:-} ]]; then
      FILTER_OK+=("$pkg")
    else
      FILTER_MISSING+=("$pkg")
    fi
  done
}

# Keep transactions small so one corrupt database cannot fail the whole list,
# and check the database before every chunk.
install_chunks() {
  local kind="$1"
  shift
  local -a pkgs=("$@")
  local chunk=50 i rc=0
  for ((i = 0; i < ${#pkgs[@]}; i += chunk)); do
    ensure_pkg_db || {
      warn "Package database check failed; skipping this chunk."
      return 1
    }
    install_batch "$kind" "${pkgs[@]:i:chunk}" || rc=1
  done
  return "$rc"
}

run_url() {
  local url="$1"
  local sha256="${2:-}"

  # Check for an optional second argument that looks like a real hash
  if valid_sha "$sha256"; then
    shift 2
  elif [[ -z $sha256 && $# -ge 2 ]]; then
    # Explicit empty hash argument: drop it, but keep following args
    shift 2
  else
    shift 1
  fi

  [[ $url =~ ^https:// ]] || die "Security: URL must be HTTPS: $url"
  local name="${url##*/}"
  [[ $name =~ ^[[:alnum:]._-]+$ ]] || die "Invalid installer filename from URL: $url"
  local tmp="$WORKDIR/$name"
  curl --proto '=https' --tlsv1.3 -fsSL --retry 3 --retry-delay 2 "$url" -o "$tmp" \
    || die "Failed to download $url"
  [[ -s $tmp ]] || die "Downloaded installer is empty: $url"

  # Checksum verification is REQUIRED for security.
  valid_sha "$sha256" \
    || die "SHA256 checksum is missing or a placeholder for $url. Refusing to execute unverified installer."
  printf '%s  %s' "$sha256" "$tmp" | sha256sum -c - \
    || die "Checksum verification failed for $url"

  bash "$tmp" "$@"
  rm -f "$tmp"
}

WORKDIR=$(mktemp -d)
cleanup() {
  set +e
  rm -rf "${WORKDIR:-}"
}
trap 'cleanup' EXIT
trap 'err "failed at line $LINENO"' ERR
trap ':' INT TERM

# --- Package list loader ---
# Reads a pkg file: strips blank lines, comments (#), trims whitespace
read_pkgfile() {
  local content="$1"
  while IFS= read -r line; do
    line="${line%%#*}" # strip inline comments
    line="${line//[[:space:]]/}"
    [[ -n $line ]] && printf '%s\n' "$line"
  done <<< "$content"
}

fetch_pkgfile() {
  local name="$1" # e.g. "pacman" -> pkg/pacman.txt
  local path="pkg/${name}.txt"

  if [[ -n $SCRIPT_DIR && -f "$SCRIPT_DIR/$path" ]]; then
    printf '%s' "$(< "$SCRIPT_DIR/$path")"
  elif [[ -n $REPO_RAW ]]; then
    if [[ ! $REPO_RAW =~ ^https:// ]]; then
      die "Security: REPO_RAW must be an HTTPS URL."
    fi
    curl -fsSL "${REPO_RAW%/}/$path"
  else
    warn "pkg/${name}.txt not found and REPO_RAW not set, skipping"
    return 0
  fi
}

load_pkgs() {
  local name="$1"
  local content
  content="$(fetch_pkgfile "$name")" || return 0
  read_pkgfile "$content"
}

# --- Repo & AUR helper setup ---

setup_repos() {
  log "Configuring repositories..."
  detect_pkg_mgr

  if ! is_arch_like && ! is_cachyos; then
    warn "This script targets Arch-based systems (CachyOS/Arch); continuing anyway."
  fi
  is_cachyos && log "CachyOS detected."

  # Enable multilib only when it is still commented out.
  if grep -q '^#\[multilib\]' /etc/pacman.conf 2> /dev/null; then
    sudo sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
  fi

  # Chaotic-AUR is required by the shipped /etc/pacman.conf. Install the
  # keyring/mirrorlist before that config is deployed by the bootstrap.
  if ! grep -q '^\[chaotic-aur\]' /etc/pacman.conf 2> /dev/null; then
    log "Adding Chaotic-AUR..."
    sudo pacman-key --recv-key 3056513887B78AEB --keyserver keyserver.ubuntu.com
    sudo pacman-key --lsign-key 3056513887B78AEB
    sudo pacman -U --noconfirm --needed \
      'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst' \
      'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-mirrorlist.pkg.tar.zst'
    printf '\n[chaotic-aur]\nInclude = /etc/pacman.d/chaotic-mirrorlist\n' \
      | sudo tee -a /etc/pacman.conf > /dev/null
  fi

  # Full sync + upgrade keeps repo databases consistent (no partial upgrades).
  log "Synchronizing and upgrading with $PKG_MGR..."
  pkg_upgrade || warn "$PKG_MGR upgrade reported errors; continuing."

  ensure_aur_helper
}

# Guarantee AUR support when the selected manager lacks it. Shelly, paru and
# yay already handle the AUR, so this only runs with plain pacman.
ensure_aur_helper() {
  detect_pkg_mgr
  case "$PKG_MGR" in
    shelly | paru | yay) return 0 ;;
    pacman) ;;
    *) die "Unsupported package manager: $PKG_MGR" ;;
  esac
  if [[ -n ${SETUP_PKG_MGR:-} ]]; then
    warn "SETUP_PKG_MGR=$PKG_MGR has no AUR support; skipping AUR packages."
    return 0
  fi

  # On CachyOS, prefer Shelly over paru when it is not installed yet.
  if is_cachyos; then
    log "Installing Shelly (CachyOS default package manager)..."
    if sudo pacman -S --needed --noconfirm shelly; then
      PKG_MGR=shelly
      return 0
    fi
  fi

  log "Installing an AUR helper (paru)..."
  # CachyOS ships paru in its repos; fall back to building paru-bin.
  if sudo pacman -S --needed --noconfirm paru; then
    PKG_MGR=paru
    return 0
  fi

  sudo pacman -S --needed --noconfirm base-devel git || die "Failed to install build tools for paru."
  rm -rf "$WORKDIR/paru-bin"
  git clone --depth 1 https://aur.archlinux.org/paru-bin.git "$WORKDIR/paru-bin" \
    || die "Failed to clone paru-bin."
  (cd "$WORKDIR/paru-bin" && makepkg -si --noconfirm) || die "Failed to build paru-bin."
  PKG_MGR=paru
}

# Install packages in one transaction. If the batch fails (one missing or
# conflicting package aborts the whole transaction), bisect the list so the
# remaining packages still get installed without one-by-one overhead.
install_batch() {
  local kind="$1"
  shift
  (($# == 0)) && return 0

  if pkg_install "$kind" "$@"; then
    return 0
  fi

  if (($# == 1)); then
    # An AUR name may have moved into the repositories. Only retry in this
    # direction; repo -> AUR would trigger unwanted PKGBUILD reviews.
    if [[ $kind == aur ]] && pkg_install standard "$1"; then
      return 0
    fi
    warn "Failed to install: $1"
    return 1
  fi

  local mid=$(($# / 2))
  local -a left=("${@:1:mid}")
  local -a right=("${@:mid+1}")
  local rc=0
  warn "Batch of $# failed; splitting to isolate the failing package(s)..."
  install_batch "$kind" "${left[@]}" || rc=1
  install_batch "$kind" "${right[@]}" || rc=1
  return "$rc"
}

install_pkgs() {
  detect_pkg_mgr
  ensure_pkg_db || die "Package database is corrupt or busy; repair it and rerun setup."

  # Bootstrap essentials first so dotfiles deployment never depends on the
  # full package list succeeding.
  log "Installing bootstrap packages..."
  install_batch standard git yadm stow rsync \
    || warn "Bootstrap package installation reported errors; continuing."

  log "Installing repository packages with $PKG_MGR..."
  local -a repo_pkgs=()
  mapfile -t repo_pkgs < <(load_pkgs pacman)
  local -a repo_ok=() repo_missing=()
  if ((${#repo_pkgs[@]} > 0)); then
    if pacman -Slq > /dev/null 2>&1; then
      filter_repo_pkgs "${repo_pkgs[@]}"
      repo_ok=("${FILTER_OK[@]}")
      repo_missing=("${FILTER_MISSING[@]}")
      if ((${#repo_missing[@]} > 0)); then
        warn "Not in configured repositories (deferring to AUR): ${repo_missing[*]}"
      fi
    else
      warn "Package database still unreadable; installing the unfiltered repository list."
      repo_ok=("${repo_pkgs[@]}")
    fi
    if ((${#repo_ok[@]} > 0)); then
      install_chunks standard "${repo_ok[@]}" || warn "Some repository packages failed"
    fi
  fi

  log "Installing AUR packages with $PKG_MGR..."
  local -a aur_pkgs=()
  mapfile -t aur_pkgs < <(load_pkgs aur)
  # Repo names that are actually AUR-only are retried here.
  if ((${#repo_missing[@]} > 0)); then
    aur_pkgs+=("${repo_missing[@]}")
  fi
  if ((${#aur_pkgs[@]} > 0)); then
    if [[ $PKG_MGR == shelly && ! -t 0 ]]; then
      warn "No TTY for Shelly PKGBUILD review; skipping AUR packages."
      warn "Run setup.sh interactively to review and install: ${aur_pkgs[*]}"
      return 0
    fi
    local -A seen=()
    local -a aur_unique=()
    local pkg
    for pkg in "${aur_pkgs[@]}"; do
      [[ -n ${seen[$pkg]:-} ]] && continue
      seen["$pkg"]=1
      aur_unique+=("$pkg")
    done
    install_chunks aur "${aur_unique[@]}" || warn "Some AUR packages failed"
  fi
}

install_bun_pkgs() {
  has bun || {
    warn "bun not found, skipping bun packages"
    return 0
  }
  log "Installing bun packages..."
  local -a bun_pkgs
  mapfile -t bun_pkgs < <(load_pkgs bun)
  if ((${#bun_pkgs[@]} > 0)); then
    bun install -g "${bun_pkgs[@]}" || warn "Some bun packages failed"
  fi
}

install_uv_pkgs() {
  has uv || {
    warn "uv not found, skipping uv packages"
    return 0
  }
  log "Installing uv/pip packages..."
  local -a uv_pkgs
  mapfile -t uv_pkgs < <(load_pkgs uv)
  if ((${#uv_pkgs[@]} > 0)); then
    uv tool install "${uv_pkgs[@]}" || warn "Some uv packages failed"
  fi
}

setup_git() {
  local name="${GIT_NAME:-}"
  local email="${GIT_EMAIL:-}"

  # Reuse an existing global identity so unattended runs need no prompts.
  [[ -z $name ]] && name="$(git config --global user.name 2> /dev/null || true)"
  [[ -z $email ]] && email="$(git config --global user.email 2> /dev/null || true)"

  if [[ -z $name || -z $email ]]; then
    if [[ -t 0 || -t 1 ]]; then
      if [[ -z $name ]]; then
        read -rp "Git username: " name < /dev/tty || true
      fi
      if [[ -z $email ]]; then
        read -rp "Git email: " email < /dev/tty || true
      fi
    else
      warn "GIT_NAME/GIT_EMAIL unset and no TTY; skipping git configuration."
      return 0
    fi
  fi

  if [[ -z $name || -z $email ]]; then
    warn "Git name/email not provided; skipping git configuration."
    return 0
  fi

  git config --global user.name "$name"
  git config --global user.email "$email"
  git config --global init.defaultBranch main
  log "Git configured for $name <$email>"
}

readonly YADM_DIR="${HOME}/.local/share/yadm/repo.git"

setup_dotfiles() {
  if ! has yadm; then
    detect_pkg_mgr
    warn "yadm not found; attempting to install it..."
    pkg_install standard yadm || warn "yadm installation failed"
  fi
  has yadm || {
    warn "yadm not found, skipping dotfiles"
    return 0
  }
  if [[ -d $YADM_DIR ]]; then
    log "Dotfiles already cloned, pulling..."
    yadm pull || warn "yadm pull failed"
  else
    log "Cloning dotfiles via yadm..."
    # -b main: explicit branch avoids mismatch with GitHub default
    # -f: force overwrite any conflicting files already on disk
    yadm clone -b main -f "$DOTFILES_REPO" || die "yadm clone failed"
  fi

  # yadm requires the bootstrap to be executable, and it is not always
  # checked out with the executable bit set.
  chmod +x "${HOME}/.config/yadm/bootstrap" 2> /dev/null || true
  if ! yadm bootstrap; then
    warn "yadm bootstrap failed; falling back to direct Home/ deployment."
    deploy_home
  fi
}

# Called standalone if yadm bootstrap was skipped
deploy_home() {
  local worktree
  worktree="$(yadm config core.worktree 2> /dev/null || printf '%s' "$HOME")"
  local home_dir="${worktree}/Home"
  [[ -d $home_dir ]] || {
    warn "Home/ not found at $home_dir"
    return 0
  }
  local backup_dir="${HOME}/.dotfiles-backup-$(date +%Y%m%d-%H%M%S)"
  log "Deploying Home/ → $HOME/  (backups → $backup_dir)"
  # --no-delete: never remove files from $HOME that aren't in the repo
  # --backup: preserve any overwritten file in $backup_dir for recovery
  rsync -a --backup --backup-dir="$backup_dir" \
    --exclude='.git' --exclude='.gitignore' \
    "${home_dir}/" "${HOME}/"
  # Remove backup dir if nothing was actually backed up
  find "$backup_dir" -maxdepth 0 -empty -delete 2> /dev/null || true
}

configure_shell() {
  log "Configuring shell..."
  mkdir -p "${HOME}/.config" "${HOME}/.local/bin"
  if has zsh; then
    local zsh_path
    zsh_path="$(command -v zsh)"
    if [[ ${SHELL:-} != "$zsh_path" ]]; then
      chsh -s "$zsh_path" "${USER:-$(id -un)}" 2> /dev/null || warn "chsh failed; run: chsh -s $zsh_path"
    fi
  fi
  if has starship && [[ ! -f ${HOME}/.config/starship.toml ]]; then
    starship preset nerd-font-symbols -o "${HOME}/.config/starship.toml"
  fi
}

link_system_configs() {
  local worktree
  worktree="$(yadm config core.worktree 2> /dev/null || printf '%s' "$HOME")"
  local -a pkgs=()
  local pkg
  for pkg in etc usr; do
    [[ -d ${worktree}/${pkg} ]] || continue
    pkgs+=("$pkg")
  done
  ((${#pkgs[@]} > 0)) || return 0

  if has stow; then
    log "Linking system configs via stow..."
    (cd "$worktree" && sudo stow -t / -d . "${pkgs[@]}") || warn "stow failed for ${pkgs[*]}"
  elif has tuckr; then
    log "Linking system configs via tuckr..."
    local -a cmd=(sudo tuckr link -d "$worktree" -t / "${pkgs[@]}")
    [[ -f ${worktree}/hooks.toml ]] && cmd+=(-H "${worktree}/hooks.toml")
    "${cmd[@]}" || warn "tuckr failed for ${pkgs[*]}"
  else
    warn "Neither stow nor tuckr found; skipping system config deployment."
  fi
}

apply_konsave_profile() {
  has konsave || return 0
  local worktree
  worktree="$(yadm config core.worktree 2> /dev/null || printf '%s' "$HOME")"
  local profile_file="${worktree}/main.knsv"
  [[ -f $profile_file ]] || {
    warn "main.knsv not found in $worktree"
    return 0
  }
  local profile_name="main"
  if ! konsave -l 2> /dev/null | grep -qF "$profile_name"; then
    konsave -i "$profile_file" || {
      warn "konsave import failed"
      return 0
    }
  fi
  konsave -a "$profile_name" || warn "konsave apply failed"
}

setup_am() {
  if has am; then
    log "am already installed, updating..."
    am --update am || warn "am self-update failed"
    return 0
  fi
  log "Installing AM (appman)..."
  local install_script
  install_script=$(mktemp "${WORKDIR}/am-install.XXXXXX")
  curl --proto '=https' --tlsv1.3 -fsSL --retry 3 \
    "https://raw.githubusercontent.com/ivan-hc/AM/${AM_INSTALLER_COMMIT}/INSTALL" \
    -o "$install_script" || die "Failed to download AM installation script"

  # Checksum verification is REQUIRED for security.
  valid_sha "$AM_INSTALLER_SHA256" \
    || die "AM_INSTALLER_SHA256 is missing or a placeholder. Refusing to run unverified installer."
  printf '%s  %s' "$AM_INSTALLER_SHA256" "$install_script" | sha256sum -c - \
    || die "Checksum verification failed for AM installer"

  AGREE=y bash "$install_script" > /dev/null
  rm -f "$install_script"
  has am || die "AM installation failed"
  log "Installing AM apps..."
  local -a am_apps
  mapfile -t am_apps < <(load_pkgs am)
  if ((${#am_apps[@]} > 0)); then
    am -i "${am_apps[@]}" || warn "Some AM apps failed"
  fi
}

install_zerobrew() {
  if has zb; then
    log "zerobrew already installed, skipping"
    return 0
  fi
  log "Installing zerobrew..."
  has curl || pkg_install standard curl || die "curl is required for zerobrew."
  run_url "$ZEROBREW_INSTALLER_URL" "$ZEROBREW_INSTALLER_SHA256" --no-modify-path
}

setup_rust() {
  has rustup || {
    warn "rustup not found, skipping"
    return 0
  }
  log "Setting up Rust..."
  rustup default stable
  rustup target add wasm32-unknown-unknown
  rustup component add rust-std-wasm32-unknown-unknown llvm-bitcode-linker llvm-tools rust-analyzer rust-src
}

setup_flatpak() {
  has flatpak || return 0
  log "Setting up Flatpak..."
  sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  sudo flatpak install --system -y io.github.flattool.Warehouse || true
}

setup_services() {
  log "Enabling services..."
  local svc
  for svc in NetworkManager bluetooth sshd; do
    if ! systemctl cat "${svc}.service" &> /dev/null; then
      warn "Service ${svc} not installed; skipping."
      continue
    fi
    sudo systemctl enable --now "${svc}.service" || warn "Failed to enable ${svc}."
  done
}

fix_permissions() {
  log "Fixing permissions..."
  if [[ -d $HOME/.ssh ]]; then
    chmod 700 "$HOME/.ssh"
    if has fd; then
      fd -t f '^id_.*[^.]$' "$HOME/.ssh" -E '*.pub' -x chmod 600
      fd -t f '\.pub$' "$HOME/.ssh" -x chmod 644
    else
      find "$HOME/.ssh" -maxdepth 1 -type f -name 'id_*' ! -name '*.pub' -exec chmod 600 {} +
      find "$HOME/.ssh" -maxdepth 1 -type f -name '*.pub' -exec chmod 644 {} +
    fi
  fi
  if [[ -d $HOME/.gnupg ]]; then
    chmod 700 "$HOME/.gnupg"
    if has fd; then
      fd -t f '\.gpg$' "$HOME/.gnupg" -x chmod 600
    else
      find "$HOME/.gnupg" -maxdepth 1 -type f -name '*.gpg' -exec chmod 600 {} +
    fi
  fi
  if [[ -d $HOME/.local/bin ]]; then
    if has fd; then
      fd -t f . "$HOME/.local/bin" --no-ignore -x bash -c '[[ -x "$1" ]] || chmod +x "$1"' _ {}
    else
      chmod +x "$HOME"/.local/bin/* 2> /dev/null || true
    fi
  fi
}

export_pkgs() {
  log "Exporting installed packages..."
  local out="${SCRIPT_DIR:-.}/packages.txt"
  pacman -Qqe > "$out"
  log "Exported to $out"
}

cleanup_orphans() {
  detect_pkg_mgr
  pkg_purify
}

# --- Main ---
main() {
  case "${1:-}" in
    --export)
      export_pkgs
      return 0
      ;;
    --help)
      printf 'Usage: %s [--export]\n' "${BASH_SOURCE[0]}"
      printf '  REPO_RAW=URL  fetch pkg/*.txt from remote (for curl-pipe mode)\n'
      printf '  GIT_NAME, GIT_EMAIL  skip interactive git identity prompts\n'
      printf '  SETUP_PKG_MGR=shelly|paru|yay|pacman  override auto-detection\n'
      printf '                                                (default: shelly if present)\n'
      printf '  AUR packages require an interactive terminal so Shelly can show\n'
      printf '  the PKGBUILD review prompt.\n'
      printf '\nInstaller overrides (must be valid SHA-256 hashes):\n'
      printf '  AM_INSTALLER_COMMIT, AM_INSTALLER_SHA256\n'
      printf '  ZEROBREW_INSTALLER_URL, ZEROBREW_INSTALLER_SHA256\n'
      return 0
      ;;
    "") ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac

  [[ $EUID -eq 0 ]] && die "Run as user, not root."
  has pacman || die "pacman not found; this script targets CachyOS/Arch."

  log "Requesting sudo privileges..."
  sudo -v || die "sudo authentication failed."

  setup_repos
  install_pkgs   # pacman + AUR from pkg/*.txt — includes yadm, stow, konsave
  setup_git      # after install_pkgs so git exists on minimal systems
  setup_dotfiles # yadm clone/bootstrap → deploys Home/ and etc/
  configure_shell
  link_system_configs
  apply_konsave_profile
  install_bun_pkgs
  install_uv_pkgs
  install_zerobrew
  setup_rust
  setup_am
  setup_flatpak
  setup_services
  fix_permissions
  cleanup_orphans

  try sudo fstrim -av
  log "Setup complete! Reboot recommended."
}

main "$@"
