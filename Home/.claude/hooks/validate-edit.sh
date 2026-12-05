#!/usr/bin/env bash
# PostToolUse validator for Edit/Write/MultiEdit. Routes the edited file by extension:
#   .sh/.bash       shellcheck -S style -x
#   .py/.pyi        ruff format, then ruff check --fix
#   .rs             rustfmt on the file (never cargo fmt)
#   .json/.jsonc    biome check --write
#   .yaml/.yml      yq eval parse
#   .xml and dialects  xmllint well-formedness (if installed)
# Safe fixes are applied in place. Anything left unfixed goes to stderr with exit 2, which feeds the
# diagnostic back to Claude. Missing tools are skipped silently.
# No `set -e`: a failing check must not crash the hook.
set -uo pipefail
IFS=$'\n\t' LC_ALL=C

has() { command -v -- "$1" &> /dev/null; }

# Emit a diagnostic and exit 2, the code that feeds stderr back to Claude.
fail() {
  printf '%s:\n%s\n' "$1" "$2" >&2
  exit 2
}

# Nearest ancestor directory containing $2, searched upward from the edited file $1 (no cwd dependence).
find_ancestor() {
  local dir
  dir=$(dirname -- "$1")
  while :; do
    if [[ -e $dir/$2 ]]; then
      printf '%s' "$dir/$2"
      return 0
    fi
    [[ $dir == / || $dir == . ]] && return 1
    dir=$(dirname -- "$dir")
  done
}

has jq || exit 0
payload=$(cat) || exit 0
[[ -n $payload ]] || exit 0
file=$(jq -r '.tool_input.file_path // ""' <<< "$payload" 2> /dev/null) || exit 0
[[ -n $file && -f $file ]] || exit 0

ext=${file##*.}
[[ $file == *.* ]] || exit 0
ext=${ext,,}

case $ext in
  sh | bash)
    has shellcheck || exit 0
    out=$(shellcheck -S style -x -- "$file" 2>&1) || fail shellcheck "$out"
    ;;
  py | pyi)
    has ruff || exit 0
    ruff format -- "$file" &> /dev/null
    out=$(ruff check --fix --output-format concise -- "$file" 2>&1) || fail ruff "$out"
    ;;
  rs)
    has rustfmt || exit 0
    # Bare rustfmt assumes edition 2015, so read it from the nearest Cargo.toml.
    # shortcut: `edition.workspace = true` is not resolved and falls back to 2021, upgrade if a workspace needs it.
    edition=2021
    if cargo_toml=$(find_ancestor "$file" Cargo.toml); then
      re_ed='^[[:space:]]*edition[[:space:]]*=[[:space:]]*"([0-9]{4})"'
      while IFS= read -r line; do
        if [[ $line =~ $re_ed ]]; then
          edition=${BASH_REMATCH[1]}
          break
        fi
      done < "$cargo_toml"
    fi
    out=$(rustfmt --edition "$edition" -- "$file" 2>&1) || fail rustfmt "$out"
    ;;
  json | jsonc)
    has biome || exit 0
    flags=(check --write --colors=off --log-level=error --max-diagnostics=10
      --formatter-enabled=true --linter-enabled=true --assist-enabled=false --files-ignore-unknown=true)
    # A repo shipping its own biome.json owns its style; only impose house style where none is set.
    if ! find_ancestor "$file" biome.json &> /dev/null && ! find_ancestor "$file" biome.jsonc &> /dev/null; then
      flags+=(--indent-style=space --indent-width=2 --line-width=120)
    fi
    out=$(biome "${flags[@]}" "$file" 2>&1) || fail biome "$out"
    ;;
  yaml | yml)
    has yq || exit 0
    out=$(yq eval '.' -- "$file" 2>&1 > /dev/null) || fail yq "$out"
    ;;
  xml | xaml | csproj | vbproj | props | targets | resx | nuspec | config | manifest)
    has xmllint || exit 0
    # --nonet: never fetch a DTD over the network; no entity expansion either.
    out=$(xmllint --noout --nonet -- "$file" 2>&1) || fail "XML not well-formed: $file" "$out"
    ;;
  *) ;;
esac
exit 0
