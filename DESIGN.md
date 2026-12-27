---
name: Beatgrid
description: The working DJ's booth for library curation and set-craft — always dark, cockpit-dense, warm-accented
colors:
  base: "#0b0c10"
  rail: "#0e0f15"
  surface: "#11131a"
  surface-2: "#131520"
  input: "#15171f"
  deep: "#0d0e14"
  pill: "#1b1d26"
  ink: "#eef0f5"
  ink-secondary: "#c4c7d0"
  ink-muted: "#9498a6"
  ink-faint: "#7d818c"
  ink-disabled: "#3a3d48"
  border-subtle: "rgba(255,255,255,.06)"
  border-soft: "rgba(255,255,255,.08)"
  border-strong: "rgba(255,255,255,.10)"
  focus-ring: "#8b7bf0"
  primary: "#8b7bf0"
  primary-deep: "#6c5ce7"
  primary-soft: "#a594f5"
  amber: "#ffb020"
  amber-deep: "#e08e00"
  green: "#5ad1a0"
  green-deep: "#2f9e76"
  info: "#2d9cff"
  coral: "#ff5d6c"
  coral-soft: "#ff8d97"
  violet-pink: "#c08bf0"
  gold: "#f5c518"
  neutral-none: "#7d818c"
  white: "#ffffff"
  black: "#000000"
typography:
  hero:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "28px"
    fontWeight: 600
    lineHeight: 1.25
  title:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "22px"
    fontWeight: 600
  heading:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "18px"
    fontWeight: 600
  body:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "12px"
    fontWeight: 400
    lineHeight: 1.5
  caption:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "10px"
    fontWeight: 400
  label:
    fontFamily: "Space Grotesk, system-ui, sans-serif"
    fontSize: "10px"
    fontWeight: 600
  numeral:
    fontFamily: "IBM Plex Mono, monospace"
    fontSize: "25px"
    fontWeight: 600
    lineHeight: 1
  scale:
    micro-2: "8px"
    micro: "9px"
    chip: "9.5px"
    caption: "10px"
    caption-plus: "10.5px"
    body-sm: "11px"
    body: "12px"
    body-lg: "13px"
    wordmark: "15px"
    heading: "18px"
    title: "22px"
    hero-sm: "24px"
    numeral: "25px"
    hero: "28px"
rounded:
  xs: "5px"
  sm: "7px"
  md: "9px"
  lg: "11px"
  xl: "12px"
  2xl: "14px"
  full: "9999px"
components:
  button-primary:
    backgroundColor: "{colors.primary-deep}"
    textColor: "{colors.white}"
    rounded: "{rounded.md}"
    padding: "6px 12px"
  button-quiet:
    backgroundColor: "{colors.input}"
    textColor: "{colors.ink-muted}"
    rounded: "{rounded.md}"
    padding: "6px 10px"
  input:
    backgroundColor: "{colors.input}"
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
    padding: "8px 12px"
  kpi-card:
    backgroundColor: "{colors.surface}"
    rounded: "{rounded.xl}"
    padding: "13px 15px"
  nav-item-active:
    backgroundColor: "rgba(139,123,240,.12)"
    textColor: "{colors.primary}"
    rounded: "{rounded.lg}"
    padding: "8px 10px"
---

# Design System: Beatgrid

## Overview

**Creative North Star: "A Cabine"**

Beatgrid is the DJ's booth in the middle of a set: a dark room, an instrument
panel, meters glowing. Every screen is lit the same way — near-black surfaces
(`base` → `rail` → `surface`), hairline separations, and small pools of colored
light where information lives. The library is the record crate in that half-dark;
the Discotecagem console is the mixing desk itself. There is no daytime mode and
no neutral corporate skin: the app is always the booth.

The voice is technical with warmth. Precision comes from cockpit density —
micro-typography from 8 to 13px, monospaced numerals, chips that read at a
glance — and the warmth comes from the palette itself: the amber, coral, and
gold of the forró world glowing against ultraviolet. This is a professional tool
for a working DJ, adult and exact, but it is not cold; the colors carry the
music's temperature.

Controls are instrumental and recessed: they serve the data, never compete with
it. Confirmed visual rejections (posture, not taste): no light theme, no
gradient text, no decorative emoji, no cutesy microcopy, no toy-rounded corners.
Generator-default UI is a defect here even when no rule names it.

**Key Characteristics:**
- Always dark; depth by surface tone and hairline, almost never by shadow
- Cockpit-dense micro-typography (8–13px core) with mono for every measurement
- Accents are semantic booth lights, tinted low (9–15%) until the moment of commitment
- One committed world across screens; the console (Discotecagem) is its most physical expression

## Colors

Booth light on dark metal: a violet brand glow, with the warm stage colors of
forró — amber, coral, gold — doing the semantic work.

### Primary
- **Ultravioleta da Cabine** (`primary` #8b7bf0, deep #6c5ce7, soft #a594f5):
  the brand light. Active nav, selected/playing states, the one loud button per
  view, the logo tile gradient (145deg, deep → primary), 9–10 ratings, the MPB
  folder, the "style" fader channel.

### Secondary
- **Âmbar de Palco** (`amber` #ffb020) and **Âmbar Profundo** (`amber-deep`
  #e08e00): attention and harmony. Medium confidence, 5–6 ratings, audit flags,
  Camelot keys (major = amber, minor = amber-deep), the Forró and Forró Clássico
  folders, the "bpm" fader channel.

### Tertiary
- **Verde VU** (`green` #5ad1a0, deep #2f9e76): confirmation and health — high
  confidence, 7–8 ratings, selection ("Marcar"), the → in before/after rows, the
  "respiro" arc, the "intensity" channel.
- **Coral de Clip** (`coral` #ff5d6c, soft #ff8d97): danger and absence —
  destructive actions, no-match/low confidence, 0–4 ratings, loudness spikes,
  the "rating" channel.
- **Token names are utility names.** Every key in the frontmatter above is the
  exact suffix of its `@theme` token, so `colors.x` always means `text-x`/`bg-x`.
  Renaming one without the other is how a class silently renders nothing.
  One exception you must know: **`text-base` is a font size, not a colour.**
  Tailwind owns that name for 1rem, so it wins the namespace — writing
  `text-base` for the near-black background quietly turns 11px text into 16px.
  Use `bg-base` freely; for the colour as text, write the literal.
- **Azul de Monitor** (`info` #2d9cff): informational cool — the "harmony"
  channel, the Forró In The Light folder. Its utility is `text-info`/`bg-info`,
  not `text-blue`: the frontmatter key and the `@theme` token must carry the
  same name, or a class that looks right compiles to nothing.
- **Ouro de Crate** (`gold` #f5c518): the rare-gem star (Selo Ouro). The star
  uses the shared heroicon family, as do play/pause, check, add and close
  actions. Icon-only controls carry an accessible name and toggle state when
  applicable; mathematical and music-data symbols remain text.
- **Violeta-rosa** (`violet-pink` #c08bf0): the Forró MPB folder blend.

### Neutral
- **Ink ramp** (#eef0f5 → #c4c7d0 → #9498a6 → #7d818c → #3a3d48): text
  hierarchy, from primary copy down to disabled.
- **Surface ramp** (#0b0c10 base → #0e0f15 rail → #11131a surface → #131520
  surface-2 → #15171f input → #1b1d26 pill; #0d0e14 deep for recesses): layering
  is tonal, one step per level.
- **Hairlines** (white at 6% / 8% / 10%): all separation. **Sem Match**
  (`neutral-none` #7d818c): the "no data" chip tint; its small label uses
  `ink-muted` for legibility on the compounded surface. Selected violet chips
  use `primary-soft` when their stronger tint would otherwise reduce contrast. Scrims are black at 40–55%.

### Named Rules
**The Readable-In-The-Dark Rule.** Every text tone clears WCAG AA (4.5:1) on
the surfaces it lands on: `ink` 15.7, `ink-secondary` 11.0, `ink-muted` 6.5,
`ink-faint` 4.8. `ink-faint` was `#5f636f` and measured 3.09 — it is the tone
of the labels that orient the eye ("COLEÇÃO", column headers), so in a dark
booth at 10px it was the first thing to disappear. It now shares its value with
`neutral-none` on purpose: one fewer near-duplicate grey. `ink-disabled`
(#3a3d48, 1.7) is the one exception, and only because WCAG exempts inactive
controls — never use it for text a working DJ has to read.

**The Loud-Button Rule.** A filled primary button is `primary-deep` with white
text (4.86:1), never `primary` (3.39:1 — the loudest action was the least
legible text on the screen). Tinted and outlined controls keep `primary` for
borders and glyphs, where contrast is carried by the text colour itself.

**The Booth-Light Rule.** An accent is a lamp on a dark desk: fills at 9–15%
alpha (`color-mix` or `/10`–`/15`), borders at 23–50%, full color only for
text/glyphs and moments of commitment. The `.bg-token-chip` / `.bg-folder-badge`
helpers (`--c` + `color-mix`) are the canonical recipe — new chips reuse them
instead of inventing bg/border pairs.

**The One-Meaning Rule.** Every accent already carries semantics (green =
confirm/high, amber = attention/harmonic, coral = danger/low, primary =
brand/active/excellent, gold = rare). Never decorate with a semantic color; the
Format helpers (`folder_color/1`, `rating_color/1`, `confidence_color/1`,
`dimension_color/1`) are the palette's meaning in code — reach for them first.

**The Always-Dark Rule.** There is no light theme, and nothing left that could
produce one: daisyUI is gone, and `color-scheme: dark` on `html, body` keeps
even native chrome (scrollbars, form controls, caret) in the booth. The theme
used to follow the OS through a toggle no screen ever rendered, so a Mac in
light mode restyled the flash toasts inside an otherwise dark app. Every pixel
is now the Beatgrid palette — there is no second design language to fall back
to, and none should be added.

**The No-Near-Miss Rule.** A color that is *almost* a token is drift, not a
shade. `#7a7a85` shadowed `neutral-none` and `#8b5cf6` (Tailwind's violet)
posed as `primary` in a `var()` fallback — both are gone. When a value needs to
be near an existing token, use the token.

## Typography

**Display/Body Font:** Space Grotesk (with system-ui, sans-serif)
**Mono Font:** IBM Plex Mono (with monospace)

**Character:** a geometric grotesk with just enough quirk to stay human — the
"technical with warmth" voice in letterform. The mono grounds every measurement;
together they read like a well-labeled instrument panel.

### Hierarchy
- **Hero** (600, 24px → 28px at `sm`, tight leading): the track page title only —
  the one place a name gets stage lighting.
- **Title** (600, 22px): every page header ("Biblioteca", "Painel").
- **Heading** (600, 18px): modal and section titles ("Critérios de montagem").
- **Body** (400–500, 11–13px): the workhorse band, and the one band with named
  utilities — `text-caption` (10px), `text-body-sm` (11px), `text-body` (12px),
  `text-body-lg` (13px), defined in `@theme`. 12px is the default row text;
  13px for emphasized rows and nav items; 11px for secondary row text.
- **Caption** (400, 10–10.5px): metadata under titles, KPI sublines.
- **Label** (600–700, 9–10px, uppercase, tracked 0.025–0.18em): section labels,
  chip text (9.5px), table headers, console micro-labels. Wider tracking as the
  size shrinks.
- **Micro** (600–700, 8–9px): the console's smallest annotations.
- **Numeral** (600 mono, 25px, leading 1): KPI values. All data — BPM, key,
  LUFS, dB, m:ss, counts — is IBM Plex Mono at its context's size, with
  `tabular-nums` wherever values align in columns.

### Named Rules
**The Mono-Data Rule.** If it is a measurement, it is mono. No exceptions: a
BPM in Space Grotesk is a defect.

**The Cockpit-Type Rule.** Interface text lives in the 8–13px band. Sizes ≥15px
are identity moments only: the wordmark (15px), headings (18px), page titles
(22px), KPI numerals (25px), the track hero (24/28px). Nothing else earns them.

**The Reading-Distance Exception.** One surface is not read at desk distance:
Modo Viagem, the fullscreen overlay the DJ glances at from across the booth. It
runs its own display tier — 48px now-playing title, 24px artist, 30px mono
countdown, 20px next track, 18px action keys — using Tailwind's stock steps
(`text-5xl`, `text-3xl`, …). That is deliberate, not drift: judge it by whether
it reads at three metres, and do not normalize it into the cockpit band. No
other screen may borrow this tier.

**The Named-Step Rule.** A semantic type class only exists if `@theme` defines
it. Tailwind compiles an undefined token to *nothing* — no error, the element
just inherits — which is how `text-body*`/`text-caption` shipped dead for ~313
uses and `text-h2` for one. `test/beatgrid_web/design_tokens_test.exs` now
fails on any `text-*` class that resolves to nothing.

Every page title is the Title step (22px) — Resgate and Discotecagem were 17px
until they were normalized. 18px covers both section/panel headers and compact
stat numerals (the Painel's status pills).

## Layout

A fixed left rail (216px, `rail` background, right hairline) carries grouped
navigation — Coleção / Curadoria / Sets e palco / Sistema — and collapses to 88px
(`data-nav=collapsed`, applied before paint, reduced-motion-aware width transition;
collapsed items keep short readable labels). The sticky global player clears the
workspace through `--workspace-player-reserve`; an idle contained workspace
reclaims the reserved space.

**Target screens.** Beatgrid runs on the DJ's computer and on a Steam Deck. Design
and check at 1280 × 720, 1280 × 800 (Steam Deck) and a larger computer window
(1440 × 900, 1920 × 1080). A phone is not a target: no phone layout, no phone check.

**Notebook workspace.** The reference viewport is 1280 × 720 CSS px. Opt in
with `<.app_shell viewport>` only when the whole page is composed for the bounded workspace. The `desk:` variant starts at
64rem width and 36rem height; below those boundaries the page keeps its normal
flow. A desktop workspace has persistent task controls, `min-height: 0` and
independently scrollable lists or detail panes. Do not hide overflow to make a
page appear to fit: a primary action must be reachable without moving the
document, while longer content remains reachable in named panels, tabs or native
disclosures. Keep navigation and player clearance visible; test long states,
keyboard focus and an active player. Avoid shrinking the typography or tap
targets to make the layout fit.

Pages are single-column operational surfaces: `mx-auto max-w-[1600px] px-6
py-5/6` for dense screens (library, console), `max-w-[1100px]` for focused ones.
Spacing rides the stock Tailwind 4px grid at booth density: `gap-1.5`–`gap-3`
between row elements, 13–15px card padding, `px-2 py-1` – `px-3 py-2` control
padding. The `sm:`/`lg:` adjustments serve a narrow window on the computer, not a
phone.

**The Title-Never-Yields Rule.** In a data table, the flexible column is the one
you actually read, so it gets a floor and the *expendable* columns leave first.
The library grid (`.lib-grid` in `app.css`, shared by header and rows) keeps the
track title at `minmax(160px, 1fr)` and drops the energy bar and the gain hint
below 1400px, where the wide template's 872px no longer fits beside the rail and
filters (511px of fixed chrome). The breakpoint is a custom `wide` variant, not
Tailwind's `xl` — 1280px is 100px too eager and pushes the last column off
screen. Do not reach for `overflow-x` on a table wrapper: it forces
`overflow-y: auto` on the same box and clips every row popover inside it.

## Motion: the Cabine answers

Motion is technical and tactile, not decorative. The navigation spine grows toward
its active state; a new task body travels 6 px from its control; a mounted popover
arrives over 4 px; a sheet reveals without moving its controls; the global player
rises 12 px on its first appearance. Feedback runs at 110 ms, disclosures at 160 ms,
context and rail at 200 ms, player at 220 ms, sheet at 240 ms and notice exit at
100 ms. `--motion-standard` is for in-place feedback, `--motion-out` for arrivals,
and `--motion-in` for short exits (in `assets/css/tokens.css`).

Use `booth-feedback` for small control cues, `booth-press` only on discrete actions,
`booth-context` for the newly selected task content, `booth-disclosure` for an
actually mounted popover, `booth-panel` on direct content of native details, and
`booth-sheet` on a revealed overlay. An ongoing playback value, progress count,
list row broadcast or LiveView patch must not replay an entrance. Never transform
an independently scrolling pane or the ancestor of a fixed control. Keep the
player and short-window layout geometry usable while the transition runs.
All decorative travel is opt-in under `prefers-reduced-motion: no-preference`;
selection, focus and press feedback remain legible without it. The interface
never waits for motion to finish before handling an action.

## Elevation & Depth

Flat plus hairline. Depth is conveyed by the surface ramp (one tonal step per
layer) and 1px white hairlines at 6–10% — not by shadows. The app's few shadows
are reserved and named:

### Shadow Vocabulary
- **Elevated** (`box-shadow: 0 12px 32px rgba(0,0,0,.5)`): modals and popovers —
  the only "floating" surfaces.
- **Primary glow** (`box-shadow: 0 4px 14px rgba(139,123,240,.35)`): the single
  amplified CTA (e.g. the track page's play pill).
- **Logo glow** (`box-shadow: 0 6px 18px rgba(108,92,231,.45)`): the brand tile
  in the rail. Not a general-purpose glow.
- **Console recess** (`box-shadow: inset 0 1px 3px rgba(0,0,0,.6)`): the inside
  of physical controls (fader channels). Inset only; reserved for the console's
  instrument feel.

### Named Rules
**The Keyboard-Leaves-a-Mark Rule.** `:focus-visible` draws a 2px ring in
`focus-ring` (#8b7bf0, opaque) at 2px offset, declared once in `app.css`. The
ring is opaque on purpose: at 50% alpha the same violet composites toward the
near-black surface and measures 2.27:1, under the 3:1 WCAG 1.4.11 asks of a
non-text indicator. Opaque it measures 5.5:1.
A mouse click stays silent; keyboard travel always shows. Never write
`focus:outline-none` without putting something visible in its place — that
class fires on mouse *and* keyboard, so it erases the only cue a keyboard user
has. The browser's own ring is a light blue that belongs to no part of this
palette, which is why the app draws its own.

**The Hairline Rule.** Separation is a hairline or a surface-tone step, never a
drop shadow. A shadow appears only as elevation (modal), amplification (primary
glow), or recess (console) — if it isn't one of those three, remove it.

## Shapes

Tight, instrumental corners: a compact 5–14px radius scale where `md` (9px) is
the workhorse for buttons, inputs, and row containers; `xl` (12px) for cards;
`2xl` (14px) for large covers. Anything rounder is either a pill (9999px —
seals, badges, toggle chips) or a true circle (play button, vinyl disc). Tiny
inline elements (checkbox, marker-type switch) sit at 4–5px.

**The One-Spine Rule.** Exactly one element in the app wears a colored left
edge: the active nav item's 3px `rounded-r-full` bar, and it means *you are
here*. Cards, rows, and quotes never get one — a left rule on a container is
the most recognizable tell of generated UI, and the information it would carry
is always already in the row (the marker's own color on its timestamp and type
chip; the `IA:` label on the rationale block).

**The Pill-or-Tight Rule.** Rectangles stay ≤14px radius. If a shape wants to
be rounder, it becomes a full pill or a circle — there is nothing in between.

## Components

### Buttons
- **Character:** instrumental and recessed — quiet until the moment of commitment.
- **Shape:** gently rounded (`md`, 9px); the amplified CTA is a pill.
- **Primary:** solid `primary-deep` bg, white text, 12px semibold, `px-3 py-1.5`.
  One per view ("Importar", "Salvar", "Aplicar").
- **Quiet:** `input` bg + hairline border (white/8–10), `ink-muted`/`ink-secondary`
  text; hover brightens the text to `ink`, background stays.
- **Mark box:** the checkbox of a list that is marked and then applied, 18px at `xs`
  radius. Empty it is a hairline on `input`; marked it flips to solid green with a
  near-black (#0b0c10) check, and a group marked in part shows a dash. Rows, groups
  and the whole queue use the same box in the same column.
- **Danger tint:** coral at 10% bg + coral text, hover 20%; a rejected state is
  solid coral with white text.
- **Disabled:** `opacity-40`, no color change.

**The Commitment Rule.** A control fills with its full accent only at the
moment of commitment (selected, confirmed, destructive-armed) — and its text
flips to near-black or white. Tint is the resting state; solid is the act.

### Chips
- **Style:** the `--c` recipe — text in the semantic color, bg `color-mix` 9–11%,
  border `color-mix` 23–30% (`.bg-token-chip`, `.bg-folder-badge`).
- **Confidence chip:** `xs` radius, 9.5px bold uppercase tracked; folder badge:
  `sm` radius, 10px semibold; Ouro badge: pill, gold at 20% with star glyph.
- **Camelot seal:** mono pill, 11px semibold, min-width 30px — amber (major) or
  amber-deep (minor).

### Cards / Containers
- **Corner Style:** `xl` (12px).
- **Background:** `surface` on `base`; nested panels step to `surface-2`.
- **Shadow Strategy:** none at rest (Hairline Rule); `elevated` only when floating.
- **Border:** 1px white/8; state overrides: green/40 + green/5 bg (selected),
  coral/35 + coral/5 bg + 60% opacity (rejected), `ring-1 ring-primary/50` (playing).
- **Internal Padding:** 13–15px.

### Inputs / Fields
- **Style:** `input` bg, 1px white/8 border, `md` radius, 11–12px text (mono when
  numeric), `ink-faint` placeholder; dense variants `px-2 py-1`.
- **Focus:** border shifts to primary/50, outline removed; some controls use
  `ring-2 ring-primary/40` instead. Everything that does *not* style its own
  focus falls back to the global ring (see The Keyboard-Leaves-a-Mark Rule).
- **Select / Checkbox:** same recipe; checkbox is 4px radius, `input` bg.

### Flash toast
- **Character:** the app clearing its throat — brief, quiet, never modal.
- **Placement:** the group is fixed top-right (`right-4 top-4`, 320px → 384px at
  `sm`) and stacks its toasts in a column with an 8px gap. Positioning lives on
  the *group*, never on the individual toast, or two flashes land on each other.
  In the booth the group goes to the bottom right: the top is the transport.
- **Style:** `surface` bg, `lg` radius, `elevated` shadow (it floats), and a
  hairline border in the semantic accent — green/30 for `:info`, coral/35 for
  `:error`. Icon in the accent, title in `ink`, message in `ink-secondary`, both
  at Body (12px).
- **Copy:** pt-BR, like every other user-facing string.

### Navigation
- Rail items: 13px medium, `lg` radius, `ink-muted`; hover white/5 bg + `ink`
  text; active `primary/12` bg + primary text + the 3px left spine. Section
  labels are the canonical Label (10px/600, uppercase, 0.14em, `ink-faint`).

### A Mesa (Discotecagem console) — signature
The transport stays under the DJ’s hands during a handoff. Loading a track,
arming the next deck and starting playback preserve the position of Play, Cue
and the crossfader. Time remaining and effective BPM are the first readings
on each deck. The line faders and headphone cues sit together in the mixer.

On a notebook, the set queue and library share the area below the decks.
Tools open from the strip between the instruments and sources, and Escape
returns focus to the trigger. From 104rem of available booth width, the queue
and library flank the instruments at full height. The active tool occupies
the space below the mixer. Lists scroll within their own area. Modo Viagem
keeps the current title, countdown and transport visible during long sets.

On desktop, **Mesa** puts the full instruments first. **Faixas** gives the
queue and library the rest of the window below a compact transport. Both views
share the same mounted audio, controls and source lists. Keep Play, Cue, the
remaining time and the crossfader reachable while browsing. The slash shortcut
opens the library search. Escape clears a focused query first, then returns to
the desk. A controller request for effects or transitions reveals the corresponding
surface without changing playback.

In Faixas, an empty queue keeps its browse control beside library search and
gives the full catalog width to the recordings. On a wide crate, folder and
running time help distinguish versions. MIDI browse defaults to the queue
when it contains tracks and to the library otherwise, until the DJ explicitly
selects a target. With a next track armed, keep its title, position and deck
visible at the foot of the queue. Locating it focuses the track in the list.

Each deck has two time scales. In Mesa, keep the moving beat window beside a
fixed overview of the entire recording; in Faixas, use the full lane for the
overview. The overview shows the playback position, cue marks and active loop.
Click or drag to a passage. A focused overview takes the arrow keys for
one-second adjustments and Page Up or Page Down for ten seconds. Both views
read the same deck position and decoded peaks.

The most physical surface in the app keeps these materials inside the console:
- **Fader:** recessed channel (`deep` bg + console recess + hairline), fill as a
  vertical `color-mix` gradient (70% → 22%) in the dimension color, mono value
  above, Label below. Dimension colors: style = primary, harmony = blue,
  intensity = green, bpm = amber, rating = coral.
- **Deck materials:** key caps on #101218; deck faces
  `linear-gradient(135deg, #1a1c24, #0e0f15)`; disc grooves in #14161d.
- **Scratch pattern set:** the console's one sanctioned categorical palette —
  #e6e9f2, #ff8c42, #e84dc4, #ff6b9d, #48dbfb, #feca57.
- **Vinyl:** radial groove rings (#0c0c0f / #3a3a44) with a primary label dot;
  spins via `animate-spin` gated by `body[data-playing]` — motion means audio.

### The record's wave
The recording's own loudness, 600 levels read from the file
(`GET /audio/:id/waveform`) and drawn by `assets/js/track_wave.js`: 2px bars on a
3px pitch, scaled to the record's own peak. The booth draws its decoded peaks the
same way. It is a picture of the file, so it is never a placeholder or an ornament:
a file that cannot be read leaves the lane plain.
- **Lit is heard, dim is not.** Behind the needle, or on the audible side of a
  passage, the bars are at full strength; ahead, or skipped, a veil of the lane's
  background dims them.
- **Ink needle, amber passage.** The needle is `ink`; the moment the next record
  comes in is `amber`. Markers keep their type color on top.
- **Color says which surface.** The deck's accent where a deck plays, `primary` in
  the player, `ink-secondary` or `ink-faint` where the wave is only reference.
- **One time scale when waves are compared.** Copies of a duplicate and the two
  sides of a passage share it, and what lies outside a record stays blank.
- **The set's tape.** In Montagem de sets the running order carries one tape
  (`assets/js/set_tape.js`): each record is as tall as it is long and hangs at its
  tempo, solid instead of barred because a row is only 40 to 100px. Between two
  records it bends in `primary` when the tempo carries, tears with an `amber` bar as
  wide as the jump, and rests on a `green` dotted line. A new order glides from where
  each record was. That is the only motion of the list.
- The bars cover about 0.3s each on a four-minute record. They place a section,
  never a beat; beat work stays with the booth's scrolling wave.

### The reference
In Mixagem one record can ask the library what mixes with it (`R`). It is the pitch
fader at rest: every other record sits left or right of it by the tempo it would have to
give up, in BPM and in `primary`, and says its key as a relation ("vizinho",
"relativo") instead of a second code to decode. In tempo order the marks draw the
fader's slope through the one that asked, which stays in the middle of the screen.

### Keys on the controls
`?` in the booth draws each key on the control it moves, a small `deep` cap with
`ink-secondary` lettering, and one line at the foot says what no control can.
A new booth shortcut enters both through `assets/js/dj/booth_keys.js`.

### The review queue
Revisão reads from the surest group down, so the confidence chip leads the group and
no row repeats it. A row holds two ways out, the mark and Rejeitar. Editar and Reavaliar
come with the mouse or the keyboard, and stay in sight on a touch screen. Only one
filled button exists at a time: nothing marked, none; a name being edited, its Salvar.
- **Names side by side.** The current name sits over the proposed one, and what stays
  keeps its column (`BeatgridWeb.NameDiff`). A long name breaks both lines at the same word.
- **Panels hang from the bar.** Applied batches and the batch about to go open over the
  list, which never moves. Escape or a click elsewhere closes them.
- **The AI's reason** shows where it helps to decide, and waits behind one click in the
  surest group.

### Covers
Album art at `sm` (7px) radius (≤60px) or `2xl` (14px) above; fallback is a
stable two-color gradient seeded by artist (from the 8-color brand palette) with
1–2 initials on standalone covers. A playable cover keeps its control in the
lower corner when artwork exists. Without artwork, a surface-colored scrim
softens the artist tint and the play glyph occupies the center. Keyboard focus
and hover lift the tint, and the current track retains the vinyl indicator.

### KPI Card
Label (10px/600 uppercase, `ink-faint`) over a 25px mono semibold numeral in a
semantic color, optional 10.5px subline; `alert` swaps the hairline for coral/25.

## Do's and Don'ts

### Do:
- **Do** build new chips and badges with the `--c` + `color-mix` recipe
  (`.bg-token-chip` / `.bg-folder-badge`) — 9–15% fills, 23–50% borders.
- **Do** set every measurement in IBM Plex Mono (`tabular-nums` in columns).
- **Do** reach for the Format helpers (`folder_color/1`, `rating_color/1`,
  `confidence_color/1`, `camelot_color/1`, `dimension_color/1`) — the palette's
  semantics live there, not in per-screen hexes.
- **Do** keep controls tinted ≤15% at rest and spend full accent only on the
  Commitment moment or the single primary action per view.
- **Do** separate with hairlines (white/6–10) or one surface-ramp step.
- **Do** write microcopy in adult pt-BR — direct and calm, like
  "Nenhum marcador ainda — toque a faixa e use ＋ para marcar."

### Don't:
- **Don't** introduce a light theme or build on the vestigial daisyUI theme
  tokens — the booth is always dark.
- **Don't** use drop shadows for separation; the only shadows are Elevated,
  Primary glow, Logo glow, and Console recess.
- **Don't** invent a semantic type class without adding its step to `@theme` —
  an undefined token compiles to nothing and the element silently inherits.
- **Don't** add font families beyond Space Grotesk and IBM Plex Mono.
- **Don't** use gradient text, decorative emoji, or cutesy microcopy — glyphs
  (★ ▶ ✕ ♪) are instruments, not decoration.
- **Don't** round a rectangle past 14px — pill or circle, nothing in between.
- **Don't** put a colored left edge on a card, row, or quote — the nav's
  "you are here" bar is the app's only spine.
- **Don't** invent new accent colors inside features; anchor meaning to the
  existing semantic set first (the console's scratch set is the one categorical
  exception, and it stays in the console).

The [page review guide](docs/playbook/beatgrid-ui.md) maps each workspace to a DJ task, a design review method and a browser check.
