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
//   - radio thins the deck to an AM band until the voice comes in (or the
//     phrase turns), level-matched, then snaps open on the beat.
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

import {createRemixHeadroom} from "./remix_headroom.js"
import {filterCutoffHz} from "./deck_mix.js"
import {lineSpans} from "./lyrics_lane.js"
import {getDeckAudio, getScratchPcm} from "./waveform.js"

const LEAD_MS = 150 // how far ahead of the spot the automation is scheduled
const MIN_AHEAD_MS = 120 // the earliest spot findSpot offers (scheduling room)
const VOICE_WINDOW_BEATS = 16 // farther than this, an unrefined throw takes the next beat
export const FIT_WINDOW_BEATS = 32 // with refined lyrics, wait this far for a line whose repeats fit
const RADIO_MIN_BEATS = 4
const PHRASE_BEATS = 8

// returnLevel: measured on three forró records offline (test/browser/fx_listen.mjs), the first
// repeat at 0.8 came back as loud as the whole record over the words it caught (the bus limiter's
// own makeup gain lifts it): a second singer, not an echo. At 0.5 it sits about 4 dB under them.
const ECHO = Object.freeze({lowHz: 550, highHz: 2200, returnLevel: 0.5, tailFloorDb: -24, minFeedback: 0.2,
  maxFeedback: 0.6, unknownFeedback: 0.45, duck: 0.35, audibleDb: -30, maxRepeats: 8})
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
  duck: 0.5, minGapMs: 1500,
  reflections: {left: [7, 13, 19, 29, 37, 47, 61, 73], right: [9, 15, 23, 31, 41, 53, 59, 79]}})
const RADIO = Object.freeze({lowHz: 500, highHz: 2800, openTau: 0.008, maxMakeupDb: 9})
const PLATEIA = Object.freeze({dipDb: -15, bandLowHz: 900, bandHighHz: 3600, refrainWindowBeats: 32,
  lineWindowBeats: 16, releaseBeats: 1 / 2})
// The climb starts where the ear already hears it thin: from 10 Hz half the block was inaudible.
const SUBIDA = Object.freeze({fromHz: 80, topHz: 1200, edgeS: 0.001, beats: 4, thinLowHz: 600})
const PINGPONG = Object.freeze({spread: 0.85})
// The remix layer (Alta keeps something moving all the time; see fx_roteiro.js):
//   dub        a throw of the whole band, not just the voice band: dotted-eighth repeats that ring long
//   jato       a flanger sweeping once across its block: the jet over a band-alone passage
//   varredura  a resonant low-pass swinging closed and open, one cycle every few beats
//   picote     the crossfader chop, faster as it goes, into the "one": the first half keeps the
//              sixteenths the record itself strikes (grooveOf: the zabumba's and the triangle's
//              hits, read off the decoded record), the second half chops every sixteenth and the
//              last beat every thirty-second, then the record is whole on the "one". The holes keep
//              `floor` of the record (never digital silence: a dropout is what a skipping CD sounds
//              like) and the throws keep ringing through them
//   repete     a slice of the record caught and played 2 or 4 times in all, into the next "one"
// Both cut what the couples step to, so both keep a count a dancer can use (the roteiro keeps them rare).
const DUB = Object.freeze({repeatBeats: 3 / 4, lowHz: 250, highHz: 4500, feedback: 0.62, returnLevel: 0.75, duck: 0.4,
  audibleDb: -30, maxRepeats: 12})
// The base sits above one render quantum (~2.9 ms), the least a delay inside a feedback loop can be.
// Measured offline (test/browser/fx_remix_sound.mjs): wet 0.65 with feedback 0.45 notches the
// comb 10 dB under its peaks (impulse response) and adds 1.2 dB alone; under Alta's loudest
// stretch (Dub over a Jato that runs into a Picote or a Repete) the band stays within 1.3 dB of
// the record with no sample at full scale.
const JATO = Object.freeze({baseMs: 3, depthMs: 3.5, feedback: 0.45, wet: 0.65, beats: 8})
const VARREDURA = Object.freeze({lowHz: 380, highHz: 7000, cycleBeats: 4, q: 6, beats: 8})
// grooveOf reads the hits `hopMs` apart over `windowMs`; the record has a groove when, beat after
// beat, the sixteenth it strikes hardest is struck `contrast` times as hard as the one it strikes
// least; a sixteenth of that groove counts as struck from `struck` of the hardest. The gate follows the hits when they agree with each other (three in
// four within `agreeMs` of their median) and sit off the grid by more than `minShiftMs`, by up to `maxShiftMs`.
const PICOTE = Object.freeze({floor: 0.12, beats: 8, hopMs: 2.5, windowMs: 10, struck: 0.5, contrast: 2, agreeMs: 8,
  minShiftMs: 6, maxShiftMs: 40})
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
  dub: "Dub", jato: "Jato", varredura: "Varredura", picote: "Picote", repete: "Repete",
  queda: "Queda do grave", reverso: "Reverso", phaser: "Phaser", tremolo: "Tremolo"})

export const ONE_CLICK_FX = Object.freeze(["eco", "salao", "radio", "plateia", "subida", "pingpong",
  "dub", "jato", "varredura", "picote", "repete", "queda", "reverso", "phaser", "tremolo"])
// Effects that hang on a line's last syllable and ring into the rest.
const THROWS = Object.freeze(["eco", "salao", "pingpong", "dub"])
// The throws that catch the line's last words and repeat them (catchBeats).
const CATCHES = Object.freeze(["eco", "pingpong"])
// Effects that drive the deck's own filters (high-pass, low-pass): one at a time.
const FILTER_FX = Object.freeze(["radio", "subida", "varredura"])
// Effects that drive the deck's dry signal (the throws ring on beside it): one at a time.
const DRY_FX = Object.freeze(["picote", "repete", "tremolo"])
// Effects a transition takes from the deck: the filters and the dry are its tools too.
const TRANSITION_FX = Object.freeze([...FILTER_FX, ...DRY_FX])
// Blocks of the band laid on the phrase grid (a hand) or where the roteiro put them (Auto).
// Effects that sound through a bus of their own beside the dry, and the bus each one owns.
const BUS = Object.freeze({eco: "echo", salao: "room", pingpong: "pingpong", dub: "dub", jato: "jato", repete: "repete",
  reverso: "reverso", phaser: "phaser"})
// Effects that can lift a peak over the record's own: the remix headroom watches while they sound.
const PEAK_FX = Object.freeze(["dub", "jato", "varredura", "eco", "pingpong"])
// The slope of a gate's default edge: short enough to keep the stroke, long enough not to click.
const EDGE_S = 0.003
const BEDS = Object.freeze(["subida", "jato", "varredura", "picote", "repete", "queda", "phaser", "tremolo"])
// Moves of the roteiro that sound exactly where it put them (plannedSpot); the reverse echo runs into its word.
const PLANNED_FX = Object.freeze(["radio", "reverso", ...BEDS])
// What each effect drives: two effects of one group never sound together on a deck.
export const FX_GROUP = Object.freeze({eco: "eco", salao: "salao", pingpong: "pingpong", dub: "dub", jato: "jato",
  plateia: "voz", radio: "filtro", subida: "filtro", varredura: "filtro", picote: "seco", repete: "seco",
  queda: "grave", reverso: "reverso", phaser: "phaser", tremolo: "seco"})
// The block each band effect takes when nothing else sizes it, in beats.
export const BED_BEATS = Object.freeze({subida: SUBIDA.beats, jato: JATO.beats, varredura: VARREDURA.beats,
  picote: PICOTE.beats, repete: REPETE.beats, queda: QUEDA.beats, phaser: PHASER.beats, tremolo: TREMOLO.beats})
// The rest a reverse echo needs before its line, in beats: the swell is that long.
export const REVERSO_BEATS = REVERSO.beats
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

function nextBeat(ms, beatMs, phaseMs) {
  return phaseMs + Math.ceil((ms - phaseMs) / beatMs) * beatMs
}

// How many beats of its line an echo throw catches: the most of CATCH.beats that is sung (from the
// line's start to where the voice stops) and that the rest after it holds, so the first repeat is
// whole before the voice is back. Unmeasured, one beat. Half a bar at most unless the throw is long.
export function catchBeats(spot, beat) {
  if (spot.gapMs == null) return 1
  const stopMs = spot.stopMs ?? spot.endMs, slack = CATCH.slackBeats
  const sung = (stopMs - (spot.lineFromMs ?? spot.startMs)) / beat + slack, room = spot.gapMs / beat + slack
  return CATCH.beats.find(b => (spot.lush || b <= CATCH.shortMax) && b <= sung && b <= room) ?? 1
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

// Where an effect should act, in recording milliseconds, or null.
// For a refused throw, the booth can look for a measured rest through the rest of the record.
export function findSpot(kind, {positionMs, bpm, gridPhaseMs = 0, lyrics = [], durationMs = Infinity, beats = null,
  nextMeasuredRest = false}) {
  if (!(bpm > 0)) return null
  const beat = 60_000 / bpm
  const earliest = positionMs + MIN_AHEAD_MS
  const start = nextBeat(earliest, beat, gridPhaseMs)
  const spot = (startMs, endMs, anchor, label = null, gapMs = null) => startMs < durationMs
    ? {kind, startMs, endMs: Math.min(endMs, durationMs), anchor, label, gapMs,
      voiceAtMs: gapMs == null ? null : endMs + gapMs,
      ...(kind === "picote" && endMs > durationMs ? {downbeatMs: endMs} : {})}
    : null
  // A throw hangs on a line's own stop (lyrics_lane.js lineSpans), never on a stand-in.
  const lines = lineSpans(lyrics, durationMs).filter(span => span.stopMs != null)

  if (BEDS.includes(kind)) {
    // The block ends on the next phrase's downbeat that leaves room for all of it.
    // The Queda is always its one bar; the Tremolo takes whole bars only.
    const held = FX_BLOCKS.includes(beats) && kind !== "queda" && (kind !== "tremolo" || beats % BAR_BEATS === 0)
    const block = held ? beats : BED_BEATS[kind]
    const drop = nextBeat(earliest + block * beat, PHRASE_BEATS * beat, gridPhaseMs)
    if (kind === "repete" && drop > durationMs) return null
    return spot(drop - block * beat, drop, "frase")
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
    const voice = lines.find(span => span.fromMs >= start + RADIO_MIN_BEATS * beat)
    if (voice && voice.fromMs <= start + VOICE_WINDOW_BEATS * beat) return spot(start, voice.fromMs, "voz", voice.line.label)
    const phrase = PHRASE_BEATS * beat
    return spot(start, nextBeat(start + RADIO_MIN_BEATS * beat, phrase, gridPhaseMs), "frase")
  }

  const refined = lines.some(span => span.gapMs != null)
  const window = (refined ? FIT_WINDOW_BEATS : VOICE_WINDOW_BEATS) * beat
  for (const {line, fromMs, stopMs: end, voiceEndMs, gapMs} of lines) {
    // Refined lyrics without a located stop mean the singer carries on: not a rest.
    if ((refined && voiceEndMs == null) || (nextMeasuredRest && gapMs == null)) continue
    // A located end is the last syllable; Whisper's own end gets a whole beat of slack. A located
    // echo throw opens earlier, on the words it catches (sizeSpot), as far as the needle allows.
    const from = Math.max(fromMs, end - (voiceEndMs == null ? beat : beat / 2))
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
  if (!(bpm > 0)) return null
  const startMs = Math.max(move.fromMs, positionMs + MIN_AHEAD_MS), endMs = Math.min(move.landMs, durationMs)
  // Repete catches the chosen bar from its first beat and gives the record back on its one.
  if (kind === "repete" && (startMs > move.fromMs || endMs < move.landMs)) return null
  if (endMs - startMs < 60_000 / bpm) return null
  return {kind, startMs, endMs, anchor: ["radio", "reverso"].includes(kind) ? "voz" : "frase", label: move.label ?? null, gapMs: null, voiceAtMs: null,
    ...(kind === "picote" && move.landMs > durationMs ? {downbeatMs: move.landMs} : {}),
    ...(move.sliceBeats ? {sliceBeats: move.sliceBeats} : {})}
}

// The block that suits a spot: a short rest takes a short throw, and the radio
// runs to the voice it opens on.
export function recommendedBeats(spot, bpm) {
  const beat = 60_000 / bpm
  const rest = spot.gapMs == null ? null : spot.gapMs / beat
  if (CATCHES.includes(spot.kind) && spot.located) return catchBeats(spot, beat)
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
export function sizeSpot(spot, {bpm, beats = null, durationMs = Infinity, earliestMs = -Infinity}) {
  const beat = 60_000 / bpm
  const recommended = recommendedBeats(spot, bpm)
  // A band block was already sized to end on its downbeat (findSpot, plannedSpot), the swell on its word.
  if (BEDS.includes(spot.kind) || spot.kind === "reverso") return {...spot, beats: (spot.endMs - spot.startMs) / beat, recommendedBeats: recommended}
  // An echo throw catches whole words: from `catch` beats before the voice stops (a hand's block,
  // up to a bar) to just after it, and repeats them `catch` beats apart.
  // Only where the voice's stop was located: Whisper's own end is a beat loose, so a throw there
  // keeps the knob (opens a beat before it and lets go through the rest).
  if (CATCHES.includes(spot.kind) && spot.anchor === "voz" && spot.located) {
    const want = FX_BLOCKS.includes(beats) ? Math.min(beats, CATCH.beats[0]) : recommended
    const stopMs = spot.stopMs ?? spot.endMs
    // Fired with the line already under way: the most of it still ahead of the needle. Under a beat
    // left, it catches what is (the last syllable) and still repeats on the beat.
    const caught = CATCH.beats.find(b => b <= want && stopMs - b * beat >= earliestMs) ?? 1
    const startMs = Math.max((spot.lineFromMs ?? spot.startMs) - CATCH.preBeats * beat, stopMs - caught * beat, Math.min(earliestMs, spot.startMs))
    return {...spot, startMs, endMs: Math.min(stopMs + CATCH.closeBeats * beat, durationMs), stopMs, catchBeats: caught,
      beats: caught, recommendedBeats: recommended}
  }
  // Left alone, the radio opens on the voice and the plateia covers its whole line.
  const chosen = FX_BLOCKS.includes(beats) ? beats : ["radio", "plateia"].includes(spot.kind) ? null : recommended
  if (chosen == null) return {...spot, beats: (spot.endMs - spot.startMs) / beat, recommendedBeats: recommended}
  return {...spot, endMs: Math.min(spot.startMs + chosen * beat, durationMs), beats: chosen, recommendedBeats: recommended}
}

// The numbers one spot will sound like, in recording milliseconds.
export function planFor(spot, {bpm, rate = 1}) {
  const beat = 60_000 / bpm
  const length = spot.endMs - spot.startMs
  // The send lets go inside the block, never past it: half the block, at most two beats.
  const knob = {attackMs: Math.min(beat * KNOB.attackBeats, length / 4),
    fadeFromMs: spot.endMs - Math.min(length / 2, beat * KNOB.maxReleaseBeats)}
  const ducked = atMs => spot.voiceAtMs != null && atMs >= spot.voiceAtMs
  if (spot.kind === "eco" || spot.kind === "pingpong") {
    // A caught phrase repeats its own length apart; the send is open on the words and shut as the
    // voice stops (no knob release through the rest). A throw on the beat grid (no line) repeats on the beat.
    const period = beat * (spot.catchBeats ?? 1)
    const caught = spot.catchBeats != null
    const send = caught ? {attackMs: Math.min(beat * CATCH.attackBeats, length / 4), fadeFromMs: spot.stopMs} : knob
    const rests = spot.gapMs == null ? null : Math.floor(spot.gapMs / period)
    const minFeedback = spot.lush ? LUSH_MIN_FEEDBACK : ECHO.minFeedback
    const feedback = rests == null
      ? ECHO.unknownFeedback
      : Math.min(ECHO.maxFeedback, Math.max(minFeedback, 10 ** (ECHO.tailFloorDb / (20 * Math.max(rests, 1)))))
    const repeats = []
    for (let k = 1, level = 1; k <= ECHO.maxRepeats && 20 * Math.log10(level) > ECHO.audibleDb; k++, level *= feedback) {
      const atMs = spot.startMs + k * period
      repeats.push({atMs, endMs: spot.endMs + k * period, level: ducked(atMs) ? level * ECHO.duck : level})
    }
    return {beatMs: beat, ...send, delayMs: period, catchBeats: spot.catchBeats ?? null, returnLevel: ECHO.returnLevel, feedback, repeats,
      duckAtMs: spot.voiceAtMs, tailEndMs: repeats.at(-1)?.endMs ?? spot.endMs}
  }
  if (spot.kind === "salao") {
    const preDelayMs = beat / 4
    return {beatMs: beat, ...knob, returnLevel: ROOM.returnLevel, duckLevel: ROOM.duck, rt60Ms: ROOM_TAIL_MS * rate, preDelayMs,
      duckAtMs: spot.voiceAtMs, tailEndMs: spot.endMs + preDelayMs + ROOM_TAIL_MS * rate}
  }
  if (spot.kind === "plateia") {
    const releaseMs = beat * PLATEIA.releaseBeats
    return {beatMs: beat, attackMs: beat / 8, releaseMs, dipDb: PLATEIA.dipDb, tailEndMs: spot.endMs + releaseMs}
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
  if (spot.kind === "picote") return picotePlan(spot, beat)
  if (spot.kind === "repete") {
    // The first slice plays dry and is caught; the catch then plays to the block's end. A dancer
    // needs a count: the slice sounds 2 or 4 times in all. Auto names its slice (spot.sliceBeats);
    // a hand's block is four plays of a quarter of it (one beat: two halves). A block that is not
    // whole beats (the record ends, the needle is past its start) has no count: plays 0.
    const blockBeats = Math.round(length / beat * 1e6) / 1e6
    const sliceBeats = spot.sliceBeats ?? (blockBeats <= 1 ? blockBeats / 2 : blockBeats / 4)
    const sliceMs = beat * sliceBeats, plays = Number.isInteger(blockBeats) ? blockBeats / sliceBeats : 0
    return {beatMs: beat, sliceMs, plays, captureEndMs: spot.startMs + sliceMs, repeats: Math.max(0, plays - 1), tailEndMs: spot.endMs}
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
  if (spot.kind === "tremolo") {
    // Whole eighths counted back from the block's end (its "one"): a block that starts late
    // waits for the next eighth of the grid, and every eighth, the last one too, is whole.
    const stepMs = beat * TREMOLO.stepBeats, steps = Math.floor(length / stepMs + 1e-6)
    return {beatMs: beat, depth: TREMOLO.depth, stepMs, steps, fromMs: spot.endMs - steps * stepMs, tailEndMs: spot.endMs}
  }
  // The band closes over a beat and opens again as a sweep that ends on the spot's last beat.
  const sweep = Math.min(beat, length / 4)
  return {beatMs: beat, closeEndMs: spot.startMs + sweep, openFromMs: spot.endMs - sweep, tailEndMs: spot.endMs}
}

// The picote's windows (where the dry plays), counted back from the block's end (its "one"), so
// every edge is on the record's grid even when the block starts late. Faster as it goes:
//   the first half   the sixteenths the record strikes (spot.groove.profile: the beat's own pattern,
//                    the same in every beat; without one, the sixteenth on each eighth)
//   the second half  every sixteenth, half of it open
//   the last beat    every thirty-second, half of it open
// and the record is whole on the "one". The record's own hits, when they sit off the grid, move
// the whole gate onto them (spot.groove.shiftMs): a chop off the beat is a skipping CD.
function picotePlan(spot, beat) {
  const downbeatMs = spot.downbeatMs ?? spot.endMs
  const beats = Math.max(1, Math.round((downbeatMs - spot.startMs) / beat)), steps = []
  const shiftMs = spot.groove?.shiftMs ?? 0
  const open = (from, to) => {
    const atMs = Math.max(spot.startMs, downbeatMs - (beats - from) * beat + shiftMs)
    const endMs = Math.min(spot.endMs, downbeatMs - (beats - to) * beat + shiftMs)
    if (!(endMs > atMs)) return
    // Two struck sixteenths in a row are one window: a hole between them would shut the second.
    if (steps.length && Math.abs(steps.at(-1).endMs - atMs) < 1e-6) steps.at(-1).endMs = endMs
    else steps.push({atMs, endMs})
  }
  const half = Math.floor(beats / 2)
  for (let b = 0; b < beats; b++) {
    if (b === beats - 1) for (let i = 0; i < 8; i++) open(b + i / 8, b + i / 8 + 1 / 16)
    else if (b >= half) for (let i = 0; i < 4; i++) open(b + i / 4, b + i / 4 + 1 / 8)
    else for (const i of struckSixteenths(spot.groove?.profile)) open(b + i / 4, b + (i + 1) / 4)
  }
  return {beatMs: beat, floor: PICOTE.floor, steps, shiftMs, tailEndMs: spot.endMs}
}

// Which sixteenths of one beat stay open: the beat's own "one" and every sixteenth struck at least
// PICOTE.struck as hard as its strongest, but never all four (then it would not chop). Without the
// record's hits, the two on the eighths.
function struckSixteenths(strengths) {
  if (!strengths || strengths.length < 4 || !(Math.max(...strengths) > 0)) return [0, 2]
  const top = Math.max(...strengths)
  const kept = [0, 1, 2, 3].filter(i => i === 0 || strengths[i] >= PICOTE.struck * top)
  if (kept.length < 4) return kept
  const weakest = [1, 2, 3].reduce((w, i) => strengths[i] < strengths[w] ? i : w, 1)
  return kept.filter(i => i !== weakest)
}

// The record's own hits on the sixteenths of [startMs, startMs + slots * slotMs): how hard each
// sixteenth is struck (the largest rise in RMS near its grid line, 0..1 of the strongest), the
// beat's pattern (profile: the four sixteenths of a beat, averaged over the beats, 0..1), and how
// far the hits sit from the grid. The shift is the median offset of the struck sixteenths, kept
// only when they agree and are off by enough to hear. Null without samples, or without a groove
// (a pad, a wash of noise: every sixteenth alike).
export function grooveOf(pcm, sampleRate, {startMs, slotMs, slots}) {
  if (!pcm?.length || !(sampleRate > 0) || !(slots > 0)) return null
  const hop = Math.max(1, Math.round(PICOTE.hopMs / 1000 * sampleRate)), size = Math.round(PICOTE.windowMs / 1000 * sampleRate)
  const reachMs = slotMs / 3
  const fromFrame = Math.floor(((startMs - reachMs) / 1000 * sampleRate) / hop) - 1
  const toFrame = Math.ceil(((startMs + slots * slotMs + reachMs) / 1000 * sampleRate) / hop) + 1
  const level = frame => {
    const first = frame * hop
    if (first < 0 || first + size > pcm.length) return null
    let sum = 0
    for (let i = first; i < first + size; i++) sum += pcm[i] * pcm[i]
    return Math.sqrt(sum / size)
  }
  // The rise in level into each frame from the window before it: an attack, not a loud stretch, and
  // a loud one (the zabumba) far above a soft one (a brush on the triangle).
  const rise = new Map()
  const lag = Math.max(1, Math.round(size / hop))
  for (let f = fromFrame; f <= toFrame; f++) {
    const now = level(f), before = level(f - lag)
    if (now != null && before != null) rise.set(f, Math.max(0, now - before))
  }
  if (!rise.size) return null
  const strengths = [], offsets = []
  for (let k = 0; k < slots; k++) {
    const gridMs = startMs + k * slotMs
    let best = 0, bestMs = gridMs
    for (let f = Math.floor((gridMs - reachMs) / 1000 * sampleRate / hop); f * hop / sampleRate * 1000 <= gridMs + reachMs; f++) {
      const value = rise.get(f) ?? 0
      // The level is read over the window from f on: the rise is largest when it starts on the attack.
      if (value > best) [best, bestMs] = [value, f * hop / sampleRate * 1000]
    }
    strengths.push(best)
    offsets.push(bestMs - gridMs)
  }
  const top = Math.max(...strengths)
  if (!(top > 0)) return null
  const profile = [0, 1, 2, 3].map(i => {
    const own = strengths.filter((_, k) => k % 4 === i)
    return own.reduce((sum, value) => sum + value, 0) / own.length
  })
  const hardest = Math.max(...profile)
  if (hardest < PICOTE.contrast * Math.min(...profile)) return null
  const quantile = (values, p) => [...values].sort((a, b) => a - b)[Math.floor((values.length - 1) * p)]
  const struck = offsets.filter((_, k) => strengths[k] >= PICOTE.struck * top)
  // Three hits in four within agreeMs of the median: one stray hit does not move the gate, two camps do not either.
  const centre = quantile(struck, 0.5), spread = quantile(struck.map(offset => Math.abs(offset - centre)), 0.75)
  const shiftMs = spread <= PICOTE.agreeMs && Math.abs(centre) >= PICOTE.minShiftMs
    ? Math.max(-PICOTE.maxShiftMs, Math.min(PICOTE.maxShiftMs, centre)) : 0
  return {strengths: strengths.map(value => value / top), profile: profile.map(value => value / hardest), shiftMs: Math.round(shiftMs * 10) / 10}
}

// The AM band over a stretch of the decoded record: how much quieter it is in dB
// (0..max, the makeup that level-matches it) and its envelope at `bps` bins per
// second, for the screen's "with the effect" trace.
// A two-pole Butterworth section, sample by sample.
function biquad(type, hz, sampleRate) {
  const w = 2 * Math.PI * hz / sampleRate, alpha = Math.sin(w) / (2 * Math.SQRT1_2), cos = Math.cos(w)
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
export function reverseSwell(pcm, sampleRate, {atMs, swellMs, takeMs}) {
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
  return swell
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

// What each band effect takes out, for the screen's trace (the radio also gets its makeup).
const MEASURED_BAND = {
  radio: {},
  plateia: {lowHz: PLATEIA.bandLowHz, highHz: PLATEIA.bandHighHz},
  subida: {lowHz: SUBIDA.thinLowHz, highHz: 20_000},
  queda: {lowHz: QUEDA.hz, highHz: 20_000},
}

// The decoded record an effect reads its own sound from (the reverse echo): mono samples and their rate.
function recordOf(deck) {
  return {pcm: getScratchPcm(deck.trackId), sampleRate: getDeckAudio(deck.trackId)?.sampleRate}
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

function filter(ctx, type, hz) {
  const node = ctx.createBiquadFilter()
  node.type = type
  node.frequency.value = hz
  return node
}

// Parallel buses from the deck's EQ to its meter tap (they live as long as
// the deck). The echo's voice-band filters sit INSIDE the feedback loop, so every
// repeat comes back darker than the last; the room is high-passed and pre-delayed
// so the word and the zabumba stay dry.
function echoBus(ctx, from, to, {lowHz, highHz, feedback, returnLevel}) {
  const echo = {send: ctx.createGain(), delay: ctx.createDelay(CATCH.maxDelayS), low: filter(ctx, "highpass", lowHz),
    high: filter(ctx, "lowpass", highHz), feedback: ctx.createGain(),
    limiter: ctx.createDynamicsCompressor(), ret: ctx.createGain()}
  echo.send.gain.value = 0
  echo.feedback.gain.value = feedback
  echo.limiter.threshold.value = -12
  echo.limiter.ratio.value = 12
  echo.ret.gain.value = returnLevel
  from.connect(echo.send)
  echo.send.connect(echo.delay)
  echo.delay.connect(echo.low)
  echo.low.connect(echo.high)
  echo.high.connect(echo.feedback)
  echo.feedback.connect(echo.delay)
  echo.high.connect(echo.limiter)
  echo.limiter.connect(echo.ret)
  echo.ret.connect(to)
  return echo
}

// Keep the DJ's high-pass running throughout the climb. Switching between two
// already-filtered signals on the beat avoids ringing the sweep back down through the bass.
function createClimb(ctx, deck) {
  const filter = ctx.createBiquadFilter(), wet = ctx.createGain(), dry = ctx.createGain()
  filter.type = "highpass"
  filter.Q.value = deck.hpf.Q.value
  wet.gain.value = 0
  deck.input.connect(filter)
  filter.connect(wet)
  wet.connect(deck.lpf)
  deck.hpf.disconnect(deck.lpf)
  deck.hpf.connect(dry)
  dry.connect(deck.lpf)
  return {filter, wet, dry}
}

// The Queda's pair of high-passes runs beside the record from the low-pass on; a bar switches
// to it and back. The record's own path is a gain at one: untouched while nothing drops.
function createDrop(ctx, deck) {
  const [first, second] = QUEDA.q.map(q => {
    const node = filter(ctx, "highpass", QUEDA.hz)
    node.Q.value = 20 * Math.log10(q) // a high-pass's Q is in dB; these two make a Butterworth slope
    return node
  })
  const wet = ctx.createGain(), dry = ctx.createGain()
  wet.gain.value = 0
  deck.lpf.disconnect(deck.voice)
  deck.lpf.connect(dry)
  dry.connect(deck.voice)
  deck.lpf.connect(first)
  first.connect(second)
  second.connect(wet)
  wet.connect(deck.voice)
  return {first, second, wet, dry}
}

function createRack(ctx, from, to) {
  const echo = echoBus(ctx, from, to, {...ECHO, feedback: ECHO.unknownFeedback})
  const dub = echoBus(ctx, from, to, DUB)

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

  // Ping-pong: two crossed delays, one per side; each repeat hops to the other ear.
  const pingpong = {send: ctx.createGain(), low: filter(ctx, "highpass", ECHO.lowHz), high: filter(ctx, "lowpass", ECHO.highHz),
    left: ctx.createDelay(CATCH.maxDelayS), right: ctx.createDelay(CATCH.maxDelayS), toRight: ctx.createGain(), toLeft: ctx.createGain(),
    panLeft: ctx.createStereoPanner(), panRight: ctx.createStereoPanner(), ret: ctx.createGain()}
  pingpong.send.gain.value = 0
  pingpong.toRight.gain.value = pingpong.toLeft.gain.value = ECHO.unknownFeedback
  pingpong.panLeft.pan.value = -PINGPONG.spread
  pingpong.panRight.pan.value = PINGPONG.spread
  pingpong.ret.gain.value = ECHO.returnLevel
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
  jato.delay.connect(jato.ret)
  jato.ret.connect(to)

  // Repete captures just its first slice. Its delay is sized to the selected block when armed.
  const repete = {send: ctx.createGain(), ret: ctx.createGain()}
  repete.send.gain.value = repete.ret.gain.value = 0
  from.connect(repete.send)
  repete.ret.connect(to)

  // Reverso: its swell is a buffer made from the record when armed; the bus is where it is let go.
  const reverso = {ret: ctx.createGain()}
  reverso.ret.connect(to)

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
  phaser.ret.connect(to)
  return {echo, room, pingpong, dub, jato, repete, reverso, phaser}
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
  let rack = null
  let restQ = null // the low-pass's own resonance, read before the first Varredura touches it
  const live = {} // kind -> {token, context, spot, plan, timer, sounding}

  const report = (kind, state, extra = {}) => emit("oneClickFx", {deck: deck.id, kind, state, ...extra})
  const rate = () => deck.playbackRate || 1
  const describe = ({spot, plan, context, landMs}) => ({startMs: spot.startMs, endMs: spot.endMs, anchor: spot.anchor,
    label: spot.label, gapMs: spot.gapMs, beats: spot.beats, recommendedBeats: spot.recommendedBeats, plan,
    landMs, moveId: context.move?.id ?? null})

  // previous: the spot this effect was already armed on. A re-arm that lands on the same
  // spot (a scrub that did not pass it) only resets the timer; the booth heard it once.
  function arm(kind, context, previous = null) {
    const durationMs = deck.durationMs ?? Infinity, positionMs = deck.positionMs()
    const found = context.move && PLANNED_FX.includes(kind)
      ? plannedSpot(kind, context.move, {positionMs, bpm: deck.bpm, durationMs})
      : findSpot(kind, {positionMs, bpm: deck.bpm, durationMs,
        gridPhaseMs: context.gridPhaseMs ?? 0, lyrics: context.lyrics, beats: context.beats})
    const spot = found && sizeSpot(context.lush ? {...found, lush: true} : found,
      {bpm: deck.bpm, beats: context.beats, durationMs, earliestMs: positionMs + MIN_AHEAD_MS})
    if (!spot) {
      const reason = !(deck.bpm > 0) ? "sem-bpm"
        : PLANNED_FX.includes(kind) ? "sem-ponto" : kind === "plateia" ? "sem-linha" : "sem-vao"
      report(kind, "off", {reason, moveId: context.move?.id ?? null})
      return {ok: false, reason}
    }
    // Build the buses now, a beat or more ahead: generating the room takes tens of
    // milliseconds, which on the landing path would push the first throw off the word.
    if (BUS[kind] && !rack?.echo) rack = {...rack, ...createRack(ctx, deck.toneTreble, deck.remixOutput)}
    if (kind === "subida" && !rack?.subida) rack = {...rack, subida: createClimb(ctx, deck)}
    if (kind === "queda" && !rack?.queda) rack = {...rack, queda: createDrop(ctx, deck)}
    if (kind === "varredura") restQ ??= deck.lpf.Q.value
    if (kind === "picote") {
      // The chop follows the record's own hits over its first half (grooveOf), read off the decoded record.
      const {pcm, sampleRate} = record(deck), beat = 60_000 / deck.bpm, downbeatMs = spot.downbeatMs ?? spot.endMs
      const beats = Math.max(1, Math.round((downbeatMs - spot.startMs) / beat))
      spot.groove = grooveOf(pcm, sampleRate, {startMs: downbeatMs - beats * beat, slotMs: beat / 4, slots: beats * 4})
    }
    const plan = planFor(spot, {bpm: deck.bpm, rate: rate()})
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
      bus.delay = ctx.createDelay(historyS)
      bus.send.connect(bus.delay)
      bus.delay.connect(bus.ret)
    }
    let swell = null
    if (kind === "reverso") {
      const {pcm, sampleRate} = record(deck)
      const samples = reverseSwell(pcm, sampleRate, {atMs: spot.endMs, swellMs: plan.swellMs, takeMs: plan.takeMs})
      if (!samples) {
        // Not "sem-vao": the rest is there, the record's samples are not (or nothing sounds on the line).
        report(kind, "off", {reason: "sem-audio", moveId: context.move?.id ?? null})
        return {ok: false, reason: "sem-audio"}
      }
      swell = ctx.createBuffer(1, samples.length, sampleRate)
      swell.getChannelData(0).set(samples)
      plan.swellPeaks = binPeaks(samples, sampleRate)
    }
    if (MEASURED_BAND[kind]) {
      const band = measure(deck, spot.startMs, spot.endMs, MEASURED_BAND[kind])
      if (kind === "radio") plan.makeupDb = Math.round(band.db * 10) / 10
      plan.bandPeaks = band.peaks
    }
    // A new effect takes the group's controls only once it has a playable spot.
    for (const other of Object.keys(live)) if (other !== kind && FX_GROUP[other] === FX_GROUP[kind]) cancel(other, "filter")
    const waitMs = (spot.startMs - deck.positionMs()) / rate()
    live[kind] = {token: deck.loadToken, context, spot, plan, swell, landMs: context.move?.landMs ?? hitMs(found),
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
    const position = deck.positionMs()
    const aheadMs = (armed.spot.startMs - position) / rate()
    // A seek, loop or stall moved the record: look for the next spot instead.
    if (aheadMs < 0 || aheadMs > LEAD_MS * 3) return rearm(kind)
    const now = ctx.currentTime
    const at = ms => now + (ms - position) / rate() / 1000
    const {spot, plan} = armed
    const startS = at(spot.startMs), endS = at(spot.endMs), tailEndS = at(plan.tailEndMs)
    if (PEAK_FX.includes(kind)) {
      // A delay rings on after its send shuts: the guard stays until its last repeat.
      const tailS = ["dub", "eco", "pingpong"].includes(kind) ? tailEndS - endS : 0
      armed.releasePeak = headroom.protect(startS, tailEndS, tailS)
    }
    const beatS = plan.beatMs / rate() / 1000
    const send = param => openSend(param, startS, plan.attackMs / rate() / 1000, at(plan.fadeFromMs), endS)
    if (kind === "pingpong") {
      const pp = rack.pingpong
      // The two delays share the loop's one render quantum: WebKit adds it on one hop, Chromium on
      // the other, so each gives back half (each hop within 1.5 ms of the beat in both).
      const hopS = plan.delayMs / rate() / 1000
      for (const delay of [pp.left, pp.right]) {
        settle(delay.delayTime, (Math.round(hopS * ctx.sampleRate) - RENDER_QUANTUM / 2) / ctx.sampleRate, now)
      }
      for (const hop of [pp.toRight, pp.toLeft]) settle(hop.gain, plan.feedback, now)
      settle(pp.ret.gain, ECHO.returnLevel, now)
      send(pp.send.gain)
      if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
        pp.ret.gain.setTargetAtTime(ECHO.returnLevel * ECHO.duck, at(plan.duckAtMs), 0.02)
      }
    } else if (kind === "plateia") {
      const dip = deck.voice.gain
      dip.cancelScheduledValues(startS)
      dip.setValueAtTime(0, startS)
      dip.linearRampToValueAtTime(plan.dipDb, startS + plan.attackMs / rate() / 1000)
      dip.setValueAtTime(plan.dipDb, endS)
      dip.linearRampToValueAtTime(0, at(plan.tailEndMs))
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
      settle(bus.ret.gain, plan.returnLevel, now)
      send(bus.send.gain)
      if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
        bus.ret.gain.setTargetAtTime(plan.returnLevel * (plan.duckLevel ?? ECHO.duck), at(plan.duckAtMs), 0.02)
      }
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
    } else if (kind === "picote") {
      // Each window is whole: it opens just before its grid line (the stroke on it passes) and
      // closes just after its end. The dry is open again on the block's last beat.
      const moves = []
      for (const step of plan.steps) {
        if (step.atMs > spot.startMs) moves.push([at(step.atMs) - EDGE_S, 1])
        if (step.endMs < spot.endMs) moves.push([at(step.endMs), plan.floor])
      }
      if (moves.length && moves.at(-1)[1] !== 1) moves.push([endS - EDGE_S, 1])
      gate(deck.dry.gain, startS, 1, moves)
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
      gate(bus.ret.gain, startS, 0, [[caughtS - EDGE_S, 1], [endS - EDGE_S, 0]])
      gate(deck.dry.gain, startS, 1, [[caughtS, 0], [endS - EDGE_S, 1]])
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
      settle(rack.room.ret.gain, ROOM.returnLevel, now)
      send(rack.room.send.gain)
      if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
        rack.room.ret.gain.setTargetAtTime(ROOM.returnLevel * ROOM.duck, at(plan.duckAtMs), 0.03)
      }
    } else {
      const open = openFilterHz(deck), close = (plan.closeEndMs - spot.startMs) / rate() / 1000 / 5 // ~99% closed
      const openS = at(plan.openFromMs)
      const makeup = 10 ** ((plan.makeupDb ?? 0) / 20)
      // The band never opens a filter the DJ had closed further than the radio does.
      for (const [param, hz, back, ramp] of [
        [deck.hpf.frequency, Math.max(RADIO.lowHz, open.hpf), open.hpf, "exponentialRampToValueAtTime"],
        [deck.lpf.frequency, Math.min(RADIO.highHz, open.lpf), open.lpf, "exponentialRampToValueAtTime"],
        [deck.input.gain, makeup, 1, "linearRampToValueAtTime"]]) {
        param.cancelScheduledValues(startS)
        param.setTargetAtTime(hz, startS, close)
        // The door swings open over the last beat (a frequency sweep, not a snap) and lands on the voice.
        param.setValueAtTime(hz, openS)
        param[ramp](back, endS)
      }
    }
    armed.sounding = true
    const tailS = tailEndS - now
    report(kind, "on", {durationMs: Math.round(tailS * 1000), ...describe(armed)})
    armed.timer = setTimeout(() => {
      delete live[kind]
      report(kind, "off", {reason: "done", moveId: armed.context.move?.id ?? null})
    }, tailS * 1000)
  }

  // Everything an effect drives, where it rests and how fast it eases back there: a cancel
  // mid-sound leaves no dry shut, no filter closed, no loop feeding itself.
  function resting(kind) {
    const open = openFilterHz(deck), bus = rack?.[BUS[kind]]
    if (kind === "repete") {
      return [[bus.send.gain, 0, 0.005], [bus.ret.gain, 0, 0.005], [deck.dry.gain, 1, 0.005]]
    }
    if (kind === "reverso") return [[bus.ret.gain, 0, 0.005]]
    if (bus) return [[bus.send.gain, 0, 0.01]]
    return {
      queda: () => [[rack.queda.wet.gain, 0, 0.005], [rack.queda.dry.gain, 1, 0.005]],
      tremolo: () => [[deck.dry.gain, 1, 0.005]],
      plateia: () => [[deck.voice.gain, 0, 0.03]],
      subida: () => [[rack.subida.wet.gain, 0, SUBIDA.edgeS], [rack.subida.dry.gain, 1, SUBIDA.edgeS]],
      varredura: () => [[deck.lpf.frequency, open.lpf, 0.03], [deck.lpf.Q, restQ, 0.03]],
      picote: () => [[deck.dry.gain, 1, 0.005]],
      radio: () => [[deck.hpf.frequency, open.hpf, RADIO.openTau * 4], [deck.lpf.frequency, open.lpf, RADIO.openTau * 4],
        [deck.input.gain, 1, RADIO.openTau * 4]],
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
    clearTimeout(armed.timer)
    delete live[kind]
    armed.releasePeak?.()
    if (armed.sounding) for (const [param, value, tau] of resting(kind)) release(param, value, ctx.currentTime, tau)
    armed.source?.stop(ctx.currentTime + 0.05) // after the bus has let it go
    report(kind, "off", {reason, moveId: armed.context.move?.id ?? null})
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
      if (TRANSITION_FX.includes(kind) && filterTaken()) return {ok: false, reason: "transicao"}
      return arm(kind, context)
    },
    state(kind) {
      return live[kind] ? (live[kind].sounding ? "on" : "armed") : "off"
    },
    // Whether an effect holds the deck's dry ("dry") or its filters ("filters") right now: what
    // they read is the effect's, not the DJ's, and reset() gives it back.
    holds(part) {
      const kinds = part === "dry" ? DRY_FX : FILTER_FX
      return Object.keys(live).some(kind => kinds.includes(kind))
    },
    // A load, an eject or a transition takes the deck: every effect stops (tails still ring).
    reset() {
      for (const kind of Object.keys(live)) cancel(kind, "reset")
    },
    // A seek, cue, loop wrap or pitch change moved the record against the audio clock: a
    // sounding effect was scheduled on the old one, so it stops; an armed one finds its
    // spot again from the new position now, not when its stale timer fires.
    moved() {
      for (const [kind, armed] of Object.entries(live)) {
        if (armed.sounding) cancel(kind, "moved")
        else rearm(kind)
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
      for (const [kind, armed] of Object.entries(live)) {
        clearTimeout(armed.timer)
        delete live[kind]
      }
      headroom.destroy()
      if (rack?.subida) {
        deck.input.disconnect(rack.subida.filter)
        deck.hpf.disconnect(rack.subida.dry)
        deck.hpf.connect(deck.lpf)
      }
      if (rack?.queda) {
        deck.lpf.disconnect(rack.queda.dry)
        deck.lpf.disconnect(rack.queda.first)
        deck.lpf.connect(deck.voice)
      }
      for (const bus of Object.values(rack ?? {})) {
        for (const node of Object.values(bus).flat()) node.disconnect()
      }
      rack = null
    },
  }
}
