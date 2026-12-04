# ClipKeep — Visual Audit (Dec 4, 2026)

**Method:** a fresh CI simulation run of the current develop build
(v2.20.5 + permanent feed probe, GitHub Actions run #182, Dec 4, 2026;
suite green — "ALL 425 CHECKS PASSED"; probe report: 7/7 cards
rendered, placement verified: true), audited from the probe's own
screenshots (`panel.png`, `feed.png` — copies in `visual-audit/probe-dec4/`),
read against the drawn design renders (`readme-shots/panel-warm.png`,
`panel-themes.png`) and the visual code in `main.swift`
(PanelTheme tokens, bandColor palette, type scale).

**Scope limit, stated plainly:** the CI simulation renders ONE state —
the Warm theme, populated with 7 seeded clips, on a 1024×571 runner
window. The empty state, the Settings window, the three dark themes
as actually rendered, hover/pressed states and the ✓ Copied/Pasted
flashes are NOT covered by this method; where they appear below they
are judged from the drawings and the code, and marked as such.

**Verdict:** the panel's chrome (search → pills → filters → feed) is
clean, well-spaced and legible, and the theming system underneath is
real engineering (14 tokens × 4 themes). The visual debt is
concentrated in the cards: uneven heights, a colour system that
means two different things, band text that fails contrast, and a
default-theme accent that doesn't match the brand. None of it is
structural; all of it is fixable in small, safe passes.

---

## Findings (severity order)

### V1 — Cards render at uneven heights; full-height cards are mostly void
Probe frames from the Dec 4 run, same feed row: 300×286, 300×286,
300×286, 300×163, 300×152, 300×147, 300×131. Cards size to content
up to the cap, so the feed's bottom edge is ragged, and the three
full-height cards pin their footer to the bottom, leaving a large
blank middle (the "purge-pin" card is ~70% empty space; the Colour
card's swatch ends a third of the way down). Every clipboard app
Femi's users will compare against (Paste, Maccy, Raycast) uses a
uniform card height. **Fix:** one fixed card height for the feed
(the cap becomes the height), body text truncates with fade.
This also retires the whole class of height-cap fragility that
caused the v2.20.1–2.20.3 blank feed.

### V2 — The default theme's accent is Apple blue; the brand is orange
Warm (the default) sets `accent` to system blue (0, 0.478, 1):
selected pill, selection border, focus rings all render blue
(visible in both probe screenshots). The brand orange (#E4572E —
the README badge colour, the app icon's pushpin, the drawn hero's
selection) appears nowhere in the shipped chrome. The drawn
`panel-warm.png` — still the README hero — shows orange selection,
so the public face of the app promises a look the product doesn't
have. **Fix:** Warm's accent → the brand orange (Ember already
proves an orange accent works in this system); swap the README
hero for a real screenshot once V1 lands.

### V3 — Band colour means three different things, and band text fails contrast
`bandColor(for:)`: a Colour clip's band is the colour itself; a
Link/File/Image band is a fixed type colour (teal / blue / purple);
a Text band is one of 8 system colours hashed from the source app.
So purple can mean "image", "text from a purple-hashed app", or
"the clip is purple" — colour carries no reliable meaning, and two
adjacent Text cards from different apps can share a band colour
while two from the same app never differ. Separately, the band's
white text (type label + relative time, ~11 pt) fails WCAG AA
(4.5:1 for small text) on most bands — computed: white on
systemOrange ≈ 2.2:1, on the link teal ≈ 3.4:1, on systemBlue
≈ 4.0:1, on the image purple ≈ 4.1:1. `onBandTextColor` already
computes luminance but its 0.72 threshold keeps white on all of
these. **Fix:** lower the dark-text threshold to ≈0.5 (orange and
teal flip to dark text, ≈4.6:1+), and decide what the band encodes
— type OR source — and encode only that.

### V4 — Card footer meta text truncates
In the Dec 4 feed: "120 charact…" and "PNG · 48 ×…" — the meta
label loses to the fixed footer row (pin, Board ▾, meta, stack,
trash) inside 300 pt. **Fix:** drop the Board label to icon-only
when the meta text is long, or let the meta text shrink the Board
chip first; simplest: measure and hide "characters" → "chars"
before truncating the number itself.

### V5 — "in 0 seconds" on just-copied clips
The Colour card in both the Dec 2 and Dec 4 probe renders reads
"in 0 seconds": `RelativeDateTimeFormatter` phrases a clip whose
createdAt lands a fraction ahead of the render clock as future.
The drawn design says "just now". **Fix:** clamp — anything under
a second old (or in the future) renders "just now".

### V6 — Zero-count pills stay in the row
"Files 0" renders as a full pill in both probe runs. A filter that
can only ever show the empty state is visual noise in the primary
row. **Fix:** hide type pills whose count is 0 (keep All); the row
reflows cleanly.

### V7 — Image cards letterbox into dead space
The 48×48 probe image renders as a small black square centred in a
light-grey well, with the dimensions repeated below the well and
again (truncated) in the footer. The drawn design fills the card
width with the image. **Fix:** scale the image to fill the well
(aspect-fill, centre-crop) and drop the duplicate dimension text
under the well — the footer already carries it.

### V8 — Token sprawl (code hygiene, from the code read)
Corner radii in the UI take at least 11 distinct values (4, 5, 6,
7, 8, 9, 13, 14, 16, 18, 22) and the type scale clusters at
11–12.5 pt across ~40 call sites with weights doing the hierarchy
work. Nothing is visibly broken by this today; it's why small
inconsistencies (V4–V7) keep appearing one at a time. A radius +
type token pass (3 radii, 4 text styles) is a half-day cleanup
that makes the next visual change cheap. Fixed point sizes also
mean no support for larger accessibility text sizes in the panel —
worth a deliberate decision, given the app's accessibility-minded
user base.

---

## What's genuinely good (keep, and don't regress)

- **Chrome hierarchy.** Search (full width, descriptive placeholder
  "Search history, apps, text inside images…") → centred icon+count
  pills → centred filter chips → feed. Three rows, no clutter, and
  the avatar/overflow placement matches the drawing.
- **Selection is unmistakable** — 2 pt accent border, no ambiguity
  about which card ⌘-shortcuts target; the ⌘N badge sits in the
  band where the eye already is.
- **The Colour card** (swatch well + hex in the footer) is the best
  card in the set — clear, pretty, honest.
- **The theming system** — 14 tokens × 4 themes with hover/pressed
  washes and field states is a real design system for a one-file
  app; Ember and Lagoon in the drawn strip are distinctive without
  hurting legibility.
- **The app icon** — pinned notes in teal/white/orange on brown:
  ownable, readable at small sizes, and the source of the brand
  orange V2 asks the UI to honour.

## Recommended order
V5 + V6 (minutes each, no design risk) → V3 contrast half (one
constant) → V1 (the one real layout change; do it with the GVR
session 6 Part 2 feel check as its confirmation) → V2 (one token
+ README hero swap, pairs with the open real-screenshot item) →
V4, V7 (small card passes) → V8 (cleanup, whenever).

## Extending the simulation
The probe made this audit possible — one dispatch, real renders.
Two cheap additions would widen it: a second probe pass with an
EMPTY store (empty-state render) and a third with the Midnight
theme forced, so the next visual audit covers states this one
couldn't see.

---

## Status (updated Dec 4, 2026, after v2.20.6 shipped)
- **Probe film added Dec 4, 2026** (PR #30, merged to
  develop): every probe run now also records `panel.mp4`
  (66 scripted frames at 12 fps — hold, feed scroll out and
  back, Text pill, All pill) plus a `film-sheet.png` contact
  sheet, so motion bugs (indicator sweep, height swaps) are
  auditable from CI. Orientation verified by extracting
  frames locally (the encoder draws frames unflipped; a flip
  in the draw comes out upside down).
- **V5 FIXED in v2.20.6** — "just now" clamp (pure
  `relativeTimeIsJustNow`, pinned by tests). Confirmation =
  ROADMAP step 39.
- **V6 FIXED in v2.20.6** — zero-count pills hide (All and the
  selected pill exempt).
- **V3 — contrast half FIXED in v2.20.6** — band text now picks
  dark vs white by computed WCAG contrast per band colour
  (`bandPrefersDarkText`), not a fixed threshold. The semantics
  half (band encodes type OR source, not both) remains open.
- Still open: V1 (uniform card height), V2 (Warm accent → brand
  orange + README hero), V4 (footer truncation), V7 (image
  letterbox), V8 (token cleanup) — proposed order in the main
  report above; v2.21.0 card pass suggested for V1+V4+V7.
