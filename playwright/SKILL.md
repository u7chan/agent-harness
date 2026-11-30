---
name: playwright
description: Automate browser operations with Playwright. Use for web navigation, form filling, screenshots, data extraction, and web app testing. Requires an already installed playwright-cli with Chromium.
---

# Browser automation with playwright-cli

Run every operation through `scripts/pw.sh` next to this SKILL.md (below: `pw.sh`). Resolve the script from the directory of the SKILL.md you actually read: its absolute path is `<skill-dir>/scripts/pw.sh`, where `<skill-dir>` is that directory. Invoke it by that absolute path and do not depend on a harness-injected base directory.

`pw.sh` is a wrapper around the plain CLI that pins the session name, strips the update banner, **inlines snapshots** (the plain CLI returns only a path), and adds an `open` preflight.

## Prerequisites

An already installed `playwright-cli` with its Chromium, and `PW_BIN`, when set, naming an already
installed binary. The first `open` is the check: it stops with the missing item instead of starting a
session. If anything is missing, stop and report it. Do not install the CLI, the browser, or any other
dependency, and do not change global settings; providing them is the user's task. A caller may
explicitly select an already installed binary for this run.

A package downloader (for example `npx @playwright/cli`) installs the package when it is absent, so
`PW_BIN` must not point at one unless the caller has already provided it.

## Basic loop

```bash
pw.sh open https://example.com/   # the snapshot is inlined at the end of the output
pw.sh click e6                    # pass the [ref=e6] from the snapshot
pw.sh fill e3 "user@example.com"
pw.sh close
```

One command = one tool call. Decide the next step from the `ref` it returns. If you only want to see the state, run `pw.sh snapshot`.

**Run from the same cwd as `open`.** A session is tied to the workspace of the cwd (the nearest ancestor directory that has `.playwright/`), and the `-s` name does not change that scope.

To choose a named session, put `--session NAME` before the command (for example, `pw.sh --session evidence open https://example.com/`). The flag overrides `PW_SESSION`; without either, the name is `playwright`. Use the same name on subsequent commands and always finish with `close` on that session.

Automatically generated snapshots and other artifacts are written to a private, identifier-based directory outside the workspace under `${TMPDIR:-/tmp}/playwright-cli/<identifier>`. Snapshots are inlined by the wrapper, so they do not create Git changes. Set `PW_ARTIFACT_DIR` when a different artifact location is required. In a sandboxed harness, keep calls direct and use only approved paths and browser runtime access (see [Sandboxed harnesses](../_docs/skill-distribution.md#sandboxed-harnesses)).

## Showing the browser

`open` is headless by default. Start a visible window only when someone actually needs to look at it:

- the user asks to see the browser or to confirm something on screen
- the task itself needs the user's eyes or hands (visual layout review, manual login, walking the user through a flow)

Pass `--headed` (or set `PW_HEADED=1`) only in those cases. When in doubt, stay headless and share a `screenshot` instead.

Headed is decided at `open` time. `open` stops and relaunches the session, and the default profile is in-memory, so switching modes later drops cookies and page state. The setting applies to the next `open`; it never restarts a session that is already running.

## Batch (consecutive operations with no need to see the state in between)

Prefer direct, single commands in harnesses with prefix-based approval. Where stdin batching is supported, `pw.sh -` can read consecutive operations on stdin when you do not need the intermediate snapshots. **It stops at the first failure** and reports which line it stopped on. Only the last successful snapshot is inlined. Example batch input:

```text
fill e1 "user@example.com"
fill e2 "example"
```

One command per line. Blank lines and lines starting with `#` are skipped. Only `'…'` and `"…"` quoting is interpreted (`fill e1 "hello world"` is one argument). Wrap a value containing `'` in `"…"`. `\` is not interpreted. `"` cannot appear inside `"…"`.

**Do not batch across operations that change refs.** A click that re-renders the page shifts the refs of the following lines.

Instead of a `ref`, you can pass a CSS selector or a Playwright locator (`pw.sh click "#main > button.submit"`, `pw.sh click "getByRole('button', { name: 'Submit' })"`). Use these when the ref is stale or the element does not appear in the snapshot.

## Narrowing down large pages

Above `PW_SNAPSHOT_MAX` (default 12000 bytes) the output is truncated. Cut it down at the source:

```bash
pw.sh snapshot --depth=4      # cut off by depth
pw.sh snapshot e34            # only under that element (selectors also work)
pw.sh find "Sign in"          # search by text and return only the surroundings
pw.sh open https://example.com/ --mobile  # the mobile view is lighter
```

## PR evidence screenshots

To show a UI change, capture before/after stills with the changed area marked:
`<skill-dir>/scripts/mark.sh` (below: `mark.sh`) draws a dashed box with a short label, and `shot` saves only
the marked area plus a margin, then removes the marks. Run it from the same cwd
as `open`, with the same session; every call goes through `pw.sh`. Use an absolute
PNG output path in a private temporary directory (`<evidence-dir>`).

```bash
mark.sh --session evidence before e6 "余白なし"
mark.sh --session evidence shot "<evidence-dir>/01-before.png"
```

Rules, geometry limits, and the pre-publish check:
[Evidence screenshots](references/evidence.md).

## When it breaks

`is not open` alone means nothing is broken (not opened yet / already closed / cwd from another workspace). Re-run `open` with the same session from the intended cwd. **recover is not needed.**

Only when `Session closed` / `EADDRINUSE` occurs, or `open` itself fails, run `pw.sh recover` (`close-all` → `kill-all`). `kill-all` **sweeps in every session on the host**, so confirm with the user first. `recover` does not accept `--session`.

## Environment variables

`PW_SESSION` (default `playwright`) / `PW_SNAPSHOT_MAX` (default 12000) / `PW_HEADED` (`1` shows a visible window; anything else, including unset, stays headless) / `PW_BIN` (default `playwright-cli`) / `PW_ARTIFACT_DIR` (default: an identifier-based directory under `${TMPDIR:-/tmp}/playwright-cli`).

`open` uses the Playwright-bundled Chromium by default; pass `--browser=...` explicitly to select another browser.

## Topics

* Command list, `open` parameters, session details [references/commands.md](references/commands.md)
* Request mocking [references/request-mocking.md](references/request-mocking.md)
* Running Playwright code [references/running-code.md](references/running-code.md)
* Browser session management [references/session-management.md](references/session-management.md)
* Storage state (cookies, localStorage) [references/storage-state.md](references/storage-state.md)
* Test code generation [references/test-generation.md](references/test-generation.md)
* Tracing [references/tracing.md](references/tracing.md)
* Video recording [references/video-recording.md](references/video-recording.md)
* Marked before/after evidence stills [references/evidence.md](references/evidence.md)
