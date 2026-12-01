#!/usr/bin/env bash
# Collect the result of a `parent-delegate-async.sh --collect` delegation from
# the child pane, from the parent. Read-only: it never prompts the child, never
# resends, and never changes a pane, so running it again is always safe.
#
#   parent-collect-result.sh --baseline <child-pane>
#   parent-collect-result.sh [--wait <timeout-ms>] <result-id> <child-pane> '<baseline>'
#
# --baseline runs once, immediately before the delegation, and prints the
# child's identity and completion counter as one line of JSON. It refuses a
# child that is not an interactive agent in the idle or done state. That JSON
# is the <baseline> argument of the collection call, so the identity and the
# counter are fixed at the moment of delegation, not read back afterwards.
#
# Only a complete answer is adopted: the turn must have finished after the
# delegation, the pane must be the same one, and the final response must carry
# this request's start marker and end marker exactly once each, in order,
# around a non-empty body. Hard line wraps by the child's TUI are tolerated
# inside the markers.
#
# Without --wait it checks once. With --wait it uses `herdr agent wait` until
# the turn completes or the timeout expires, so a harness that wakes the parent
# when a background command exits can run it that way and report the outcome
# without another user prompt.
#
# Stdout on success is the baseline JSON, or `result_id:`, `status:`, `body:`
# and the verified body (never the end marker). Every other outcome is a single
# line on stderr, except a usage error, which prints the two usage lines, and
# has a distinct exit status:
#
#   0  baseline printed, or result collected
#   1  error: ERROR: <message>; the outcome is unknown, nothing is inferred
#   2  usage, or a <baseline> that is not this child's --baseline value
#   4  pending: collect-pending: <reason>   (working, not-started, unknown-state, timeout)
#   5  stop:    collect-stop: <reason>      (not-ready, agent-blocked, target-changed, output-changed,
#                                            no-result, start-missing, end-missing,
#                                            duplicate-marker, malformed, empty-body,
#                                            read-limit)
set -euo pipefail

usage() {
  printf 'Usage: %s --baseline <child-pane>\n' "$0" >&2
  printf '       %s [--wait <timeout-ms>] <result-id> <child-pane> '"'"'<baseline>'"'"'\n' "$0" >&2
  exit 2
}

fail() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

# Stricter than the delegation wrappers: ASCII only and no leading hyphen, so
# the value can never be read by herdr as an option.
valid_pane() {
  local LC_ALL=C
  [[ "$1" =~ ^[[:alnum:]_][[:alnum:]_.-]*:[[:alnum:]_.-]+$ ]]
}

valid_result_id() {
  local LC_ALL=C
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]]
}

mode=collect
wait_ms=''
result_id=''
baseline=''
if [ "${1:-}" = --baseline ]; then
  [ "$#" -eq 2 ] || usage
  mode=baseline
  child_pane="$2"
else
  if [ "${1:-}" = --wait ]; then
    [ "$#" -ge 2 ] || usage
    [[ "$2" =~ ^[1-9][0-9]{0,8}$ ]] || usage
    wait_ms="$2"
    shift 2
  fi
  [ "$#" -eq 3 ] || usage
  result_id="$1"
  child_pane="$2"
  baseline="$3"
  valid_result_id "$result_id" || usage
  [ -n "$baseline" ] || usage
fi
valid_pane "$child_pane" || usage
[ "${HERDR_ENV:-}" = 1 ] || fail 'HERDR_ENV must be 1'
command -v herdr >/dev/null 2>&1 || fail 'herdr is required'
command -v python3 >/dev/null 2>&1 || fail 'python3 is required'

exec python3 -I - "$mode" "$result_id" "$child_pane" "$baseline" "$wait_ms" <<'PY'
import json
import os
import re
import subprocess
import sys
import textwrap
import time

mode, result_id, pane, baseline_text, wait_text = sys.argv[1:6]
# The child's text is read and printed as UTF-8 whatever the locale says.
sys.stdout.reconfigure(encoding="utf-8")

# The read window starts small and widens while the start marker is above it,
# up to the cap; a wider window that returns the same text has reached the top
# of the scrollback.
WINDOWS = (200, 400, 800, 1600, 3200)
# Between looks at a child that has not started its turn. `herdr agent wait`
# cannot help there: it matches the idle state at once.
POLL_SECONDS = 1.0
# A herdr call that never answers must not hold the parent forever.
CALL_TIMEOUT_SECONDS = 30
IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
SETTLED = ("agent_status", "state_change_seq", "completion_seq", "agent_session")
ID_CHAR = r"[A-Za-z0-9_-]"
# C0 controls other than tab and newline, DEL, and C1 controls.
CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")


def finish(code, stream, line):
    print(line, file=stream)
    stream.flush()
    # Not sys.exit: the interpreter would flush stdout once more, and when that
    # is what failed, the failure would replace this status with 120.
    os._exit(code)


def error(message):
    finish(1, sys.stderr, "ERROR: " + message)


def pending(reason):
    finish(4, sys.stderr, "collect-pending: " + reason)


def stop(reason):
    finish(5, sys.stderr, "collect-stop: " + reason)


def herdr(*args, timeout=CALL_TIMEOUT_SECONDS):
    try:
        done = subprocess.run(
            ["herdr", *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        error("herdr did not answer in time")
    except OSError:
        error("herdr could not be run")
    # A server error is JSON on stderr with stdout empty and exit status 1, so a
    # failed call hands back whichever stream holds the text; a caller that
    # reads the error code (the `agent wait` timeout) would see nothing else.
    return done.returncode, (done.stdout if done.returncode == 0 else done.stdout or done.stderr)


def same(left, right):
    # False == 0 and True == 1 in Python, so a field is the same only when its
    # type is too.
    return type(left) is type(right) and left == right


def is_count(value):
    # bool is an int in Python, and a counter is never negative.
    return type(value) is int and value >= 0


def valid_baseline(base):
    return (
        isinstance(base, dict)
        and base.get("pane_id") == pane
        and is_count(base.get("revision"))
        and is_count(base.get("state_change_seq"))
        and all(isinstance(base.get(k), str) and base[k] for k in ("workspace_id", "terminal_id", "agent"))
        and ("agent_session" not in base or (isinstance(base["agent_session"], dict) and base["agent_session"]))
    )


def read_agent():
    code, out = herdr("agent", "get", pane)
    if code != 0:
        error("cannot read the child agent state")
    try:
        agent = json.loads(out)["result"]["agent"]
    except (ValueError, KeyError, TypeError):
        agent = None
    if not isinstance(agent, dict):
        error("the child agent state is unreadable")
    return agent


def token(text):
    return r"\s*".join(re.escape(char) for char in text)


# The start marker is closed by the status line, so a longer ID cannot match
# it; the end marker is followed by whatever the TUI draws next, so it needs
# the explicit boundary.
START = re.compile(
    token("result_id:") + r"\s*" + token(result_id) + r"\s*"
    + token("status:") + r"\s*(" + token("completed") + "|" + token("blocked") + r")\s*"
    + token("body:")
)
END = re.compile(token("result_end:") + r"\s*" + token(result_id) + "(?!" + ID_CHAR + ")")


def clean(raw):
    # Dedent first, then trim only blank lines: the first body line keeps its
    # own indentation.
    lines = textwrap.dedent(CONTROL.sub("", raw)).splitlines()
    return "\n".join(line.rstrip() for line in lines).strip("\n")


def read_answer():
    """The verdict on the pane text: ("ok", status, body) or ("stop", reason)."""
    previous = None
    for lines in WINDOWS:
        code, text = herdr("agent", "read", pane, "--source", "recent-unwrapped", "--lines", str(lines))
        if code != 0:
            error("cannot read the child output")
        starts = list(START.finditer(text))
        ends = list(END.finditer(text))
        if len(starts) > 1 or len(ends) > 1:
            return "stop", "duplicate-marker"
        if not starts and not ends:
            return "stop", "no-result"
        if starts and not ends:
            return "stop", "end-missing"
        if starts:
            break
        if text == previous:
            return "stop", "start-missing"
        previous = text
    else:
        return "stop", "read-limit"
    start, end = starts[0], ends[0]
    if end.start() < start.end():
        return "stop", "malformed"
    body = clean(text[start.end():end.start()])
    if not body.strip():
        return "stop", "empty-body"
    return "ok", re.sub(r"\s+", "", start.group(1)), body


def run_baseline():
    agent = read_agent()
    base = {key: agent.get(key) for key in IDENTITY + ("state_change_seq",)}
    if agent.get("agent_session") is not None:
        base["agent_session"] = agent["agent_session"]
    if not valid_baseline(base):
        error("the child agent state has no usable identity")
    if agent.get("interactive_ready") is not True or agent.get("agent_status") not in ("idle", "done"):
        stop("not-ready")
    print(json.dumps(base, separators=(",", ":"), sort_keys=True))


def run_collect(baseline):
    def same_agent(agent):
        if not all(same(agent.get(key), baseline[key]) for key in IDENTITY):
            return False
        # The session id appears only after the first turn, so a baseline
        # without one accepts any; a recorded session must not change.
        session = baseline.get("agent_session")
        return session is None or same(agent.get("agent_session"), session)

    def classify(agent):
        if not same_agent(agent):
            return "stop", "target-changed"
        status = agent.get("agent_status")
        if status == "blocked":
            return "stop", "agent-blocked"
        if status == "working":
            return "pending", "working"
        if status not in ("idle", "done"):
            return "pending", "unknown-state"
        completion = agent.get("completion_seq")
        # state_change_seq is server-wide and only grows, so a completion newer
        # than the baseline can only be the turn that followed the delegation.
        if is_count(completion) and completion > baseline["state_change_seq"]:
            return "ready", None
        return "pending", "not-started"

    def collect(before):
        verdict = read_answer()
        # The state is checked again before any verdict is trusted, so a pane
        # that changed during the read is reported as that, not as whatever the
        # half-changed text looked like.
        after = read_agent()
        if not same_agent(after):
            stop("target-changed")
        if not all(same(after.get(key), before.get(key)) for key in SETTLED):
            stop("output-changed")
        if verdict[0] == "stop":
            stop(verdict[1])
        _, status, body = verdict
        print("result_id: " + result_id)
        print("status: " + status)
        print("body:")
        print(body)

    wait_ms = int(wait_text) if wait_text else None
    deadline = None if wait_ms is None else time.monotonic() + wait_ms / 1000
    expired = False
    while True:
        agent = read_agent()
        kind, reason = classify(agent)
        if kind == "ready":
            collect(agent)
            return
        if kind == "stop":
            stop(reason)
        if deadline is None:
            pending(reason)
        remaining = deadline - time.monotonic()
        # Every pending outcome here follows a fresh read, so a turn that
        # finished while the wait expired is still collected.
        if expired or remaining <= 0.001:
            pending("timeout")
        if reason != "working":
            time.sleep(min(POLL_SECONDS, remaining))
            continue
        code, out = herdr(
            "agent", "wait", pane, "--timeout", str(max(1, int(remaining * 1000))),
            timeout=remaining + CALL_TIMEOUT_SECONDS,
        )
        if code != 0:
            try:
                timed_out = json.loads(out)["error"]["code"] == "timeout"
            except (ValueError, KeyError, TypeError):
                timed_out = False
            if not timed_out:
                error("herdr agent wait failed")
            expired = True


def main():
    if mode == "baseline":
        run_baseline()
    else:
        try:
            baseline = json.loads(baseline_text)
        except ValueError:
            baseline = None
        if not valid_baseline(baseline):
            finish(2, sys.stderr, "ERROR: the baseline is not the --baseline value for this child pane")
        run_collect(baseline)
    # A result that could not be written must not look like a collected one.
    sys.stdout.flush()


try:
    main()
except Exception as failure:
    error("unexpected failure (" + type(failure).__name__ + ")")
PY
