#!/usr/bin/env bash
# shopt.sh - shell script compiler: concat, preprocess, format, minify
# shellcheck enable=all shell=bash source-path=SCRIPTDIR
set -euo pipefail

# --- std helpers (canonical, identical in every bin script; tests/test_bin_helpers.py) ---
has() { command -v -- "$1" &> /dev/null; }
log() { printf '\e[34m::\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31mERROR:\e[0m %s\n' "$1" >&2 && exit "${2:-1}"; }
# --- end std helpers ---

usage() {
  cat << 'EOF'
Usage: shopt [-rfmscCh] [-o FILE] [-p PERM] [-e EXT] [-V VARIANT] <file_or_dir>
Mode:       -c,--compile (concat+preprocess) -C,--concat (concat only)
Processing: -r,--recursive -f,--format -m,--minify -s,--strip -v,--variants
Output:     -o,--output -p,--permission -F,--force -d,--debug
Filter:     -e,--extensions -w,--whitelist -x,--regex
Examples: 
  shopt script.sh
  shopt -m script.sh
  shopt -c -o build/app -V bash,zsh src/
EOF
  exit 0
}

declare -a files variants=() extensions=() whitelist=()
recursive=0 format=1 minify=0 strip=0 force=0 compile=0 concat=0 debug=0
output="" perm="u+x" regex="" target=""

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -r | --recursive) recursive=1 ;;
      -f | --format) format=1 ;;
      -m | --minify) minify=1 format=1 ;;
      -s | --strip) strip=1 ;;
      -c | --compile) compile=1 ;;
      -C | --concat) concat=1 ;;
      -d | --debug) debug=1 ;;
      -o | --output)
        output="$2"
        shift
        ;;
      -p | --permission)
        perm="$2"
        shift
        ;;
      -e | --extensions)
        IFS=',' read -ra extensions <<< "$2"
        shift
        ;;
      -w | --whitelist)
        IFS=',' read -ra whitelist <<< "$2"
        shift
        ;;
      -x | --regex)
        regex="$2"
        shift
        ;;
      -V | --variants)
        IFS=',' read -ra variants <<< "$2"
        shift
        ;;
      -F | --force) force=1 ;;
      -h | --help) usage ;;
      -*) die "Unknown option: $1" ;;
      *) break ;;
    esac
    shift
  done
  [[ $# -gt 0 ]] || die "No file/dir specified"
  target="$1"
  ((${#extensions[@]} > 0)) || extensions=(sh bash)
  ((${#variants[@]} > 0)) || variants=(bash)
}

# Check tools and resolve the file list from $target and the mode flags.
collect_files() {
  local cmd
  for cmd in shfmt shellharden shellcheck awk; do
    has "$cmd" || die "Missing: $cmd"
  done
  if ((compile || concat)); then
    [[ ! -d $target ]] && die "Compile/concat mode needs directory"
    files=()
  elif [[ -d $target ]]; then
    ((recursive == 0)) && die "Use -r for directories"
    mapfile -d '' files < <(find "$target" -type f \( -name '*.sh' -o -name '*.bash' \) -print0)
  else
    files=("$target")
  fi
  ((${#files[@]} == 0 && ! compile && ! concat)) && {
    log "No scripts found"
    exit 0
  }
  [[ ${#files[@]} -gt 1 && -n $output && $output != - ]] && ((! compile && ! concat)) && die "Multiple files require -c/--compile"
  return 0
}

# Strip comments/blank lines from stdin, keep shebang
strip_comments() {
  awk '
NR==1 && /^#!/ { print; next }
!/^#/ { hdr=1 }
! hdr { next }
/^[[:space:]]*#/ { next }
{ gsub(/[[:space:]]+#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if(length) print }
'
}

# Awk-based preprocessor: handles #ifdef SHELL_IS_<VARIANT>
# Syntax: #ifdef VAR / #ifndef VAR / #else / #endif
preprocess_shell() {
  local in="$1" out="$2" def="$3"
  awk -v def="$def" '
    BEGIN { active = 1; depth = 0 }
    /^[[:space:]]*#ifdef[[:space:]]+/ {
      var=$0; sub(/^[[:space:]]*#ifdef[[:space:]]+/, "", var); sub(/[[:space:]]+$/, "", var)
      stack[++depth] = active
      active = active && (var == def)
      next
    }
    /^[[:space:]]*#ifndef[[:space:]]+/ {
      var=$0; sub(/^[[:space:]]*#ifndef[[:space:]]+/, "", var); sub(/[[:space:]]+$/, "", var)
      stack[++depth] = active
      active = active && (var != def)
      next
    }
    /^[[:space:]]*#else[[:space:]]*$/ {
      if (depth > 0 && stack[depth]) active = !active
      next
    }
    /^[[:space:]]*#endif[[:space:]]*$/ {
      if (depth > 0) active = stack[depth--]
      next
    }
    { if (active) print }
  ' "$in" > "$out"
}

# Minify: strip comments (except copyright/license in first 10 lines), normalize function syntax
minify_enhanced() {
  local in="$1" out="$2"
  sed -E '
    /^#!/d
    /^[[:space:]]*#/ {
      1,10 {
        /Copyright|License/ !d
        b
      }
      d
    }
    s/^[[:space:]]*function[[:space:]]+([a-zA-Z0-9_]+)[[:space:]]*\{/\1(){/g
    s/[[:space:]]+#[[:space:]]*[a-zA-Z0-9 ]*$//
    s/^[[:space:]]+//
    s/[[:space:]]+$//
    /^$/d
  ' "$in" > "$out"
  sed -i -e '/^:[[:space:]]*'"'"'/,/^'"'"'/d' -e '/^#[[:space:]]*[-─]{5,}/d' "$out" 2> /dev/null || :
}

# Concatenate files from base directory, respecting whitelist/exclusions
concat_files() {
  local base="$1" out="$2" rx="$5"
  local -n exts="$3" wlist="$4"
  : > "$out"

  local -a name_args=()
  for ext in "${exts[@]}"; do
    ((${#name_args[@]} > 0)) && name_args+=("-o")
    name_args+=("-name" "*.$ext")
  done
  ((${#name_args[@]} == 0)) && return 0

  for dirpath in "$base"/*/; do
    dirpath="${dirpath%/}"
    local dname="${dirpath##*/}"
    [[ $dname == *__* ]] && continue
    if [[ ${#wlist[@]} -gt 0 ]]; then
      local found=0
      for w in "${wlist[@]}"; do
        [[ $dname == "$w" ]] && {
          found=1
          break
        }
      done
      ((found == 0)) && continue
    fi
    [[ -n $rx && ! $dirpath =~ $rx ]] && continue

    log "Concat: $dname"
    local -a excl_args=()
    [[ -f $dirpath/__EXCLUDE_FILES ]] && while IFS= read -r xf; do
      [[ -n $xf ]] && excl_args+=("!" "-path" "$xf")
    done < "$dirpath/__EXCLUDE_FILES"

    find "$dirpath" -type f "${excl_args[@]}" \
      ! -path "*__*" ! -path "*_PLACEHOLDER*" \
      \( "${name_args[@]}" \) -print0 2> /dev/null \
      | xargs -0 -r cat -- >> "$out"
  done
}

# Optimize single file: normalize, format, lint
optimize() {
  local f="$1" content out_target="$f"
  [[ -n $output ]] && {
    [[ $output == - ]] && out_target="" || out_target="$output"
    [[ -f $out_target && $force -eq 0 && $out_target != "$f" ]] && {
      read -rp "Overwrite $out_target? [y/N] " ans
      [[ ${ans,,} != y* ]] && return 0
    }
  }
  content=$(< "$f")
  ((strip)) && content=$(strip_comments <<< "$content")
  # Normalize patterns with sed (combined for efficiency)
  content=$(sed -E '
    s/\|\| true/|| :/g
    s/[[:space:]]*\(\)[[:space:]]*\{/(){/g
    s/>\/dev\/null[[:space:]]+2>&1/\&>\/dev\/null/g
    s/>\/dev\/null[[:space:]]+2>\&1/\&>\/dev\/null/g
  ' <<< "$content")

  # Format with shfmt
  if ((format)); then
    local -a opts=(-ln bash -bn -i 2 -s)
    ((minify)) && opts+=(-mn)
    content=$(shfmt "${opts[@]}" <<< "$content")
  fi

  [[ -z $out_target ]] && {
    printf '%s' "$content"
    return 0
  }

  # Apply shellharden + shellcheck
  local tmp
  tmp=$(mktemp)
  printf '%s' "$content" > "$tmp"
  shellharden --replace "$tmp" &> /dev/null || :
  shellcheck -a -x -s bash -f diff "$tmp" 2> /dev/null | patch -Np1 "$tmp" &> /dev/null || :
  cat "$tmp" > "$out_target"
  rm -f "$tmp"
  chmod "$perm" "$out_target"
  log "✓ $out_target"
}

# Compile variants: concat → preprocess → minify
compile_variants() {
  local base="$target"
  [[ -z $output ]] && die "Compile mode requires -o/--output"
  local out_base="${output%. sh}"
  out_base="${out_base%.bash}"
  local tmp_concat
  tmp_concat=$(mktemp)
  log "Concatenating files from $base"
  concat_files "$base" "$tmp_concat" extensions whitelist "$regex"
  for var in "${variants[@]}"; do
    local VAR="${var^^}" var_lo="${var,,}"
    log "Compiling variant: $VAR"
    local tmp_proc tmp_mini
    tmp_proc=$(mktemp)
    tmp_mini=$(mktemp)
    preprocess_shell "$tmp_concat" "$tmp_proc" "SHELL_IS_${VAR}"
    minify_enhanced "$tmp_proc" "$tmp_mini"
    local final="${out_base}.${var_lo}"
    mv "$tmp_mini" "$final"
    rm -f "$tmp_proc"
    chmod "$perm" "$final"
    log "✓ $final"
    ((debug)) && {
      cp "$tmp_concat" "${final}.debug"
      log "Debug: ${final}.debug"
    }
  done
  rm -f "$tmp_concat"
}

# Optimize every collected file, then lint-patch the written outputs in one pass
optimize_all() {
  local f out_target
  local -a out_files=()
  for f in "${files[@]}"; do
    optimize "$f"

    # Collect the output target path
    out_target="$f"
    [[ -n $output ]] && {
      [[ $output == - ]] && out_target="" || out_target="$output"
    }
    [[ -n $out_target ]] && out_files+=("$(realpath "$out_target")")
  done

  if ((${#out_files[@]} > 0)); then
    shellcheck -a -x -s bash -f diff "${out_files[@]}" 2> /dev/null | patch -p1 -d / &> /dev/null || :
  fi
}

main() {
  shopt -s nullglob globstar
  IFS=$'\n\t'
  export LC_ALL=C
  [[ $# -eq 0 ]] && usage
  parse_args "$@"
  collect_files
  if ((compile)); then
    compile_variants
  elif ((concat)); then
    [[ -z $output ]] && die "Concat mode requires -o/--output"
    log "Concatenating files from $target"
    concat_files "$target" "$output" extensions whitelist "$regex"
    log "✓ $output"
  else
    optimize_all
  fi
}
main "$@"
