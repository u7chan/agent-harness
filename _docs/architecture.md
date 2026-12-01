# Architecture

This repository keeps agent judgment in skills and implements only deterministic or safety-critical behavior as code.

```text
User intent
    ↓
SKILL.md
    ↓
Action catalog / schema
    ↓
Dispatcher / validation
    ↓
CLI / API
```

Not every skill needs every layer. Start with an instruction-only skill and add a tool harness only when the task requires deterministic validation, permission boundaries, or API handling.

## Responsibilities

Keep the following in `SKILL.md`:

- task decomposition;
- action or agent selection;
- context-dependent continue or stop decisions;
- review criteria;
- workflows.

Implement the following in scripts, schemas, or tests:

- input validation and permission classification;
- CLI and API argument construction;
- pagination;
- timeout and retry conditions;
- post-write verification;
- shared output contracts;
- protection against duplicate execution and unsafe operations.

## Repository structure

Every skill starts with a single required file:

```text
<skill>/
  SKILL.md
```

Add supporting files only when they have a concrete responsibility:

```text
<skill>/
  SKILL.md
  actions.json
  references/
  scripts/
  tests/
```

Instruction-only skills use natural-language judgment and existing tools directly. Tool harnesses add schemas, validation, and constrained dispatch for operations whose results must be predictable.

Checks that span every skill live at the repository root under `scripts/` rather than inside one skill (for example `scripts/check-markdown-links.sh`), and CI runs them directly over the skill directories.

`scripts/check-media-artifacts.sh` guards the same boundary from the other side. UI evidence belongs in the PR body ([pr-evidence.md](pr-evidence.md)), so a screenshot or recording outside `_docs/assets/` is a failure rather than an asset, and an asset under `_docs/assets/` that no document links to is a leftover. A name that only appears in prose is not a link, and the asset directory cannot vouch for itself. `.gitignore` covers the same extensions for the ordinary `git add -A`; the check covers a forced add, a file written by a script, and an extension in upper case.

Small deterministic helpers used by multiple skills also live outside skill
directories: `scripts/pi-development/` owns development profile I/O, the role
specification grammar shared by both harnesses, Pi's exact catalog validation,
Claude's shape and enumeration validation, and the local profile editor with
its model master, and ships their tests. Its user-owned settings contract is
in [pi-development.md](pi-development.md). Removing a consumer must not remove
these helpers; this is shared tooling, not a workflow runtime or another skill.
The two workflow skills are instruction-only and named for what they coordinate
rather than for one harness: [herdr-issue-pr-workflow](../herdr-issue-pr-workflow/SKILL.md)
owns the Issue-to-PR team workflow and
[herdr-pr-review-workflow](../herdr-pr-review-workflow/SKILL.md) owns the PR
review workflow; their harness selection is profile data, not a skill name. The
`pi-development` asset name is not a harness name either; [the profiles
document](pi-development.md#name) records what it names and why it stays.

`scripts/skill-distribution/` owns the harness-neutral distribution command,
and `scripts/check-skill-manifest.sh` validates the neutral skill manifest, the
derived pi mirror, and the one-level skill layout. Their contract and the
distribution layout are in [skill-distribution.md](skill-distribution.md); the
tests for both live in `scripts/tests/` and run without a harness or network.

## CI

`contract-tests` is the only workflow. Every remote action it calls is pinned to a full commit SHA and keeps the release tag in a trailing comment, so a diff shows which release moved:

```yaml
- uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
```

Never point a pin at a floating tag such as `@v4`: the tag can be moved to another commit under the same name, which is the reason for the pin. Pins are updated, not edited, through the Dependabot `github-actions` pull request that runs weekly; it moves the SHA and the comment together. Adding an action means adding a pinned `uses:` and letting Dependabot take over from there.

This policy covers `uses:` references only. Runner images (`runs-on`), container images, and tools installed inside a `run:` step are out of scope, and a reusable workflow caller would keep its own pinned ref. There are none of the latter in this repository today.

## Tests outside CI

CI is hermetic: a fake `herdr`, no network, no credentials, and no dependence on how long the machine takes. A fake written from the same understanding as the script can only show that the two agree, so two checks that CI cannot run exist next to the suite. Neither is a required check, and `contract-tests` never calls them.

- `herdr/tests/smoke.sh --spec <spec>` runs one lap against a real Herdr: it starts an isolated named session with a throwaway workspace and a parent and a child pane, launches a real agent in each with `start-agent.sh`, then delegates, collects and returns a result with `parent-delegate-async.sh`, `parent-collect-result.sh` and `child-return-result.sh`. It spends a few real model turns, so run it by hand or from a nightly job, and after a change to how the scripts call or read the `herdr` CLI. It records every command with its output and exit status and keeps that transcript when a check fails; its header documents the options.
- `herdr/tests/run.sh --realtime` runs the few checks whose subject is the wall clock itself. Everything else about deadlines is checked on a virtual clock (`vclock_new` in `run.sh`), and a process is waited for by its state rather than for a fixed time, so the hermetic run does not flake on a slow machine.

The fake `herdr` in `run.sh` is written from the same understanding as the scripts, so it is held against recorded real output instead: `herdr/tests/golden/` keeps what a real Herdr sent, `run.sh` fails when the fake invents a field or names a response differently, and also when a script reads a field the recorded output lacks. The files are committed and the check is hermetic, so CI runs it; `smoke.sh --record` re-records them (see `herdr/tests/golden/README.md`). The first recording found a defect the fake had hidden: a real server reports an error as JSON on stderr, which the collector did not read.

## Design constraints

- Keep `SKILL.md` minimal. Put deterministic validation and tool constraints in scripts or schemas.
- Keep one authoritative source for each definition; derive or validate every other representation from it.
- Prefer small, constrained actions over exposing raw CLI or API operations.
- Do not infer success or failure from an unknown execution result.
- Do not add a custom runtime, state machine, persistence layer, or broad dispatcher unless an Issue explicitly requires it.
- Prefer the smallest change that preserves existing contracts.
- Implement what can be maintained, not everything that could be automated.
