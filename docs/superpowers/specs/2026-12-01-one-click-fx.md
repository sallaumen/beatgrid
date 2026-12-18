# One-click effects for the booth — study and first bank

> **Historical study.** For the current musical rules, effect parameters and
> acceptance workflow, see [Booth FX quality](2026-12-10-booth-fx-quality.md).
> Later listening decisions supersede earlier proposals.

Date: 2026-12-01 · Branch: `agent/one-click-fx`

## Question

Which effects can the Discotecagem console apply *during* a forró song with one
click, so that they sound good to a dancing floor? Which ones are missing from
the desk? A separate front decides *when* an effect starts and ends; a later AI
will drive both. This work answers *which* effects, *how* they sound, and ships
the first bank with a timing contract the other front can replace.

## What real forró DJs do (measured, not assumed)

The library already holds four downloaded forró DJ sets (`mixes` table:
DJ Mirna Mara ×2, Discoteca Forró Veneno at Itaúnas and its festival). Two
offline studies ran on them with librosa (scripts in `docs/research/effects/`,
nothing played aloud):

**1. Original vs. the set** (`original_vs_mix.py`). Each of the three
library-matched tracks was aligned to its place in the set with subsequence DTW
on chroma, and the low (<150 Hz), mid (300 Hz–3 kHz) and high (>4 kHz) band
energies were compared frame by frame.

| Track | Part of the original played | Tempo | Body of the song |
|---|---|---|---|
| Clarear Clarear (Mirna Mara) | 0 → 101 s of 101 s (whole) | ×1.00 | no 2 s bin deviates ≥ 5 dB |
| Minha Terra Natal (Mirna Mara) | 0 → 138 s of 138 s (whole) | pitched | only the first 2 s (entry) |
| Mossoró (Forró Veneno) | 49 s → 189 s of 196 s | −5.7 % | only the last 10 s (next track's bass coming in) |

The DJs do not touch the body of a forró song: no filter, no EQ move, no
effect while couples dance. They play it whole or skip an intro.

**2. Every boundary** (`boundary_study.py`, 224 boundaries, ±25 s each):

- 89 % are long blends (old and new harmony coexist ≥ 4 s); 1 % are hard cuts.
- 2 % have a silence ≥ 0.5 s. These festival sets do not breathe — Lucas's
  respiro is a deliberate choice of the social salão, not the norm.
- 18 % thin the low band of the outgoing track before the change (bass swap or
  high-pass); 9 % darken the highs (low-pass).
- Echo detection by onset autocorrelation flagged 27 %, but rhythmic music
  autocorrelates at the beat by itself: **inconclusive**, not counted as evidence.

Web research (Pioneer DJM manuals, Mixxx, dub mixing literature, Richard
Powers' social-dance DJ notes) agrees and found **no forró-specific source on
effects**. What it does give: the echo throw (open the send for one word, 1/4
note, feedback ≈ 50 %, return band-passed ≈ 550 Hz–2 kHz with a limiter), the
reverb throw, AM-radio band (≈ 300 Hz–3.4 kHz), and Powers' rule to preserve
real endings.

## Rule that follows

> An effect inside a forró song may add something *in parallel* to the voice,
> or thin the band for one phrase at most. It never replaces the dry signal the
> couples step on (the zabumba).

So: throws, rooms and short colour — yes. Roll, gate/trans, helix, crush,
flanger or phaser on the whole track, bass kill longer than a bar — no.

## The desk before this change

Per deck: bipolar Filtro, Eco send (beat-synced), Tom tilt EQ, Vinil, 4 hot
cues, loops 1/2/4/8. Master: Punch. Transitions: crossfade, cut, echo-out,
filter, bass swap, brake, low-pass, Rasgo, Rebobina, respiro. Missing: anything
that reacts to the *song* (the lyric lines are already transcribed), any reverb,
and any effect that turns itself off on the beat.

## The first bank (shipped here)

Three buttons per deck, `FX` row under Loop:

| Button | Sound | Where it lands |
|---|---|---|
| **Eco voz** | 1-beat delay, feedback 0.5, return 550 Hz–2.2 kHz + limiter; send open for one beat | last beat of the next lyric line (`end_ms − 1 beat`, never before the line starts) |
| **Salão** | generated stereo room (2.6 s, exponential decay, send high-passed at 300 Hz so the zabumba stays dry) | same spot |
| **Rádio** | deck high-pass 500 Hz + low-pass 2.8 kHz, snaps open (8 ms) | from the next beat until the voice comes in (4–16 beats away) or the next 8-beat phrase |

Without a lyric line within 16 beats, the throws take the next beat of the
grid (the same ruler the wave draws: intro marker as phase). A tempo-less
track refuses.

### Timing contract (for the timing front)

`findSpot(kind, {positionMs, bpm, gridPhaseMs, lyrics, durationMs})` in
`assets/js/dj/one_click_fx.js` returns `{kind, startMs, endMs, anchor, label}`
in recording milliseconds, or `null`. Replace it, keep the shape.

### Lifecycle (async-state)

`off → armed → on → off`, one owner: the deck's `createOneClickFx`.

- Armed is a timer that wakes 150 ms before the spot, re-reads the deck and
  only then schedules sample-accurate automation. A reload (load token), a
  stop, or a transition (`fireTransition`/`resetChain` call `fx.reset()`)
  cancels; a seek or loop that moved the record re-finds the next spot.
  A spot that starts at or after a beat loop's end cannot land while the loop
  holds: on the wrap the effect goes `off` (`moved`). A sweep on the loop's own
  pulse (Subida, Jato, Phaser) still runs across the wrap.
- A second press cancels in any state. Cancelling a throw closes the send; the
  repeats already in the delay or room still ring out. Cancelling Rádio opens
  the filter to whatever the Filtro knob holds. A hand on the Filtro knob
  during Rádio wins (its write cancels the scheduled reopen).
- The buses are built lazily on the first effect, connected from the deck EQ to
  its meter tap, so they pass the PFL and the deck fader like the dry signal.

### Interface

Rest is a quiet key cap. Armed is amber (attention) with a 2 px bar that fills
for exactly the wait, and the spot is shaded amber on the moving wave. On is
the commitment fill in the deck colour: it stays filled while the effect sounds
and a 2 px bar drains over the length of the tail (#956). A refused press flashes coral for 600 ms and writes the reason to
Eventos. Reduced motion: no bar travel or fade, states stay legible.

## Next candidates (not built)

1. **Eco de saída na última linha** — the existing breather echo, but landing
   on the last sung line instead of `duration − 4 s`.
2. **Abre a entrada** — high-pass on the incoming intro opening over 1–2 bars.
3. **Freio curto** — a one-beat brake for the end of a block.
4. A real downbeat grid (librosa beat tracker) so the "batida" and "frase"
   fallbacks stop depending on the intro marker.
5. Throws on the controller pads and keyboard keys.

Unverified: the sound itself. Everything here was checked silently (unit
tests, a WebKit run with the master at zero). Gains and frequencies are first
guesses from the literature; tune them by ear in `one_click_fx.js` (`ECHO`,
`ROOM`, `RADIO`).
