#!/usr/bin/env bash
# PreToolUse (Bash): block git commit / git push when gitleaks finds a secret.
# Exit 2 = block (stderr goes to Claude). Any other failure fails open with a warning.
# No `set -e`: a failing check must not crash the hook.
set -uo pipefail
IFS=$'\n\t' LC_ALL=C

has() { command -v -- "$1" &> /dev/null; }
warn() { printf 'guard-secrets: %s\n' "$*" >&2; }

has jq || {
  warn 'jq not on PATH, skipping scan'
  exit 0
}
payload=$(cat) || exit 0
cmd=$(jq -r '.tool_input.command // ""' <<< "$payload" 2> /dev/null) || exit 0
re_git='(^|[^[:alnum:]_-])git[[:space:]]+(-[^[:space:]]+[[:space:]]+)*(commit|push)([^[:alnum:]_]|$)'
[[ $cmd =~ $re_git ]] || exit 0
kind=${BASH_REMATCH[3]}
cwd=$(jq -r '.cwd // empty' <<< "$payload" 2> /dev/null)
[[ -n $cwd ]] || cwd=$PWD

has gitleaks || {
  warn 'gitleaks not on PATH, skipping scan'
  exit 0
}
git -C "$cwd" rev-parse --git-dir &> /dev/null || exit 0

# 77 = leaks found, so a runtime error (exit 1) is not mistaken for a secret.
base=(--no-banner --redact --exit-code 77)
runs=()
if [[ $kind == commit ]]; then
  runs+=(--staged)
  # shortcut: a chained `git add x && git commit` stages after this hook runs, so also scan the
  # unstaged diff then; new untracked files stay uncovered. Upgrade: wrap git via a real pre-commit hook.
  re_stage='git[[:space:]]+add([^[:alnum:]_]|$)|commit[^|;&]*[[:space:]]-[[:alnum:]_]*a'
  [[ $cmd =~ $re_stage ]] && runs+=(--pre-commit)
else
  git -C "$cwd" rev-parse --abbrev-ref '@{upstream}' &> /dev/null || exit 0 # no upstream to diff against
  runs+=('--log-opts=@{upstream}..HEAD')
fi

for mode in "${runs[@]}"; do
  out=$(gitleaks git "$mode" "${base[@]}" "$cwd" 2>&1)
  rc=$?
  if ((rc == 77)); then
    printf 'guard-secrets: gitleaks found a possible secret, blocking git %s.\n%s\n' "$kind" "$out" >&2
    exit 2
  fi
  ((rc == 0)) || warn "gitleaks failed (exit $rc), not blocking"$'\n'"$out"
done
exit 0
