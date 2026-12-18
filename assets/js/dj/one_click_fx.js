// One-click effects for a deck: "Eco na voz", "Salão", "Rádio", "Plateia", "Subida"
// and "Ping-pong", and the remix layer Auto plays (FX_NAMES has them all).
//
// Studies behind it (docs/superpowers/specs/2026-12-01-one-click-fx*.md): forró
// DJs leave the body of a song untouched — the couples step to the zabumba. So
// these effects never replace the dry signal for long:
//   - eco / salao are THROWS: a parallel send opens on the end of a sung line;
//     only the repeats (or the room) ring into the singer's rest. Eco voz and
//     Ping-pong catch the WORDS that fit that rest (catchBeats: the line's last
//     bar, half bar or beat) and give them back that far apart, so the first
//     repeat sings the whole phrase in the rest, on the record's count.
//   - radio brings an AM band up beside the dry deck and lets it go on the voice.
//   - pingpong is the echo throw with its repeats bouncing left and right.
//   - plateia dips the voice band through one sung line (a chorus line first)
//     so the floor sings it; the zabumba and the sanfona carry on.
//   - subida climbs the high-pass to the next phrase's downbeat and lets the
//     whole record back in on the "one".
//
// Timing: findSpot() picks WHERE. Lines refined on the server carry
// voice_end_ms (where the singer really stops) and gap_ms (how long the voice
// rests); a throw only goes where its repeats fit. Without them it falls back
// to Whisper's end and the beat grid. planFor() turns a spot into the numbers
// the engine schedules AND the screen draws (repeat times and levels, the duck,
// the tail), so the picture never decorates — it shows the sound.
// The effect is armed on a timer and lands on the audio clock only LEAD_MS
// ahead, after re-reading the deck, so a reload, stop, seek or loop while
// armed never fires on the wrong word.

import {beatGrid} from "./beat_grid.js"
import {createRemixHeadroom} from "./remix_headroom.js"
import {filterCutoffHz} from "./deck_mix.js"
import {lineSpans} from "./lyrics_lane.js"
import {prepareHarmonic, harmonicRateSafe} from "./fx_harmonic.js"
import {suspensionProfile} from "./fx_tonal.js"
import {getDeckAudio, getScratchPcm} from "./waveform.js"

const LEAD_MS = 150 // how far ahead of the spot the automation is scheduled
const MIN_AHEAD_MS = 120 // the earliest spot findSpot offers (scheduling room)
const VOICE_WINDOW_BEATS = 16 // farther than this, an unrefined throw takes the next beat
export const FIT_WINDOW_BEATS = 32 // with refined lyrics, wait this far for a line whose repeats fit
const RADIO_MIN_BEATS = 4
const PHRASE_BEATS = 8

// Fallback levels before the record is decoded. A located throw with PCM uses the
// measured power of its captured words and its filtered stereo return (wordReturnLevel).
const ECHO = Object.freeze({lowHz: 550, highHz: 2200, returnLevel: 1.4, tailFloorDb: -24, minFeedback: 0.2,
  maxFeedback: 0.6, unknownFeedback: 0.45, duck: 0.01, audibleDb: -30, maxRepeats: 8,
  bridgeFeedback: 0.45, bridgeGapBeats: 2, bridgeReleaseBeats: 0.5, extendedReleaseBeats: 1.5, extendedFeedback: 0.58, extendedAtRest: 0.65, extendedAtVoice: 0.40,
  bridgeAtRest: 0.52, bridgeAtVoice: 0.32, softGain: 0.55})
// What an echo throw catches of its line (catchBeats): a bar, half a bar or a beat of the words,
// the most that is sung and that the rest after the line holds (a long throw may take the bar,
// a short one half of it). `slackBeats` forgives the measured stop and gap a sixteenth either
// way; the catch opens `preBeats` before its words (the consonant) and lets go `closeBeats`
// after the voice stops, so the band in the rest never rings in the repeats.
const CATCH = Object.freeze({beats: [4, 2, 1], shortMax: 2, slackBeats: 1 / 4, preBeats: 1 / 16, closeBeats: 1 / 8,
  attackBeats: 1 / 32, maxDelayS: 6})
// A salão, not a noise burst: discrete early reflections, then a diffuse tail that falls
// 60 dB over rt60 while it darkens (air and walls eat the highs first).
const ROOM = Object.freeze({seconds: 2.6, rt60: 2.3, brightHz: 9_000, darkHz: 900, lowHz: 300, returnLevel: 0.7,
  verseReturnLevel: 0.32, duck: 0.5, minGapMs: 1500,
  reflections: {left: [7, 13, 19, 29, 37, 47, 61, 73], right: [9, 15, 23, 31, 41, 53, 59, 79]}})
const RADIO = Object.freeze({lowHz: 500, highHz: 4200, openTau: 0.008, maxMakeupDb: 6, returnLevel: 0.30, edgeSteps: 8})
const PLATEIA = Object.freeze({dipDb: -6, bandLowHz: 900, bandHighHz: 3600, refrainWindowBeats: 32,
  lineWindowBeats: 16, releaseBeats: 1})
// The climb starts where the ear already hears it thin: from 10 Hz half the block was inaudible.
const SUBIDA = Object.freeze({fromHz: 80, topHz: 1200, edgeS: 0.001, beats: 4, thinLowHz: 600})
// Ping-pong's band is outside its loop: 0.62 puts its first repeat 6 dB under the words, as the echo's.
const PINGPONG = Object.freeze({spread: 0.85, returnLevel: 0.62})
// The remix layer (Alta keeps something moving all the time; see fx_roteiro.js):
//   dub        a throw of the whole band, not just the voice band: dotted-eighth repeats that ring long
//   jato       a flanger sweeping once across its block: the jet over a band-alone passage
//   varredura  a resonant low-pass swinging closed and open, one cycle every few beats
//   repete     a slice of the record caught and played 2 or 4 times in all, into the next "one"
// Repete keeps a count a dancer can use (the roteiro keeps it rare).
const DUB = Object.freeze({repeatBeats: 3 / 4, lowHz: 250, highHz: 4500, feedback: 0.62, returnLevel: 0.75, duck: 0.4,
  audibleDb: -30, maxRepeats: 12})
// The base sits above one render quantum (~2.9 ms), the least a delay inside a feedback loop can be.
// Measured offline (test/browser/fx_remix_sound.mjs): wet 0.65 with feedback 0.45 notches the
// comb 10 dB under its peaks (impulse response) and adds 1.2 dB alone; under Alta's loudest
// stretch (Dub over a Jato that runs into a Repete) the band stays within 1.3 dB of
// the record with no sample at full scale.
const JATO = Object.freeze({lowHz: 260, baseMs: 3, depthMs: 3.5, feedback: 0.45, wet: 0.65, beats: 8})
const VARREDURA = Object.freeze({lowHz: 380, highHz: 7000, cycleBeats: 4, q: 6, beats: 8})
const REPETE = Object.freeze({beats: 4})
// Four more moves, none of which takes the step from the couples:
//   queda    the lows (two high-passes in a row, 24 dB an octave under hz) leave for one bar and
//            are back whole on the next bar's "one". The pair runs beside the record all the time
//            and the bar only switches to it and back (createDrop), like the climb: nothing rings
//            when the zabumba's low skin comes back.
//   reverso  the first beat of the line that is coming, voice band only, poured into a small
//            room and turned round (reverseSwell): it rises out of the rest and stops on the
//            line's first word, never louder than `level` of that word.
//   phaser   the Jato's softer cousin: all-pass stages turn the phase round a centre that sweeps
//            up and back once every cycleBeats. Half record, half turned (the bus carries minus
//            `mix` of the record beside `mix` of the stages), so the notches are whole and no
//            frequency comes out louder than the record. It has no feedback loop: a loop in Web
//            Audio carries a render quantum (2.9 ms), which is the Jato's comb, not a phaser's
//            resonance; the stages' own Q gives the notches their edge.
//   tremolo  the record's level breathes on the eighths: whole on every eighth of the grid,
//            where the zabumba and the triangle strike, `depth` down half way between two of
//            them. Never to silence, and whole again on the block's "one".
// Measured offline in WebKit and Chromium, the same in both (test/browser/fx_remix_sound.mjs):
//   queda    30-150 Hz is 32 dB down through the bar (24 dB at 150 Hz, 3 dB at 300 Hz) and the
//            rest untouched; the record's own samples up to the bar and again from the "one".
//   reverso  rises 32 dB from its first tenth to its last, is loudest 8 ms before the word, 11.5 dB
//            under it, and silent from the word on.
//   phaser   the notches follow the sweep (600 Hz to 2.1 kHz and back), 16-20 dB deep in a third
//            of an octave, nothing above the record; noise loses 0.7 dB, a mastered band 0.6 dB,
//            40-120 Hz 0.3 dB at most; its peak is 0.2 dB over the record's.
//   tremolo  250 ms from dip to dip at 120 BPM, 34.9% down half way, 0.9996 on every eighth.
const QUEDA = Object.freeze({hz: 300, q: [0.5412, 1.3066], beats: 4})
const REVERSO = Object.freeze({beats: 2, takeBeats: 1, level: 0.5, riseDb: 36, combsMs: [29.7, 37.1, 41.1, 43.7],
  diffuseMs: [5, 1.7], diffuse: 0.7, levelS: 0.01, fadeInS: 0.01, minRms: 1e-4})
const PHASER = Object.freeze({stages: 4, lowHz: 400, highHz: 2400, q: 2, mix: 0.5, cycleBeats: 8, beats: 8})
const OCTAVE = Object.freeze({beats: 8, riseBeats: 1.3, fallBeats: 1.5})
const FOCO = Object.freeze({beats: 8})
const SUSPENSION = Object.freeze({beats: 4, riseBeats: 1.6, fallBeats: 1.8})
const CALOR = Object.freeze({beats: 8, lowHz: 300, highHz: 3300, residualLowHz: 450, residualHighHz: 6500, peak: 0.708, crest: 8, highRatio: 0.1, amount: 0.48})
const ACENTO = Object.freeze({beats: 4, lowHz: 180, highHz: 3700, gain: 0.85, attackMs: 14, releaseMs: 90, minRise: 0.018})
// Leave 1.2 dB for intersample peaks and the booth EQ. This is a sample
// budget for the parallel side, not a true-peak limiter on the record.
const HORIZONTE = Object.freeze({beats: 8, lowHz: 150, q: [0.5412, 1.3066], maxGain: 1.2, highGain: 1.9, minGain: 0.25, minSideRatio: 0.065, maxSideRatio: 1, peak: 0.87})
const TREMOLO = Object.freeze({depth: 0.35, stepBeats: 1 / 2, segments: 8, beats: 8})
const BAR_BEATS = 4
// A long throw (Alta asks for it): the repeats keep at least this feedback, so they ring past a short rest.
const LUSH_MIN_FEEDBACK = 0.45
// How long the room rings, for the plan and the screen.
export const ROOM_TAIL_MS = ROOM.rt60 * 1000
// Shared with the booth and the roteiro: one source for each number and name.
export const ROOM_MIN_GAP_MS = ROOM.minGapMs
export const SUBIDA_BEATS = SUBIDA.beats
// A voice move's name has to fit its chip on the pauta (pauta_view.js chipWidth: 84 px at the
// narrowest): "Reverso", not "Eco reverso".
// The effect list. Adding one? Name it here and in ONE_CLICK_FX, give it its lane (fx_roteiro.js
// LAYER) and its group (FX_GROUP), and write its FX_CATALOG entry in fx_catalog.js: what it does to
// the sound, where Auto places it, and the symbols that back each sentence. The booth's sheet shows
// that entry to the DJ, and test/js/dj_fx_catalog.test.mjs fails while an effect has none.
export const FX_NAMES = Object.freeze({eco: "Eco voz", salao: "Salão", pingpong: "Ping-pong", plateia: "Plateia", subida: "Subida", radio: "Rádio",
  dub: "Dub", jato: "Jato", varredura: "Varredura", repete: "Repete",
  queda: "Queda do grave", reverso: "Reverso", phaser: "Phaser", tremolo: "Tremolo", horizonte: "Horizonte", acento: "Acento", calor: "Calor", suspensao: "Suspensão", foco: "Foco", oitava: "Oitava"})

export const ONE_CLICK_FX = Object.freeze(["eco", "salao", "radio", "plateia", "subida", "pingpong",
  "dub", "jato", "varredura", "repete", "queda", "reverso", "phaser", "tremolo", "horizonte", "acento", "calor", "suspensao", "foco", "oitava"])
export const isSupportFx = kind => kind === "acento"
// Effects that hang on a line's last syllable and ring into the rest.
const THROWS = Object.freeze(["eco", "salao", "pingpong", "dub"])
// The throws that catch the line's last words and repeat them (catchBeats).
const CATCHES = Object.freeze(["eco", "pingpong"])
// Effects that drive the deck's own filters (high-pass, low-pass): one at a time.
const FILTER_FX = Object.freeze(["radio", "subida", "varredura"])
// Effects that drive the deck's dry signal (the throws ring on beside it): one at a time.
const DRY_FX = Object.freeze(["repete", "tremolo"])
// Effects a transition takes from the deck: the filters and the dry are its tools too.
const TRANSITION_FX = Object.freeze([...FILTER_FX, ...DRY_FX, "horizonte", "acento", "calor", "suspensao", "foco", "oitava"])
// Blocks of the band laid on the phrase grid (a hand) or where the roteiro put them (Auto).
// Effects that sound through a bus of their own beside the dry, and the bus each one owns.
const BUS = Object.freeze({eco: "echo", salao: "room", pingpong: "pingpong", dub: "dub", jato: "jato", repete: "repete",
  reverso: "reverso", phaser: "phaser"})
// Effects that can lift a peak over the record's own: the remix headroom watches while they sound.
// A climbing high-pass cuts level, yet it turns a hot record's flat tops into spikes over its own peak.
const PEAK_FX = Object.freeze(["dub", "jato", "varredura", "eco", "pingpong", "radio", "subida", "horizonte", "acento", "calor", "suspensao", "foco", "oitava"])
// The slope of a gate's default edge: short enough to keep the stroke, long enough not to click.
const EDGE_S = 0.003
const BEDS = Object.freeze(["subida", "jato", "varredura", "repete", "queda", "phaser", "tremolo", "horizonte", "acento", "calor", "suspensao", "foco", "oitava"])
// Moves of the roteiro that sound exactly where it put them (plannedSpot); the reverse echo runs into its word.
const PLANNED_FX = Object.freeze(["radio", "reverso", ...BEDS])
// What each effect drives: two effects of one group never sound together on a deck.
export const FX_GROUP = Object.freeze({eco: "eco", salao: "salao", pingpong: "pingpong", dub: "dub", jato: "jato",
  plateia: "voz", radio: "filtro", subida: "filtro", varredura: "filtro", repete: "seco",
  queda: "grave", reverso: "reverso", phaser: "phaser", tremolo: "seco", horizonte: "espaco", acento: "apoio", calor: "cor", suspensao: "halo", foco: "tonal", oitava: "tonal"})
// The block each band effect takes when nothing else sizes it, in beats.
export const BED_BEATS = Object.freeze({subida: SUBIDA.beats, jato: JATO.beats, varredura: VARREDURA.beats,
  repete: REPETE.beats, queda: QUEDA.beats, phaser: PHASER.beats, tremolo: TREMOLO.beats, horizonte: HORIZONTE.beats, acento: ACENTO.beats, calor: CALOR.beats, suspensao: SUSPENSION.beats, foco: FOCO.beats, oitava: OCTAVE.beats})
// The rest a reverse echo needs before its line, in beats: the swell is that long.
export const REVERSO_BEATS = REVERSO.beats
export const REVERSO_TAKE_BEATS = REVERSO.takeBeats
// How long an effect lasts, in beats: what the DJ can pick by holding its button.
export const FX_BLOCKS = Object.freeze([1, 2, 4, 8, 16])
// A knob turned by hand: the send catches the word fast, then lets go over up to two beats.
const KNOB = Object.freeze({attackBeats: 1 / 8, maxReleaseBeats: 2, releaseSteps: 8})

// Measured in WebKit and Chromium (test/browser/fx_remix_sound.mjs): every lap round a feedback
// loop takes one render quantum (128 frames) longer than its DelayNode says. A delay inside a
// loop is that much shorter, so the repeats keep the beat instead of drifting 3 ms a lap.
const RENDER_QUANTUM = 128
function loopDelayS(seconds, sampleRate) {
  const frames = Math.round(seconds * sampleRate) - RENDER_QUANTUM
  return Math.max(RENDER_QUANTUM, frames) / sampleRate
}


// How many beats of its line an echo throw catches: the most of CATCH.beats that is sung (from the
// line's start to where the voice stops) and that the rest after it holds, so the first repeat is
// whole before the voice is back. Unmeasured, one beat. Half a bar at most unless the throw is long.
export function catchBeats(spot, beat, grid) {
  if (spot.gapMs == null) return 1
  const stopMs = spot.stopMs ?? spot.endMs, slack = CATCH.slackBeats
  const motifStart = Math.max((spot.lineFromMs ?? spot.startMs) - CATCH.preBeats * beat, advance(grid, stopMs, -4, beat))
  const wholeMotif = repeatedMotif(spot.label) && motifStart >= (spot.plannedFromMs ?? -Infinity) - 1
  return CATCH.beats.find(b => (spot.lush || wholeMotif || b <= CATCH.shortMax) &&
    advance(grid, stopMs, -b, beat) >= (spot.lineFromMs ?? spot.startMs) - slack * beat &&
    advance(grid, stopMs, b, beat) <= stopMs + spot.gapMs + slack * beat) ?? 1
}

// Preserve the fraction of the beat on which a word or an accent fell. A shift from the
// nearest stroke would move a baião pickup onto the downbeat.
function advance(grid, ms, count, fallbackBeat) {
  if (!grid?.tracked) return ms + count * fallbackBeat
  const left = grid.line(ms, 1, "floor")
  const fraction = (ms - left) / (grid.shift(left, 1) - left)
  return grid.shift(left, fraction + count)
}

// Use the two strokes around the pickup, even if the tempo changes between
// arming and landing. A short line must never borrow the previous words.
export function measuredThrowStart(lineFromMs, stopMs, beat, grid) {
  return Math.max(lineFromMs, advance(grid, stopMs, -0.5, beat))
}

export function minGapMs(kind, beat) {
  return kind === "salao" ? Math.max(ROOM.minGapMs, beat) : beat
}

// "1:05": a place on the record, as the DJ reads it.
export function clock(ms) {
  const s = Math.max(0, Math.floor((ms || 0) / 1000))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}

// Two sung lines are the same line when their words are (case and punctuation aside).
export const lineKey = label => (label || "").toLowerCase().replace(/[^\p{L}\p{N} ]/gu, "").trim()

// A measured line made of a repeated word or short phrase is a single musical motif.
// Line timestamps cannot locate individual words, so never invent word boundaries.
export function repeatedMotif(label) {
  const words = (label || "").toLowerCase().match(/\p{L}+/gu) || []
  for (let n = 1; n <= Math.min(4, words.length / 2); n++) {
    if (words.length % n === 0 && words.slice(0, n).some(word => word.length >= 3) &&
      words.every((word, i) => word === words[i % n])) return true
  }
  return false
}

// Keep a repeated sung motif coloured only when it has a measured exit to breathe.
export function radioMotifFits(span, beat) {
  const length = span.voiceEndMs - span.fromMs
  return span.voiceEndMs != null && repeatedMotif(span.line.label) && length >= beat && length <= PHRASE_BEATS * beat &&
    Math.min(span.gapMs ?? 0, span.nextMs - span.voiceEndMs) >= 2 * beat
}

// Where an effect should act, in recording milliseconds, or null.
// For a refused throw, the booth can look for a measured rest through the rest of the record.
// beatTimes: the beats the analyzer tracked on the record; the grid follows them (beat_grid.js).
export function findSpot(kind, {positionMs, bpm, gridPhaseMs = 0, lyrics = [], durationMs = Infinity, beats = null,
  nextMeasuredRest = false, beatTimes = null, loop = null}) {
  if (!ONE_CLICK_FX.includes(kind) || !(bpm > 0)) return null
  const beat = 60_000 / bpm, grid = beatGrid({beats: beatTimes, bpm, phaseMs: gridPhaseMs})
  const earliest = positionMs + MIN_AHEAD_MS
  const start = grid.line(earliest, 1, "ceil")
  const spot = (startMs, endMs, anchor, label = null, gapMs = null) => startMs < durationMs
    ? {kind, startMs, endMs: Math.min(endMs, durationMs), anchor, label, gapMs,
      voiceAtMs: gapMs == null ? null : endMs + gapMs}
    : null
  // A throw hangs on a line's own stop (lyrics_lane.js lineSpans), never on a stand-in.
  const lines = lineSpans(lyrics, durationMs).filter(span => span.stopMs != null)

  if (BEDS.includes(kind)) {
    // The block ends on the next phrase's downbeat that leaves room for all of it.
    // The Queda is always its one bar; the Tremolo takes whole bars only.
    const held = FX_BLOCKS.includes(beats) && kind !== "queda" && kind !== "acento" && (kind !== "tremolo" || beats % BAR_BEATS === 0) && (!["horizonte", "calor", "suspensao", "foco", "oitava"].includes(kind) || [4, 8].includes(beats))
    const block = held ? beats : BED_BEATS[kind]
    const drop = grid.line(grid.shift(start, block), PHRASE_BEATS, "ceil")
    if (["repete", "horizonte", "acento", "calor", "suspensao", "foco", "oitava"].includes(kind) && drop > durationMs) return null
    const from = grid.shift(drop, -block)
    // A phrase outside a beat loop is unreachable. A manual sweep can
    // start on the loop's own pulse and run across successive passes.
    const padBeats = loop?.beats ?? loop?.resizedBeats
    if (["subida", "jato", "phaser"].includes(kind) && loop?.on && padBeats >= 0.5 &&
        from >= loop.endMs && positionMs >= loop.startMs && positionMs < loop.endMs) {
      const step = (loop.endMs - loop.startMs) / padBeats
      // A late press may need the following pass. The wrap will re-arm
      // the pending timer even when the record itself ends at this loop.
      const pulse = Math.min(step, loop.endMs - loop.startMs)
      const next = loop.startMs + Math.ceil((earliest - loop.startMs) / pulse) * pulse
      return {kind, startMs: next, endMs: next + block * step, loop, anchor: "batida", label: null,
        gapMs: null, voiceAtMs: null}
    }
    return spot(from, drop, "frase")
  }

  if (kind === "reverso") {
    // The next line the voice comes back on after a rest that holds the whole swell.
    const swell = REVERSO.beats * beat
    const next = lines.find((span, i) => span.fromMs - swell >= earliest && (i === 0 || span.fromMs - lines[i - 1].stopMs >= swell))
    return next ? spot(next.fromMs - swell, next.fromMs, "voz", next.line.label) : null
  }

  if (kind === "plateia") {
    // A line the song sings more than once (a chorus) is the one the floor knows.
    const counts = new Map()
    for (const span of lines) counts.set(lineKey(span.line.label), (counts.get(lineKey(span.line.label)) || 0) + 1)
    const lead = beat / 8
    const ahead = lines.filter(span => span.fromMs - lead >= earliest)
    const chorus = ahead.find(span => counts.get(lineKey(span.line.label)) > 1 &&
      span.fromMs <= start + PLATEIA.refrainWindowBeats * beat)
    const next = chorus || ahead.find(span => span.fromMs <= start + PLATEIA.lineWindowBeats * beat)
    return next ? spot(next.fromMs - lead, next.stopMs, "voz", next.line.label) : null
  }

  if (kind === "radio") {
    const motif = lines.find(span => radioMotifFits(span, beat) &&
      span.fromMs >= start && span.fromMs <= start + VOICE_WINDOW_BEATS * beat)
    if (motif) return spot(Math.max(start, advance(grid, motif.fromMs, -1, beat)), motif.voiceEndMs, "voz", motif.line.label)
    const voice = lines.find(span => span.fromMs >= start + RADIO_MIN_BEATS * beat)
    if (voice && voice.fromMs <= start + VOICE_WINDOW_BEATS * beat) return spot(start, voice.fromMs, "voz", voice.line.label)
    return spot(start, grid.line(grid.shift(start, RADIO_MIN_BEATS), PHRASE_BEATS, "ceil"), "frase")
  }

  const refined = lines.some(span => span.gapMs != null)
  const window = (refined ? FIT_WINDOW_BEATS : VOICE_WINDOW_BEATS) * beat
  for (const {line, fromMs, stopMs: end, voiceEndMs, gapMs: measuredGap, nextMs} of lines) {
    // A measured rest and the next transcribed entry are separate observations.
    // If the full lyric is available, the earlier return protects the next word.
    const gapMs = measuredGap == null ? null : Math.min(measuredGap, Math.max(0, nextMs - end))
    // Refined lyrics without a located stop mean the singer carries on: not a rest.
    if ((refined && voiceEndMs == null) || (nextMeasuredRest && gapMs == null)) continue
    // A located end is the last syllable; Whisper's own end gets a whole beat of slack. A located
    // echo throw opens earlier, on the words it catches (sizeSpot), as far as the needle allows.
    const from = voiceEndMs == null ? Math.max(fromMs, end - beat) : measuredThrowStart(fromMs, end, beat, grid)
    if (from < earliest) continue
    if (!nextMeasuredRest && end - positionMs > window) break
    if (gapMs != null && gapMs < minGapMs(kind, beat)) continue
    return {...spot(from, end, "voz", line.label, gapMs), lineFromMs: fromMs, located: voiceEndMs != null}
  }
  return refined || nextMeasuredRest ? null : spot(start, start + beat, "batida")
}

// A band move of the roteiro (Subida into a section, Rádio into the first voice) sounds
// where it was planned, not on the next phrase of the grid. A start already behind the
// needle moves up to it; under a beat of room there is nothing left to play.
export function plannedSpot(kind, move, {positionMs, bpm, durationMs = Infinity}) {
  if (!ONE_CLICK_FX.includes(kind) || !(bpm > 0)) return null
  const verse = kind === "salao" && move.verse
  const plannedEnd = verse ? move.tailMs : move.landMs
  const startMs = Math.max(move.fromMs, positionMs + MIN_AHEAD_MS), endMs = Math.min(plannedEnd, durationMs)
  // Both gestures need the whole passage. Seeking into a verse cannot trigger a fragment.
  if ((verse || kind === "repete" || kind === "horizonte" || kind === "acento" || kind === "calor" || kind === "suspensao" || kind === "foco" || kind === "oitava") && (startMs > move.fromMs || endMs < plannedEnd)) return null
  if (!(endMs - startMs >= 60_000 / bpm)) return null
  return {kind, startMs, endMs, anchor: ["radio", "reverso"].includes(kind) ? "voz" : "frase", label: move.label ?? null, gapMs: null, voiceAtMs: null,
    ...(verse ? {verse: true} : {}),
    ...(move.answer ? {answer: true} : {}), ...(move.sliceBeats ? {sliceBeats: move.sliceBeats} : {})}
}

// The block that suits a spot: a short rest takes a short throw, and the radio
// runs to the voice it opens on.
export function recommendedBeats(spot, bpm, grid) {
  const beat = 60_000 / bpm
  const rest = spot.gapMs == null ? null : spot.gapMs / beat
  if (CATCHES.includes(spot.kind) && spot.located) return catchBeats(spot, beat, grid)
  if (spot.kind === "eco" || spot.kind === "pingpong" || spot.kind === "dub") {
    // A long throw keeps its send open over a whole bar when the rest holds the repeats.
    if (spot.lush) return rest == null || rest >= 3 ? 4 : 2
    return rest == null || rest >= 3 ? 2 : 1
  }
  if (BEDS.includes(spot.kind)) return BED_BEATS[spot.kind]
  if (spot.kind === "reverso") return REVERSO.beats
  if (spot.kind === "salao") return rest == null || rest >= 6 ? 4 : 2
  const span = (spot.endMs - spot.startMs) / beat
  return FX_BLOCKS.reduce((best, b) => Math.abs(b - span) < Math.abs(best - span) ? b : best)
}

// How long a spot sounds. A throw opens on the last syllable and stays open for its
// block; the radio, left alone, still opens where the voice comes in.
export function sizeSpot(spot, {bpm, beats = null, durationMs = Infinity, earliestMs = -Infinity, grid}) {
  const beat = 60_000 / bpm
  const recommended = recommendedBeats(spot, bpm, grid)
  // A band block was already sized to end on its downbeat (findSpot, plannedSpot), the swell on its word.
  if (spot.verse || BEDS.includes(spot.kind) || spot.kind === "reverso") return {...spot, beats: (spot.endMs - spot.startMs) / beat, recommendedBeats: recommended}
  // An echo throw catches whole words: from `catch` beats before the voice stops (a hand's block,
  // up to a bar) to just after it, and repeats them `catch` beats apart.
  // Only where the voice's stop was located: Whisper's own end is a beat loose, so a throw there
  // keeps the knob (opens a beat before it and lets go through the rest).
  if (CATCHES.includes(spot.kind) && spot.anchor === "voz" && spot.located) {
    const want = FX_BLOCKS.includes(beats) ? Math.min(beats, CATCH.beats[0]) : recommended
    const stopMs = spot.stopMs ?? spot.endMs
    // Fired with the line already under way: the most of it still ahead of the needle. Under a beat
    // left, it catches what is (the last syllable) and still repeats on the beat.
    const caught = CATCH.beats.find(b => b <= want && advance(grid, stopMs, -b, beat) >= earliestMs) ?? 1
    const startMs = Math.max((spot.lineFromMs ?? spot.startMs) - CATCH.preBeats * beat, advance(grid, stopMs, -caught, beat), Math.min(earliestMs, spot.startMs))
    return {...spot, startMs, endMs: Math.min(advance(grid, stopMs, CATCH.closeBeats, beat), durationMs), stopMs, catchBeats: caught,
      beats: caught, recommendedBeats: recommended}
  }
  // Left alone, the radio opens on the voice and the plateia covers its whole line.
  const chosen = FX_BLOCKS.includes(beats) ? beats : ["radio", "plateia"].includes(spot.kind) ? null : recommended
  if (chosen == null) return {...spot, beats: (spot.endMs - spot.startMs) / beat, recommendedBeats: recommended}
  // A throw Auto sizes lets go before the voice is back: its send would catch the next line's first
  // word (measured on the DJ's records, a Dub's send was still open as the singer came back in a
  // third of its rests). A hand's own block is the hand's.
  const before = THROWS.includes(spot.kind) && spot.voiceAtMs != null && !FX_BLOCKS.includes(beats)
    ? spot.voiceAtMs - beat * CATCH.closeBeats : Infinity
  return {...spot, endMs: Math.min(advance(grid, spot.startMs, chosen, beat), durationMs, Math.max(before, spot.startMs + beat * CATCH.closeBeats)),
    beats: chosen, recommendedBeats: recommended}
}

// The measured rest is the loud-return boundary. A nearby transcribed entrance
// can carry a quiet residual answer, never a new send. No known entrance means no bridge.
function reentryFor(rest, beat) {
  const next = rest?.nextVoiceMs
  return Number.isFinite(next) && rest.toMs > rest.fromMs && next >= rest.toMs &&
    next - rest.toMs <= ECHO.bridgeGapBeats * beat ? next : null
}

// A hand's one-click throw has the full lyric context instead of Auto's
// planned rest. A plain room can use a measured rest; echoes need a complete
// measured catch and nearby entrance as well. Explicit blocks keep their
// manual meaning, and missing or conflicting vocal evidence stays conservative.
function manualVoiceRest(kind, spot, lyrics, beat, durationMs, explicitBeats) {
  const room = kind === "salao"
  if (!spot.located || (room && explicitBeats != null)) return null
  if (!room && (!CATCHES.includes(kind) || spot.catchBeats > spot.recommendedBeats ||
    (kind === "eco" && spot.catchBeats !== 4))) return null
  const spans = lineSpans(lyrics, durationMs)
  const span = spans.find(s => s.fromMs === spot.lineFromMs && (room ? s.voiceEndMs != null : s.voiceEndMs === spot.stopMs))
  const next = span && spans[span.index + 1]
  if (!span || !next || span.gapMs == null || (!room && spot.startMs > span.fromMs + beat / 8)) return null
  const rest = {fromMs: Math.max(span.voiceEndMs, span.endMs ?? span.voiceEndMs),
    toMs: Math.min(span.voiceEndMs + span.gapMs, next.fromMs, durationMs), nextVoiceMs: next.fromMs}
  const overlaps = (other, from, to) => other.fromMs < to && Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > from
  if (room) {
    // A held room remains the DJ's own gesture. A plain press can use the
    // same measured rest as Auto, without letting a different voice enter it.
    return rest.toMs - rest.fromMs >= ROOM.minGapMs && !spans.some(other => other !== span &&
      overlaps(other, span.fromMs, rest.toMs)) ? rest : null
  }
  if (rest.toMs - rest.fromMs < beat || reentryFor(rest, beat) == null ||
    spans.some(other => other !== span && overlaps(other, span.fromMs, rest.fromMs))) return null
  const competing = releaseBeats => spans.some(other => other !== span && other !== next &&
    overlaps(other, rest.toMs, next.fromMs + releaseBeats * beat))
  if (competing(ECHO.bridgeReleaseBeats)) return null
  return {...rest, softEntry: true, ...(kind === "eco" && !competing(ECHO.extendedReleaseBeats) ? {extendedTail: true} : {})}
}

function bridgeReleaseBeats(extendedTail) {
  return extendedTail ? ECHO.extendedReleaseBeats : ECHO.bridgeReleaseBeats
}

export function voiceReturnWindow(kind, plan, rest, durationMs = Infinity) {
  const next = CATCHES.includes(kind) ? reentryFor(rest, plan.beatMs) : null
  const hardEnd = Math.min(plan.tailEndMs, rest.toMs, durationMs)
  if (next == null) return {tailEndMs: hardEnd}
  const tailEndMs = Math.min(plan.tailEndMs, next + bridgeReleaseBeats(plan.extendedTail) * plan.beatMs, durationMs)
  return tailEndMs > hardEnd ? {tailEndMs, bridge: {fromMs: hardEnd, voiceAtMs: next}} : {tailEndMs: hardEnd}
}

// The numbers one spot will sound like, in recording milliseconds.
export function planFor(spot, {bpm, rate = 1, grid, rest}) {
  const beat = 60_000 / bpm
  const length = spot.endMs - spot.startMs
  // The send lets go inside the block, never past it: half the block, at most two beats.
  const knob = {attackMs: Math.min(beat * KNOB.attackBeats, length / 4),
    fadeFromMs: spot.endMs - Math.min(length / 2, beat * KNOB.maxReleaseBeats)}
  const ducked = atMs => spot.voiceAtMs != null && atMs >= spot.voiceAtMs
  if (spot.kind === "eco" || spot.kind === "pingpong") {
    // A caught phrase repeats its own length apart; the send is open on the words and shut as the
    // voice stops (no knob release through the rest). A throw on the beat grid (no line) repeats on the beat.
    const reentry = reentryFor(rest, beat)
    const soft = !!rest?.softEntry && reentry != null && spot.catchBeats != null
    const extendedTail = soft && spot.kind === "eco" && rest.extendedTail === true
    const stride = soft ? spot.catchBeats / 2 : spot.catchBeats ?? 1
    const repeatAt = k => advance(grid, spot.startMs, stride * k, beat)
    const period = repeatAt(1) - spot.startMs
    const caught = spot.catchBeats != null
    const send = caught ? {attackMs: Math.min(beat * CATCH.attackBeats, length / 4), fadeFromMs: spot.stopMs} : knob
    const rests = spot.gapMs == null ? null : Math.floor(spot.gapMs / period)
    const minFeedback = Math.max(spot.lush ? LUSH_MIN_FEEDBACK : ECHO.minFeedback, reentry == null ? 0 : ECHO.bridgeFeedback)
    const feedback = extendedTail ? ECHO.extendedFeedback : rests == null
      ? ECHO.unknownFeedback
      : Math.min(soft ? ECHO.bridgeFeedback : ECHO.maxFeedback, Math.max(minFeedback, 10 ** (ECHO.tailFloorDb / (20 * Math.max(rests, 1)))))
    const repeats = []
    // Keep the very last quiet tap if needed to carry the handoff; the return envelope
    // still closes at the bounded next entrance. The eight-tap cap is unchanged.
    for (let k = 1, level = 1; k <= ECHO.maxRepeats &&
      (20 * Math.log10(level) > ECHO.audibleDb || (soft && repeatAt(k - 1) + length < reentry + bridgeReleaseBeats(extendedTail) * beat)); k++, level *= feedback) {
      const atMs = repeatAt(k)
      const gain = reentry != null && atMs >= rest.toMs
        ? (atMs < reentry ? (extendedTail ? ECHO.extendedAtRest : ECHO.bridgeAtRest) :
          (extendedTail ? ECHO.extendedAtVoice : ECHO.bridgeAtVoice))
        : ducked(atMs) ? ECHO.duck : 1
      repeats.push({atMs, endMs: atMs + length, level: level * gain})
    }
    const returnLevel = spot.kind === "pingpong" ? PINGPONG.returnLevel : ECHO.returnLevel
    return {beatMs: beat, ...send, delayMs: period, catchBeats: spot.catchBeats ?? null, returnLevel, feedback, repeats,
      ...(extendedTail ? {extendedTail: true} : {}),
      ...(soft ? {softEntry: {fromMs: repeatAt(1), voiceEndMs: rest.fromMs},
        ...(spot.kind === "pingpong" ? {panSpread: 1} : {})} : {}),
      duckAtMs: spot.voiceAtMs, tailEndMs: repeats.at(-1)?.endMs ?? spot.endMs}
  }
  if (spot.kind === "salao") {
    const preDelayMs = beat / 4
    return {beatMs: beat, ...knob, returnLevel: spot.verse ? ROOM.verseReturnLevel : ROOM.returnLevel, duckLevel: spot.located ? ECHO.duck : ROOM.duck, rt60Ms: ROOM_TAIL_MS * rate, preDelayMs,
      duckAtMs: spot.voiceAtMs, tailEndMs: spot.verse ? spot.endMs : spot.endMs + preDelayMs + ROOM_TAIL_MS * rate}
  }
  if (spot.kind === "plateia") {
    const releaseMs = Math.min(beat * PLATEIA.releaseBeats, length / 3)
    return {beatMs: beat, attackMs: Math.min(beat / 8, length / 4), releaseMs, dipDb: PLATEIA.dipDb, tailEndMs: spot.endMs}
  }
  if (spot.kind === "dub") {
    const step = beat * DUB.repeatBeats, repeats = []
    for (let k = 1, level = 1; k <= DUB.maxRepeats && 20 * Math.log10(level) > DUB.audibleDb; k++, level *= DUB.feedback) {
      const atMs = spot.startMs + k * step
      repeats.push({atMs, endMs: spot.endMs + k * step, level: ducked(atMs) ? level * DUB.duck : level})
    }
    return {beatMs: beat, ...knob, delayMs: step, returnLevel: DUB.returnLevel, feedback: DUB.feedback, lowHz: DUB.lowHz,
      highHz: DUB.highHz, repeats, duckAtMs: spot.voiceAtMs, duckLevel: DUB.duck, tailEndMs: repeats.at(-1)?.endMs ?? spot.endMs}
  }
  if (spot.kind === "jato") {
    // One sweep down and back up across the block; the wet comes in and leaves like a knob.
    return {beatMs: beat, ...knob, baseMs: JATO.baseMs, depthMs: JATO.depthMs, periodMs: length, feedback: JATO.feedback,
      wet: JATO.wet, tailEndMs: spot.endMs}
  }
  if (spot.kind === "varredura") {
    // Whole cycles that end open on the block's last beat: open → lowHz → open, each cycleMs.
    const cycles = Math.max(1, Math.round(length / (beat * VARREDURA.cycleBeats)))
    return {beatMs: beat, lowHz: VARREDURA.lowHz, highHz: VARREDURA.highHz, cycleMs: length / cycles, cycles, q: VARREDURA.q,
      tailEndMs: spot.endMs}
  }
  if (spot.kind === "repete") {
    // The first slice plays dry and is caught; the catch then plays to the block's end. A dancer
    // needs a count: the slice sounds 2 or 4 times in all. Auto names its slice (spot.sliceBeats);
    // a hand's block is four plays of a quarter of it (one beat: two halves). A block that is not
    // whole beats (the record ends, the needle is past its start) has no count: plays 0.
    const blockBeats = grid?.tracked
      ? FX_BLOCKS.find(n => Math.abs(advance(grid, spot.startMs, n, beat) - spot.endMs) < 1) ?? 0
      : Math.round(length / beat * 1e6) / 1e6
    const sliceBeats = spot.sliceBeats ?? (blockBeats <= 1 ? blockBeats / 2 : blockBeats / 4)
    const plays = blockBeats > 0 && Number.isInteger(blockBeats) ? blockBeats / sliceBeats : 0
    const sliceMs = plays ? length / plays : beat * sliceBeats
    return {...(spot.answer ? {answerGain: ANSWER.gain} : {}), beatMs: beat, sliceMs, plays, captureEndMs: spot.startMs + sliceMs, repeats: Math.max(0, plays - 1), tailEndMs: spot.endMs}
  }
  if (spot.kind === "subida") return {beatMs: beat, topHz: SUBIDA.topHz, tailEndMs: spot.endMs}
  if (spot.kind === "queda") return {beatMs: beat, hz: QUEDA.hz, tailEndMs: spot.endMs}
  if (spot.kind === "reverso") {
    // The swell is the block (shorter when the needle is already past its start) and ends on the word.
    return {beatMs: beat, swellMs: length, takeMs: beat * REVERSO.takeBeats, level: REVERSO.level, riseDb: REVERSO.riseDb,
      tailEndMs: spot.endMs}
  }
  if (spot.kind === "phaser") {
    // Whole sweeps that end where they started: lowHz → highHz → lowHz, each cycleMs.
    const cycles = Math.max(1, Math.round(length / (beat * PHASER.cycleBeats)))
    return {beatMs: beat, ...knob, lowHz: PHASER.lowHz, highHz: PHASER.highHz, cycleMs: length / cycles, cycles, mix: PHASER.mix,
      tailEndMs: spot.endMs}
  }
  if (spot.kind === "suspensao") {
    const length = spot.endMs - spot.startMs
    return {beatMs: beat, riseAtMs: spot.startMs + Math.min(SUSPENSION.riseBeats * beat, length * .4),
      fallAtMs: spot.endMs - Math.min(SUSPENSION.fallBeats * beat, length * .42), tailEndMs: spot.endMs}
  }
  if (spot.kind === "oitava") {
    const length = spot.endMs - spot.startMs
    return {beatMs: beat, riseAtMs: spot.startMs + Math.min(OCTAVE.riseBeats * beat, length * .4),
      fallAtMs: spot.endMs - Math.min(OCTAVE.fallBeats * beat, length * .42), tailEndMs: spot.endMs}
  }
  if (spot.kind === "foco") return {beatMs: beat, crestAtMs: (spot.startMs + spot.endMs) / 2, tailEndMs: spot.endMs}
  if (spot.kind === "calor") return {beatMs: beat, crestAtMs: (spot.startMs + spot.endMs) / 2, tailEndMs: spot.endMs}
  if (spot.kind === "acento") return {beatMs: beat, tailEndMs: spot.endMs, accents: []}
  if (spot.kind === "horizonte") return {beatMs: beat, lowHz: HORIZONTE.lowHz, wideAtMs: (spot.startMs + spot.endMs) / 2, tailEndMs: spot.endMs}
  if (spot.kind === "tremolo") {
    // Whole eighths counted back from the block's end (its "one"): a block that starts late
    // waits for the next eighth of the grid, and every eighth, the last one too, is whole.
    const stepMs = beat * TREMOLO.stepBeats, steps = Math.floor(length / stepMs + 1e-6)
    return {beatMs: beat, depth: TREMOLO.depth, stepMs, steps, fromMs: spot.endMs - steps * stepMs, tailEndMs: spot.endMs}
  }
  // A short Rádio gesture leaves a third of its block for each smooth edge.
  // A longer one spends one local beat entering and one leaving.
  const sweep = Math.min(beat, length / 3)
  return {beatMs: beat, closeEndMs: spot.startMs + sweep, openFromMs: spot.endMs - sweep, tailEndMs: spot.endMs}
}

// This conservative signal gate does not identify noise in a mixture; it declines
// hot, compressed or upper-band-heavy windows instead of adding more harmonics to them.
const calorMeasurements = new WeakMap()
export function calorProfile(audio, fromMs, toMs) {
  if (!audio || audio.sampleRate < 22050 || ![1, 2].includes(audio.numberOfChannels) || !(toMs > fromMs)) return null
  const key = `${fromMs}:${toMs}`
  let cache = calorMeasurements.get(audio)
  if (!cache) { cache = new Map(); calorMeasurements.set(audio, cache) }
  if (cache.has(key)) return cache.get(key)
  const profile = measureCalor(audio, fromMs, toMs)
  if (cache.size >= 64) cache.delete(cache.keys().next().value)
  cache.set(key, profile)
  return profile
}

function measureCalor(audio, fromMs, toMs) {
  const rate = audio.sampleRate, from = Math.round(fromMs * rate / 1000), to = Math.round(toMs * rate / 1000)
  const length = to - from, channels = audio.numberOfChannels
  if (from < 0 || length < rate / 2 || length > rate * 16) return null
  const coloured = []
  let peak = 0, full = 0, middle = 0, upper = 0
  for (let ch = 0; ch < channels; ch++) {
    const x = audio.getChannelData(ch)
    if (to > x.length) return null
    const midHigh = biquad("highpass", CALOR.lowHz, rate), midLow = biquad("lowpass", CALOR.highHz, rate)
    const hissHigh = biquad("highpass", 6000, rate), hissLow = biquad("lowpass", Math.min(11000, rate * .45), rate)
    const z = new Float32Array(length)
    for (let i = from; i < to; i++) {
      const v = x[i]
      peak = Math.max(peak, Math.abs(v))
      if (peak > CALOR.peak) return null
      full += v * v
      const m = midLow(midHigh(v)), h = hissLow(hissHigh(v))
      z[i - from] = m
      middle += m * m
      upper += h * h
    }
    coloured.push(z)
  }
  const crest = 20 * Math.log10(peak / Math.max(Math.sqrt(full / (length * channels)), 1e-9))
  if (crest < CALOR.crest || upper > middle * CALOR.highRatio || middle < 1e-6) return null
  const drive = Math.min(80, 2.8 / Math.max(.035, 1.65 * Math.sqrt(middle / (length * channels))))
  // The safety scan above covers every sample. The colour calibration only needs
  // a representative sample of the window, so bound its nonlinear work.
  const blockLength = Math.min(length, Math.round(rate * .125))
  const blockCount = Math.min(8, Math.floor(length / blockLength))
  const starts = Array.from({length: blockCount}, (_, i) => Math.round(i * (length - blockLength) / Math.max(1, blockCount - 1)))
  let dot = 0, sampledMiddle = 0
  for (const band of coloured) for (const start of starts) {
    for (let i = start; i < start + blockLength; i++) {
      const x = band[i]
      dot += Math.tanh(drive * x) / drive * x
      sampledMiddle += x * x
    }
  }
  if (sampledMiddle < 1e-6) return null
  const linear = dot / sampledMiddle
  let difference = 0
  for (const band of coloured) for (const start of starts) {
    const high = biquad("highpass", CALOR.residualLowHz, rate), low = biquad("lowpass", CALOR.residualHighHz, rate)
    for (let i = start; i < start + blockLength; i++) {
      const x = band[i]
      const residual = low(high(Math.tanh(drive * x) / drive - linear * x))
      difference += residual * residual
    }
  }
  if (difference < 1e-8) return null
  return {drive, linear, returnGain: Math.min(4, CALOR.amount * Math.sqrt(sampledMiddle / difference)), crest, peak}
}

// A real attack, not an extra copy: look for the strongest short rising edge close
// to each local beat. A quiet/steady note or a hot transient gets no support.
const accentMeasurements = new WeakMap()
export function accentsIn(audio, fromMs, toMs) {
  if (!audio || !(audio.numberOfChannels > 0) || !(audio.sampleRate > 0) || !(toMs > fromMs)) return []
  const key = `${fromMs}:${toMs}`
  let cache = accentMeasurements.get(audio)
  if (!cache) { cache = new Map(); accentMeasurements.set(audio, cache) }
  if (cache.has(key)) return cache.get(key)
  const rate = audio.sampleRate, l = audio.getChannelData(0)
  const r = audio.numberOfChannels > 1 ? audio.getChannelData(1) : l
  const sample = i => (l[i] + r[i]) / 2
  const at = ms => Math.round(ms * rate / 1000)
  const beat = (toMs - fromMs) / ACENTO.beats, window = Math.max(1, at(12)), hop = Math.max(1, at(3))
  const radius = at(Math.min(80, beat / 5)), accents = []
  const power = start => {
    let sum = 0
    for (let i = start; i < start + window; i++) sum += sample(i) ** 2
    return Math.sqrt(sum / window)
  }
  for (const target of [fromMs + beat, toMs - beat]) {
    const centre = at(target)
    if (centre - radius - window < 0 || centre + radius + at(ACENTO.releaseMs) >= Math.min(l.length, r.length)) continue
    let best = null, rise = ACENTO.minRise
    for (let i = centre - radius; i <= centre + radius; i += hop) {
      const before = power(i - window), after = power(i)
      if (after - before > rise && after > 1.4 * before) { rise = after - before; best = i }
    }
    if (best == null) continue
    let peak = 0
    for (let i = best - at(ACENTO.attackMs); i < best + at(ACENTO.releaseMs); i++) peak = Math.max(peak, Math.abs(l[i]), Math.abs(r[i]))
    const gain = Math.min(ACENTO.gain, 0.95 / Math.max(peak, 1e-6) - 1)
    if (gain < 0.2) continue
    const attackMs = best / rate * 1000
    accents.push({attackMs, fromMs: Math.max(fromMs, attackMs - ACENTO.attackMs),
      toMs: Math.min(toMs, attackMs + ACENTO.releaseMs), gain})
  }
  if (cache.size >= 64) cache.delete(cache.keys().next().value)
  cache.set(key, accents)
  return accents
}

// A widening branch adds only L-R, so mono sources and already-wide/hot passages get no move.
const horizonMeasurements = new WeakMap()
export function horizonGain(audio, fromMs, toMs) {
  return horizonEnvelope(audio, fromMs, toMs)?.gain ?? null
}

function horizonEnvelope(audio, fromMs, toMs) {
  if (!audio || audio.numberOfChannels !== 2 || !(audio.sampleRate > 0) || !(toMs > fromMs)) return null
  const key = `${Math.round(fromMs * audio.sampleRate / 1000)}:${Math.round(toMs * audio.sampleRate / 1000)}`
  let cache = horizonMeasurements.get(audio)
  if (!cache) { cache = new Map(); horizonMeasurements.set(audio, cache) }
  if (cache.has(key)) return cache.get(key)
  const envelope = measureHorizonEnvelope(audio, fromMs, toMs)
  // AudioBuffer identity belongs to the loaded record; re-tuning its roteiro reuses the same measurement.
  if (cache.size >= 64) cache.delete(cache.keys().next().value)
  cache.set(key, envelope)
  return envelope
}

function measureHorizonEnvelope(audio, fromMs, toMs) {
  const rate = audio.sampleRate, left = audio.getChannelData(0), right = audio.getChannelData(1)
  const from = Math.round(fromMs * rate / 1000), to = Math.round(toMs * rate / 1000)
  if (from < 0 || to > Math.min(left.length, right.length)) return null
  if (to - from < rate / 2 || to - from > rate * 16) return null
  const [high, high2] = HORIZONTE.q.map(q => biquad("highpass", HORIZONTE.lowHz, rate, q))
  let midPower = 0, sidePower = 0, limit = HORIZONTE.highGain, heldLimit = limit
  for (let i = from; i < to; i++) {
    const l = left[i], r = right[i], mid = (l + r) / 2, side = high2(high((l - r) / 2))
    midPower += mid * mid
    sidePower += side * side
    // Bound each envelope against both channels. The longer hold has a
    // different worst-case sample, even though the peak ceiling is unchanged.
    const envelope = 1 - Math.abs(2 * (i - from) / (to - from) - 1)
    if (side !== 0 && envelope > 0) {
      const room = side > 0 ? HORIZONTE.peak - Math.max(l, -r) : HORIZONTE.peak - Math.max(-l, r)
      const available = room / Math.abs(side)
      limit = Math.min(limit, available / envelope)
      heldLimit = Math.min(heldLimit, available / Math.min(1, 4 * envelope))
    }
    if (Math.max(Math.abs(l), Math.abs(r)) > HORIZONTE.peak) return null
  }
  const ratio = Math.sqrt(sidePower / Math.max(midPower, 1e-12))
  if (ratio < HORIZONTE.minSideRatio) return null
  // Cache both measured ceilings. Manual and other profiles retain their original gain.
  const room = Math.min(limit, HORIZONTE.maxSideRatio / ratio - 1)
  return room >= HORIZONTE.minGain ? {gain: Math.min(room, HORIZONTE.maxGain), room, heldGain: Math.min(room, heldLimit)} : null
}

// Compare the filtered two beats with the music that will keep playing
// underneath them. Reject a missing phrase, a wash or a crowded peak.
const ANSWER = Object.freeze({lowHz: 420, highHz: 3600, gain: 0.6, edgeS: 0.025, closeHz: 900})
const answerChecks = new WeakMap()
export function canAnswer(audio, fromMs, landMs) {
  if (!audio) return false
  let cache = answerChecks.get(audio)
  if (!cache) { cache = new Map(); answerChecks.set(audio, cache) }
  const key = fromMs + ":" + landMs
  if (!cache.has(key)) {
    if (cache.size >= 128) cache.clear()
    cache.set(key, measureAnswer(audio, fromMs, landMs))
  }
  return cache.get(key)
}

function measureAnswer(audio, fromMs, landMs) {
  const rate = audio?.sampleRate
  const start = Math.round(fromMs * rate / 1000), size = Math.round((landMs - fromMs) * rate / 2000)
  if (!(rate > 0 && start >= 0 && size > 0 && start + 2 * size <= audio.length)) return false
  let first = 0, second = 0, dry = 0
  for (let c = 0; c < Math.min(2, audio.numberOfChannels); c++) {
    const pcm = audio.getChannelData(c)
    const high = biquad("highpass", ANSWER.lowHz, rate), low = biquad("lowpass", ANSWER.highHz, rate)
    for (let i = start; i < start + 2 * size; i++) {
      const y = low(high(pcm[i]))
      if (i < start + size) {
        first += y * y
        if (Math.abs(pcm[i + size]) + ANSWER.gain * Math.abs(y) > 0.96) return false
      } else {
        second += y * y
        dry += pcm[i] * pcm[i]
      }
    }
  }
  return second > 0 && first > second * 1.4 && first < second * 4 &&
    first * ANSWER.gain ** 2 < dry * 0.48
}

// A two-beat copy replaces the second half of this bar. Compare the pulse
// before scheduling it, including filter history before the capture.
const repeatChecks = new WeakMap()
export function balancedRepeat(audio, fromMs, landMs) {
  const rate = audio?.sampleRate
  const start = Math.round(fromMs * rate / 1000), end = Math.round(landMs * rate / 1000)
  if (!(rate > 0 && start >= 0 && end > start && end <= audio.length)) return false
  let cache = repeatChecks.get(audio)
  if (!cache) { cache = new Map(); repeatChecks.set(audio, cache) }
  const key = start + ":" + end
  if (cache.has(key)) return cache.get(key)
  const mid = Math.round((start + end) / 2)
  // Steady bass can hide a decaying note or a stronger answer. Only
  // measure the midrange for candidates that already preserve the pulse.
  const safe = balancedHalves(audio, start, mid, end, 40, 120, 1) &&
    balancedHalves(audio, start, mid, end, 250, 3500, 1.5)
  if (cache.size >= 128) cache.clear()
  cache.set(key, safe)
  return safe
}

function balancedHalves(audio, start, mid, end, lowHz, highHz, maxDb) {
  const rate = audio.sampleRate
  let first = 0, second = 0
  for (let c = 0; c < Math.min(2, audio.numberOfChannels); c++) {
    const pcm = audio.getChannelData(c)
    const high = biquad("highpass", lowHz, rate), low = biquad("lowpass", highHz, rate)
    for (let i = Math.max(0, start - Math.ceil(rate / 10)); i < end; i++) {
      const y = low(high(pcm[i]))
      if (i < start) continue
      if (i < mid) first += y * y
      else second += y * y
    }
  }
  return first > 0 && second > 0 && Math.abs(10 * Math.log10(first / second)) <= maxDb
}

// The AM band over a stretch of the decoded record: how much quieter it is in dB
// (0..max, the makeup that level-matches it) and its envelope at `bps` bins per
// second, for the screen's "with the effect" trace.
// A two-pole Butterworth section, sample by sample.
function biquad(type, hz, sampleRate, q = Math.SQRT1_2) {
  const w = 2 * Math.PI * hz / sampleRate, alpha = Math.sin(w) / (2 * q), cos = Math.cos(w)
  const [b0, b1, b2] = type === "lowpass" ? [(1 - cos) / 2, 1 - cos, (1 - cos) / 2] : [(1 + cos) / 2, -(1 + cos), (1 + cos) / 2]
  const a0 = 1 + alpha, a1 = -2 * cos, a2 = 1 - alpha
  let x1 = 0, x2 = 0, y1 = 0, y2 = 0
  return x => {
    const y = (b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
    x2 = x1; x1 = x; y2 = y1; y1 = y
    return y
  }
}

const rmsOf = (samples, from = 0, to = samples.length) => {
  let sum = 0
  for (let i = from; i < to; i++) sum += samples[i] * samples[i]
  return Math.sqrt(sum / Math.max(1, to - from))
}

// The reverse echo's sound, from the decoded record (mono samples): `takeMs` of the line that
// starts at atMs, voice band only, turned round, poured into a small room (four combs and two
// all-passes) and turned round again, so the room's tail comes BEFORE the word. What is returned
// is only that tail, swellMs long: it rises riseDb to its end, which belongs on atMs, and its
// last 100 ms are REVERSO.level of the take's own voice-band level. null where the record has
// no such stretch or nothing sounds in it.
export function reverseSwell(pcm, sampleRate, {atMs, swellMs, takeMs, leadAudio, presence}) {
  const from = Math.round(atMs / 1000 * sampleRate), take = Math.round(takeMs / 1000 * sampleRate)
  const length = Math.round(swellMs / 1000 * sampleRate)
  if (!pcm?.length || !(sampleRate > 0) || from < 0 || from + take > pcm.length || length < sampleRate / 10 || take < 1) return null
  const high = biquad("highpass", ECHO.lowHz, sampleRate), low = biquad("lowpass", ECHO.highHz, sampleRate)
  const word = Float32Array.from(pcm.subarray(from, from + take), x => low(high(x)))
  const level = rmsOf(word)
  if (level < REVERSO.minRms) return null
  // Each comb loses riseDb over the swell's length, so the turned tail rises that much.
  const combs = REVERSO.combsMs.map(ms => {
    const size = Math.max(1, Math.round(ms / 1000 * sampleRate))
    return {line: new Float32Array(size), at: 0, feedback: 10 ** (-REVERSO.riseDb / 20 * size / length)}
  })
  const diffusers = REVERSO.diffuseMs.map(ms => ({line: new Float32Array(Math.max(1, Math.round(ms / 1000 * sampleRate))), at: 0}))
  const swell = new Float32Array(length)
  for (let n = 0; n < take + length; n++) {
    const x = n < take ? word[take - 1 - n] : 0
    let y = 0
    for (const comb of combs) {
      const out = comb.line[comb.at]
      comb.line[comb.at] = x + out * comb.feedback
      comb.at = (comb.at + 1) % comb.line.length
      y += out
    }
    for (const stage of diffusers) {
      const delayed = stage.line[stage.at], into = y + delayed * REVERSO.diffuse
      stage.line[stage.at] = into
      stage.at = (stage.at + 1) % stage.line.length
      y = delayed - into * REVERSO.diffuse
    }
    if (n >= take) swell[length - 1 - (n - take)] = y
  }
  // A room's tail wobbles. Level it over levelS and give it one steady rise, riseDb up to its
  // end, so the swell is at its loudest right on the word and never before.
  const half = Math.max(1, Math.round(REVERSO.levelS / 2 * sampleRate)), power = new Float64Array(length + 1)
  for (let i = 0; i < length; i++) power[i + 1] = power[i] + swell[i] * swell[i]
  const around = i => {
    const from = Math.max(0, i - half), to = Math.min(length, i + half)
    return Math.sqrt((power[to] - power[from]) / (to - from))
  }
  let loudest = 0
  for (let i = 0; i < length; i++) loudest = Math.max(loudest, around(i))
  for (let i = 0; i < length; i++) swell[i] *= 10 ** (-REVERSO.riseDb * (1 - (i + 1) / length) / 20) / Math.max(around(i), loudest * 1e-3)
  const end = rmsOf(swell, Math.max(0, length - Math.round(sampleRate / 10)))
  if (!(end > 0)) return null
  const gain = REVERSO.level * level / end, fadeIn = Math.round(REVERSO.fadeInS * sampleRate), fadeOut = Math.round(EDGE_S * sampleRate)
  for (let i = 0; i < length; i++) swell[i] *= gain * Math.min(1, i / fadeIn, (length - 1 - i) / fadeOut)
  if (leadAudio?.sampleRate === sampleRate && from >= length) extendLead(swell, leadAudio, from - length, presence)
  return swell
}

// Bring the approach forward without changing the calibrated final 100 ms.
// Keep the original shape if either dry channel lacks room for the lead.
function extendLead(swell, audio, start, presence) {
  const rise = {pouco: 9, normal: 21, muito: 30}[presence] ?? 18
  const until = swell.length - Math.round(audio.sampleRate / 10)
  if (until <= 0 || !audio.numberOfChannels || audio.length < start + until) return
  const left = audio.getChannelData(0), right = audio.numberOfChannels > 1 ? audio.getChannelData(1) : left
  const lead = new Float32Array(until)
  for (let i = 0; i < until; i++) {
    lead[i] = swell[i] * 10 ** (rise * (1 - i / until) / 20)
    const dry = Math.max(Math.abs(left[start + i]), Math.abs(right[start + i]))
    if (dry + Math.abs(lead[i]) > 0.85) return
  }
  swell.set(lead)
}

// The loudest sample of each bin, `bps` bins a second: an envelope the wave can draw.
function binPeaks(samples, sampleRate, bps = 50) {
  const binSize = sampleRate / bps, peaks = new Array(Math.ceil(samples.length / binSize)).fill(0)
  for (let i = 0; i < samples.length; i++) {
    const bin = Math.floor(i / binSize)
    if (Math.abs(samples[i]) > peaks[bin]) peaks[bin] = Math.abs(samples[i])
  }
  return peaks.map(v => Math.round(v * 1000) / 1000)
}

export function bandLevel(samples, sampleRate, {lowHz = RADIO.lowHz, highHz = RADIO.highHz, bps = 50} = {}) {
  if (!samples?.length || !(sampleRate > 0)) return {db: 0, peaks: []}
  const high = biquad("highpass", lowHz, sampleRate), low = biquad("lowpass", highHz, sampleRate)
  const binSize = sampleRate / bps
  const peaks = new Array(Math.ceil(samples.length / binSize)).fill(0)
  let full = 0, band = 0
  for (let i = 0; i < samples.length; i++) {
    const x = samples[i], y = low(high(x))
    full += x * x
    band += y * y
    const bin = Math.floor(i / binSize)
    if (Math.abs(y) > peaks[bin]) peaks[bin] = Math.abs(y)
  }
  const db = band < 1e-12 ? 0 : Math.min(RADIO.maxMakeupDb, Math.max(0, 10 * Math.log10(full / band)))
  return {db, peaks: peaks.map(v => Math.round(v * 1000) / 1000)}
}

function measureDeck(deck, startMs, endMs, band = {}) {
  const audio = getDeckAudio(deck.trackId), pcm = getScratchPcm(deck.trackId)
  if (!audio || !pcm) return {db: 0, peaks: []}
  const at = ms => Math.max(0, Math.min(pcm.length, Math.round(ms / 1000 * audio.sampleRate)))
  return bandLevel(pcm.subarray(at(startMs), at(endMs)), audio.sampleRate, band)
}

// Match the first return to the energy of the captured words in the record. Both the
// filters and Ping-pong's stereo fold change that ratio from song to song. Bound the
// makeup for a quiet, bass-only break; the fixed mix remains available before decode.
function wordReturnLevel(kind, spot, fallback, {pcm, audio, sampleRate}, rate, spread = PINGPONG.spread) {
  if (!pcm?.length || !(sampleRate > 0)) return fallback
  const left = audio?.getChannelData(0) ?? pcm
  const right = audio?.numberOfChannels > 1 ? audio.getChannelData(1) : null
  const ping = kind === "pingpong", q = ping ? 10 ** (1 / 20) : Math.SQRT1_2
  const band = () => {
    const low = biquad("highpass", ECHO.lowHz, sampleRate * rate, q)
    const high = biquad("lowpass", ECHO.highHz, sampleRate * rate, q)
    return x => high(low(x))
  }
  const lFilter = band(), rFilter = band()
  const cross = ping ? Math.cos((1 - spread) * Math.PI / 2) : 0
  const first = Math.max(0, Math.round(spot.startMs * sampleRate / 1000))
  const last = Math.min(left.length, Math.round(spot.stopMs * sampleRate / 1000))
  let dry = 0, wet = 0
  for (let i = first; i < last; i++) {
    const l = left[i], fl = lFilter(l)
    dry += l * l
    wet += fl * fl
    if (right) {
      const r = right[i], fr = rFilter(r)
      dry += r * r
      wet += fr * fr + 2 * cross * fl * fr
    }
  }
  if (dry < 1e-8 || wet < 1e-8) return fallback
  const stereoPower = ping && !right ? 0.5 : 1
  return Math.min(fallback * Math.SQRT2, 0.5 * Math.sqrt(dry / (wet * stereoPower)))
}

// What each band effect takes out, for the screen's trace (the radio also gets its makeup).
const MEASURED_BAND = {
  radio: {},
  plateia: {lowHz: PLATEIA.bandLowHz, highHz: PLATEIA.bandHighHz},
  subida: {lowHz: SUBIDA.thinLowHz, highHz: 20_000},
  queda: {lowHz: QUEDA.hz, highHz: 20_000},
}

// The decoded record an effect reads its own sound from (the reverse echo): mono samples and their rate.
function recordOf(deck) {
  const audio = getDeckAudio(deck.trackId)
  return {pcm: getScratchPcm(deck.trackId), audio, sampleRate: audio?.sampleRate}
}

// A small seeded generator: the same room on every load, a different one per ear.
function seeded(seed) {
  let state = seed >>> 0
  return () => {
    state = (state + 0x6d2b79f5) >>> 0
    let t = Math.imul(state ^ (state >>> 15), 1 | state)
    t ^= t + Math.imul(t ^ (t >>> 7), 61 | t)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296 * 2 - 1
  }
}

// The salão's impulse response, one Float32Array per ear. The ConvolverNode
// normalizes it, so only its shape matters here.
export function roomImpulse(sampleRate) {
  const length = Math.round(ROOM.seconds * sampleRate)
  return [ROOM.reflections.left, ROOM.reflections.right].map((taps, ear) => {
    const data = new Float32Array(length), noise = seeded(ear + 1)
    let warm = 0, dark = 0, pole = 0
    for (let i = 0; i < length; i++) {
      const t = i / sampleRate
      // Two poles (12 dB per octave): one alone darkens too gently to sound like a room.
      // The cutoff glides slowly; recomputing it every 32 samples is inaudible and cheap.
      if (i % 32 === 0) {
        const cutoff = ROOM.brightHz * (ROOM.darkHz / ROOM.brightHz) ** Math.min(t / ROOM.rt60, 1)
        pole = 1 - Math.exp(-2 * Math.PI * cutoff / sampleRate)
      }
      warm += pole * (noise() - warm)
      dark += pole * (warm - dark)
      const onset = Math.min(1, Math.max(0, (t - 0.01) / 0.05)) // the tail grows in under the reflections
      data[i] = dark * onset * 10 ** (-3 * t / ROOM.rt60)
    }
    taps.forEach((ms, k) => {
      data[Math.round(ms / 1000 * sampleRate)] += (k % 2 ? -1 : 1) * 0.9 * 0.82 ** k
    })
    return data
  })
}

function impulse(ctx) {
  const ears = roomImpulse(ctx.sampleRate)
  const buffer = ctx.createBuffer(2, ears[0].length, ctx.sampleRate)
  ears.forEach((data, channel) => buffer.getChannelData(channel).set(data))
  return buffer
}

function filter(ctx, type, hz, q = null) {
  const node = ctx.createBiquadFilter()
  node.type = type
  node.frequency.value = hz
  if (q != null) node.Q.value = q
  return node
}

// A low- or high-pass with no bump at its corner (Butterworth: Web Audio reads these Q in dB, and
// its default of 1 dB lifts the corner about 2 dB). Inside a feedback loop a bump is gain the
// feedback never planned: measured on the DJ's records, the echo's tail fell 6 dB a lap slower.
const FLAT_Q_DB = -3.01

// Parallel buses from the deck's EQ to its meter tap (they live as long as
// the deck). The echo's voice-band filters sit INSIDE the feedback loop, so every
// repeat comes back darker than the last; the room is high-passed and pre-delayed
// so the word and the zabumba stay dry.
function echoBus(ctx, from, to, {lowHz, highHz, feedback, returnLevel}) {
  const echo = {send: ctx.createGain(), delay: ctx.createDelay(CATCH.maxDelayS), low: filter(ctx, "highpass", lowHz, FLAT_Q_DB),
    high: filter(ctx, "lowpass", highHz, FLAT_Q_DB), feedback: ctx.createGain(), ret: ctx.createGain()}
  echo.send.gain.value = 0
  echo.feedback.gain.value = feedback
  echo.ret.gain.value = returnLevel
  from.connect(echo.send)
  echo.send.connect(echo.delay)
  echo.delay.connect(echo.low)
  echo.low.connect(echo.high)
  echo.high.connect(echo.feedback)
  echo.feedback.connect(echo.delay)
  // No compressor on the return: its makeup gain lifts a quiet repeat over a loud one, so a tail
  // would not fall as its feedback says. The remix headroom guard (PEAK_FX) keeps the peaks.
  echo.high.connect(echo.ret)
  echo.ret.connect(to)
  return echo
}

// A tracked throw has different distances between successive returns. Each hop is a
// static delay: changing one feedback delay while words are in flight bends their pitch.
// Allocate up to the audible repeat count, and reuse the nodes on this deck.
function trackedThrow(ctx, from, output, stereo) {
  const capture = ctx.createGain(), taps = [], nodes = [capture]
  capture.gain.value = 0
  from.connect(capture)
  let input = capture
  function band(source) {
    const low = filter(ctx, "highpass", ECHO.lowHz, stereo ? 1 : FLAT_Q_DB)
    const high = filter(ctx, "lowpass", ECHO.highHz, stereo ? 1 : FLAT_Q_DB)
    source.connect(low)
    low.connect(high)
    nodes.push(low, high)
    return high
  }
  if (stereo) input = band(input)
  function prepare(count) {
    while (taps.length < count) {
      const delay = ctx.createDelay(CATCH.maxDelayS), gain = ctx.createGain()
      input.connect(delay)
      input = stereo ? delay : band(delay)
      input.connect(gain)
      const pan = stereo ? ctx.createStereoPanner() : null
      if (pan) {
        gain.connect(pan)
        nodes.push(pan)
      }
      const tapOutput = pan ?? gain
      tapOutput.connect(output)
      nodes.push(delay, gain)
      taps.push({delay, gain, pan})
    }
  }
  return {capture, prepare,
    schedule(plan, startMs, rate, ear, now) {
      let lastMs = startMs
      taps.forEach(({delay, gain, pan}, i) => {
        const repeat = plan.repeats[i]
        settle(gain.gain, repeat ? plan.feedback ** i : 0, now)
        if (!repeat) return
        settle(delay.delayTime, (repeat.atMs - lastMs) / rate / 1000, now)
        if (pan) settle(pan.pan, ear * (i % 2 ? -1 : 1) * (plan.panSpread ?? PINGPONG.spread), now)
        lastMs = repeat.atMs
      })
    },
    destroy() {
      from.disconnect(capture)
      for (const node of nodes) node.disconnect()
    }}
}

// Insert the unity paths once during deck setup. Splicing a dry route at
// arm time can disturb a render quantum before the scheduled effect begins.
function prepareDry(ctx, from, to) {
  if (!from || !to) return null // a dry-only render may omit the EQ
  const dry = ctx.createGain()
  dry.gain.value = 1
  from.disconnect(to)
  from.connect(dry)
  dry.connect(to)
  return dry
}

// Keep the DJ's high-pass running throughout the climb. Switching between two
// already-filtered signals on the beat avoids ringing the sweep back down through the bass.
function createClimb(ctx, deck, dry) {
  const filter = ctx.createBiquadFilter(), wet = ctx.createGain()
  filter.type = "highpass"
  filter.Q.value = deck.hpf.Q.value
  wet.gain.value = 0
  deck.input.connect(filter)
  filter.connect(wet)
  wet.connect(deck.lpf)
  return {filter, wet, dry}
}

// The Queda's pair of high-passes runs beside the record from the low-pass on; a bar switches
// to it and back. The record's own path is a gain at one: untouched while nothing drops.
function createDrop(ctx, deck, dry) {
  const [first, second] = QUEDA.q.map(q => {
    const node = filter(ctx, "highpass", QUEDA.hz)
    node.Q.value = 20 * Math.log10(q) // a high-pass's Q is in dB; these two make a Butterworth slope
    return node
  })
  const wet = ctx.createGain()
  wet.gain.value = 0
  deck.lpf.connect(first)
  first.connect(second)
  second.connect(wet)
  wet.connect(deck.voice)
  return {first, second, wet, dry}
}

// Extract the side after the deck's dry gain, then add a band-limited side delta.
// Its opposite signs cancel in mono; following dry also prevents leakage under a cut.
// Only the nonlinear residual is mixed back: its linear component is cancelled.
function createCalor(ctx, deck) {
  const high = filter(ctx, "highpass", CALOR.lowHz, FLAT_Q_DB), low = filter(ctx, "lowpass", CALOR.highHz, FLAT_Q_DB)
  const shape = ctx.createWaveShaper(), linear = ctx.createGain()
  const residualHigh = filter(ctx, "highpass", CALOR.residualLowHz, FLAT_Q_DB)
  const residualLow = filter(ctx, "lowpass", CALOR.residualHighHz, FLAT_Q_DB), send = ctx.createGain()
  send.gain.value = 0
  deck.dry.connect(high)
  high.connect(low)
  low.connect(shape)
  low.connect(linear)
  shape.connect(residualHigh)
  linear.connect(residualHigh)
  residualHigh.connect(residualLow)
  residualLow.connect(send)
  send.connect(deck.remixOutput)
  return {high, low, shape, linear, residualHigh, residualLow, send}
}

function createAccent(ctx, deck) {
  const high = filter(ctx, "highpass", ACENTO.lowHz, FLAT_Q_DB), low = filter(ctx, "lowpass", ACENTO.highHz, FLAT_Q_DB)
  const send = ctx.createGain()
  send.gain.value = 0
  deck.dry.connect(high)
  high.connect(low)
  low.connect(send)
  send.connect(deck.remixOutput)
  return {high, low, send}
}

function createHorizon(ctx, deck) {
  const split = ctx.createChannelSplitter(2), left = ctx.createGain(), right = ctx.createGain()
  const [high, high2] = HORIZONTE.q.map(q => filter(ctx, "highpass", HORIZONTE.lowHz, 20 * Math.log10(q)))
  const send = ctx.createGain()
  const inverted = ctx.createGain(), merge = ctx.createChannelMerger(2)
  left.gain.value = 0.5
  right.gain.value = -0.5
  send.gain.value = 0
  inverted.gain.value = -1
  deck.dry.connect(split)
  split.connect(left, 0)
  split.connect(right, 1)
  left.connect(high)
  right.connect(high)
  high.connect(high2)
  high2.connect(send)
  send.connect(merge, 0, 0)
  send.connect(inverted)
  inverted.connect(merge, 0, 1)
  merge.connect(deck.remixOutput)
  return {split, left, right, high, high2, send, inverted, merge}
}

const BUS_BUILDERS = {
  echo: (ctx, deck) => echoBus(ctx, deck.toneTreble, deck.remixOutput, {...ECHO, feedback: ECHO.unknownFeedback}),
  dub: (ctx, deck) => echoBus(ctx, deck.toneTreble, deck.remixOutput, DUB),
  room: roomBus, pingpong: pingpongBus, jato: jatoBus, repete: repeteBus, reverso: reversoBus, phaser: phaserBus,
}

function roomBus(ctx, {toneTreble: from, remixOutput: to}) {
  const room = {send: ctx.createGain(), low: filter(ctx, "highpass", ROOM.lowHz), preDelay: ctx.createDelay(1),
    convolver: ctx.createConvolver(), ret: ctx.createGain()}
  room.send.gain.value = 0
  room.convolver.buffer = impulse(ctx)
  room.ret.gain.value = ROOM.returnLevel
  from.connect(room.send)
  room.send.connect(room.low)
  room.low.connect(room.preDelay)
  room.preDelay.connect(room.convolver)
  room.convolver.connect(room.ret)
  room.ret.connect(to)
  return room
}

function pingpongBus(ctx, {toneTreble: from, remixOutput: to}) {
  // Ping-pong: two crossed delays, one per side; each repeat hops to the other ear.
  const pingpong = {send: ctx.createGain(), low: filter(ctx, "highpass", ECHO.lowHz), high: filter(ctx, "lowpass", ECHO.highHz),
    left: ctx.createDelay(CATCH.maxDelayS), right: ctx.createDelay(CATCH.maxDelayS), toRight: ctx.createGain(), toLeft: ctx.createGain(),
    panLeft: ctx.createStereoPanner(), panRight: ctx.createStereoPanner(), ret: ctx.createGain()}
  pingpong.send.gain.value = 0
  pingpong.toRight.gain.value = pingpong.toLeft.gain.value = ECHO.unknownFeedback
  pingpong.panLeft.pan.value = -PINGPONG.spread
  pingpong.panRight.pan.value = PINGPONG.spread
  pingpong.ret.gain.value = PINGPONG.returnLevel
  from.connect(pingpong.send)
  pingpong.send.connect(pingpong.low)
  pingpong.low.connect(pingpong.high)
  pingpong.high.connect(pingpong.left)
  pingpong.left.connect(pingpong.panLeft)
  pingpong.left.connect(pingpong.toRight)
  pingpong.toRight.connect(pingpong.right)
  pingpong.right.connect(pingpong.panRight)
  pingpong.right.connect(pingpong.toLeft)
  pingpong.toLeft.connect(pingpong.left)
  pingpong.panLeft.connect(pingpong.ret)
  pingpong.panRight.connect(pingpong.ret)
  pingpong.ret.connect(to)
  return pingpong
}

function jatoBus(ctx, {toneTreble: from, remixOutput: to}) {
  // Jato: a few milliseconds of delay beside the dry make the comb; moving the delay moves its
  // notches. The resonance runs in a loop of its own (`loop`), because a delay inside a cycle
  // cannot go under one render quantum (~2.9 ms) and the sweep starts below that.
  const jato = {send: ctx.createGain(), delay: ctx.createDelay(0.1), loop: ctx.createDelay(0.1),
    feedback: ctx.createGain(), ret: ctx.createGain()}
  jato.send.gain.value = 0
  jato.delay.delayTime.value = jato.loop.delayTime.value = JATO.baseMs / 1000
  jato.feedback.gain.value = JATO.feedback
  jato.ret.gain.value = JATO.wet
  from.connect(jato.send)
  for (const delay of [jato.delay, jato.loop]) {
    jato.send.connect(delay)
    jato.feedback.connect(delay)
  }
  jato.loop.connect(jato.feedback)
  // Keep the moving comb above the pulse. Filtering only the return preserves
  // the dry recording and leaves the timing and resonance of the loop intact.
  jato.low = filter(ctx, "highpass", JATO.lowHz, FLAT_Q_DB)
  jato.low2 = filter(ctx, "highpass", JATO.lowHz, FLAT_Q_DB)
  jato.delay.connect(jato.low)
  jato.low.connect(jato.low2)
  jato.low2.connect(jato.ret)
  jato.ret.connect(to)
  return jato
}

function repeteBus(ctx, {toneTreble: from, remixOutput: to}) {
  // Repete captures just its first slice. Its delay is sized to the selected block when armed.
  const repete = {send: ctx.createGain(), ret: ctx.createGain()}
  repete.send.gain.value = repete.ret.gain.value = 0
  from.connect(repete.send)
  repete.ret.connect(to)
  return repete
}

function reversoBus(ctx, {remixOutput: to}) {
  // Reverso: its swell is a buffer made from the record when armed; the bus is where it is let go.
  const reverso = {ret: ctx.createGain()}
  reverso.ret.connect(to)
  return reverso
}

function phaserBus(ctx, {toneTreble: from, dry}) {
  // Phaser: the stages in a row, and beside them minus the same share of the record, so that
  // with the dry the floor hears (1 - mix) of the record and mix of the stages.
  const phaser = {send: ctx.createGain(), stages: Array.from({length: PHASER.stages}, () => filter(ctx, "allpass", PHASER.lowHz)),
    wet: ctx.createGain(), cancel: ctx.createGain(), ret: ctx.createGain()}
  phaser.send.gain.value = 0
  phaser.wet.gain.value = PHASER.mix
  phaser.cancel.gain.value = -PHASER.mix
  for (const stage of phaser.stages) stage.Q.value = PHASER.q
  from.connect(phaser.send)
  phaser.stages.reduce((source, stage) => (source.connect(stage), stage), phaser.send).connect(phaser.wet)
  phaser.send.connect(phaser.cancel)
  phaser.wet.connect(phaser.ret)
  phaser.cancel.connect(phaser.ret)
  // The phaser colours the record itself, so its return follows the deck’s dry fader.
  phaser.ret.connect(dry)
  return phaser
}

// An equal-power fall from 1 to 0, the way a hand eases a send knob down. Linear
// segments, not setValueCurveAtTime: a curve still running when the DJ cancels
// cannot be overlapped by the close and throws.
function openSend(param, startS, attackS, fadeS, endS) {
  param.cancelScheduledValues(startS)
  param.setValueAtTime(0, startS)
  param.linearRampToValueAtTime(1, startS + attackS)
  param.setValueAtTime(1, fadeS)
  for (let i = 1; i <= KNOB.releaseSteps; i++) {
    const t = i / KNOB.releaseSteps
    param.linearRampToValueAtTime(i === KNOB.releaseSteps ? 0 : Math.cos(t * Math.PI / 2), fadeS + t * (endS - fadeS))
  }
}

// A gate: `first` from startS, then each [seconds, value] move starts at its time and takes edgeS.
function gate(param, startS, first, moves, edgeS = EDGE_S) {
  param.cancelScheduledValues(startS)
  param.setValueAtTime(first, startS)
  let value = first
  for (const [timeS, next] of moves) {
    param.setValueAtTime(value, timeS)
    param.linearRampToValueAtTime(value = next, timeS + edgeS)
  }
}

// A cancel mid-ramp drops that ramp, and the param would jump back to the step before it:
// hold where it stands, then ease from there.
function release(param, value, now, tau) {
  settle(param, param.value, now)
  param.setTargetAtTime(value, now, tau)
}

function settle(param, value, now) {
  param.cancelScheduledValues(now)
  param.setValueAtTime(value, now)
}

function openFilterHz(deck) {
  const value = deck.controls?.filter ?? 0
  return {hpf: value > 0 ? filterCutoffHz(value) : 10, lpf: value < 0 ? filterCutoffHz(value) : 20_000}
}

// Where a spot hits, for the screen: a throw on its word's end (before the block is sized,
// the spot ends there), the plateia as its line opens, a band move where the record comes back.
function hitMs(found) {
  if (THROWS.includes(found.kind)) return found.anchor === "voz" ? found.stopMs ?? found.endMs : found.startMs
  return found.kind === "plateia" ? found.startMs : found.endMs
}

// emit(name, payload) reports {deck, kind, state: armed|on|off, moveId, ...spot, plan} for
// the UI; an "off" says why (reason: done, hand, filter, reset, moved, gone, or why no spot;
// sem-audio: the reverse echo found no decoded samples to make its swell from).
// context.move = {id, fromMs, landMs, label}: a move of Auto's roteiro. Its id rides on every
// report, so the booth matches by id, and a band move sounds exactly where it was planned.
// filterTaken(): a transition owns the filters. onAir(): a scheduled Auto move still reaches the floor.
export function createOneClickFx(ctx, deck, emit, measure = measureDeck, filterTaken = () => false,
  onAir = () => true, record = recordOf) {
  const headroom = createRemixHeadroom(ctx, deck.remixOutput, deck.analyser)
  let destroyed = false
  const climbDry = prepareDry(ctx, deck.hpf, deck.lpf)
  const dropDry = prepareDry(ctx, deck.lpf, deck.voice)
  let rack = null
  let restQ = null // the low-pass's own resonance, read before the first Varredura touches it
  let firstEar = -1 // the side a Ping-pong's first repeat sounds on: the other one each throw
  const trackedBuses = {}
  let recovery = null // Keep Show out of the dry bar after an automatic repeat.
  const live = {} // kind -> {token, context, spot, plan, timer, clock, sounding}

  const report = (kind, state, extra = {}) => emit("oneClickFx", {deck: deck.id, kind, state, ...extra})
  const rate = () => deck.playbackRate || 1
  const audioPositionMs = kind => {
    const fx = live[kind]
    return fx?.sounding ? Math.round(fx.spot.startMs + (ctx.currentTime - fx.startS) * 1000 * fx.rate) : null
  }
  // A loop rewinds the record but not a running send. Compare the remaining
  // envelope and the next reservation on the same pass of the record.
  const loopOffsetMs = kind => live[kind]?.wrapped ? deck.positionMs() - audioPositionMs(kind) : 0
  const describe = ({spot, plan, context, landMs, rest}) => ({startMs: spot.startMs, endMs: spot.endMs, anchor: spot.anchor,
    label: spot.label, gapMs: spot.gapMs, beats: spot.beats, recommendedBeats: spot.recommendedBeats, plan,
    landMs, ...(rest ? {rest} : {}), moveId: context.move?.id ?? null, ...(spot.verse ? {verse: true} : {})})

  // previous: the spot this effect was already armed on. A re-arm that lands on the same
  // spot (a scrub that did not pass it) only resets the timer; the booth heard it once.
  function arm(kind, context, previous = null) {
    const durationMs = deck.durationMs ?? Infinity, positionMs = deck.positionMs()
    // The band's own tempo where the needle is (its tracked beats), not the record's mean: a live
    // forró drifts, and every repeat, chop and loop counts in that beat.
    const grid = beatGrid({beats: context.beatTimes, bpm: deck.bpm, phaseMs: context.gridPhaseMs ?? 0})
    // For a measured vocal return the planner already knows the word's
    // end. Check its pause against the same pulse even when arming early.
    const lookupMs = context.move?.rest && Number.isFinite(context.move.landMs) ? context.move.landMs : positionMs
    const lookupBpm = grid.tracked && deck.bpm > 0 ? 60_000 / grid.beatMs(lookupMs) : deck.bpm
    const found = context.move && (PLANNED_FX.includes(kind) || (kind === "salao" && context.move.verse))
      ? plannedSpot(kind, context.move, {positionMs, bpm: lookupBpm, durationMs, lyrics: context.lyrics})
      : findSpot(kind, {positionMs, bpm: lookupBpm, durationMs, gridPhaseMs: context.gridPhaseMs ?? 0, lyrics: context.lyrics,
        beats: context.beats, beatTimes: context.beatTimes, loop: context.move ? null : deck.loop})
    const bpm = found?.loop ? deck.bpm : found && grid.tracked ? 60_000 / grid.beatMs(found.endMs) : lookupBpm
    const spot = found && sizeSpot({...found, ...(context.lush ? {lush: true} : {}),
      ...(context.move?.rest ? {plannedFromMs: context.move.fromMs} : {})},
      {bpm, grid, beats: context.beats, durationMs, earliestMs: positionMs + MIN_AHEAD_MS})
    const plannedRest = context.move?.rest
    if (!spot || (plannedRest && (found.anchor !== "voz" || found.endMs !== context.move.landMs))) {
      const reason = !(deck.bpm > 0) ? "sem-bpm"
        : PLANNED_FX.includes(kind) ? "sem-ponto" : kind === "plateia" ? "sem-linha" : "sem-vao"
      report(kind, "off", {reason, moveId: context.move?.id ?? null})
      return {ok: false, reason}
    }
    const preparedTonal = ["foco", "oitava"].includes(kind)
    const texture = preparedTonal && harmonicRateSafe(deck) ? prepareHarmonic(record(deck).audio, spot.startMs, spot.endMs, kind) : null
    if (preparedTonal && (!texture || texture.status === "declined" || lineSpans(context.lyrics, durationMs).some(span =>
      span.fromMs < spot.endMs && (span.stopMs ?? span.toMs) > spot.startMs))) {
      report(kind, "off", {reason: "sem-textura", moveId: context.move?.id ?? null})
      return {ok: false, reason: "sem-textura"}
    }
    const halo = kind === "suspensao" ? suspensionProfile(record(deck).audio, spot.startMs, spot.endMs) : null
    if (kind === "suspensao" && (!halo || lineSpans(context.lyrics, durationMs).some(span =>
      span.fromMs < spot.endMs && (span.stopMs ?? span.toMs) > spot.startMs))) {
      report(kind, "off", {reason: "sem-harmonia", moveId: context.move?.id ?? null})
      return {ok: false, reason: "sem-harmonia"}
    }
    const colour = kind === "calor" ? calorProfile(record(deck).audio, spot.startMs, spot.endMs) : null
    if (kind === "calor" && !colour) {
      report(kind, "off", {reason: "sem-margem", moveId: context.move?.id ?? null})
      return {ok: false, reason: "sem-margem"}
    }
    const accents = kind === "acento" ? accentsIn(record(deck).audio, spot.startMs, spot.endMs) : null
    if (kind === "acento" && !accents.length) {
      report(kind, "off", {reason: "sem-ataque", moveId: context.move?.id ?? null})
      return {ok: false, reason: "sem-ataque"}
    }
    const width = kind === "horizonte" ? horizonEnvelope(record(deck).audio, spot.startMs, spot.endMs) : null
    if (kind === "horizonte" && width == null) {
      report(kind, "off", {reason: "sem-estereo", moveId: context.move?.id ?? null})
      return {ok: false, reason: "sem-estereo"}
    }
    const rest = plannedRest ?? (!context.move ? manualVoiceRest(kind, spot, context.lyrics, 60_000 / bpm, durationMs, context.beats) : null)
    // Build each bus once when armed. In particular, generate the room impulse
    // ahead of its first landing, without charging an unrelated echo for it.
    const bus = BUS[kind]
    if (bus && !rack?.[bus]) rack = {...rack, [bus]: BUS_BUILDERS[bus](ctx, deck)}
    if (kind === "radio" && !rack?.radio) {
      const low = filter(ctx, "highpass", RADIO.lowHz, FLAT_Q_DB)
      const high = filter(ctx, "lowpass", RADIO.highHz, FLAT_Q_DB)
      const wet = ctx.createGain()
      wet.gain.value = 0
      deck.toneTreble.connect(low)
      low.connect(high)
      high.connect(wet)
      wet.connect(deck.remixOutput)
      rack = {...rack, radio: {low, high, wet}}
    }
    if (kind === "subida" && !rack?.subida) rack = {...rack, subida: createClimb(ctx, deck, climbDry)}
    if (kind === "queda" && !rack?.queda) rack = {...rack, queda: createDrop(ctx, deck, dropDry)}
    if (kind === "varredura") restQ ??= deck.lpf.Q.value
    if (preparedTonal && !rack?.[kind]) {
      const send = ctx.createGain()
      send.gain.value = 0
      send.connect(deck.remixOutput)
      rack = {...rack, [kind]: {send}}
    }
    if (kind === "suspensao" && !rack?.suspensao) {
      const send = ctx.createGain()
      send.gain.value = 0
      send.connect(deck.remixOutput)
      rack = {...rack, suspensao: {send}}
    }
    if (kind === "calor" && !rack?.calor) rack = {...rack, calor: createCalor(ctx, deck)}
    if (kind === "acento" && !rack?.acento) rack = {...rack, acento: createAccent(ctx, deck)}
    if (kind === "horizonte" && !rack?.horizonte) rack = {...rack, horizonte: createHorizon(ctx, deck)}
    const plan = planFor(spot, {bpm, rate: rate(), grid, rest})
    if (kind === "suspensao") plan.partials = halo.partials
    if (kind === "calor") {
      Object.assign(plan, colour)
      rack.calor.shape.curve = Float32Array.from({length: 4097}, (_, i) => Math.tanh(colour.drive * (i / 2048 - 1)) / colour.drive)
      rack.calor.linear.gain.value = -colour.linear
    }
    if (kind === "acento") plan.accents = accents
    if (width) {
      plan.sideGain = width.gain
      const extended = context.move && context.extendedEnvelope
      if (extended && context.presence) {
        const target = {pouco: 0.85, normal: 1.5, muito: HORIZONTE.highGain}[context.presence]
        plan.sideGain = Math.min(width.room, target ?? width.gain)
      }
      if (extended && context.presence !== "pouco" && width.heldGain >= Math.max(HORIZONTE.minGain, 0.85 * width.gain)) {
        const edge = (spot.endMs - spot.startMs) / 8
        plan.sideGain = Math.min(plan.sideGain, width.heldGain)
        plan.wideAtMs = spot.startMs + edge
        plan.releaseAtMs = spot.endMs - edge
      }
    }
    if (rest) Object.assign(plan, voiceReturnWindow(kind, plan, rest, durationMs))
    if (CATCHES.includes(kind) && spot.catchBeats != null) {
      plan.returnLevel = wordReturnLevel(kind, spot, plan.returnLevel, record(deck), rate(), plan.panSpread)
      if (plan.softEntry) plan.returnLevel *= ECHO.softGain
    }
    const trackedEcho = grid.tracked && CATCHES.includes(kind)
    if (trackedEcho) {
      trackedBuses[kind] ??= trackedThrow(ctx, deck.toneTreble, rack[BUS[kind]].ret, kind === "pingpong")
      trackedBuses[kind].prepare(plan.repeats.length)
    }
    if (kind === "repete") {
      const historyS = Math.round(plan.repeats * plan.sliceMs / rate() / 1000 * ctx.sampleRate) / ctx.sampleRate + 1 / ctx.sampleRate
      // DelayNode supports at most 180 seconds of history.
      if (![2, 4].includes(plan.plays) || historyS >= 180) {
        report(kind, "off", {reason: "sem-ponto", moveId: context.move?.id ?? null})
        return {ok: false, reason: "sem-ponto"}
      }
      const bus = rack.repete
      bus.send.disconnect()
      bus.delay?.disconnect()
      bus.answerFilter?.disconnect()
      delete bus.answerFilter
      bus.delay = ctx.createDelay(historyS)
      bus.send.connect(bus.delay)
      if (plan.answerGain) {
        const high = filter(ctx, "highpass", ANSWER.lowHz, FLAT_Q_DB)
        const low = filter(ctx, "lowpass", ANSWER.highHz, FLAT_Q_DB)
        bus.delay.connect(high)
        high.connect(low)
        low.connect(bus.ret)
        bus.answerFilter = low
      } else bus.delay.connect(bus.ret)
    }
    let swell = null
    if (kind === "reverso") {
      const {pcm, sampleRate, audio} = record(deck)
      const samples = reverseSwell(pcm, sampleRate, {atMs: spot.endMs, swellMs: plan.swellMs, takeMs: plan.takeMs,
        presence: context.presence, leadAudio: context.move && context.extendedEnvelope ? audio : null})
      if (!samples) {
        // Not "sem-vao": the rest is there, the record's samples are not (or nothing sounds on the line).
        report(kind, "off", {reason: "sem-audio", moveId: context.move?.id ?? null})
        return {ok: false, reason: "sem-audio"}
      }
      swell = ctx.createBuffer(1, samples.length, sampleRate)
      swell.getChannelData(0).set(samples)
      plan.swellPeaks = binPeaks(samples, sampleRate)
    }
    // A looped climb never plays the following bars. Leave their waveform untouched.
    if (MEASURED_BAND[kind] && !spot.loop) {
      const band = measure(deck, spot.startMs, spot.endMs, MEASURED_BAND[kind])
      if (kind === "radio") plan.makeupDb = Math.round(band.db * 10) / 10
      plan.bandPeaks = band.peaks
    }
    // Keep the initial spatial gesture isolated from other band gestures. A new band move
    // can take precedence, but Horizonte never takes a running effect away.
    const band = effect => (BEDS.includes(effect) && !isSupportFx(effect)) || effect === "radio"
    // A touch never owns a main effect's opportunity. It can coexist with Horizonte,
    // but gives way to every other gesture even if the support was already armed.
    const supports = effect => effect === "horizonte"
    // Reserving an independent bus early does not take the current one
    // away, regardless of who made the reservation.
    const competes = effect => {
      const other = live[effect], offset = loopOffsetMs(effect)
      return spot.startMs < other.plan.tailEndMs + offset && other.spot.startMs + offset < plan.tailEndMs
    }
    if (isSupportFx(kind) && Object.keys(live).some(other => !supports(other) && competes(other))) {
      report(kind, "off", {reason: "ocupado", moveId: context.move?.id ?? null})
      return {ok: false, reason: "ocupado"}
    }
    if (!isSupportFx(kind) && !supports(kind) && live.acento && competes("acento")) cancel("acento", "filter")
    const isolated = effect => ["horizonte", "calor", "suspensao", "foco", "oitava"].includes(effect)
    // A future climb may arm while the solo is still ringing. Only the same
    // physical group (Foco and Oitava) must wait even for disjoint passages.
    const conflicts = other => other !== kind && (isolated(kind) ? band(other) : isolated(other) && band(kind)) &&
      (FX_GROUP[other] === FX_GROUP[kind] || competes(other))
    if (isolated(kind) && Object.keys(live).some(conflicts)) {
      report(kind, "off", {reason: "ocupado", moveId: context.move?.id ?? null})
      return {ok: false, reason: "ocupado"}
    }
    for (const other of Object.keys(live)) if (conflicts(other)) cancel(other, "filter")
    // A new effect takes the group's controls only once it has a playable spot.
    for (const other of Object.keys(live)) if (other !== kind && FX_GROUP[other] === FX_GROUP[kind]) cancel(other, "filter")
    const waitMs = (spot.startMs - deck.positionMs()) / rate()
    live[kind] = {token: deck.loadToken, context, spot, plan, rest, swell, texture, trackedEcho, landMs: context.move?.landMs ?? hitMs(found),
      timer: setTimeout(() => land(kind), Math.max(0, waitMs - LEAD_MS))}
    if (previous?.startMs !== spot.startMs || previous.endMs !== spot.endMs) {
      report(kind, "armed", {waitMs: Math.round(waitMs), ...describe(live[kind])})
    }
    return {ok: true, state: "armed", spot}
  }

  function land(kind) {
    const armed = live[kind]
    if (!armed) return
    if (deck.loadToken !== armed.token || !deck.audible()) return cancel(kind, "gone")
    if (armed.context.move && !onAir()) return cancel(kind, "off-air")
    if (TRANSITION_FX.includes(kind) && filterTaken()) return cancel(kind, "filter")
    if (["foco", "oitava"].includes(kind) && (armed.texture?.status !== "ready" || !harmonicRateSafe(deck))) return cancel(kind, "sem-textura")
    const position = deck.positionMs()
    const aheadMs = (armed.spot.startMs - position) / rate()
    // A seek, loop or stall moved the record: look for the next spot instead.
    if (aheadMs < 0 || aheadMs > LEAD_MS * 3) return rearm(kind)
    const now = ctx.currentTime
    const at = ms => now + (ms - position) / rate() / 1000
    const {spot, plan} = armed
    const startS = at(spot.startMs), endS = at(spot.endMs), tailEndS = at(plan.tailEndMs)
    const loopClimb = kind === "subida" && !!spot.loop
    if (spot.verse || PEAK_FX.includes(kind)) {
      // A delay rings on after its send shuts: the guard stays until its last repeat.
      const tailS = ["dub", "eco", "pingpong"].includes(kind) ? tailEndS - endS : 0
      // The climb's filter is switched in within a millisecond and can peak at once. Its
      // landing gives the record back: only a loop's wrap keeps the guard past the end.
      armed.releasePeak = headroom.protect(startS, tailEndS, tailS, {coverEdges: loopClimb, coverStart: kind === "subida"})
    }
    const beatS = plan.beatMs / rate() / 1000
    const send = param => openSend(param, startS, plan.attackMs / rate() / 1000, at(plan.fadeFromMs), endS)
    // Close the return into the measured re-entry. Starting a duck on the first
    // consonant leaves the loudest part of the tail on top of that consonant.
    const voiceReturn = param => {
      const rest = armed.rest
      if (rest && plan.softEntry) {
        // The first repeat begins inside the phrase, but rises gradually at a
        // lower level. The captured words are still the whole original phrase.
        const open = at(plan.softEntry.fromMs), close = at(plan.tailEndMs)
        settle(param, 0, now)
        if (close <= open) return
        const boundary = Math.min(at(rest.toMs), close)
        const crest = Math.min(boundary, Math.max(open + Math.min(0.012, (close - open) / 4),
          Math.min(at(rest.fromMs) + beatS / 2, boundary - beatS / 2)))
        param.setValueAtTime(0, open)
        param.linearRampToValueAtTime(plan.returnLevel, crest)
        if (plan.bridge && close > boundary) {
          const entry = at(plan.bridge.voiceAtMs)
          const atVoice = plan.extendedTail ? ECHO.extendedAtVoice : ECHO.bridgeAtVoice
          const atRest = plan.extendedTail ? ECHO.extendedAtRest : ECHO.bridgeAtRest
          param.linearRampToValueAtTime(plan.returnLevel * (entry > boundary ? atRest : atVoice), boundary)
          if (entry > boundary && entry < close) param.linearRampToValueAtTime(plan.returnLevel * atVoice, entry)
          // Let the quiet response dissolve rather than closing on a consonant.
          // The second half of the fade has a shallower slope than the first.
          if (plan.extendedTail && entry < close) {
            param.linearRampToValueAtTime(plan.returnLevel * atVoice * 0.2, (entry + close) / 2)
          }
        }
        param.linearRampToValueAtTime(0, close)
        return
      }
      if (rest) {
        // Capture the words silently. Only the parallel return opens in the rest.
        // Schedule closure on the audio clock, independent of the next pilot tick.
        const open = at(rest.fromMs), close = at(plan.tailEndMs)
        settle(param, 0, now)
        if (close <= open) return
        if (kind === "salao") {
          // The convolver may already be energized by the last words.
          // Bring its room in and out as a rounded gesture, not a 12 ms gate.
          const edge = Math.min(beatS / 2, (close - open) / 3)
          param.setValueAtTime(0, open)
          for (let i = 1; i <= KNOB.releaseSteps; i++) {
            const t = i / KNOB.releaseSteps
            param.linearRampToValueAtTime(plan.returnLevel * (1 - Math.cos(Math.PI * t)) / 2, open + edge * t)
          }
          param.setValueAtTime(plan.returnLevel, close - edge)
          for (let i = 1; i <= KNOB.releaseSteps; i++) {
            const t = i / KNOB.releaseSteps
            param.linearRampToValueAtTime(plan.returnLevel * (1 + Math.cos(Math.PI * t)) / 2, close - edge + edge * t)
          }
          return
        }
        const edge = Math.min(0.012, (close - open) / 4)
        param.setValueAtTime(0, open)
        param.linearRampToValueAtTime(plan.returnLevel, open + edge)
        if (plan.bridge) {
          const boundary = at(plan.bridge.fromMs), entry = at(plan.bridge.voiceAtMs)
          param.setValueAtTime(plan.returnLevel, Math.max(open + edge, boundary - beatS / 2))
          param.linearRampToValueAtTime(plan.returnLevel * (entry > boundary ? ECHO.bridgeAtRest : ECHO.bridgeAtVoice), boundary)
          if (entry > boundary && entry < close) param.linearRampToValueAtTime(plan.returnLevel * ECHO.bridgeAtVoice, entry)
          param.linearRampToValueAtTime(0, close)
          return
        }
        param.setValueAtTime(plan.returnLevel, close - Math.min(beatS / 2, (close - open) / 2))
        param.linearRampToValueAtTime(0, close)
        return
      }
      settle(param, plan.returnLevel, now)
      if (plan.duckAtMs == null || plan.duckAtMs >= plan.tailEndMs) return
      if (kind === "salao" && !spot.located) {
        param.setTargetAtTime(plan.returnLevel * ROOM.duck, at(plan.duckAtMs), 0.03)
        return
      }
      param.setValueAtTime(plan.returnLevel, at(Math.max(spot.startMs, plan.duckAtMs - plan.beatMs)))
      param.exponentialRampToValueAtTime(plan.returnLevel * (plan.duckLevel ?? ECHO.duck), at(plan.duckAtMs))
    }
    if (armed.trackedEcho) {
      const bus = trackedBuses[kind], ret = rack[BUS[kind]].ret.gain
      bus.schedule(plan, spot.startMs, rate(), firstEar, now)
      if (kind === "pingpong") {
        plan.firstEar = firstEar < 0 ? "esquerda" : "direita"
        firstEar = -firstEar
      }
      voiceReturn(ret)
      send(bus.capture.gain)
    } else if (kind === "pingpong") {
      const pp = rack.pingpong
      // The two delays share the loop's one render quantum: WebKit adds it on one hop, Chromium on
      // the other, so each gives back half (each hop within 1.5 ms of the beat in both).
      const hopS = plan.delayMs / rate() / 1000
      for (const delay of [pp.left, pp.right]) {
        settle(delay.delayTime, (Math.round(hopS * ctx.sampleRate) - RENDER_QUANTUM / 2) / ctx.sampleRate, now)
      }
      for (const hop of [pp.toRight, pp.toLeft]) settle(hop.gain, plan.feedback, now)
      voiceReturn(pp.ret.gain)
      // A forró rest lets only the first hop or two through before the voice is back: each throw
      // starts on the other ear, so over the song the room hears both sides, not always the left.
      pp.panLeft.pan.setValueAtTime(firstEar * (plan.panSpread ?? PINGPONG.spread), now)
      pp.panRight.pan.setValueAtTime(-firstEar * (plan.panSpread ?? PINGPONG.spread), now)
      plan.firstEar = firstEar < 0 ? "esquerda" : "direita"
      firstEar = -firstEar
      send(pp.send.gain)
    } else if (kind === "plateia") {
      const dip = deck.voice.gain
      dip.cancelScheduledValues(startS)
      dip.setValueAtTime(0, startS)
      dip.linearRampToValueAtTime(plan.dipDb, startS + plan.attackMs / rate() / 1000)
      dip.setValueAtTime(plan.dipDb, at(spot.endMs - plan.releaseMs))
      dip.linearRampToValueAtTime(0, endS)
    } else if (kind === "subida") {
      const climb = rack.subida, open = openFilterHz(deck).hpf, cut = climb.filter.frequency
      const from = Math.max(open, SUBIDA.fromHz)
      cut.cancelScheduledValues(now)
      cut.setValueAtTime(from, now)
      cut.setValueAtTime(from, startS)
      cut.exponentialRampToValueAtTime(Math.max(open, plan.topHz), endS)
      // The buildup stays thin until the downbeat; the DJ's own filter takes the attack.
      gate(climb.wet.gain, startS, 0, [[startS, 1], [endS, 0]], SUBIDA.edgeS)
      gate(climb.dry.gain, startS, 1, [[startS, 0], [endS, 1]], SUBIDA.edgeS)
    } else if (kind === "eco" || kind === "dub") {
      const bus = rack[BUS[kind]]
      settle(bus.delay.delayTime, loopDelayS((plan.delayMs ?? plan.beatMs) / rate() / 1000, ctx.sampleRate), now)
      settle(bus.feedback.gain, plan.feedback, now)
      if (kind === "eco" || armed.rest) voiceReturn(bus.ret.gain)
      else {
        settle(bus.ret.gain, plan.returnLevel, now)
        if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
          bus.ret.gain.setTargetAtTime(plan.returnLevel * plan.duckLevel, at(plan.duckAtMs), 0.02)
        }
      }
      send(bus.send.gain)
    } else if (kind === "jato") {
      // Automation, not an oscillator: a cancel can stop it. The comb's delay is clock time (it
      // is a pitch of the air, not of the record); only the sweep's length follows the deck's rate.
      const bus = rack.jato, base = plan.baseMs / 1000
      settle(bus.feedback.gain, plan.feedback, now)
      settle(bus.ret.gain, plan.wet, now)
      for (const {delayTime} of [bus.delay, bus.loop]) {
        settle(delayTime, base, now)
        delayTime.setValueAtTime(base, startS)
        delayTime.linearRampToValueAtTime(base + plan.depthMs / 1000, at(spot.startMs + plan.periodMs / 2))
        delayTime.linearRampToValueAtTime(base, at(spot.startMs + plan.periodMs))
      }
      send(bus.send.gain)
    } else if (kind === "varredura") {
      // From the DJ's own filter down to the floor and back, equal steps per octave. Between
      // cycles it only opens to highHz (above it the ear hears no swing); the last one gives
      // the whole filter back on the block's end.
      const open = openFilterHz(deck).lpf, top = Math.min(plan.highHz, open), low = Math.min(plan.lowHz, top)
      const cut = deck.lpf.frequency, q = deck.lpf.Q
      cut.cancelScheduledValues(startS)
      cut.setValueAtTime(open, startS)
      for (let cycle = 0; cycle < plan.cycles; cycle++) {
        cut.exponentialRampToValueAtTime(low, at(spot.startMs + (cycle + 0.5) * plan.cycleMs))
        cut.exponentialRampToValueAtTime(cycle === plan.cycles - 1 ? open : top, at(spot.startMs + (cycle + 1) * plan.cycleMs))
      }
      q.cancelScheduledValues(startS)
      q.setTargetAtTime(plan.q, startS, 0.01)
      q.setTargetAtTime(restQ, endS, 0.01)
    } else if (kind === "repete") {
      const bus = rack.repete, caughtS = at(plan.captureEndMs)
      // Re-read the original capture at each turn. Feeding the delay back into itself adds
      // a render quantum on every lap. Round each beat from the grid, so fractional samples
      // do not accumulate when the BPM and sample rate do not divide evenly.
      const turn = bus.delay.delayTime
      for (let lap = 1; lap <= plan.repeats; lap++) {
        const offset = Math.round(lap * plan.sliceMs / rate() / 1000 * ctx.sampleRate) / ctx.sampleRate
        turn.setValueAtTime(offset, lap === 1 ? now : startS + offset)
      }
      gate(bus.send.gain, startS, 0, [[startS, 1], [caughtS - EDGE_S, 0]])
      if (plan.answerGain) {
        const tone = bus.answerFilter.frequency
        tone.setValueAtTime(ANSWER.highHz, caughtS)
        tone.exponentialRampToValueAtTime(ANSWER.closeHz, endS)
        gate(bus.ret.gain, startS, 0, [[caughtS, plan.answerGain], [endS - ANSWER.edgeS, 0]], ANSWER.edgeS)
      } else {
        gate(bus.ret.gain, startS, 0, [[caughtS - EDGE_S, 1], [endS - EDGE_S, 0]])
        gate(deck.dry.gain, startS, 1, [[caughtS, 0], [endS - EDGE_S, 1]])
      }
    } else if (kind === "queda") {
      // The lows are gone from the bar's downbeat and whole again ON the next one.
      const drop = rack.queda
      gate(drop.wet.gain, startS, 0, [[startS, 1], [endS - EDGE_S, 0]])
      gate(drop.dry.gain, startS, 1, [[startS, 0], [endS - EDGE_S, 1]])
    } else if (kind === "reverso") {
      // The swell was made from the record's own samples: it plays at the deck's rate and ends on the word.
      const source = armed.source = ctx.createBufferSource()
      source.buffer = armed.swell
      source.playbackRate.value = rate()
      source.connect(rack.reverso.ret)
      settle(rack.reverso.ret.gain, 1, now)
      source.start(endS - armed.swell.duration / rate())
    } else if (kind === "phaser") {
      const bus = rack.phaser
      for (const {frequency} of bus.stages) {
        frequency.cancelScheduledValues(startS)
        frequency.setValueAtTime(plan.lowHz, startS)
        for (let cycle = 0; cycle < plan.cycles; cycle++) {
          frequency.exponentialRampToValueAtTime(plan.highHz, at(spot.startMs + (cycle + 0.5) * plan.cycleMs))
          frequency.exponentialRampToValueAtTime(plan.lowHz, at(spot.startMs + (cycle + 1) * plan.cycleMs))
        }
      }
      send(bus.send.gain)
    } else if (["foco", "oitava"].includes(kind)) {
      const {channels, sampleRate} = armed.texture.result
      const buffer = ctx.createBuffer(channels.length, channels[0].length, sampleRate)
      channels.forEach((channel, i) => buffer.getChannelData(i).set(channel))
      const source = armed.source = ctx.createBufferSource()
      source.buffer = buffer
      source.playbackRate.value = rate()
      const bus = rack[kind].send
      source.connect(bus)
      source.onended = () => source.disconnect()
      settle(bus.gain,0,now)
      bus.gain.setValueAtTime(0,startS)
      if (kind === "oitava") {
        bus.gain.linearRampToValueAtTime(1, at(plan.riseAtMs))
        bus.gain.setValueAtTime(1, at(plan.fallAtMs))
      } else bus.gain.linearRampToValueAtTime(1,at(plan.crestAtMs))
      bus.gain.linearRampToValueAtTime(0,endS)
      source.start(startS)
      source.stop(endS)
    } else if (kind === "suspensao") {
      const bus = rack.suspensao.send, gain = bus.gain
      settle(gain, 0, now)
      gain.setValueAtTime(0, startS)
      gain.linearRampToValueAtTime(1, at(plan.riseAtMs))
      gain.setValueAtTime(1, at(plan.fallAtMs))
      gain.linearRampToValueAtTime(0, endS)
      armed.oscillators = plan.partials.map(partial => {
        const oscillator = ctx.createOscillator(), level = ctx.createGain()
        oscillator.frequency.value = partial.hz * (deck.vinylMode ? rate() : 1)
        level.gain.value = partial.gain
        oscillator.connect(level)
        level.connect(bus)
        oscillator.onended = () => { oscillator.disconnect(); level.disconnect() }
        oscillator.start(startS)
        oscillator.stop(endS)
        return oscillator
      })
    } else if (kind === "calor") {
      const gain = rack.calor.send.gain
      settle(gain, 0, now)
      gain.setValueAtTime(0, startS)
      gain.linearRampToValueAtTime(plan.returnGain, at(plan.crestAtMs))
      gain.linearRampToValueAtTime(0, endS)
    } else if (kind === "acento") {
      const gain = rack.acento.send.gain
      settle(gain, 0, now)
      for (const accent of plan.accents) {
        gain.setValueAtTime(0, at(accent.fromMs))
        gain.linearRampToValueAtTime(accent.gain, at(accent.attackMs + 8))
        gain.linearRampToValueAtTime(0, at(accent.toMs))
      }
    } else if (kind === "horizonte") {
      const gain = rack.horizonte.send.gain
      settle(gain, 0, now)
      gain.setValueAtTime(0, startS)
      gain.linearRampToValueAtTime(plan.sideGain, at(plan.wideAtMs))
      if (plan.releaseAtMs != null) gain.setValueAtTime(plan.sideGain, at(plan.releaseAtMs))
      gain.linearRampToValueAtTime(0, endS)
    } else if (kind === "tremolo") {
      // Ramps, not an oscillator: a cancel can stop it. Each eighth is a raised cosine in short lines.
      const dry = deck.dry.gain, stepS = plan.stepMs / rate() / 1000, fromS = at(plan.fromMs)
      dry.cancelScheduledValues(startS)
      dry.setValueAtTime(1, startS)
      dry.setValueAtTime(1, fromS)
      for (let step = 0; step < plan.steps; step++) {
        for (let part = 1; part <= TREMOLO.segments; part++) {
          const dip = (1 - Math.cos(2 * Math.PI * part / TREMOLO.segments)) / 2
          dry.linearRampToValueAtTime(part === TREMOLO.segments ? 1 : 1 - plan.depth * dip, fromS + (step + part / TREMOLO.segments) * stepS)
        }
      }
    } else if (kind === "salao") {
      settle(rack.room.preDelay.delayTime, plan.preDelayMs / rate() / 1000, now)
      if (spot.verse) {
        const gain = rack.room.ret.gain
        settle(gain, 0, now)
        gain.setValueAtTime(0, startS)
        gain.linearRampToValueAtTime(plan.returnLevel, startS + beatS / 2)
        gain.setValueAtTime(plan.returnLevel, endS - beatS / 2)
        gain.linearRampToValueAtTime(0, endS)
      } else voiceReturn(rack.room.ret.gain)
      send(rack.room.send.gain)
    } else {
      const gain = rack.radio.wet.gain
      const level = RADIO.returnLevel * 10 ** ((plan.makeupDb ?? 0) / 20)
      // Enter and leave on the same rounded envelope, rather than reaching
      // most of the coloration on the first fraction of a beat. The dry bass
      // path is still untouched and the maximum AM return is unchanged.
      const cutoff = deck.lpf.frequency, open = openFilterHz(deck).lpf
      const thin = Math.min(open, RADIO.highHz)
      gain.cancelScheduledValues(startS)
      cutoff.cancelScheduledValues(startS)
      gain.setValueAtTime(0, startS)
      cutoff.setValueAtTime(open, startS)
      const closeS = at(plan.closeEndMs), releaseS = at(plan.openFromMs)
      const color = (amount, time) => {
        gain.linearRampToValueAtTime(level * amount, time)
        cutoff.exponentialRampToValueAtTime(open * (thin / open) ** amount, time)
      }
      for (let i = 1; i <= RADIO.edgeSteps; i++) {
        const t = i / RADIO.edgeSteps
        color((1 - Math.cos(Math.PI * t)) / 2, startS + t * (closeS - startS))
      }
      gain.setValueAtTime(level, releaseS)
      cutoff.setValueAtTime(thin, releaseS)
      for (let i = 1; i <= RADIO.edgeSteps; i++) {
        const t = i / RADIO.edgeSteps
        color((1 + Math.cos(Math.PI * t)) / 2, releaseS + t * (endS - releaseS))
      }
    }
    // A device interruption can freeze audio while page timers keep running.
    // A silent marker ends on the same clock as the last scheduled repeat.
    const clock = ctx.createConstantSource()
    clock.offset.value = 0
    clock.connect(deck.remixOutput)
    clock.onended = () => {
      if (live[kind] !== armed) return
      clock.disconnect()
      delete live[kind]
      if (kind === "repete" && armed.context.move?.protectUntilMs > armed.spot.endMs) {
        recovery = armed.context.move
      }
      report(kind, "off", {reason: "done", moveId: armed.context.move?.id ?? null})
    }
    clock.start()
    clock.stop(tailEndS)
    armed.clock = clock
    armed.startS = startS
    armed.rate = rate()
    armed.sounding = true
    report(kind, "on", {durationMs: Math.round((tailEndS - now) * 1000), ...describe(armed)})
  }

  function clearSchedule(armed) {
    if (!armed.clock) return clearTimeout(armed.timer)
    armed.clock.onended = null
    armed.clock.stop()
    armed.clock.disconnect()
  }

  // Everything an effect drives, where it rests and how fast it eases back there: a cancel
  // mid-sound leaves no dry shut, no filter closed, no loop feeding itself.
  function resting(kind, spot) {
    const open = openFilterHz(deck), bus = rack?.[BUS[kind]]
    if (kind === "repete") {
      const gains = [[bus.send.gain, 0, 0.005], [bus.ret.gain, 0, 0.005]]
      if (!spot.answer) gains.push([deck.dry.gain, 1, 0.005])
      return gains
    }
    if (kind === "reverso") return [[bus.ret.gain, 0, 0.005]]
    if (bus) return [[bus.send.gain, 0, 0.01]]
    return {
      queda: () => [[rack.queda.wet.gain, 0, 0.005], [rack.queda.dry.gain, 1, 0.005]],
      tremolo: () => [[deck.dry.gain, 1, 0.005]],
      horizonte: () => [[rack.horizonte.send.gain, 0, 0.005]],
      acento: () => [[rack.acento.send.gain, 0, 0.005]],
      oitava: () => [[rack.oitava.send.gain, 0, 0.005]],
      foco: () => [[rack.foco.send.gain, 0, 0.005]],
      suspensao: () => [[rack.suspensao.send.gain, 0, 0.005]],
      calor: () => [[rack.calor.send.gain, 0, 0.005]],
      plateia: () => [[deck.voice.gain, 0, 0.03]],
      subida: () => [[rack.subida.wet.gain, 0, SUBIDA.edgeS], [rack.subida.dry.gain, 1, SUBIDA.edgeS]],
      varredura: () => [[deck.lpf.frequency, open.lpf, 0.03], [deck.lpf.Q, restQ, 0.03]],
      radio: () => [[rack.radio.wet.gain, 0, RADIO.openTau * 4], [deck.lpf.frequency, open.lpf, RADIO.openTau * 4]],
    }[kind]()
  }

  // The record moved under an armed effect. A hand's throw looks for its spot again from
  // where the needle is now; a move of the roteiro goes back to Auto, which knows its place.
  function rearm(kind) {
    const armed = live[kind]
    if (armed.context.move) return cancel(kind, "moved")
    clearTimeout(armed.timer)
    delete live[kind]
    return arm(kind, armed.context, armed.spot)
  }

  function cancel(kind, reason = "hand") {
    const armed = live[kind]
    if (!armed) return
    // Where the effect's own clock stood: whether its sound had reached the room is the booth's to tell.
    const atMs = audioPositionMs(kind)
    clearSchedule(armed)
    delete live[kind]
    armed.releasePeak?.()
    if (armed.sounding && (armed.rest || armed.spot.verse)) release(rack[BUS[kind]].ret.gain, 0, ctx.currentTime, 0.005)
    if (armed.sounding && armed.trackedEcho) release(trackedBuses[kind].capture.gain, 0, ctx.currentTime, 0.01)
    if (armed.sounding) for (const [param, value, tau] of resting(kind, armed.spot)) release(param, value, ctx.currentTime, tau)
    for (const oscillator of armed.oscillators ?? []) oscillator.stop(ctx.currentTime + 0.05)
    armed.source?.stop(ctx.currentTime + 0.05) // after the bus has let it go
    report(kind, "off", {reason, moveId: armed.context.move?.id ?? null, ...(atMs == null ? {} : {atMs})})
  }

  return {
    // One press arms the effect; a second press while armed or sounding cancels it.
    fire(kind, context = {}) {
      if (!ONE_CLICK_FX.includes(kind)) return {ok: false, reason: "desconhecido"}
      if (live[kind]) {
        // Only a hand toggles: Auto asking twice must never cancel what is armed or ringing.
        if (context.move) return {ok: false, reason: "ocupado"}
        cancel(kind)
        return {ok: true, state: "off"}
      }
      if (!deck.audible()) return {ok: false, reason: "parado"}
      if (kind === "repete" && context.move && deck.loop?.on) return {ok: false, reason: "ocupado"}
      if (TRANSITION_FX.includes(kind) && filterTaken()) return {ok: false, reason: "transicao"}
      return arm(kind, context)
    },
    // Project the actual audio envelope onto the original source timeline.
    // It keeps running when a short beat loop wraps the platter underneath it.
    audioPositionMs,
    loopOffsetMs,
    state(kind) {
      return live[kind] ? (live[kind].sounding ? "on" : "armed") : "off"
    },
    // A hand loop takes the record immediately. Leave other layers alone.
    loopStarted() {
      if (live.repete?.context.move) cancel("repete")
    },
    repeatReservation() {
      return live.repete?.context.move ?? recovery
    },
    // Whether an effect holds the deck's dry ("dry") or its filters ("filters") right now: what
    // they read is the effect's, not the DJ's, and reset() gives it back.
    holds(part) {
      const kinds = part === "dry" ? DRY_FX : FILTER_FX
      return Object.keys(live).some(kind => kinds.includes(kind))
    },
    // A load, an eject or a transition takes the deck: every effect stops (tails still ring).
    reset() {
      recovery = null
      for (const kind of Object.keys(live)) cancel(kind, "reset")
    },
    // A loop repeats the source under the running audio envelope. Keep
    // independent effects, but never double up a dry replacement or let
    // a future start fire against the previous pass of the record.
    moved({loopWrap = false} = {}) {
      recovery = null
      for (const [kind, armed] of Object.entries(live)) {
        // Re-arming an earlier effect can take this one's place.
        if (live[kind] !== armed) continue
        // The media clock may cross the boundary a render quantum before
        // Web Audio. Keep the sweep deliberately scheduled on that wrap.
        const landing = armed.spot.loop && armed.spot.loop === deck.loop
        if (loopWrap && armed.sounding && (armed.startS <= ctx.currentTime || landing) && !DRY_FX.includes(kind)) {
          armed.wrapped = true
          continue
        }
        if (armed.sounding) cancel(kind, "moved")
        else {
          rearm(kind)
          // A loop never plays what starts at or after its end. Only a sweep on the loop's own
          // pulse (spot.loop) lands across the wrap: anything else would stay armed for good.
          const next = live[kind]
          if (loopWrap && next && !next.sounding && !next.spot.loop && next.spot.startMs >= deck.loop?.endMs) cancel(kind, "moved")
        }
      }
    },
    // The DJ took the filter knob: the band is theirs again, makeup gain included.
    filterMoved() {
      for (const kind of FILTER_FX) if (live[kind]) cancel(kind, "filter")
    },
    rack() {
      return rack
    },
    destroy() {
      if (destroyed) return
      destroyed = true
      for (const [kind, armed] of Object.entries(live)) {
        clearSchedule(armed)
        for (const oscillator of armed.oscillators ?? []) oscillator.stop(ctx.currentTime)
        if (["foco", "oitava"].includes(kind)) armed.source?.stop(ctx.currentTime)
        delete live[kind]
      }
      headroom.destroy()
      if (rack?.radio) deck.toneTreble.disconnect(rack.radio.low)
      // Each bus hangs its send on the deck's EQ: let go on that side too (reverso has no send).
      for (const bus of Object.values(BUS)) if (rack?.[bus]?.send) deck.toneTreble.disconnect(rack[bus].send)
      if (rack?.horizonte) deck.dry.disconnect(rack.horizonte.split)
      if (rack?.acento) deck.dry.disconnect(rack.acento.high)
      if (rack?.calor) deck.dry.disconnect(rack.calor.high)
      for (const bus of Object.values(trackedBuses)) bus.destroy()
      if (climbDry) {
        deck.hpf.disconnect(climbDry)
        deck.hpf.connect(deck.lpf)
        if (rack?.subida) deck.input.disconnect(rack.subida.filter)
        else climbDry.disconnect()
      }
      if (dropDry) {
        deck.lpf.disconnect(dropDry)
        deck.lpf.connect(deck.voice)
        if (rack?.queda) deck.lpf.disconnect(rack.queda.first)
        else dropDry.disconnect()
      }
      for (const bus of Object.values(rack ?? {})) {
        for (const node of Object.values(bus).flat()) node.disconnect()
      }
      rack = null
    },
  }
}
