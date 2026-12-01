# Recorded real responses

These files are what a real Herdr sent for the calls the scripts in `herdr/scripts` make or whose responses they read. `herdr/tests/run.sh` holds its fake `herdr` against them, so that the fake cannot drift from the real CLI by agreeing with the scripts alone:

- `mock_responses_match_recorded_real_output` fails when the fake sends a field, a kind of value, or a response `type` / error `code` that no recorded response has. The fake may send less than the real CLI; it may not invent.
- `scripts_read_only_recorded_fields` lists every field the scripts read (`SCRIPT_READS` in `run.sh`) and fails when the recorded output lacks one, or when a script no longer names the field it was declared for.

The recorded files are normalized: `jq -S` key order, and paths, session records, terminal ids and titles replaced by placeholders (`<path>`, `<session>`, `term_<id>`, `<title>`). Counters, ids of panes and workspaces, and every name that identifies a response (`type`, `error.code`) are kept as sent. Server errors are JSON on **stderr**, with stdout empty and exit status 1; the `agent-wait-timeout` and `agent-get-not-found` files hold that stderr text.

`recorded-with.txt` names the Herdr version and the agent that produced them.

## Re-recording

Run the smoke test against a real Herdr. It spends a few model turns:

```bash
herdr/tests/smoke.sh --spec pi:<provider>/<model>/<thinking> --record herdr/tests/golden
git diff herdr/tests/golden
```

Re-record after a Herdr update, or when `run.sh` reports a field the fake invents. A diff that only changes counters is expected. A diff that adds, removes or renames a field, or changes a `type` or `code`, is the point of the exercise: read it, then decide whether the scripts or the fake follow.

## What is not here

- `agent read` returns terminal text, not JSON.
- `agent-prompt.json` is kept for reference only: no script reads the response of `agent prompt` (they `exec` it and use the exit status), and `smoke.sh` checks its `agent_prompted` type.
- Only agent states that can be reached without a human are recorded: `idle`, `working` and `done`. `blocked` (an approval dialog) and `unknown` are not, so the fake's use of them is not checked here.
