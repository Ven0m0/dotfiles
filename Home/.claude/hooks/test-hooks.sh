#!/usr/bin/env bash
# Feeds fixture hook payloads (JSON on stdin, as Claude Code does) to each hook and asserts exit codes
# and output. Tests needing a missing tool (rtk, gitleaks, shellcheck, xmllint) are skipped, not failed.
set -uo pipefail
IFS=$'\n\t' LC_ALL=C

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
has() { command -v -- "$1" &> /dev/null; }
has jq || {
  printf 'test-hooks: jq required\n' >&2
  exit 1
}

pass=0 fail=0 skip=0
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

ok() {
  pass=$((pass + 1))
  printf 'ok   %s\n' "$1"
}
bad() {
  fail=$((fail + 1))
  printf 'FAIL %s\n     %s\n' "$1" "$2"
}
skipped() {
  skip=$((skip + 1))
  printf 'skip %s (%s missing)\n' "$1" "$2"
}

# run <hook> <json>: sets OUT (stdout), ERR (stderr), RC.
run() {
  OUT=$("$here/$1" <<< "$2" 2> "$tmp/err")
  RC=$?
  ERR=$(< "$tmp/err")
}
# expect_rc <name> <rc>
expect_rc() { if ((RC == $2)); then ok "$1"; else bad "$1" "want rc=$2 got rc=$RC; stderr: $ERR"; fi; }
# expect_silent <name>: no stdout and rc 0
expect_silent() { if [[ -z $OUT ]] && ((RC == 0)); then ok "$1"; else bad "$1" "rc=$RC out: $OUT"; fi; }
# expect_jq <name> <jq filter> <want>: filter applied to OUT
expect_jq() {
  local got
  got=$(jq -r "$2" <<< "$OUT" 2> /dev/null)
  if [[ $got == "$3" ]]; then ok "$1"; else bad "$1" "want '$3' got '$got'; out: $OUT"; fi
}
bash_json() { jq -cn --arg c "$1" --arg d "${2:-}" '{tool_name: "Bash", tool_input: {command: $c, timeout: 5000}, cwd: $d}'; }

# --- rtk-advisor -----------------------------------------------------------------------------
if has rtk; then
  run rtk-advisor.sh "$(bash_json "cd /c/x && rg -n 'a|b' . | head -20")"
  expect_jq 'advisor: rewrites cd-prefixed rg with quoted alternation piped to head' \
    '.hookSpecificOutput.updatedInput.command' "cd /c/x && rtk rg -n 'a|b' . | head -20"
  expect_jq 'advisor: keeps other tool_input fields (timeout)' '.hookSpecificOutput.updatedInput.timeout' 5000

  run rtk-advisor.sh "$(bash_json 'git show --stat HEAD 2>&1 | tail -5')"
  expect_jq 'advisor: keeps 2>&1 before the pipe' \
    '.hookSpecificOutput.updatedInput.command' 'rtk git show --stat HEAD 2>&1 | tail -5'

  run rtk-advisor.sh "$(bash_json 'rg -n foo . | wc -l')"
  expect_jq 'advisor: no rewrite when a later stage computes' '.hookSpecificOutput.updatedInput // "none"' none
  expect_jq 'advisor: advises dropping the pipe' '.hookSpecificOutput.additionalContext' \
    '[rtk-advisor] Piping disables rtk on every non-final stage. Drop the pipe - rtk already truncates/filters: rg -n foo .'

  run rtk-advisor.sh "$(bash_json 'echo $(rg foo) | head')"
  expect_jq 'advisor: no rewrite for command substitution' '.hookSpecificOutput.updatedInput // "none"' none

  run rtk-advisor.sh "$(jq -cn '{tool_name: "Read", tool_input: {file_path: "/x"}}')"
  expect_silent 'advisor: ignores non-Bash tools'

  run rtk-advisor.sh "$(bash_json 'rtk gain --history | head -5')"
  expect_silent 'advisor: silent when first stage is already rtk'

  run rtk-advisor.sh "$(bash_json 'git status')"
  expect_silent 'advisor: silent for commands rtk hook already rewrites'

  run rtk-advisor.sh 'not json'
  expect_rc 'advisor: fails open on bad input' 0
else
  skipped 'rtk-advisor cases' rtk
fi

# --- guard-secrets ---------------------------------------------------------------------------
run guard-secrets.sh "$(bash_json 'ls -la')"
expect_rc 'secrets: non-git command passes' 0
run guard-secrets.sh 'not json'
expect_rc 'secrets: bad input fails open' 0

if has gitleaks && has git; then
  repo="$tmp/repo"
  git init -q "$repo"
  git -C "$repo" config user.email t@example.invalid
  git -C "$repo" config user.name t
  printf 'hello\n' > "$repo/clean.txt"
  git -C "$repo" add clean.txt
  run guard-secrets.sh "$(bash_json 'git commit -m clean' "$repo")"
  expect_rc 'secrets: secret-free commit passes' 0

  # Built at runtime so this file itself never contains a token-shaped string.
  printf 'token=%s%s\n' 'ghp_' 'xK3mQ9vB2nL7wR5tY8uP1eA4sD6fG0hJ2cZ8' > "$repo/leak.txt"
  git -C "$repo" add leak.txt
  run guard-secrets.sh "$(bash_json 'git commit -m leak' "$repo")"
  expect_rc 'secrets: staged secret blocks commit' 2
else
  skipped 'guard-secrets commit cases' gitleaks
fi

# --- validate-edit ---------------------------------------------------------------------------
edit_json() { jq -cn --arg f "$1" '{tool_name: "Edit", tool_input: {file_path: $f}}'; }

run validate-edit.sh "$(edit_json "$tmp/missing.sh")"
expect_rc 'validate: missing file passes' 0
printf 'x\n' > "$tmp/notes.unknown"
run validate-edit.sh "$(edit_json "$tmp/notes.unknown")"
expect_rc 'validate: unknown extension passes' 0

if has shellcheck; then
  printf '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%%s\\n" "$HOME"\n' > "$tmp/good.sh"
  run validate-edit.sh "$(edit_json "$tmp/good.sh")"
  expect_rc 'validate: clean shell script passes' 0
  printf '#!/usr/bin/env bash\necho $1\n' > "$tmp/bad.sh"
  run validate-edit.sh "$(edit_json "$tmp/bad.sh")"
  expect_rc 'validate: unquoted variable fails shellcheck' 2
else
  skipped 'validate shell cases' shellcheck
fi

if has xmllint; then
  printf '<a><b></a>\n' > "$tmp/bad.xml"
  run validate-edit.sh "$(edit_json "$tmp/bad.xml")"
  expect_rc 'validate: malformed XML fails' 2
else
  skipped 'validate xml case' xmllint
fi

printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
((fail == 0))
