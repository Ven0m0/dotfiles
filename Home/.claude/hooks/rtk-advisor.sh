#!/usr/bin/env bash
# PreToolUse advisor for rtk-hostile command shapes. Never blocks.
#
# `rtk hook claude` rewrites what it can but refuses pipelines, command substitution
# ($(...), backticks, <(...)) and a `timeout N` prefix. This hook:
#   - rewrites the first stage itself for `cmd | head/tail` pipelines (rtk's hook emits nothing for
#     pipes, so there is no conflicting updatedInput);
#   - otherwise adds advisory context naming the rtk equivalent.
# Every rewrite decision is delegated to `rtk hook check`.
# No `set -e`: a failing check must not crash the hook.
set -uo pipefail
IFS=$'\n\t' LC_ALL=C

has() { command -v -- "$1" &> /dev/null; }
has jq && has rtk || exit 0
payload=$(cat) || exit 0
tool=$(jq -r '.tool_name // ""' <<< "$payload" 2> /dev/null) || exit 0
[[ $tool == Bash ]] || exit 0
cmd=$(jq -r '.tool_input.command // ""' <<< "$payload" 2> /dev/null) || exit 0
[[ $cmd =~ [^[:space:]] ]] || exit 0

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  printf '%s' "${s%"${s##*[![:space:]]}"}"
}

# rtk hook check prints the rewritten command on stdout only when a rewrite exists (its banner goes
# to stderr). An already-rtk command comes back unchanged; that is not a rewrite.
rtk_rewrite() {
  local out
  out=$(rtk hook check -- "$1" 2> /dev/null) || true
  out=$(trim "$out")
  [[ -n $out && $out != "$(trim "$1")" ]] || return 1
  printf '%s' "$out"
}

# Quote-aware split on a single `|` into STAGES: `rg -n 'a|b'` must not be cut and `||` stays inside
# its stage. Returns 1 on unbalanced quotes so callers never act on a misparse.
split_pipeline() {
  local s=$1 i c quote='' cur=''
  STAGES=()
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    if [[ $c == "\\" && $quote != "'" && $((i + 1)) -lt ${#s} ]]; then
      cur+=$c${s:i+1:1}
      ((i++))
    elif [[ -n $quote ]]; then
      [[ $c == "$quote" ]] && quote=''
      cur+=$c
    elif [[ $c == '"' || $c == "'" ]]; then
      quote=$c
      cur+=$c
    elif [[ $c == '|' ]]; then
      if [[ ${s:i+1:1} == '|' ]]; then
        cur+='||'
        ((i++))
      else
        STAGES+=("$cur")
        cur=''
      fi
    else
      cur+=$c
    fi
  done
  [[ -z $quote ]] || return 1
  STAGES+=("$cur")
}

messages=()

# Command substitution disables rtk for the whole command in the real hook, though `rtk hook check`
# misreports it as rewritten. Check it first but do not return early: a pipeline deserves its own advice.
re_subst='\$\(|`|<\(|>\('
if [[ $cmd =~ $re_subst ]]; then
  messages+=('Command substitution ($(...), backtick, <(...)) disables rtk for the whole command. Split into separate tool calls so each can be rtk-filtered.')
fi

# rtk already handles this command (env/sudo-prefixed, &&/||/; chained, etc).
if ((${#messages[@]} == 0)) && rtk_rewrite "$cmd" > /dev/null; then
  exit 0
fi

# timeout N cmd: strip the prefix and re-check.
re_timeout='^[[:space:]]*timeout[[:space:]]+[^[:space:]]+[[:space:]]+(.+)$'
if [[ $cmd =~ $re_timeout ]]; then
  rest=${BASH_REMATCH[1]}
  if rtk_rewrite "$rest" > /dev/null; then
    messages+=("'timeout N cmd' is not an rtk transparent wrapper. Use the Bash tool's own timeout parameter and run: $rest")
  fi
fi

# Pipelines: rtk refuses the whole command. When every later stage is a plain head/tail (display-only
# truncation) rewrite the first stage in place. Other tails (wc, grep, sort, awk) would compute on
# rtk-reformatted output, so those only get advice.
if [[ $cmd == *'|'* ]] && split_pipeline "$cmd" && ((${#STAGES[@]} > 1)); then
  first=${STAGES[0]}
  redirect=''
  re_redir='[[:space:]]*2>&1[[:space:]]*$'
  if [[ $first =~ $re_redir ]]; then
    redirect=' 2>&1'
    first=${first%"${BASH_REMATCH[0]}"}
  fi
  first=$(trim "$first")
  rewritten=''
  [[ -z $first ]] || rewritten=$(rtk_rewrite "$first") || rewritten=''
  re_tail='^[[:space:]]*(head|tail)([[:space:]]+-[nc][[:space:]]*[+-]?[0-9]+|[[:space:]]+-[0-9]+)?[[:space:]]*$'
  display_only=1
  tails=''
  for stage in "${STAGES[@]:1}"; do
    [[ $stage =~ $re_tail ]] || display_only=0
    tails+="|$stage"
  done
  if [[ -n $rewritten ]] && ((display_only)) && ((${#messages[@]} == 0)) && [[ $cmd != *$'\n'* ]]; then
    # Keep every other tool_input field (timeout, run_in_background, ...).
    jq -cn --argjson payload "$payload" --arg c "$rewritten$redirect $tails" '
      {hookSpecificOutput: {hookEventName: "PreToolUse",
        permissionDecisionReason: "rtk-advisor pipe rewrite",
        updatedInput: ($payload.tool_input | .command = $c)}}'
    exit 0
  fi
  if [[ -n $rewritten ]]; then
    messages+=("Piping disables rtk on every non-final stage. Drop the pipe - rtk already truncates/filters: $first")
  fi
fi

((${#messages[@]} > 0)) || exit 0
jq -cn --arg c "[rtk-advisor] ${messages[*]}" \
  '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $c}}'
exit 0
