# One-click effects — refinement study (timing, envelopes, automation, screen)

> **Historical study.** For the current musical rules, effect parameters and
> acceptance workflow, see [Booth FX quality](2026-12-10-booth-fx-quality.md).
> Later listening decisions supersede earlier proposals.

Date: 2026-12-01 · Follows `2026-12-01-one-click-fx.md` (PR sallaumen/beatgrid#515)

## 1. Integration with the rest of the booth

State of `origin/main` at `fa4b5a4`: four PRs merged after #515 (#514, #516,
#517, #518). None of them touches effects or the effect timing. No branch from
the timing front exists yet, so the contract still holds:
`findSpot(kind, {positionMs, bpm, gridPhaseMs, lyrics, durationMs}) →
{kind, startMs, endMs, anchor, label} | null`.

Seams found while reading the engine:

| Seam | Today | Risk |
|---|---|---|
| Rehearsal / passage (`passage.mixChanged`) | Throws do not notify it | A rehearsed passage stays "armed" while a throw changes what the room hears. Throws are performance, not mix, so this is defensible, but it should be decided rather than left by accident. |
| Headroom | Manual echo rebalances `channel.gain` (`setManualEcho`, `1/sum`); throws add their return to the deck with no compensation | The echo return has a limiter and the room has none. Measure with the program true-peak meter before raising any return level. |
| Lyrics freshness | Lyrics enter the deck at load time (#512) | If a transcription finishes after the load, throws use the grid until the deck is reloaded. |
| Respiro echo-out | Starts at `duration − 4 s` | It could reuse `findSpot` and land on the last sung line instead. |
| Controller / keyboard | Not mapped | — |
| Fader position | Returns join the deck before its fader | Closing the fader cuts the tail. That is right in the middle of a song, but wrong for an end-of-song throw. |

## 2. Can the wave give better timing than the lyrics? (measured)

Method: `docs/research/effects/lyric_timing_study.py`.
- **Sample:** 13 seeded forró tracks (Gonzaga, Trio Nordestino, Coroné Narcizinho…).
- **Transcription:** whisper.cpp with the booth's own arguments, 493 lines.
- **Vocal reference:** librosa REPET-SIM vocal foreground, 200 Hz–4 kHz.
- **Offset:** the voiced→unvoiced transition nearest to Whisper's `end_ms`.
- **Control:** the same search around points that are not line ends.
- **Playback:** nothing played aloud.

| Measure | Result |
|---|---|
| Lines with a vocal offset found within ±1.5 s | 457 / 493 (93 %) |
| Whisper `end_ms` − real offset | median +39 ms; \|error\| p50 136 ms, p75 396 ms, p90 644 ms |
| Control, random point → nearest pause | p50 232 ms, p75 395 ms |
| \|error\| ≤ 150 ms / ≤ 300 ms | 53 % / 68 % |
| Today's throw window `[end − 1 beat, end]` contains the real offset | **55 %** |
| Whisper next-line gap exactly 0 | **96 %** (Whisper lines are contiguous chunks, not phrases) |
| Real voice gap after a line, in beats | p25 0.54 · p50 0.77 · p75 1.14; < 1 beat 66 %; ≥ 2 beats **6 %** (≈ 2 per song) |

Conclusions:

1. **Whisper end times carry information but are not precise enough.** They
   beat the control (p50 136 vs 232 ms), but about one line in three misses by
   more than 300 ms, which is half a beat at 110 BPM. Today's Eco voz lands on
   the right word about half the time.
2. **Lyrics cannot say where a phrase ends.** Whisper's lines touch each other,
   so "the next line starts" never shows a gap. Only the wave can.
3. **Room for repeats is rare.** Two thirds of the line ends have less than one
   beat before the next sung word. A one-beat echo with 0.5 feedback on those
   lines smears onto the next word. Clean throws fit about twice per song,
   which agrees with the first study: forró DJs use effects sparingly.

Caveat: REPET-SIM can take a sanfona phrase for voice. These are indicative
numbers from 13 tracks. Before shipping, the browser-side detector must be
validated against the cached study data.

## 3. Envelope audit — do our effects rise and fall, or just switch?

| Effect | Today | What a DJ's hand would do |
|---|---|---|
| Eco voz | Send gate 0→1 in 10 ms, held 1 beat, 1→0 in 30 ms. Fixed feedback 0.5 and fixed return 0.8. Filters before the loop, so every repeat has the same tone. | Feedback sized to the gap. Repeats that darken and duck when the voice returns. |
| Salão | Same gate. Fixed 2.6 s room, no pre-delay. | 1/16 pre-delay so the word stays dry. A 20 ms swell. Tail length taken from the IR. |
| Rádio | Band closes with τ 40 ms, opens in 8 ms. **No level compensation:** the band loses 2.1–8.4 dB (median 3.8 dB, 8 tracks), so the floor hears a dip and then a jump. | Closes over one beat, stays level-matched (gain from the decoded PCM of that window), and snaps open on the downbeat. |
| (existing) Echo-out transition | Real envelope: wet 1.8 s, dry 2.4 s, feedback bloom 0.55→0.82→0.35 | Reference for how the throws should behave. |

The new throws are gates with click-safe ramps. Their intelligence is only
**where** they land, not **how** they sound over time.

## 4. Audio refinement plan (in order, each one PR, test-first)

1. **R1: Snap to the wave.**
   - Around Whisper's `end_ms` ±600 ms, compute a 300 Hz–3.4 kHz envelope from the deck's decoded PCM, which the client already holds (`waveform.js`).
   - Take the voiced→unvoiced transition nearest `end_ms`.
   - The throw window becomes `[offset − ½ beat, offset + 30 ms]`.
   - With no clear transition, fall back to Whisper.
   - Validate the JS detector against the study cache before it ships.
2. **R2: Gap-aware eligibility.**
   - Measure the voice gap after the offset.
   - Eco needs ≥ 1 beat and prefers ≥ 2. Salão needs ≥ 1.5 s.
   - A line that does not fit is skipped and the next one is tried; the screen says "não cabe".
3. **R3: Adaptive feedback.**
   - With `n` = whole beats in the gap: `fb = clamp(10^(−24/(20·n)), 0.2, 0.6)`.
   - The tail is then −24 dB when the voice returns.
4. **R4: Duck under the returning voice.**
   - The next onset is known from the wave.
   - Schedule the return −9 dB there, with a 60 ms ramp.
5. **R5: Filters inside the feedback loop.**
   - delay → low-pass → high-pass → feedback, so each repeat darkens (dub).
   - Keep the limiter on the return.
6. **R6: Rádio.**
   - Close over one beat.
   - Add makeup gain from the window's band/full RMS ratio.
   - Q ≈ 1.4 for colour.
   - Snap open in 8 ms on the downbeat.
7. **R7: Salão.**
   - 1/16-beat pre-delay and a 20 ms swell.
   - Report the IR's measured −60 dB time to the screen.
8. **R8: End-of-song throws join after the fader**, so the tail survives the close.

## 5. Automation ladder

0. **Manual** (shipped): one press arms the next spot.
1. **Suggestions:**
   - The booth marks the eligible spots (R1 + R2) on the lyric lane, with the gap length.
   - One press accepts a spot.
   - Spots that do not fit are shown greyed with the reason.
2. **Automatic with a budget.** Salão rules, all derived from the two studies:
   - At most 3 effects per song.
   - Never two in a row.
   - Only in gaps of 2 beats or more.
   - Nothing in the first 16 bars.
   - The last sung line of a respiro song gets Salão.
3. **AI:**
   - The model receives the same candidate list, with its features (gap, position, line, energy), and only chooses.
   - Each accept or reject at level 1 becomes a labelled example.
   - Persisting those choices needs a table, so a new migration, which means asking first (AGENTS.md).

## 6. Screen concepts

Seven animated concepts in the Cabine palette, without glow. Pick three:
https://claude.ai/artifact/PDGbXxcPhbEZMiTvCPtFxt

- 01 Pista de notas
- 02 Ecos no tempo
- 03 Halo do salão
- 04 Porta do rádio
- 05 Escopo de envelope
- 06 Copiloto
- 07 Anel do jog

The visual must be drawn from the same numbers the engine schedules: repeat
times, feedback, ducking and the measured tail. That way the motion tells the
truth about the audio and never decorates it.
