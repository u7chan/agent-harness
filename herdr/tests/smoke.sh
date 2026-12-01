#!/usr/bin/env bash
# Smoke test against a real Herdr. It is NOT part of CI: it starts a real
# server, real agents and real model turns, so it runs by hand or from a nightly
# job, never from `contract-tests`. `run.sh` stays the hermetic suite.
#
# Why it exists: the hermetic suite drives the scripts against a fake herdr that
# was written from the same understanding as the scripts, so it can only prove
# that the two agree. This test proves that the real CLI accepts the calls the
# scripts build and answers in the shape they read. One lap:
#
#   server       an isolated named session, so the caller's own Herdr is untouched
#   layout       one throwaway workspace, a parent pane and a child pane
#   launch       start-agent.sh starts a real agent in each pane (agent start,
#                agent wait, the Pi session record, pane get)
#   collect      parent-collect-result.sh --baseline, parent-delegate-async.sh
#                --collect, parent-collect-result.sh --wait (agent get, agent
#                prompt, agent wait, agent read) and its pending-timeout path
#   return       parent-delegate-async.sh, then the child itself runs
#                child-return-result.sh, and the result reaches the parent pane
#
# Usage: smoke.sh --spec <spec> [--cwd <dir>] [--timeout-ms <ms>] [--keep] [--record <dir>]
#
#   --spec <spec>        what start-agent.sh starts in both panes:
#                        `pi:<provider>/<model>/<thinking>` or
#                        `claude:<model>/<effort>/<permission_mode>`. Required:
#                        the model is a choice of the machine, not of this test.
#   --cwd <dir>          working directory of both panes (default: a new empty
#                        directory). A Claude spec needs a directory whose
#                        workspace trust is already approved, and a mode that
#                        lets the child run the return helper unattended.
#   --timeout-ms <ms>    bound for every wait on a real agent turn (default 120000)
#   --keep               keep the evidence directory after a passing run
#   --record <dir>       also save the real responses the scripts read (scrubbed of
#                        paths and machine ids) as <dir>/<name>.json. These are the
#                        goldens in herdr/tests/golden; see its README
#
# Evidence: every command this test runs, with its stdout, stderr and exit
# status, goes to <evidence>/transcript.txt. A failing run keeps the directory,
# adds the recent output of both panes and the server log, and prints its path.
#
# Side effects: the session, its panes and its agents are stopped on exit,
# including on Ctrl-C. The agents' own session records (Pi's, Claude's) stay
# where those tools keep them, and the model turns are billed as usual. A run
# killed with SIGKILL cannot clean up: stop it with `herdr session stop
# harness-smoke-<pid>-<n>` (the name is in the transcript).
#
# Exit status: 0 passed; 1 a check failed; 2 usage or a missing tool.

# The jq filters are single-quoted on purpose: `$p` and `$w` are jq variables.
# shellcheck disable=SC2016
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd "$script_dir/../scripts" && pwd)"

usage() {
  sed -n '/^# Usage:/,/^#   --keep/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

missing_tool() {
  printf 'ERROR: %s is required\n' "$1" >&2
  exit 2
}

spec=''
work_dir=''
timeout_ms=120000
keep=0
record_dir=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --spec) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; spec="$2"; shift 2 ;;
    --cwd) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; work_dir="$2"; shift 2 ;;
    --timeout-ms) [ "$#" -ge 2 ] || usage; timeout_ms="$2"; shift 2 ;;
    --keep) keep=1; shift ;;
    --record) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; record_dir="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$spec" ] || usage
[[ "$timeout_ms" =~ ^[1-9][0-9]{3,6}$ ]] || usage
if [ -n "$work_dir" ]; then
  [ -d "$work_dir" ] || { printf 'ERROR: --cwd %s is not a directory\n' "$work_dir" >&2; exit 2; }
  work_dir="$(cd "$work_dir" && pwd -P)"
fi

tools=(herdr jq python3 timeout)
[ -z "$record_dir" ] || tools+=(git)
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || missing_tool "$tool"
done
if [ -n "$record_dir" ]; then
  mkdir -p "$record_dir"
  record_dir="$(cd "$record_dir" && pwd -P)"
fi

# This test owns its server. Nothing inherited from the caller's own Herdr pane
# may leak into it, or a call meant for the throwaway session could land in the
# caller's.
unset HERDR_ENV HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_TAB_ID HERDR_SESSION HERDR_SOCKET_PATH

evidence_dir="$(mktemp -d "${TMPDIR:-/tmp}/herdr-smoke-XXXXXX")"
transcript="$evidence_dir/transcript.txt"
: > "$transcript"
[ -n "$work_dir" ] || { work_dir="$evidence_dir/work"; mkdir -p "$work_dir"; }

session="harness-smoke-$$-$RANDOM"
session_started=0
server_pid=''
session_dir=''
passed=0
step=0
last_out=''
last_err=''
last_rc=0
parent_pane=''
child_pane=''
token="$RANDOM$RANDOM"

log() {
  printf '%s\n' "$*" >> "$transcript"
}

# Every elapsed time and deadline here is measured on the monotonic clock. The
# wall clock (`date`) is not safe for it: on the WSL2 machine this was written on,
# 4 of 40 intervals of 1.5s read 0.9s to 1.7s by `date` while the monotonic clock
# read 1.50s each time, which turned a correct collector into a failing check.
now_ms() {
  python3 -I -c 'import time; print(int(time.monotonic() * 1000))'
}

# Best effort. It reads the panes through the same CLI the test drives, and a
# failing read must never hide the failure being reported.
dump_state() {
  local pane label
  for label in parent child; do
    pane="$parent_pane"
    [ "$label" = parent ] || pane="$child_pane"
    [ -n "$pane" ] || continue
    herdr agent get "$pane" > "$evidence_dir/agent-$label.json" 2>&1 || true
    # `--lines` is refused while the agent is working (`agent_not_idle`); what is
    # on screen is better evidence than that error.
    herdr agent read "$pane" --source recent-unwrapped --lines 200 \
      > "$evidence_dir/pane-$label.txt" 2>&1 \
      || herdr agent read "$pane" --source visible > "$evidence_dir/pane-$label.txt" 2>&1 || true
  done
  if [ -n "$session_dir" ] && [ -f "$session_dir/herdr-server.log" ]; then
    cp "$session_dir/herdr-server.log" "$evidence_dir/herdr-server.log" 2>/dev/null || true
  fi
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [ "$session_started" = 1 ]; then
    # Name-based, so it can only reach the session this run created.
    herdr session stop "$session" >/dev/null 2>&1 || true
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
      kill "$server_pid" 2>/dev/null || true
    fi
    [ -z "$server_pid" ] || wait "$server_pid" 2>/dev/null || true
    herdr session delete "$session" >/dev/null 2>&1 || true
  fi
  if [ "$status" -ne 0 ]; then
    printf 'evidence: %s\n' "$evidence_dir" >&2
  elif [ "$keep" = 1 ]; then
    printf 'evidence: %s\n' "$evidence_dir"
  else
    rm -rf -- "$evidence_dir"
  fi
  exit "$status"
}
trap cleanup EXIT INT TERM

pass() { # <description>
  passed=$((passed + 1))
  printf 'PASS: %s\n' "$1"
  log "PASS: $1"
}

die() { # <description>; stop the run with the evidence kept
  printf 'FAIL: %s\n' "$1" >&2
  log "FAIL: $1"
  dump_state
  exit 1
}

# Runs one command, records it with its output and exit status, and leaves the
# result in $last_out, $last_err and $last_rc. A failing command is not an error
# here: each step states what it expects.
run() {
  step=$((step + 1))
  local out="$evidence_dir/step-$step.out" err="$evidence_dir/step-$step.err"
  last_rc=0
  { printf '$'; printf ' %q' "$@"; printf '\n'; } >> "$transcript"
  "$@" > "$out" 2> "$err" || last_rc=$?
  last_out="$(<"$out")"
  last_err="$(<"$err")"
  {
    sed 's/^/  stdout| /' "$out"
    sed 's/^/  stderr| /' "$err"
    printf '  exit %s\n' "$last_rc"
  } >> "$transcript"
  rm -f -- "$out" "$err"
}

expect_rc() { # <expected> <description>
  if [ "$last_rc" -ne "$1" ]; then
    die "$2: expected exit $1, got $last_rc: ${last_err:-$last_out}"
  fi
}

expect_json() { # <description> <jq filter> [jq args...]; $last_out must satisfy it
  local description="$1" filter="$2"
  shift 2
  if ! jq -e "$@" "$filter" <<< "$last_out" >/dev/null 2>&1; then
    die "$description: the response does not satisfy $filter: $last_out"
  fi
}

expect_stdout_empty() { # <description>; the last command wrote nothing to stdout
  if [ -n "$last_out" ]; then
    die "$1: stdout was [$last_out]"
  fi
}

expect_in() { # <description> <needle> <haystack>
  case "$3" in
    *"$2"*) ;;
    *) die "$1: expected to find [$2] in [$3]" ;;
  esac
}

# What an agent pane shows is drawn by a TUI: it hard-wraps lines at the pane
# width (even inside a word, as it does with a long path) and adds border
# glyphs, so `recent-unwrapped` cannot restore the original text. A message is
# compared by its significant characters only.
squash() {
  printf '%s' "$1" | LC_ALL=C tr -cd '[:alnum:]_.:()-'
}

pane_has() { # <text> <needle>; the drawn pane text carries the needle
  local haystack needle
  haystack="$(squash "$1")"
  needle="$(squash "$2")"
  case "$haystack" in
    *"$needle"*) return 0 ;;
  esac
  return 1
}

expect_in_pane() { # <description> <needle> <pane text>
  if ! pane_has "$3" "$2"; then
    die "$1: expected to find [$2] in the pane text [$3]"
  fi
}

# The values a recorded response must not carry: where this machine keeps things
# and the ids it made up. Everything else (keys, types, enumerations, counters)
# is kept as the real CLI wrote it.
scrub_filter='
  walk(
    if type == "object" then
      with_entries(
        if (.key | IN("cwd", "foreground_cwd", "checkout_path", "repo_key", "repo_root")) and (.value | type) == "string" then .value = "<path>"
        elif .key == "repo_name" and (.value | type) == "string" then .value = "<repo>"
        elif (.key | IN("terminal_title", "terminal_title_stripped")) and (.value | type) == "string" then .value = "<title>"
        elif .key == "terminal_id" and (.value | type) == "string" then .value = "term_<id>"
        else . end)
      | if has("agent") and has("kind") and has("value") then .value = "<session>" else . end
    else . end)'

# record <name> [stderr]: keep the scrubbed response of the last command as
# <record_dir>/<name>.json. A server error is JSON on stderr, so the caller says
# which stream holds the response.
record() {
  [ -n "$record_dir" ] || return 0
  local source="$last_out" scrubbed
  [ "${2:-}" != stderr ] || source="$last_err"
  scrubbed="$(jq -S "$scrub_filter" <<< "$source" 2>/dev/null)" || die "cannot record $1: the response is not JSON: $source"
  case "$scrubbed" in
    */home/* | */tmp/* | */Users/* | *"$HOME"*) die "cannot record $1: the scrubbed response still names a local path: $scrubbed" ;;
  esac
  printf '%s\n' "$scrubbed" > "$record_dir/$1.json"
  log "recorded $1"
}

# record_agent <name> <status>...: record the last `agent get` under a name that
# tells the truth. The status it reports must be one of those named, or the run
# stops: a file called idle that holds a working agent is worse than no file.
record_agent() {
  [ -n "$record_dir" ] || return 0
  local name="$1" status want
  shift
  status="$(jq -r '.result.agent.agent_status // empty' <<< "$last_out")"
  for want in "$@"; do
    if [ "$status" = "$want" ]; then
      record "$name"
      return 0
    fi
  done
  die "cannot record $name: the agent reports [$status], expected one of: $*"
}

agent_snapshot() { # <pane>; status and change counter, as one JSON array
  local json
  json="$(herdr agent get "$1" 2>/dev/null)" || return 1
  jq -c '[.result.agent.agent_status, .result.agent.state_change_seq]' <<< "$json" 2>/dev/null
}

# Ready for a baseline: idle or done, and unchanged for a second, so a turn that
# was just submitted is not mistaken for a settled agent. Returns 2 for blocked.
wait_settled() { # <pane> <timeout-ms>
  local pane="$1" deadline first second
  deadline=$(( $(now_ms) + $2 ))
  while [ "$(now_ms)" -lt "$deadline" ]; do
    first="$(agent_snapshot "$pane")" || first=''
    case "$first" in
      '["blocked",'*) return 2 ;;
      '["idle",'* | '["done",'*)
        sleep 1
        second="$(agent_snapshot "$pane")" || second=''
        [ "$first" != "$second" ] || return 0
        continue
        ;;
    esac
    sleep 1
  done
  return 1
}

wait_for_text() { # <pane> <needle> <timeout-ms>; 2 when the pane's agent is blocked
  local pane="$1" needle="$2" deadline text status
  deadline=$(( $(now_ms) + $3 ))
  while [ "$(now_ms)" -lt "$deadline" ]; do
    text="$(herdr agent read "$pane" --source recent-unwrapped --lines 300 2>/dev/null)" || text=''
    if pane_has "$text" "$needle"; then
      return 0
    fi
    status="$(agent_snapshot "$child_pane")" || status=''
    case "$status" in
      '["blocked",'*) return 2 ;;
    esac
    sleep 1
  done
  return 1
}

require_settled() { # <label> <pane>
  local status=0
  wait_settled "$2" "$timeout_ms" || status=$?
  case "$status" in
    0) pass "$1 is idle and unchanged" ;;
    2) die "$1 is blocked on a prompt (an approval or a question); resolve it in the pane or use a spec that runs unattended" ;;
    *) die "$1 did not settle within ${timeout_ms}ms" ;;
  esac
}

# ---------------------------------------------------------------------------
# Server: an isolated named session
# ---------------------------------------------------------------------------

log "# smoke test: spec=$spec session=$session timeout_ms=$timeout_ms"

run herdr session list --json
expect_rc 0 'herdr session list'
if jq -e --arg name "$session" '.sessions | map(.name) | index($name) != null' <<< "$last_out" >/dev/null; then
  die "the session name $session is already taken"
fi

session_started=1
log "\$ herdr --session $session server &"
herdr --session "$session" server > "$evidence_dir/server.out" 2>&1 &
server_pid=$!

socket=''
deadline=$(( $(now_ms) + 30000 ))
while [ "$(now_ms)" -lt "$deadline" ]; do
  listing="$(herdr session list --json 2>/dev/null)" || listing=''
  socket="$(jq -r --arg name "$session" \
    '.sessions[] | select(.name == $name and .running == true) | .socket_path' <<< "$listing" 2>/dev/null)" || socket=''
  [ -z "$socket" ] || break
  sleep 0.5
done
[ -n "$socket" ] || die "the server of session $session did not come up within 30000ms"
session_dir="$(jq -r --arg name "$session" '.sessions[] | select(.name == $name) | .session_dir' <<< "$listing")"

# Every call from here on, the scripts under test included, reaches this server
# and no other: this is the same variable Herdr injects into its own panes.
export HERDR_ENV=1 HERDR_SOCKET_PATH="$socket"

run herdr workspace list
expect_rc 0 'herdr workspace list'
expect_json 'the new session starts empty' '.result.workspaces | length == 0'
pass "an isolated Herdr session is running ($session)"

# ---------------------------------------------------------------------------
# Layout: one workspace, a parent pane, a child pane
# ---------------------------------------------------------------------------

run herdr workspace create --cwd "$work_dir" --label smoke --no-focus
expect_rc 0 'herdr workspace create'
expect_json 'workspace create reports its ids' \
  '.result.workspace.workspace_id and .result.root_pane.pane_id and .result.root_pane.workspace_id == .result.workspace.workspace_id'
workspace="$(jq -r '.result.workspace.workspace_id' <<< "$last_out")"
parent_pane="$(jq -r '.result.root_pane.pane_id' <<< "$last_out")"

run herdr pane split "$parent_pane" --direction right --no-focus --cwd "$work_dir"
expect_rc 0 'herdr pane split'
expect_json 'pane split reports the new pane' '.result.pane.pane_id and .result.pane.workspace_id == $w' --arg w "$workspace"
child_pane="$(jq -r '.result.pane.pane_id' <<< "$last_out")"
record pane-split
if [ -n "$record_dir" ]; then
  run herdr pane get "$child_pane"
  expect_rc 0 'herdr pane get (shell pane)'
  record pane-get-shell
fi
pass "a throwaway workspace has a parent pane ($parent_pane) and a child pane ($child_pane)"

# ---------------------------------------------------------------------------
# Launch: the shared launcher starts a real agent in each pane
# ---------------------------------------------------------------------------

for role in parent child; do
  pane="$parent_pane"
  [ "$role" = parent ] || pane="$child_pane"
  run env "HERDR_WORKSPACE_ID=$workspace" "HERDR_PANE_ID=$parent_pane" \
    "$scripts_dir/start-agent.sh" "$pane" "smoke-$role" --spec "$spec" \
    --timeout 90000 --probe-timeout 60000
  expect_rc 0 "start-agent.sh for the $role pane"
  expect_in "start-agent.sh for the $role pane prints its launch line" "launch: " "$last_err"
  expect_in "start-agent.sh for the $role pane reports effective values" "effective: " "$last_err"
  run herdr pane rename "$pane" "smoke-$role"
  expect_rc 0 "herdr pane rename for the $role pane"
done
pass 'start-agent.sh launched both agents and verified their effective values'

run herdr pane get "$parent_pane"
expect_rc 0 'herdr pane get'
expect_json 'pane get describes the pane the way parent-delegate-async.sh reads it' \
  '.result.pane | .pane_id == $p and .workspace_id == $w and .label == "smoke-parent"' \
  --arg p "$parent_pane" --arg w "$workspace"
record pane-get-agent
run herdr agent get "$child_pane"
expect_rc 0 'herdr agent get'
expect_json 'agent get reports the fields parent-collect-result.sh reads' \
  '.result.agent | .pane_id == $p and (.agent | type == "string") and (.workspace_id | type == "string")
    and (.terminal_id | type == "string") and (.revision | type == "number")
    and (.state_change_seq | type == "number") and (.interactive_ready == true)' \
  --arg p "$child_pane"
pass 'pane get and agent get have the shape the scripts read'

# ---------------------------------------------------------------------------
# Collect: the parent reads the result from the child's pane
# ---------------------------------------------------------------------------

parent_env=(env HERDR_ENV=1 "HERDR_SOCKET_PATH=$socket" "HERDR_WORKSPACE_ID=$workspace" "HERDR_PANE_ID=$parent_pane")

require_settled 'the child agent' "$child_pane"
run "${parent_env[@]}" "$scripts_dir/parent-collect-result.sh" --baseline "$child_pane"
expect_rc 0 'parent-collect-result.sh --baseline'
expect_json 'the baseline names the child' '.pane_id == $p and (.state_change_seq | type == "number")' --arg p "$child_pane"
baseline="$last_out"

collect_id="smoke-$token"
collect_body="smoke-collect-$token"
run "${parent_env[@]}" "$scripts_dir/parent-delegate-async.sh" --collect "$collect_id" "$child_pane" \
  "Smoke test $token. Take no other action. The body of your result is the single line $collect_body."
expect_rc 0 'parent-delegate-async.sh --collect'
expect_json 'the real herdr accepted the prompt' '.result.type == "agent_prompted"'
record agent-prompt

# While the turn runs, a collector whose budget ends first reports it pending
# (exit 4). A real server reports the `agent wait` timeout as JSON on stderr,
# which the collector must read; reading stdout only turned this outcome into
# `ERROR: herdr agent wait failed`.
working=0
for _ in $(seq 1 100); do
  snapshot="$(agent_snapshot "$child_pane")" || snapshot=''
  case "$snapshot" in
    '["working",'*) working=1; break ;;
  esac
  sleep 0.1
done
[ "$working" = 1 ] || die 'the child never reported the working state after the delegation'
run herdr agent get "$child_pane"
expect_rc 0 'herdr agent get (working)'
record_agent agent-get-working working
run "${parent_env[@]}" "$scripts_dir/parent-collect-result.sh" --wait 400 "$collect_id" "$child_pane" "$baseline"
expect_rc 4 'parent-collect-result.sh while the child is still working'
expect_in 'a turn still running when the budget ends is reported pending' 'collect-pending: timeout' "$last_err"
pass 'a turn that outlasts the collector budget is reported pending, not an error'

run "${parent_env[@]}" "$scripts_dir/parent-collect-result.sh" --wait "$timeout_ms" "$collect_id" "$child_pane" "$baseline"
expect_rc 0 'parent-collect-result.sh --wait'
expect_in 'the collected result names its request' "result_id: $collect_id" "$last_out"
expect_in 'the collected result is completed' 'status: completed' "$last_out"
expect_in 'the collected body is the one the child was asked for' "$collect_body" "$last_out"
pass 'a delegated turn was collected from the child pane'
if [ -n "$record_dir" ]; then
  run herdr agent get "$child_pane"
  expect_rc 0 'herdr agent get (after a completed turn)'
  record_agent agent-get-idle idle
fi

# A child that was baselined and never prompted has no turn to collect: the
# collector must wait out the budget and report it pending, not guess.
require_settled 'the child agent' "$child_pane"
run "${parent_env[@]}" "$scripts_dir/parent-collect-result.sh" --baseline "$child_pane"
expect_rc 0 'parent-collect-result.sh --baseline (second)'
baseline="$last_out"
started="$(now_ms)"
run "${parent_env[@]}" "$scripts_dir/parent-collect-result.sh" --wait 1500 "smoke-idle-$token" "$child_pane" "$baseline"
elapsed=$(( $(now_ms) - started ))
expect_rc 4 'parent-collect-result.sh on a child that was never prompted'
expect_in 'a child that never started is reported pending' 'collect-pending: timeout' "$last_err"
if [ "$elapsed" -lt 1400 ]; then
  die "the collector gave up after ${elapsed}ms, before its 1500ms budget"
fi
pass "a child that never started is reported pending after its budget (${elapsed}ms)"

# ---------------------------------------------------------------------------
# Return: the child itself sends the result back to the parent pane
# ---------------------------------------------------------------------------

require_settled 'the parent agent' "$parent_pane"
return_body="smoke-return-$token"
run "${parent_env[@]}" "$scripts_dir/parent-delegate-async.sh" "$child_pane" \
  "Smoke test $token. Run the return helper below exactly once with the status completed and the body $return_body. Take no other action."
expect_rc 0 'parent-delegate-async.sh'
expect_json 'the real herdr accepted the prompt' '.result.type == "agent_prompted"'

status=0
wait_for_text "$parent_pane" "$return_body" "$timeout_ms" || status=$?
case "$status" in
  0) ;;
  2) die 'the child is blocked on a prompt and never returned the result; resolve it in the pane or use a spec that runs unattended' ;;
  *) die "the result $return_body did not reach the parent pane within ${timeout_ms}ms" ;;
esac
# `agent read --lines` is refused while an agent is working, and both agents are:
# the parent has started a turn on the message it received, the child is still
# finishing the one that sent it. Read them once they have settled.
require_settled 'the child agent' "$child_pane"
require_settled 'the parent agent' "$parent_pane"
child_text="$(herdr agent read "$child_pane" --source recent-unwrapped --lines 300 2>/dev/null)" || child_text=''
expect_in_pane 'the child was told which pane to return to, by the name the pane shows' \
  "Direct parent pane for result return: $parent_pane (smoke-parent)" "$child_text"
parent_text="$(herdr agent read "$parent_pane" --source recent-unwrapped --lines 300 2>/dev/null)" || parent_text=''
expect_in_pane 'the parent received the status line' 'status: completed' "$parent_text"
pass 'the child returned its result to the parent pane'

# ---------------------------------------------------------------------------
# Record: calls outside the lap whose responses the scripts also read
# ---------------------------------------------------------------------------

if [ -n "$record_dir" ]; then
  require_settled 'the child agent' "$child_pane"
  run herdr agent wait "$child_pane" --until idle --until "done" --timeout 5000
  expect_rc 0 'herdr agent wait'
  record agent-wait-ok

  # Server errors: JSON on stderr, stdout empty, exit status 1.
  run herdr agent wait "$child_pane" --until working --timeout 300
  expect_rc 1 'herdr agent wait on an agent that never starts working'
  expect_in 'the wait timeout is reported by error code' '"code":"timeout"' "$last_err"
  expect_stdout_empty 'a server error leaves stdout empty (the collector relies on it)'
  record agent-wait-timeout stderr
  run herdr agent get smoke-nosuch
  expect_rc 1 'herdr agent get for an unknown agent'
  expect_in 'an unknown agent is reported by error code' '"code":"agent_not_found"' "$last_err"
  expect_stdout_empty 'a server error leaves stdout empty (the collector relies on it)'
  record agent-get-not-found stderr

  # A fresh agent that has not completed a turn yet, started without the launcher
  # so that no startup prompt gives it one.
  run herdr pane split "$child_pane" --direction down --no-focus --cwd "$work_dir"
  expect_rc 0 'herdr pane split (fresh agent)'
  fresh_pane="$(jq -r '.result.pane.pane_id' <<< "$last_out")"
  run herdr agent start smoke-fresh --kind "${spec%%:*}" --pane "$fresh_pane" --timeout 90000
  expect_rc 0 'herdr agent start'
  run herdr agent get "$fresh_pane"
  expect_rc 0 'herdr agent get (fresh)'
  expect_json 'a fresh agent has no completion_seq' '.result.agent | has("completion_seq") | not'
  record_agent agent-get-fresh idle

  run herdr pane layout --pane "$parent_pane"
  expect_rc 0 'herdr pane layout'
  record pane-layout
  run herdr tab create --workspace "$workspace" --cwd "$work_dir" --label golden --no-focus
  expect_rc 0 'herdr tab create'
  record tab-create

  # `herdr workspace list` for a plain workspace (no `worktree` key), a checkout
  # and a linked worktree, as scope.sh classifies them.
  repo_dir="$evidence_dir/repo"
  mkdir -p "$repo_dir"
  run git -C "$repo_dir" init -q -b main
  expect_rc 0 'git init'
  run git -C "$repo_dir" -c user.email=smoke@example.invalid -c user.name=smoke commit -q --allow-empty -m init
  expect_rc 0 'git commit'
  run herdr workspace create --cwd "$repo_dir" --label repo --no-focus
  expect_rc 0 'herdr workspace create (repository)'
  repo_workspace="$(jq -r '.result.workspace.workspace_id' <<< "$last_out")"
  run herdr worktree create --workspace "$repo_workspace" --branch smoke-golden --path "$evidence_dir/repo-linked" --label linked --no-focus
  expect_rc 0 'herdr worktree create'
  run herdr workspace list
  expect_rc 0 'herdr workspace list'
  expect_json 'the list holds a plain workspace, a checkout and a linked worktree' \
    '(.result.workspaces | map(has("worktree") | not) | any) and (.result.workspaces | map(.worktree.is_linked_worktree == false) | any) and (.result.workspaces | map(.worktree.is_linked_worktree == true) | any)'
  record workspace-list

  { herdr --version; printf 'agent: %s\n' "${spec%%:*}"; } > "$record_dir/recorded-with.txt"
  pass "real responses recorded in $record_dir"
fi

printf 'PASSED: %s checks (spec %s)\n' "$passed" "$spec"
log "PASSED: $passed checks"
