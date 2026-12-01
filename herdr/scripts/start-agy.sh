#!/usr/bin/env bash
# Start Antigravity CLI (`agy`) in an existing Herdr pane with session-only
# workspace trust (`--settings '{"trustedWorkspaces":["<realpath>"]}'`), without
# ever modifying `~/.gemini/antigravity-cli/settings.json`.
#
# Sequence: argument and flag checks, caller pinning and delegation-scope check
# (`lib/scope.sh`), pane cwd lookup and realpath normalization, read-only check
# of `settings.json`, evaluation of explicit trust boundaries, `--settings`
# collision check, `herdr agent start --kind agy`, and bounded readiness wait.
#
# Unconditional auto-trust is never performed. When the pane's normalized
# working directory is not already listed in `settings.json`, the launcher
# stops fail closed unless one explicit trust basis authorizes session trust:
#
#   --trust-workspace        explicit human-consented trust for this launch
#   --trust-under <dir>      allowed root directory (repeatable; `/` refused)
#   --trust-parent-worktree  linked git worktree root whose main repository
#                            root is already trusted in `settings.json`
#
# `--dangerously-skip-permissions` (and its single-dash Go flag form) is always
# refused. Callers keep pane renaming, prompting, and pane/workspace lifecycle.
#
# Output on stderr: `agy-launch:` before `herdr agent start`, or `agy-trust:`
# / `ERROR:` / `scope-reject:` on refusal or failure.
#
# Exit status: 0 started and ready; 1 validation, trust refusal, settings
# conflict, launch, or readiness failure; 2 usage; 3 delegation scope reject.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/scope.sh
source "$script_dir/lib/scope.sh"
# shellcheck source=lib/agy-trust.sh
source "$script_dir/lib/agy-trust.sh"

default_timeout_ms=60000
# `herdr agent start` refuses a longer bounded wait.
max_timeout_ms=300000

usage() {
  printf 'Usage: %s <pane-id> <agent-name> [options] [-- <agy-args>...]\n' "$0" >&2
  printf '\nStarts Antigravity CLI (`agy`) in an existing Herdr pane without editing\n' >&2
  printf '`~/.gemini/antigravity-cli/settings.json`.\n' >&2
  printf '  --trust-workspace        Authorize session-only `trustedWorkspaces` for\n' >&2
  printf '                           this pane (requires explicit human consent;\n' >&2
  printf '                           see herdr/SKILL.md).\n' >&2
  printf '  --trust-under <dir>      Authorize session-only trust only when the\n' >&2
  printf '                           pane'\''s normalized directory is inside <dir>\n' >&2
  printf '                           (repeatable; `/` is refused).\n' >&2
  printf '  --trust-parent-worktree  Authorize session-only trust only when the\n' >&2
  printf '                           pane'\''s normalized directory is a linked git\n' >&2
  printf '                           worktree root whose main repository root is\n' >&2
  printf '                           already trusted in `settings.json`.\n' >&2
  printf '  --timeout <ms>           Bounded start and readiness wait (default %s,\n' "$default_timeout_ms" >&2
  printf '                           max %s).\n' "$max_timeout_ms" >&2
  printf '  --                       Forward remaining arguments to `agy`.\n' >&2
  printf '                           `--dangerously-skip-permissions` is refused;\n' >&2
  printf '                           `--settings` conflicts with session trust\n' >&2
  printf '                           injection.\n' >&2
  exit 2
}

fail() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

refuse_trust() {
  printf 'agy-trust: %s\n' "$1" >&2
  exit 1
}

valid_workspace() {
  [[ "$1" =~ ^[[:alnum:]_.-]+$ ]]
}

valid_pane() {
  [[ "$1" =~ ^[[:alnum:]_.-]+:[[:alnum:]_.-]+$ ]]
}

valid_timeout() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  [ "${#1}" -le 9 ] || return 1
  [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le "$max_timeout_ms" ]
}

case "${1:-}" in
  -h | --help)
    usage
    ;;
esac

[ "$#" -ge 2 ] || usage
pane="$1"
agent_name="$2"
shift 2

trust_workspace=0
trust_parent_worktree=0
trust_under_raw=()
timeout="$default_timeout_ms"
agy_args=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --trust-workspace)
      trust_workspace=1
      shift
      ;;
    --trust-under)
      [ "$#" -ge 2 ] || usage
      [ -n "$2" ] || usage
      trust_under_raw+=("$2")
      shift 2
      ;;
    --trust-parent-worktree)
      trust_parent_worktree=1
      shift
      ;;
    --timeout)
      [ "$#" -ge 2 ] || usage
      [ -n "$2" ] || usage
      timeout="$2"
      shift 2
      ;;
    --)
      shift
      agy_args=("$@")
      break
      ;;
    *)
      usage
      ;;
  esac
done

valid_pane "$pane" || fail 'pane must be a pane ID'
[[ "$agent_name" =~ ^[[:alnum:]_.-]+$ ]] || fail 'agent name must match [A-Za-z0-9_.-]+'
valid_timeout "$timeout" || fail "timeout must be a whole number of milliseconds in 1..$max_timeout_ms"
timeout="$((10#$timeout))"

args_state='ok'
if [ "${#agy_args[@]}" -gt 0 ]; then
  args_state="$(agy_trust_inspect_args "${agy_args[@]}")"
fi
case "$args_state" in
  ok | has-settings) ;;
  multiline-arg)
    fail 'agy arguments must be single-line tokens (herdr agent start rejects newlines)'
    ;;
  forbidden-flag)
    refuse_trust '--dangerously-skip-permissions は使用できません。ツール実行承認の迂回は非対応です。'
    ;;
  invalid-settings)
    refuse_trust '--settings の値が欠落または空です（invalid-settings）。'
    ;;
  duplicate-settings)
    refuse_trust '--settings は複数回指定できません（duplicate-settings）。'
    ;;
  unparseable-args)
    refuse_trust 'agy の引数を安全に解析できません（サブコマンド・位置引数・未知フラグ・値不足は非対応: unparseable-args）。'
    ;;
  *)
    fail "unexpected argument inspection state: ${args_state}"
    ;;
esac

# Validate every supplied `--trust-under` root upfront so a misconfigured or
# overly broad root (such as `/`) fails closed even on an already-trusted pane.
trust_under_roots=()
if [ "${#trust_under_raw[@]}" -gt 0 ]; then
  for raw_root in "${trust_under_raw[@]}"; do
    normalized_root="$(agy_trust_validate_allowed_root "$raw_root")" ||
      refuse_trust "--trust-under に使えないルートが指定されました（存在しないディレクトリ、または / は不可）: ${raw_root}"
    trust_under_roots+=("$normalized_root")
  done
fi

[ "${HERDR_ENV:-}" = 1 ] || fail 'HERDR_ENV must be 1'
command -v herdr >/dev/null 2>&1 || fail 'herdr is required'
command -v jq >/dev/null 2>&1 || fail 'jq is required to read Herdr state'
command -v node >/dev/null 2>&1 || fail 'node is required to inspect and build Antigravity settings JSON'
if [ "$trust_parent_worktree" -eq 1 ]; then
  command -v git >/dev/null 2>&1 || fail 'git is required for --trust-parent-worktree'
fi

parent_pane="${HERDR_PANE_ID:-}"
workspace="${HERDR_WORKSPACE_ID:-}"
valid_pane "$parent_pane" || fail 'HERDR_PANE_ID must be a valid pane ID'
valid_workspace "$workspace" || fail 'HERDR_WORKSPACE_ID must be a valid workspace ID'
[ "${parent_pane%%:*}" = "$workspace" ] || fail 'HERDR_PANE_ID must belong to HERDR_WORKSPACE_ID'

target_workspace="${pane%%:*}"
[ "$pane" != "$parent_pane" ] || scope_reject self-pane
if [ "$target_workspace" != "$workspace" ]; then
  scope_require "$workspace" "$target_workspace"
fi

pane_json=''
pane_json="$(herdr pane get "$pane" 2>/dev/null)" || fail "cannot inspect pane ${pane}"
# `foreground_cwd` is the directory the pane's foreground process runs in;
# absent or empty falls back to `cwd` (same rule as start-agent.sh). Append a
# trailing sentinel so Bash command substitution cannot strip a trailing LF
# from a path before control-character validation rejects it.
pane_cwd_raw="$(jq -r '.result.pane | (.foreground_cwd // "") as $foreground
  | (if $foreground == "" then (.cwd // "") else $foreground end) + "x"' \
  <<< "$pane_json" 2>/dev/null)" || pane_cwd_raw=''
case "$pane_cwd_raw" in
  *x) pane_cwd="${pane_cwd_raw%x}" ;;
  *) pane_cwd='' ;;
esac
[ -n "$pane_cwd" ] || fail "pane ${pane} reported no working directory"

real_cwd="$(agy_trust_normalize_existing_dir "$pane_cwd")" ||
  fail "cannot normalize the working directory of pane ${pane} to an existing directory: ${pane_cwd}"

settings_file="$(agy_trust_settings_file)" ||
  fail 'set HOME or ANTIGRAVITY_SETTINGS_FILE to resolve the Antigravity settings file'
trust_state="$(agy_trust_state "$settings_file" "$real_cwd")"

trust_mode=''
inject_settings=0
if [ "$trust_state" = trusted ]; then
  trust_mode='already-trusted'
else
  if [ "$trust_workspace" -eq 1 ]; then
    trust_mode='explicit-session'
    inject_settings=1
  fi
  if [ "$inject_settings" -eq 0 ] && [ "${#trust_under_roots[@]}" -gt 0 ]; then
    for allowed_root in "${trust_under_roots[@]}"; do
      if agy_trust_path_within_root "$real_cwd" "$allowed_root"; then
        trust_mode='allowed-root'
        inject_settings=1
        break
      fi
    done
  fi
  if [ "$inject_settings" -eq 0 ] && [ "$trust_parent_worktree" -eq 1 ]; then
    parent_repo=''
    parent_repo="$(agy_trust_linked_worktree_parent "$real_cwd")" || parent_repo=''
    if [ -n "$parent_repo" ]; then
      parent_state="$(agy_trust_state "$settings_file" "$parent_repo")"
      if [ "$parent_state" = trusted ]; then
        trust_mode='trusted-parent-worktree'
        inject_settings=1
      fi
    fi
  fi
fi

if [ -z "$trust_mode" ]; then
  refusal_reason='unapproved'
  if [ "${#trust_under_roots[@]}" -gt 0 ] && [ "$trust_parent_worktree" -eq 1 ]; then
    refusal_reason='outside-policy'
  elif [ "${#trust_under_roots[@]}" -gt 0 ]; then
    refusal_reason='outside-allowed-root'
  elif [ "$trust_parent_worktree" -eq 1 ]; then
    refusal_reason='not-trusted-parent-worktree'
  fi
  refuse_trust "${real_cwd} が未承認です（state: ${trust_state}, reason: ${refusal_reason}）。settings.json は書き換えません。人間の明示承諾を得たうえで \`--trust-workspace\`（または許可済みルートの \`--trust-under <dir>\`／承認済み親リポジトリ由来ワークツリーの \`--trust-parent-worktree\`）を指定して起動するか、そのディレクトリで agy を手動起動して信頼ダイアログで承認してください。手順: herdr/SKILL.md の \"Antigravity workspace trust\"。"
fi

settings_json=''
if [ "$inject_settings" -eq 1 ]; then
  if [ "$args_state" = has-settings ]; then
    refuse_trust "--settings が既に指定されているため、trustedWorkspaces を自動付与できません（settings-conflict）。--settings を外して再実行するか、そのディレクトリで agy を手動起動して信頼ダイアログで承認してから再実行してください。"
  fi
  settings_json="$(agy_trust_build_settings_json "$real_cwd")" ||
    fail "cannot serialize trustedWorkspaces JSON for ${real_cwd}"
fi

settings_injected='no'
if [ "$inject_settings" -eq 1 ]; then
  settings_injected='yes'
fi
printf 'agy-launch: pane=%s agent=%s trust=%s settings_injected=%s cwd=%s\n' \
  "$pane" "$agent_name" "$trust_mode" "$settings_injected" "$real_cwd" >&2

start_cmd=(herdr agent start "$agent_name" --kind agy --pane "$pane" --timeout "$timeout")
if [ "$inject_settings" -eq 1 ]; then
  start_cmd+=(-- --settings "$settings_json")
  if [ "${#agy_args[@]}" -gt 0 ]; then
    start_cmd+=("${agy_args[@]}")
  fi
elif [ "${#agy_args[@]}" -gt 0 ]; then
  start_cmd+=(-- "${agy_args[@]}")
fi

"${start_cmd[@]}" >/dev/null ||
  fail "herdr agent start failed for ${agent_name} in ${pane}"

wait_output=''
wait_output="$(herdr agent wait "$pane" --until idle --until 'done' --until blocked \
  --timeout "$timeout" 2>/dev/null)" ||
  fail "${agent_name} in ${pane} did not become ready within ${timeout}ms"
# `blocked` is a ready-looking state (e.g. a trust or permission prompt) that
# must not receive work: leave the pane in place for a human to resolve it.
if grep -Eq '"agent_status"[[:space:]]*:[[:space:]]*"blocked"' <<< "$wait_output"; then
  fail "${agent_name} in ${pane} is blocked; resolve the prompt in the pane before starting it again"
fi

exit 0
