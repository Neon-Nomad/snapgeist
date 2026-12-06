# Snapgeist Brand Guidelines

Owner decisions recorded 2026-11-26. Product-level naming and claims rules also appear in [PRODUCT.md](PRODUCT.md).

> **Status:** the Chain-Breaker drawing the owner supplied on 2026-12-06 ([docs/brand/chain-breaker-2026-12-06.png](docs/brand/chain-breaker-2026-12-06.png)) is the approved character. It replaces the 2026-11-26 concept sheet ([docs/brand/concept-sheet-2026-11-26.png](docs/brand/concept-sheet-2026-11-26.png)), which is kept as history only. Do not ship the concept sheet, crop it into icons, or reuse its rendered lettering. The new drawing is an interim raster master; SVG vector masters still have to be drawn from it.

## 1. Names and lines

| Element | Text | Where it is used |
| --- | --- | --- |
| Official brand | **Snapgeist** | Logo wordmark, legal and copyright lines |
| Descriptive product name | **Snapgeist Backup** | Window and installer titles, store listings, website title, everyday references |
| Product descriptor | **Free backup and recovery for Windows.** | Under the logo, website title, store listings |
| GitHub repository description | **Windows backup shouldn't be scary. Neither should the price. Free, open-source backup and disaster recovery built to replace Macrium Reflect, AOMEI Backupper and EaseUS Todo Backup. Whole-disk imaging, encrypted backups and system recovery. Free forever. No ball and chain included.** | GitHub only |
| Hook line | **Windows backup shouldn't be scary. Neither should the price.** | README and website openers, social posts |
| Primary marketing slogan | **Free forever. No ball and chain included.** | Website hero, README banner, social preview, release announcements |
| Secondary tagline | **Remember me.** | Optional marketing use; never required in a logo or product lockup |

Rules:

- "Snapgeist" never appears alone without context. The word "Backup" or the descriptor must accompany it, because the name alone can read as a photo or ghost-camera app.
- "No ball and chain included" carries two meanings: no subscription, account or license holding you down, and chainless snapshots with no fragile full/incremental chains. Both must remain true of the product.
- "Remember me." is optional because, out of context, it can read like a sign-in checkbox. Use it only where the mascot or the backup context makes the meaning clear.
- Technical identifiers do not change: `snapgeist.exe`, `SNAPGEIST_*` and the `snapgeist.adimg` format ID.

## 2. Mascot: the Chain-Breaker

The single official mascot is a friendly, confident white sheet ghost with a dark navy outline, glowing electric-blue eyes and a small smile. A broken chain trails from its hem to a ball it has left behind (approved 2026-12-06; this replaces the earlier waving-hand-and-wrist-cuff design).

- There is no secondary mascot, old man, lantern or keys.
- The expression stays friendly and confident, never spooky, menacing or comic-horror.
- The broken chain and ball are part of the full mascot. It is dropped only in the small-size silhouette (see section 4).
- **Character consistency:** all future artwork (illustrations, icons, merchandise, release art, including AI-assisted drafts) uses the approved Chain-Breaker character as defined by the 2026-12-06 drawing and, once they exist, the vector masters drawn from it. No artwork may introduce a newly interpreted ghost with a different face, shape, proportions or accessories. Drafts that drift from the character are rejected or redrawn from the masters.

## 3. Two visual treatments of one brand

### Marketing identity

The marketing identity is used on the website, the GitHub README, promotional material and release announcements.

- Full-color, expressive Chain-Breaker illustrations with a strong, recognizable personality.
- Palette: spectral white, electric blue and deep navy.

### Application identity

The application identity is used inside the Windows app, installer and system icons.

- Professional, Windows-native Fluent design (see "Interface design requirement" in PRODUCT.md).
- Flatter, simplified versions of the same mascot, with no glow or neon effects.
- No unnecessary splash screen and no decorative animation.
- Monochrome variants for system light and dark modes and high-contrast themes.

### Palette

Approved 2026-11-26.

| Role | Name | Value |
| --- | --- | --- |
| Primary light | Spectral white | `#F4F8FF` |
| Accent | Electric blue | `#1EC8FF` |
| Background (marketing) | Deep navy | `#0A1630` |

The application UI follows the Windows system accent and theme colors. Brand colors appear in the app only in the icon and the About dialog.

## 4. Icon rules

| Size | Artwork |
| --- | --- |
| 48 px and above | Full ghost with broken chain, subject to legibility testing at actual pixel size |
| Below 48 px (40, 32, 24, 20, 16) | Ghost-only silhouette, no chain |
| Monochrome | Single-color ghost for light, dark and high-contrast backgrounds |

Each size is hand-checked at 100%, 150% and 200% display scaling on light and dark taskbars. A size that fails legibility uses the next simpler variant.

## 5. Production asset requirements

None of these exist yet.

- [ ] SVG vector master artwork (full mascot, silhouette, monochrome).
- [ ] Transparent PNG exports at all required sizes.
- [ ] Multi-resolution Windows `.ico` (16, 20, 24, 32, 40, 48, 64, 256 px) built from the masters.
- [ ] GitHub repository avatar (square).
- [x] GitHub README banner (1280 × 420, approved 2026-12-06).
- [ ] GitHub social preview image (1280 × 640).
- [ ] Website logo and favicon (SVG plus ICO/PNG fallbacks).
- [ ] Light- and dark-background variants of every lockup.
- [ ] Properly licensed typography, with the license recorded beside the font files.
- [ ] Pixel-size legibility test results recorded for every icon size.

**Master asset preservation:** keep one authoritative set of vector masters (for example `assets/brand/masters/`) under version control. Every production asset (PNG, ICO, banners, favicon, social images) is derived from those masters by a documented, repeatable export, never edited independently. A change to the character or palette is made once in the masters and re-exported everywhere.

**Accessibility:** verify contrast for interface text, icons and controls independently of the marketing palette. Application UI meets WCAG 2.2 AA: 4.5:1 for normal text, 3:1 for large text, icons and control boundaries. It is checked in light, dark and Windows high-contrast themes. The brand palette does not override system theme colors where that would reduce contrast. Marketing pages meet the same text-contrast minimums.

Typography rule: all marketing text is set in real, licensed fonts and rendered accurately. It is never generated as part of an AI illustration. Illustrations contain no lettering, and wordmarks and slogans are composed separately.

## 6. Claims and badges

Advertise only what has passed its release qualification gate (PRODUCT.md, shared-engine design release gates).

| Claim or badge | Allowed when |
| --- | --- |
| Open source, Free forever, No subscription, Windows | Now |
| Disk imaging, system recovery, whole-disk restore | Whole-disk recovery qualification is complete, including a restored Windows system that boots with independently verified data integrity |
| Verified or boot-tested backups ("proof of restore") | Real VM boot receipts ship |
| SSD migration or cloning | The cloning and boot-repair release gate passes |
| Rescue USB / NVMe / RST support | The rescue-media gate passes on real hardware |
| Drive health | The drive-health acceptance criteria pass |

Whole-system recovery qualification passed on 2026-11-26 in a virtual machine ([QUALIFICATION.md](QUALIFICATION.md)). The "Disk Imaging" and "System Recovery" claims may now be used, provided any detailed claim stays within the tested scope and does not imply physical-hardware, NVMe/RST or BitLocker support. "Verified" or "boot-tested backups" still waits for Proof of Restore inside the product.

## 7. Priority

Brand production is scheduled work, not current work. It must not interrupt whole-disk recovery qualification or change engineering priorities.

## 8. Approval log

- 2026-11-26: names, descriptor, slogan, optional tagline, mascot and the two visual treatments approved.
- 2026-11-26: palette approved (Spectral White `#F4F8FF`, Electric Blue `#1EC8FF`, Deep Navy `#0A1630`). 20 px and 40 px icon sizes approved, using the silhouette without the chain.
- 2026-11-26: character consistency, master asset preservation and accessibility requirements added.
- 2026-12-06: GitHub repository description and hook line approved (the description names Macrium Reflect, AOMEI Backupper and EaseUS Todo Backup).
- 2026-12-06: primary slogan changed to "Free forever. No ball and chain included." (replaces "No chains attached").
- 2026-12-06: owner-supplied Chain-Breaker drawing approved as the mascot (ghost with broken chain and ball), replacing the concept-sheet character. README banners supplied in dark, light and compact versions.
- 2026-12-06: README states "Not ready for download yet" until the first release is published.
- 2026-12-06: SVG vector masters drawn from the approved drawing (`assets/brand/masters/`: full, silhouette, monochrome). The mascot keeps the drawing's original colors (outline `#22324C`, irises `#59EDF7`, white sheet); they are not snapped to the palette.
- 2026-12-06: typefaces approved: Gabarito (wordmark, headlines, slogan) and Atkinson Hyperlegible Next (body), both SIL OFL 1.1, licenses stored beside the font files.
- 2026-12-06: README banner size 1280 x 420 (a deliberate change from the 1280 x 640 in section 5); social preview 1280 x 640; a thin flat keyline (`#6C7FA6`) around the mascot on dark grounds.
