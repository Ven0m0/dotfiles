#!/usr/bin/env bash
# Runs actionlint, ghalint, and action-validator over every GitHub Actions workflow and composite action.
# Tools are resolved through mise ('mise exec <tool>@latest --'), so they install on first use.
# ghalint reads .ghalint.yaml from the repo root, hence the cd. Exits 1 when any linter reports a finding.
# Usage: check-workflows.sh [repo-root]   (default: current directory)
set -euo pipefail

root="${1:-.}"
root="$(cd -- "${root}" && pwd)"
cd -- "${root}"
[[ -d .github ]] || {
  printf 'No .github directory under %s\n' "${root}" >&2
  exit 1
}

mapfile -t files < <(find .github -type f \( -name '*.yml' -o -name '*.yaml' \) \
  \( -path '*/workflows/*' -o -path '*/actions/*' \) | sort)
((${#files[@]})) || {
  printf 'No workflow or action files found under %s/.github\n' "${root}" >&2
  exit 1
}

failed=0

# usage: run_linter <label> <tool> <command...>
run_linter() {
  local label="$1" tool="$2" out status=0
  shift 2
  out="$(mise exec "${tool}@latest" -- "$@" 2>&1)" || status=$?
  out="$(grep -v '^mise WARN' <<< "${out}" || true)"
  if ((status == 0)); then
    printf '[PASS] %s\n' "${label}"
  else
    failed=1
    printf '[FAIL] %s\n' "${label}"
    [[ -z ${out} ]] || sed 's/^/    /' <<< "${out}"
  fi
}

# -oneline gives one finding per line; the default multi-line snippets are too long to scan
run_linter actionlint actionlint actionlint -oneline
run_linter ghalint ghalint ghalint run
# action-validator takes exactly one file per call
for file in "${files[@]}"; do
  run_linter "action-validator ${file}" action-validator action-validator "${file}"
done

exit "${failed}"
