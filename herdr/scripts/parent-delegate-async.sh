#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s <child-pane> "<prompt>"\n' "$0" >&2
  printf '       %s --collect <result-id> <child-pane> "<prompt>"\n' "$0" >&2
  exit 2
}

fail() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

valid_workspace() {
  [[ "$1" =~ ^[[:alnum:]_.-]+$ ]]
}

valid_pane() {
  [[ "$1" =~ ^[[:alnum:]_.-]+:[[:alnum:]_.-]+$ ]]
}

valid_result_id() {
  local LC_ALL=C
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]]
}

collect_id=''
if [ "${1:-}" = --collect ]; then
  [ "$#" -eq 4 ] || usage
  valid_result_id "$2" || usage
  collect_id="$2"
  shift 2
fi
[ "$#" -eq 2 ] || usage

target="$1"
prompt="$2"
parent_pane="${HERDR_PANE_ID:-}"
workspace="${HERDR_WORKSPACE_ID:-}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/scope.sh
source "$script_dir/lib/scope.sh"
child_script="$script_dir/child-return-result.sh"

valid_pane "$target" || usage
valid_pane "$parent_pane" || fail 'HERDR_PANE_ID must be a valid pane ID'
valid_workspace "$workspace" || fail 'HERDR_WORKSPACE_ID must be a valid workspace ID'
[ "${parent_pane%%:*}" = "$workspace" ] || fail 'HERDR_PANE_ID must belong to HERDR_WORKSPACE_ID'
[ -n "$prompt" ] || usage
[ "${HERDR_ENV:-}" = 1 ] || fail 'HERDR_ENV must be 1'
command -v herdr >/dev/null 2>&1 || fail 'herdr is required'
if [ -z "$collect_id" ]; then
  [ -x "$child_script" ] || fail 'child-return-result.sh is required'
fi

# Scope check before any lookup or write. Same-workspace delegation stays as
# it was; a cross-workspace edge is classified from server state and grants.
target_workspace="${target%%:*}"
[ "$target" != "$parent_pane" ] || scope_reject self-pane
if [ "$target_workspace" != "$workspace" ]; then
  scope_require "$workspace" "$target_workspace"
fi

if [ -n "$collect_id" ]; then
  # This mode needs no return command in the child and no lookup of the parent.
  # The baseline for parent-collect-result.sh is taken before this call.
  delegation_prompt="${prompt}

Result delivery: the parent will read the final response in this pane. Do not run a command, write a file, or contact another pane to deliver the result.
The result ID for this request is ${collect_id}.
Write your final response in exactly the form below, replacing each placeholder with that ID or one status. Use completed if the task is complete, or blocked if you cannot finish. After body:, write the non-empty result or the reason you are blocked, then end with the result_end line. Do not quote or fence the result, do not emit either marker line anywhere else, and do not write anything after the result_end line.

result_id: <result-id>
status: <completed|blocked>
body:
<result>
result_end: <result-id>"
  exec herdr agent prompt "$target" "$delegation_prompt"
fi

# Best-effort display name for the parent pane, matching what Herdr shows on
# the pane border: manual label first, then detected agent kind. Cosmetic only;
# any lookup failure falls back to the bare pane ID. -I keeps the caller's cwd
# out of sys.path so a repo-local json.py cannot shadow the stdlib import.
display_name="$parent_pane"
if command -v python3 >/dev/null 2>&1; then
  pane_json="$(herdr pane get "$parent_pane" 2>/dev/null)" || pane_json=''
  if [ -n "$pane_json" ]; then
    name="$(printf '%s' "$pane_json" | python3 -I -c '
import json, sys
try:
    pane = json.load(sys.stdin)["result"]["pane"]
    print(pane.get("label") or pane.get("agent") or "")
except Exception:
    pass
' 2>/dev/null)" || name=''
    if [ -n "$name" ]; then
      display_name="$parent_pane ($name)"
    fi
  fi
fi

delegation_prompt="${prompt}

Direct parent pane for result return: ${display_name}
Return the final status and body with this helper, using completed or blocked as the status:
\"${child_script}\" \"${parent_pane}\" <completed|blocked> \"<body>\""

exec herdr agent prompt "$target" "$delegation_prompt"
