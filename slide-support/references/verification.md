# Verification

Verify HTML decks in a browser. For non-HTML decks, state that browser
verification is not applicable and check only that the brief and assets exist and
are referenced.

## Before testing

1. Read the active slide skill's rules. It owns the stage size, markup, build
   command, fragment behavior, and theme mechanism.
2. Read the visual brief and the asset manifest. Verification checks the deck
   against those, not against personal taste.
3. Build the deck with the slide skill's command. Test the built output, not a
   hand-edited artifact.
4. Use the [Playwright skill](../../playwright/SKILL.md) when available; otherwise
   use an already installed CLI or MCP browser tool. Do not install Playwright,
   Chromium, fonts, or any other dependency. If nothing is available, report the
   verification as not performed.
5. Use a private temporary directory outside the repository for screenshots and
   logs. Do not commit them.

## Open the deck

- Try the built file directly first. Some browser tools reject `file:` URLs.
- If `file:` is blocked, serve the output directory and open the local URL:

  ```bash
  python3 -m http.server 8765 --bind 127.0.0.1 --directory <output-dir>
  ```

  Open `http://127.0.0.1:8765/<built-file>`, not the directory root. Replace
  `<built-file>` with the slide skill's output file name including its extension,
  for example `slides.html`. Then stop the server when finished. Choose another
  port if it is busy.
- Use one browser session per verification. Close it from the same working
  directory, including after a failure. Do not run global recovery commands.
- If the deck claims to be a single self-contained file, test it without network
  access. Block external requests, use the browser's offline mode, or verify that
  the page issues no resource requests.

## Checklist

Record one result per group: pass, fail, or not applicable. A group with any
failed check is a fail.

| Group | Pass criteria | Evidence |
| --- | --- | --- |
| Load | The page opens; there are no uncaught console errors, failed requests, or unexpected external requests. | Console and network summary |
| Layout | Content fits the stage; no clipped text, overflow, overlap, or distorted images; padding is consistent. | Screenshot of every slide, or every failing slide |
| Navigation | Every slide is reachable forward and backward; keyboard, swipe, and tap controls work when supported; fragments advance in order and follow the slide skill's re-entry behavior; transitions finish. | Notes plus screenshots of first, last, and failing slides |
| Typography | Heading and body hierarchy is clear; line length is readable; Japanese line breaking and fallback fonts do not produce missing glyphs or awkward breaks. | Screenshots of representative text-heavy slides |
| Color | Body text reaches 4.5:1; large text and UI boundaries reach 3:1; the accent is readable in its roles; focus is visible. | Contrast table plus screenshots |
| Assets | Images load and are not distorted; SVG icons render; no broken placeholders; meaningful images have alt text and decorative ones are hidden. | Screenshots plus asset manifest |
| Brief consistency | Palette roles, typography, imagery, icon style, and tone match the visual brief. Off-brief colors and fonts are reported. | Side-by-side brief and slide screenshots |
| Content | No placeholder or lorem text; external claims have sources in the research notes; numbers match the sources. | Notes and source table |
| Single file / offline | The built file opens without network access; fonts and images are embedded or available locally; remaining external URLs are listed. | Offline load result |
| Scaling | The stage scales down without cropping or overflow at a smaller viewport; controls remain reachable. | Screenshots at the target and a smaller viewport |

For a deck with many slides, capture every slide at least once when the slide
skill's output is new. For a small fix, capture the changed slides and one
representative slide of each layout.

Renderer-specific behavior is defined by the slide skill, not by this checklist.
For example, `html-slides` shows all fragments as visible when returning to a
slide; do not report that as a failure. Check the slide skill's documentation
before calling a behavior a defect.

## Evidence

- Capture the full stage, not a cropped element, unless the defect is only visible
  in a crop.
- Include the viewport size, browser name, and build path in the report.
- Keep screenshots and logs under a temporary directory outside the repository.
  Report their paths; do not add them to the deck or commit them.
- A screenshot proves appearance, not behavior. Record the navigation and console
  results separately.
- If the user wants evidence in the repository or a PR, ask before copying it.

## Fix loop

Fix only defects, not preferences.

Allowed fixes, within the active slide skill's rules:

- text size, line height, letter spacing, and line breaks using the slide skill's
  supported controls;
- spacing and padding within the existing layout;
- asset paths, missing assets, alt text, and aria attributes;
- fragment order and fragment placement;
- color values that map to the brief's semantic roles;
- broken links and obvious placeholder text that the user already approved
  replacing.

Not allowed:

- new layouts, new sections, or new content;
- new animations or transitions;
- a theme redesign or a new renderer-specific theme file;
- direct edits to a build output when the source is available;
- renderer-specific hacks that the slide skill forbids;
- changes to the brand, logo, or supplied asset without permission.

After a fix:

1. Edit the source, not the build output.
2. Rebuild with the slide skill's command.
3. Re-run the affected checks and one full pass.
4. Record what changed and why.

If a fix requires changing the slide skill's template, build, or theme, stop and
report it. Do not patch around the slide skill's contract.

## Report format

Write `<deck-dir>/_slide-support/verification.md` when verification was performed,
and summarize the same information in the final response.

```markdown
# Slide Support Report

- Deck:
- Active slide skill / renderer:
- Brief:
- Research:
- Assets:
- Build:
- Verification: pass / fail / not applicable

## Checks

| Group | Result | Notes |
| --- | --- | --- |
| Load |  |  |
| Layout |  |  |
| Navigation |  |  |
| Typography |  |  |
| Color |  |  |
| Assets |  |  |
| Brief consistency |  |  |
| Content / sources |  |  |
| Single file / offline |  |  |
| Scaling |  |  |

## Fixes

- None.

## Open issues

- None.

## Evidence

- Screenshots:
- Console / network:
- Viewport / browser:

## Sources

-
```

## Failure handling

- Build fails: report the command and error. Do not test a stale artifact or patch
  the build output.
- Browser tool missing: report verification as not performed. Do not install it.
- Some slides are unreachable: report the navigation path and the failing slide;
  do not claim a full pass.
- Reference site unavailable: proceed with the supplied colors or screenshot, and
  record the limitation in the brief.
- Console errors are unrelated to the deck: report them with the source and say
  whether they affect the deck. Do not silently ignore them.
- The result is unknown: stop and report unknown. Do not convert it to a pass.
