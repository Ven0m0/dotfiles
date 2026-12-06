#!/usr/bin/env bash
# claude-setup.sh - rebuild the Claude Code setup (tools, config, plugins, MCP servers) on Arch/CachyOS.
# Idempotent. A step whose prerequisite is missing or that fails is skipped with a warning, never fatal.
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
warn() { printf '\e[33mWARN:\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

usage() {
  cat << 'EOF'
claude-setup.sh - rebuild the Claude Code setup on CachyOS/Arch
Usage: claude-setup.sh [-h]
Steps: packages, uv tools, bun globals, config deploy, plugins, MCP servers (user scope).
Safe to re-run. Needs ~/.claude/settings.json (deployed by `yadm-sync pull`).
EOF
}

readonly claude_dir=$HOME/.claude
readonly settings=$claude_dir/settings.json
readonly vault=$HOME/Nextcloud/obsidian-vault
readonly share=$HOME/.local/share

# run <desc> <cmd...>: warn instead of aborting when the command fails.
try() {
  local desc=$1
  shift
  "$@" || warn "failed: $desc"
}

step_packages() {
  local pm=() pkg
  if has paru; then
    pm=(paru -S --needed --noconfirm)
  elif has pacman; then
    pm=(sudo pacman -S --needed --noconfirm)
  else
    warn 'no paru/pacman, skipping packages (not Arch?)'
    return
  fi
  # One package per call so a single missing name does not abort the whole transaction.
  for pkg in claude-code nodejs npm bun uv jq go-yq gitleaks shellcheck shfmt ripgrep fd git libxml2; do
    try "install $pkg" "${pm[@]}" "$pkg"
  done
  # rtk: not packaged. Official installer, then verify it is the right "rtk" (not Rust Type Kit).
  if ! has rtk; then
    has curl || warn 'curl missing, cannot install rtk'
    has curl && try 'install rtk' bash -c 'curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/refs/heads/master/install.sh | sh'
  fi
  if has rtk; then rtk gain &> /dev/null || warn 'rtk gain failed: wrong "rtk" binary (Rust Type Kit)?'; fi
}

step_uv_tools() {
  has uv || {
    warn 'uv missing, skipping uv tools'
    return
  }
  local t
  for t in headroom-ai ruff basedpyright ty; do try "uv tool install $t" uv tool install "$t"; done
}

step_bun_globals() {
  has bun || {
    warn 'bun missing, skipping bun globals'
    return
  }
  try 'bun add -g' bun add -g @colbymchenry/codegraph @vtsls/language-server vscode-langservers-extracted \
    bash-language-server yaml-language-server @ast-grep/cli
}

step_deploy() {
  if [[ ! -f $settings ]]; then
    if has yadm-sync; then
      yadm-sync pull || die 'yadm-sync pull failed'
    elif has yadm-sync.sh; then
      yadm-sync.sh pull || die 'yadm-sync.sh pull failed'
    else
      die "$settings missing: run 'yadm-sync pull' from the dotfiles repo first"
    fi
  fi
  local hooks=("$claude_dir"/hooks/*.sh)
  ((${#hooks[@]} == 0)) || chmod +x "${hooks[@]}"
  if has rtk && [[ -f $HOME/.config/rtk/filters.toml ]]; then
    # rtk trusts a filter file by SHA-256; an untrusted file is silently ignored.
    try 'rtk trust' bash -c 'cd "$HOME/.config/rtk" && rtk trust -y'
  fi
}

step_plugins() {
  has claude || {
    warn 'claude missing, skipping plugins'
    return
  }
  has jq || {
    warn 'jq missing, skipping plugins'
    return
  }
  [[ -f $settings ]] || {
    warn "$settings missing, skipping plugins"
    return
  }
  local repo plugin installed
  while IFS= read -r repo; do
    [[ -n $repo ]] && try "marketplace $repo" claude plugin marketplace add "$repo"
  done < <(jq -r '.extraKnownMarketplaces // {} | .[] | select(.source.source == "github") | .source.repo' "$settings")
  installed=$(claude plugin list 2> /dev/null || true)
  while IFS= read -r plugin; do
    [[ -n $plugin ]] || continue
    [[ $installed == *"$plugin"* ]] && continue
    try "plugin $plugin" claude plugin install "$plugin"
  done < <(jq -r '.enabledPlugins // {} | to_entries[] | select(.value == true) | .key' "$settings")
}

# mcp_add <name> [-e K=V ...] -- <cmd> [args...]: user scope, replacing any previous entry.
mcp_add() {
  claude mcp remove -s user "$1" &> /dev/null || true
  try "mcp $1" claude mcp add -s user "$@"
}

install_fff() {
  has fff-mcp && return 0
  local arch asset base tmp want got
  case $(uname -m) in
    x86_64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *)
      warn "fff-mcp: no release for $(uname -m)"
      return 0
      ;;
  esac
  asset=fff-mcp-$arch-unknown-linux-gnu
  base=https://github.com/dmtrKovalenko/fff.nvim/releases/latest/download
  tmp=$(mktemp -d)
  if curl -fsSL -o "$tmp/$asset" "$base/$asset" && curl -fsSL -o "$tmp/$asset.sha256" "$base/$asset.sha256"; then
    read -r want _ < "$tmp/$asset.sha256"
    read -r got _ < <(sha256sum "$tmp/$asset")
    if [[ $want == "$got" ]]; then
      install -Dm755 "$tmp/$asset" "$HOME/.local/bin/fff-mcp"
    else
      warn 'fff-mcp: checksum mismatch, not installed'
    fi
  else
    warn 'fff-mcp: download failed'
  fi
  rm -rf -- "$tmp"
}

step_mcp() {
  has claude || {
    warn 'claude missing, skipping MCP servers'
    return
  }
  local dir
  if has codegraph; then mcp_add codegraph -- codegraph serve --mcp; else warn 'codegraph missing, skipping its MCP server'; fi
  if has headroom; then mcp_add headroom -- headroom mcp serve; else warn 'headroom missing, skipping its MCP server'; fi

  has curl && install_fff
  if has fff-mcp; then mcp_add fff -- fff-mcp; else warn 'fff-mcp missing, skipping its MCP server'; fi

  # patchright: @playwright/mcp running on the patchright fork through npm overrides.
  if has npm; then
    dir=$share/patchright-mcp
    mkdir -p -- "$dir"
    if [[ ! -f $dir/package.json ]]; then
      cat > "$dir/package.json" << 'EOF'
{
  "name": "patchright-mcp-local",
  "private": true,
  "description": "Microsoft @playwright/mcp running on patchright (stealth Playwright fork) via npm overrides",
  "dependencies": { "@playwright/mcp": "0.0.83" },
  "overrides": { "playwright": "npm:patchright@1.64.3", "playwright-core": "npm:patchright-core@1.64.3" }
}
EOF
    fi
    try 'npm install patchright-mcp' npm install --silent --prefix "$dir"
    if [[ -f $dir/node_modules/@playwright/mcp/cli.js ]]; then
      mcp_add patchright -- node "$dir/node_modules/@playwright/mcp/cli.js"
      try 'patchright chromium' "$dir/node_modules/.bin/patchright" install chromium
    fi

    dir=$share/obsidian-hybrid-search/app
    mkdir -p -- "$dir"
    try 'npm install obsidian-hybrid-search' npm install --silent --prefix "$dir" obsidian-hybrid-search
    if [[ -f $dir/node_modules/obsidian-hybrid-search/dist/src/server.js ]]; then
      mcp_add obsidian-hybrid-search \
        -e "OBSIDIAN_VAULT_PATH=$vault" \
        -e 'OBSIDIAN_IGNORE_PATTERNS=.obsidian/**,.claude/**,.claudian/**,.remember/**,Templates/**,*.canvas' \
        -- node "$dir/node_modules/obsidian-hybrid-search/dist/src/server.js"
    fi
  else
    warn 'npm missing, skipping patchright and obsidian-hybrid-search'
  fi
  # rea and morphe-mcp are skipped on purpose: Windows-only / tied to one project.
}

step_finish() {
  cat << EOF

Done. Remaining manual steps:
  1. Run 'claude', then /login (credentials are never copied).
  2. Wait for Nextcloud to finish syncing the vault at $vault, then run the obsidian-hybrid-search reindex.
  3. Check: claude doctor; claude mcp list; claude plugin list; then start a session and confirm the hooks fire.
EOF
}

main() {
  shopt -s nullglob
  IFS=$'\n\t'
  case ${1:-} in
    -h | --help)
      usage
      exit 0
      ;;
    '') ;;
    *) die "unknown option: $1 (try -h)" 2 ;;
  esac
  export PATH="$HOME/.local/bin:$HOME/.bun/bin:$PATH"
  step_packages
  step_uv_tools
  step_bun_globals
  step_deploy
  step_plugins
  step_mcp
  step_finish
}
main "$@"
