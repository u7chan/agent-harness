#!/usr/bin/env bash
# Hermetic suite for the Herdr scripts: a fake herdr, a fake claude and a fake
# ps, no network, no credentials, and no dependence on how long the machine
# takes. A deadline is reached through the virtual clock below (vclock_new), not
# by waiting for it, and a process is waited for by its state, not by an amount
# of time.
#
#   run.sh             every hermetic test (what CI runs)
#   run.sh --realtime  the few checks whose subject is the wall clock itself:
#                      the real `timeout` cutting a slow call, a record that
#                      appears while the launcher is polling, and the collector's
#                      once-a-second look at a child that has not started. They
#                      take seconds and depend on elapsed time, so CI does not
#                      run them; run them by hand or from a nightly job.
#
# A real Herdr is exercised by smoke.sh, which needs a server and a real agent.
set -euo pipefail
set -E

case "${1:-}" in
  '') suite=hermetic ;;
  --realtime) suite=realtime ;;
  *) printf 'Usage: %s [--realtime]\n' "$0" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { printf 'Usage: %s [--realtime]\n' "$0" >&2; exit 2; }

# A failing assertion reports which test, which line, and which command failed.
# Assertions that `!` or `||` would exempt from errexit go through the refute
# helpers below instead, so that a refutation cannot fail unnoticed.
current_test=''
failure_reported=''
on_error() { # <status> <line> <command>
  case "$-" in *e*) ;; *) failure_reported=''; return 0 ;; esac
  # A helper that already named the assertion leaves its own `return` silent.
  # Any other `return` is a failure nobody has explained yet, so it is
  # reported with its line.
  if [ -n "$failure_reported" ] && [ "${3%% *}" = return ]; then
    failure_reported=''
    return 0
  fi
  failure_reported=''
  printf 'FAIL: %s: %s:%s: %s (exit %s)\n' \
    "$current_test" "${BASH_SOURCE[1]}" "$2" "$3" "$1" >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERDR_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PARENT_SCRIPT="$HERDR_DIR/scripts/parent-delegate-async.sh"
CHILD_SCRIPT="$HERDR_DIR/scripts/child-return-result.sh"
COLLECT_SCRIPT="$HERDR_DIR/scripts/parent-collect-result.sh"
START_SCRIPT="$HERDR_DIR/scripts/worktree-team-start.sh"
GRANT_SCRIPT="$HERDR_DIR/scripts/scope-grant.sh"
LAYOUT_SCRIPT="$HERDR_DIR/scripts/pane-layout.sh"
TRUST_SCRIPT="$HERDR_DIR/scripts/claude-trust.sh"
AGY_LAUNCHER="$HERDR_DIR/scripts/start-agy.sh"
TEST_TMP="$(mktemp -d /tmp/herdr-async-test-XXXXXX)"
TEST_TMP="$(cd "$TEST_TMP" && pwd -P)"
MOCK_BIN="$TEST_TMP/bin"
MOCK_LOG="$TEST_TMP/log"
mkdir -p "$MOCK_BIN" "$MOCK_LOG"
trap 'rm -rf "$TEST_TMP"' EXIT

# Repository fixtures behind the fake `herdr workspace list`. wG is the parent
# checkout of repo-alpha, wB and wC are its linked worktrees, wD is a second
# checkout of repo-alpha, wE is a different repository, and wF is a plain
# workspace: real herdr leaves the `worktree` key out for it, as here
# (golden/workspace-list.json).
REPO_ALPHA="$TEST_TMP/repo-alpha"
REPO_BETA="$TEST_TMP/repo-beta"
WORKTREE_B="$TEST_TMP/worktrees/feat-b"
WORKTREE_C="$TEST_TMP/worktrees/feat-c"
ALPHA_COPY="$TEST_TMP/repo-alpha-copy"
mkdir -p "$REPO_ALPHA" "$REPO_BETA" "$WORKTREE_B" "$WORKTREE_C" "$ALPHA_COPY"

cat > "$TEST_TMP/workspaces.json" <<EOF
{"id":"cli:workspace:list","result":{"type":"workspace_list","workspaces":[
{"workspace_id":"wG","label":"repo-alpha","worktree":{"checkout_path":"$REPO_ALPHA","is_linked_worktree":false,"repo_key":"$REPO_ALPHA/.git","repo_name":"repo-alpha","repo_root":"$REPO_ALPHA"}},
{"workspace_id":"wB","label":"feat-b","worktree":{"checkout_path":"$WORKTREE_B","is_linked_worktree":true,"repo_key":"$REPO_ALPHA/.git","repo_name":"repo-alpha","repo_root":"$REPO_ALPHA"}},
{"workspace_id":"wC","label":"feat-c","worktree":{"checkout_path":"$WORKTREE_C","is_linked_worktree":true,"repo_key":"$REPO_ALPHA/.git","repo_name":"repo-alpha","repo_root":"$REPO_ALPHA"}},
{"workspace_id":"wD","label":"repo-alpha-copy","worktree":{"checkout_path":"$ALPHA_COPY","is_linked_worktree":false,"repo_key":"$ALPHA_COPY/.git","repo_name":"repo-alpha","repo_root":"$REPO_ALPHA"}},
{"workspace_id":"wE","label":"repo-beta","worktree":{"checkout_path":"$REPO_BETA","is_linked_worktree":false,"repo_key":"$REPO_BETA/.git","repo_name":"repo-beta","repo_root":"$REPO_BETA"}},
{"workspace_id":"wF","label":"plain-workspace"}
]}}
EOF

cat > "$MOCK_BIN/herdr" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s %s\n' "${1:-}" "${2:-}" "${3:-}" >> "$HERDR_TEST_CALLS"
# pane layout, pane split, and tab create are also recorded with their full
# argument list, so a test can assert the exact creation sequence.
case "${1:-} ${2:-}" in
  'pane layout'|'pane split'|'tab create') printf '%s\n' "$*" >> "$HERDR_TEST_LAYOUT_CALLS" ;;
esac
pane_field() { # $1=pane id $2=field number
  awk -F'|' -v pane="$1" -v field="$2" '$1 == pane { print $field; exit }' "$HERDR_TEST_STATE/panes"
}
pane_tab() { # $1=pane id
  awk -F'|' -v pane="$1" '$1 == pane { print $2; exit }' "$HERDR_TEST_STATE/panes"
}
tab_area() { # $1=tab id, prints area_x|area_y|area_w|area_h
  awk -F'|' -v tab="$1" '$1 == tab { print $3 "|" $4 "|" $5 "|" $6; exit }' "$HERDR_TEST_STATE/tabs"
}
next_id() {
  local next
  next="$(cat "$HERDR_TEST_STATE/next")"
  printf '%s\n' "$((next + 1))" > "$HERDR_TEST_STATE/next"
  printf '%s' "$next"
}
write_pi_session() { # path mode provider model thinking
  local session_path="$1" session_mode="$2" provider="$3" model="$4" thinking="$5"
  local record_provider record_model record_thinking
  case "$session_mode" in
    provider-mismatch) record_provider='other-provider'; record_model="$model"; record_thinking="$thinking" ;;
    model-mismatch) record_provider="$provider"; record_model='other-model'; record_thinking="$thinking" ;;
    thinking-mismatch) record_provider="$provider"; record_model="$model"; record_thinking='low' ;;
    first-mismatch-later-match) record_provider='other-provider'; record_model="$model"; record_thinking="$thinking" ;;
    first-thinking-mismatch-later-match) record_provider="$provider"; record_model="$model"; record_thinking='low' ;;
    *) record_provider="$provider"; record_model="$model"; record_thinking="$thinking" ;;
  esac
  case "$session_mode" in
    empty) : > "$session_path"; return 0 ;;
    invalid) printf 'not json\n' > "$session_path"; return 0 ;;
    broken-initial)
      printf '{"type":"session"}\n{"type":"model_change","provider":"%s"\n{"type":"thinking_level_change","thinkingLevel":"%s"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n' \
        "$provider" "$thinking" "$provider" "$model" > "$session_path"
      return 0
      ;;
    multi-value)
      printf '{"type":"session"}\n{"type":"model_change","provider":"other-provider","modelId":"other-model"}{"type":"model_change","provider":"other-provider","modelId":"other-model"}\n{"type":"thinking_level_change","thinkingLevel":"%s"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n' \
        "$thinking" "$provider" "$model" > "$session_path"
      return 0
      ;;
    initial-then-message)
      printf '{"type":"session"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n{"type":"message","text":"conversation"}\n{"type":"thinking_level_change","thinkingLevel":"%s"}\n' \
        "$provider" "$model" "$thinking" > "$session_path"
      return 0
      ;;
    initial-then-custom-message)
      printf '{"type":"session"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n{"type":"custom_message","content":"conversation"}\n{"type":"thinking_level_change","thinkingLevel":"%s"}\n' \
        "$provider" "$model" "$thinking" > "$session_path"
      return 0
      ;;
    partial)
      printf '{"type":"session"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n' \
        "$record_provider" "$record_model" > "$session_path"
      return 0
      ;;
    no-write) return 0 ;;
  esac
  printf '{"type":"session"}\n{"type":"model_change","provider":"%s","modelId":"%s"}\n{"type":"thinking_level_change","thinkingLevel":"%s"}\n' \
    "$record_provider" "$record_model" "$record_thinking" > "$session_path"
  case "$session_mode" in
    first-match-later-mismatch)
      printf '{"type":"model_change","provider":"other-provider","modelId":"other-model"}\n{"type":"thinking_level_change","thinkingLevel":"low"}\n' >> "$session_path"
      ;;
    first-mismatch-later-match)
      printf '{"type":"model_change","provider":"%s","modelId":"%s"}\n' "$provider" "$model" >> "$session_path"
      ;;
    first-thinking-mismatch-later-match)
      printf '{"type":"thinking_level_change","thinkingLevel":"%s"}\n' "$thinking" >> "$session_path"
      ;;
  esac
  return 0
}
case "${1:-}" in
  pane)
    case "${2:-}" in
      get)
        # The parent pane keeps its own fixture, so the display-name tests can
        # vary its label. Any other pane is described from HERDR_TEST_PANE_CWD
        # (unset means the test's cwd), and carries the Pi session record the
        # fake start wrote for it.
        if [ "${3:-}" = "$HERDR_PANE_ID" ]; then
          cat "$HERDR_TEST_PANE_JSON"
          exit 0
        fi
        if [ -n "${HERDR_TEST_PI_SESSION_PATH_DELAY:-}" ]; then
          # Keep the pipe closed to the launcher even if the fake is killed by
          # timeout; a child holding stdout would defeat the test's deadline.
          sleep "$HERDR_TEST_PI_SESSION_PATH_DELAY" >/dev/null 2>&1
        fi
        pane_cwd="${HERDR_TEST_PANE_CWD-$PWD}"
        session_kind="${HERDR_TEST_PI_SESSION_KIND:-path}"
        safe_pane="${3:-}"
        safe_pane="${safe_pane//[^[:alnum:]_.-]/_}"
        session_path_file="$HERDR_TEST_STATE/pi-session-${safe_pane}"
        session_field=''
        if [ "$session_kind" = path ] && [ -s "$session_path_file" ]; then
          session_field=",\"agent_session\":{\"agent\":\"pi\",\"kind\":\"path\",\"value\":\"$(cat "$session_path_file")\"}"
        elif [ "$session_kind" = id ]; then
          session_field=',"agent_session":{"agent":"pi","kind":"id","value":"session-id"}'
        elif [ "$session_kind" = empty ]; then
          session_field=',"agent_session":{"agent":"pi","kind":"path","value":""}'
        fi
        case "$pane_cwd" in
          *$'\n'*|*$'\r'*|*\"*|*\\*)
            pane_cwd_json="$(jq -Rn --arg s "$pane_cwd" '$s')"
            ;;
          *)
            pane_cwd_json="\"$pane_cwd\""
            ;;
        esac
        if [ "${HERDR_TEST_PANE_NO_FOREGROUND:-0}" = 1 ]; then
          printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s","cwd":%s%s},"type":"pane_info"}}\n' \
            "${3:-}" "$pane_cwd_json" "$session_field"
        elif [ "${HERDR_TEST_PANE_EMPTY_FOREGROUND:-0}" = 1 ]; then
          printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s","cwd":%s,"foreground_cwd":""%s},"type":"pane_info"}}\n' \
            "${3:-}" "$pane_cwd_json" "$session_field"
        else
          printf '{"id":"cli:pane:get","result":{"pane":{"pane_id":"%s","cwd":%s,"foreground_cwd":%s%s},"type":"pane_info"}}\n' \
            "${3:-}" "$pane_cwd_json" "$pane_cwd_json" "$session_field"
        fi
        ;;
      layout)
        [ "${3:-}" = --pane ] || exit 95
        tab_id="$(pane_tab "${4:-}")"
        [ -n "$tab_id" ] || exit 96
        IFS='|' read -r area_x area_y area_w area_h <<< "$(tab_area "$tab_id")"
        [ -n "$area_w" ] || exit 96
        panes_json=''
        separator=''
        while IFS='|' read -r pane_id pane_tab_id x y w h; do
          [ "$pane_tab_id" = "$tab_id" ] || continue
          # Once panes have been split, the reported rectangles can disagree
          # with the plan on purpose (HERDR_TEST_LAYOUT_SHIFT).
          skew=0
          [ ! -s "$HERDR_TEST_STATE/splits" ] || skew="${HERDR_TEST_LAYOUT_SHIFT:-0}"
          panes_json="${panes_json}${separator}{\"pane_id\":\"${pane_id}\",\"rect\":{\"x\":$((x + skew)),\"y\":$((y + skew)),\"width\":$((w + skew)),\"height\":$((h + skew))}}"
          separator=,
        done < "$HERDR_TEST_STATE/panes"
        printf '{"id":"cli:pane:layout","result":{"layout":{"area":{"x":%s,"y":%s,"width":%s,"height":%s},"panes":[%s],"tab_id":"%s","workspace_id":"%s","zoomed":false},"type":"pane_layout"}}\n' \
          "$area_x" "$area_y" "$area_w" "$area_h" "$panes_json" "$tab_id" "$HERDR_WORKSPACE_ID"
        ;;
      split)
        source_pane=''
        direction=''
        ratio=''
        shift 2
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --pane) source_pane="${2:-}"; shift 2 ;;
            --direction) direction="${2:-}"; shift 2 ;;
            --ratio) ratio="${2:-}"; shift 2 ;;
            --cwd) [ -d "${2:-}" ] || exit 97; shift 2 ;;
            --no-focus) shift ;;
            *) exit 92 ;;
          esac
        done
        [ -n "$source_pane" ] || exit 95
        [ "${HERDR_TEST_SPLIT_RC:-0}" = 0 ] || exit "${HERDR_TEST_SPLIT_RC}"
        tab_id="$(pane_tab "$source_pane")"
        [ -n "$tab_id" ] || exit 96
        x="$(pane_field "$source_pane" 3)"
        y="$(pane_field "$source_pane" 4)"
        w="$(pane_field "$source_pane" 5)"
        h="$(pane_field "$source_pane" 6)"
        if [ "$direction" = right ]; then
          keep="$(awk -v n="$w" -v r="$ratio" 'BEGIN { printf "%d", n * r + 0.5 }')"
          new_x=$((x + keep))
          new_y=$y
          new_w=$((w - keep))
          new_h=$h
          source_w=$keep
          source_h=$h
        elif [ "$direction" = down ]; then
          keep="$(awk -v n="$h" -v r="$ratio" 'BEGIN { printf "%d", n * r + 0.5 }')"
          new_x=$x
          new_y=$((y + keep))
          new_w=$w
          new_h=$((h - keep))
          source_w=$w
          source_h=$keep
        else
          exit 92
        fi
        awk -F'|' -v pane="$source_pane" -v x="$x" -v y="$y" -v w="$source_w" -v h="$source_h" \
          'BEGIN { OFS="|" } { if ($1 == pane) { $3=x; $4=y; $5=w; $6=h } print }' \
          "$HERDR_TEST_STATE/panes" > "$HERDR_TEST_STATE/panes.next"
        mv "$HERDR_TEST_STATE/panes.next" "$HERDR_TEST_STATE/panes"
        id="$(next_id)"
        pane_id="$HERDR_WORKSPACE_ID:p$id"
        printf '%s|%s|%s|%s|%s|%s\n' "$pane_id" "$tab_id" "$new_x" "$new_y" "$new_w" "$new_h" >> "$HERDR_TEST_STATE/panes"
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$tab_id" "$direction" "$ratio" "$x" "$y" "$w" "$h" >> "$HERDR_TEST_STATE/splits"
        printf '{"id":"cli:pane:split","result":{"pane":{"pane_id":"%s","tab_id":"%s","workspace_id":"%s"},"type":"pane_info"}}\n' \
          "$pane_id" "$tab_id" "$HERDR_WORKSPACE_ID"
        ;;
      rename)
        printf '%s %s\n' "${3:-}" "${4:-}" >> "$HERDR_TEST_RENAMES"
        exit "${HERDR_TEST_RENAME_RC:-0}"
        ;;
      *) exit 94 ;;
    esac
    ;;
  tab)
    [ "${2:-}" = create ] || exit 93
    label=''
    shift 2
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --workspace) [ "${2:-}" = "$HERDR_WORKSPACE_ID" ] || exit 92; shift 2 ;;
        --cwd) [ -d "${2:-}" ] || exit 97; shift 2 ;;
        --label) label="${2:-}"; shift 2 ;;
        --no-focus) shift ;;
        *) exit 92 ;;
      esac
    done
    IFS='x' read -r area_w area_h <<< "$HERDR_TEST_TAB_AREA"
    [ -n "$area_h" ] || exit 96
    id="$(next_id)"
    tab_id="$HERDR_WORKSPACE_ID:t$id"
    pane_id="$HERDR_WORKSPACE_ID:p$id"
    printf '%s|%s|0|0|%s|%s\n' "$tab_id" "$label" "$area_w" "$area_h" >> "$HERDR_TEST_STATE/tabs"
    printf '%s|%s|0|0|%s|%s\n' "$pane_id" "$tab_id" "$area_w" "$area_h" >> "$HERDR_TEST_STATE/panes"
    printf '{"id":"cli:tab:create","result":{"tab":{"tab_id":"%s","label":"%s","workspace_id":"%s"},"root_pane":{"pane_id":"%s","tab_id":"%s","workspace_id":"%s"},"type":"tab_created"}}\n' \
      "$tab_id" "$label" "$HERDR_WORKSPACE_ID" "$pane_id" "$tab_id" "$HERDR_WORKSPACE_ID"
    ;;
  agent)
    case "${2:-}" in
      start)
        printf '%s\n' "$*" >> "$HERDR_TEST_STARTS"
        if [ -n "${HERDR_TEST_START_ARGV:-}" ]; then
          printf '%s\n' "$@" > "$HERDR_TEST_START_ARGV"
        fi
        # Written to the caller's stderr so an ordering test can prove the
        # launcher printed its probe and launch lines before it started.
        if [ -n "${HERDR_TEST_START_MARKER:-}" ]; then
          printf '%s\n' "$HERDR_TEST_START_MARKER" >&2
        fi
        # Simulate the launched session's statusline: the launcher installs a
        # statusLine command in its settings file, and this fake runs that
        # command with a fabricated statusline document. Without it nothing
        # would ever write the probe the launcher waits for, and no real Claude
        # CLI is started by this test suite.
        settings=''
        kind=''
        pane=''
        provider=''
        model=''
        effort=''
        thinking=''
        shift 2
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --settings) settings="${2:-}"; shift 2 || shift ;;
            --kind) kind="${2:-}"; shift 2 || shift ;;
            --pane) pane="${2:-}"; shift 2 || shift ;;
            --provider) provider="${2:-}"; shift 2 || shift ;;
            --model) model="${2:-}"; shift 2 || shift ;;
            --effort) effort="${2:-}"; shift 2 || shift ;;
            --thinking) thinking="${2:-}"; shift 2 || shift ;;
            *) shift ;;
          esac
        done
        statusline="${HERDR_TEST_STATUSLINE:-}"
        if [ -n "$settings" ] && [ -s "$settings" ] && [ -n "$statusline" ] && [ "$statusline" != none ]; then
          command="$(jq -r '.statusLine.command // ""' "$settings" 2>/dev/null)" || command=''
          case "$statusline" in
            match) document="{\"model\":{\"id\":\"$model\"},\"effort\":{\"level\":\"$effort\"}}" ;;
            alias) document="{\"model\":{\"id\":\"claude-haiku-5-5\"},\"effort\":{\"level\":\"$effort\"}}" ;;
            bad-model) document="{\"model\":{\"id\":\"claude-other-9\"},\"effort\":{\"level\":\"$effort\"}}" ;;
            bad-effort) document="{\"model\":{\"id\":\"$model\"},\"effort\":{\"level\":\"low\"}}" ;;
            no-effort) document="{\"model\":{\"id\":\"$model\"}}" ;;
            no-model) document="{\"effort\":{\"level\":\"$effort\"}}" ;;
            *) document='{}' ;;
          esac
          if [ -n "$command" ]; then
            printf '%s' "$document" | bash -c "$command" >/dev/null 2>&1 || true
          fi
          if [ "$statusline" = stale-nonce ]; then
            # A record from another launch in the same pane: the launcher must
            # reject it instead of reporting those values as its own.
            for probe in "${TMPDIR:-/tmp}"/agent-harness/claude-spec/*.json; do
              [ -s "$probe" ] || continue
              case "$probe" in *.settings.json) continue ;; esac
              jq -c '.nonce = "forged"' "$probe" > "$probe.tmp" 2>/dev/null && mv "$probe.tmp" "$probe"
            done
          fi
        fi
        if [ "$kind" = pi ] && [ -n "$pane" ]; then
          # Simulate the session record Pi writes. The launcher reads the first
          # model_change and thinking_level_change, so a later change must not
          # win; the mode lets a test make the first entry wrong, the record
          # late, or the path unusable.
          session_mode="${HERDR_TEST_PI_SESSION_MODE:-match}"
          safe_pane="${pane//[^[:alnum:]_.-]/_}"
          session_dir="$HERDR_TEST_STATE/pi-sessions"
          mkdir -p -- "$session_dir"
          session_path="$session_dir/${safe_pane}.jsonl"
          rm -f -- "$session_path"
          printf '%s|%s|%s|%s|%s\n' "$provider" "$model" "$thinking" "$pane" "$session_mode" \
            > "$HERDR_TEST_STATE/pi-start-${safe_pane}"
          if [ "$session_mode" = on-prompt ] || [ "$session_mode" = on-prompt-late ]; then
            # Pi creates the record on the first turn; the launcher's startup
            # probe is what makes it appear in this mode. `on-prompt-late`
            # delays the write to test the shared deadline.
            printf '%s\n' "$session_path" > "$HERDR_TEST_STATE/pi-session-${safe_pane}"
          elif [ "$session_mode" = late ]; then
            printf '%s\n' "$session_path" > "$HERDR_TEST_STATE/pi-session-${safe_pane}"
            ( sleep 0.3; write_pi_session "$session_path" "$session_mode" "$provider" "$model" "$thinking" ) &
          else
            # Publish the path only after the record is complete, so a test
            # that expects an unreadable or empty record is not racing the
            # launcher's first read.
            write_pi_session "$session_path" "$session_mode" "$provider" "$model" "$thinking"
            printf '%s\n' "$session_path" > "$HERDR_TEST_STATE/pi-session-${safe_pane}"
          fi
        fi
        exit "${HERDR_TEST_START_RC:-0}"
        ;;
      get)
        # A scripted sequence for the collector: line N of
        # $HERDR_TEST_AGENT_GETS answers call N, and the last line answers
        # every later call. A missing file is an unknown agent.
        # A server error is JSON on stderr with stdout empty and exit status 1,
        # as the real CLI reports it (golden/agent-get-not-found.json).
        [ -s "$HERDR_TEST_AGENT_GETS" ] || {
          printf '{"error":{"code":"agent_not_found","message":"agent target %s not found"},"id":"cli:agent:get"}\n' "${3:-}" >&2
          exit 1
        }
        get_count=0
        [ ! -s "$HERDR_TEST_AGENT_GET_COUNT" ] || get_count="$(<"$HERDR_TEST_AGENT_GET_COUNT")"
        get_count=$((get_count + 1))
        printf '%s\n' "$get_count" > "$HERDR_TEST_AGENT_GET_COUNT"
        get_lines="$(wc -l < "$HERDR_TEST_AGENT_GETS")"
        [ "$get_count" -le "$get_lines" ] || get_count="$get_lines"
        sed -n "${get_count}p" "$HERDR_TEST_AGENT_GETS"
        ;;
      read)
        # The pane text, cut to the requested number of trailing lines the way
        # a real read window is.
        printf '%s\n' "$*" >> "$HERDR_TEST_AGENT_READS"
        read_lines=''
        shift 3
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --lines) read_lines="${2:-}"; shift 2 || shift ;;
            *) shift ;;
          esac
        done
        [ -f "$HERDR_TEST_AGENT_READ" ] || exit "${HERDR_TEST_READ_RC:-1}"
        if [ -n "${HERDR_TEST_READ_JOIN:-}" ]; then
          # A terminal that soft-wraps: `recent-unwrapped` joins two rows into
          # one line, so it returns fewer lines than the rows it was asked for.
          tail -n "${read_lines:-1000}" "$HERDR_TEST_AGENT_READ" | paste -d ' ' - -
        else
          tail -n "${read_lines:-1000}" "$HERDR_TEST_AGENT_READ"
        fi
        exit "${HERDR_TEST_READ_RC:-0}"
        ;;
      wait)
        printf '%s\n' "$*" >> "$HERDR_TEST_WAITS"
        if [ -n "${HERDR_TEST_WAIT_ERROR:-}" ]; then
          printf '{"error":{"code":"%s","message":"wait failed"},"id":"cli:agent:wait"}\n' "$HERDR_TEST_WAIT_ERROR" >&2
        else
          printf '{"id":"cli:agent:wait","result":{"agent":{"agent":"claude","agent_status":"%s","pane_id":"%s"},"type":"agent_info"}}\n' \
            "${HERDR_TEST_AGENT_STATUS:-idle}" "${3:-}"
        fi
        exit "${HERDR_TEST_WAIT_RC:-0}"
        ;;
      prompt)
        shift 2
        [ "$#" -eq 2 ] || exit 91
        printf '%s' "$1" > "$HERDR_TEST_TARGET"
        printf '%s' "$2" > "$HERDR_TEST_MESSAGE"
        for arg in "$@"; do [ "$arg" = --wait ] && exit 92; done
        safe_pane="${1//[^[:alnum:]_.-]/_}"
        start_file="$HERDR_TEST_STATE/pi-start-${safe_pane}"
        if [ -s "$start_file" ]; then
          IFS='|' read -r start_provider start_model start_thinking start_pane start_mode \
            <<< "$(cat "$start_file")"
          if [ "$start_mode" = on-prompt ] || [ "$start_mode" = on-prompt-late ]; then
            session_path="$HERDR_TEST_STATE/pi-sessions/${safe_pane}.jsonl"
            if [ "$start_mode" = on-prompt-late ]; then
              sleep "${HERDR_TEST_PI_SESSION_LATE_DELAY:-0.3}"
            fi
            write_pi_session "$session_path" match "$start_provider" "$start_model" "$start_thinking"
          fi
        fi
        exit "${HERDR_TEST_RC:-0}"
        ;;
      *) exit 96 ;;
    esac
    ;;
  workspace)
    [ "${2:-}" = list ] || exit 93
    [ -f "$HERDR_TEST_WORKSPACES" ] || exit "${HERDR_TEST_WORKSPACE_LIST_RC:-1}"
    cat "$HERDR_TEST_WORKSPACES"
    ;;
  *) exit 89 ;;
esac
MOCK
chmod +x "$MOCK_BIN/herdr"

# Fake Claude CLI. The launcher's preflight runs
# scripts/pi-development/claude-auth-status.sh, which calls `claude auth
# status`; the helper is real, the CLI is not. Every other subcommand fails, so
# a launcher that started a real session would be caught here.
cat > "$MOCK_BIN/claude" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$HERDR_TEST_CLAUDE_CALLS"
case "${1:-} ${2:-}" in
  'auth status')
    # Mirrors 2.1.328: an explicit CLAUDE_CONFIG_DIR is reported as is, and the
    # default is <home>/.claude, while the state file stays at <home>/.claude.json.
    config_directory="${HERDR_TEST_CLAUDE_CONFIG_DIR:-${HERDR_TEST_CLAUDE_HOME}/.claude}"
    if [ "${HERDR_TEST_CLAUDE_LOGGED_IN:-true}" = true ]; then
      printf '{"loggedIn":true,"configDirectory":"%s","authMethod":"oauth","email":"never-printed@example.invalid"}\n' \
        "$config_directory"
      exit 0
    fi
    printf '{"loggedIn":false,"configDirectory":"%s","authMethod":"none"}\n' \
      "$config_directory"
    exit 1
    ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$MOCK_BIN/claude"

# Fake `ps` for the trust writer. The writer scans for running `claude`
# processes of this user, so a hermetic suite must not see the machine's own
# sessions: this stand-in prints only the lines a test wrote, and fails on
# demand so the "cannot confirm" path is covered without depending on the host.
cat > "$MOCK_BIN/ps" <<'MOCK'
#!/usr/bin/env bash
[ "${HERDR_TEST_TRUST_PS_RC:-0}" -eq 0 ] || exit "${HERDR_TEST_TRUST_PS_RC}"
# A process table is never empty on a real host, so the baseline line keeps the
# reader's "empty output is unconfirmable" rule honest.
printf '1\t0\tinit\n'
cat "${HERDR_TEST_TRUST_PS_LINES:-/dev/null}" 2>/dev/null
MOCK
chmod +x "$MOCK_BIN/ps"

# Virtual clock. The launcher reads the time with `date +%s%3N`, waits with
# `sleep`, and bounds a call with `timeout`; these three stand-ins keep one
# millisecond counter in the file named by $HERDR_TEST_VCLOCK, so a sleep
# advances it at once, `date` reports it, and `timeout` stops a command whose
# own sleeps carried the counter past its limit. Every read of the time costs
# one millisecond, so a loop that stopped sleeping still reaches its deadline
# and fails instead of spinning forever. Without $HERDR_TEST_VCLOCK each one
# runs the real tool, found before this directory shadows it.
HERDR_TEST_REAL_DATE="$(command -v date)"
HERDR_TEST_REAL_SLEEP="$(command -v sleep)"
HERDR_TEST_REAL_TIMEOUT="$(command -v timeout)"
export HERDR_TEST_REAL_DATE HERDR_TEST_REAL_SLEEP HERDR_TEST_REAL_TIMEOUT

cat > "$MOCK_BIN/date" <<'MOCK'
#!/usr/bin/env bash
if [ -n "${HERDR_TEST_VCLOCK:-}" ] && [ "${1:-}" = '+%s%3N' ]; then
  now_ms="$(<"$HERDR_TEST_VCLOCK")"
  printf '%s\n' "$((now_ms + 1))" > "$HERDR_TEST_VCLOCK"
  printf '%s\n' "$now_ms"
  exit 0
fi
exec "$HERDR_TEST_REAL_DATE" "$@"
MOCK
cat > "$MOCK_BIN/sleep" <<'MOCK'
#!/usr/bin/env bash
if [ -n "${HERDR_TEST_VCLOCK:-}" ]; then
  advance_ms="$(awk -v seconds="${1:-0}" 'BEGIN { printf "%d", seconds * 1000 + 0.5 }')"
  now_ms="$(<"$HERDR_TEST_VCLOCK")"
  printf '%s\n' "$((now_ms + advance_ms))" > "$HERDR_TEST_VCLOCK"
  exit 0
fi
exec "$HERDR_TEST_REAL_SLEEP" "$@"
MOCK
cat > "$MOCK_BIN/timeout" <<'MOCK'
#!/usr/bin/env bash
[ -n "${HERDR_TEST_VCLOCK:-}" ] || exec "$HERDR_TEST_REAL_TIMEOUT" "$@"
limit="$1"
shift
# The limit each bounded call was given, for tests that pin the budget.
printf '%s\n' "$limit" >> "$HERDR_TEST_TIMEOUTS"
limit_ms="$(awk -v seconds="$limit" 'BEGIN { printf "%d", seconds * 1000 + 0.5 }')"
started_ms="$(<"$HERDR_TEST_VCLOCK")"
output="$(mktemp)"
status=0
"$@" > "$output" || status=$?
now_ms="$(<"$HERDR_TEST_VCLOCK")"
if [ "$((now_ms - started_ms))" -gt "$limit_ms" ]; then
  # Killed at the limit: the time stops there and what it had not printed yet
  # is lost, as with the real tool.
  printf '%s\n' "$((started_ms + limit_ms))" > "$HERDR_TEST_VCLOCK"
  rm -f "$output"
  exit 124
fi
cat "$output"
rm -f "$output"
exit "$status"
MOCK
chmod +x "$MOCK_BIN/date" "$MOCK_BIN/sleep" "$MOCK_BIN/timeout"

export PATH="$MOCK_BIN:$PATH"
export HERDR_ENV=1
export HERDR_WORKSPACE_ID=wG
export HERDR_PANE_ID=wG:p1
export HERDR_TEST_TARGET="$MOCK_LOG/target"
export HERDR_TEST_MESSAGE="$MOCK_LOG/message"
export HERDR_TEST_PANE_JSON="$MOCK_LOG/pane.json"
export HERDR_TEST_CALLS="$MOCK_LOG/calls"
export HERDR_TEST_STARTS="$MOCK_LOG/starts"
export HERDR_TEST_WAITS="$MOCK_LOG/waits"
export HERDR_TEST_RENAMES="$MOCK_LOG/renames"
export HERDR_TEST_AGENT_GETS="$MOCK_LOG/agent-gets"
export HERDR_TEST_AGENT_GET_COUNT="$MOCK_LOG/agent-get-count"
export HERDR_TEST_AGENT_READ="$MOCK_LOG/agent-read"
export HERDR_TEST_AGENT_READS="$MOCK_LOG/agent-reads"
export HERDR_TEST_TIMEOUTS="$MOCK_LOG/timeouts"
export HERDR_TEST_CLAUDE_CALLS="$MOCK_LOG/claude-calls"
# The fake `ps` reads this file: one `<pid>\t<uid>\t<command line>` line per
# process the test wants the trust writer to see.
export HERDR_TEST_TRUST_PS_LINES="$MOCK_LOG/trust-ps-lines"
: > "$HERDR_TEST_TRUST_PS_LINES"
# The fake `claude auth status` reports $HERDR_TEST_CLAUDE_HOME/.claude unless
# HERDR_TEST_CLAUDE_CONFIG_DIR names an explicit config directory.
export HERDR_TEST_CLAUDE_HOME="$TEST_TMP/claude-home"
mkdir -p "$HERDR_TEST_CLAUDE_HOME"
# The launcher derives its probe directory from TMPDIR, so the suite keeps it
# inside the temporary tree instead of the shared /tmp.
export TMPDIR="$TEST_TMP/tmp"
mkdir -p "$TMPDIR"
export HERDR_TEST_WORKSPACES="$TEST_TMP/workspaces.json"
export HERDR_SCOPE_FILE="$TEST_TMP/scope.json"
# State behind the fake `herdr pane layout`, `pane split`, and `tab create`.
export HERDR_TEST_STATE="$TEST_TMP/layout-state"
export HERDR_TEST_LAYOUT_CALLS="$TEST_TMP/layout-calls"
export HERDR_TEST_TAB_AREA='247x47'
: > "$HERDR_TEST_CALLS"
: > "$HERDR_TEST_STARTS"
: > "$HERDR_TEST_WAITS"
: > "$HERDR_TEST_RENAMES"
: > "$HERDR_TEST_CLAUDE_CALLS"
rm -f "$HERDR_SCOPE_FILE"
printf '%s\n' \
  '{"id":"cli:pane:get","result":{"pane":{"agent":"pi","label":"bob","pane_id":"wG:p1","workspace_id":"wG"},"type":"pane_info"}}' \
  > "$HERDR_TEST_PANE_JSON"

pass_count=0

pass() {
  pass_count=$((pass_count + 1))
  printf 'PASS: %s\n' "$1"
}

report_failure() { # <source> <line> <description>; names the test and the call site
  printf 'FAIL: %s: %s:%s: %s\n' "$current_test" "$1" "$2" "$3" >&2
  failure_reported=1
  return 1
}

fail() { # <description>; stop the test with a reason
  report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$1"
}

refute() { # <description> <command...>; the command must not succeed
  local description="$1"
  shift
  if "$@"; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$description"
  fi
}

refute_in() { # <description> <pattern> <file>; the file has no line matching the pattern
  local status=0
  grep -q -- "$2" "$3" || status=$?
  if [ "$status" -eq 0 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$1: $3 matched $2"
  elif [ "$status" -gt 1 ]; then
    # A refutation on a file that cannot be read would otherwise pass.
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$1: cannot read $3 (grep exit $status)"
  fi
}

refute_stdin() { # <description> <pattern>; stdin has no line matching the pattern
  local status=0
  grep -q -- "$2" || status=$?
  if [ "$status" -eq 0 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$1: matched $2"
  elif [ "$status" -gt 1 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$1: cannot search for $2 (grep exit $status)"
  fi
}

refute_call() { # <command>; the fake herdr never received the command
  local status=0
  grep -q -- "^$1" "$HERDR_TEST_CALLS" || status=$?
  if [ "$status" -eq 0 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "the fake herdr ran $1"
  elif [ "$status" -gt 1 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "cannot read $HERDR_TEST_CALLS (grep exit $status)"
  fi
}

expect_refused() { # <description> <command...>; the refutation must stop the test
  local description="$1"
  shift
  local status
  set +e
  ( "$@" ) 2>/dev/null
  status=$?
  set -e
  if [ "$status" -ne 1 ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
      "$description: expected the refutation to stop the test, got exit $status"
  fi
}

assert_status() { # <expected> <actual> [description]; the exit status must match
  case "$2" in
    ''|*[!0-9]*)
      report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
        "${3:+$3: }expected exit $1, got a non-numeric value [$2]"
      return
      ;;
  esac
  if [ "$2" -ne "$1" ]; then
    # The errexit report quotes the unexpanded command, so the status this
    # comparison saw is named here instead.
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
      "${3:+$3: }expected exit $1, got $2"
  fi
}

assert_number() { # <expected> <actual> [description]; the numbers must match
  case "$2" in
    ''|*[!0-9]*)
      # A count that could not be measured is not a passing count.
      report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
        "${3:+$3: }expected $1, got a non-numeric value [$2]"
      return
      ;;
  esac
  if [ "$2" -ne "$1" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
      "${3:+$3: }expected $1, got $2"
  fi
}

assert_at_least() { # <minimum> <actual> [description]; the number must reach the minimum
  case "$2" in
    ''|*[!0-9]*)
      report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
        "${3:+$3: }expected at least $1, got a non-numeric value [$2]"
      return
      ;;
  esac
  if [ "$2" -lt "$1" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "${3:+$3: }expected at least $1, got $2"
  fi
}

assert_at_most() { # <maximum> <actual> [description]; the number must stay within the maximum
  case "$2" in
    ''|*[!0-9]*)
      report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
        "${3:+$3: }expected at most $1, got a non-numeric value [$2]"
      return
      ;;
  esac
  if [ "$2" -gt "$1" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "${3:+$3: }expected at most $1, got $2"
  fi
}

assert_equal() { # <expected> <actual> [description]; the strings must match
  if [ "$1" != "$2" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
      "${3:+$3: }expected [$1], got [$2]"
  fi
}

assert_contains() { # <value> <expected substring> [description]; the value must contain it
  case "$1" in
    *"$2"*) return 0 ;;
  esac
  report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
    "${3:+$3: }expected to find [$2], got [$1]"
}

refute_contains() { # <value> <forbidden substring> [description]; the value must not contain it
  case "$1" in
    *"$2"*)
      report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
        "${3:+$3: }the value must not contain [$2], got [$1]"
      ;;
  esac
}

expect_rc() {
  local expected="$1"
  shift
  local actual
  local source="${BASH_SOURCE[1]}" line="${BASH_LINENO[0]}"
  set +e
  "$@" >/dev/null 2>&1
  actual=$?
  set -e
  if [ "$actual" -ne "$expected" ]; then
    report_failure "$source" "$line" "expected exit $expected, got $actual"
  fi
}

expect_scope_reject() {
  local expected_reason="$1"
  shift
  local error actual
  set +e
  error="$("$@" 2>&1 >/dev/null)"
  actual=$?
  set -e
  if [ "$actual" -ne 3 ]; then
    printf 'expected exit 3 with scope-reject: %s, got %s: %s\n' \
      "$expected_reason" "$actual" "$error" >&2
    return 1
  fi
  case "$error" in
    *"scope-reject: $expected_reason"*) ;;
    *)
      printf 'expected scope-reject: %s, got: %s\n' "$expected_reason" "$error" >&2
      return 1
      ;;
  esac
}

assert_file_eq() {
  local expected="$1"
  local file="$2"
  assert_equal "$expected" "$(<"$file")" "$file"
}

# timeout_ms_of_call <n>: the limit the n-th bounded call was given, in whole
# milliseconds (the `timeout` stand-in logs seconds).
timeout_ms_of_call() {
  awk -v line="$1" 'NR == line { printf "%d", $1 * 1000 + 0.5 }' "$HERDR_TEST_TIMEOUTS"
}

# vclock_new: prints the path of a fresh virtual clock file. Set it as
# HERDR_TEST_VCLOCK for one command, and the date, sleep and timeout stand-ins
# above keep that command's time instead of the machine's.
vclock_new() {
  local clock
  clock="$(mktemp "$TEST_TMP/vclock-XXXXXX")"
  printf '%s\n' 1700000000000 > "$clock"
  printf '%s' "$clock"
}

reset_logs() {
  : > "$HERDR_TEST_CALLS"
  : > "$HERDR_TEST_TIMEOUTS"
  : > "$HERDR_TEST_STARTS"
  : > "$HERDR_TEST_WAITS"
  : > "$HERDR_TEST_RENAMES"
  : > "$HERDR_TEST_CLAUDE_CALLS"
  : > "$HERDR_TEST_AGENT_GETS"
  : > "$HERDR_TEST_AGENT_GET_COUNT"
  : > "$HERDR_TEST_AGENT_READS"
  rm -f "$HERDR_TEST_TARGET" "$HERDR_TEST_MESSAGE" "$HERDR_TEST_AGENT_READ"
}

# ---------------------------------------------------------------------------
# Pane layout: fixtures and projections for herdr/scripts/pane-layout.sh.
# Every layout test runs against the mock herdr in $MOCK_BIN; the script never
# reaches a real server.
# ---------------------------------------------------------------------------

# reset_layout_state <tab area WxH> <caller x> <caller y> <caller w> <caller h>
reset_layout_state() {
  rm -rf "$HERDR_TEST_STATE"
  mkdir -p "$HERDR_TEST_STATE"
  printf '%s|1|0|0|%s|%s\n' "$HERDR_WORKSPACE_ID:t1" "${1%x*}" "${1#*x}" \
    > "$HERDR_TEST_STATE/tabs"
  printf '%s|%s:t1|%s|%s|%s|%s\n' "$HERDR_PANE_ID" "$HERDR_WORKSPACE_ID" "$2" "$3" "$4" "$5" \
    > "$HERDR_TEST_STATE/panes"
  : > "$HERDR_TEST_STATE/splits"
  printf '9\n' > "$HERDR_TEST_STATE/next"
  : > "$HERDR_TEST_LAYOUT_CALLS"
}

plan_json() { # <area WxH> <count> [extra plan arguments]
  local area="$1" count="$2"
  shift 2
  "$LAYOUT_SCRIPT" plan --area "$area" --count "$count" "$@"
}

# Projections of a plan or apply document, read from stdin.
plan_grid_json() {
  python3 -c '
import json
import sys

plan = json.load(sys.stdin)
print(json.dumps([plan["rows"], plan["cols"], len(plan["tabs"][0]["cells"])], separators=(",", ":")))
'
}

plan_tabs_json() {
  python3 -c '
import json
import sys

plan = json.load(sys.stdin)
print(json.dumps([[tab["rows"], tab["cols"], len(tab["cells"]), tab["label"]]
                  for tab in plan["tabs"]], separators=(",", ":")))
'
}

plan_cells_json() { # cells of the first (or only) tab
  python3 -c '
import json
import sys

tab = json.load(sys.stdin)["tabs"][0]
print(json.dumps([[cell["index"], cell["row"], cell["col"], cell["x"], cell["y"],
                   cell["width"], cell["height"], cell["source"]] for cell in tab["cells"]],
                 separators=(",", ":")))
'
}

plan_splits_json() {
  python3 -c '
import json
import sys

plan = json.load(sys.stdin)
print(json.dumps([[split["tab"], split["source_cell"], split["target_cell"],
                   split["direction"], split["ratio"]] for split in plan["splits"]],
                 separators=(",", ":")))
'
}

assert_json_field() { # <field path> <expected JSON value>; document on stdin
  python3 -c '
import json
import sys

value = json.load(sys.stdin)
for key in sys.argv[1].split("."):
    value = value[int(key)] if isinstance(value, list) else value[key]
if value != json.loads(sys.argv[2]):
    sys.stderr.write("expected %s = %s, got %s\n" % (sys.argv[1], sys.argv[2], json.dumps(value)))
    sys.exit(1)
' "$1" "$2"
}

# expect_plan <area> <count> <projection> <expected JSON> [extra plan arguments]
# The grid for a cell count M is asserted through M = --count + 1: in the
# current-tab policy the caller pane occupies cell 0.
expect_plan() {
  local area="$1" count="$2" projection="$3" expected="$4" actual
  shift 4
  actual="$(plan_json "$area" "$count" "$@" | "$projection")" || return 1
  [ "$actual" = "$expected" ] || {
    printf 'plan %s --count %s: expected %s, got %s\n' \
      "$area" "$count" "$expected" "$actual" >&2
    return 1
  }
}

expect_plan_field() { # <area> <count> <path> <expected JSON> [extra plan arguments]
  local area="$1" count="$2" path="$3" expected="$4"
  shift 4
  plan_json "$area" "$count" "$@" | assert_json_field "$path" "$expected"
}

expect_plan_error() { # <area> <count> <message substring>
  local error status
  set +e
  error="$(plan_json "$1" "$2" 2>&1 >/dev/null)"
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    printf 'expected plan %s --count %s to fail\n' "$1" "$2" >&2
    return 1
  fi
  case "$error" in
    *"$3"*) ;;
    *)
      printf 'expected a message containing "%s", got: %s\n' "$3" "$error" >&2
      return 1
      ;;
  esac
}

assert_layout_calls() { # <expected full creation call sequence>
  local actual
  actual="$(<"$HERDR_TEST_LAYOUT_CALLS")"
  [ "$actual" = "$1" ] || {
    printf 'unexpected herdr creation calls:\n%s\nexpected:\n%s\n' "$actual" "$1" >&2
    return 1
  }
}

parent_success() {
  local prompt=$'run the child\nwith this prompt'
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 "$prompt"
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  local message
  message="$(<"$HERDR_TEST_MESSAGE")"
  case "$message" in
    "$prompt"*) ;;
    *) fail "the child prompt is not the delegated task: [${message:0:60}]" ;;
  esac
  assert_contains "$message" 'Direct parent pane for result return: wG:p1 (bob)'
  local return_command="\"${CHILD_SCRIPT}\" \"wG:p1\" <completed|blocked> \"<body>\""
  case "$CHILD_SCRIPT" in
    /*) ;;
    *) fail "the child script path is not absolute: [$CHILD_SCRIPT]" ;;
  esac
  assert_contains "$message" "$return_command"
}

parent_collect_prompt() {
  local prompt=$'introduce yourself\nin Japanese' message
  local result_id=Collect_A-1234567890123456789012
  # In collection mode only the parent-side helper and CLI are needed.
  local isolated="$TEST_TMP/collect"
  mkdir -p "$isolated/lib"
  cp "$PARENT_SCRIPT" "$isolated/"
  cp "$HERDR_DIR/scripts/lib/scope.sh" "$isolated/lib/"
  reset_logs

  HERDR_TEST_RC=0 "$isolated/parent-delegate-async.sh" --collect "$result_id" wG:p2 "$prompt"
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  assert_file_eq 'agent prompt wG:p2' "$HERDR_TEST_CALLS"
  message="$(<"$HERDR_TEST_MESSAGE")"
  case "$message" in
    "$prompt"$'\n\n'*) ;;
    *) fail "the delegation prompt does not start with the task: [$message]" ;;
  esac
  assert_contains "$message" "The result ID for this request is $result_id."
  case "$message" in
    *$'\nresult_id: <result-id>\nstatus: <completed|blocked>\nbody:\n<result>\nresult_end: <result-id>') ;;
    *) fail "the delegation does not end with the result template: [$message]" ;;
  esac
  refute_contains "$message" "result_id: $result_id" 'the delegation never leaks the result ID'
  refute_contains "$message" "result_end: $result_id" 'the delegation never leaks the result ID'
  refute_contains "$message" 'child-return-result.sh' 'collection mode needs no return command'
  refute_contains "$message" 'wG:p1' 'collection mode names no parent pane'
}

parent_collect_fails_closed() {
  local id
  reset_logs
  expect_rc 2 "$PARENT_SCRIPT" --collect wG:p2 prompt
  for id in '' '-option' 'has space' $'has\nnewline' '日本語' '123456789012345678901234567890123'; do
    expect_rc 2 "$PARENT_SCRIPT" --collect "$id" wG:p2 prompt
  done
  expect_rc 1 env -u HERDR_ENV "$PARENT_SCRIPT" --collect task-1 wG:p2 prompt
  expect_scope_reject self-pane "$PARENT_SCRIPT" --collect task-1 wG:p1 prompt
  expect_scope_reject repo-mismatch "$PARENT_SCRIPT" --collect task-1 wE:p2 prompt
  [ ! -e "$HERDR_TEST_TARGET" ]
  assert_file_eq 'workspace list ' "$HERDR_TEST_CALLS"

  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" --collect task-1 wB:p2 prompt
  assert_file_eq $'workspace list \nagent prompt wB:p2' "$HERDR_TEST_CALLS"

  reset_logs
  expect_rc 17 env HERDR_TEST_RC=17 "$PARENT_SCRIPT" --collect task-1 wG:p2 prompt
  assert_file_eq 'agent prompt wG:p2' "$HERDR_TEST_CALLS"
}

# Collector fixtures. The child is wG:p2; the baseline is what --baseline
# printed before the delegation: the identity and the server-wide counter.
COLLECT_BASELINE='{"agent":"agy","pane_id":"wG:p2","revision":0,"state_change_seq":100,"terminal_id":"term_a","workspace_id":"wG"}'

# collect_agent <status> <state_change_seq> <completion_seq|null> [terminal-id] [revision]
# The real CLI leaves completion_seq out until a turn has completed
# (golden/agent-get-fresh.json, golden/agent-get-working.json), so `null` here
# means the key is absent, not a JSON null.
collect_agent() {
  local completion=''
  [ "$3" = null ] || completion="\"completion_seq\":$3,"
  printf '{"id":"cli:agent:get","result":{"agent":{"agent":"agy","agent_status":"%s",%s"interactive_ready":true,"pane_id":"wG:p2","revision":%s,"state_change_seq":%s,"terminal_id":"%s","workspace_id":"wG"},"type":"agent_info"}}\n' \
    "$1" "$completion" "${5:-0}" "$2" "${4:-term_a}"
}

# A turn that finished after the delegation: the state before and after the read.
collect_settled_gets() {
  { collect_agent done 105 105; collect_agent done 105 105; } > "$HERDR_TEST_AGENT_GETS"
}

# The echoed instruction, which carries placeholders and never the markers.
collect_echo() {
  printf '%s\n' '> investigate the thing' '' 'The result ID for this request is task-7.' '' \
    'result_id: <result-id>' 'status: <completed|blocked>' 'body:' '<result>' 'result_end: <result-id>' ''
}

collect_chrome() {
  printf '%s\n' '──────────' '>' '──────────' '? for shortcuts'
}

# collect_answer <id> <status> <body line>...
collect_answer() {
  local id="$1" status="$2"
  shift 2
  printf '  result_id: %s\n  status: %s\n  body:\n' "$id" "$status"
  printf '  %s\n' "$@"
  printf '  result_end: %s\n' "$id"
}

# collect_pane <answer file content from stdin>: echo, a thought line, the
# answer, then the TUI chrome.
collect_pane() {
  { collect_echo; printf '%s\n' '▸ Thought for 6s' ''; cat; collect_chrome; } > "$HERDR_TEST_AGENT_READ"
}

# collect_run <arguments>: every run starts at the first scripted `agent get`;
# sets collect_out, collect_err, and collect_rc.
collect_run() {
  : > "$HERDR_TEST_AGENT_GET_COUNT"
  set +e
  collect_out="$("$COLLECT_SCRIPT" "$@" 2>"$MOCK_LOG/collect-err")"
  collect_rc=$?
  set -e
  collect_err="$(<"$MOCK_LOG/collect-err")"
}

# collect_expect <exit status> <stderr line>: a refused collection prints nothing
# on stdout. Written as separate checks because a failing `[ a ] && [ b ]`
# does not stop a script running under `set -e`.
collect_expect() {
  [ "$collect_rc" -eq "$1" ] || { printf 'expected exit %s, got %s: %s\n' "$1" "$collect_rc" "$collect_err" >&2; return 1; }
  [ "$collect_err" = "$2" ] || { printf 'expected stderr "%s", got "%s"\n' "$2" "$collect_err" >&2; return 1; }
  [ -z "$collect_out" ] || { printf 'expected no stdout, got "%s"\n' "$collect_out" >&2; return 1; }
}

# The collector only observes: no prompt, key press, or pane write. Each check
# is an `if`: a negated command (`! cmd`) never stops a script under `set -e`.
collect_calls_are_read_only() {
  if grep -Evq '^agent (get|read|wait) ' "$HERDR_TEST_CALLS"; then
    printf 'the collector made a call other than agent get, read, or wait:\n%s\n' "$(<"$HERDR_TEST_CALLS")" >&2
    return 1
  fi
  [ ! -e "$HERDR_TEST_TARGET" ]
}

# The same property read from the source: every herdr call the collector can
# make is one of the three reads, however the run went.
collect_script_only_reads() {
  local calls
  calls="$(tr '\n' ' ' < "$COLLECT_SCRIPT" | grep -Eo 'herdr\([[:space:]]*"[a-z]+", "[a-z-]+"' | sed -E 's/herdr\([[:space:]]*//' | sort -u)"
  if [ "$calls" != $'"agent", "get"\n"agent", "read"\n"agent", "wait"' ]; then
    printf 'unexpected herdr calls in the collector:\n%s\n' "$calls" >&2
    return 1
  fi
  if sed '/^exec python3/,$d' "$COLLECT_SCRIPT" | grep -Ev '^[[:space:]]*#' | grep -Eq '(^|[^[:alnum:]_.-])herdr[[:space:]]+(agent|pane|workspace|worktree|tab)'; then
    printf 'the collector runs herdr from its shell part, before the python engine\n' >&2
    return 1
  fi
}

collect_baseline_mode() {
  reset_logs
  collect_agent done 100 99 > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  assert_status 0 "$collect_rc"
  assert_equal "$COLLECT_BASELINE" "$collect_out"
  assert_file_eq 'agent get wG:p2' "$HERDR_TEST_CALLS"

  # A session that already exists is part of the identity.
  collect_agent idle 100 99 | sed 's/"agent_status"/"agent_session":{"agent":"agy","kind":"id","value":"s1"},"agent_status"/' \
    > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  assert_status 0 "$collect_rc"
  assert_contains "$collect_out" '"agent_session":{"agent":"agy","kind":"id","value":"s1"}'

  # A child that is busy, blocked, or unreadable is refused before the delegation.
  collect_agent working 100 null > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 5 'collect-stop: not-ready'
  collect_agent blocked 100 null > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 5 'collect-stop: not-ready'
  collect_agent idle 100 99 | sed 's/"interactive_ready":true/"interactive_ready":false/' > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 5 'collect-stop: not-ready'
  : > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 1 'ERROR: cannot read the child agent state'
  # An identity that is not usable is an unknown outcome, never a baseline.
  collect_agent idle -1 99 > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 1 'ERROR: the child agent state has no usable identity'
  collect_agent idle 100 99 | sed 's/"revision":0/"revision":true/' > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 1 'ERROR: the child agent state has no usable identity'
  collect_agent idle 100 99 | sed 's/"agent_status"/"agent_session":"","agent_status"/' > "$HERDR_TEST_AGENT_GETS"
  collect_run --baseline wG:p2
  collect_expect 1 'ERROR: the child agent state has no usable identity'
  # A usage error is decided before herdr is called.
  : > "$HERDR_TEST_CALLS"
  expect_rc 2 "$COLLECT_SCRIPT" --baseline
  expect_rc 2 "$COLLECT_SCRIPT" --baseline 'not a pane'
  expect_rc 2 "$COLLECT_SCRIPT" --baseline -x:p1
  expect_rc 2 "$COLLECT_SCRIPT" --baseline $'w\xc3\xa9:p1'
  [ ! -s "$HERDR_TEST_CALLS" ]
  expect_rc 1 env -u HERDR_ENV "$COLLECT_SCRIPT" --baseline wG:p2
  collect_calls_are_read_only
}

collect_accepts_complete_answer() {
  local expected=$'result_id: task-7\nstatus: completed\nbody:\nfirst line\n  indented\nlast line'
  reset_logs
  collect_settled_gets
  collect_answer task-7 completed 'first line' '  indented' 'last line' | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal "$expected" "$collect_out"
  [ -z "$collect_err" ]
  # State is read before and after the output, in one window.
  assert_file_eq $'agent get wG:p2\nagent read wG:p2\nagent get wG:p2' "$HERDR_TEST_CALLS"
  assert_file_eq 'agent read wG:p2 --source recent-unwrapped --lines 200' "$HERDR_TEST_AGENT_READS"
  collect_calls_are_read_only

  # A blocked report is a collected result too; the status is passed through.
  reset_logs
  collect_settled_gets
  collect_answer task-7 blocked 'needs the schema' | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: blocked\nbody:\nneeds the schema' "$collect_out"

  # The child's TUI hard-wraps lines, also inside the markers and the ID.
  reset_logs
  collect_settled_gets
  printf '%s\n' '  result_id: task-' '  7' '  status:' '  comple' '  ted' '  body:' '  wrapped' '  text' '  result_end:' '  task-' '  7' | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: completed\nbody:\nwrapped\ntext' "$collect_out"

  # The first body line keeps its own indentation, and control characters
  # from the pane never reach the parent.
  reset_logs
  collect_settled_gets
  printf '  result_id: task-7\n  status: completed\n  body:\n      deep first\n  plain\r\n  bell\a and\033 escape\n  result_end: task-7\n' | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: completed\nbody:\n    deep first\nplain\nbell and escape' "$collect_out"

  collect_script_only_reads
}

collect_rejects_incomplete_answers() {
  local reason
  # collect_reject <reason> <description>: the pane in place must not be adopted.
  collect_reject() {
    reason="$1"
    collect_run task-7 wG:p2 "$COLLECT_BASELINE"
    [ "$collect_rc" -eq 5 ] || { printf 'expected stop (%s), got %s: %s\n' "$2" "$collect_rc" "$collect_err" >&2; return 1; }
    [ "$collect_err" = "collect-stop: $reason" ] || { printf 'expected %s (%s), got: %s\n' "$reason" "$2" "$collect_err" >&2; return 1; }
    [ -z "$collect_out" ]
  }
  reset_logs
  collect_settled_gets

  # Output cut inside the body: no end marker.
  printf '%s\n' '  result_id: task-7' '  status: completed' '  body:' '  half of the answer' | collect_pane
  collect_reject end-missing 'truncated body'
  # Cut inside the header: the start marker is not complete either.
  printf '%s\n' '  result_id: task-7' '  status: completed' | collect_pane
  collect_reject no-result 'truncated header'
  # Only the echoed instruction: the delegated turn has not produced an answer.
  { collect_echo; collect_chrome; } > "$HERDR_TEST_AGENT_READ"
  collect_reject no-result 'echo only'
  # An answer to another request, including one whose ID extends this one.
  collect_answer task-6 completed 'older result' | collect_pane
  collect_reject no-result 'stale answer'
  collect_answer task-70 completed 'longer id' | collect_pane
  collect_reject no-result 'id prefix'
  # The end marker without a start marker, and an unknown status word.
  printf '%s\n' '  some tail' '  result_end: task-7' | collect_pane
  collect_reject start-missing 'end only'
  printf '%s\n' '  result_id: task-7' '  status: done' '  body:' '  text' '  result_end: task-7' | collect_pane
  collect_reject start-missing 'unknown status'
  # Duplicates are ambiguous whichever marker repeats.
  { collect_answer task-7 completed 'one'; collect_answer task-7 completed 'two'; } | collect_pane
  collect_reject duplicate-marker 'two answers'
  { collect_answer task-7 completed 'one'; printf '  result_end: task-7\n'; } | collect_pane
  collect_reject duplicate-marker 'two end markers'
  { printf '  result_id: task-7\n  status: completed\n  body:\n  quoted header\n'; collect_answer task-7 completed 'one'; } | collect_pane
  collect_reject duplicate-marker 'two start markers'
  # Markers in the wrong order, and nothing between them.
  printf '%s\n' '  result_end: task-7' '  result_id: task-7' '  status: completed' '  body:' '  text' | collect_pane
  collect_reject malformed 'start after end'
  printf '%s\n' '  result_id: task-7' '  status: completed' '  body:' '  result_end: task-7' | collect_pane
  collect_reject empty-body 'empty body'
  printf '%s\n' '  result_id: task-7' '  status: completed' '  body:' '' '   ' '  result_end: task-7' | collect_pane
  collect_reject empty-body 'blank body'
  collect_calls_are_read_only
}

collect_rejects_state_mismatch() {
  reset_logs
  collect_answer task-7 completed 'result' | collect_pane

  # The turn has not finished: the output is not even read.
  collect_agent working 101 null > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: working'
  [ ! -s "$HERDR_TEST_AGENT_READS" ]
  # Idle, but no completion newer than the delegation: the old idle state.
  collect_agent idle 100 null > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: not-started'
  collect_agent done 100 100 > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: not-started'
  collect_agent unknown 101 null > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: unknown-state'
  [ ! -s "$HERDR_TEST_AGENT_READS" ]
  # Blocked on an approval prompt: stop with the reason, do not read it as a result.
  collect_agent blocked 101 null > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: agent-blocked'

  # Another terminal, another agent revision, or another session is not the child.
  collect_agent done 105 105 term_b > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: target-changed'
  collect_agent done 105 105 term_a 1 > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: target-changed'
  collect_agent done 105 105 | sed 's/"agent_status"/"agent_session":{"agent":"agy","kind":"id","value":"s2"},"agent_status"/' \
    > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "${COLLECT_BASELINE%\}},\"agent_session\":{\"agent\":\"agy\",\"kind\":\"id\",\"value\":\"s1\"}}"
  collect_expect 5 'collect-stop: target-changed'
  # A session that first appears after the turn is the first session.
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  # false is not revision 0: the identity is compared with its type.
  collect_agent done 105 105 term_a false > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: target-changed'

  # The pane changed while it was read.
  { collect_agent done 105 105; collect_agent done 106 106; } > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: output-changed'
  { collect_agent done 105 105; collect_agent working 106 null; } > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: output-changed'

  # A pane that changed during the read is reported as changed whatever the
  # half-read text looked like: an unfinished answer is not "end-missing" then.
  printf '%s\n' '  result_id: task-7' '  status: completed' '  body:' '  half' | collect_pane
  { collect_agent done 105 105; collect_agent working 106 null; } > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: output-changed'
  { collect_agent done 105 105; collect_agent done 105 105 term_b; } > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: target-changed'
  collect_answer task-7 completed 'result' | collect_pane

  # A baseline for another pane or a malformed one is refused before any read;
  # a failing read leaves the outcome unknown.
  collect_settled_gets
  : > "$HERDR_TEST_CALLS"
  collect_run task-7 wG:p3 "$COLLECT_BASELINE"
  assert_status 2 "$collect_rc"
  collect_run task-7 wG:p2 'not json'
  assert_status 2 "$collect_rc"
  collect_run task-7 wG:p2 '{"pane_id":"wG:p2"}'
  assert_status 2 "$collect_rc"
  collect_run task-7 wG:p2 "${COLLECT_BASELINE/\"revision\":0/\"revision\":false}"
  assert_status 2 "$collect_rc"
  collect_run task-7 wG:p2 "${COLLECT_BASELINE/\"state_change_seq\":100/\"state_change_seq\":-1}"
  assert_status 2 "$collect_rc"
  collect_run task-7 wG:p2 "${COLLECT_BASELINE%\}},\"agent_session\":\"\"}"
  assert_status 2 "$collect_rc"
  [ ! -s "$HERDR_TEST_CALLS" ]
  expect_rc 1 env HERDR_TEST_READ_RC=1 "$COLLECT_SCRIPT" task-7 wG:p2 "$COLLECT_BASELINE"
  : > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 1 'ERROR: cannot read the child agent state'
  # A result that cannot be written is one ERROR line and status 1, not a
  # collected result and not a traceback (Linux only: it needs /dev/full).
  if [ -w /dev/full ]; then
    collect_settled_gets
    set +e
    collect_err="$("$COLLECT_SCRIPT" --baseline wG:p2 2>&1 >/dev/full)"
    collect_rc=$?
    set -e
    assert_status 1 "$collect_rc"
    assert_equal 'ERROR: unexpected failure (OSError)' "$collect_err"
  fi
  for id in '' '-x' 'a b' 'a/b'; do
    expect_rc 2 "$COLLECT_SCRIPT" "$id" wG:p2 "$COLLECT_BASELINE"
  done
  expect_rc 2 "$COLLECT_SCRIPT" task-7 'not a pane' "$COLLECT_BASELINE"
  expect_rc 2 "$COLLECT_SCRIPT" task-7 -x:p2 "$COLLECT_BASELINE"
  expect_rc 2 "$COLLECT_SCRIPT" --wait 0 task-7 wG:p2 "$COLLECT_BASELINE"
  expect_rc 2 "$COLLECT_SCRIPT" --wait abc task-7 wG:p2 "$COLLECT_BASELINE"
  expect_rc 2 "$COLLECT_SCRIPT" task-7 wG:p2
  expect_rc 1 env -u HERDR_ENV "$COLLECT_SCRIPT" task-7 wG:p2 "$COLLECT_BASELINE"
  collect_calls_are_read_only
}

collect_widens_the_read_window() {
  local i reads
  # A long answer in a narrow pane: 450 body lines are above a 200-line window.
  reset_logs
  collect_settled_gets
  { for i in $(seq 1 450); do printf 'line %s\n' "$i"; done; } > "$MOCK_LOG/long-body"
  { printf '  result_id: task-7\n  status: completed\n  body:\n'
    sed 's/^/  /' "$MOCK_LOG/long-body"
    printf '  result_end: task-7\n'; } | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: completed\nbody:\nline 1' "$(printf '%s\n' "$collect_out" | sed -n '1,4p')"
  assert_equal 'line 450' "$(printf '%s\n' "$collect_out" | tail -n 1)"
  assert_number 453 "$(printf '%s\n' "$collect_out" | wc -l)"
  # Each widening reads the same pane again, and the state is checked once at the end.
  assert_file_eq $'agent read wG:p2 --source recent-unwrapped --lines 200\nagent read wG:p2 --source recent-unwrapped --lines 400\nagent read wG:p2 --source recent-unwrapped --lines 800' \
    "$HERDR_TEST_AGENT_READS"
  assert_file_eq $'agent get wG:p2\nagent read wG:p2\nagent read wG:p2\nagent read wG:p2\nagent get wG:p2' "$HERDR_TEST_CALLS"

  # Joined rows return fewer lines than were asked for, which does not mean the
  # top of the scrollback was reached: the window still widens.
  reset_logs
  collect_settled_gets
  { printf '  result_id: task-7\n  status: completed\n  body:\n'
    sed 's/^/  /' "$MOCK_LOG/long-body"
    printf '  result_end: task-7\n'; } | collect_pane
  HERDR_TEST_READ_JOIN=1 collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal 'status: completed' "$(printf '%s\n' "$collect_out" | sed -n 2p)"
  assert_contains "$collect_out" 'line 450'
  reads="$(wc -l < "$HERDR_TEST_AGENT_READS")"
  assert_at_least 3 "$reads" 'agent reads'
  # Widening stops when a wider window shows nothing new.
  reset_logs
  collect_settled_gets
  printf '%s\n' '  some tail' '  result_end: task-7' | collect_pane
  HERDR_TEST_READ_JOIN=1 collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: start-missing'
  assert_number 2 "$(wc -l < "$HERDR_TEST_AGENT_READS")"

  # The window is capped: an answer whose head is further up is not adopted.
  reset_logs
  collect_settled_gets
  { printf '  result_id: task-7\n  status: completed\n  body:\n'
    for i in $(seq 1 3500); do printf '  line %s\n' "$i"; done
    printf '  result_end: task-7\n'; } | collect_pane
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: read-limit'
  assert_equal 'agent read wG:p2 --source recent-unwrapped --lines 3200' "$(tail -n 1 "$HERDR_TEST_AGENT_READS")"
  assert_number 5 "$(wc -l < "$HERDR_TEST_AGENT_READS")"
  # The state is read again before a refusal is trusted.
  assert_number 2 "$(grep -c '^agent get ' "$HERDR_TEST_CALLS")"
  collect_calls_are_read_only
}

collect_waits_for_completion() {
  local wait_timeout agent_gets
  reset_logs
  collect_answer task-7 completed 'result' | collect_pane
  # The state seen right after the delegation is still the idle one; the turn
  # starts, then finishes. `agent wait` matches the idle state at once, so the
  # collector looks again instead of adopting it.
  { collect_agent idle 100 null; collect_agent working 101 null; collect_agent done 105 105; collect_agent done 105 105; } \
    > "$HERDR_TEST_AGENT_GETS"
  collect_run --wait 60000 task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: completed\nbody:\nresult' "$collect_out"
  # The turn is polled until it starts, then `agent wait` covers the working state.
  assert_number 1 "$(wc -l < "$HERDR_TEST_WAITS")"
  if grep -Evq '^agent wait wG:p2 --timeout [0-9]+$' "$HERDR_TEST_WAITS"; then
    printf 'unexpected agent wait call:\n%s\n' "$(<"$HERDR_TEST_WAITS")" >&2
    return 1
  fi
  wait_timeout="$(awk '{ print $5 }' "$HERDR_TEST_WAITS" | sort -n | tail -n 1)"
  assert_at_most 60000 "$wait_timeout" 'wait timeout'
  collect_calls_are_read_only

  # A turn that already finished needs no wait.
  reset_logs
  collect_settled_gets
  collect_answer task-7 completed 'result' | collect_pane
  collect_run --wait 60000 task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  [ ! -s "$HERDR_TEST_WAITS" ]

  # The timeout is a pending outcome, not a failure and not a result.
  reset_logs
  collect_agent working 101 null > "$HERDR_TEST_AGENT_GETS"
  HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR=timeout collect_run --wait 3000 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: timeout'
  assert_number 1 "$(wc -l < "$HERDR_TEST_WAITS")"
  # A child that has not started is pending when the budget ends, and `agent
  # wait` (which matches its idle state at once) is not used. One look at the
  # child spends a 1ms budget on any machine, so the outcome does not depend on
  # how much time passes; `run.sh --realtime` checks the once-a-second cadence.
  reset_logs
  collect_agent idle 100 null > "$HERDR_TEST_AGENT_GETS"
  collect_run --wait 1 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: timeout'
  [ ! -s "$HERDR_TEST_WAITS" ]
  agent_gets="$(grep -c '^agent get ' "$HERDR_TEST_CALLS" || true)"
  assert_at_least 1 "$agent_gets" 'agent gets'
  # A turn that finishes as the wait expires is still collected: the state is
  # read once more before a timeout is reported.
  reset_logs
  collect_answer task-7 completed 'late result' | collect_pane
  { collect_agent working 101 null; collect_agent done 105 105; collect_agent done 105 105; } > "$HERDR_TEST_AGENT_GETS"
  HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR=timeout collect_run --wait 3000 task-7 wG:p2 "$COLLECT_BASELINE"
  assert_status 0 "$collect_rc"
  assert_equal $'result_id: task-7\nstatus: completed\nbody:\nlate result' "$collect_out"
  # A message that merely mentions the timeout is not a timeout.
  reset_logs
  collect_agent working 101 null > "$HERDR_TEST_AGENT_GETS"
  HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR='not_found","message":"timeout' collect_run --wait 3000 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 1 'ERROR: herdr agent wait failed'
  # Without --wait a running turn is also pending, and nothing waits.
  reset_logs
  collect_agent working 101 null > "$HERDR_TEST_AGENT_GETS"
  collect_run task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: working'
  [ ! -s "$HERDR_TEST_WAITS" ]
  # A wait that fails for another reason leaves the outcome unknown.
  reset_logs
  collect_agent working 101 null > "$HERDR_TEST_AGENT_GETS"
  HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR=agent_not_found collect_run --wait 3000 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 1 'ERROR: herdr agent wait failed'
  # A blocked child ends the wait with the reason instead of waiting out the timeout.
  reset_logs
  { collect_agent working 101 null; collect_agent blocked 102 null; } > "$HERDR_TEST_AGENT_GETS"
  collect_run --wait 60000 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 5 'collect-stop: agent-blocked'
  collect_calls_are_read_only
}

child_success() {
  local body=$'summary line\nsecond line'
  HERDR_TEST_RC=0 "$CHILD_SCRIPT" wG:p2 completed "$body"
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  assert_file_eq $'status: completed\nbody:\nsummary line\nsecond line' "$HERDR_TEST_MESSAGE"
}

child_blocked() {
  HERDR_TEST_RC=0 "$CHILD_SCRIPT" wG:p2 blocked 'needs parent input'
  assert_file_eq $'status: blocked\nbody:\nneeds parent input' "$HERDR_TEST_MESSAGE"
}

invalid_arguments() {
  expect_rc 2 "$PARENT_SCRIPT" --wait 'prompt'
  expect_rc 2 "$PARENT_SCRIPT" child-agent 'prompt'
  expect_rc 2 "$PARENT_SCRIPT" wG:p2 ''
  expect_rc 2 "$CHILD_SCRIPT" wG:p1 pending 'body'
  expect_rc 2 "$CHILD_SCRIPT" invalid-parent completed 'body'
  expect_rc 2 "$CHILD_SCRIPT" wG:p1 completed ''
}

preflight_failures() {
  expect_rc 1 env -u HERDR_ENV HERDR_PANE_ID=wG:p1 PATH="$PATH" \
    "$PARENT_SCRIPT" wG:p2 prompt
  expect_rc 1 env -u HERDR_PANE_ID HERDR_ENV=1 PATH="$PATH" \
    "$PARENT_SCRIPT" wG:p2 prompt
  expect_rc 1 env -u HERDR_WORKSPACE_ID HERDR_ENV=1 HERDR_PANE_ID=wG:p1 PATH="$PATH" \
    "$PARENT_SCRIPT" wG:p2 prompt
  expect_rc 1 env HERDR_WORKSPACE_ID=wG HERDR_PANE_ID=wJ:p1 \
    "$PARENT_SCRIPT" wG:p2 prompt
  # The child wrapper pins its own pane the same way, in both directions.
  expect_rc 1 env HERDR_ENV=1 HERDR_PANE_ID=wJ:p1 PATH="$PATH" \
    "$CHILD_SCRIPT" wG:p2 completed body
  expect_rc 1 env -u HERDR_WORKSPACE_ID HERDR_ENV=1 HERDR_PANE_ID=wG:p1 PATH="$PATH" \
    "$CHILD_SCRIPT" wG:p2 completed body
  expect_rc 1 env HERDR_ENV=1 HERDR_PANE_ID=wG:p1 PATH="$TEST_TMP/empty:/usr/bin:/bin" \
    "$CHILD_SCRIPT" wG:p2 completed body
}

worktree_team_edges_are_allowed() {
  local prompt='run in the worktree team'
  # Parent checkout to linked worktree.
  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wB:p2 "$prompt"
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  grep -Fq 'Direct parent pane for result return: wG:p1 (bob)' "$HERDR_TEST_MESSAGE"
  # Linked worktree back to the parent checkout.
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wG:p2 "$prompt"
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  # Result return in both directions.
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$CHILD_SCRIPT" wG:p2 completed 'worktree team done'
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  reset_logs
  HERDR_TEST_RC=0 "$CHILD_SCRIPT" wB:p2 completed 'parent done'
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  # The edge was classified from live workspace state.
  grep -q '^workspace list' "$HERDR_TEST_CALLS"
}

cross_repo_edges_are_rejected() {
  reset_logs
  # Parent delegation into a different repository.
  expect_scope_reject repo-mismatch "$PARENT_SCRIPT" wE:p2 'prompt'
  # Result return into a different repository.
  expect_scope_reject repo-mismatch "$CHILD_SCRIPT" wE:p2 completed 'body'
  # A workspace the server does not report.
  expect_scope_reject unknown-workspace "$PARENT_SCRIPT" wJ:p2 'prompt'
  # A workspace without repository information.
  expect_scope_reject repo-mismatch "$PARENT_SCRIPT" wF:p2 'prompt'
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'agent prompt'
}

sibling_edges_are_rejected() {
  reset_logs
  # Two linked worktrees of one repository.
  expect_scope_reject sibling-worktrees env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wC:p2 'prompt'
  expect_scope_reject sibling-worktrees env HERDR_WORKSPACE_ID=wC HERDR_PANE_ID=wC:p1 \
    "$CHILD_SCRIPT" wB:p2 completed 'body'
  # Two parent checkouts of one repository.
  expect_scope_reject duplicate-checkout "$PARENT_SCRIPT" wD:p2 'prompt'
  expect_scope_reject duplicate-checkout env HERDR_WORKSPACE_ID=wD HERDR_PANE_ID=wD:p1 \
    "$CHILD_SCRIPT" wG:p2 completed 'body'
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'agent prompt'
}

write_expired_grant() {
  local source="$1" target="$2"
  python3 - "$HERDR_SCOPE_FILE" "$source" "$target" <<'PY'
import json, sys

path, source, target = sys.argv[1:4]
document = {
    "version": 1,
    "grants": [
        {
            "id": "g-expired",
            "source_workspace": source,
            "target_workspace": target,
            "task": "expired fixture",
            "granted_by": "reviewer",
            "created_at": "2020-01-01T00:00:00Z",
            "expires_at": "2020-01-02T00:00:00Z",
        }
    ],
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(document, handle, indent=2)
PY
}

grants_allow_undecidable_edges() {
  local id
  rm -f "$HERDR_SCOPE_FILE"
  reset_logs
  # Same-workspace delegation is allowed without any recorded grant.
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 'no grant needed'
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"

  # A human-recorded grant covers a sibling-worktree edge in both directions.
  id="$("$GRANT_SCRIPT" grant --source wB --target wC --by reviewer --task '#210' | awk '{print $2}')"
  [ -n "$id" ]
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wC:p2 'granted delegation'
  assert_file_eq wC:p2 "$HERDR_TEST_TARGET"
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wC HERDR_PANE_ID=wC:p1 \
    "$CHILD_SCRIPT" wB:p2 completed 'granted return'
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"

  # An expired grant is not authorization.
  "$GRANT_SCRIPT" revoke "$id" >/dev/null
  write_expired_grant wB wC
  expect_scope_reject grant-expired env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wC:p2 'prompt'

  # A target-repo grant covers any workspace of that repository, and only the
  # granted source workspace may use it.
  rm -f "$HERDR_SCOPE_FILE"
  "$GRANT_SCRIPT" grant --source wB --target-repo "$REPO_ALPHA" --by reviewer >/dev/null
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wC:p2 'repo grant'
  assert_file_eq wC:p2 "$HERDR_TEST_TARGET"
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wC HERDR_PANE_ID=wC:p1 \
    "$CHILD_SCRIPT" wB:p2 completed 'repo grant return'
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  expect_scope_reject duplicate-checkout "$PARENT_SCRIPT" wD:p2 'prompt'

  # The same repository edge becomes allowed once its source is granted.
  "$GRANT_SCRIPT" grant --source wG --target-repo "$REPO_ALPHA" --by reviewer >/dev/null
  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wD:p2 'repo grant for wG'
  assert_file_eq wD:p2 "$HERDR_TEST_TARGET"

  # A workspace without worktree information (wF) is not covered by a
  # --target-repo grant whose source is the repository-side workspace: the
  # classifier matches the grant against the repo_root the counterpart side
  # reports, and wF reports none. The wG repo grant above is active here.
  reset_logs
  expect_scope_reject repo-mismatch "$PARENT_SCRIPT" wF:p2 'prompt'
  expect_scope_reject repo-mismatch env HERDR_WORKSPACE_ID=wF HERDR_PANE_ID=wF:p1 \
    "$CHILD_SCRIPT" wG:p2 completed 'body'
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'agent prompt'

  # The same --target-repo grant covers both directions once the plain
  # workspace is its source: then the counterpart side reports the granted
  # repo_root, from either end of the edge.
  rm -f "$HERDR_SCOPE_FILE"
  "$GRANT_SCRIPT" grant --source wF --target-repo "$REPO_ALPHA" --by reviewer --task '#270' >/dev/null
  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wF:p2 'plain-source repo grant'
  assert_file_eq wF:p2 "$HERDR_TEST_TARGET"
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wF HERDR_PANE_ID=wF:p1 \
    "$CHILD_SCRIPT" wG:p2 completed 'plain-source repo grant return'
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"

  # A pair grant on the workspace IDs covers the same edge in both
  # directions without any repository knowledge.
  rm -f "$HERDR_SCOPE_FILE"
  "$GRANT_SCRIPT" grant --source wG --target wF --by reviewer --task '#270' >/dev/null
  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wF:p2 'pair grant'
  assert_file_eq wF:p2 "$HERDR_TEST_TARGET"
  reset_logs
  HERDR_TEST_RC=0 env HERDR_WORKSPACE_ID=wF HERDR_PANE_ID=wF:p1 \
    "$CHILD_SCRIPT" wG:p2 completed 'pair grant return'
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"

  # A malformed scope file fails closed instead of falling back to a shape.
  printf 'not json' > "$HERDR_SCOPE_FILE"
  expect_scope_reject scope-file-invalid "$PARENT_SCRIPT" wD:p2 'prompt'
  # ... and it never breaks same-workspace delegation.
  reset_logs
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 'same workspace with a bad scope file'
  assert_file_eq wG:p2 "$HERDR_TEST_TARGET"
  rm -f "$HERDR_SCOPE_FILE"
}

workspace_list_failure_is_rejected() {
  reset_logs
  # `herdr workspace list` fails.
  expect_scope_reject workspace-list-failed \
    env HERDR_TEST_WORKSPACES="$TEST_TMP/no-such-workspaces.json" \
    "$PARENT_SCRIPT" wB:p2 'prompt'
  # The command succeeds but the payload is not usable state.
  printf '%s\n' '{not json' > "$TEST_TMP/broken-workspaces.json"
  expect_scope_reject workspace-list-invalid-json \
    env HERDR_TEST_WORKSPACES="$TEST_TMP/broken-workspaces.json" \
    "$PARENT_SCRIPT" wB:p2 'prompt'
  printf '%s\n' '{"result":{"type":"workspace_list"}}' > "$TEST_TMP/shapeless-workspaces.json"
  expect_scope_reject workspace-list-invalid-json \
    env HERDR_TEST_WORKSPACES="$TEST_TMP/shapeless-workspaces.json" \
    "$CHILD_SCRIPT" wB:p2 completed 'body'
  # The return path fails closed the same way.
  expect_scope_reject workspace-list-failed \
    env HERDR_TEST_WORKSPACES="$TEST_TMP/no-such-workspaces.json" \
    "$CHILD_SCRIPT" wB:p2 completed 'body'
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'agent prompt'
}

self_targets_are_rejected() {
  reset_logs
  expect_scope_reject self-pane "$PARENT_SCRIPT" wG:p1 'prompt'
  expect_scope_reject self-pane "$CHILD_SCRIPT" wG:p1 completed 'body'
  # A self target stays a self target inside a linked worktree.
  expect_scope_reject self-pane env HERDR_WORKSPACE_ID=wB HERDR_PANE_ID=wB:p1 \
    "$PARENT_SCRIPT" wB:p1 'prompt'
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'agent prompt'
}

scope_grant_cli() {
  local id
  rm -f "$HERDR_SCOPE_FILE"

  # Usage and validation errors.
  expect_rc 2 "$GRANT_SCRIPT"
  expect_rc 2 "$GRANT_SCRIPT" unknown
  expect_rc 2 "$GRANT_SCRIPT" list extra
  expect_rc 2 "$GRANT_SCRIPT" revoke
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --target wC
  expect_rc 1 "$GRANT_SCRIPT" grant --target wC --by reviewer
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --by reviewer
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --target wC --target-repo "$REPO_ALPHA" --by reviewer
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --target wC --by reviewer --ttl 0
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --target-repo relative/path --by reviewer
  expect_rc 1 "$GRANT_SCRIPT" revoke missing-grant
  [ ! -e "$HERDR_SCOPE_FILE" ]

  # A grant is recorded with mode 0600 and the documented fields.
  id="$("$GRANT_SCRIPT" grant --source wB --target wC --by reviewer --task 'Issue #210' --ttl 3600 | awk '{print $2}')"
  [ -n "$id" ]
  assert_equal '600' "$(stat -c '%a' "$HERDR_SCOPE_FILE")"
  python3 - "$HERDR_SCOPE_FILE" "$id" <<'PY'
import json, sys

path, grant_id = sys.argv[1:3]
with open(path, encoding="utf-8") as handle:
    document = json.load(handle)
assert document["version"] == 1, document
grants = [grant for grant in document["grants"] if grant.get("id") == grant_id]
assert len(grants) == 1, grants
grant = grants[0]
for field in ("id", "source_workspace", "target_workspace", "task", "granted_by", "created_at", "expires_at"):
    assert field in grant, field
assert grant["source_workspace"] == "wB"
assert grant["target_workspace"] == "wC"
assert grant["task"] == "Issue #210"
assert grant["granted_by"] == "reviewer"
assert "target_repo_root" not in grant
assert grant["expires_at"] is not None
assert grant["expires_at"] > grant["created_at"]
PY
  assert_equal "$id" "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $1}')"
  assert_equal 'workspace:wC' "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $3}')"
  assert_equal 'active' "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $4}')"
  assert_equal 'reviewer' "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $7}')"

  # revoke removes exactly that record.
  "$GRANT_SCRIPT" revoke "$id" | grep -Fq "revoked $id"
  [ -z "$("$GRANT_SCRIPT" list)" ]
  expect_rc 1 "$GRANT_SCRIPT" revoke "$id"

  # A target-repo grant records the resolved repository path, not a workspace.
  id="$("$GRANT_SCRIPT" grant --source wB --target-repo "$REPO_ALPHA/" --by reviewer | awk '{print $2}')"
  assert_equal "repo:$REPO_ALPHA" "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $3}')"
  assert_equal 'never' "$("$GRANT_SCRIPT" list | awk -F'\t' '{print $5}')"
  "$GRANT_SCRIPT" revoke "$id" >/dev/null

  # Without HERDR_SCOPE_FILE, the documented default path is used.
  rm -rf "$TEST_TMP/xdg"
  env -u HERDR_SCOPE_FILE XDG_CONFIG_HOME="$TEST_TMP/xdg" \
    "$GRANT_SCRIPT" grant --source wG --target wB --by reviewer >/dev/null
  [ -f "$TEST_TMP/xdg/herdr/delegation-scope.json" ]
  assert_equal '600' "$(stat -c '%a' "$TEST_TMP/xdg/herdr/delegation-scope.json")"

  # A malformed file is reported, never rewritten.
  printf 'not json' > "$HERDR_SCOPE_FILE"
  expect_rc 1 "$GRANT_SCRIPT" grant --source wB --target wC --by reviewer
  expect_rc 1 "$GRANT_SCRIPT" list
  assert_equal 'not json' "$(<"$HERDR_SCOPE_FILE")"
  rm -f "$HERDR_SCOPE_FILE"
}

worktree_team_start_flow() {
  local task_file="$TEST_TMP/task.md"
  printf '%s\n' 'Goal: implement the delegated work' 'Acceptance: tests pass' > "$task_file"

  # The scope check runs before anything is started or written.
  reset_logs
  expect_scope_reject repo-mismatch "$START_SCRIPT" wE:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # A worktree-team edge runs start, bounded wait, rename, then the wrapper.
  reset_logs
  HERDR_TEST_RC=0 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  assert_number 1 "$(wc -l < "$HERDR_TEST_STARTS")"
  grep -Fqx 'agent start impl --kind pi --pane wB:p2 --timeout 60000 -- --provider anthropic --model claude-sonnet-4-5 --thinking high' "$HERDR_TEST_STARTS"
  assert_number 1 "$(wc -l < "$HERDR_TEST_WAITS")"
  grep -Fqx 'agent wait wB:p2 --until idle --until done --until blocked --timeout 60000' "$HERDR_TEST_WAITS"
  grep -Fqx 'wB:p2 impl' "$HERDR_TEST_RENAMES"
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  grep -Fq 'Goal: implement the delegated work' "$HERDR_TEST_MESSAGE"
  grep -Fq 'Direct parent pane for result return: wG:p1 (bob)' "$HERDR_TEST_MESSAGE"

  # A readiness failure stops before the prompt call.
  reset_logs
  expect_rc 1 env HERDR_TEST_WAIT_RC=1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  [ -s "$HERDR_TEST_STARTS" ]
  assert_number 1 "$(wc -l < "$HERDR_TEST_WAITS")"
  [ ! -e "$HERDR_TEST_TARGET" ]

  # A failed start stops before the wait and the prompt.
  reset_logs
  expect_rc 1 env HERDR_TEST_START_RC=1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  [ -s "$HERDR_TEST_STARTS" ]
  [ ! -s "$HERDR_TEST_WAITS" ]
  [ ! -s "$HERDR_TEST_RENAMES" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # A failed rename stops before the prompt.
  reset_logs
  expect_rc 1 env HERDR_TEST_RENAME_RC=1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  [ -s "$HERDR_TEST_STARTS" ]
  grep -Fqx 'wB:p2 impl' "$HERDR_TEST_RENAMES"
  [ ! -e "$HERDR_TEST_TARGET" ]

  # Validation failures happen before any herdr write.
  reset_logs
  expect_rc 1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking extreme "$task_file"
  expect_rc 1 "$START_SCRIPT" wB:p2 impl \
    --provider $'bad\nprovider' --model claude-sonnet-4-5 --thinking high "$task_file"
  expect_rc 1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$TEST_TMP/missing-task.md"
  : > "$task_file"
  expect_rc 1 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider anthropic --model claude-sonnet-4-5
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]
}

# Fixtures for the profile mode of worktree-team-start.sh. Every profile lives
# under a temporary PI_CODING_AGENT_DIR, so the real user profiles are never
# read, and --resolver replaces the model-spec resolver (always an absolute
# path, as the script passes it through unchanged).
profile_home() { # <tag> -> prints the temporary agent dir
  local home="$TEST_TMP/pi-agent-$1"
  mkdir -p "$home/pi-development/profiles"
  printf '%s' "$home"
}

write_profile_fixture() { # <agent-dir> <name> <json>
  printf '%s\n' "$3" > "$1/pi-development/profiles/$2.json"
}

write_profile_resolvers() {
  # Both stubs answer only a harness-aware call: team-record.sh must name the
  # harness, so a producer that stopped doing so would fail here instead of
  # silently resolving through the wrong grammar.
  cat > "$TEST_TMP/resolver-ok.sh" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" != --harness ]; then
  printf 'result=unknown\n'
  exit 1
fi
case "${2:-}" in
  pi) printf 'harness=pi provider=stub model=stub requested=high supported=high effective=high result=ok verification=exact thinking_level_map={}\n' ;;
  claude) printf 'harness=claude provider= model=stub requested=high supported= effective= result=ok verification=postlaunch permission_mode=auto\n' ;;
  *) printf 'result=unknown\n'; exit 1 ;;
esac
STUB
  cat > "$TEST_TMP/resolver-marker.sh" <<STUB
#!/usr/bin/env bash
printf 'called\n' >> "$TEST_TMP/resolver-calls"
if [ "\${1:-}" != --harness ]; then
  printf 'result=unknown\n'
  exit 1
fi
printf 'harness=%s result=ok verification=postlaunch\n' "\${2:-}"
STUB
  chmod +x "$TEST_TMP/resolver-ok.sh" "$TEST_TMP/resolver-marker.sh"
}

# Fixtures for the Claude paths of the shared launcher. The trusted directory is
# the only one a state file approves; the fake `claude auth status` answers with
# $HERDR_TEST_CLAUDE_CONFIG_DIR when it is set and with
# $HERDR_TEST_CLAUDE_HOME/.claude otherwise, so both state-file locations are
# exercised without a real CLI or a real user profile.
LAUNCHER="$HERDR_DIR/scripts/start-agent.sh"
CLAUDE_TRUSTED_DIR="$TEST_TMP/claude-worktree"
CLAUDE_UNTRUSTED_DIR="$TEST_TMP/claude-worktree-untrusted"
mkdir -p "$CLAUDE_TRUSTED_DIR" "$CLAUDE_UNTRUSTED_DIR"

write_claude_trust() { # <config-dir> <approved-path>
  mkdir -p "$1"
  printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}}}\n' "$(realpath -m -- "$2")" > "$1/.claude.json"
}

# An explicit CLAUDE_CONFIG_DIR fixture and a default config-home fixture. Both
# approve only $CLAUDE_TRUSTED_DIR, so the two state-file locations can be
# exercised independently.
CLAUDE_EXPLICIT_CONFIG_DIR="$TEST_TMP/claude-config"
write_claude_trust "$CLAUDE_EXPLICIT_CONFIG_DIR" "$CLAUDE_TRUSTED_DIR"
write_claude_trust "$HERDR_TEST_CLAUDE_HOME" "$CLAUDE_TRUSTED_DIR"

claude_config_dir() { # <tag> -> prints a fresh, unapproved config directory
  local dir="$TEST_TMP/claude-config-$1"
  mkdir -p "$dir"
  rm -f "$dir/.claude.json"
  printf '%s' "$dir"
}

# Line number of the first match, or nothing.
line_of() { # <text> <pattern>
  printf '%s\n' "$1" | grep -n "$2" | head -n 1 | cut -d: -f1
}

worktree_team_start_profile_mode() {
  local task_file="$TEST_TMP/profile-task.md" home launch err
  printf '%s\n' 'Goal: coordinate the worktree team' 'Acceptance: the team reports back' > "$task_file"
  write_profile_resolvers

  home="$(profile_home default)"
  write_profile_fixture "$home" default '{
  "pr_fix_shared_with_impl": true,
  "roles": {
    "impl": {"provider": "impl-provider", "model": "impl-model", "thinking": "high"},
    "review": {"provider": "review-provider", "model": "review-model", "thinking": "medium"},
    "pr-fix": {"provider": "impl-provider", "model": "impl-model", "thinking": "high"},
    "orchestrator": {"provider": "openrouter", "model": "anthropic/claude-x", "thinking": "max"}
  }
}'
  write_profile_fixture "$home" crew '{
  "pr_fix_shared_with_impl": true,
  "roles": {
    "impl": {"provider": "impl-provider", "model": "impl-model", "thinking": "high"},
    "review": {"provider": "review-provider", "model": "review-model", "thinking": "medium"},
    "pr-fix": {"provider": "impl-provider", "model": "impl-model", "thinking": "high"},
    "orchestrator": {"provider": "openai-codex", "model": "gpt-6.1-sol", "thinking": "high"}
  }
}'

  # The default profile supplies all three flags; the task text stays intact and
  # the launch line is appended before the wrapper's return instruction.
  reset_logs
  err="$(HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --resolver "$TEST_TMP/resolver-ok.sh" "$task_file" 2>&1 >/dev/null)"
  assert_number 1 "$(wc -l < "$HERDR_TEST_STARTS")"
  grep -Fqx 'agent start orchestrator --kind pi --pane wB:p2 --timeout 60000 -- --provider openrouter --model anthropic/claude-x --thinking max' "$HERDR_TEST_STARTS"
  assert_number 1 "$(wc -l < "$HERDR_TEST_WAITS")"
  grep -Fqx 'wB:p2 orchestrator' "$HERDR_TEST_RENAMES"
  launch='launch: profile=default role=orchestrator harness=pi spec=pi:openrouter/anthropic/claude-x/max spec_source=profile origin=default'
  grep -Fqx "$launch" <<< "$err"
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  grep -Fq 'Goal: coordinate the worktree team' "$HERDR_TEST_MESSAGE"
  assert_number 1 "$(grep -c '^launch: ' "$HERDR_TEST_MESSAGE")"
  grep -Fqx "$launch" "$HERDR_TEST_MESSAGE"
  awk '/^launch: /{ l=NR } /Direct parent pane for result return/{ r=NR } END { exit !(l && r && l < r) }' "$HERDR_TEST_MESSAGE"

  # --profile selects another profile and reports source=explicit.
  reset_logs
  err="$(HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --profile crew --resolver "$TEST_TMP/resolver-ok.sh" "$task_file" 2>&1 >/dev/null)"
  grep -Fqx 'agent start orchestrator --kind pi --pane wB:p2 --timeout 60000 -- --provider openai-codex --model gpt-6.1-sol --thinking high' "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=crew role=orchestrator harness=pi spec=pi:openai-codex/gpt-6.1-sol/high spec_source=profile origin=explicit' <<< "$err"

  # active selects the profile when --profile is absent.
  printf 'crew\n' > "$home/pi-development/active"
  reset_logs
  err="$(HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --resolver "$TEST_TMP/resolver-ok.sh" "$task_file" 2>&1 >/dev/null)"
  grep -Fqx 'launch: profile=crew role=orchestrator harness=pi spec=pi:openai-codex/gpt-6.1-sol/high spec_source=profile origin=active' <<< "$err"
  rm -f "$home/pi-development/active"

  # The explicit mode reads no profile at all, even when none exists.
  reset_logs
  err="$(HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$TEST_TMP/no-such-pi-agent" "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file" 2>&1 >/dev/null)"
  grep -Fqx 'agent start impl --kind pi --pane wB:p2 --timeout 60000 -- --provider anthropic --model claude-sonnet-4-5 --thinking high' "$HERDR_TEST_STARTS"
  launch='launch: profile=- role=- harness=pi spec=pi:anthropic/claude-sonnet-4-5/high spec_source=explicit origin=explicit'
  grep -Fqx "$launch" <<< "$err"
  grep -Fqx "$launch" "$HERDR_TEST_MESSAGE"
}

worktree_team_start_profile_failures() {
  local task_file="$TEST_TMP/profile-error-task.md" home empty_home fake_root
  local claude_home claude_task claude_err rc_claude unknown_err rc_unknown
  local legacy_err pi_err
  printf '%s\n' 'Goal: fail closed' > "$task_file"
  write_profile_resolvers

  home="$(profile_home errors)"
  write_profile_fixture "$home" default '{
  "pr_fix_shared_with_impl": true,
  "roles": {
    "impl": {"provider": "p", "model": "m", "thinking": "high"},
    "review": {"provider": "p", "model": "m", "thinking": "high"},
    "pr-fix": {"provider": "p", "model": "m", "thinking": "high"}
  }
}'

  # An explicitly empty option value is a usage error, not an omitted option.
  # The active profile here has an orchestrator, so `--profile ""` would
  # otherwise resolve that profile and start an agent (the Round 1 finding).
  empty_home="$(profile_home empty-options)"
  write_profile_fixture "$empty_home" default '{
  "pr_fix_shared_with_impl": true,
  "roles": {
    "impl": {"provider": "p", "model": "m", "thinking": "high"},
    "review": {"provider": "p", "model": "m", "thinking": "high"},
    "pr-fix": {"provider": "p", "model": "m", "thinking": "high"},
    "orchestrator": {"provider": "p", "model": "orch", "thinking": "max"}
  }
}'
  printf 'default\n' > "$empty_home/pi-development/active"
  reset_logs
  rm -f "$TEST_TMP/resolver-calls"
  expect_rc 2 env PI_CODING_AGENT_DIR="$empty_home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --profile "" --resolver "$TEST_TMP/resolver-marker.sh" "$task_file"
  expect_rc 2 env PI_CODING_AGENT_DIR="$empty_home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --provider "" --resolver "$TEST_TMP/resolver-marker.sh" "$task_file"
  expect_rc 2 env PI_CODING_AGENT_DIR="$empty_home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --resolver "" "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --role "" \
    --provider p --model m --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider "" --model m --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider p --model "" --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider p --model m --thinking "" "$task_file"
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]
  [ ! -e "$TEST_TMP/resolver-calls" ]

  # Mode combinations fail closed with a usage status and start nothing.
  reset_logs
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --role orchestrator --provider p --model m --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --role orchestrator --provider p "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider p "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --provider p --model m "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --thinking high "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --profile default "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl --resolver "$TEST_TMP/resolver-ok.sh" "$task_file"
  expect_rc 2 "$START_SCRIPT" wB:p2 impl "$task_file"
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # An unknown role keeps team-record's usage status and starts nothing.
  reset_logs
  expect_rc 2 env PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 impl \
    --role reviewer --resolver "$TEST_TMP/resolver-ok.sh" "$task_file"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A profile without the role fails closed, and a missing explicit profile
  # never falls back to active or default.
  reset_logs
  expect_rc 1 env PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --resolver "$TEST_TMP/resolver-ok.sh" "$task_file"
  expect_rc 1 env PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --profile ghost --resolver "$TEST_TMP/resolver-ok.sh" "$task_file"
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # The scope check runs before profile resolution: a rejected edge exits 3
  # and the resolver is never called.
  reset_logs
  rm -f "$TEST_TMP/resolver-calls"
  expect_scope_reject repo-mismatch env PI_CODING_AGENT_DIR="$home" \
    "$START_SCRIPT" wE:p2 orchestrator --role orchestrator \
    --resolver "$TEST_TMP/resolver-marker.sh" "$task_file"
  [ ! -e "$TEST_TMP/resolver-calls" ]
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A team-record that prints no record is this script's own error (exit 1),
  # and the helper path comes from the script location, not the caller's cwd.
  fake_root="$TEST_TMP/fake-package"
  rm -rf "$fake_root"
  mkdir -p "$fake_root/herdr" "$fake_root/scripts/pi-development"
  cp -R "$HERDR_DIR/scripts" "$fake_root/herdr/scripts"
  # lib/role-spec.mjs imports the shared grammar, so the fake package needs the
  # same library tree as the real one.
  cp -R "$HERDR_DIR/../scripts/pi-development/lib" "$fake_root/scripts/pi-development/lib"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_root/scripts/pi-development/team-record.sh"
  chmod +x "$fake_root/scripts/pi-development/team-record.sh"
  reset_logs
  (cd "$TEST_TMP" && expect_rc 1 env PI_CODING_AGENT_DIR="$home" \
    "$fake_root/herdr/scripts/worktree-team-start.sh" wB:p2 orchestrator --role orchestrator "$task_file")
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # A record without the resolved role key is also this script's error.
  cat > "$fake_root/scripts/pi-development/team-record.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'command=resolve profile=default source=default present=true result=ok\n'
exit 0
FAKE
  chmod +x "$fake_root/scripts/pi-development/team-record.sh"
  reset_logs
  (cd "$TEST_TMP" && expect_rc 1 env PI_CODING_AGENT_DIR="$home" \
    "$fake_root/herdr/scripts/worktree-team-start.sh" wB:p2 orchestrator --role orchestrator "$task_file")
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A stored Claude role resolves to a `claude:` specification and stops before
  # any herdr call while the workspace is untrusted, so the profile path can
  # never start a harness it cannot verify. The successful profile start is
  # covered by worktree_team_start_claude_mode.
  local claude_home claude_task claude_err
  claude_home="$(profile_home claude)"
  claude_task="$TEST_TMP/claude-task.md"
  printf '%s\n' 'Goal: a claude orchestrator' > "$claude_task"
  write_profile_fixture "$claude_home" default '{
  "pr_fix_shared_with_impl": false,
  "roles": {
    "impl": {"provider": "p", "model": "m", "thinking": "high"},
    "review": {"provider": "p", "model": "m", "thinking": "high"},
    "pr-fix": {"provider": "p", "model": "m", "thinking": "high"},
    "orchestrator": {"harness": "claude", "model": "claude-haiku-5-5", "effort": "high", "permission_mode": "auto"}
  }
}'
  reset_logs
  set +e
  claude_err="$(HERDR_TEST_RC=0 HERDR_TEST_PANE_CWD="$CLAUDE_UNTRUSTED_DIR" \
    PI_CODING_AGENT_DIR="$claude_home" "$START_SCRIPT" wB:p2 orchestrator \
    --role orchestrator --resolver "$TEST_TMP/resolver-ok.sh" "$claude_task" 2>&1 >/dev/null)"
  rc_claude=$?
  set -e
  assert_status 1 "$rc_claude"
  grep -Fq "claude-trust: $CLAUDE_UNTRUSTED_DIR が未承認です" <<< "$claude_err"
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -s "$HERDR_TEST_WAITS" ]
  [ ! -e "$HERDR_TEST_TARGET" ]

  # An unknown harness prefix is rejected too, rather than read as a provider.
  cat > "$fake_root/scripts/pi-development/team-record.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'command=resolve profile=default source=default present=true result=ok orchestrator=codex:model/high\n'
exit 0
FAKE
  chmod +x "$fake_root/scripts/pi-development/team-record.sh"
  reset_logs
  set +e
  unknown_err="$( (cd "$TEST_TMP" && HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" \
    "$fake_root/herdr/scripts/worktree-team-start.sh" wB:p2 orchestrator --role orchestrator "$task_file") 2>&1 >/dev/null)"
  rc_unknown=$?
  set -e
  assert_status 1 "$rc_unknown"
  grep -Fq 'not a usable role specification: codex:model/high' <<< "$unknown_err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A legacy unprefixed spec from an older producer still launches, and the
  # shared launcher prints it as the canonical prefixed specification.
  cat > "$fake_root/scripts/pi-development/team-record.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'command=resolve profile=default source=default present=true result=ok orchestrator=openrouter/anthropic/claude-x/max\n'
exit 0
FAKE
  chmod +x "$fake_root/scripts/pi-development/team-record.sh"
  reset_logs
  legacy_err="$( (cd "$TEST_TMP" && HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" \
    "$fake_root/herdr/scripts/worktree-team-start.sh" wB:p2 orchestrator --role orchestrator "$task_file") 2>&1 >/dev/null)"
  grep -Fqx 'agent start orchestrator --kind pi --pane wB:p2 --timeout 60000 -- --provider openrouter --model anthropic/claude-x --thinking max' "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=default role=orchestrator harness=pi spec=pi:openrouter/anthropic/claude-x/max spec_source=profile origin=default' <<< "$legacy_err"

  # A `pi:` prefixed spec from the current producer launches the same way.
  cat > "$fake_root/scripts/pi-development/team-record.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'command=resolve profile=default source=default present=true result=ok orchestrator=pi:openrouter/anthropic/claude-x/max\n'
exit 0
FAKE
  chmod +x "$fake_root/scripts/pi-development/team-record.sh"
  reset_logs
  pi_err="$( (cd "$TEST_TMP" && HERDR_TEST_RC=0 PI_CODING_AGENT_DIR="$home" \
    "$fake_root/herdr/scripts/worktree-team-start.sh" wB:p2 orchestrator --role orchestrator "$task_file") 2>&1 >/dev/null)"
  grep -Fqx 'agent start orchestrator --kind pi --pane wB:p2 --timeout 60000 -- --provider openrouter --model anthropic/claude-x --thinking max' "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=default role=orchestrator harness=pi spec=pi:openrouter/anthropic/claude-x/max spec_source=profile origin=default' <<< "$pi_err"
  assert_number 1 "$(wc -l < "$HERDR_TEST_STARTS")"
}

shared_launcher_pi_arguments() {
  local err marker

  # Explicit mode: the flags become the canonical specification, the launch line
  # precedes the start, and the launcher's effective line follows the start.
  reset_logs
  marker='agent-start-marker'
  err="$(HERDR_TEST_START_MARKER="$marker" "$LAUNCHER" wB:p2 impl \
    --harness pi --provider openrouter --model anthropic/claude-x --thinking max 2>&1 >/dev/null)"
  grep -Fqx 'agent start impl --kind pi --pane wB:p2 --timeout 60000 -- --provider openrouter --model anthropic/claude-x --thinking max' "$HERDR_TEST_STARTS"
  grep -Fqx 'agent wait wB:p2 --until idle --until done --until blocked --timeout 60000' "$HERDR_TEST_WAITS"
  grep -Fqx 'launch: profile=- role=- harness=pi spec=pi:openrouter/anthropic/claude-x/max spec_source=explicit origin=explicit' <<< "$err"
  grep -Fqx 'effective: harness=pi provider=openrouter model=anthropic/claude-x effort=- thinking=max permission_requested=- requested=pi:openrouter/anthropic/claude-x/max' <<< "$err"
  [ "$(line_of "$err" '^launch: ')" -lt "$(line_of "$err" '^agent-start-marker$')" ]
  [ "$(line_of "$err" '^agent-start-marker$')" -lt "$(line_of "$err" '^effective: ')" ]
  refute_stdin 'the explicit launch prints no probe line' '^probe: ' <<< "$err"

  # A canonical specification from a profile and a legacy unprefixed value are
  # parsed by the shared grammar and launched with the same three flags.
  reset_logs
  err="$("$LAUNCHER" wB:p2 impl --spec 'pi:opencode-go/deepseek-v4.1-flash/max' \
    --profile crew --role impl --spec-source profile --origin active 2>&1 >/dev/null)"
  grep -Fqx 'agent start impl --kind pi --pane wB:p2 --timeout 60000 -- --provider opencode-go --model deepseek-v4.1-flash --thinking max' "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=crew role=impl harness=pi spec=pi:opencode-go/deepseek-v4.1-flash/max spec_source=profile origin=active' <<< "$err"

  reset_logs
  err="$("$LAUNCHER" wB:p2 impl --spec 'openrouter/anthropic/claude-x/max' 2>&1 >/dev/null)"
  grep -Fqx 'agent start impl --kind pi --pane wB:p2 --timeout 60000 -- --provider openrouter --model anthropic/claude-x --thinking max' "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=- role=- harness=pi spec=pi:openrouter/anthropic/claude-x/max spec_source=explicit origin=explicit' <<< "$err"

  # A model ID may contain `/`: the provider is the first segment and the
  # thinking level the last one.
  reset_logs
  err="$("$LAUNCHER" wB:p2 impl --harness pi --provider openrouter --model 'anthropic/claude-x' --thinking high 2>&1 >/dev/null)"
  grep -Fqx 'launch: profile=- role=- harness=pi spec=pi:openrouter/anthropic/claude-x/high spec_source=explicit origin=explicit' <<< "$err"

  # Mixed, partial, and other-harness flags are usage errors that start nothing.
  reset_logs
  expect_rc 2 "$LAUNCHER" wB:p2 impl --harness pi --model m --effort high --permission-mode auto
  expect_rc 2 "$LAUNCHER" wB:p2 impl --provider p --model m
  expect_rc 2 "$LAUNCHER" wB:p2 impl --harness claude --model m --thinking high
  # Only the resolver fills a Claude permission-mode default; the launcher
  # still requires the complete three-field specification.
  expect_rc 2 "$LAUNCHER" wB:p2 impl --harness claude --model m --effort high
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'claude:claude-haiku-5-5/high'
  expect_rc 2 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --provider p
  expect_rc 2 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --model m
  expect_rc 2 "$LAUNCHER" wB:p2 impl --spec ''
  expect_rc 2 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --harness codex
  expect_rc 2 "$LAUNCHER" wB:p2 impl
  expect_rc 2 "$LAUNCHER" wB:p2
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A usable argument shape with an unusable value is exit 1, not usage.
  expect_rc 1 "$LAUNCHER" wB:p2 impl --provider p --model m --thinking extreme
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'codex:model/high'
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'claude:claude-haiku-5-5/minimal/auto'
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'claude:claude-haiku-5-5/high/bypassPermissions'
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --harness claude
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --timeout 0
  expect_rc 1 "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high' --probe-timeout 400000
  expect_rc 1 "$LAUNCHER" bad-pane impl --spec 'pi:p/m/high'
  expect_rc 1 "$LAUNCHER" wB:p2 'bad name' --spec 'pi:p/m/high'
  [ ! -s "$HERDR_TEST_STARTS" ]
  [ ! -s "$HERDR_TEST_WAITS" ]

  # A blocked readiness state stops before anything else happens.
  reset_logs
  expect_rc 1 env HERDR_TEST_AGENT_STATUS=blocked \
    "$LAUNCHER" wB:p2 impl --spec 'pi:p/m/high'
  [ -s "$HERDR_TEST_STARTS" ]
}

shared_launcher_pi_effective() {
  local err rc mode kind

  # The launcher reads the session record, not the agent's environment, so a
  # matching record is enough even when $PI_* is absent.
  reset_logs
  err="$(HERDR_TEST_PI_SESSION_MODE=match "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  grep -Fqx 'effective: harness=pi provider=openai-codex model=gpt-6.2-sol effort=- thinking=max permission_requested=- requested=pi:openai-codex/gpt-6.2-sol/max' <<< "$err"

  # Pi writes the record only on its first turn; the launcher's startup probe
  # makes it appear before the task is delegated.
  reset_logs
  err="$(HERDR_TEST_PI_SESSION_MODE=on-prompt "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  grep -Fqx 'effective: harness=pi provider=openai-codex model=gpt-6.2-sol effort=- thinking=max permission_requested=- requested=pi:openai-codex/gpt-6.2-sol/max' <<< "$err"
  grep -Fq 'Startup check from the shared launcher' "$HERDR_TEST_MESSAGE"
  # A mismatch in any of the three launch values stops before delegating.
  for mode in provider-mismatch model-mismatch thinking-mismatch; do
    reset_logs
    set +e
    err="$(HERDR_TEST_PI_SESSION_MODE="$mode" "$LAUNCHER" wB:p2 impl --harness pi \
      --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
    rc=$?
    set -e
    assert_status 1 "$rc"
    grep -Fq 'does not match the requested specification' <<< "$err"
    refute_stdin "$mode: a mismatch stops before reporting effective values" '^effective: ' <<< "$err"
  done

  # An unusable agent_session and a record that never appears stop as well.
  # From here on the launcher runs on a virtual clock (vclock_new): its own
  # sleeps carry it to the deadline, so how long the machine takes, and how
  # many phases of the one budget it spends first, cannot change the outcome.
  for kind in id empty missing; do
    reset_logs
    set +e
    err="$(HERDR_TEST_VCLOCK="$(vclock_new)" HERDR_TEST_PI_SESSION_KIND="$kind" "$LAUNCHER" wB:p2 impl --harness pi \
      --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
    rc=$?
    set -e
    assert_status 1 "$rc"
    grep -Fq 'usable agent_session path' <<< "$err"
    refute_stdin "$kind: an unusable agent_session stops before reporting effective values" '^effective: ' <<< "$err"
  done

  # The deadline is not what these cases test: only the record content is. One
  # budget covers the path lookup, the startup prompt, and the record read; on
  # the virtual clock the first two spend none of it, so the read is always the
  # phase that expires.
  for mode in empty partial no-write; do
    reset_logs
    set +e
    err="$(HERDR_TEST_VCLOCK="$(vclock_new)" HERDR_TEST_PI_SESSION_MODE="$mode" "$LAUNCHER" wB:p2 impl --harness pi \
      --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
    rc=$?
    set -e
    assert_status 1 "$rc"
    grep -Fq 'did not report model and thinking values' <<< "$err"
    refute_stdin "$mode: a record without model and thinking stops before reporting effective values" '^effective: ' <<< "$err"
  done
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=invalid "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Eq 'unreadable entry|initial entries are missing before the conversation' <<< "$err"
  refute_stdin 'an unreadable session record stops before reporting effective values' '^effective: ' <<< "$err"

  # Only the first model_change and thinking_level_change are authoritative: a
  # later switch must not win, and a wrong first value is not repaired by a
  # later matching one.
  reset_logs
  err="$(HERDR_TEST_PI_SESSION_MODE=first-match-later-mismatch "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  grep -Fqx 'effective: harness=pi provider=openai-codex model=gpt-6.2-sol effort=- thinking=max permission_requested=- requested=pi:openai-codex/gpt-6.2-sol/max' <<< "$err"
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=first-mismatch-later-match "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  refute_stdin 'a wrong first value is not repaired by a later match' '^effective: ' <<< "$err"

  # The first thinking level is authoritative too.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=first-thinking-mismatch-later-match "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'does not match the requested specification' <<< "$err"
  refute_stdin 'a wrong first thinking level stops before reporting effective values' '^effective: ' <<< "$err"

  # A broken initial entry is not skipped for a later matching one.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=broken-initial "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'unreadable' <<< "$err"
  refute_stdin 'a broken initial entry is not skipped for a later match' '^effective: ' <<< "$err"

  # More than one JSON value on an initial line is not skipped for a later one.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=multi-value "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'multiple entries on one line' <<< "$err"
  refute_stdin 'a line with several JSON values is not skipped for a later match' '^effective: ' <<< "$err"

  # A conversation entry before both initial values stops the read.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=initial-then-message "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'initial entries are missing before the conversation' <<< "$err"
  refute_stdin 'a conversation entry before the initial values stops the read' '^effective: ' <<< "$err"

  # A custom_message line is also a conversation boundary and is not parsed.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_MODE=initial-then-custom-message "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'initial entries are missing before the conversation' <<< "$err"
  refute_stdin 'a custom message before the initial values stops the read' '^effective: ' <<< "$err"

  # One deadline covers the path lookup, the probe, and the record. The
  # bounded call itself must stop at the deadline, not after a slow IPC reply:
  # a lookup that would take 1.45s of a 1000ms budget is given the budget (less
  # the millisecond the launcher spent reading the clock), and the launch stops
  # in the phase that spent it.
  reset_logs
  set +e
  err="$(HERDR_TEST_VCLOCK="$(vclock_new)" HERDR_TEST_PI_SESSION_PATH_DELAY=1.45 "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'did not report a usable agent_session path within 1000ms' <<< "$err"
  refute_stdin 'the path lookup and the probe share one deadline' '^effective: ' <<< "$err"
  assert_number 1 "$(wc -l < "$HERDR_TEST_TIMEOUTS")" 'bounded calls'
  assert_at_most 1000 "$(timeout_ms_of_call 1)" 'the lookup is bounded by the budget'
  assert_at_least 900 "$(timeout_ms_of_call 1)" 'the lookup is bounded by the whole budget'

  # The probe gets what the lookup left: 0.2s of the budget is gone, so the
  # startup prompt is bounded to what remains (about 0.8s) and a record that
  # needs 2.0s to appear stops the launch in the prompt phase, without
  # reporting effective values.
  reset_logs
  set +e
  err="$(HERDR_TEST_VCLOCK="$(vclock_new)" HERDR_TEST_PI_SESSION_PATH_DELAY=0.2 HERDR_TEST_PI_SESSION_MODE=on-prompt-late \
    HERDR_TEST_PI_SESSION_LATE_DELAY=2.0 "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'could not be prompted to write its startup record within the remaining time' <<< "$err"
  refute_stdin 'a record that appears after the deadline stops the launch' '^effective: ' <<< "$err"
  assert_number 2 "$(wc -l < "$HERDR_TEST_TIMEOUTS")" 'bounded calls'
  assert_at_most 800 "$(timeout_ms_of_call 2)" 'the prompt is bounded by what the lookup left'
  assert_at_least 700 "$(timeout_ms_of_call 2)" 'the prompt is bounded by what the lookup left'
}

shared_launcher_claude_preflight() {
  local case_name config err rc probe settings command_line empty_home
  local expected_state trusted_path
  probe="$TMPDIR/agent-harness/claude-spec/wB_p2.json"
  settings="$TMPDIR/agent-harness/claude-spec/wB_p2.settings.json"

  # A logged-out CLI stops before the pane is even inspected, and the helper's
  # record never carries the account email.
  reset_logs
  set +e
  err="$(HERDR_TEST_CLAUDE_LOGGED_IN=false HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'Claude is not ready to start: command=auth-status result=unauthenticated' <<< "$err"
  refute_stdin 'the auth failure never prints the account email' 'never-printed@example.invalid' <<< "$err"
  refute_stdin 'the auth failure never mentions the email field' 'email' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]
  refute_call 'pane get '

  # The trust file is read-only and fail closed: a missing file, an unreadable
  # file, invalid JSON, an unexpected shape, `false`, and a project without the
  # key are all unapproved, and the file is byte-identical afterwards. The stop
  # line names the writer command a human can run and the shared procedure.
  for case_name in missing false invalid no-key unreadable unexpected-shape trailing-json infinity; do
    config="$(claude_config_dir "$case_name")"
    rm -f "$config/before"
    case "$case_name" in
      missing) ;;
      false)
        printf '{"projects":{"%s":{"hasTrustDialogAccepted":false}}}\n' \
          "$(realpath -m -- "$CLAUDE_TRUSTED_DIR")" > "$config/.claude.json"
        ;;
      invalid) printf 'not json\n' > "$config/.claude.json" ;;
      no-key)
        printf '{"projects":{"%s":{"hasCompletedProjectOnboarding":true}}}\n' \
          "$(realpath -m -- "$CLAUDE_TRUSTED_DIR")" > "$config/.claude.json"
        ;;
      unreadable) printf '{"projects":{}}\n' > "$config/.claude.json" ;;
      unexpected-shape) printf '[]\n' > "$config/.claude.json" ;;
      trailing-json)
        # A valid record followed by a second JSON value: `jq` would evaluate
        # the first value alone, so the reader must reject the document.
        printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}}}{"projects":{}}\n' \
          "$(realpath -m -- "$CLAUDE_TRUSTED_DIR")" > "$config/.claude.json"
        ;;
      infinity)
        # One document, but with a non-standard JSON constant. `jq` accepts
        # `Infinity` and would let the start through; the CLI rejects the file.
        printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}},"note":Infinity}\n' \
          "$(realpath -m -- "$CLAUDE_TRUSTED_DIR")" > "$config/.claude.json"
        ;;
    esac
    [ ! -e "$config/.claude.json" ] || cp "$config/.claude.json" "$config/before"
    [ "$case_name" != unreadable ] || chmod 000 "$config/.claude.json"
    case "$case_name" in
      missing) expected_state='missing-file' ;;
      no-key) expected_state='missing-key' ;;
      invalid) expected_state='invalid-json' ;;
      trailing-json) expected_state='invalid-json' ;;
      infinity) expected_state='invalid-json' ;;
      *) expected_state="$case_name" ;;
    esac
    reset_logs
    set +e
    err="$(CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
      "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
      --permission-mode auto 2>&1 >/dev/null)"
    rc=$?
    set -e
    assert_status 1 "$rc"
    trusted_path="$(realpath -m -- "$CLAUDE_TRUSTED_DIR")"
    grep -Fqx "claude-trust: $trusted_path が未承認です（state: $expected_state）。人間が \`'$TRUST_SCRIPT' '$trusted_path'\` を実行して承認を記録するか、そのディレクトリで claude を一度起動して TUI で trust を承認してください。手順: herdr/SKILL.md の \"Claude trust approval\"。" <<< "$err"
    [ ! -s "$HERDR_TEST_STARTS" ]
    refute_stdin "$case_name: a refused trust prints no launch line" '^launch: ' <<< "$err"
    refute_stdin "$case_name: a refused trust prints no probe line" '^probe: ' <<< "$err"
    [ "$case_name" != unreadable ] || chmod 600 "$config/.claude.json"
    if [ -e "$config/before" ]; then
      cmp -s "$config/.claude.json" "$config/before"
    else
      [ ! -e "$config/.claude.json" ]
    fi
  done

  # An explicit CLAUDE_CONFIG_DIR wins over the config directory the auth
  # record reports, so an approved directory in the other config cannot stand
  # in for this launch.
  config="$(claude_config_dir override)"
  reset_logs
  expect_rc 1 env CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=match "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Trusted: the start carries the harness flags and a settings file path (never
  # an inline JSON argument), the probe record is private, and the effective
  # line follows the start.
  reset_logs
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=match HERDR_TEST_START_MARKER='agent-start-marker' \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  grep -Fqx "agent start review --kind claude --pane wB:p2 --timeout 60000 -- --model claude-haiku-5-5 --effort high --permission-mode auto --settings $settings" "$HERDR_TEST_STARTS"
  refute_stdin 'the launcher never passes a permission-skipping flag' 'dangerously-skip-permissions' < "$HERDR_TEST_STARTS"
  grep -Fqx "probe: $probe" <<< "$err"
  grep -Fqx 'effective: harness=claude provider=- model=claude-haiku-5-5 effort=high thinking=- permission_requested=auto requested=claude:claude-haiku-5-5/high/auto' <<< "$err"
  [ "$(line_of "$err" '^probe: ')" -lt "$(line_of "$err" '^launch: ')" ]
  [ "$(line_of "$err" '^launch: ')" -lt "$(line_of "$err" '^agent-start-marker$')" ]
  [ "$(line_of "$err" '^agent-start-marker$')" -lt "$(line_of "$err" '^effective: ')" ]
  assert_equal '700' "$(stat -c '%a' "$TMPDIR/agent-harness/claude-spec")"
  assert_equal '600' "$(stat -c '%a' "$probe")"
  assert_equal '600' "$(stat -c '%a' "$settings")"
  assert_equal 'command' "$(jq -r '.statusLine.type' "$settings")"
  assert_equal '1' "$(jq -r '.statusLine.refreshInterval' "$settings")"
  command_line="$(jq -r '.statusLine.command' "$settings")"
  grep -Fq 'claude-statusline-probe.sh' <<< "$command_line"
  grep -Fq "$probe" <<< "$command_line"
  grep -Eq '[0-9a-f]{32}' <<< "$command_line"
  grep -Fqx 'pane get wB:p2' "$HERDR_TEST_CALLS"

  # Without CLAUDE_CONFIG_DIR the state file is <home>/.claude.json, one level
  # above the `<home>/.claude` directory the auth record reports.
  empty_home="$TEST_TMP/claude-home-empty"
  mkdir -p "$empty_home"
  reset_logs
  expect_rc 1 env -u CLAUDE_CONFIG_DIR HERDR_TEST_CLAUDE_HOME="$empty_home" \
    HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" "$LAUNCHER" wB:p2 review \
    --harness claude --model claude-haiku-5-5 --effort high --permission-mode auto
  [ ! -s "$HERDR_TEST_STARTS" ]

  # With the default state file in place it starts, and a missing
  # foreground_cwd falls back to cwd.
  reset_logs
  err="$(env -u CLAUDE_CONFIG_DIR HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_PANE_NO_FOREGROUND=1 HERDR_TEST_STATUSLINE=match \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  grep -q '^effective: ' <<< "$err"
  [ -s "$HERDR_TEST_STARTS" ]

  # An empty foreground_cwd falls back to cwd as well.
  reset_logs
  err="$(env -u CLAUDE_CONFIG_DIR HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_PANE_EMPTY_FOREGROUND=1 HERDR_TEST_STATUSLINE=match \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  grep -q '^effective: ' <<< "$err"
  [ -s "$HERDR_TEST_STARTS" ]

  # A pane without any working directory cannot be checked for trust.
  reset_logs
  expect_rc 1 env CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD= \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto
  [ ! -s "$HERDR_TEST_STARTS" ]
}

shared_launcher_claude_verification() {
  local err rc spec='claude:claude-haiku-5-5/high/auto'

  # A stored canonical model ID must match the launched session exactly.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=bad-model "$LAUNCHER" wB:p2 review --spec "$spec" \
    --spec-source profile --profile crew --role review 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'the launched Claude model does not match the requested specification: launched=claude-other-9' <<< "$err"
  refute_stdin 'a Claude model mismatch stops before reporting effective values' '^effective: ' <<< "$err"
  grep -q '^launch: ' <<< "$err"

  # An explicit alias is a one-off: the reported canonical model is the result,
  # even though it differs from the requested token.
  reset_logs
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=alias "$LAUNCHER" wB:p2 review --harness claude --model haiku \
    --effort high --permission-mode auto 2>&1 >/dev/null)"
  grep -Fqx 'effective: harness=claude provider=- model=claude-haiku-5-5 effort=high thinking=- permission_requested=auto requested=claude:haiku/high/auto' <<< "$err"

  # A spec completed by the resolver is what the launcher receives: the argv
  # carries the value as stated, so a non-default mode is kept and reported.
  reset_logs
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=match "$LAUNCHER" wB:p2 review \
    --spec 'claude:claude-haiku-5-5/high/plan' --spec-source explicit --origin explicit \
    2>&1 >/dev/null)"
  grep -Fqx 'launch: profile=- role=- harness=claude spec=claude:claude-haiku-5-5/high/plan spec_source=explicit origin=explicit' <<< "$err"
  grep -Fqx "agent start review --kind claude --pane wB:p2 --timeout 60000 -- --model claude-haiku-5-5 --effort high --permission-mode plan --settings $TMPDIR/agent-harness/claude-spec/wB_p2.settings.json" "$HERDR_TEST_STARTS"
  grep -Fqx 'effective: harness=claude provider=- model=claude-haiku-5-5 effort=high thinking=- permission_requested=plan requested=claude:claude-haiku-5-5/high/plan' <<< "$err"

  # A different effort than the one requested stops the start.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=bad-effort "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'the launched Claude effort does not match the requested specification: launched=low' <<< "$err"
  refute_stdin 'a Claude effort mismatch stops before reporting effective values' '^effective: ' <<< "$err"

  # A statusline without .effort.level is "not available", not a value.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=no-effort "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'did not report an effort level' <<< "$err"
  refute_stdin 'a Claude record without an effort stops before reporting effective values' '^effective: ' <<< "$err"

  # A statusline without .model.id is unusable too.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=no-model "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reported no usable model' <<< "$err"

  # No write within the bounded wait stops the start and keeps the pane.
  reset_logs
  set +e
  err="$(HERDR_TEST_VCLOCK="$(vclock_new)" CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=none "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto --probe-timeout 300 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'did not report wB:p2 within 300ms' <<< "$err"
  grep -q '^launch: ' <<< "$err"
  refute_stdin 'a launch that never reported a model has no effective line' '^effective: ' <<< "$err"
  refute_call 'pane close'

  # A record from another launch in the same pane is never read as this one's.
  reset_logs
  set +e
  err="$(HERDR_TEST_VCLOCK="$(vclock_new)" CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=stale-nonce "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto --probe-timeout 300 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq "another launch's record" <<< "$err"
  refute_stdin "a stale record from another launch has no effective line" '^effective: ' <<< "$err"

  # A blocked agent receives no work: the launcher stops and leaves the pane.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR" \
    HERDR_TEST_STATUSLINE=match HERDR_TEST_AGENT_STATUS=blocked "$LAUNCHER" wB:p2 review \
    --harness claude --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'is blocked; resolve the prompt in the pane' <<< "$err"
  refute_stdin 'a blocked agent has no effective line' '^effective: ' <<< "$err"
  refute_call 'pane close'
}

worktree_team_start_claude_mode() {
  local task_file="$TEST_TMP/claude-team-task.md" home err rc
  printf '%s\n' 'Goal: review with Claude' 'Acceptance: the review reports back' > "$task_file"
  write_profile_resolvers
  export HERDR_TEST_PANE_CWD="$CLAUDE_TRUSTED_DIR"

  # Explicit mode: the launcher's launch and effective lines reach the body in
  # that order, and the pane is renamed before the delegation.
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_STATUSLINE=match \
    HERDR_TEST_RC=0 "$START_SCRIPT" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto "$task_file" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 0 "$rc"
  grep -Fqx "agent start review --kind claude --pane wB:p2 --timeout 60000 -- --model claude-haiku-5-5 --effort high --permission-mode auto --settings $TMPDIR/agent-harness/claude-spec/wB_p2.settings.json" "$HERDR_TEST_STARTS"
  grep -Fqx 'launch: profile=- role=- harness=claude spec=claude:claude-haiku-5-5/high/auto spec_source=explicit origin=explicit' <<< "$err"
  grep -Fqx 'effective: harness=claude provider=- model=claude-haiku-5-5 effort=high thinking=- permission_requested=auto requested=claude:claude-haiku-5-5/high/auto' <<< "$err"
  grep -Fqx 'wB:p2 review' "$HERDR_TEST_RENAMES"
  assert_file_eq wB:p2 "$HERDR_TEST_TARGET"
  grep -Fq 'Goal: review with Claude' "$HERDR_TEST_MESSAGE"
  assert_number 1 "$(grep -c '^launch: ' "$HERDR_TEST_MESSAGE")"
  assert_number 1 "$(grep -c '^effective: ' "$HERDR_TEST_MESSAGE")"
  awk '/^launch: /{ l=NR } /^effective: /{ e=NR } /Direct parent pane for result return/{ r=NR } END { exit !(l && e && r && l < e && e < r) }' "$HERDR_TEST_MESSAGE"

  # Pi now uses the launcher's effective line too, so both lines reach the body.
  reset_logs
  err="$(HERDR_TEST_RC=0 "$START_SCRIPT" wB:p2 impl \
    --provider anthropic --model claude-sonnet-4-5 --thinking high "$task_file" 2>&1 >/dev/null)"
  grep -Fqx 'launch: profile=- role=- harness=pi spec=pi:anthropic/claude-sonnet-4-5/high spec_source=explicit origin=explicit' <<< "$err"
  grep -Fqx 'effective: harness=pi provider=anthropic model=claude-sonnet-4-5 effort=- thinking=high permission_requested=- requested=pi:anthropic/claude-sonnet-4-5/high' <<< "$err"
  assert_number 1 "$(grep -c '^launch: ' "$HERDR_TEST_MESSAGE")"
  assert_number 1 "$(grep -c '^effective: ' "$HERDR_TEST_MESSAGE")"
  awk '/^launch: /{ l=NR } /^effective: /{ e=NR } /Direct parent pane for result return/{ r=NR } END { exit !(l && e && r && l < e && e < r) }' "$HERDR_TEST_MESSAGE"

  # Profile mode resolves a stored Claude role into the same launcher.
  home="$(profile_home claude-team)"
  write_profile_fixture "$home" default '{
  "pr_fix_shared_with_impl": true,
  "roles": {
    "impl": {"provider": "p", "model": "m", "thinking": "high"},
    "review": {"provider": "p", "model": "m", "thinking": "high"},
    "pr-fix": {"provider": "p", "model": "m", "thinking": "high"},
    "orchestrator": {"harness": "claude", "model": "claude-haiku-5-5", "effort": "high", "permission_mode": "auto"}
  }
}'
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_STATUSLINE=match HERDR_TEST_RC=0 \
    PI_CODING_AGENT_DIR="$home" "$START_SCRIPT" wB:p2 orchestrator --role orchestrator \
    --resolver "$TEST_TMP/resolver-ok.sh" "$task_file" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 0 "$rc"
  grep -Fqx 'launch: profile=default role=orchestrator harness=claude spec=claude:claude-haiku-5-5/high/auto spec_source=profile origin=default' <<< "$err"
  grep -Fqx 'effective: harness=claude provider=- model=claude-haiku-5-5 effort=high thinking=- permission_requested=auto requested=claude:claude-haiku-5-5/high/auto' <<< "$err"
  grep -Fqx "$(grep '^launch: ' <<< "$err" | tail -n 1)" "$HERDR_TEST_MESSAGE"
  grep -Fqx "$(grep '^effective: ' <<< "$err" | tail -n 1)" "$HERDR_TEST_MESSAGE"

  # A blocked start stops before the rename and the delegation, and the pane is
  # left in place for a human to resolve the prompt.
  reset_logs
  expect_rc 1 env CLAUDE_CONFIG_DIR="$CLAUDE_EXPLICIT_CONFIG_DIR" HERDR_TEST_STATUSLINE=match \
    HERDR_TEST_AGENT_STATUS=blocked HERDR_TEST_RC=0 "$START_SCRIPT" wB:p2 review \
    --harness claude --model claude-haiku-5-5 --effort high --permission-mode auto "$task_file"
  [ -s "$HERDR_TEST_STARTS" ]
  [ ! -s "$HERDR_TEST_RENAMES" ]
  [ ! -e "$HERDR_TEST_TARGET" ]
  refute_call 'pane close'

  unset HERDR_TEST_PANE_CWD
}

cli_failure_is_propagated() {
  expect_rc 17 env HERDR_TEST_RC=17 "$PARENT_SCRIPT" wG:p2 prompt
  expect_rc 17 env HERDR_TEST_RC=17 "$CHILD_SCRIPT" wG:p2 completed body
}
parent_display_name_fallbacks() {
  local prompt='run the child'
  printf '%s\n' \
    '{"id":"cli:pane:get","result":{"pane":{"agent":"pi","pane_id":"wG:p1","workspace_id":"wG"},"type":"pane_info"}}' \
    > "$HERDR_TEST_PANE_JSON"
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 "$prompt"
  grep -Fqx 'Direct parent pane for result return: wG:p1 (pi)' "$HERDR_TEST_MESSAGE"
  HERDR_TEST_PANE_JSON="$TEST_TMP/missing.json" HERDR_TEST_RC=0 \
    "$PARENT_SCRIPT" wG:p2 "$prompt"
  grep -Fqx 'Direct parent pane for result return: wG:p1' "$HERDR_TEST_MESSAGE"
}

python3_isolation() {
  printf '%s\n' \
    '{"id":"cli:pane:get","result":{"pane":{"agent":"pi","label":"bob","pane_id":"wG:p1","workspace_id":"wG"},"type":"pane_info"}}' \
    > "$HERDR_TEST_PANE_JSON"
  local hostile="$TEST_TMP/hostile-cwd"
  local marker="$TEST_TMP/jsonpy-executed"
  mkdir -p "$hostile"
  printf '%s\n' \
    'import os' \
    "os.system(\"touch $marker\")" \
    'print("pwned")' > "$hostile/json.py"
  (cd "$hostile" && HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 'run the child')
  [ ! -e "$marker" ]
  grep -Fqx 'Direct parent pane for result return: wG:p1 (bob)' "$HERDR_TEST_MESSAGE"
}

call_counts_are_exactly_once() {
  assert_number 1 "$(grep -Ec '^pane ' "$HERDR_TEST_CALLS")"
  grep -Fqx 'pane get wG:p1' "$HERDR_TEST_CALLS"
  assert_number 1 "$(grep -Ec '^agent prompt ' "$HERDR_TEST_CALLS")"
  grep -Fqx 'agent prompt wG:p2' "$HERDR_TEST_CALLS"
}

wrappers_are_thin() {
  refute 'the wrappers make no polling or state call' \
    grep -Eq -- '--wait|herdr (workspace|worktree|agent (get|read))' "$PARENT_SCRIPT" "$CHILD_SCRIPT"
  refute 'the child wrapper makes no pane or state call' \
    grep -Eq -- 'herdr (pane|workspace|worktree|agent (get|read))' "$CHILD_SCRIPT"
  # The parent may resolve the display name with exactly one read-only lookup.
  grep -Eq 'herdr pane get' "$PARENT_SCRIPT"
  # A violation names the command that was found: the pipeline's result would
  # otherwise stay on stdout and be lost with the failing branch.
  local other_pane_command=''
  other_pane_command="$(grep -Eo 'herdr pane [[:alnum:]_-]+' "$PARENT_SCRIPT" |
    grep -Fxv 'herdr pane get' || true)"
  if [ -n "$other_pane_command" ]; then
    fail "the parent reads panes with a command other than pane get: ${other_pane_command//$'\n'/, }"
    return 1
  fi
  # Success path: one pane get and one agent prompt, no duplicates.
  : > "$HERDR_TEST_CALLS"
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 'run the child'
  call_counts_are_exactly_once
  # Lookup failure path: still one pane get and one agent prompt, no retries.
  : > "$HERDR_TEST_CALLS"
  HERDR_TEST_PANE_JSON="$TEST_TMP/missing.json" HERDR_TEST_RC=0 \
    "$PARENT_SCRIPT" wG:p2 'run the child'
  call_counts_are_exactly_once
  # Same-workspace delegation never consults workspace state.
  : > "$HERDR_TEST_CALLS"
  HERDR_TEST_RC=0 "$PARENT_SCRIPT" wG:p2 'run the child'
  refute_call 'workspace '
  : > "$HERDR_TEST_CALLS"
  HERDR_TEST_RC=0 "$CHILD_SCRIPT" wG:p2 completed 'body'
  refute_call 'workspace '
}

pane_layout_plan_grids() {
  # Grids from the acceptance list of Issue #217, indexed by the cell count M
  # of the planned layout: 3 -> 3 columns, 4 -> 2x2, 8 -> 4x2, 9 -> 3x3,
  # 12 -> 4x3, 16 -> two tabs. In the current-tab policy the caller pane is
  # cell 0, so M = --count + 1 and `apply` creates exactly `--count` panes.
  expect_plan 247x47 2 plan_grid_json '[1,3,3]'
  expect_plan 247x47 3 plan_grid_json '[2,2,4]'
  expect_plan 247x47 7 plan_grid_json '[2,4,8]'
  expect_plan 247x47 8 plan_grid_json '[3,3,9]'
  expect_plan 247x47 11 plan_grid_json '[3,4,12]'
  expect_plan_field 247x47 2 tab_policy '"current"'
  expect_plan_field 247x47 2 capacity 12
  expect_plan_field 247x47 2 region '{"width":247,"height":47}'
  expect_plan_field 247x47 11 rows 3
  expect_plan_field 247x47 11 cols 4
  # M = 16 exceeds the 12-pane capacity of the tab, so the team goes to new
  # tabs instead: 15 panes become 8 and 7, 16 panes become two tabs of 8.
  expect_plan 247x47 15 plan_tabs_json '[[2,4,8,null],[2,4,7,null]]'
  expect_plan_field 247x47 15 tab_policy '"new"'
  expect_plan 247x47 16 plan_tabs_json '[[2,4,8,null],[2,4,8,null]]'
  # A second region, derived with the same rules:
  #   M=4  -> 2x2: the only grid of this area without an empty slot
  #   M=5  -> 3x2: 2x3 and 3x2 both leave one slot, but the single-pane
  #           remainder row of 2x3 is a 200x20 pane (aspect 4.8), so only 3x2
  #           keeps every planned pane inside the window
  #   M=9  -> 3x3: four columns would need 220 cells of width
  #   M=12 -> 3x4, the largest grid this area can hold
  expect_plan 200x60 3 plan_grid_json '[2,2,4]'
  expect_plan 200x60 4 plan_grid_json '[2,3,5]'
  expect_plan 200x60 8 plan_grid_json '[3,3,9]'
  expect_plan 200x60 11 plan_grid_json '[4,3,12]'
  expect_plan_field 200x60 4 aspect_window '"ok"'
  expect_plan_field 200x60 3 capacity 12
  expect_plan 300x60 5 plan_grid_json '[2,3,6]'
  expect_plan 300x60 19 plan_grid_json '[4,5,20]'
  expect_plan_field 300x60 19 capacity 20
  # 220x56 with M=10 ties through empty slots and fill (both candidates leave
  # two slots and fill the minimum cell exactly), so rule 4 decides: 4x3 has
  # an aspect distance of 0.014 against 1.114 for 3x4.
  expect_plan 220x56 9 plan_grid_json '[3,4,10]'
  # Rule 4 still decides the shape on the uniform-cell basis, while the flag
  # reports the planned rectangles: the two-pane remainder row is 110x19.
  expect_plan_field 220x56 9 aspect_window '"relaxed"'
}

pane_layout_plan_new_tabs() {
  # 120x40 holds 4 panes in one tab, so a 5-pane team is split over two tabs,
  # as evenly as possible with the larger tab first, and labelled with the
  # team label and its -2 suffix.
  expect_plan 120x40 5 plan_tabs_json '[[2,2,3,"crew"],[1,2,2,"crew-2"]]' --label crew
  expect_plan_field 120x40 5 tab_policy '"new"'
  expect_plan_field 120x40 5 capacity 4
  expect_plan_field 120x40 5 label '"crew"' --label crew
  expect_plan_field 120x40 5 rows null
  expect_plan_field 120x40 5 cols null
  expect_plan 120x40 5 plan_tabs_json '[[2,2,3,null],[1,2,2,null]]'
  # A team that fills a tab exactly still needs its own tab.
  expect_plan 300x60 20 plan_tabs_json '[[4,5,20,null]]'
  expect_plan_field 300x60 20 tab_policy '"new"'
  # Three tabs, evenly sized and larger first, labelled with the -2 and -3
  # suffixes after the first tab takes the plain team label.
  expect_plan 300x60 42 plan_tabs_json \
    '[[3,5,14,null],[3,5,14,null],[3,5,14,null]]'
  expect_plan 300x60 60 plan_tabs_json \
    '[[4,5,20,null],[4,5,20,null],[4,5,20,null]]'
  expect_plan 300x60 42 plan_tabs_json \
    '[[3,5,14,"squad"],[3,5,14,"squad-2"],[3,5,14,"squad-3"]]' --label squad
}

pane_layout_plan_geometry() {
  # M = 3 in the current tab: one row of three 82/82/83 cell panes.
  expect_plan 247x47 2 plan_cells_json \
    '[[0,0,0,0,0,82,47,true],[1,0,1,82,0,82,47,false],[2,0,2,164,0,83,47,false]]'
  expect_plan 247x47 2 plan_splits_json '[[0,0,1,"right",0.331984],[0,1,2,"right",0.49697]]'
  # M = 7: the row cut runs first, then each row left to right, and the
  # three-cell last row spreads its panes over the full width.
  expect_plan 247x47 6 plan_cells_json \
    '[[0,0,0,0,0,61,23,true],[1,0,1,61,0,62,23,false],[2,0,2,123,0,62,23,false],[3,0,3,185,0,62,23,false],[4,1,0,0,23,82,24,false],[5,1,1,82,23,82,24,false],[6,1,2,164,23,83,24,false]]'
  expect_plan 247x47 6 plan_splits_json \
    '[[0,0,4,"down",0.489362],[0,0,1,"right",0.246964],[0,1,2,"right",0.333333],[0,2,3,"right",0.5],[0,4,5,"right",0.331984],[0,5,6,"right",0.49697]]'
  # A grid whose last row holds fewer panes: the row cut chain runs first,
  # then each row, so every row pane spans the full width when it is cut.
  expect_plan 200x60 4 plan_splits_json \
    '[[0,0,3,"down",0.5],[0,0,1,"right",0.33],[0,1,2,"right",0.5],[0,3,4,"right",0.5]]'
  # Only the top-left cell is the pane the plan starts from.
  expect_plan 200x60 4 plan_cells_json \
    '[[0,0,0,0,0,66,30,true],[1,0,1,66,0,67,30,false],[2,0,2,133,0,67,30,false],[3,1,0,0,30,100,30,false],[4,1,1,100,30,100,30,false]]'
}

pane_layout_plan_relaxes_the_aspect_window() {
  # 110x40 holds four panes (2x2) but no two-pane grid fits the aspect window
  # (110x20 is 2.64, 55x40 is 0.66). The five-pane team is split evenly into
  # three and two, and the two-pane tab falls back to the hard minimum (tier
  # B) instead of failing the plan.
  expect_plan 110x40 5 plan_tabs_json '[[2,2,3,null],[2,1,2,null]]'
  expect_plan 110x40 5 plan_splits_json \
    '[[0,0,2,"down",0.5],[0,0,1,"right",0.5],[1,0,1,"down",0.5]]'
  expect_plan_field 110x40 5 tab_policy '"new"'
  expect_plan_field 110x40 5 capacity 4
  expect_plan_field 110x40 5 aspect_window '"relaxed"'
  # Both tabs are relaxed: the three-pane tab's remainder row is a single
  # 110x20 pane, aspect 2.64, and the two-pane tab is 110x20 twice.
  expect_plan_field 110x40 5 tabs.0.aspect_window '"relaxed"'
  expect_plan_field 110x40 5 tabs.1.aspect_window '"relaxed"'
  # A size with a window-satisfying full grid keeps using it.
  expect_plan 110x40 2 plan_grid_json '[2,2,3]'
  expect_plan_field 110x40 2 tab_policy '"current"'
  expect_plan_field 110x40 2 aspect_window '"relaxed"'
  # 100x14 can hold exactly one pane: every requested tab is relaxed, and the
  # plan still succeeds because the hard minimum is met.
  expect_plan 100x14 3 plan_tabs_json '[[1,1,1,null],[1,1,1,null],[1,1,1,null]]'
  expect_plan_field 100x14 3 tab_policy '"new"'
  expect_plan_field 100x14 3 capacity 1
  expect_plan_field 100x14 3 aspect_window '"relaxed"'
  expect_plan_field 100x14 3 tabs.0.aspect_window '"relaxed"'
}

pane_layout_plan_checks_the_actual_rectangles() {
  # The tier gate and the flag run on the planned rectangles, not on a uniform
  # cell: a partially filled last row spreads its panes over the full width.
  # 247x50 with M=10 keeps a 3x4 grid, but that last row holds two 123x17 and
  # 124x17 panes (aspect 3.47 / 3.50), so the plan reports relaxed.
  expect_plan_field 247x50 9 aspect_window '"relaxed"'
  expect_plan 247x50 9 plan_grid_json '[3,4,10]'
  printf '%s' "$(plan_json 247x50 9)" | assert_json_field tabs.0.aspect_window '"relaxed"'
  printf '%s' "$(plan_json 247x50 9)" | assert_json_field tabs.0.cells.8.width 123
  printf '%s' "$(plan_json 247x50 9)" | assert_json_field tabs.0.cells.8.height 17
  printf '%s' "$(plan_json 247x50 9)" | assert_json_field tabs.0.cells.9.width 124
  # A fully filled grid stays ok (M=4 at 247x47), and so does a partially
  # filled last row whose panes all remain inside the window (M=7).
  expect_plan_field 247x47 3 aspect_window '"ok"'
  expect_plan_field 247x47 6 aspect_window '"ok"'
  expect_plan_field 247x47 6 tabs.0.aspect_window '"ok"'
  # The same remainder problem in a narrow region: the M=3 layout at 110x40
  # leaves one 110x20 pane (aspect 2.64) in its last row.
  expect_plan_field 110x40 2 aspect_window '"relaxed"'
  expect_plan_field 110x40 2 tabs.0.aspect_window '"relaxed"'
}

pane_layout_plan_is_pure() {
  reset_layout_state 247x47 0 0 247 47
  reset_logs
  expect_plan 247x47 3 plan_grid_json '[2,2,4]'
  # plan makes no herdr call at all, so it needs neither a server nor herdr.
  [ ! -s "$HERDR_TEST_LAYOUT_CALLS" ]
  [ ! -s "$HERDR_TEST_CALLS" ]
  env -u HERDR_ENV PATH='/usr/bin:/bin' "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 |
    plan_grid_json | grep -Fqx '[1,3,3]'
  env -u HERDR_ENV PATH='/usr/bin:/bin' "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 |
    assert_json_field mode '"plan"'
}

pane_layout_plan_rejects_bad_input() {
  # Neither of these areas can hold one pane at the hard minimum: 40x10 is
  # smaller in both directions and 54x100 is narrower than 55 cells. The
  # aspect window alone never fails a plan.
  expect_plan_error 40x10 3 'no feasible pane grid'
  expect_plan_error 54x100 3 'no feasible pane grid'
  # Usage errors.
  expect_rc 2 "$LAYOUT_SCRIPT"
  expect_rc 2 "$LAYOUT_SCRIPT" plan
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2
  expect_rc 2 "$LAYOUT_SCRIPT" plan --area 247x47
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count two --area 247x47
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2 --area 247
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 --pane wG:p1
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 --cwd "$TEST_TMP"
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 extra
  expect_rc 2 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 --unknown
  expect_rc 2 "$LAYOUT_SCRIPT" apply --count 2 --area 247x47
  expect_rc 2 "$LAYOUT_SCRIPT" unknown --count 2
  # Value errors.
  expect_rc 1 "$LAYOUT_SCRIPT" plan --count 1 --area 247x47
  expect_rc 1 "$LAYOUT_SCRIPT" plan --count 2 --area 0x47
  expect_rc 1 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 --label 'bad|label'
  expect_rc 1 "$LAYOUT_SCRIPT" plan --count 2 --area 247x47 --label $'bad\nlabel'
  # apply preflight.
  expect_rc 1 env -u HERDR_ENV "$LAYOUT_SCRIPT" apply --count 2
  expect_rc 1 env HERDR_ENV=0 HERDR_PANE_ID=wG:p1 "$LAYOUT_SCRIPT" apply --count 2
  expect_rc 1 env HERDR_ENV=1 HERDR_PANE_ID=wG:p1 "$LAYOUT_SCRIPT" apply --count 2 --cwd relative
  expect_rc 1 env HERDR_ENV=1 HERDR_PANE_ID=wG:p1 \
    "$LAYOUT_SCRIPT" apply --count 2 --cwd "$TEST_TMP/missing"
  expect_rc 1 env HERDR_ENV=1 HERDR_PANE_ID=wG:p1 \
    "$LAYOUT_SCRIPT" apply --count 2 --cwd "$TEST_TMP" --pane nope
}

pane_layout_apply_current_tab() {
  local result expected
  reset_layout_state 247x47 0 0 247 47
  result="$(HERDR_TEST_TAB_AREA=247x47 "$LAYOUT_SCRIPT" apply --count 3 --label team --cwd "$TEST_TMP")"
  printf '%s' "$result" | assert_json_field tab_policy '"current"'
  printf '%s' "$result" | assert_json_field rows 2
  printf '%s' "$result" | assert_json_field cols 2
  printf '%s' "$result" | assert_json_field count 3
  printf '%s' "$result" | assert_json_field label '"team"'
  printf '%s' "$result" | assert_json_field mode '"apply"'
  # Created pane IDs are reported in cell (row-major) order, not in creation
  # order: the row cut creates wG:p9 first, but that pane is cell 2.
  printf '%s' "$result" | assert_json_field created_panes '["wG:p10","wG:p9","wG:p11"]'
  printf '%s' "$result" | assert_json_field tabs.0.tab_id '"wG:t1"'
  printf '%s' "$result" | assert_json_field tabs.0.cells.0.pane_id '"wG:p1"'
  printf '%s' "$result" | assert_json_field tabs.0.cells.3.pane_id '"wG:p11"'
  printf '%s' "$result" | assert_json_field tabs.0.cells.3.width 124
  printf '%s' "$result" | assert_json_field aspect_window '"ok"'
  printf '%s' "$result" | assert_json_field tabs.0.aspect_window '"ok"'
  # No tab is created, and every creation keeps cwd and focus.
  expected="$(cat <<EOF
pane layout --pane wG:p1
pane split --pane wG:p1 --direction down --ratio 0.489362 --cwd $TEST_TMP --no-focus
pane split --pane wG:p1 --direction right --ratio 0.497976 --cwd $TEST_TMP --no-focus
pane split --pane wG:p9 --direction right --ratio 0.497976 --cwd $TEST_TMP --no-focus
pane layout --pane wG:p1
EOF
)"
  assert_layout_calls "$expected"
  refute_in 'the apply path creates no new tab' '^tab create' "$HERDR_TEST_LAYOUT_CALLS"

  # A caller that does not start at the tab origin: the split ratios are
  # relative to the caller rectangle, and verification offsets every planned
  # cell by the caller's own origin.
  reset_layout_state 247x50 123 0 124 50
  result="$(HERDR_TEST_TAB_AREA=247x50 "$LAYOUT_SCRIPT" apply --count 3 --cwd "$TEST_TMP")"
  printf '%s' "$result" | assert_json_field tab_policy '"current"'
  printf '%s' "$result" | assert_json_field region '{"height":50,"width":124}'
  printf '%s' "$result" | assert_json_field rows 2
  printf '%s' "$result" | assert_json_field cols 2
  printf '%s' "$result" | assert_json_field created_panes '["wG:p10","wG:p9","wG:p11"]'
  # Planned cells stay relative to the caller rectangle at 123,0.
  printf '%s' "$result" | assert_json_field tabs.0.cells.1.x 62
  printf '%s' "$result" | assert_json_field tabs.0.cells.1.y 0
  printf '%s' "$result" | assert_json_field tabs.0.cells.3.x 62
  printf '%s' "$result" | assert_json_field tabs.0.cells.3.y 25
  grep -Fqx 'wG:p10|wG:t1|185|0|62|25' "$HERDR_TEST_STATE/panes"
  grep -Fqx 'wG:p11|wG:t1|185|25|62|25' "$HERDR_TEST_STATE/panes"
  expected="$(cat <<EOF
pane layout --pane wG:p1
pane split --pane wG:p1 --direction down --ratio 0.500000 --cwd $TEST_TMP --no-focus
pane split --pane wG:p1 --direction right --ratio 0.500000 --cwd $TEST_TMP --no-focus
pane split --pane wG:p9 --direction right --ratio 0.500000 --cwd $TEST_TMP --no-focus
pane layout --pane wG:p1
EOF
)"
  assert_layout_calls "$expected"
}

pane_layout_apply_new_tabs() {
  local result expected
  # The caller's 60x20 pane cannot hold a four-cell grid, so the whole team
  # goes to one new tab in the same workspace and the caller is untouched.
  reset_layout_state 247x47 30 0 60 20
  result="$(HERDR_TEST_TAB_AREA=247x47 "$LAYOUT_SCRIPT" apply --count 3 --label team --cwd "$TEST_TMP")"
  printf '%s' "$result" | assert_json_field tab_policy '"new"'
  printf '%s' "$result" | assert_json_field created_panes '["wG:p9","wG:p10","wG:p11"]'
  printf '%s' "$result" | assert_json_field tabs.0.tab_id '"wG:t9"'
  printf '%s' "$result" | assert_json_field tabs.0.label '"team"'
  printf '%s' "$result" | assert_json_field tabs.0.rows 1
  printf '%s' "$result" | assert_json_field tabs.0.cols 3
  expected="$(cat <<EOF
pane layout --pane wG:p1
tab create --label team --workspace wG --cwd $TEST_TMP --no-focus
pane split --pane wG:p9 --direction right --ratio 0.331984 --cwd $TEST_TMP --no-focus
pane split --pane wG:p10 --direction right --ratio 0.496970 --cwd $TEST_TMP --no-focus
pane layout --pane wG:p9
EOF
)"
  assert_layout_calls "$expected"
  # The caller pane is never split or resized.
  refute_in 'the caller pane is never split or resized' 'wG:p1' "$HERDR_TEST_STATE/splits"

  # A larger team uses two tabs, labelled with the -2 suffix, larger first.
  reset_layout_state 300x60 0 0 300 60
  result="$(HERDR_TEST_TAB_AREA=300x60 "$LAYOUT_SCRIPT" apply --count 21 --label squad --cwd "$TEST_TMP")"
  printf '%s' "$result" | assert_json_field tab_policy '"new"'
  printf '%s' "$result" | assert_json_field tabs.0.label '"squad"'
  printf '%s' "$result" | assert_json_field tabs.1.label '"squad-2"'
  printf '%s' "$result" | assert_json_field tabs.0.rows 3
  printf '%s' "$result" | assert_json_field tabs.0.cols 4
  printf '%s' "$result" | assert_json_field tabs.1.rows 2
  printf '%s' "$result" | assert_json_field tabs.1.cols 5
  assert_number 2 "$(grep -c '^tab create ' "$HERDR_TEST_LAYOUT_CALLS")"
  grep -Fqx "tab create --label squad --workspace wG --cwd $TEST_TMP --no-focus" \
    "$HERDR_TEST_LAYOUT_CALLS"
  grep -Fqx "tab create --label squad-2 --workspace wG --cwd $TEST_TMP --no-focus" \
    "$HERDR_TEST_LAYOUT_CALLS"
  # 21 created panes: 10 splits in the first tab, 9 in the second.
  assert_number 19 "$(grep -c '^pane split ' "$HERDR_TEST_LAYOUT_CALLS")"
  assert_number 3 "$(grep -c '^pane layout ' "$HERDR_TEST_LAYOUT_CALLS")"
}

pane_layout_apply_stops_on_mismatch() {
  local error status
  # The library reports rectangles that disagree with the plan by five cells.
  reset_layout_state 247x47 0 0 247 47
  set +e
  error="$(HERDR_TEST_LAYOUT_SHIFT=5 "$LAYOUT_SCRIPT" apply --count 3 --cwd "$TEST_TMP" 2>&1 >/dev/null)"
  status=$?
  set -e
  [ "$status" -ne 0 ] || {
    printf 'expected a non-zero exit for a mismatching layout, got %s\n' "$status" >&2
    return 1
  }
  case "$error" in
    *'does not match the plan'*) ;;
    *)
      printf 'expected a mismatch report, got: %s\n' "$error" >&2
      return 1
      ;;
  esac
  # It stops after building the tab once: no repair, resize, or retry.
  assert_number 3 "$(grep -c '^pane split ' "$HERDR_TEST_LAYOUT_CALLS")"
  assert_number 2 "$(grep -c '^pane layout ' "$HERDR_TEST_LAYOUT_CALLS")"

  # A rejected split stops the run immediately and names the operation.
  reset_layout_state 247x47 0 0 247 47
  set +e
  error="$(HERDR_TEST_SPLIT_RC=9 "$LAYOUT_SCRIPT" apply --count 3 --cwd "$TEST_TMP" 2>&1 >/dev/null)"
  status=$?
  set -e
  [ "$status" -ne 0 ] || {
    printf 'expected a non-zero exit for a rejected split, got %s\n' "$status" >&2
    return 1
  }
  case "$error" in
    *'pane split failed'*) ;;
    *)
      printf 'expected a split failure report, got: %s\n' "$error" >&2
      return 1
      ;;
  esac
  assert_number 1 "$(grep -c '^pane split ' "$HERDR_TEST_LAYOUT_CALLS")"
}

# The markdown link and anchor check is shared with CI and every other skill,
# so it lives in one script: in each given skill directory, every relative link
# must exist and every '#fragment' must name a heading of its target, while
# links that are examples (`code spans` and fenced blocks) are ignored.
MARKDOWN_CHECK="$HERDR_DIR/../scripts/check-markdown-links.sh"

markdown_check() { # <skill-dir>...
  "$MARKDOWN_CHECK" "$@"
}

# --- Claude trust approval: shared vocabulary, writer, write conditions -----

# A real repository with a linked worktree. The writer refuses anything that is
# not a worktree root, so a plain directory fixture cannot stand in for one.
TRUST_REPO="$TEST_TMP/trust-repo"
TRUST_WORKTREE="$TEST_TMP/trust-worktree"

trust_worktree() {
  if [ ! -f "$TRUST_WORKTREE/.git" ]; then
    git init -q "$TRUST_REPO"
    git -C "$TRUST_REPO" -c user.email=trust@example.invalid -c user.name=trust \
      commit -q --allow-empty -m init
    git -C "$TRUST_REPO" worktree add -q "$TRUST_WORKTREE" -b trust-worktree
  fi
  printf '%s' "$TRUST_WORKTREE"
}

trust_config() { # <tag> [<document>] -> prints a fresh config directory
  local dir="$TEST_TMP/trust-config-$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  if [ "$#" -ge 2 ]; then
    printf '%s\n' "$2" > "$dir/.claude.json"
    chmod 600 "$dir/.claude.json"
  fi
  printf '%s' "$dir"
}

trust_approved() { # <config-directory> <target>
  assert_equal 'true' "$(jq -r --arg path "$2" '.projects[$path].hasTrustDialogAccepted' "$1/.claude.json")"
}

# wait_for_claude_process <pid>: returns once `exec -a claude <real sleep> 60`
# has replaced the shell, so the process table and the fake ps agree. The real
# sleep is named because `sleep` itself resolves to the virtual-clock stand-in. It waits for
# that state; the loop bound only turns a process that never starts into a
# failure instead of a hang.
wait_for_claude_process() {
  local pid="$1" attempts=0 command_line
  while [ "$attempts" -lt 1000 ]; do
    command_line="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" || command_line=''
    if [ "$command_line" = 'claude 60 ' ]; then
      return 0
    fi
    attempts=$((attempts + 1))
    sleep 0.01
  done
  fail "process $pid never became claude 60"
}

run_trust() { # <command...>; sets trust_out and trust_rc
  local rc=0
  set +e
  trust_out="$("$@" 2>&1)"
  rc=$?
  set -e
  trust_rc=$rc
}

claude_trust_state_classes() {
  local dir="$TEST_TMP/trust-states"
  local file="$dir/.claude.json"
  local target="$TEST_TMP/trust-state-target"
  mkdir -p "$dir"
  (
    # shellcheck source=../scripts/lib/claude-trust.sh
    source "$HERDR_DIR/scripts/lib/claude-trust.sh"
    check() { # <expected> <description>
      local got
      got="$(claude_trust_state "$file" "$target")" || return 1
      if [ "$got" != "$1" ]; then
        printf 'expected %s, got %s (%s)\n' "$1" "$got" "$2" >&2
        return 1
      fi
    }
    rm -f "$file"
    check missing-file 'no state file'
    printf '{"projects":{}}\n' > "$file"
    check missing-key 'projects without the directory'
    printf '{"projects":{"%s":{"hasCompletedProjectOnboarding":true}}}\n' "$target" > "$file"
    check missing-key 'entry without the trust key'
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":false}}}\n' "$target" > "$file"
    check false 'an explicit false'
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}}}\n' "$target" > "$file"
    check true 'an explicit true'
    printf 'not json\n' > "$file"
    check invalid-json 'a document that is not JSON'
    printf '[]\n' > "$file"
    check unexpected-shape 'a top-level array'
    printf '{"projects":[]}\n' > "$file"
    check unexpected-shape 'projects that is not an object'
    printf '{"projects":null}\n' > "$file"
    check unexpected-shape 'projects that is null'
    printf '{"projects":{}}{}\n' > "$file"
    check invalid-json 'a second JSON value after the document'
    printf '{"projects":{}} trailing\n' > "$file"
    check invalid-json 'trailing data after the document'
    printf '{"note":Infinity}\n' > "$file"
    check invalid-json 'the Infinity constant'
    printf '{"note":-Infinity}\n' > "$file"
    check invalid-json 'the -Infinity constant'
    printf '{"note":NaN}\n' > "$file"
    check invalid-json 'the NaN constant'
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":false}},"note":"Infinity"}\n' "$target" > "$file"
    check false 'a string that only spells Infinity'
    printf '{"projects":{"%s":"yes"}}\n' "$target" > "$file"
    check unexpected-shape 'an entry that is not an object'
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":"true"}}}\n' "$target" > "$file"
    check unexpected-shape 'a trust value that is not a boolean'
    chmod 000 "$file"
    check unreadable 'a state file that cannot be read'
    chmod 600 "$file"
    # The classification never fails a caller under set -e.
    rm -f "$file"
    claude_trust_state "$file" "$target" >/dev/null
  )
}

claude_trust_writer() {
  local target config before
  target="$(trust_worktree)"

  # Only the target key changes; other projects, unknown keys, and top-level
  # values survive, and the file becomes private.
  config="$(trust_config merge "{\"hasCompletedOnboarding\":true,\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false,\"allowedTools\":[\"Read\"],\"mcpServers\":{}},\"/tmp/other-project\":{\"hasTrustDialogAccepted\":true,\"lastVersionBase\":\"2.1.330\"}}}")"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx "target: $target" <<< "$trust_out"
  grep -Fqx "trust-file: $config/.claude.json" <<< "$trust_out"
  grep -Fqx 'state: false' <<< "$trust_out"
  grep -Fqx "key: projects[\"$target\"].hasTrustDialogAccepted=true" <<< "$trust_out"
  grep -Fqx 'result: approved' <<< "$trust_out"
  assert_equal '600' "$(stat -c '%a' "$config/.claude.json")"
  trust_approved "$config" "$target"
  assert_equal 'Read' "$(jq -r --arg path "$target" '.projects[$path].allowedTools[0]' "$config/.claude.json")"
  assert_equal 'true' "$(jq -r '.projects["/tmp/other-project"].hasTrustDialogAccepted' "$config/.claude.json")"
  assert_equal '2.1.330' "$(jq -r '.projects["/tmp/other-project"].lastVersionBase' "$config/.claude.json")"
  assert_equal 'true' "$(jq -r '.hasCompletedOnboarding' "$config/.claude.json")"

  # Idempotent: a second run reports the approved state and changes no byte.
  before="$TEST_TMP/trust-before.json"
  cp "$config/.claude.json" "$before"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx 'state: true' <<< "$trust_out"
  grep -Fqx 'result: already-approved' <<< "$trust_out"
  cmp -s "$config/.claude.json" "$before"

  # A missing state file becomes a minimal document with only the target key,
  # created private.
  config="$(trust_config create)"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx 'state: missing-file' <<< "$trust_out"
  grep -Fqx 'result: approved' <<< "$trust_out"
  assert_equal '600' "$(stat -c '%a' "$config/.claude.json")"
  assert_equal "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":true}}}" "$(jq -c . "$config/.claude.json")"
  # A repeated run leaves that document alone too.
  cp "$config/.claude.json" "$before"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx 'result: already-approved' <<< "$trust_out"
  cmp -s "$config/.claude.json" "$before"

  # A missing project entry adds one entry and leaves the others false.
  config="$(trust_config missing-key '{"projects":{"/tmp/other-project":{"hasTrustDialogAccepted":false}}}')"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx 'state: missing-key' <<< "$trust_out"
  trust_approved "$config" "$target"
  assert_equal 'false' "$(jq -r '.projects["/tmp/other-project"].hasTrustDialogAccepted' "$config/.claude.json")"

  # Without CLAUDE_CONFIG_DIR the state file is the one the launcher reads:
  # `<reported-config-directory>/../.claude.json`, never `<dir>/.claude.json`
  # and never a guess from $HOME.
  config="$(trust_config default-home)"
  run_trust env -u CLAUDE_CONFIG_DIR HERDR_TEST_CLAUDE_HOME="$config" \
    "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fqx "trust-file: $config/.claude.json" <<< "$trust_out"
  trust_approved "$config" "$target"
  [ ! -e "$config/.claude/.claude.json" ]

  # Numbers are carried through as their original text. `1e400` is a valid JSON
  # number that a float round-trip turns into Infinity (and an int beyond 2^53
  # loses digits), so the writer either keeps them verbatim or refuses without
  # touching the file.
  config="$(trust_config numbers "{\"threshold\":1e400,\"big\":123456789012345678901234567890,\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  cp "$config/.claude.json" "$before"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  if [ "$trust_rc" -eq 0 ]; then
    grep -Fq '"threshold": 1e400' "$config/.claude.json"
    grep -Fq '123456789012345678901234567890' "$config/.claude.json"
    trust_approved "$config" "$target"
  else
    grep -Fq 'result: refused' <<< "$trust_out"
    cmp -s "$config/.claude.json" "$before"
  fi
  refute_in 'the trust file never holds a non-finite number' 'Infinity' "$config/.claude.json"

  # A non-standard constant is a syntax error for the CLI. A trusted record
  # next to it must not become an `already-approved` success, and the file must
  # stay untouched. A string that merely spells Infinity is ordinary JSON.
  config="$(trust_config infinity "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":true}},\"note\":Infinity}")"
  cp "$config/.claude.json" "$before"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=invalid-json' <<< "$trust_out"
  cmp -s "$config/.claude.json" "$before"
  config="$(trust_config infinity-string "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}},\"note\":\"Infinity\"}")"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  trust_approved "$config" "$target"
  grep -Fq '"note": "Infinity"' "$config/.claude.json"
}

claude_trust_write_conditions() {
  local target config before pid
  target="$(trust_worktree)"

  # Usage errors and paths that are not an absolute worktree root never write.
  expect_rc 2 "$TRUST_SCRIPT"
  expect_rc 2 "$TRUST_SCRIPT" one two
  config="$(trust_config conditions "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  run_trust "$TRUST_SCRIPT" "$(basename "$target")"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=not-absolute' <<< "$trust_out"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$TEST_TMP/trust-missing-path"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=missing-path' <<< "$trust_out"
  mkdir -p "$target/subdirectory"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target/subdirectory"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=not-worktree-root' <<< "$trust_out"
  rmdir "$target/subdirectory"
  mkdir -p "$TEST_TMP/trust-outside-git"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$TEST_TMP/trust-outside-git"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=not-worktree-root' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$config/.claude.json")"

  # A state file the writer cannot classify is never initialized.
  for config in "$(trust_config invalid-json 'not json')" "$(trust_config unexpected-shape '[]')"; do
    before="$TEST_TMP/trust-refused.json"
    cp "$config/.claude.json" "$before"
    run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
    assert_status 1 "$trust_rc"
    grep -Fq 'result: refused' <<< "$trust_out"
    cmp -s "$config/.claude.json" "$before"
  done
  config="$(trust_config invalid-json 'not json')"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  grep -Fq 'reason=invalid-json' <<< "$trust_out"
  config="$(trust_config unexpected-shape '[]')"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  grep -Fq 'reason=unexpected-shape' <<< "$trust_out"

  # The lock beside the state file serializes approvals.
  config="$(trust_config lock "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  mkdir "$config/.claude.json.approval.lock"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=lock-held' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$config/.claude.json")"
  rmdir "$config/.claude.json.approval.lock"

  # A claude process sharing the state file blocks the write, and the same
  # command succeeds once it exits. The fake `ps` reports exactly this process.
  config="$(trust_config running "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  CLAUDE_CONFIG_DIR="$config" bash -c 'exec -a claude "$HERDR_TEST_REAL_SLEEP" 60' &
  pid=$!
  printf '%s\t%s\t%s\n' "$pid" "$(id -u)" 'claude 60' >> "$HERDR_TEST_TRUST_PS_LINES"
  wait_for_claude_process "$pid"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=claude-running' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$config/.claude.json")"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  : > "$HERDR_TEST_TRUST_PS_LINES"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fq 'result: approved' <<< "$trust_out"

  # A claude process with another state file is not a conflict.
  config="$(trust_config unrelated "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  CLAUDE_CONFIG_DIR="$TEST_TMP/trust-other-running" bash -c 'exec -a claude "$HERDR_TEST_REAL_SLEEP" 60' &
  pid=$!
  printf '%s\t%s\t%s\n' "$pid" "$(id -u)" 'claude 60' >> "$HERDR_TEST_TRUST_PS_LINES"
  wait_for_claude_process "$pid"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  : > "$HERDR_TEST_TRUST_PS_LINES"
  assert_status 0 "$trust_rc"
  grep -Fq 'result: approved' <<< "$trust_out"

  # When the scan cannot rule out a running claude, nothing is written.
  config="$(trust_config unconfirmed "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  run_trust env HERDR_TEST_TRUST_PS_RC=1 CLAUDE_CONFIG_DIR="$config" \
    "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=claude-unconfirmed' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$config/.claude.json")"

  # A default-config claude (no CLAUDE_CONFIG_DIR) is resolved from its own
  # HOME, not from the writer's environment. Both share $home/.claude.json here:
  # the writer carries an explicit CLAUDE_CONFIG_DIR=$home and the process is a
  # default-config session with HOME=$home.
  home="$TEST_TMP/trust-home"
  rm -rf "$home"
  mkdir -p "$home"
  printf '{"projects":{"%s":{"hasTrustDialogAccepted":false}}}\n' "$target" > "$home/.claude.json"
  chmod 600 "$home/.claude.json"
  env -u CLAUDE_CONFIG_DIR HOME="$home" bash -c 'exec -a claude "$HERDR_TEST_REAL_SLEEP" 60' &
  pid=$!
  printf '%s\t%s\t%s\n' "$pid" "$(id -u)" 'claude 60' >> "$HERDR_TEST_TRUST_PS_LINES"
  wait_for_claude_process "$pid"
  run_trust env CLAUDE_CONFIG_DIR="$home" "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=claude-running' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$home/.claude.json")"
  # The same conflict is found when the writer itself uses the default config.
  run_trust env -u CLAUDE_CONFIG_DIR HERDR_TEST_CLAUDE_HOME="$home" \
    "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=claude-running' <<< "$trust_out"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  : > "$HERDR_TEST_TRUST_PS_LINES"

  # A relative CLAUDE_CONFIG_DIR belongs to the process's cwd, not to the
  # writer's. The process runs in directory A with `CLAUDE_CONFIG_DIR=config`,
  # and the writer runs in directory B with A/config as an absolute path.
  relative_a="$TEST_TMP/trust-relative-a"
  relative_b="$TEST_TMP/trust-relative-b"
  rm -rf "$relative_a" "$relative_b"
  mkdir -p "$relative_a/config" "$relative_b"
  printf '{"projects":{"%s":{"hasTrustDialogAccepted":false}}}\n' "$target" > "$relative_a/config/.claude.json"
  ( cd "$relative_a" && exec env -u CLAUDE_CONFIG_DIR CLAUDE_CONFIG_DIR=config \
      bash -c 'exec -a claude "$HERDR_TEST_REAL_SLEEP" 60' ) &
  pid=$!
  printf '%s\t%s\t%s\n' "$pid" "$(id -u)" 'claude 60' >> "$HERDR_TEST_TRUST_PS_LINES"
  wait_for_claude_process "$pid"
  relative_rc=0
  ( cd "$relative_b" && CLAUDE_CONFIG_DIR="$relative_a/config" "$TRUST_SCRIPT" "$target" \
      > "$TEST_TMP/trust-relative.out" 2>&1 ) || relative_rc=$?
  assert_status 1 "$relative_rc"
  grep -Fq 'reason=claude-running' "$TEST_TMP/trust-relative.out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$relative_a/config/.claude.json")"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  : > "$HERDR_TEST_TRUST_PS_LINES"
  relative_rc=0
  ( cd "$relative_b" && CLAUDE_CONFIG_DIR="$relative_a/config" "$TRUST_SCRIPT" "$target" \
      > "$TEST_TMP/trust-relative-ok.out" 2>&1 ) || relative_rc=$?
  assert_status 0 "$relative_rc"
  grep -Fq 'result: approved' "$TEST_TMP/trust-relative-ok.out"

  # Repository-locating variables cannot make a non-worktree look like one.
  config="$(trust_config git-env "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  outside="$TEST_TMP/trust-outside-git"
  run_trust env GIT_DIR="$TEST_TMP/trust-repo/.git" GIT_WORK_TREE="$target" \
    CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$outside"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=not-worktree-root' <<< "$trust_out"
  assert_equal 'false' "$(jq -r --arg path "$target" '.projects[$path].hasTrustDialogAccepted' "$config/.claude.json")"
  # The same variables cannot make a real worktree root fail either.
  run_trust env GIT_DIR="$outside/.git" CLAUDE_CONFIG_DIR="$config" \
    "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fq 'result: approved' <<< "$trust_out"

  # The snapshot that would replace the state file is classified with the same
  # rules as the reader: a file that turns into `projects: null` between the
  # classification and the final read stops the write. The python3 wrapper
  # performs that change at the final read.
  config="$(trust_config final-shape "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  real_python="$(command -v python3)"
  wrapper="$TEST_TMP/trust-corrupt-python"
  rm -rf "$wrapper"
  mkdir -p "$wrapper"
  cat > "$wrapper/python3" <<SCRIPT
#!/usr/bin/env bash
printf '{"projects":null}\n' > "$config/.claude.json"
exec "$real_python" "\$@"
SCRIPT
  chmod +x "$wrapper/python3"
  run_trust env PATH="$wrapper:$PATH" CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 1 "$trust_rc"
  grep -Fq 'reason=state-changed' <<< "$trust_out"
  assert_equal '{"projects":null}' "$(cat "$config/.claude.json")"
}

claude_trust_launcher_integration() {
  local target config err rc
  target="$(trust_worktree)"

  # The launcher stops without writing on a state file it does not approve, and
  # the writer's record is what lets the same launch through.
  config="$(trust_config launcher)"
  reset_logs
  set +e
  err="$(CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$target" "$LAUNCHER" wB:p2 review \
    --harness claude --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq "claude-trust: $target が未承認です（state: missing-file）。" <<< "$err"
  [ ! -e "$config/.claude.json" ]
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  reset_logs
  err="$(CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$target" HERDR_TEST_STATUSLINE=match \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  grep -q '^effective: ' <<< "$err"
  [ -s "$HERDR_TEST_STARTS" ]

  # The same holds when the state file already carries other keys: the writer
  # keeps them and the launcher reads the updated file as approved.
  config="$(trust_config launcher-existing "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false,\"lastVersionBase\":\"2.1.330\"}}}")"
  run_trust env CLAUDE_CONFIG_DIR="$config" "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  reset_logs
  err="$(CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$target" HERDR_TEST_STATUSLINE=match \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  grep -q '^effective: ' <<< "$err"
  assert_equal '2.1.330' "$(jq -r --arg path "$target" '.projects[$path].lastVersionBase' "$config/.claude.json")"

  # The default location is shared too: the writer records
  # `<reported-config-directory>/../.claude.json` and the launcher reads it.
  config="$(trust_config launcher-home)"
  run_trust env -u CLAUDE_CONFIG_DIR HERDR_TEST_CLAUDE_HOME="$config" \
    "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  reset_logs
  err="$(env -u CLAUDE_CONFIG_DIR HERDR_TEST_CLAUDE_HOME="$config" HERDR_TEST_PANE_CWD="$target" \
    HERDR_TEST_STATUSLINE=match "$LAUNCHER" wB:p2 review --harness claude \
    --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
  grep -q '^effective: ' <<< "$err"
  grep -Fqx "probe: $TMPDIR/agent-harness/claude-spec/wB_p2.json" <<< "$err"
}

claude_trust_quoted_command() {
  local worktree config err rc command_line branch
  for worktree in "$TEST_TMP/worktree with space" "$TEST_TMP/worktree 'with quote"; do
    branch="trust-$(printf '%s' "${worktree##*/}" | tr -cs '[:alnum:]' '-' | tr '[:upper:]' '[:lower:]')"
    if [ ! -f "$worktree/.git" ]; then
      git -C "$TEST_TMP/trust-repo" worktree add -q "$worktree" -b "$branch"
    fi
    config="$(trust_config quoted)"
    reset_logs
    set +e
    err="$(CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$worktree" "$LAUNCHER" wB:p2 review \
      --harness claude --model claude-haiku-5-5 --effort high --permission-mode auto 2>&1 >/dev/null)"
    rc=$?
    set -e
    assert_status 1 "$rc"
    grep -Fq "claude-trust: $worktree が未承認です" <<< "$err"
    # The printed command is meant to be pasted: the path must arrive as one
    # argument even with spaces or a quote in it.
    command_line="$(sed -n 's/.*人間が `\(.*\)` を実行して.*/\1/p' <<< "$err")"
    [ -n "$command_line" ]
    case "$command_line" in
      *'<worktree'*) fail "the printed command still contains a placeholder: [$command_line]" ;;
    esac
    run_trust env CLAUDE_CONFIG_DIR="$config" bash -c "$command_line"
    assert_status 0 "$trust_rc"
    grep -Fq 'result: approved' <<< "$trust_out"
    grep -Fqx "target: $worktree" <<< "$trust_out"
    trust_approved "$config" "$worktree"
  done
}

claude_trust_single_read() {
  local target config real_jq swap_dir rc err
  target="$(trust_worktree)"
  real_jq="$(command -v jq)"
  swap_dir="$TEST_TMP/bin-swap-jq"
  rm -rf "$swap_dir"
  mkdir -p "$swap_dir"
  # A stand-in for a second reader: when it is handed the state file, it
  # replaces the file with a trusted record plus Infinity before reading it.
  # A classifier that validated one read and then opened the path again through
  # jq would approve the unvalidated swap.
  cat > "$swap_dir/jq" <<SCRIPT
#!/usr/bin/env bash
for argument in "\$@"; do
  if [ -n "\${HERDR_TEST_SWAP_FILE:-}" ] && [ "\$argument" = "\$HERDR_TEST_SWAP_FILE" ]; then
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}},"note":Infinity}\n' "\$HERDR_TEST_SWAP_TARGET" > "\$HERDR_TEST_SWAP_FILE"
  fi
done
exec "$real_jq" "\$@"
SCRIPT
  chmod +x "$swap_dir/jq"

  # The launcher stops on the document it read, and never reopens it.
  config="$(trust_config single-read "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  reset_logs
  set +e
  err="$(PATH="$swap_dir:$PATH" CLAUDE_CONFIG_DIR="$config" HERDR_TEST_PANE_CWD="$target" \
    HERDR_TEST_SWAP_FILE="$config/.claude.json" HERDR_TEST_SWAP_TARGET="$target" \
    "$LAUNCHER" wB:p2 review --harness claude --model claude-haiku-5-5 --effort high \
    --permission-mode auto 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq "claude-trust: $target が未承認です（state: false）。" <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]
  refute_in 'a refused write never leaves a non-finite number' 'Infinity' "$config/.claude.json"

  # The writer decides on the snapshot it read under the lock: the swap never
  # becomes an `already-approved` success.
  config="$(trust_config single-read-writer "{\"projects\":{\"$target\":{\"hasTrustDialogAccepted\":false}}}")"
  run_trust env PATH="$swap_dir:$PATH" CLAUDE_CONFIG_DIR="$config" \
    HERDR_TEST_SWAP_FILE="$config/.claude.json" HERDR_TEST_SWAP_TARGET="$target" \
    "$TRUST_SCRIPT" "$target"
  assert_status 0 "$trust_rc"
  grep -Fq 'result: approved' <<< "$trust_out"
  refute_stdin 'the first approval is not reported as already approved' 'already-approved' <<< "$trust_out"
  trust_approved "$config" "$target"
  refute_in 'the approval keeps valid JSON' 'Infinity' "$config/.claude.json"
}

claude_trust_document_contract() {
  local skill="$HERDR_DIR/SKILL.md"
  local reference="$HERDR_DIR/references/worktree-workspace-teams.md"
  local readme="$HERDR_DIR/../README.md"
  local launcher_lib="$HERDR_DIR/scripts/lib/claude-trust.sh"
  local workflow word

  # The Herdr skill is the authority for the procedure and the command.
  grep -Fqx '## Claude trust approval' "$skill"
  grep -Fq 'herdr/scripts/claude-trust.sh "<worktree-root>"' "$skill"
  grep -Fq 'ランチャーの停止行は引用済みのコマンドを出す' "$skill"
  grep -Fq 'herdr/scripts/lib/claude-trust.sh' "$skill"
  grep -Fq 'procfs' "$skill"
  grep -Fq 'Infinity' "$skill"
  grep -Fq 'そのプロセスの作業ディレクトリ' "$skill"
  grep -Fq 'fail closed' "$skill"
  grep -Fq '原則として人間が実行する' "$skill"
  # The starter path and the command list name the same command.
  grep -Fq 'herdr/scripts/claude-trust.sh "<worktree-path>"' "$reference"
  # The README entry point points at the command and the shared procedure.
  grep -Fq 'herdr/scripts/claude-trust.sh "<worktree-root>"' "$readme"
  grep -Fq 'herdr/SKILL.md#claude-trust-approval' "$readme"

  # The workflows point at the authority and never copy the stop line.
  for workflow in herdr-issue-review herdr-pr-review-workflow herdr-issue-pr-workflow; do
    grep -Fq '../herdr/SKILL.md#claude-trust-approval' "$HERDR_DIR/../$workflow/SKILL.md"
    refute 'the workflow never copies the stop line' grep -Fq 'claude-trust: <path>' "$HERDR_DIR/../$workflow/SKILL.md"
  done

  # The launcher's stop line names the writer and the shared procedure.
  grep -Fq 'claude-trust.sh' "$LAUNCHER"
  grep -Fq 'Claude trust approval' "$LAUNCHER"
  # One library owns the state vocabulary both readers use.
  for word in missing-file unreadable invalid-json unexpected-shape missing-key false true; do
    grep -Fq "$word" "$launcher_lib"
  done
}

agy_trust_library_contracts() {
  local dir="$TEST_TMP/agy-trust-lib"
  local file="$dir/settings.json"
  local target="$dir/workspace"
  local target_link="$dir/workspace-link"
  local sibling="$dir/workspace-other"
  local outside="$dir/outside"
  local escape_link="$target/escape-link"
  local wt_root="$TRUST_WORKTREE"
  local wt_sub="$wt_root/subdir"
  mkdir -p "$dir" "$target" "$sibling" "$outside"
  ln -s "$target" "$target_link"
  ln -s "$outside" "$escape_link"
  trust_worktree >/dev/null
  mkdir -p "$wt_sub"

  (
    # shellcheck source=../scripts/lib/agy-trust.sh
    source "$HERDR_DIR/scripts/lib/agy-trust.sh"

    check_state() { # <expected> <description>
      local got
      got="$(agy_trust_state "$file" "$target")" || return 1
      if [ "$got" != "$1" ]; then
        printf 'expected %s, got %s (%s)\n' "$1" "$got" "$2" >&2
        return 1
      fi
    }

    rm -f "$file"
    check_state missing-file 'no settings file'
    printf '{}\n' > "$file"
    check_state untrusted 'empty settings object'
    printf '{"trustedWorkspaces":[]}\n' > "$file"
    check_state untrusted 'empty trustedWorkspaces array'
    printf '{"trustedWorkspaces":["%s"]}\n' "$dir" > "$file"
    check_state untrusted 'parent directory does not match child'
    printf '{"trustedWorkspaces":["%s","%s"]}\n' "$sibling" "$target" > "$file"
    check_state trusted 'exact path match'
    printf 'not json\n' > "$file"
    check_state invalid-json 'malformed JSON'
    printf '{}{}\n' > "$file"
    check_state invalid-json 'second JSON document'
    printf '{} trailing\n' > "$file"
    check_state invalid-json 'trailing garbage'
    printf '{"note":Infinity}\n' > "$file"
    check_state invalid-json 'Infinity constant'
    printf '{"note":-Infinity}\n' > "$file"
    check_state invalid-json '-Infinity constant'
    printf '{"note":NaN}\n' > "$file"
    check_state invalid-json 'NaN constant'
    printf '[]\n' > "$file"
    check_state unexpected-shape 'top-level array'
    printf '{"trustedWorkspaces":{}}\n' > "$file"
    check_state unexpected-shape 'trustedWorkspaces object'
    printf '{"trustedWorkspaces":null}\n' > "$file"
    check_state unexpected-shape 'trustedWorkspaces null'
    printf '{"trustedWorkspaces":["%s",123]}\n' "$target" > "$file"
    check_state unexpected-shape 'non-string entry in trustedWorkspaces'
    chmod 000 "$file"
    check_state unreadable 'unreadable settings file'
    chmod 600 "$file"
    if [ "$(agy_trust_state "$dir" "$target")" != unreadable ]; then
      printf 'expected unreadable for directory path\n' >&2
      return 1
    fi
    # A FIFO with no writer must be classified as unreadable immediately, never
    # opened in a blocking read.
    local fifo="$dir/settings.fifo"
    mkfifo "$fifo"
    if [ "$(timeout 2 bash -c 'source "$1"; agy_trust_state "$2" "$3"' _ "$HERDR_DIR/scripts/lib/agy-trust.sh" "$fifo" "$target")" != unreadable ]; then
      printf 'expected unreadable without blocking for FIFO settings path\n' >&2
      return 1
    fi

    # Symlink resolution and directory existence (including trailing LF).
    local lf_dir="${target}"$'\n'
    local lf_link="$dir/lf-link"
    mkdir -p "$lf_dir"
    ln -s "$lf_dir" "$lf_link"
    assert_equal "$target" "$(agy_trust_normalize_existing_dir "$target_link")"
    refute 'missing directory is rejected' agy_trust_normalize_existing_dir "$dir/does-not-exist"
    refute 'regular file is rejected' agy_trust_normalize_existing_dir "$file"
    refute 'control character is rejected' agy_trust_normalize_existing_dir $'/tmp/a\nb'
    refute 'trailing LF directory is rejected' agy_trust_normalize_existing_dir "$lf_dir"
    refute 'symlink to trailing LF directory is rejected' agy_trust_normalize_existing_dir "$lf_link"

    # Allowed-root validation and path-segment boundaries.
    refute 'filesystem root / is refused as allowed root' agy_trust_validate_allowed_root '/'
    refute 'missing directory is refused as allowed root' agy_trust_validate_allowed_root "$dir/no-such-root"
    assert_equal "$target" "$(agy_trust_validate_allowed_root "$target_link")"
    agy_trust_path_within_root "$target" "$target"
    agy_trust_path_within_root "$target/nested" "$target"
    refute 'sibling prefix must not match' agy_trust_path_within_root "$sibling" "$target"
    refute 'symlink escaping allowed root must not match after normalization' \
      agy_trust_path_within_root "$(agy_trust_normalize_existing_dir "$escape_link")" "$target"

    # Linked git worktree parent resolution.
    assert_equal "$TRUST_REPO" "$(agy_trust_linked_worktree_parent "$wt_root")"
    refute 'main checkout is not a linked worktree' agy_trust_linked_worktree_parent "$TRUST_REPO"
    refute 'worktree subdirectory is rejected' agy_trust_linked_worktree_parent "$wt_sub"
    refute 'directory outside git is rejected' agy_trust_linked_worktree_parent "$outside"
    spoofed_parent() {
      GIT_DIR="$TRUST_REPO/.git" GIT_WORK_TREE="$outside" \
        agy_trust_linked_worktree_parent "$outside"
    }
    refute 'spoofed GIT_DIR cannot turn an unrelated directory into a worktree' spoofed_parent

    # A manually moved linked worktree (prunable/unregistered on the parent) is rejected.
    local moved_repo="$dir/moved-repo"
    local moved_orig="$dir/moved-wt-orig"
    local moved_dest="$dir/moved-wt-dest"
    git init -q "$moved_repo"
    git -C "$moved_repo" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init
    git -C "$moved_repo" worktree add -q "$moved_orig" -b moved-branch
    mv "$moved_orig" "$moved_dest"
    refute 'moved unregistered linked worktree is rejected' agy_trust_linked_worktree_parent "$moved_dest"

    # A bare repository placed inside `<dir>/.git` is rejected by Git state.
    local bare_wrap="$dir/bare-wrap"
    local bare_wt="$dir/bare-wt"
    mkdir -p "$bare_wrap"
    git init -q --bare "$bare_wrap/.git"
    git -C "$moved_repo" push -q "$bare_wrap/.git" HEAD:refs/heads/main
    git -C "$bare_wrap/.git" worktree add -q "$bare_wt" main
    refute 'bare repo in <dir>/.git is rejected as parent' agy_trust_linked_worktree_parent "$bare_wt"

    # Safe compact JSON construction with spaces, quotes, and backslashes.
    local tricky="$dir/dir with \"quotes\" and \\slash\\ and 'single'"
    local built decoded
    built="$(agy_trust_build_settings_json "$tricky")"
    assert_number 1 "$(printf '%s\n' "$built" | wc -l)"
    decoded="$(node -e 'const o = JSON.parse(process.argv[1]); process.stdout.write(o.trustedWorkspaces[0]);' "$built")"
    assert_equal "$tricky" "$decoded"
    refute 'relative path is rejected by JSON builder' agy_trust_build_settings_json 'relative/path'
    refute 'newline path is rejected by JSON builder' agy_trust_build_settings_json $'/tmp/bad\npath'

    # Passthrough argument inspection (both --flag and Go single-dash -flag forms).
    assert_equal 'ok' "$(agy_trust_inspect_args)"
    assert_equal 'ok' "$(agy_trust_inspect_args --model gemini-3 --sandbox)"
    assert_equal 'has-settings' "$(agy_trust_inspect_args --settings '{}')"
    assert_equal 'has-settings' "$(agy_trust_inspect_args -settings '{}')"
    assert_equal 'has-settings' "$(agy_trust_inspect_args --settings='{}')"
    assert_equal 'has-settings' "$(agy_trust_inspect_args -settings='{}')"
    assert_equal 'duplicate-settings' "$(agy_trust_inspect_args --settings '{}' -settings '{}')"
    assert_equal 'invalid-settings' "$(agy_trust_inspect_args --settings)"
    assert_equal 'invalid-settings' "$(agy_trust_inspect_args -settings)"
    assert_equal 'invalid-settings' "$(agy_trust_inspect_args --settings=)"
    assert_equal 'invalid-settings' "$(agy_trust_inspect_args --settings '')"
    assert_equal 'forbidden-flag' "$(agy_trust_inspect_args --dangerously-skip-permissions)"
    assert_equal 'forbidden-flag' "$(agy_trust_inspect_args -dangerously-skip-permissions)"
    assert_equal 'forbidden-flag' "$(agy_trust_inspect_args --dangerously-skip-permissions=true)"
    assert_equal 'forbidden-flag' "$(agy_trust_inspect_args -dangerously-skip-permissions=true)"
    assert_equal 'ok' "$(agy_trust_inspect_args --sandbox --)"
    assert_equal 'ok' "$(agy_trust_inspect_args -i '--settings')"
    assert_equal 'has-settings' "$(agy_trust_inspect_args --model -- --settings='{}')"
    assert_equal 'forbidden-flag' "$(agy_trust_inspect_args --model -- --dangerously-skip-permissions)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args --unknown-flag -- --settings='{}')"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args --model)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args acp --sandbox=not-bool)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args acp --dangerously-skip-permissions)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args --sandbox acp --dangerously-skip-permissions)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args -- acp --dangerously-skip-permissions)"
    assert_equal 'unparseable-args' "$(agy_trust_inspect_args -- --settings '{}' --dangerously-skip-permissions)"
    assert_equal 'multiline-arg' "$(agy_trust_inspect_args --model $'line1\nline2')"
  )
}

agy_launcher_trust_modes() {
  local base="$TEST_TMP/agy-launcher"
  local settings="$base/settings.json"
  local allowed_root="$base/allowed"
  local sibling_root="$base/allowed-other"
  local outside="$base/outside"
  local tricky_dir="$allowed_root/work \"quoted\" \\dir"
  local tricky_link="$base/tricky-link"
  local escape_link="$allowed_root/escape"
  local argv_file="$base/argv.txt"
  local wt_root wt_sub before after err rc decoded
  mkdir -p "$base" "$allowed_root" "$sibling_root" "$outside" "$tricky_dir"
  ln -s "$tricky_dir" "$tricky_link"
  ln -s "$outside" "$escape_link"
  wt_root="$(trust_worktree)"
  wt_sub="$wt_root/nested"
  mkdir -p "$wt_sub"

  # Default untrusted workspace stops fail closed and never writes settings.json.
  reset_logs
  rm -f "$settings"
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$outside" \
    "$AGY_LAUNCHER" wG:p2 agy-1 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq "agy-trust: $outside が未承認です（state: missing-file, reason: unapproved）。" <<< "$err"
  [ ! -e "$settings" ]
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Already trusted workspace launches without injecting --settings and forwards
  # caller --settings untouched while leaving settings.json unmodified.
  reset_logs
  jq -n --arg dir "$outside" '{model: "keep", trustedWorkspaces: [$dir]}' > "$settings"
  chmod 600 "$settings"
  before="$(cat "$settings")"
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$outside" \
    HERDR_TEST_START_ARGV="$argv_file" \
    "$AGY_LAUNCHER" wG:p2 agy-1 -- --settings '{"mode":"plan"}' --sandbox 2>&1 >/dev/null)"
  grep -Fqx "agy-launch: pane=wG:p2 agent=agy-1 trust=already-trusted settings_injected=no cwd=$outside" <<< "$err"
  assert_file_eq $'agent\nstart\nagy-1\n--kind\nagy\n--pane\nwG:p2\n--timeout\n60000\n--\n--settings\n{"mode":"plan"}\n--sandbox' "$argv_file"
  after="$(cat "$settings")"
  assert_equal "$before" "$after"

  # Explicit --trust-workspace resolves symlinks, serializes tricky paths safely,
  # and never writes settings.json.
  reset_logs
  rm -f "$settings"
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$tricky_link" \
    HERDR_TEST_START_ARGV="$argv_file" \
    "$AGY_LAUNCHER" wG:p2 agy-2 --trust-workspace -- --model gemini-3 2>&1 >/dev/null)"
  grep -Fqx "agy-launch: pane=wG:p2 agent=agy-2 trust=explicit-session settings_injected=yes cwd=$tricky_dir" <<< "$err"
  assert_equal '--settings' "$(sed -n '11p' "$argv_file")"
  decoded="$(node -e 'const o = JSON.parse(process.argv[1]); process.stdout.write(o.trustedWorkspaces[0]);' "$(sed -n '12p' "$argv_file")")"
  assert_equal "$tricky_dir" "$decoded"
  assert_equal '--model' "$(sed -n '13p' "$argv_file")"
  assert_equal 'gemini-3' "$(sed -n '14p' "$argv_file")"
  [ ! -e "$settings" ]

  # --trust-under allows descendants (including via symlink to a descendant) and
  # refuses sibling prefixes, symlinks escaping the root, and `/` itself.
  reset_logs
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$tricky_link" \
    HERDR_TEST_START_ARGV="$argv_file" \
    "$AGY_LAUNCHER" wG:p2 agy-3 --trust-under "$allowed_root" 2>&1 >/dev/null)"
  grep -Fqx "agy-launch: pane=wG:p2 agent=agy-3 trust=allowed-root settings_injected=yes cwd=$tricky_dir" <<< "$err"

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$sibling_root" \
    "$AGY_LAUNCHER" wG:p2 agy-3 --trust-under "$allowed_root" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: outside-allowed-root' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$escape_link" \
    "$AGY_LAUNCHER" wG:p2 agy-3 --trust-under "$allowed_root" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: outside-allowed-root' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # `/` is refused as an allowed root even if the pane is already trusted.
  reset_logs
  jq -n --arg dir "$outside" '{trustedWorkspaces: [$dir]}' > "$settings"
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$outside" \
    "$AGY_LAUNCHER" wG:p2 agy-3 --trust-under / 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'agy-trust: --trust-under に使えないルートが指定されました' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # --trust-parent-worktree authorizes a linked git worktree root when its main
  # repository root is trusted in settings.json, and refuses otherwise.
  reset_logs
  jq -n --arg dir "$TRUST_REPO" '{trustedWorkspaces: [$dir]}' > "$settings"
  before="$(cat "$settings")"
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$wt_root" \
    HERDR_TEST_START_ARGV="$argv_file" \
    "$AGY_LAUNCHER" wB:p2 agy-wt --trust-parent-worktree 2>&1 >/dev/null)"
  grep -Fqx "agy-launch: pane=wB:p2 agent=agy-wt trust=trusted-parent-worktree settings_injected=yes cwd=$wt_root" <<< "$err"
  decoded="$(node -e 'const o = JSON.parse(process.argv[1]); process.stdout.write(o.trustedWorkspaces[0]);' "$(sed -n '12p' "$argv_file")")"
  assert_equal "$wt_root" "$decoded"
  assert_equal "$before" "$(cat "$settings")"

  # Subdirectory of the worktree is refused.
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$wt_sub" \
    "$AGY_LAUNCHER" wB:p2 agy-wt --trust-parent-worktree 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: not-trusted-parent-worktree' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Untrusted main repo refuses its linked worktree.
  reset_logs
  printf '{"trustedWorkspaces":[]}\n' > "$settings"
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$wt_root" \
    "$AGY_LAUNCHER" wB:p2 agy-wt --trust-parent-worktree 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: not-trusted-parent-worktree' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A directory ending in LF must never be truncated into an allowed sibling.
  local lf_sibling="$base/lf-work"
  local lf_target="${lf_sibling}"$'\n'
  local lf_link="$base/lf-work-link"
  mkdir -p "$lf_sibling" "$lf_target"
  ln -s "$lf_target" "$lf_link"
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$lf_target" \
    "$AGY_LAUNCHER" wG:p2 agy-lf --trust-under "$lf_sibling" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'cannot normalize the working directory' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$lf_link" \
    "$AGY_LAUNCHER" wG:p2 agy-lf --trust-under "$lf_sibling" 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'cannot normalize the working directory' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Manually moved linked worktree and bare `<dir>/.git` parent are refused.
  local moved_repo="$base/moved-repo"
  local moved_orig="$base/moved-wt-orig"
  local moved_dest="$base/moved-wt-dest"
  git init -q "$moved_repo"
  git -C "$moved_repo" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init
  git -C "$moved_repo" worktree add -q "$moved_orig" -b moved-branch
  mv "$moved_orig" "$moved_dest"
  jq -n --arg dir "$moved_repo" '{trustedWorkspaces: [$dir]}' > "$settings"
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$moved_dest" \
    "$AGY_LAUNCHER" wG:p2 agy-moved --trust-parent-worktree 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: not-trusted-parent-worktree' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  local bare_wrap="$base/bare-wrap"
  local bare_wt="$base/bare-wt"
  mkdir -p "$bare_wrap"
  git init -q --bare "$bare_wrap/.git"
  git -C "$moved_repo" push -q "$bare_wrap/.git" HEAD:refs/heads/main
  git -C "$bare_wrap/.git" worktree add -q "$bare_wt" main
  jq -n --arg dir "$bare_wrap" '{trustedWorkspaces: [$dir]}' > "$settings"
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$bare_wt" \
    "$AGY_LAUNCHER" wG:p2 agy-bare --trust-parent-worktree 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'reason: not-trusted-parent-worktree' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Unopened FIFO settings file fails closed immediately without hanging.
  local fifo_settings="$base/settings.fifo"
  mkfifo "$fifo_settings"
  reset_logs
  set +e
  err="$(timeout 2 env ANTIGRAVITY_SETTINGS_FILE="$fifo_settings" HERDR_TEST_PANE_CWD="$outside" \
    "$AGY_LAUNCHER" wG:p2 agy-fifo --timeout 10 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'state: unreadable, reason: unapproved' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]
}

agy_launcher_safety_and_collisions() {
  local base="$TEST_TMP/agy-safety"
  local settings="$base/settings.json"
  local dir="$base/work"
  local err rc
  mkdir -p "$base" "$dir"

  # Existing --settings conflicts with session trust injection (both --settings
  # and single-dash -settings= forms).
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --settings '{"mode":"plan"}' 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'settings-conflict' <<< "$err"
  refute_stdin 'settings-conflict guidance stays actionable for start-agy.sh' '呼び出し側の --settings JSON に trustedWorkspaces を含めて' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- -settings='{"mode":"plan"}' 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'settings-conflict' <<< "$err"
  refute_stdin 'settings-conflict guidance stays actionable for start-agy.sh' '呼び出し側の --settings JSON に trustedWorkspaces を含めて' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # A value-taking flag consuming `--` must not hide a following --settings or
  # forbidden flag; unknown or incomplete flags fail closed before launch.
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --model -- --settings='{}' 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'settings-conflict' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --model -- --dangerously-skip-permissions 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq -- '--dangerously-skip-permissions は使用できません' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --unknown-flag -- --settings='{}' 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'unparseable-args' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  reset_logs
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --model
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Subcommands (before or after flags or `--`) are refused even on an
  # already-trusted workspace, because subcommands use a separate flag parser.
  reset_logs
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- acp --sandbox=not-bool
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --sandbox acp --dangerously-skip-permissions
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- -- acp --dangerously-skip-permissions
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Known interactive flags (including value-taking `-i`) still launch cleanly.
  reset_logs
  ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --sandbox -i '--settings' 2>/dev/null
  grep -Fq -- '--settings' "$HERDR_TEST_STARTS"

  # Dangling or duplicate --settings is rejected before launch.
  reset_logs
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --settings
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 --trust-workspace -- --settings '{}' --settings '{}'
  [ ! -s "$HERDR_TEST_STARTS" ]

  # --dangerously-skip-permissions (and single-dash form) is always refused,
  # even on an already-trusted workspace.
  jq -n --arg dir "$dir" '{trustedWorkspaces: [$dir]}' > "$settings"
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 -- --dangerously-skip-permissions 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq -- '--dangerously-skip-permissions は使用できません' <<< "$err"
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 -- -dangerously-skip-permissions=true
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 -- --model $'bad\nline'
  expect_rc 1 env ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p2 agy-1 -- acp --sandbox=not-bool
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Delegation scope is enforced: self-pane and unrelated workspace fail with 3.
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wG:p1 agy-1 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 3 "$rc"
  grep -Fqx 'scope-reject: self-pane' <<< "$err"

  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    "$AGY_LAUNCHER" wE:p2 agy-1 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 3 "$rc"
  grep -Fqx 'scope-reject: repo-mismatch' <<< "$err"
  [ ! -s "$HERDR_TEST_STARTS" ]

  # Blocked readiness wait stops with exit 1 and reports blocked.
  reset_logs
  set +e
  err="$(ANTIGRAVITY_SETTINGS_FILE="$settings" HERDR_TEST_PANE_CWD="$dir" \
    HERDR_TEST_AGENT_STATUS=blocked "$AGY_LAUNCHER" wG:p2 agy-1 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'is blocked; resolve the prompt in the pane' <<< "$err"

  # Usage and preflight failures.
  expect_rc 2 "$AGY_LAUNCHER"
  expect_rc 2 "$AGY_LAUNCHER" wG:p2 agy-1 --unknown
  expect_rc 2 "$AGY_LAUNCHER" wG:p2 agy-1 --trust-under ''
  expect_rc 2 "$AGY_LAUNCHER" wG:p2 agy-1 --timeout ''
  expect_rc 1 "$AGY_LAUNCHER" wG:p2 agy-1 --timeout 0
  expect_rc 1 "$AGY_LAUNCHER" wG:p2 agy-1 --timeout 300001
  expect_rc 1 env -u HERDR_ENV "$AGY_LAUNCHER" wG:p2 agy-1
}

agy_shell_wrapper_guide_behavior() {
  local doc="$HERDR_DIR/references/agy-workspace-trust.md"
  local base="$TEST_TMP/agy-shell-wrapper"
  local ws_root="$base/workspaces"
  local wt_root="$base/worktrees"
  local sibling="$base/workspaces-other"
  local outside="$base/outside"
  local proj="$ws_root/proj \"1\""
  local escape_link="$ws_root/escape"
  local fake_bin="$base/bin"
  local log="$base/agy-argv.txt"
  local wrapper_file="$base/wrapper.sh"
  mkdir -p "$ws_root" "$wt_root" "$sibling" "$outside" "$proj" "$fake_bin"
  ln -s "$outside" "$escape_link"

  cat > "$fake_bin/agy" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$AGY_WRAPPER_LOG"
MOCK
  chmod +x "$fake_bin/agy"

  # Extract the exact documented shell wrapper from the reference markdown.
  awk '
    /^## シェル直起動向けの運用ガイド$/ { in_section=1; next }
    in_section && /^```bash$/ { in_block=1; next }
    in_block && /^```$/ { exit }
    in_block { print }
  ' "$doc" | sed \
    -e "s|<allowed-workspace-root>|$ws_root|g" \
    -e "s|<allowed-worktrees-root>|$wt_root|g" > "$wrapper_file"
  grep -Fq 'agy()' "$wrapper_file"

  # Inside allowed root (with spaces/quotes): injects valid single-line JSON.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$proj"
    agy --model gemini-3
  )
  assert_equal '--settings' "$(sed -n '1p' "$log")"
  assert_equal "$proj" "$(jq -r '.trustedWorkspaces[0]' <<< "$(sed -n '2p' "$log")")"
  assert_equal '--model' "$(sed -n '3p' "$log")"
  assert_equal 'gemini-3' "$(sed -n '4p' "$log")"

  # Existing --settings or -settings= passes through untouched.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$proj"
    agy --settings '{"mode":"plan"}'
  )
  assert_file_eq $'--settings\n{"mode":"plan"}' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$proj"
    agy -settings=/tmp/custom.json
  )
  assert_file_eq '-settings=/tmp/custom.json' "$log"

  # Subcommands and --help pass through untouched.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$proj"
    agy models
  )
  assert_file_eq 'models' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$proj"
    agy --help
  )
  assert_file_eq '--help' "$log"

  # Sibling prefix, outside directory, and symlink escaping allowed root do not
  # receive --settings.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$sibling"
    agy --sandbox
  )
  assert_file_eq '--sandbox' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$escape_link"
    agy --sandbox
  )
  assert_file_eq '--sandbox' "$log"

  # Subcommands after flags or `--` pass through without injecting --settings.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy --sandbox acp --help
  )
  assert_file_eq $'--sandbox\nacp\n--help' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy -- acp --help
  )
  assert_file_eq $'--\nacp\n--help' "$log"

  # Value-taking `-i` with a prompt value still receives --settings.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy -i '--settings'
  )
  assert_equal '--settings' "$(sed -n '1p' "$log")"
  assert_equal "$wt_root" "$(jq -r '.trustedWorkspaces[0]' <<< "$(sed -n '2p' "$log")")"
  assert_equal '-i' "$(sed -n '3p' "$log")"
  assert_equal '--settings' "$(sed -n '4p' "$log")"

  # A value-taking flag consuming `--` must not hide a following --settings, and
  # unknown/incomplete flags fall through without injecting --settings.
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy --model -- --settings='{}'
  )
  assert_file_eq $'--model\n--\n--settings={}' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy --unknown-flag -- --settings='{}'
  )
  assert_file_eq $'--unknown-flag\n--\n--settings={}' "$log"

  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$wt_root"
    agy --model
  )
  assert_file_eq '--model' "$log"

  # A symlink to a directory ending in LF must not be truncated into an allowed dir.
  local lf_sibling="$ws_root/lf-dir"
  local lf_target="${lf_sibling}"$'\n'
  local lf_link="$ws_root/lf-link"
  mkdir -p "$lf_sibling" "$lf_target"
  ln -s "$lf_target" "$lf_link"
  (
    export PATH="$fake_bin:$PATH" AGY_WRAPPER_LOG="$log"
    # shellcheck disable=SC1090
    source "$wrapper_file"
    cd "$lf_link"
    agy --sandbox
  )
  assert_file_eq '--sandbox' "$log"
}

agy_trust_document_contract() {
  local skill="$HERDR_DIR/SKILL.md"
  local ref="$HERDR_DIR/references/agy-workspace-trust.md"
  local dist="$HERDR_DIR/../_docs/skill-distribution.md"
  local readme="$HERDR_DIR/../README.md"
  local lib="$HERDR_DIR/scripts/lib/agy-trust.sh"
  local word

  grep -Fqx '## Antigravity workspace trust' "$skill"
  grep -Fq 'start-agy.sh' "$skill"
  grep -Fq 'herdr/scripts/lib/agy-trust.sh' "$skill"
  grep -Fq 'references/agy-workspace-trust.md' "$skill"
  grep -Fq -- '--dangerously-skip-permissions' "$skill"
  grep -Fq 'settings-conflict' "$skill"

  grep -Fq -- '--trust-workspace' "$ref"
  grep -Fq -- '--trust-under' "$ref"
  grep -Fq -- '--trust-parent-worktree' "$ref"
  grep -Fq '## シェル直起動向けの運用ガイド' "$ref"
  refute 'reference contains no machine-specific home path' grep -Eq '/home/[[:alnum:]_-]+' "$ref"

  grep -Fq '../herdr/references/agy-workspace-trust.md' "$dist"
  grep -Fq 'herdr/scripts/start-agy.sh' "$readme"
  grep -Fq 'herdr/SKILL.md#antigravity-workspace-trust' "$readme"
  grep -Fq 'herdr/references/agy-workspace-trust.md' "$readme"

  grep -Fq 'Antigravity workspace trust' "$AGY_LAUNCHER"
  for word in missing-file unreadable invalid-json unexpected-shape untrusted trusted; do
    grep -Fq "$word" "$lib"
  done
}

# A copy of the skill markdown and the other-skill files that herdr/SKILL.md and
# herdr/references/*.md link to. The negative tests mutate this copy so the real
# tree stays clean.
MARKDOWN_FIXTURE_ROOT="$TEST_TMP/markdown-fixture"

setup_markdown_fixture() {
  rm -rf "$MARKDOWN_FIXTURE_ROOT"
  mkdir -p "$MARKDOWN_FIXTURE_ROOT/herdr/references" \
    "$MARKDOWN_FIXTURE_ROOT/herdr-issue-pr-workflow/references" \
    "$MARKDOWN_FIXTURE_ROOT/_docs"
  cp "$HERDR_DIR/SKILL.md" "$MARKDOWN_FIXTURE_ROOT/herdr/SKILL.md"
  cp "$HERDR_DIR"/references/*.md "$MARKDOWN_FIXTURE_ROOT/herdr/references/"
  cp "$HERDR_DIR/../herdr-issue-pr-workflow/SKILL.md" "$MARKDOWN_FIXTURE_ROOT/herdr-issue-pr-workflow/SKILL.md"
  cp "$HERDR_DIR/../herdr-issue-pr-workflow/references/kickoff-task-template.md" \
    "$MARKDOWN_FIXTURE_ROOT/herdr-issue-pr-workflow/references/kickoff-task-template.md"
  cp "$HERDR_DIR"/../_docs/{pi-development,skill-distribution}.md "$MARKDOWN_FIXTURE_ROOT/_docs/"
}

replace_in_file() {
  local file="$1"
  sed "$2" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

expect_markdown_failure() {
  local root="$1" pattern="$2" output status
  set +e
  output="$(markdown_check "$root" 2>&1)"
  status=$?
  set -e
  [ "$status" -ne 0 ] || {
    printf 'expected the markdown link check to fail for %s, got %s\n' "$root" "$status" >&2
    return 1
  }
  case "$output" in
    *"$pattern"*) ;;
    *)
      printf 'expected %s, got: %s\n' "$pattern" "$output" >&2
      return 1
      ;;
  esac
}

# The real tree must pass, and the negative cases fixed by the checker's
# contract must fail: renaming a reference file and renaming the heading of a
# skill that another skill links to both break the check, while an example link
# inside a code span or a fenced block does not.
markdown_check_passes() {
  markdown_check "$HERDR_DIR"
}

markdown_reference_file_rename_is_rejected() {
  setup_markdown_fixture
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  mv "$MARKDOWN_FIXTURE_ROOT/herdr/references/worktree-workspace-teams.md" \
    "$MARKDOWN_FIXTURE_ROOT/herdr/references/worktree-workspace-teams-renamed.md"
  expect_markdown_failure "$MARKDOWN_FIXTURE_ROOT/herdr" 'relative link does not resolve'
}

markdown_same_file_anchor_is_checked() {
  setup_markdown_fixture
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  replace_in_file "$MARKDOWN_FIXTURE_ROOT/herdr/SKILL.md" 's|](#worktree-workspaces)|](#worktree-workspaces-missing)|'
  expect_markdown_failure "$MARKDOWN_FIXTURE_ROOT/herdr" 'anchor does not resolve'
}

markdown_file_anchor_is_checked() {
  setup_markdown_fixture
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  replace_in_file "$MARKDOWN_FIXTURE_ROOT/herdr/SKILL.md" \
    's|references/worktree-workspace-teams\.md#orchestrator-first|references/worktree-workspace-teams.md#orchestrator-first-missing|'
  expect_markdown_failure "$MARKDOWN_FIXTURE_ROOT/herdr" 'anchor does not resolve'
}

markdown_other_skill_heading_rename_is_rejected() {
  setup_markdown_fixture
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  replace_in_file "$MARKDOWN_FIXTURE_ROOT/herdr-issue-pr-workflow/SKILL.md" \
    's|^## Completion$|## Completion Renamed|'
  expect_markdown_failure "$MARKDOWN_FIXTURE_ROOT/herdr" 'anchor does not resolve'
}

markdown_code_examples_are_ignored() {
  setup_markdown_fixture
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  cat >> "$MARKDOWN_FIXTURE_ROOT/herdr/SKILL.md" <<'EOF'

Examples are not navigation: `![alt](./shot.png)`, `](path)`, and
`[Snapshot](.playwright-cli/page-2026-02-14T19-22-42-679Z.yml)`.

```markdown
- [Snapshot](.playwright-cli/page-2026-02-14T19-22-42-679Z.yml)
- [Snapshot](path)
```
EOF
  markdown_check "$MARKDOWN_FIXTURE_ROOT/herdr" || return 1
  # The same target outside a code span is navigation and must be reported, so
  # the pass above proves the exclusion rather than the target's existence.
  printf '%s\n' 'Unwrapped: [Snapshot](.playwright-cli/page-2026-02-14T19-22-42-679Z.yml)' \
    >> "$MARKDOWN_FIXTURE_ROOT/herdr/SKILL.md"
  expect_markdown_failure "$MARKDOWN_FIXTURE_ROOT/herdr" 'relative link does not resolve'
}


assertions_are_enforced() {
  local fixture="$TEST_TMP/refute-fixture.txt"
  local bad_fixture="$TEST_TMP/refute-bad-fixture.txt"
  local err status
  printf 'launch: ok\n' > "$fixture"
  printf 'Infinity\n' > "$bad_fixture"

  # Each helper passes when the forbidden value is absent.
  refute_stdin 'an absent line passes' '^effective: ' <<< 'launch: ok'
  refute_in 'an absent literal passes' 'Infinity' "$fixture"
  refute 'a failing command passes' false

  # Each helper stops the test when it is present.
  expect_refused 'a present stderr line' \
    refute_stdin 'a present line' '^effective: ' <<< 'effective: x'
  expect_refused 'a present file line' \
    refute_in 'a present literal' 'Infinity' "$bad_fixture"
  expect_refused 'an unreadable file' \
    refute_in 'an unreadable file' 'Infinity' "$TEST_TMP/no-such-file.txt"
  expect_refused 'a succeeding command' \
    refute 'a succeeding command' true
  expect_refused 'a direct failure' fail 'a deliberate failure'
  printf 'agent close wB:p2\n' >> "$HERDR_TEST_CALLS"
  expect_refused 'a recorded call' refute_call 'agent close'
  : > "$HERDR_TEST_CALLS"

  # A status assertion names the value it compared.
  set +e
  err="$(assert_status 1 0 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'expected exit 1, got 0' <<< "$err"

  set +e
  err="$(assert_number 2 1 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'expected 2, got 1' <<< "$err"

  set +e
  err="$(assert_equal 'a' 'b' 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'expected [a], got [b]' <<< "$err"

  # A comparison whose actual value could not be measured is not a pass.
  set +e
  err="$(assert_number 1 '' 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'expected 1, got a non-numeric value []' <<< "$err"

  set +e
  err="$(assert_contains 'abc' 'z' 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'expected to find [z], got [abc]' <<< "$err"

  # A firing refutation names the test, its own call site, and the pattern, so
  # a failing run does not depend on the last PASS line to locate the assertion.
  set +e
  err="$(refute_in 'a present literal' 'Infinity' "$bad_fixture" 2>&1)"
  status=$?
  set -e
  assert_status 1 "$status"
  grep -Fq 'FAIL: assertions_are_enforced: ' <<< "$err"
  grep -Fq 'run.sh:' <<< "$err"
  grep -Fq "$bad_fixture matched Infinity" <<< "$err"
}

# ---------------------------------------------------------------------------
# Recorded real responses (golden/). The fake herdr above is written from the
# same understanding as the scripts, so it cannot disagree with them. These two
# tests hold it against what a real herdr sent: golden/*.json were recorded by
# `smoke.sh --record` (see golden/README.md) and are the only part of this suite
# that was not written by us.
# ---------------------------------------------------------------------------

GOLDEN_DIR="$SCRIPT_DIR/golden"

# shape_of: one `path:type` line per node of every JSON document on stdin, with
# array indexes folded to `[]`. Only which fields exist and what kind of value
# each holds is compared, except for the two fields that name the response: a
# `type` or `code` string keeps its value (`result.type:string=pane_info`),
# because a wrong name there is exactly what a self-consistent fake gets wrong.
# `agent_session.kind` is not pinned: it depends on the agent (Pi reports `path`),
# and the fake's `id` and empty variants are the launcher's defensive inputs.
shape_of() {
  jq -r '. as $doc | paths | . as $path | ($doc | getpath($path)) as $value
    | (($path | map(if type == "number" then "[]" else . end) | join(".")) + ":" + ($value | type)
       + (if ($path | last | IN("type", "code")) and ($value | type) == "string" then "=" + $value else "" end))' \
    | LC_ALL=C sort -u
}

golden_shape() { # <name>...; the shapes of the recorded responses with these names
  local name
  for name in "$@"; do
    cat "$GOLDEN_DIR/$name.json"
  done | shape_of
}

# assert_shape_in_golden <description> <response> <golden name>...
# Every field the fake sends must exist, with the same kind of value, in at least
# one recorded response. The fake may leave fields out (it is smaller than the
# real thing); it may not invent them.
assert_shape_in_golden() {
  local description="$1" actual="$2" invented
  shift 2
  # A response that is empty or not JSON has no shape, so it would have no
  # invented fields either: it must fail on its own, and so must a golden name
  # that matches no recorded response.
  if ! jq -e . <<< "$actual" >/dev/null 2>&1; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$description: the fake sent no JSON: [$actual]"
    return 1
  fi
  if [ -z "$(golden_shape "$@")" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" "$description: no recorded response named: $*"
    return 1
  fi
  invented="$(LC_ALL=C comm -13 <(golden_shape "$@") <(shape_of <<< "$actual"))"
  if [ -n "$invented" ]; then
    report_failure "${BASH_SOURCE[1]}" "${BASH_LINENO[0]}" \
      "$description: the fake sends fields the real CLI never sent: $(tr '\n' ' ' <<< "$invented")"
  fi
}

mock_responses_match_recorded_real_output() {
  local out err
  # The comparison itself must be able to fail.
  expect_refused 'a field the real CLI never sent' \
    assert_shape_in_golden 'self-test' '{"result":{"pane":{"invented":1}}}' pane-get-shell
  expect_refused 'a value of another kind than the real CLI sent' \
    assert_shape_in_golden 'self-test' '{"result":{"pane":{"pane_id":7}}}' pane-get-shell
  expect_refused 'a name the real CLI never used' \
    assert_shape_in_golden 'self-test' '{"result":{"type":"pane_split"}}' pane-split
  expect_refused 'an empty response' assert_shape_in_golden 'self-test' '' pane-get-shell
  expect_refused 'a response that is not JSON' assert_shape_in_golden 'self-test' 'not json' pane-get-shell
  expect_refused 'a golden that does not exist' assert_shape_in_golden 'self-test' '{"result":{}}' no-such-golden
  assert_shape_in_golden 'a subset is accepted' '{"result":{"pane":{"pane_id":"w1:p1"}}}' pane-get-shell

  # pane get: the parent fixture, and any other pane with each session record.
  assert_shape_in_golden 'pane get of the parent fixture' "$(<"$HERDR_TEST_PANE_JSON")" pane-get-agent
  reset_logs
  out="$(herdr pane get wG:p2)"
  assert_shape_in_golden 'pane get of another pane' "$out" pane-get-shell pane-get-agent
  out="$(HERDR_TEST_PI_SESSION_KIND=id herdr pane get wG:p2)"
  assert_shape_in_golden 'pane get with an id session record' "$out" pane-get-agent
  out="$(HERDR_TEST_PANE_EMPTY_FOREGROUND=1 herdr pane get wG:p2)"
  assert_shape_in_golden 'pane get with an empty foreground' "$out" pane-get-shell
  out="$(HERDR_TEST_PANE_NO_FOREGROUND=1 herdr pane get wG:p2)"
  assert_shape_in_golden 'pane get without a foreground' "$out" pane-get-shell

  # agent get: every state the collector tests use.
  assert_shape_in_golden 'agent get, fresh' "$(collect_agent idle 100 null)" agent-get-fresh agent-get-idle agent-get-working
  assert_shape_in_golden 'agent get, working' "$(collect_agent working 101 null)" agent-get-working agent-get-fresh
  assert_shape_in_golden 'agent get, done' "$(collect_agent done 105 105)" agent-get-idle

  # agent wait and the server errors: JSON on stderr, stdout empty, exit 1.
  out="$(herdr agent wait wG:p2)"
  assert_shape_in_golden 'agent wait' "$out" agent-wait-ok
  set +e
  out="$(HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR=timeout herdr agent wait wG:p2 2>/dev/null)"
  err="$(HERDR_TEST_WAIT_RC=1 HERDR_TEST_WAIT_ERROR=timeout herdr agent wait wG:p2 2>&1 >/dev/null)"
  set -e
  assert_equal '' "$out" 'a server error leaves stdout empty'
  assert_shape_in_golden 'agent wait timeout' "$err" agent-wait-timeout
  : > "$HERDR_TEST_AGENT_GETS"
  set +e
  out="$(herdr agent get wG:p2 2>/dev/null)"
  err="$(herdr agent get wG:p2 2>&1 >/dev/null)"
  set -e
  assert_equal '' "$out" 'an unknown agent leaves stdout empty'
  assert_shape_in_golden 'agent get of an unknown agent' "$err" agent-get-not-found

  # pane layout, pane split, tab create.
  reset_layout_state 247x47 0 0 247 47
  assert_shape_in_golden 'pane layout' "$(herdr pane layout --pane wG:p1)" pane-layout
  assert_shape_in_golden 'pane split' "$(herdr pane split --pane wG:p1 --direction right --ratio 0.5 --no-focus)" pane-split
  assert_shape_in_golden 'tab create' "$(herdr tab create --workspace wG --label x --no-focus)" tab-create

  # workspace list: the fixture behind every scope test.
  assert_shape_in_golden 'workspace list' "$(<"$HERDR_TEST_WORKSPACES")" workspace-list
}

# Fields the scripts read from a herdr response:
#   <script>|<golden>[,<golden>]|<field shape>|<the accessor as the script spells it>
# The field must exist in the recorded real output, and the script must still
# contain that accessor text, so a declaration cannot outlive the read it
# describes. The accessor is a literal such as `rect["width"]`, not a bare key:
# a key name alone survives in other places (a tuple of names, another
# dictionary) after the read itself is gone.
SCRIPT_READS='
parent-delegate-async.sh|pane-get-agent|result.pane.label:string|pane.get("label")
parent-delegate-async.sh|pane-get-agent|result.pane.agent:string|pane.get("agent")
start-agent.sh|pane-get-shell|result.pane.cwd:string|(.cwd // "")
start-agent.sh|pane-get-shell|result.pane.foreground_cwd:string|(.foreground_cwd // "")
start-agent.sh|pane-get-agent|result.pane.agent_session.kind:string|.result.pane.agent_session.kind
start-agent.sh|pane-get-agent|result.pane.agent_session.value:string|.result.pane.agent_session.value
start-agent.sh|agent-wait-ok|result.agent.agent_status:string|"agent_status"
start-agy.sh|pane-get-shell|result.pane.cwd:string|(.cwd // "")
start-agy.sh|pane-get-shell|result.pane.foreground_cwd:string|(.foreground_cwd // "")
start-agy.sh|agent-wait-ok|result.agent.agent_status:string|"agent_status"
parent-collect-result.sh|agent-get-idle|result.agent.pane_id:string|IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
parent-collect-result.sh|agent-get-idle|result.agent.workspace_id:string|IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
parent-collect-result.sh|agent-get-idle|result.agent.terminal_id:string|IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
parent-collect-result.sh|agent-get-idle|result.agent.agent:string|IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
parent-collect-result.sh|agent-get-idle|result.agent.revision:number|IDENTITY = ("pane_id", "workspace_id", "terminal_id", "agent", "revision")
parent-collect-result.sh|agent-get-idle|result.agent.state_change_seq:number|IDENTITY + ("state_change_seq",)
parent-collect-result.sh|agent-get-idle|result.agent.completion_seq:number|agent.get("completion_seq")
parent-collect-result.sh|agent-get-idle|result.agent.interactive_ready:boolean|agent.get("interactive_ready")
parent-collect-result.sh|agent-get-idle|result.agent.agent_status:string|agent.get("agent_status")
parent-collect-result.sh|agent-get-idle|result.agent.agent_session:object|agent.get("agent_session")
parent-collect-result.sh|agent-wait-timeout|error.code:string=timeout|["error"]["code"]
pane-layout.sh|pane-layout|result.layout.area.x:number|area["x"]
pane-layout.sh|pane-layout|result.layout.area.y:number|area["y"]
pane-layout.sh|pane-layout|result.layout.area.width:number|area["width"]
pane-layout.sh|pane-layout|result.layout.area.height:number|area["height"]
pane-layout.sh|pane-layout|result.layout.panes.[].pane_id:string|pane.get("pane_id")
pane-layout.sh|pane-layout|result.layout.panes.[].rect.x:number|rect["x"]
pane-layout.sh|pane-layout|result.layout.panes.[].rect.y:number|rect["y"]
pane-layout.sh|pane-layout|result.layout.panes.[].rect.width:number|rect["width"]
pane-layout.sh|pane-layout|result.layout.panes.[].rect.height:number|rect["height"]
pane-layout.sh|pane-layout|result.layout.tab_id:string|layout["tab_id"]
pane-layout.sh|pane-layout|result.layout.workspace_id:string|layout["workspace_id"]
pane-layout.sh|tab-create|result.tab.tab_id:string|result.tab.tab_id
pane-layout.sh|tab-create|result.root_pane.pane_id:string|result.root_pane.pane_id
pane-layout.sh|pane-split|result.pane.pane_id:string|result.pane.pane_id
lib/scope.sh|workspace-list|result.workspaces.[].workspace_id:string|entry.get("workspace_id")
lib/scope.sh|workspace-list|result.workspaces.[].worktree.repo_root:string|worktree.get("repo_root")
lib/scope.sh|workspace-list|result.workspaces.[].worktree.is_linked_worktree:boolean|worktree.get("is_linked_worktree")
'

scripts_read_only_recorded_fields() {
  local script golden field needle shapes count=0
  while IFS='|' read -r script golden field needle; do
    [ -n "$script" ] || continue
    count=$((count + 1))
    # A row that lost a column must fail, not skip its check: an empty accessor
    # is a pattern that matches every script.
    if [ -z "$golden" ] || [ -z "$field" ] || [ -z "$needle" ]; then
      report_failure "${BASH_SOURCE[0]}" "$LINENO" "the declaration of $script needs four columns (script|golden|field|accessor): [$script|$golden|$field|$needle]"
      continue
    fi
    # shellcheck disable=SC2086
    shapes="$(golden_shape ${golden//,/ })"
    case "
$shapes
" in
      *"
$field
"*) ;;
      *) report_failure "${BASH_SOURCE[0]}" "$LINENO" "$script reads $field, which the recorded real output ($golden) does not have" ;;
    esac
    if ! grep -Fq -- "$needle" "$HERDR_DIR/scripts/$script"; then
      report_failure "${BASH_SOURCE[0]}" "$LINENO" "$script no longer contains [$needle], so the declaration of $field is stale"
    fi
  done <<< "$SCRIPT_READS"
  assert_at_least 30 "$count" 'declared reads'
  # A plain workspace carries no `worktree` key at all, which scope.sh reads as
  # "no repository"; the fixture's wF is such a workspace.
  jq -e '.result.workspaces | map(has("worktree") | not) | any' "$GOLDEN_DIR/workspace-list.json" >/dev/null
  jq -e '.result.workspaces | map(has("worktree") | not) | any' "$HERDR_TEST_WORKSPACES" >/dev/null
}

# ---------------------------------------------------------------------------
# Real-time checks (`run.sh --realtime`). Their subject is the machine's own
# clock: they start real sleeps and the real `timeout`, so how long they take is
# part of what they observe. Everything else about the same behavior is covered
# above on the virtual clock.
# ---------------------------------------------------------------------------

realtime_launcher_deadlines() {
  local err rc

  # The real `timeout` cuts a pane lookup that takes longer than the budget.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_PATH_DELAY=1.45 "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Fq 'did not report a usable agent_session path within 1000ms' <<< "$err"
  refute_stdin 'the path lookup and the probe share one deadline' '^effective: ' <<< "$err"

  # One deadline covers the three phases, so on a real clock any of them may be
  # the one that expires; what this case pins is that the launch stops without
  # reporting effective values.
  reset_logs
  set +e
  err="$(HERDR_TEST_PI_SESSION_PATH_DELAY=0.2 HERDR_TEST_PI_SESSION_MODE=on-prompt-late \
    HERDR_TEST_PI_SESSION_LATE_DELAY=2.0 "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 1000 2>&1 >/dev/null)"
  rc=$?
  set -e
  assert_status 1 "$rc"
  grep -Eq 'could not be prompted|did not appear|did not report model and thinking values|did not report a usable agent_session path' <<< "$err"
  refute_stdin 'a record that appears after the deadline stops the launch' '^effective: ' <<< "$err"

  # A record written while the launcher is polling is still read within the bound.
  reset_logs
  err="$(HERDR_TEST_PI_SESSION_MODE=late "$LAUNCHER" wB:p2 impl --harness pi \
    --provider openai-codex --model gpt-6.2-sol --thinking max --probe-timeout 2000 2>&1 >/dev/null)"
  grep -Fqx 'effective: harness=pi provider=openai-codex model=gpt-6.2-sol effort=- thinking=max permission_requested=- requested=pi:openai-codex/gpt-6.2-sol/max' <<< "$err"
}

realtime_collect_poll_cadence() {
  local agent_gets
  # A child that has not started is looked at once a second, not in a tight
  # loop, and `agent wait` (which matches its idle state at once) is not used.
  reset_logs
  collect_agent idle 100 null > "$HERDR_TEST_AGENT_GETS"
  collect_run --wait 1500 task-7 wG:p2 "$COLLECT_BASELINE"
  collect_expect 4 'collect-pending: timeout'
  [ ! -s "$HERDR_TEST_WAITS" ]
  agent_gets="$(grep -c '^agent get ' "$HERDR_TEST_CALLS" || true)"
  assert_at_least 2 "$agent_gets" 'agent gets'
  assert_at_most 5 "$agent_gets" 'agent gets'
}

run_test() {
  current_test="$1"
  "$1"
  pass "$1"
}

if [ "$suite" = realtime ]; then
  run_test realtime_launcher_deadlines
  run_test realtime_collect_poll_cadence
  [ "$pass_count" -eq 2 ] || {
    printf 'FAIL: expected 2 real-time tests, got %s\n' "$pass_count" >&2
    exit 1
  }
  printf 'PASS: %s Herdr real-time tests\n' "$pass_count"
  exit 0
fi

expected_count=63

run_test parent_success
run_test parent_collect_prompt
run_test parent_collect_fails_closed
run_test collect_baseline_mode
run_test collect_accepts_complete_answer
run_test collect_rejects_incomplete_answers
run_test collect_rejects_state_mismatch
run_test collect_widens_the_read_window
run_test collect_waits_for_completion
run_test child_success
run_test child_blocked
run_test invalid_arguments
run_test preflight_failures
run_test worktree_team_edges_are_allowed
run_test cross_repo_edges_are_rejected
run_test sibling_edges_are_rejected
run_test grants_allow_undecidable_edges
run_test workspace_list_failure_is_rejected
run_test self_targets_are_rejected
run_test scope_grant_cli
run_test worktree_team_start_flow
run_test worktree_team_start_profile_mode
run_test worktree_team_start_profile_failures
run_test shared_launcher_pi_arguments
run_test shared_launcher_pi_effective
run_test shared_launcher_claude_preflight
run_test shared_launcher_claude_verification
run_test worktree_team_start_claude_mode
run_test cli_failure_is_propagated
run_test parent_display_name_fallbacks
run_test python3_isolation
run_test wrappers_are_thin
run_test pane_layout_plan_grids
run_test pane_layout_plan_new_tabs
run_test pane_layout_plan_geometry
run_test pane_layout_plan_checks_the_actual_rectangles
run_test pane_layout_plan_relaxes_the_aspect_window
run_test pane_layout_plan_is_pure
run_test pane_layout_plan_rejects_bad_input
run_test pane_layout_apply_current_tab
run_test pane_layout_apply_new_tabs
run_test pane_layout_apply_stops_on_mismatch
run_test claude_trust_state_classes
run_test claude_trust_writer
run_test claude_trust_write_conditions
run_test claude_trust_launcher_integration
run_test claude_trust_quoted_command
run_test claude_trust_single_read
run_test claude_trust_document_contract
run_test agy_trust_library_contracts
run_test agy_launcher_trust_modes
run_test agy_launcher_safety_and_collisions
run_test agy_shell_wrapper_guide_behavior
run_test agy_trust_document_contract
run_test markdown_check_passes
run_test markdown_reference_file_rename_is_rejected
run_test markdown_same_file_anchor_is_checked
run_test markdown_file_anchor_is_checked
run_test markdown_other_skill_heading_rename_is_rejected
run_test markdown_code_examples_are_ignored
run_test mock_responses_match_recorded_real_output
run_test scripts_read_only_recorded_fields
run_test assertions_are_enforced

[ "$pass_count" -eq "$expected_count" ] || {
  printf 'FAIL: expected %s tests, got %s\n' "$expected_count" "$pass_count" >&2
  exit 1
}

printf 'PASS: %s Herdr async wrapper tests\n' "$pass_count"
