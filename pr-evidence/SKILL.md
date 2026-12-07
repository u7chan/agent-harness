---
name: pr-evidence
description: >-
  Attach UI evidence (screenshots with the changed area marked) to a GitHub pull request body.
  Use when the user or the repository's instructions ask for evidence or screenshots on a PR,
  such as "エビデンス付きで PR 作って" or "この PR に画面を貼って". Requires the playwright and gh skills.
---

# PR evidence

Show a UI change in the pull request body. This skill decides what to capture and how it appears there. Browser operation belongs to [playwright](../playwright/SKILL.md); GitHub writes and attachment rules belong to [gh](../gh/SKILL.md).

## What to capture

- The surfaces the diff changes, before and after, in as few images as possible. A new screen has only an after image.
- Capture both sides at the same viewport size. The repository's instructions decide the target device, the environment to run, and the data that may appear on screen.
- Take the before image from the base revision without touching the user's working tree (for example in a temporary git worktree). When that is not practical, publish the after images and say why in the body.
- Use a video only for a claim that depends on time, such as an animation or a drag.

## Capture

Mark the changed area with `scripts/mark.sh` and follow [Marked screenshots](references/capture.md). Keep every file in a temporary directory outside the repository, never commit it, and open each image before publishing.

## Put it in the body

- Keep one `## UI Evidence` section in the PR body. Never post evidence as a PR comment.
- Put a before/after pair side by side in a table of at most two columns, with alt text that says what each image shows.
- Reference each file by its absolute path and pass the same literal path in the `attachments` of `pr.create` or `pr.update`. Do not attach a file the body does not reference.
- To update an existing PR, read the body first and change only the evidence section.

## Check

Read the PR back with `pr.read`: the images are referenced by uploaded URLs and no local path remains. Treat an `unknown_outcome` as unknown, not as success.
