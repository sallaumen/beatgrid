// The transport keeps running. Repete plays the first two beats twice and
// restores the original a full bar before the arrival, including any pickup.
import {FX_GROUP} from "./one_click_fx.js"
import {isSectionCue} from "./section_cue.js"

const BAR = 4
const MAX_DRIFT_MS = 15

// The delay reads a fixed half-bar. Check the seam AND the beat inside the
// copy, and reject missing/doubled beats even if the bar happens to divide.
function steadyCopy(grid, from, to) {
  const half = (to - from) / 2
  const beat = grid.beatMs(from)
  for (let i = 0; i < BAR; i++) {
    const at = grid.shift(from, i)
    if (Math.abs(grid.shift(at, 1) - at - beat) > beat * 0.12) return false
    if (i < 2 && Math.abs(grid.shift(from, i + 2) - at - half) > MAX_DRIFT_MS) return false
  }
  return true
}

// Run after the regular draw so declining a loop never rerolls the song.
// Compare only measured, active bars. A marked chorus can be quiet on entry;
// an unmarked arrival needs a distinct rise across the downbeat.
export function remixPickup({chosen, rules, beat, grid, beats, start, end, markers, durationMs, protectedTimes, bandPhrase, repeatEligible}) {
  if (!rules.repeteMax || rules.off.has("repete") || beats.length <= rules.introBeats) return null
  const choruses = markers.filter(m => m.source === "manual" && isSectionCue(m, durationMs))
  const margin = Math.max(2, rules.minGapBeats) * beat
  const amount = rules.amount.repete ?? 1
  let best = null
  for (let from = grid.line(Math.max(start, beats[rules.introBeats]), BAR, "ceil"); from < end;) {
    const fromMs = from, landMs = grid.shift(fromMs, BAR), arrival = grid.shift(landMs, BAR)
    const after = grid.shift(arrival, BAR)
    if (!(fromMs < landMs && landMs < arrival && arrival < after && after <= end)) break
    from = landMs
    const marked = choruses.some(m => Math.abs(m.ms - arrival) <= beat / 8)
    const clearUntil = marked ? arrival - beat : after
    if (protectedTimes.some(([a, b]) => a < clearUntil && b > fromMs - margin)) continue
    const nearby = chosen.filter(m => m.tailMs > fromMs - margin && m.fromMs < after)
    // At most one expendable colour can yield. A vocal, swell or tail owns its place.
    const prior = nearby[0]
    if (nearby.length > 1 || (!prior && chosen.length >= rules.trackLimit)) continue
    if (prior) {
      const sweep = ["phaser", "jato"].includes(prior.kind) && prior.fromMs === fromMs && prior.tailMs <= arrival
      const climb = marked && prior.kind === "subida" && prior.landMs === arrival && prior.fromMs >= fromMs
      if ((!sweep && !climb) || (rules.amount[prior.kind] ?? 1) > amount) continue
    }
    const figure = bandPhrase(fromMs, arrival)
    if (!figure || figure.rising || !steadyCopy(grid, fromMs, landMs)) continue
    const change = marked ? null : bandPhrase(landMs, after)
    const minimum = amount > 1 ? 0.3 : amount < 1 ? 0.5 : 0.36
    if (!marked && !(change?.rising && change.contrast >= minimum)) continue
    const score = marked ? 2 + figure.contrast : change.contrast
    if ((!best || score > best.score) && repeatEligible(fromMs, landMs)) {
      const move = {id: "repete@" + Math.round(landMs), kind: "repete", layer: "banda", group: FX_GROUP.repete,
        fromMs, landMs, tailMs: landMs, protectUntilMs: arrival, sliceBeats: 2, label: null}
      best = {move, prior, marked, score}
    }
  }
  return best
}

// The first bar belongs to the arrival itself. Compare it with the next
// four beats before opening the sides. Never turn an answer into a new call.
export function stereoAnswers({chosen, rules, grid, beat, start, end, protectedTimes, bandPhrase, horizonEligible}) {
  const remaining = rules.horizonteMax - chosen.filter(m => m.kind === "horizonte").length
  const limit = Math.min(2, remaining, rules.trackLimit - chosen.length)
  if (!horizonEligible || limit <= 0 || rules.off.has("horizonte")) return []
  const gap = Math.max(2, rules.minGapBeats) * beat
  const candidates = []
  for (const call of chosen) {
    if (!["reverso", "repete", "phaser", "jato", "dub", "eco", "pingpong"].includes(call.kind)) continue
    const landing = grid.line(call.protectUntilMs ?? call.tailMs, BAR, "ceil")
    const fromMs = grid.shift(landing, BAR), landMs = grid.shift(fromMs, BAR)
    if (landing < start || landMs + gap > end || !(landing < fromMs && fromMs < landMs)) continue
    if (protectedTimes.some(([a, b]) => a < landMs + gap && b > call.tailMs)) continue
    if (chosen.some(m => m !== call && m.fromMs < landMs + gap && m.tailMs > call.tailMs)) continue
    if (fromMs - call.tailMs < gap) continue
    const phrase = bandPhrase(landing, landMs)
    if (!phrase || phrase.rising || !(phrase.widthChange >= 0.04 / rules.amount.horizonte)) continue
    // An ongoing spread is not a second opening.
    const previous = bandPhrase(grid.shift(landing, -BAR), fromMs)
    if (previous?.widthChange >= phrase.widthChange) continue
    candidates.push({fromMs, landMs, width: phrase.widthChange})
  }
  const answers = []
  let probes = 0
  for (const {fromMs, landMs} of candidates.sort((a, b) => b.width - a.width)) {
    if (answers.length >= limit || probes >= 3) break
    if (answers.some(m => Math.abs(fromMs - m.fromMs) < 32 * beat)) continue
    probes++
    if (horizonEligible(fromMs, landMs)) answers.push({id: "horizonte@" + Math.round(landMs), layer: "banda",
      kind: "horizonte", group: FX_GROUP.horizonte, fromMs, landMs, tailMs: landMs, label: null})
  }
  return answers
}

// A quiet second half can take an answer in parallel. Leave the following
// bar to the record, and never displace an existing throw, pickup or sweep.
export function repeatAnswer({chosen, rules, beat, grid, start, end, protectedTimes, bandPhrase, answerEligible}) {
  if (!answerEligible || !rules.repeteMax || rules.off.has("repete") || chosen.length >= rules.trackLimit ||
    chosen.some(m => m.kind === "repete")) return null
  const margin = Math.max(2, rules.minGapBeats) * beat
  const minimum = rules.amount.repete > 1 ? 0.15 : rules.amount.repete < 1 ? 0.32 : 0.22
  const candidates = []
  for (let at = grid.line(start, BAR, "ceil"); at < end;) {
    const fromMs = at, landMs = grid.shift(at, BAR), after = grid.shift(landMs, BAR)
    if (!(fromMs < landMs && landMs < after && after <= end)) break
    at = landMs
    if (protectedTimes.some(([a, b]) => a < after && b > fromMs - margin)) continue
    if (chosen.some(m => m.fromMs < after && (m.protectUntilMs ?? m.tailMs) > fromMs - margin)) continue
    const phrase = bandPhrase(fromMs, landMs)
    if (!phrase?.easing || phrase.contrast < minimum || !steadyCopy(grid, fromMs, landMs)) continue
    candidates.push({fromMs, landMs, after, score: phrase.contrast})
  }
  for (const {fromMs, landMs, after} of candidates.sort((a, b) => b.score - a.score).slice(0, 3)) {
    if (answerEligible(fromMs, landMs)) return {id: "repete@" + Math.round(landMs), kind: "repete",
      layer: "banda", group: FX_GROUP.repete, fromMs, landMs, tailMs: landMs, protectUntilMs: after,
      sliceBeats: 2, answer: true, label: null}
  }
  return null
}
