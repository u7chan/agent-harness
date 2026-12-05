# Assets

Prepare only the assets the deck needs, record where each came from, and leave the
renderer's embedding rules to the slide skill.

## Choose the asset type

Use the lightest source that carries the meaning:

- Existing licensed asset: use it first. Record the source and license.
- Code-native SVG: icons, diagrams, arrows, simple shapes, and anything that must
  stay crisp or inherit color.
- Image generation: a raster visual that adds meaning, such as a hero image,
  concept illustration, texture, portrait, or scene.
- CSS or the slide skill's own layout primitives: backgrounds, dividers, cards,
  and geometric decoration.

Do not use image generation for icons, charts, diagrams, text, or simple shapes.
Do not generate an image when a photograph or illustration is already available
and licensed.

## Images

1. Define the asset's role, aspect ratio, crop-safe area, and style in the visual
   brief before generating anything.
2. Use the harness's image-generation skill or tool. Follow its rules for auth,
   transport, retries, save paths, and transparency; do not duplicate them here.
3. Write a prompt that covers subject, composition, medium, lighting, palette,
   texture, mood, and aspect ratio. Add "no text, no logos, no watermarks" when the
   deck will overlay its own text.
4. Generate one asset per need. Do not generate variants unless the user asked for
   them. Keep a consistent style suffix across a set, for example the same medium,
   lighting, and color treatment.
5. Save under `<deck-dir>/assets/images/` with a descriptive lowercase kebab-case
   name. Use a sibling version suffix such as `-v2` instead of overwriting.
6. Inspect the result before using it: dimensions, crop, transparency, artifacts,
   unintended text, logos, and hands or faces when relevant. If it contains
   unwanted text or branding, do not use it.
7. Record the prompt, tool, date, dimensions, and usage or license note in
   `<deck-dir>/assets/manifest.md`.

If generation fails, the quota is exhausted, or the result is unsuitable, report
it and use a placeholder or an existing asset. Do not retry automatically, switch
tools, or claim the asset exists.

## SVG icons

Author the SVG directly. Do not send icons through image generation.

- Use a `viewBox` of `0 0 24 24` unless the icon needs another grid.
- Use `fill="none"`, `stroke="currentColor"`, and a consistent `stroke-width`
  (1.5 or 2 is typical). Use `stroke-linecap="round"` and
  `stroke-linejoin="round"` consistently.
- Match the brief's icon style. Do not mix outline and filled icons in one set.
- Keep a small, coherent set. Reuse an icon instead of drawing a near-duplicate.
- Decorative icons: `aria-hidden="true"`. Meaningful icons: `role="img"` and a
  `<title>` that names the meaning.
- Do not include external references, scripts, embedded raster images, or fixed
  colors that bypass the palette.
- When an icon inherits the deck's color through `currentColor`, inline the SVG.
  A `data:` URI or `<img>` reference renders as a separate document and does not
  inherit `currentColor`; use it only for a self-contained SVG whose colors are
  already set from the brief.
- For single-file HTML, inline the SVG when the slide skill's builder does not
  embed external image files. Otherwise save under `<deck-dir>/assets/icons/`
  and use the renderer's supported reference method. Confirm the rendered color.
- Check the icon at small and large sizes, aligned with text, and against the
  surface color. A stroke that disappears at 16px is not usable.

## Asset manifest

Write `<deck-dir>/assets/manifest.md` whenever the deck gains a runtime asset.

```markdown
# Asset Manifest

| File | Role | Source | License / attribution | Notes |
| --- | --- | --- | --- | --- |
| `images/hero.png` | Title background | Generated | Project asset | Prompt: ...; 1920×1080 |
| `icons/flow.svg` | Process icon | Original SVG | Project asset | 24×24, stroke 1.5 |
| `images/team.jpg` | Team slide | User-supplied | Licensed by user | Cropped 16:9 |
```

- Use the path relative to `<deck-dir>/assets/`.
- Record the source URL, license, and attribution requirement when the asset is
  not original or generated for this deck.
- For generated images, keep enough of the prompt to reproduce the direction, not
  a full prompt archive.
- For user-supplied logos, record that they are used as-is and note any clear-space
  or color constraints.
- Do not claim a license you have not checked.

## Naming and placement

```text
<deck-dir>/assets/
  images/
    hero.png
    concept-flow-v2.webp
  icons/
    flow.svg
    security.svg
  manifest.md
```

- Lowercase kebab-case, no spaces, no dates unless the date is part of the meaning.
- Keep the extension truthful. Do not rename JPEG bytes to `.png`.
- Do not overwrite an existing file. Add a version suffix or ask which asset to
  replace.
- Keep temporary downloads, rejected generations, and screenshots outside the
  repository.

## Licensing and provenance

- Do not copy reference-site images, illustrations, logos, or fonts into the deck.
- Do not use an image or font whose license you cannot state.
- Do not recolor a supplied logo unless the brand guidelines allow it.
- Do not generate a real person's likeness, a trademark, or a recognizable brand
  asset without the right to do so.
- When in doubt, use a neutral original asset or report the gap.
