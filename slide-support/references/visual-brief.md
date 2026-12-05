# Visual brief

Turn reference sites, screenshots, brand colors, and the deck's purpose into one
renderer-agnostic direction. The brief is a design constraint for the slide skill,
not a theme file: it names semantic roles, and the generating skill maps them to
its own variables or classes.

## Inputs

- A reference site URL, a full-page screenshot, or a UI capture.
- One or more brand colors, a brand guideline, a logo, or a font family.
- The deck's audience, purpose, venue, language, and stage size.
- Existing material the deck must match, such as a previous deck or a product page.

If a reference and a brand color conflict, keep the brand color as the constraint
and use the reference for composition, typography, and tone.

## Extract a direction

1. **Capture the reference.** Open the site with the browser tool at a stable
   viewport, take a full-page screenshot, and inspect the computed styles of the
   body, headings, links, buttons, cards, and navigation. Read CSS custom
   properties when they are visible. If the site is dynamic, authenticated, or
   blocks automation, use a user-provided screenshot or color list instead.
2. **Choose the mode.** Pick the light or dark presentation that fits the venue.
   If the reference supports both, brief one mode and note the other. Do not mix
   modes in one deck.
3. **Assign color roles.** Derive only the roles the deck needs:
   `background`, `surface`, `surface-alt`, `text`, `text-muted`, `accent`,
   `accent-contrast`, `border`, and optional semantic colors. Use one accent for
   most decks; a second accent is a deliberate exception.
4. **Choose typography.** Define heading, body, and mono roles with a family, a
   fallback stack, weight, line height, letter spacing, and a small size scale.
   Prefer fonts already installed or embedded by the slide skill. Do not bundle a
   font without a clear license. Record whether each family is installed or
   embedded, and verify the fallback in the browser before calling the typography
   final.
5. **Define spacing and shape.** Record the base spacing unit, slide padding,
   corner radius, border width, and shadow treatment. Prefer a small scale over
   arbitrary values.
6. **Describe imagery and icons.** State whether the deck uses photography,
   illustration, 3D, abstract texture, or no imagery. State whether icons are
   outline or filled, their stroke weight, and their visual weight relative to
   text.
7. **Describe motion.** Record duration, easing, and intensity only when the slide
   skill supports motion. Keep it optional; a deck can be still.
8. **Translate the tone.** Turn adjectives into concrete choices. For example,
   "calm and editorial" means generous whitespace, a restrained palette, a serif
   or humanist heading, and slow or no motion. "Energetic" means tighter spacing,
   stronger contrast, a bold sans heading, and one directional motion motif.
9. **Check contrast.** Body text must reach 4.5:1; large text and UI boundaries
   must reach 3:1. If the brand accent fails on the background, define an
   accessible accent variant and record the change. Do not change a brand color
   silently.
10. **Record sources.** Keep the reference URL, access date, and any supplied brand
    values. Do not save or copy reference assets into the deck.

## Template

Write `<deck-dir>/_slide-support/visual-brief.md` with this shape. Replace the
examples; keep the role names semantic.

````markdown
# Visual Brief

## Intent

- Audience:
- Purpose:
- Tone:
- Venue / contrast:
- Constraints:

## Tokens

```json
{
  "color": {
    "background": "#0b0d12",
    "surface": "#151922",
    "surface-alt": "#1e2430",
    "text": "#e8eaf0",
    "text-muted": "#a7afbf",
    "accent": "#f2b84b",
    "accent-contrast": "#111318",
    "border": "#2b3342",
    "success": "#4fb477",
    "warning": "#e0a33a",
    "danger": "#e06c75"
  },
  "type": {
    "heading": {
      "family": "Source Serif 4",
      "fallback": ["Georgia", "serif"],
      "weight": 700,
      "line-height": 1.15,
      "letter-spacing": "-0.01em"
    },
    "body": {
      "family": "Inter",
      "fallback": ["system-ui", "sans-serif"],
      "weight": 400,
      "line-height": 1.6
    },
    "mono": {
      "family": "JetBrains Mono",
      "fallback": ["ui-monospace", "monospace"]
    }
  },
  "space": {
    "unit": 8,
    "slide-padding": "72px"
  },
  "shape": {
    "radius": "12px",
    "border-width": "1px",
    "shadow": "none"
  },
  "motion": {
    "duration": "240ms",
    "easing": "cubic-bezier(0.2, 0.8, 0.2, 1)",
    "intensity": "low"
  }
}
```

## Contrast

| Pair | Ratio | Requirement |
| --- | --- | --- |
| text / background | 12.4:1 | AA |
| text-muted / background | 5.8:1 | AA |
| accent-contrast / accent | 8.1:1 | AA |
| border / surface | 1.8:1 | decorative |

## Imagery

- Use:
- Avoid:
- Cropping and aspect ratio:
- Color treatment:

## Icons

- Style: outline / filled
- Stroke width:
- Corner treatment:
- Size range:

## Do

- Add one concrete do item.

## Don't

- Add one concrete don't item.

## Accessibility

- Contrast exceptions:
- Alt-text policy:
- Focus and reduced-motion notes:

## Sources

- Reference: <URL> (accessed YYYY-MM-DD)
- Brand colors:
- Fonts and licenses:
- Availability / fallback:
````

## Mapping note

The brief stops at semantic roles. The slide skill maps them, for example:

- `color.accent` to its accent role;
- `type.heading` to its heading font role;
- `space.slide-padding` to its slide padding role;
- `shape.radius` to its card or surface radius.

Do not write the slide skill's variable names, class names, theme file, or markup
in the brief. If the slide skill has no matching role, report the gap instead of
inventing a renderer-specific workaround.

## Deriving a palette from one color

When the user supplies only a primary color:

1. Keep the supplied color as `accent`.
2. Choose a background and surface with a consistent temperature: tint or shade
   the accent's hue toward the intended neutral, rather than using pure black or
   white.
3. Pick `text` and `text-muted` for contrast against the background. Check both.
4. Choose `accent-contrast` as the readable foreground on the accent.
5. Use one low-contrast `border` and reserve semantic colors for meaning.
6. If the accent is too light or too dark for text, keep it for fills and define
   a darker or lighter accessible variant for text. Record which role uses which.

Do not build a full design system from one color. A deck needs a small, coherent
set of roles, not a palette generator.

## Reference-site pitfalls

- Dynamic sites may render a different palette after hydration. Wait for a stable
  frame and capture the screenshot you actually inspected.
- A site's accent may be used only for decoration. Check its contrast before using
  it for text.
- Gradients and imagery can hide the true surface color. Sample the flat areas,
  not the hero image.
- A site's font may be proprietary. Choose a close fallback and record the
  substitution.
- A screenshot is evidence of appearance, not a license to reuse the design.
  Extract principles and leave the assets behind.
