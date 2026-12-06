# Chain-Breaker vector masters

These three SVG files are the authoritative source for the Snapgeist Chain-Breaker mascot (BRAND.md section 5, "Master asset preservation"). They were hand-traced from the owner-approved drawings, not reinterpreted:

- `chain_breaker_transparent_master_png.png`: the full character
- `chain_breaker_simplified_icon_png.png`: the small-size icon

Every PNG, ICO, favicon, banner and social image must be exported from these files with a documented, repeatable export. Never edit an export by hand. If the character or a colour changes, change it here and export everything again.

## Files

| File | What it is | Use |
| --- | --- | --- |
| `chain-breaker-full.svg` | The full character: sheet ghost with face, folds and shading, the right-side nub, the wavy hem, and the broken chain (upper piece and fallen C-link) leading to the ball. 1024 × 1024 viewBox, transparent, with the same framing as the reference drawing. | Marketing art, About dialog, icon sizes of 48 px and up (crop tighter at export; the master keeps the reference framing) |
| `chain-breaker-silhouette.svg` | Ghost only, with no chain, ball, folds or shading. Traced from the owner's simplified icon drawing and scaled so the ghost fills about 85% of a 1024 square. The outline is 28 units, against about 20 in the drawing, so it holds up at small sizes. | Icon sizes below 48 px (40, 32, 24, 20, 16) |
| `chain-breaker-mono.svg` | The silhouette geometry in one colour, `currentColor`. The ghost is solid; the eyes, brows and smile are knocked out through a mask, and the irises are solid islands inside the eye holes. | Monochrome, light/dark taskbar, Windows high-contrast. Set `color` on the host (inline SVG), or substitute the colour at export. |

Named groups: `body` (with `nub`, `shading`), `folds`, `face`, `chain` (`chain-upper`, `chain-lower`) and `ball` in the full master; `ghost`, `body` and `face` in the silhouette and mono masters. None of the files contain raster images, filters, glow, text or external references.

## Colours

The full and silhouette masters use the colours sampled from the owner's drawing. They follow `snapgeist-design/references/tokens.md`, "Mascot artwork colors": *reproduce the drawing's own colours and do not correct them toward the palette until the owner rules on it.*

| Role | Name used here | Hex | Nearest brand token |
| --- | --- | --- | --- |
| Outline, smile, underside, chain outline | Drawing navy | `#22324C` | Deep navy `#0A1630` |
| Eye shapes | Eye navy | `#1F304E` | Deep navy `#0A1630` |
| Irises, ball seam glow | Drawing cyan | `#59EDF7` | Electric blue `#1EC8FF` |
| Sheet | White | `#FFFFFF` | Spectral white `#F4F8FF` |
| Sheet shading | Sheet shade | `#D0D9E2` | none |
| Fold lines | **Fold grey** | `#9AA3B1` | none |
| Brows (full figure only; navy in the icon drawing) | Brow grey | `#8A96A4` | none |
| Chain faces / highlights | Link slate / Link highlight | `#4F6688` / `#9AD8F2` | none |
| Ball body / collar / front face | Ball slate / Ball collar / Ball face | `#415881` / `#30415D` / `#3A5070` | none |
| Ball rim highlight | Rim light | `#9AD8F2`, `#6F9CC0` | none |

Every colour is set once, in a CSS class in the full master's `<style>` block, or as a fill or stroke on a group in the silhouette. Swapping to the approved palette (outline `#0A1630`, irises `#1EC8FF`, sheet `#F4F8FF`) is a one-line change per colour. Make that change only after the owner decides.

On a deep navy ground the drawing navy outline (about 1.4:1) and the ball almost disappear, and the white sheet carries the silhouette. This is a known property of the drawing (tokens.md). Do not fix it by adding a rim light or glow to the masters.

## Export rules

- Export PNGs from the SVGs at the target pixel size. Do not downscale a 1024 PNG. Build ICOs (16, 20, 24, 32, 40, 48, 64, 256) from those per-size PNGs: `chain-breaker-silhouette.svg` for sizes below 48 px, `chain-breaker-full.svg` for 48 px and up (cropped to the character), and `chain-breaker-mono.svg` for monochrome.
- BRAND.md section 4: check every size by hand at 100%, 150% and 200% on light and dark taskbars. A size that fails uses the next simpler variant. At 16 px the coloured silhouette on a white taskbar is weak, because the outline is under 1 px and the white body merges with the ground. The mono variant reads better there.
- Marketing glow around the eyes is not part of any master. Add it only in a marketing composition, and only around the eyes.

## Previews

`previews/` holds the renders from these exact files. Edge headless at device scale 1 rendered the SVGs, and System.Drawing cropped the small sizes. These PNGs are review evidence, not production exports:

- `full-1024-navy.png`, `full-1024-white.png`, `full-48-navy.png`, `full-48-white.png`
- `silhouette-1024-white.png`, `silhouette-{16,24,32,48}-{navy,white}.png`
- `mono-1024-{white,navy}.png`, `mono-{16,32}-{white,navy}.png`
- `compare-full-reference-vs-master.png`: the reference (left, with grid) beside the master (right)
- `compare-full-outline-diff.png` and `compare-silhouette-outline-diff.png`: dark-line overlays against the reference drawings. Black means both have a dark line, red means only the reference does, and blue means only the master does.
