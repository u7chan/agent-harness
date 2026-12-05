---
name: slide-support
description: >
  Assist slide creation without generating the deck: derive a renderer-agnostic
  visual brief from reference sites or theme colors, research claims with sources,
  prepare image and SVG assets, and verify HTML slides in a browser. Use alongside
  any slide skill for 「スライドを作って」, presentation decks, reference-site matching,
  theme colors, asset preparation, or visual QA; it does not author slide layouts
  or markup.
---

# Slide Support

Prepare and check the material a slide deck needs, without authoring the deck.
A slide skill still owns layout, markup, transitions, and theme application; this
skill produces the visual brief, research notes, assets, and verification evidence
that make those decisions concrete.

## Language

Follow the shared language rule in [kabeuchi/SKILL.md](../kabeuchi/SKILL.md#language).
Write the brief, research notes, and reports in that language. Keep commands,
identifiers, and machine-readable keys in English.

## Role

This is a companion skill. It does not replace a slide skill and does not generate
slide HTML, CSS, or theme files.

Precedence:

1. The active slide skill's layout, markup, build, and theme rules.
2. The image-generation and browser-automation skills' tool rules.
3. This skill's preparation and verification rules.

Start by identifying the active slide skill and the deck directory. Read that
skill's `SKILL.md` before applying a brief, fixing a defect, or verifying a build.
If no slide skill is active, do not author the deck: prepare the material, then
say which renderer or slide skill is still needed.

Below, `<deck-dir>` is the directory the slide skill edits.

Skip a phase when the request does not need it. A verification-only request does
not need a new brief or research note; do not create artifacts for their own sake.

## Workflow

### 1. Intake

- Establish the deck directory, the active slide skill or renderer, the audience
  and purpose, and the constraints: language, stage size, offline use, and
  accessibility.
- Ask only for missing information that changes the result. Inspect files and
  tools instead of asking for facts already available.
- Record reference sites, screenshots, brand colors, fonts, and logos supplied by
  the user as inputs.
- Do not guess the deck directory from a built artifact. If it is unknown and
  verification or a file write depends on it, ask one targeted question.

### 2. Visual direction

- When reference sites or theme colors are available, write
  `<deck-dir>/_slide-support/visual-brief.md` using
  [the visual brief procedure](references/visual-brief.md).
- Extract principles, not assets: palette roles, typography, spacing, shape,
  imagery, icon style, motion, and tone.
- Do not copy logos, images, text, or proprietary fonts. Record the reference URL
  and access date.
- Check contrast and provide accessible variants when the brand colors fail. State
  the trade-off instead of silently changing a brand color.
- If no reference is available, derive a neutral direction from the content, state
  the assumption, and continue. Do not block the deck on visual direction.

### 3. Research

- Research only claims a careful reviewer would check: numbers, dates, quotes,
  competitor or product facts, current best practices, and technical
  specifications. Common knowledge does not need a citation.
- Use the available web search, source-check, and page-fetch tools. Prefer primary
  sources; record title, URL, publisher, date, access date, and confidence in
  `<deck-dir>/_slide-support/research.md`.
- Do not invent citations or measurements. If the tools are unavailable or the
  source cannot be read, mark the claim unverified and continue.
- Leave the decision to add a sources slide or speaker notes to the slide skill
  and the user.

### 4. Assets

- Follow [the asset procedure](references/assets.md).
- Use image generation only when a raster image adds meaning and no suitable
  existing asset exists. Follow the harness's image-generation skill or tool
  rules; do not duplicate its auth, retry, or save-path rules here.
- Author SVG icons directly in code. Do not use image generation for icons,
  diagrams, or simple shapes. Inline icons that inherit the deck's color; a
  `data:` URI or image reference does not inherit `currentColor`.
- Save runtime assets under `<deck-dir>/assets/` and record provenance, license,
  prompts, and dimensions in `<deck-dir>/assets/manifest.md`.
- Do not overwrite an existing asset unless the user asked for replacement. Do not
  generate variants or speculative assets.

### 5. Handoff

- Tell the generating agent or slide skill to read
  `<deck-dir>/_slide-support/visual-brief.md` and to map the semantic roles to its
  own theme variables or classes.
- Pass the asset paths under `<deck-dir>/assets/`.
- Do not output renderer-specific class names, CSS variables, theme files, or
  markup. The generating skill owns that mapping.
- If the slide skill is not loaded, stop before authoring the deck and report what
  is ready.

### 6. Verify (HTML only)

- Read the active slide skill's rules and
  [the verification procedure](references/verification.md) before testing.
- Use the [Playwright skill](../playwright/SKILL.md) when available; otherwise use
  an already installed CLI or MCP browser tool. Do not install dependencies or
  change global settings.
- If `file:` URLs are blocked, serve the output directory on loopback with
  `python3 -m http.server --bind 127.0.0.1`, open the built HTML path, then stop
  the server and close the browser session.
- Run the checklist, capture evidence outside the repository, and report pass,
  fail, or not applicable for each group.
- Fix only the defects allowed by the verification procedure. Edit source, not
  build output. Re-run the affected checks and one full pass.
- For non-HTML decks, state that browser verification is not applicable. Verify
  only that the brief and assets exist and are referenced.

### 7. Report

Use the report format in [the verification procedure](references/verification.md).
Include the brief, research, and asset paths; the checks run and their results;
fixes; open issues; and sources. Never report a check as passed when the tool was
unavailable or the result is unknown.

## Boundaries

- Do not generate slides, layouts, markup, themes, or renderer-specific CSS.
- Do not write the deck's storyline or final copy. Research notes support the
  slide skill and the user; they are not a slide outline.
- Do not copy reference-site assets, logos, text, or fonts. Do not bypass
  authentication, paywalls, or access restrictions.
- Do not install Playwright, browsers, fonts, or image tools. Use what is already
  installed and report what is missing.
- Do not alter global settings or commit screenshots, recordings, or temporary
  artifacts.
- Do not fabricate sources, measurements, or visual fidelity. State uncertainty
  and limitations.
- Do not make broad design changes during verification. The allowed fix list is
  closed.
- Do not publish, deploy, or merge the deck.

## Done when

- The brief exists at the agreed path and uses semantic roles only, when visual
  direction was in scope.
- Research notes exist when research was needed, with sources and confidence.
- Assets exist and are recorded in the manifest, or the missing asset need was
  reported.
- HTML decks have been verified with evidence; non-HTML decks are explicitly
  marked not applicable.
- Fixes, if any, were minimal, applied to source, and re-verified.
- The report lists paths, results, fixes, open issues, and sources.
