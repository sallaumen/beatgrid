// When an automatic passage leaves the record on air, and how much of it fits. Pure
// arithmetic over what the engine knows of the two decks at that instant; no audio here.
//
// A deck, as these rules see it:
//   durationS   length of its media                 rate      its playback rate
//   positionMs  the needle, in the record's time    looping   a loop holds it
//   ending      what decoding the file measured: {durationS, firstSoundS, lastSoundS, fades}, or null
//   program     it alone is heard in the room
//   ringing     its echo is open or still in the air
//   effects     a one-click effect sounds on it
//   dry         nothing colours it, so a plain blend keeps its level
//   waiting     (incoming) loaded, playable and stopped where the set left it: not cued by hand
//
// Times are in the record's own milliseconds. A missing measurement never moves an exit.
import {isSectionCue} from "./section_cue.js"

// An early-fired breather rides the echo over the current phrase this long before
// dissolving into the gap (mirrors the server's 4s fire lead).
export const BREATHER_TAIL_S = 4

// The decoded file is the one the deck plays when both lengths agree.
const TOLERANCE_S = 0.1
const sameFile = deck => deck.ending && Math.abs(deck.ending.durationS - deck.durationS) <= TOLERANCE_S
const otherFile = deck => !deck.ending || Math.abs(deck.ending.durationS - deck.durationS) > TOLERANCE_S
const coloured = deck => deck.ringing || deck.effects

// Count only decoded silence at a server-approved automatic opening. This
// only sets the launch time. Missing evidence abstains.
export function openingRestMs(transition, to) {
  if (!transition?.pair_rest || transition.to_ms !== 0 || !to?.waiting) return null
  if (to.looping || !(to.rate > 0) || !sameFile(to)) return null
  return Math.floor(to.ending.firstSoundS * 1000 / to.rate)
}

// Only at physical EOF: keep the cut's original launch time and leave
// 80 ms of preroll at room speed. Never seek through noise or a pickup,
// even when the waveform treats it as silence. Bound work at the handoff.
export function silentLeadMs(transition, to, pcm) {
  if (transition?.type !== "cut" || !transition.finish_at_end || transition.breather ||
      openingRestMs(transition, to) == null) return 0
  const skipMs = Math.floor(to.ending.firstSoundS * 1000 - 80 * to.rate)
  if (!pcm || skipMs <= 0 || skipMs > 1000) return 0
  const frames = Math.ceil(skipMs * pcm.sampleRate / 1000)
  for (let channel = 0; channel < pcm.numberOfChannels; channel++) {
    const samples = pcm.getChannelData(channel)
    for (let i = 0; i < frames; i++) {
      if (samples[i] !== 0) return 0
    }
  }
  return skipMs
}

// The server checks the marked voice and manual cues. Only substitute a
// blend for a natural cut when the live decks still match that evidence.
export function autoTransition(transition, from, to, postponeMs = 0) {
  if (!transition?.blend_tail || !blendsTail(transition, from, to, postponeMs)) return transition
  return {...transition, type: "crossfade", finish_at_end: false, from_ms: from.durationS * 1000 - 5000}
}

function blendsTail(transition, from, to, postponeMs) {
  if (!transition.finish_at_end || transition.type !== "cut" ||
      transition.breather || !(transition.ending_gap_ms > 0) || postponeMs) return false
  if (!(Math.abs(transition.from_ms - from.durationS * 1000) <= 100)) return false
  const opening = openingRestMs(transition, to)
  if (opening == null || opening > 800 || from.rate !== 1 || from.looping) return false
  return Boolean(from.ending?.fades && sameFile(from) &&
    from.ending.durationS - from.ending.lastSoundS < .5 && from.positionMs <= from.durationS * 1000 - 4500 &&
    from.program && to.rate === 1 && to.durationS >= 10 && from.dry && to.dry && !from.effects)
}

// Where the passage leaves the record. `padded` says the file already ends in a silence
// long enough for the breather, so the exit is its last sound instead of the mark.
export function passageExit(transition, from, to, postponeMs = 0) {
  if (endsInLongSilence(transition, from)) return {ms: from.ending.lastSoundS * 1000 + postponeMs, padded: true}
  if (transition.finish_at_end) return {ms: naturalExitMs(transition, from, to, postponeMs), padded: false}
  const mark = transition.breather && Number.isFinite(from.durationS) && from.durationS > 0
    ? (from.durationS - BREATHER_TAIL_S) * 1000
    : transition.from_ms
  return {ms: clampExitMs(mark, from.durationS) + postponeMs, padded: false}
}

// A long, measured suffix is already quiet. Wait for the last sounding
// stereo bucket, then count the full dance-floor pause exactly once.
function endsInLongSilence(transition, from) {
  return Boolean(transition.breather && !transition.finish_at_end && from.program && sameFile(from) &&
    from.rate > 0 && (from.ending.durationS - from.ending.lastSoundS) / from.rate >= BREATHER_TAIL_S && !coloured(from))
}

function naturalExitMs(transition, from, to, postponeMs) {
  const end = from.durationS > 0 ? from.durationS * 1000 : Infinity
  if (otherFile(from) || !from.program) return end
  if (transition.type !== "cut" || transition.breather || !(transition.ending_gap_ms > 0)) return end
  // Keep short recorded breaths intact. A long suffix contributes the requested rest at room speed.
  const opening = openingRestMs(transition, to)
  const minPadding = opening == null ? 2 : 1.25
  if ((from.ending.durationS - from.ending.lastSoundS) / from.rate < minPadding || coloured(from)) return end
  const rest = Math.max(0, transition.ending_gap_ms - (opening ?? 0))
  return Math.min(end, from.ending.lastSoundS * 1000 + rest * from.rate + postponeMs)
}

// The server already clamped against its known duration; re-clamp against the
// REAL media duration (never-again #4 applies twice).
export function clampExitMs(fromMs, durationS) {
  const durMs = (durationS || 0) * 1000
  if (!durMs) return fromMs ?? Infinity
  const fallback = durMs - 8000
  return Math.max(Math.min(fromMs ?? fallback, durMs - 1500), durMs / 2, 0)
}

// How much of the length knob actually FITS this pair. Two caps, Mixxx
// style (duration comes from the pair, the knob is only the ceiling):
// - the outgoing track's remaining runway (the blend completes before it dies)
// - on AUTO, the incoming track's first section change: the blend should be
//   over before its vocals/drop enter, not burying them under the old track.
// Coarse on purpose: `lengthS` is the longest ramp of every type. An automatic
// crossfade runs on the room's clock, so each record's window converts at its rate.
export function fitScale({runwayS, introS, lengthS, outRate = 1, inRate = 1}) {
  const caps = []
  if (runwayS != null) caps.push(Math.max(runwayS / outRate - 0.3, 0.4))
  if (introS != null) caps.push(Math.max(introS / inRate, 2))
  return caps.length === 0 ? 1 : Math.min(1, Math.min(...caps) / lengthS)
}

// Seconds from the actual entry to the next marked chorus or evidenced recurrence.
export function introWindowS(track, toMs) {
  if (!Array.isArray(track?.markers)) return null
  const startMs = toMs ?? 0
  const next = track.markers
    .filter(m => isSectionCue(m, track.duration_ms) && m.ms > startMs + 1000)
    .map(m => m.ms)
    .sort((a, b) => a - b)[0]
  return next == null ? null : (next - startMs) / 1000
}

// What is left of a natural ending's rest after the silence recorded at the end of the
// file. The louder channel owns the last sounding sample; a quiet left channel cannot
// hide a right-side note. Reads at most the requested rest.
export function remainingRestMs(pcm, from, requestedMs) {
  if (!pcm || Math.abs(pcm.duration - from.durationS) > TOLERANCE_S) return requestedMs
  const rate = pcm.sampleRate * from.rate
  const count = Math.min(pcm.length, Math.floor(requestedMs * rate / 1000))
  let quiet = count
  for (let ch = 0; ch < pcm.numberOfChannels; ch++) {
    const samples = pcm.getChannelData(ch)
    for (let i = 0; i < quiet; i++) {
      if (Math.abs(samples[samples.length - 1 - i]) > 0.001) {
        quiet = i
        break
      }
    }
  }
  return Math.max(0, requestedMs - Math.floor(quiet * 1000 / rate))
}

// Short padding lies inside the four-second tail already playing. Once the record
// really ended, count only decoded silence the room could have heard since `heardMs` ago.
export function endingRestHeardMs(from, heardMs) {
  if (!(from.rate > 0) || from.effects || otherFile(from)) return 0
  const quietMs = (from.ending.durationS - from.ending.lastSoundS) * 1000 / from.rate
  return Math.max(0, Math.floor(Math.min(quietMs, heardMs)))
}
