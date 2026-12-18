// Plan each load once. Parallel vocal returns answer in measured rests. Band
// gestures stay outside sung spans unless one measured repeated motif is deliberately coloured.
// The same recording, settings and seed produce the same score on both displays
// and in the pilot. A hand on a pad is independent of this arrangement.
import {remixPickup, repeatAnswer, stereoAnswers} from "./fx_remix.js"
import {beatGrid} from "./beat_grid.js"
import {trackCaps, tunedRules} from "./fx_settings.js"
import {DEFAULT_AUTO_LEVEL, audibleStart, autoEligible, located, throwArmWindow} from "./fx_visuals.js"
import {lineSpans} from "./lyrics_lane.js"
import {BED_BEATS, FX_GROUP, FX_NAMES, REVERSO_BEATS, REVERSO_TAKE_BEATS, isSupportFx, measuredThrowStart, planFor, recommendedBeats, repeatedMotif, radioMotifFits, sizeSpot, voiceReturnWindow} from "./one_click_fx.js"
import {isSectionCue} from "./section_cue.js"

export const LAYER = Object.freeze({eco: "voz", salao: "voz", pingpong: "voz", dub: "voz", plateia: "voz",
  subida: "banda", radio: "banda", jato: "banda", varredura: "banda", repete: "banda",
  queda: "banda", reverso: "voz", phaser: "banda", tremolo: "banda", horizonte: "banda", acento: "banda", calor: "banda", suspensao: "banda", foco: "banda", oitava: "banda"})
export const NAMES = FX_NAMES

const ROOM_MIN_GAP_MS = 1_500 // shared with one_click_fx.js (ROOM.minGapMs): the rest Salão needs
const RADIO_BEATS = 8 // the radio's run into the first voice
const BREAK_BEATS = 8 // the voice away this long: the band plays alone
const VERSE_ROOM_BEATS = 48 // twelve bars at most for one sustained Salão, unless the DJ asks for more
const PHRASE_BEATS = 8 // the grid the beds start on
const BAR_BEATS = 4 // the count a dancer keeps: Repete starts on it and ends on its "one"
const ARM_BEATS = 2 // a move is armed at least this far ahead (fx_booth.js): its group is free by then
const LAYERED_WORTH = 2 // a move that sounds together with another lane counts double where layering is allowed
const END_CLEAR_BEATS = 8 // no bed in the record's last bars: the breather and the next record have them
// What each kind of moment is worth when the budget chooses, in beats of rest (a throw
// is worth the rest it rings into, up to a phrase).
const WORTH = Object.freeze({hook: 8, rest: 8, jet: 7, returnClimb: 6, drop: 6, swell: 6, markedClimb: 5, roll: 5, radio: 4, refrainClimb: 3})
// The beds that may take a whole passage the band plays alone.
const PASSAGE_BEDS = Object.freeze(["jato", "phaser"])

// shared with one_click_fx.js (lineKey): two lines are the same when their words are
const key = label => (label || "").toLowerCase().replace(/[^\p{L}\p{N} ]/gu, "").trim()

// The seed's dice: a small generator, the same numbers for the same seed.
function dice(seed) {
  let state = (seed >>> 0) || 0x9e3779b9
  return () => {
    state = (state + 0x6d2b79f5) >>> 0
    let t = Math.imul(state ^ (state >>> 15), 1 | state)
    t ^= t + Math.imul(t ^ (t >>> 7), 61 | t)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

// What Whisper writes over a passage with no singing: a label in brackets, a stray
// syllable, or one of its stock sign-offs. Not lyrics: never a refrão, never a section.
const STOCK_LINE = /^(?:m[uú]sica|instrumental|aplausos|am[eé]m|(?:a )?cidade no brasil)$/
const SIGN_OFF = /^(?:muito )?obrigad[oa](?:$| por assistir\b)|^tchau(?: tchau)*$/
const SUBTITLE_CREDIT = /\bamara ?org\b|^(?:legendas? (?:por|pela|pelo)|transcri[cç][aã]o e legendas?)\b/
const CHANNEL_PROMPT = /^(?:se inscrevam?|inscrevam?se)(?:$| (?:no|neste|nesse) (?:meu |nosso )?canal\b)/
export function filler(label) {
  const words = key(label)
  return words.length < 3 || /^\s*[[(♪*]/.test(label) ||
    STOCK_LINE.test(words) || SIGN_OFF.test(words) || SUBTITLE_CREDIT.test(words) || CHANNEL_PROMPT.test(words)
}

// Where the song turns, read from its lyrics: each sung line that opens a section.
//   afterBreak  the voice returns after the band played alone (BREAK_BEATS or more)
//   left        the line sung before it
//   refrain     the line opens a run of lines the song already sang: the floor knows it
//   repeats     how many times the song sings this line
export function sections(spans, beat) {
  const sung = spans.filter(span => !filler(span.line.label))
  const counts = new Map()
  for (const span of sung) counts.set(key(span.line.label), (counts.get(key(span.line.label)) || 0) + 1)
  const heard = new Set(), found = []
  let previous = null, inKnownRun = false
  for (const span of sung) {
    const words = key(span.line.label), known = heard.has(words)
    // The hole in the lyrics, not the voice step's gap_ms: over a sanfona solo that one
    // reads the lead as a voice coming back within a beat.
    const afterBreak = previous?.stopMs != null && span.fromMs - previous.stopMs >= BREAK_BEATS * beat
    const refrain = known && (!inKnownRun || afterBreak)
    if (afterBreak || refrain) found.push({span, left: previous, afterBreak, refrain, repeats: counts.get(words)})
    heard.add(words)
    inKnownRun = known
    previous = span
  }
  return found
}

// Short interjections such as "ô" can be audible without being good lyric anchors.
const vocalEvidence = ({line}) => !filler(line.label) || /^\p{L}{1,2}$/u.test(line.label?.trim())

// A cue marks an entry, not an end. Reserve at least a musical phrase at both
// occurrences. Consecutive repeated lines protect the space between hook lines too.
function vocalAndChorusWindows(spans, markers, durationMs, beat) {
  const vocals = spans.filter(vocalEvidence)
  const counts = new Map()
  for (const {line} of vocals) counts.set(key(line.label), (counts.get(key(line.label)) ?? 0) + 1)
  const windows = vocals.map((span, i) => {
    const end = Math.max(span.stopMs ?? span.toMs, span.endMs ?? 0)
    const next = vocals[i + 1]
    const hook = counts.get(key(span.line.label)) > 1
    const connected = hook && next && counts.get(key(next.line.label)) > 1 && next.fromMs - end <= 4 * beat
    return [span.fromMs, connected ? Math.max(end, next.fromMs) : end, hook]
  })
  for (const cue of markers.filter(marker => isSectionCue(marker, durationMs))) {
    for (const at of [cue.ms, cue.repeat_ms].filter(Number.isFinite)) windows.push([at, at + 16 * beat, true])
  }
  return windows
}

const durationText = ms => `${(ms / 1000).toFixed(2).replace(".", ",")} s`

function decision(moment, status, reason, alternatives = []) {
  return {id: moment.id, fromMs: moment.fromMs, atMs: moment.landMs, toMs: moment.tailMs ?? moment.landMs,
    kind: moment.kind ?? null, status, reason, alternatives}
}

// A verse needs evidence on both sides: located, distinct sung lines followed
// by a hook or an instrumental break. An uninterrupted transcript alone gives
// no indication where the arrangement should change.
function verseRooms(spans, windows, rules, beat, grid, decisions) {
  if (!rules.verseRoom || rules.off?.has("salao")) return []
  const hooks = windows.filter(([, , hook]) => hook)
  const touchesHook = (start, end) => hooks.some(([a, b]) => a < end && b > start)
  const rooms = []
  let first = null, endMs = null, lines = 0, complete = true
  const finish = () => {
    if (complete && lines >= 2 && first.fromMs >= rules.introBeats * beat &&
        endMs >= grid.shift(first.fromMs, 8)) {
      const fromMs = first.fromMs
      // The return is muted at the boundary. Let the convolver empty before
      // another Salão opens that same bus, even if the next phrase is close.
      const decayMs = planFor({kind: "salao", startMs: fromMs, endMs}, {bpm: 60000 / beat, grid}).tailEndMs
      rooms.push({id: `verso@${first.index}`, verse: true, fromMs, landMs: fromMs, line: first.line, label: first.line.label,
        reason: `O Salão acompanha ${lines} linhas com fim de voz medido. O retorno fecha no fim do verso, antes da mudança de seção.`,
        worth: WORTH.rest * 2, options: [{...option("salao", endMs, fromMs), decayMs}]})
    }
    first = null
    endMs = null
    lines = 0
    complete = true
  }
  for (const span of spans) {
    const end = Math.max(span.voiceEndMs ?? 0, span.endMs ?? 0)
    if (endMs != null && (span.fromMs >= grid.shift(endMs, BREAK_BEATS) || touchesHook(endMs, span.fromMs))) finish()
    if (touchesHook(span.fromMs, Math.max(end, span.toMs))) {
      finish()
      continue
    }
    if (span.voiceEndMs == null || filler(span.line.label)) {
      complete = false
      endMs = end > span.fromMs ? Math.max(endMs ?? 0, end) : null
      continue
    }
    first ??= span
    endMs = Math.max(end, endMs ?? 0)
    lines++
  }
  // Decline the whole stanza before checking which lines can take a soft
  // answer. A room that will never open must not veto the shorter gestures.
  if (amountOf(rules, "salao") > 1) return rooms
  return rooms.filter(room => {
    const [option] = room.options
    if (option.tailMs <= grid.shift(room.fromMs, VERSE_ROOM_BEATS)) return true
    decisions?.push(decision({...room, ...option}, "rejected",
      `A estrofe passa de ${VERSE_ROOM_BEATS} tempos. O Salão fica só para os respiros deste trecho.`))
    return false
  })
}

// Both the pilot and a queued profile change count from the same musical sections.
export function roteiroGrid({lines = [], bpm, durationMs = Infinity, gridPhaseMs = 0, beats = null}) {
  const beat = 60_000 / bpm
  const spans = lineSpans(lines, durationMs)
  const turns = sections(spans, beat)
  const sung = spans.filter(span => !filler(span.line.label))
  const sectionsMs = sung.length ? [sung[0].fromMs, ...turns.map(turn => turn.span.fromMs)] : []
  const grid = beatGrid({beats, bpm, phaseMs: gridPhaseMs, sectionsMs})
  return {spans, turns, sung, grid}
}

// Events: {id, layer, kind, fromMs, landMs, tailMs, label, line?, lush?}, sorted by where
// they land. fromMs is where the move starts sounding (a climb, a bed), landMs the hit,
// tailMs where its sound is over (the engine's own plan for it). The id names the moment,
// not the effect: a throw is `voz@<line>` whatever effect it got, so taking it out of the
// pauta survives a change of level or of seed.
//   seed         picks among equals: which throw on which line, which bed, how long
//   gridPhaseMs  the initial bar phase; sung sections restart the longer phrase counts
//   beats        the beats the analyzer tracked on the record: bars and phrases follow the band
//                through its drift (beat_grid.js); without them a steady grid from bpm
//   settings     the DJ's tuning (fx_settings.js): its level and deviations plan, `level` is ignored
export function planRoteiro({lines = [], markers = [], bpm, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL, seed = 0,
  gridPhaseMs = 0, beats = null, settings = null, decisions = null, protectedWindows = null, versePlayed = false,
  transcribed = false, bandPhrase = null, repeatEligible = null, answerEligible = null, horizonEligible = null, accentEligible = null, calorEligible = null, suspensionEligible = null, focoEligible = null, octaveEligible = null}) {
  if (!(bpm > 0)) {
    // An unmeasured deck cannot schedule moves, but its timed voice still
    // counts on an open fader. Do not infer any beat-sized extensions.
    if (protectedWindows) protectedWindows.push(...vocalAndChorusWindows(lineSpans(lines, durationMs), [], durationMs, 0))
    return []
  }
  const preset = tunedRules(settings ?? {level})
  const beat = 60_000 / bpm, roll = dice(seed)
  // Vary the arrangement, never the density the DJ selected.
  const rules = {...preset, budget: preset.useReserve ? preset.trackLimit : preset.budget}
  const {spans, turns, sung, grid} = roteiroGrid({lines, bpm, durationMs, gridPhaseMs, beats})
  const protectedSpans = vocalAndChorusWindows(spans, markers, durationMs, beat)
  if (protectedWindows) protectedWindows.push(...protectedSpans)
  const clear = (from, to) => sung.length > 0 && !protectedSpans.some(([a, b]) => from < b && to > a)
  // Spend a sustained room per load, even when editing the intro removes
  // the old verse from this plan. Short replies still get their turn.
  const verses = versePlayed && amountOf(rules, "salao") <= 1 ? [] :
    verseRooms(spans, protectedSpans, rules, beat, grid, decisions)
  const moments = [...verses,
    ...voiceMoments(spans, turns, bpm, rules, durationMs, grid, protectedSpans, roll, decisions, verses),
    ...bandMoments(sung, turns, markers, beat, rules, durationMs, grid, beats, roll, spans.filter(vocalEvidence), horizonEligible, calorEligible, suspensionEligible, focoEligible, octaveEligible)]
  for (const moment of moments) {
    moment.options = moment.options.filter(opt => {
      // An early stereo opening must not mask the tail of a vocal reply.
      // Keep the later solo choices on their own tracked starts.
      if (rules.psychedelicHigh && moment.solo && opt.kind === "horizonte" &&
          moments.some(m => m.options.some(o => o.rest && o.rest.fromMs < opt.tailMs && o.tailMs > opt.fromMs))) {
        if (decisions) {
          moment.refused ??= []
          moment.refused.push({kind: opt.kind, reason: "A abertura em estéreo começaria durante uma resposta vocal."})
        }
        return false
      }
      if (moment.verse || (moment.radioMotif && opt.kind === "radio") || opt.rest || clear(opt.fromMs ?? moment.fromMs, opt.tailMs)) return true
      if (decisions) {
        const chorus = protectedSpans.some(([a, b, hook]) => hook && a < opt.tailMs && b > (opt.fromMs ?? moment.fromMs))
        const reason = !sung.length ? "Sem frases transcritas para confirmar que a banda toca sozinha." :
          chorus ? "O efeito alcançaria um trecho protegido de refrão." : "O efeito alcançaria uma linha cantada."
        moment.refused ??= []
        moment.refused.push({kind: opt.kind, reason})
      }
      return false
    })
  }
  // A DJ favouring a fill-only effect must still get a chance to hear it.
  if (rules.soloReply && rules.beds.some(kind => !PASSAGE_BEDS.includes(kind) && amountOf(rules, kind) > 1)) {
    const reserve = Math.min(rules.fillMax, Math.floor(rules.trackLimit / 4))
    rules.budget = Math.min(rules.budget, rules.trackLimit - reserve)
  }
  const chosen = choose(moments, rules, beat, durationMs, decisions)
  if (rules.soloReply) varyReplies(chosen, rules, beat, decisions)
  const beforeFill = chosen.length
  if (rules.fillMax && sung.length > 1) {
    // Untranscribed intros/outros are unknown. Place filler only between two sung entries.
    const first = sung[0].fromMs, last = sung.at(-1).fromMs
    const betweenLines = (from, to) => from >= first && to <= last && clear(from, to)
    const trackedGap = (from, to) => grid.tracked && from >= beats[0] && to <= beats.at(-1) && betweenLines(from, to)
    fill(chosen, rules, beat, durationMs, grid, roll, betweenLines, trackedGap)
  }
  let fillEnd = chosen.length
  if (transcribed && bandPhrase && grid.tracked && rules.fillMax && Number.isFinite(durationMs)) {
    // At capacity, an inter-line fill may otherwise take the last slot
    // before the measured intro gets a turn. Never displace a primary move.
    const introEnd = Math.min(sung[0]?.fromMs ?? Infinity, (rules.introBeats + 32) * beat)
    const trade = fillEnd === rules.trackLimit && fillEnd > beforeFill && !chosen.some(m => m.fromMs < introEnd)
    const trial = trade ? chosen.slice(0, -1) : chosen
    measuredPhrases({chosen: trial, rules, beat, grid, beats, durationMs, markers, protectedSpans,
      bandPhrase, horizonEligible, roll, decisions, untilMs: trade ? introEnd : Infinity})
    if (trade && trial.length === fillEnd) {
      fillEnd -= 1
      chosen[fillEnd] = trial.at(-1)
    }
  }
  if (decisions) for (const move of chosen.slice(beforeFill, fillEnd)) {
    decisions.push(decision(move, "planned", "A banda tem uma frase livre entre duas entradas cantadas. O efeito entra na grade depois do intervalo previsto pelo Auto."))
  }
  if (rules.psyRemix && transcribed && bandPhrase && grid.tracked && Number.isFinite(durationMs)) {
    const limits = measuredLimits({rules, beat, beats, durationMs, markers, protectedSpans})
    const pickup = repeatEligible && remixPickup({chosen, rules, beat, grid, beats, markers, durationMs, bandPhrase, repeatEligible, ...limits})
    if (pickup) {
      const {move, prior, marked} = pickup
      if (prior) {
        chosen.splice(chosen.indexOf(prior), 1)
        const row = decisions?.find(d => d.status === "planned" && d.id === prior.id)
        if (row) Object.assign(row, {status: "rejected", reason: "O Repete prepara a entrada neste compasso."})
      }
      chosen.push(move)
      if (decisions) decisions.push(decision(move, "planned", marked
        ? "Dois tempos tocam duas vezes. O último compasso volta inteiro antes do refrão marcado."
        : "A banda ganha força. O Repete dobra dois tempos e libera o compasso anterior à entrada."))
    }
    for (const answer of stereoAnswers({chosen, rules, grid, beat, bandPhrase, horizonEligible, ...limits})) {
      if (!fits(answer, chosen, rules, beat)) continue
      chosen.push(answer)
      if (decisions) decisions.push(decision(answer, "planned",
        "Depois de um compasso livre, o Horizonte acompanha a abertura do estéreo por quatro tempos."))
    }
    const reply = repeatAnswer({chosen, rules, beat, grid, bandPhrase, answerEligible, ...limits})
    if (reply && fits(reply, chosen, rules, beat)) {
      chosen.push(reply)
      if (decisions) decisions.push(decision(reply, "planned",
        "A frase perde força. O Repete responde com dois tempos filtrados sobre a banda e deixa o compasso seguinte livre."))
    }
  }
  const touches = supportPass(sung, chosen, rules, grid, durationMs, clear, accentEligible, seed)
  if (decisions) for (const move of touches) decisions.push(decision(move, "planned",
    "Toque de apoio: realça ataques do próprio instrumental sem consumir a cota de lances principais."))
  return [...chosen, ...touches].sort((a, b) => a.landMs - b.landMs || a.fromMs - b.fromMs)
    .map(({worth: _worth, options: _options, solo: _solo, reason: _reason, refused: _refused, ...move}) => move)
}

function measuredLimits({rules, beat, beats, durationMs, markers, protectedSpans, untilMs = Infinity}) {
  const protectedTimes = [...protectedSpans]
  // A ringing tail after the last tracked beat is not another phrase.
  let end = Math.min(durationMs - END_CLEAR_BEATS * beat, beats.at(-1 - END_CLEAR_BEATS) ?? 0, untilMs)
  for (const marker of markers) {
    if (marker.type === "outro" && marker.ms > 0) end = Math.min(end, marker.ms)
    if (marker.type === "vocal") protectedTimes.push([marker.ms, marker.ms + 16 * beat])
  }
  const start = Math.max(beats[0], rules.introBeats * beat)
  return {protectedTimes, start, end}
}

// A completed transcription can contain zero words. Leave the existing
// voice and solo choices intact, then look for two-bar changes in the gaps.
// Never infer permission from an absent transcript or an extrapolated beat.
function measuredPhrases({chosen, rules, beat, grid, beats, durationMs, markers, protectedSpans,
  bandPhrase, horizonEligible, roll, decisions, untilMs}) {
  const palette = rules.beds.filter(kind => PASSAGE_BEDS.includes(kind))
  // The measured stereo and pickup paths are independent of filter pedals.
  const independent = rules.psychedelicHigh && (rules.reversoMax || (rules.horizonteMax && horizonEligible))
  if ((!palette.length && !independent) || chosen.length >= rules.trackLimit) return
  const {protectedTimes, start, end} = measuredLimits({rules, beat, beats, durationMs, markers, protectedSpans, untilMs})
  const space = rules.fillBeats * beat / 2
  const candidates = []
  const occupied = chosen.slice()
  const distance = (a, b) => occupied.reduce((gap, m) =>
    Math.min(gap, Math.max(m.fromMs - b, a - m.tailMs)), Infinity)
  const margin = Math.max(ARM_BEATS, rules.minGapBeats) * beat
  const available = (from, to, gap) => distance(from, to) >= gap &&
    !protectedTimes.some(([a, b]) => a < to + margin && b > from - margin)
  const arrivalAt = from => {
    const previous = grid.shift(from, -BAR_BEATS)
    const change = previous >= beats[0] && bandPhrase(previous, grid.shift(from, BAR_BEATS))
    return change?.rising && change.contrast >= 0.3 ? change : null
  }
  for (let at = grid.line(start, PHRASE_BEATS, "ceil"); at < end;) {
    const until = grid.shift(at, PHRASE_BEATS)
    if (!(until > at && until <= end)) break
    const from = at
    at = until
    if (!available(from, until, space)) continue
    const phrase = bandPhrase(from, until)
    if (!phrase) continue
    const candidate = {fromMs: from, tailMs: until, ...phrase, variety: roll()}
    // A marked step up across the downbeat is an arrival, not a bed.
    // Leave the landing dry even if the pickup is disabled or unsafe.
    if (rules.psychedelicHigh) {
      const change = arrivalAt(from)
      if (change) {
        const pickup = grid.shift(from, -REVERSO_BEATS)
        if (pickup < start || distance(pickup, until) < space ||
          protectedTimes.some(([a, b]) => a < from && b > pickup - margin)) continue
        candidate.contrast = Math.max(phrase.contrast, change.contrast)
        candidate.arrival = from
        candidate.fromMs = pickup
      }
    }
    candidates.push(candidate)
  }
  // Give an opening a chance, then prefer the clearest changes in the
  // longest remaining stretches. Keep the last bars dry for the mix.
  const selected = []
  while (occupied.length < rules.trackLimit) {
    const opening = !occupied.some(m => m.fromMs < start + 32 * beat)
    let best = null, score = 0
    for (const candidate of candidates) {
      const {fromMs, tailMs, contrast, variety} = candidate
      const gap = distance(fromMs, tailMs)
      if (gap < space) continue
      const early = opening && fromMs < start + 32 * beat
      const value = (early ? 2 : 0) + (0.5 + contrast + 0.15 * variety) * Math.min(1, gap / (3 * space))
      if (value > score) { best = candidate; score = value }
    }
    if (!best) break
    selected.push(best)
    occupied.push(best)
    candidates.splice(candidates.indexOf(best), 1)
  }
  colourPhrases(selected, chosen, rules, beat, grid, palette, horizonEligible, decisions)
  if (rules.psychedelicHigh && occupied.length < rules.trackLimit) {
    const accents = [], replies = []
    // Keep the chosen phrases (including both dry bars of an arrival). Use
    // one bar before a distinct change in the remaining space. A constant
    // sequence of equally strong windows is not a series of new accents.
    for (let at = grid.line(start, BAR_BEATS, "ceil"); occupied.length < rules.trackLimit;) {
      const fromMs = at, tailMs = grid.shift(fromMs, BAR_BEATS)
      const until = grid.shift(tailMs, BAR_BEATS)
      if (!(tailMs > fromMs && until > tailMs && until <= end)) break
      at = tailMs
      if (!available(fromMs, tailMs, margin)) continue
      const phrase = bandPhrase(fromMs, until)
      if (!phrase) continue
      const previous = grid.shift(fromMs, -BAR_BEATS)
      const prior = previous >= beats[0] && bandPhrase(previous, tailMs)
      if (prior?.rising && prior.contrast >= 0.3) continue
      if (prior && prior.contrast >= phrase.contrast) {
        // A smaller change usually belongs to the same phrase. On Alta a
        // reversal of brightness can answer it in the next free bar.
        if (rules.psyRemix && !phrase.rising && phrase.contrast >= 0.2 && prior.bright !== phrase.bright) {
          const kind = phrase.bright ? "jato" : "phaser"
          if (palette.includes(kind) && amountOf(rules, kind) >= 1) {
            replies.push({id: kind + "@" + Math.round(tailMs), layer: "banda", group: FX_GROUP[kind],
              kind, fromMs, landMs: tailMs, tailMs, label: null})
          }
        }
        continue
      }
      const next = grid.shift(until, BAR_BEATS)
      if (next <= end && bandPhrase(tailMs, next)?.contrast > phrase.contrast) continue
      const accent = {fromMs, tailMs, ...phrase}
      accents.push(accent)
      occupied.push(accent)
    }
    colourPhrases(accents, chosen, rules, beat, grid, palette, horizonEligible, decisions)

    // Prefer underrepresented thirds. Keep both the primary choices and
    // their dry landings, and never put the same colour on adjacent turns.
    const third = m => Math.floor(3 * m.fromMs / durationMs)
    for (let n = 0; n < 4 && replies.length && occupied.length < rules.trackLimit; n++) {
      const around = chosen.slice().sort((a, b) => a.fromMs - b.fromMs)
      const counts = [0, 0, 0]
      for (const m of chosen) counts[third(m)]++
      replies.sort((a, b) => counts[third(a)] - counts[third(b)])
      const move = replies.find(m => available(m.fromMs, m.tailMs, margin) &&
        around.findLast(c => c.fromMs < m.fromMs)?.kind !== m.kind &&
        around.find(c => c.fromMs > m.fromMs)?.kind !== m.kind && fits(m, chosen, rules, beat))
      if (!move) break
      occupied.push(move)
      chosen.push(move)
      if (decisions) decisions.push(decision(move, "planned",
        "O brilho muda de direção. A banda responde por um compasso antes de voltar à gravação."))
    }

    // A faster opening can finish the requested number of tracked beats
    // before the mean BPM permits a phrase. Recover it last so it never
    // changes the draw or displaces a later gesture, including a dry arrival.
    const ready = beats[rules.introBeats]
    if (ready == null || ready >= start || occupied.length >= rules.trackLimit) return
    const fromMs = grid.line(ready, PHRASE_BEATS, "ceil")
    const tailMs = grid.shift(fromMs, PHRASE_BEATS)
    if (fromMs >= start || tailMs <= fromMs || tailMs > end || !available(fromMs, tailMs, space)) return
    const phrase = bandPhrase(fromMs, tailMs)
    if (!phrase || arrivalAt(fromMs)) return
    colourPhrases([{fromMs, tailMs, ...phrase}], chosen, rules, beat, grid, palette, horizonEligible, decisions)
  }
}

function colourPhrases(selected, chosen, rules, beat, grid, palette, horizonEligible, decisions) {
  // Probe the strongest opening and at most two extra changes on Muito. Checking peak
  // margin requires reading every sample and should not run for every bar.
  const wide = selected.filter(m => !m.arrival && m.widthChange > 0.08).sort((a, b) => b.widthChange - a.widthChange)[0]
  const favourWidth = rules.psychedelicHigh && amountOf(rules, "horizonte") > 1
  let probes = favourWidth ? 3 : 1
  let free = horizonEligible ? rules.horizonteMax - chosen.filter(m => m.kind === "horizonte").length : 0
  for (const phrase of selected.sort((a, b) => a.fromMs - b.fromMs)) {
    const {fromMs, bright} = phrase
    if (phrase.arrival) {
      if (chosen.filter(m => m.kind === "reverso").length >= rules.reversoMax) continue
      const move = {id: "reverso@" + Math.round(phrase.arrival), layer: "banda", group: FX_GROUP.reverso,
        kind: "reverso", fromMs, landMs: phrase.arrival, tailMs: phrase.arrival, label: null}
      if (!fits(move, chosen, rules, beat)) continue
      chosen.push(move)
      if (decisions) decisions.push(decision(move, "planned",
        "A banda ganha força. O Reverso prepara a entrada e termina no primeiro tempo, deixando a frase livre."))
      continue
    }
    const preferred = bright ? "jato" : "phaser"
    const weight = k => amountOf(rules, k) * (k === preferred ? 2 : 1) /
      (1 + chosen.filter(m => m.kind === k).length)
    const order = palette.slice().sort((a, b) => weight(b) - weight(a))
    const recent = chosen.filter(m => m.fromMs < fromMs).sort((a, b) => b.fromMs - a.fromMs)
    // Lead with the profile's Phaser and avoid back-to-back jets. A DJ's
    // explicit preference still wins over this tie-break.
    const gentle = rules.psychedelicHigh && amountOf(rules, "jato") === amountOf(rules, "phaser") &&
      (!recent.length || ["jato", "horizonte"].includes(recent[0].kind))
    const different = k => gentle ? k !== "jato" : recent[0]?.kind !== k || recent[1]?.kind !== k
    let kind = order.find(different) ?? order[0]
    // Without a large opening, try one contracting stereo passage in place
    // of a jet. A mono record or insufficient headroom keeps the original.
    const narrowing = !wide && rules.psychedelicHigh && kind === "jato" && phrase.widthChange < -0.05 &&
      phrase.contrast >= 0.2 && amountOf(rules, "horizonte") >= amountOf(rules, "jato")
    // On Muito prefer a measured change over repeating a jet. Reserve a
    // slot and a probe for the strongest opening if it is still ahead.
    const reserve = wide && fromMs < wide.fromMs ? 1 : 0
    const repeat = favourWidth && kind === "jato" && free > reserve && probes > reserve &&
      recent[0]?.kind !== "horizonte" && recent.filter(m => m.kind === "jato").length >= 2 &&
      (phrase.widthChange > 0.08 || (Math.abs(phrase.widthChange) >= 0.04 && phrase.contrast >= 0.2))
    if (free > 0 && probes > 0 && (phrase === wide || narrowing || repeat)) {
      probes--
      if (horizonEligible(fromMs, phrase.tailMs)) kind = "horizonte"
    }
    if (!kind) continue
    // Free the brighter second bar unless the band is already easing off.
    const tailMs = rules.psychedelicHigh && kind === "jato" && bright && !phrase.easing ? grid.shift(fromMs, BAR_BEATS) : phrase.tailMs
    const move = {id: kind + "@" + Math.round(tailMs), layer: "banda", group: FX_GROUP[kind], kind,
      fromMs, landMs: tailMs, tailMs, label: null}
    if (!fits(move, chosen, rules, beat)) continue
    chosen.push(move)
    if (kind === "horizonte") free--
    if (decisions) decisions.push(decision(move, "planned", kind === "horizonte"
      ? "A largura do estéreo muda e há margem de pico para ampliar essa passagem."
      : "A banda muda de intensidade ou brilho entre dois compassos. A frase tem batidas medidas e fica longe da voz marcada."))
  }
}

// A separate pass: its presence never changes the main candidates, dice or budget.
function supportPass(sung, chosen, rules, grid, durationMs, clear, eligible, seed) {
  if (!eligible || !rules.acentoMax || rules.off?.has("acento")) return []
  // The highest weight (1.6) tries every opening. Draw once per landing so a
  // late waveform or a refused touch cannot reshuffle the following gaps.
  const chance = amountOf(rules, "acento") * 5 / 8
  const touches = [], beat = grid.beatMs(sung[0]?.fromMs ?? 0)
  for (let i = 1; i < sung.length && touches.length < rules.acentoMax; i++) {
    const left = sung[i - 1].stopMs, back = sung[i].fromMs
    if (left == null || back - left < BREAK_BEATS * beat) continue
    const end = grid.line(back - beat, BAR_BEATS, "floor"), from = grid.shift(end, -BAR_BEATS)
    if (from < Math.max(left + beat, rules.introBeats * beat) || end > durationMs - END_CLEAR_BEATS * beat || !clear(from, end)) continue
    if (dice(seed ^ Math.round(end))() >= chance) continue
    const active = chosen.filter(move => move.fromMs < end && move.tailMs > from)
    if (active.some(move => move.kind !== "horizonte") || active.length >= rules.atOnce || !eligible(from, end)) continue
    touches.push({id: `acento@${Math.round(end)}`, kind: "acento", layer: LAYER.acento, group: FX_GROUP.acento,
      support: true, fromMs: from, landMs: end, tailMs: end, label: null})
  }
  return touches
}

// A moment may take one of several effects (a throw: the level's throws, in an order the
// seed rotates); each option carries its own tail. A band option that stands in for another
// effect carries its own id too (kind@landing) and, when it sounds elsewhere, its own stretch.
function option(kind, tailMs, fromMs = null) {
  return {kind, layer: LAYER[kind], group: FX_GROUP[kind], tailMs, ...(fromMs == null ? {} : {fromMs})}
}

// How much of an effect the DJ asked for (fx_settings.js tunedRules): 1 unless tuned.
const amountOf = (rules, kind) => rules.amount?.[kind] ?? 1

// The throws a run of line ends takes turns with. One asked for a lot holds more places on the
// wheel than one asked for a little (3, 2 or 1); untuned, the wheel is the level's own list.
function throwWheel(rules) {
  if (rules.alternate.every(kind => amountOf(rules, kind) === 1)) return rules.alternate
  const places = rules.alternate.map(kind => Math.round(amountOf(rules, kind) * 2))
  return Array.from({length: Math.max(0, ...places)}, (_, lap) => rules.alternate.filter((_, i) => places[i] > lap)).flat()
}

// findSpot uses the tempo at the needle. That median changes only when
// the nearest tracked beat changes, so inspect each beat plus both edges.
function fitsArmWindow(grid, startMs, beat, gapMs) {
  const {from, to} = throwArmWindow(startMs, beat)
  if (grid.beatMs(from) > gapMs || grid.beatMs(to) > gapMs) return false
  for (let at = grid.line(from, 1, "ceil"); at < to;) {
    const next = grid.shift(at, 1)
    if (grid.beatMs(at) > gapMs || !(next > at)) return false
    at = next
  }
  return true
}

// Every line end a throw may ring into, and every refrão the floor may sing.
function voiceMoments(spans, turns, bpm, rules, durationMs, grid, protectedSpans, roll, decisions, verses) {
  const beat = 60_000 / bpm, introMs = rules.introBeats * beat
  const lastSung = spans.findLastIndex(located)
  const intoBreak = new Set(turns.filter(turn => turn.afterBreak).map(turn => turn.left.index))
  const wheel = throwWheel(rules), turn = Math.floor(roll() * wheel.length)
  const roomAmount = amountOf(rules, "salao")
  const moments = []
  for (const span of spans) {
    // The engine's own floor: a repeat needs a beat of rest whatever the level asks.
    const reject = reason => decisions?.push(decision({id: `voz@${span.index}`, fromMs: span.fromMs,
      landMs: span.voiceEndMs ?? span.fromMs,
      tailMs: Math.min(durationMs, (span.voiceEndMs ?? span.toMs) + (span.gapMs ?? 0), spans[span.index + 1]?.fromMs ?? Infinity)}, "rejected", reason))
    const localRest = rules.classicLow && rules.minGapBeats === 1 && grid.tracked && located(span)
    const restBeat = localRest ? grid.beatMs(span.voiceEndMs) : beat
    if (!autoEligible(span, beat, rules, restBeat) || span.gapMs < restBeat || filler(span.line.label)) {
      if (decisions) {
        if (!located(span)) reject("O fim da voz ou o respiro desta linha ainda não tem medição.")
        else if (filler(span.line.label)) reject("Esta marcação não fornece palavras suficientes para uma resposta vocal.")
        else if (span.voiceEndMs < introMs) reject("A frase termina dentro da introdução reservada pelo Auto.")
        else reject(`A pausa medida tem ${durationText(span.gapMs)}. A resposta precisa de pelo menos ${durationText(Math.max(restBeat, rules.minGapBeats * restBeat))}.`)
      }
      continue
    }
    // The voice leaves the band alone before a break and at the end: the throw worth most,
    // and the room's when the rest holds it.
    const leaves = span.index === lastSung || intoBreak.has(span.index)
    const fromMs = measuredThrowStart(span.fromMs, span.voiceEndMs, beat, grid), landMs = span.voiceEndMs
    // Consecutive lines start the rotation one further on: the throws take turns.
    // Baixa opens with Eco and saves a single stereo reply for a later
    // measured pause. Skipped lines must not consume the rotation.
    let offset = span.index + turn
    if (rules.classicLow) {
      const wait = Math.round(amountOf(rules, "eco") / amountOf(rules, "pingpong"))
      offset = moments.length >= wait && span.gapMs >= 2 * beat ? 1 : 0
    }
    const order = [...new Set(wheel.map((_, i) => wheel[(offset + i) % wheel.length]))]
    const room = leaves && span.gapMs >= ROOM_MIN_GAP_MS && !rules.off?.has("salao")
    // A room asked for a little gives some of its rests to the throw whose turn it is.
    const kinds = !room ? order : roomAmount >= 1 || roll() < roomAmount ? ["salao", ...order] : [...order, "salao"]
    const hook = protectedSpans.some(([a, b, chorus]) => chorus && a < landMs && b > span.fromMs)
    const nextVoice = spans.find(other => other.index > span.index && vocalEvidence(other))
    const rest = {fromMs: Math.max(landMs, span.endMs ?? landMs),
      toMs: Math.min(landMs + span.gapMs, nextVoice?.fromMs ?? durationMs, durationMs)}
    // An overlapping harmony may continue past the line whose echo we caught.
    const otherVoice = spans.some(other => other !== span && other.fromMs <= rest.fromMs &&
      Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > rest.fromMs && vocalEvidence(other))
    // A slowing band can leave less than one tracked beat even when the
    // average BPM fits. Decline before spending a slot the engine cannot arm.
    const localBeat = grid.beatMs(landMs)
    const required = Math.max(restBeat, localBeat) * Math.max(1, rules.minGapBeats)
    if (otherVoice || rest.toMs - rest.fromMs < required) {
      if (decisions) reject(otherVoice ? "Uma outra voz continua cantando quando esta linha termina." :
        `A próxima voz deixa só ${durationText(Math.max(0, rest.toMs - rest.fromMs))} livres para a resposta.`)
      continue
    }
    const allowed = hook ? kinds.filter(kind => kind === "eco" || kind === "pingpong") : kinds
    if (!allowed.length) {
      if (decisions) reject(hook ? "O refrão admite Eco ou Ping-pong no respiro e nenhum deles está habilitado aqui." :
        "Os ajustes do Auto não oferecem um efeito vocal para esta pausa.")
      continue
    }
    // The engine sizes each throw (an echo opens on the words it catches, before the others).
    const thrown = kind => {
      const localBpm = 60_000 / localBeat
      const entrance = nextVoice?.fromMs
      const carries = ["eco", "pingpong"].includes(kind) && Number.isFinite(entrance) &&
        entrance >= rest.toMs && entrance - rest.toMs <= 2 * localBeat &&
        !spans.some(other => other !== span && other !== nextVoice && vocalEvidence(other) &&
          other.fromMs < entrance + localBeat / 2 && Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > rest.toMs)
      const spot = sizeSpot({kind, anchor: "voz", startMs: fromMs, endMs: landMs, lineFromMs: span.fromMs, label: span.line.label, located: true,
        gapMs: rest.toMs - landMs, voiceAtMs: rest.toMs, ...(rules.lush ? {lush: true} : {})}, {bpm: localBpm, durationMs, grid})
      if (localRest && rest.toMs - rest.fromMs < beat &&
          !fitsArmWindow(grid, spot.startMs, beat, rest.toMs - rest.fromMs)) return null
      // An earlier answer needs the whole phrase, not a clipped ending laid on top of the singer.
      const soft = carries && (kind === "pingpong" || spot.catchBeats === 4) && spot.startMs <= span.fromMs + localBeat / 8 && !verses.some(v => v.fromMs < rest.fromMs && v.options.some(o => o.tailMs > span.fromMs)) &&
        !spans.some(other => other !== span && vocalEvidence(other) && other.fromMs < rest.fromMs &&
          Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > span.fromMs)
      // An Eco may dissolve further into the next entrance only if its whole
      // bar was captured and there is no third voice in the extended release.
      const extendedTail = soft && kind === "eco" && !spans.some(other => other !== span && other !== nextVoice &&
        vocalEvidence(other) && other.fromMs < entrance + 1.5 * localBeat &&
        Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > rest.toMs)
      const responseRest = carries ? {...rest, nextVoiceMs: entrance, ...(soft ? {softEntry: true} : {}),
        ...(extendedTail ? {extendedTail: true} : {})} : rest
      const sound = planFor(spot, {bpm: localBpm, grid, rest: responseRest})
      // A repeated motif is not a bag of syllables. If its whole capture and first
      // answer cannot fit the conservative rest, leave that motif to the singer.
      if (repeatedMotif(span.line.label) && ["eco", "pingpong"].includes(kind) &&
        (spot.startMs > span.fromMs + beat / 8 || (!sound.softEntry && sound.repeats[0].atMs < rest.fromMs - beat / 8) ||
          sound.repeats[0].atMs + landMs - spot.startMs > rest.toMs + beat / 8)) return null
      const decayMs = sound.tailEndMs, window = voiceReturnWindow(kind, sound, responseRest, durationMs)
      const whyRoom = kind === "salao" ? `${intoBreak.has(span.index) ? "A voz dá lugar a uma passagem instrumental" : "A última linha com fim de voz medido termina aqui"}. Há ${durationText(rest.toMs - rest.fromMs)} de respiro para o Salão.` : null
      return {...option(kind, window.tailEndMs, spot.startMs), decayMs, audibleMs: audibleStart({plan: sound, startMs: spot.startMs, rest: responseRest}), rest: responseRest, ...(sound.softEntry ? {softEntry: sound.softEntry} : {}),
        ...(window.bridge ? {bridge: window.bridge, reason: `A frase deixa ${durationText(rest.toMs - rest.fromMs)} de respiro medido. ${sound.softEntry ? "O retorno cresce suavemente junto à frase original. " : ""}A cauda baixa antes da próxima voz e liga as frases.`} : whyRoom ? {reason: whyRoom} : {})}
    }
    moments.push({id: `voz@${span.index}`, fromMs, landMs, label: span.line.label, line: span.line,
      reason: `A frase deixa ${durationText(rest.toMs - rest.fromMs)} de respiro medido${hook ? " no refrão" : ""}. O retorno fecha até a próxima entrada cantada ou o fim da faixa.`,
      ...(decisions && hook ? {refused: kinds.filter(kind => !allowed.includes(kind)).map(kind => ({kind,
        reason: "O refrão admite apenas Eco ou Ping-pong no respiro."}))} : {}),
      ...(rules.lush ? {lush: true} : {}), options: allowed.map(thrown).filter(Boolean),
      worth: jitter((intoBreak.has(span.index) ? WORTH.rest : Math.min(span.gapMs / beat, WORTH.rest)) +
        (hook ? WORTH.hook : 0), roll, rules)})
  }
  if (rules.reversoMax > 0) {
    // Eco reverso: into a line the voice comes back on after a rest that holds the whole swell
    // (the hole in the lyrics). The longer the voice was away, the more the swell is worth.
    const sung = spans.filter(span => !filler(span.line.label)), nominal = REVERSO_BEATS * beat
    for (const [i, span] of sung.entries()) {
      const restMs = i === 0 ? span.fromMs : sung[i - 1].stopMs == null ? 0 : span.fromMs - sung[i - 1].stopMs
      if (restMs < nominal || span.fromMs - nominal < introMs) continue
      // A double-time tag can make both nominal beats shorter than one
      // measured pulse at arming. Keep the word at its fractional position.
      let swellMs = nominal
      if (grid.tracked && !fitsArmWindow(grid, span.fromMs - nominal, beat, nominal)) {
        swellMs = REVERSO_BEATS * grid.beatMs(span.fromMs)
        const start = span.fromMs - swellMs
        if (swellMs <= nominal || restMs < swellMs || start < introMs || !fitsArmWindow(grid, start, beat, swellMs)) continue
        if (spans.some(other => other !== span && vocalEvidence(other) && other.fromMs < span.fromMs &&
          Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > start)) continue
      }
      // Let a long instrumental opening compete with later vocal returns.
      const opening = rules.psychedelicHigh && i === 0 && restMs >= introMs + PHRASE_BEATS * beat
      // Preserve the draw for other gestures. The engine reads the source
      // forward from the word even though the swell plays before it.
      const worth = jitter(opening ? 2 * WORTH.swell : Math.min(restMs / beat, WORTH.swell), roll, rules)
      if (span.fromMs + grid.beatMs(span.fromMs) * REVERSO_TAKE_BEATS > durationMs) continue
      moments.push({id: `reverso@${span.index}`, fromMs: span.fromMs - swellMs, landMs: span.fromMs, label: span.line.label,
        reason: `Há ${durationText(restMs)} entre o canto anterior ou o início da faixa e esta entrada vocal. O Eco reverso cresce até a entrada.`,
        line: span.line, options: [option("reverso", span.fromMs)], worth})
    }
  }
  return moments
}

// A line with no measured stop still occupies the span shown on the lyric lane.
function voiceOverlaps(sung, fromMs, toMs) {
  return sung.some(span => span.fromMs < toMs && (span.stopMs ?? span.toMs) > fromMs)
}

// Into each section's first sung beat: a climb (or, on the bar, the lows dropped for that bar)
// and, now and then, a roll. The radio from the intro into the first voice; over each passage
// the band plays alone the jet or the phaser, and a Queda on its first phrase's last bar.
function bandMoments(sung, turns, markers, beat, rules, durationMs, grid, beats, roll, vocals, horizonEligible, calorEligible, suspensionEligible, focoEligible, octaveEligible) {
  if (rules.band === 0) return []
  const introMs = rules.introBeats * beat, bar = BAR_BEATS * beat
  const bed = (kind, fromMs, landMs, worth, label = null) =>
    ({id: `${kind}@${Math.round(landMs)}`, fromMs, landMs, label, options: [option(kind, landMs)], worth: jitter(worth, roll, rules)})
  const into = (ms, worth, label = null) => {
    const one = grid.tracked ? grid.line(ms, BAR_BEATS) : ms
    return bed("subida", grid.shift(one, -recommendedBeats({kind: "subida"}, 60_000 / beat)), one, worth, label)
  }
  // The turn's "one": the bar line its first sung beat is on (an eighth of a beat early at
  // most, a quarter late), or null. Only there may a move cut the record up to the turn.
  const oneOf = span => {
    const one = grid.line(span.fromMs, BAR_BEATS), late = span.fromMs - one
    return late < -beat / 8 || late > beat / 4 ? null : one
  }
  // Repete: the bar that ends on the turn's "one" (the dry is shut until the bar turns).
  const rolled = ({span}) => {
    const one = oneOf(span)
    if (rules.psyRemix || !rules.repeteMax || one == null || roll() < 1 - amountOf(rules, "repete") / 2) return []
    return [{...bed("repete", grid.shift(one, -BAR_BEATS), one, WORTH.roll, span.line.label), sliceBeats: roll() < 0.5 ? 1 : 2}]
  }
  // A turn takes one way in: the climb or, where its "one" is on the bar, the Queda over that
  // bar. The seed says which is tried first; the other stands in when the first does not fit.
  const turned = turn => {
    const climb = into(turn.span.fromMs, turn.afterBreak ? WORTH.returnClimb : WORTH.refrainClimb, turn.span.line.label)
    climb.reason = turn.afterBreak ? "A voz volta depois da passagem instrumental. A Subida prepara essa entrada." :
      "Uma sequência de linhas cantadas volta na faixa. A Subida prepara a primeira entrada dessa repetição."
    const one = rules.quedaMax ? oneOf(turn.span) : null
    if (one == null) return climb
    const drop = {...option("queda", one), reason: bandReason({kind: "queda"}), id: `queda@${Math.round(one)}`, fromMs: grid.shift(one, -BAR_BEATS), landMs: one}
    return {...climb, options: roll() < amountOf(rules, "queda") / 2 ? [drop, ...climb.options] : [...climb.options, drop]}
  }
  const moments = [
    ...turns.flatMap(turn => [turned(turn), ...rolled(turn)]),
    ...markers.filter(m => isSectionCue(m, durationMs)).map(m => ({...into(m.ms, WORTH.markedClimb),
      reason: m.source === "manual" ? "O DJ marcou a entrada do refrão. A Subida chega a essa marca." :
        "A análise marcou uma seção que se repete na faixa. A Subida chega à primeira ocorrência."})),
  ]
  const first = sung[0]
  // One intentionally coloured repeated line, not a general exemption from vocal safety.
  if (rules.radio) for (const span of sung) {
    const localBeat = grid.beatMs(span.fromMs)
    if (!radioMotifFits(span, localBeat)) continue
    const fromMs = Math.max(introMs, span.fromMs - localBeat)
    if (fromMs > span.fromMs || span.voiceEndMs > durationMs - END_CLEAR_BEATS * beat ||
      vocals.some(other => other !== span && other.fromMs < span.voiceEndMs &&
        Math.max(other.stopMs ?? other.toMs, other.endMs ?? 0) > fromMs)) continue
    moments.push({...bed("radio", fromMs, span.voiceEndMs, WORTH.radio + WORTH.hook, span.line.label),
      radioMotif: true, line: span.line, reason: "O Rádio acompanha todas as repetições desta frase e abre no fim medido da voz."})
  }
  // Rádio from the intro into the first voice, when the intro leaves room for it.
  if (rules.radio && first && first.fromMs >= (RADIO_BEATS + 4) * beat) {
    const one = grid.tracked ? grid.line(first.fromMs, BAR_BEATS, "floor") : first.fromMs
    moments.push(bed("radio", grid.shift(one, -RADIO_BEATS), one, WORTH.radio, first.line.label))
  }
  for (let i = 1; i < sung.length; i++) {
    const left = sung[i - 1].stopMs, back = sung[i].fromMs
    if (left == null || back - left < BREAK_BEATS * beat) continue
    // The jet (or its softer cousin, in the seed's order) over the band alone: from a bar after
    // the voice leaves to a bar before it comes back.
    const over = bedOrder(rules, roll).filter(kind => PASSAGE_BEDS.includes(kind))
    if (over.length || (rules.horizonteMax && !rules.off?.has("horizonte") && horizonEligible) || (rules.calorMax && !rules.off?.has("calor") && calorEligible) || (rules.suspensaoMax && !rules.off?.has("suspensao") && suspensionEligible) || (rules.focoMax && !rules.off?.has("foco") && focoEligible) || (rules.oitavaMax && !rules.off?.has("oitava") && octaveEligible)) {
      const fromMs = left + 2 * beat, landMs = Math.min(back - beat, fromMs + 16 * beat)
      const options = over.map(kind => {
        if (kind === "jato" && rules.psychedelicHigh && grid.tracked) {
          const start = grid.line(fromMs, BAR_BEATS, "ceil")
          const end = grid.shift(start, PHRASE_BEATS)
          if (start >= beats[0] && end <= Math.min(landMs, beats.at(-1))) {
            return {...option(kind, end, start), landMs: end, id: `${kind}@${Math.round(end)}`}
          }
        }
        return {...option(kind, landMs), id: `${kind}@${Math.round(landMs)}`}
      })
      // Optional colours compete for the existing solo slot, not an extra budget.
      const colours = []
      for (const [kind, eligible, cap] of [["horizonte", horizonEligible, rules.horizonteMax], ["calor", calorEligible, rules.calorMax], ["suspensao", suspensionEligible, rules.suspensaoMax], ["foco", focoEligible, rules.focoMax], ["oitava", octaveEligible, rules.oitavaMax]]) {
        if (!cap || rules.off?.has(kind) || !eligible) continue
        const start = grid.line(left + beat, BAR_BEATS, "ceil")
        const length = [8, 4].find(n => grid.shift(start, n) <= back - beat && eligible(start, grid.shift(start, n)))
        if (length) {
          const end = grid.shift(start, length)
          const coloured = {...option(kind, end, start), landMs: end, id: `${kind}@${Math.round(end)}`}
          colours.push(coloured)
        }
      }
      if (colours.length) {
        // The order in which colours were implemented must not decide what the DJ
        // hears. Equal-weight candidates get equal tickets. Adding a colour does
        // not raise the chance of replacing an existing bed or the track budget.
        const weight = Math.max(...colours.map(opt => amountOf(rules, opt.kind)))
        if (colours.length > 1) {
          const ranked = colours.map(opt => [opt, roll() ** (1 / amountOf(rules, opt.kind))])
            .sort((a,b) => b[1]-a[1]).map(([opt]) => opt)
          colours.splice(0, colours.length, ...ranked)
        }
        if (roll() < weight / (2 + weight)) options.unshift(...colours)
        else options.push(...colours)
      }
      if (options.length && landMs - fromMs >= 4 * beat) moments.push({...bed("jato", fromMs, landMs, WORTH.jet), options, solo: true})
    }
    // Queda: the last bar of the first whole phrase the band plays alone, a bar or more before the voice.
    if (rules.quedaMax) {
      const landMs = grid.line(left + bar, PHRASE_BEATS, "ceil")
      if (landMs <= back - bar) moments.push(bed("queda", grid.shift(landMs, -BAR_BEATS), landMs, WORTH.drop))
    }
  }
  return moments.map(move => ({...move, options: move.options.filter(opt => !rules.off?.has(opt.kind))}))
    .filter(move => move.options.length && move.fromMs >= introMs && move.landMs <= durationMs)
}

function bandReason(move) {
  switch (move.kind) {
    case "radio": return "Há uma introdução instrumental antes da primeira entrada cantada. O Rádio abre até essa entrada."
    case "repete": return "A virada identificada coincide com o primeiro tempo do compasso. O Repete fecha nessa virada."
    case "queda": return "Há um compasso de banda livre que termina no primeiro tempo da frase."
    case "oitava": return "A camada tonal do instrumental pode ganhar uma oitava acima sem mudar o pulso."
    case "foco": return "O instrumental tem uma camada tonal preparada, com pouca energia percussiva no retorno."
    case "suspensao": return "Uma família de frequências estável no instrumental permite sustentar um halo sem repetir a melodia."
    case "calor": return "O instrumental tem margem de pico e energia de agudos compatíveis com uma cor harmônica temporária."
    case "horizonte": return "O trecho instrumental em estéreo permite ampliar o espaço antes da volta da voz."
    case "subida": return "A mudança de seção identificada dá um ponto de chegada para a Subida."
    default: return "Há espaço instrumental entre o fim de uma linha cantada e a volta da voz."
  }
}

// On Baixa the seed breaks ties only. Larger arrangements can vary
// the ranking of comparable moments by up to a quarter.
function jitter(worth, roll, rules) {
  const draw = roll()
  return rules.selective ? worth + draw * 1e-6 : worth * (0.75 + draw * 0.5)
}

// Where each lane's moves sound: a move holds its group from a little before it is armed to
// the end of its tail.
function holds(move, beat) {
  return [move.fromMs - ARM_BEATS * beat, move.tailMs]
}

// Can `move` join `chosen`? Never two moves of one group in one stretch (the engine has one
// of each), never two hits on the voice at once, and never more lanes at once than the level stacks.
function fits(move, chosen, rules, beat) {
  for (const other of chosen) {
    if (move.layer === "voz" && other.layer === "voz" && Math.abs(other.landMs - move.landMs) < beat) return false
    const together = move.fromMs < other.tailMs && other.fromMs < move.tailMs
    if (together && (move.radioMotif || other.radioMotif)) return false
    if ([move.kind, other.kind].some(kind => ["horizonte", "calor", "suspensao", "foco", "oitava"].includes(kind)) && move.layer === "banda" && other.layer === "banda" && holds(move, beat)[0] < holds(other, beat)[1] && holds(other, beat)[0] < holds(move, beat)[1]) return false
    const audible = m => m.softEntry?.fromMs ?? m.rest?.fromMs ?? m.fromMs
    const quietOver = (a, b) => (a.bridge && audible(b) < a.tailMs && b.tailMs > a.bridge.fromMs) ||
      (a.softEntry && audible(b) < a.rest.fromMs && b.tailMs > a.softEntry.fromMs)
    if (quietOver(move, other) || quietOver(other, move)) return false
    if (together && (move.verse || other.verse)) {
      const verse = move.verse ? move : other, answer = move.verse ? other : move
      if (!["eco", "pingpong"].includes(answer.kind) || !answer.rest || (answer.softEntry?.fromMs ?? answer.rest.fromMs) < verse.tailMs) return false
    }
    if (other.group === move.group || rules.atOnce === 1) {
      const [early, late] = other.fromMs <= move.fromMs ? [other, move] : [move, other]
      if (late.fromMs - ARM_BEATS * beat < (early.decayMs ?? early.tailMs)) return false
    } else if (together && !rules.layered) return false
  }
  // The most moves sounding together inside the new one's stretch, the new one included.
  const [from, to] = holds(move, beat)
  const starts = [from, ...chosen.map(c => c.fromMs).filter(ms => ms > from && ms < to)]
  return starts.every(at => chosen.filter(c => c.fromMs <= at && at < c.tailMs).length + 1 <= rules.atOnce)
}

// Spend the budget over the whole song: the worthiest moment first, then each time the
// one that is worth most for how far it lands from what is already chosen on its lane.
function choose(moments, rules, beat, durationMs, decisions) {
  const lands = moments.map(m => m.landMs)
  const songMs = Number.isFinite(durationMs) ? durationMs : Math.max(...lands, 0) - Math.min(...lands, 0)
  const apartMs = Math.max(songMs / (rules.budget + 1), 4 * beat)
  const capped = trackCaps(rules)
  const chosen = [], taken = new Set()
  // The first effect of the moment that fits: a throw whose turn it is may give way to the next one.
  const place = (moment, alternatives = null) => {
    let winner = null
    // Keep the weighted draw when a DJ has a preference. Otherwise give
    // equally weighted new colours a turn before repeating a solo effect.
    let options = moment.options
    if (rules.soloReply && moment.solo && options.length > 1) {
      const first = options[0].kind
      const fresh = opt => !chosen.some(m => m.kind === opt.kind)
      if (!fresh(options[0])) {
        const next = options.find(o => amountOf(rules, o.kind) === amountOf(rules, first) && fresh(o))
        if (next) options = [next, ...options.filter(o => o !== next)]
      }
    }
    if (rules.psychedelicHigh && moment.solo && options[0]?.kind === "jato" &&
        amountOf(rules, "horizonte") >= amountOf(rules, "jato")) {
      const wide = options.find(o => o.kind === "horizonte")
      if (wide) options = [wide, ...options.filter(o => o !== wide)]
    }
    for (const opt of options) {
      const move = {...moment, ...opt}
      let reason
      if (winner) reason = "Outra opção desta rotação já coube no mesmo ponto."
      else if (moment.verse && amountOf(rules, "salao") <= 1 && chosen.some(c => c.verse)) reason = "O Salão já acompanha outra estrofe nesta faixa."
      else if (capped[opt.kind] != null && chosen.filter(c => c.kind === opt.kind).length >= capped[opt.kind]) reason = "O efeito atingiu seu limite nesta faixa."
      else if (opt.layer === "banda" && chosen.filter(c => c.layer === "banda").length >= rules.band) reason = "A banda atingiu o limite de lances desta sensibilidade."
      else if (!fits(move, chosen, rules, beat)) reason = "A entrada ou a cauda disputaria espaço com um efeito já escolhido."
      else {
        winner = move
        if (!alternatives) break
      }
      if (reason) alternatives?.push({kind: opt.kind, reason})
    }
    return winner
  }
  // ...and a move under one of another lane is the pedalboard at its best: both are worth more.
  const company = move => rules.layered && chosen.some(c => c.layer !== move.layer && move.fromMs < c.tailMs && c.fromMs < move.tailMs)
  while (chosen.length < rules.budget) {
    let best = null, bestValue = 0, from = null
    for (const moment of moments) {
      if (taken.has(moment.id)) continue
      const move = place(moment)
      if (!move) continue
      const crowd = rules.layered ? chosen.filter(c => c.layer === move.layer) : chosen
      const nearest = Math.min(...crowd.map(c => Math.abs(c.landMs - move.landMs)), Infinity)
      const value = move.worth * amountOf(rules, move.kind) * (company(move) ? LAYERED_WORTH : 1) * Math.min(1, nearest / apartMs)
      if (value > bestValue) [best, bestValue, from] = [move, value, moment]
    }
    if (!best) break
    if (decisions) {
      const alternatives = [...(from.refused ?? [])]
      place(from, alternatives)
      decisions.push(decision(best, "planned", best.reason ?? bandReason(best), alternatives))
    }
    chosen.push(best)
    taken.add(from.id) // the moment is spent, whichever of its effects took it
  }
  if (decisions) for (const moment of moments) {
    if (taken.has(moment.id)) continue
    const alternatives = [...(moment.refused ?? [])]
    const fitting = place(moment, alternatives)
    const reason = fitting ? "Outros momentos ficaram com os lances disponíveis, pela prioridade e pelo espaçamento no roteiro." :
      alternatives[0]?.reason ?? "Nenhuma opção disponível para este ponto."
    decisions.push(decision(moment, "rejected", reason, alternatives))
  }
  return chosen
}

// Skipped lines can turn the nominal rotation into pairs of identical
// answers. Swap neighbours only if that breaks a repeat without making
// another. Keep the seed's totals, the captures and the measured returns.
function varyReplies(chosen, rules, beat, decisions) {
  const replies = chosen.filter(m => m.rest).sort((a, b) => a.landMs - b.landMs)
  const canAnswer = (move, kind) => move.options.some(o => o.kind === kind &&
    o.fromMs === move.fromMs && o.audibleMs === move.audibleMs && o.tailMs === move.tailMs &&
    o.decayMs === move.decayMs && o.rest?.extendedTail === move.rest.extendedTail &&
    o.rest?.softEntry === move.rest.softEntry)
  const change = (move, kind) => {
    const row = decisions?.find(d => d.status === "planned" && d.id === move.id)
    if (row) {
      row.kind = kind
      row.alternatives = row.alternatives.filter(a => a.kind !== kind)
      row.alternatives.push({kind: move.kind, reason: "A resposta vizinha já usa esse efeito. A troca mantém o mesmo respiro."})
    }
    move.kind = kind
    move.group = FX_GROUP[kind]
  }
  for (let i = 1; i < replies.length; i++) {
    const left = replies[i - 1], right = replies[i]
    if (left.kind === right.kind || ![left.kind, right.kind].every(k => k === "eco" || k === "pingpong")) continue
    const before = replies[i - 2]?.kind, after = replies[i + 1]?.kind
    if (before !== left.kind && after !== right.kind) continue
    if (before === right.kind || after === left.kind) continue
    if (!canAnswer(left, right.kind) || !canAnswer(right, left.kind)) continue
    const others = chosen.filter(m => m !== left && m !== right)
    if (!fits({...left, group: right.group}, others, rules, beat) ||
        !fits({...right, group: left.group}, others, rules, beat)) continue
    const first = left.kind
    change(left, right.kind)
    change(right, first)
  }
}

// The remix beds: wherever nothing has sounded for rules.fillBeats (up to rules.fillMax beds),
// a bed from the next phrase downbeat: Varredura, Jato, Phaser or Tremolo for a phrase or two
// (whole bars, so the Tremolo ends open on a "one"). Not past the record's last bars, and never
// more lanes at once than the level stacks.
function fill(chosen, rules, beat, durationMs, grid, roll, clear, trackedGap) {
  if (!rules.beds.length || !Number.isFinite(durationMs)) return
  const startMs = rules.introBeats * beat, endMs = durationMs - END_CLEAR_BEATS * beat
  const downbeat = ms => grid.line(ms, PHRASE_BEATS, "ceil")
  // Where layers stack, a bed may lie under a throw; elsewhere only silence takes one.
  const counts = c => rules.atOnce === 1 || c.layer === "banda"
  const add = (kind, fromMs, landMs) => {
    const move = {id: `${kind}@${Math.round(landMs)}`, layer: LAYER[kind], group: FX_GROUP[kind], kind, fromMs, landMs,
      tailMs: landMs, label: null}
    if (!clear(fromMs, landMs) || !fits(move, chosen, rules, beat)) return false
    chosen.push(move)
    return true
  }
  let beds = 0
  const trackLimit = rules.trackLimit ?? Infinity
  // Leave a dry phrase after the first gesture and another before the voice.
  // Spend an existing fill on a contrasting filter, never a second jet.
  if (grid.tracked && rules.soloReply && rules.beds.includes("varredura") && amountOf(rules, "varredura") >= 1) {
    for (const solo of chosen.filter(m => PASSAGE_BEDS.includes(m.kind))) {
      if (beds >= rules.fillMax || chosen.length >= trackLimit) break
      const from = downbeat(grid.shift(solo.tailMs, PHRASE_BEATS))
      const to = grid.shift(from, PHRASE_BEATS)
      const until = grid.shift(to, PHRASE_BEATS)
      if (until > endMs || !clear(solo.tailMs, until)) continue
      if (chosen.some(m => m.fromMs < until && m.tailMs > solo.tailMs)) continue
      if (add("varredura", from, to)) beds++
    }
  }
  const reserve = []
  for (let at = downbeat(startMs); grid.shift(at, 4) <= endMs && beds < rules.fillMax && chosen.length < trackLimit;) {
    const others = chosen.filter(counts)
    const sounding = others.some(c => c.fromMs - ARM_BEATS * beat < grid.shift(at, 4) && c.tailMs > at)
    // The quiet stretch around this downbeat: from the last thing over to the next one armed.
    const lastEnd = Math.max(startMs, ...others.filter(c => c.tailMs <= at).map(c => c.tailMs))
    const nextStart = Math.min(endMs, ...others.filter(c => c.fromMs >= at).map(c => c.fromMs - ARM_BEATS * beat))
    const room = nextStart - at
    const local = grid.beatMs(at)
    const nextPhrase = downbeat(grid.shift(at, 1))
    if (sounding || room < 4 * local || at - lastEnd < rules.fillBeats * beat) {
      at = nextPhrase
      continue
    }
    const long = roll() < 0.5 && (!grid.tracked || grid.line(at, 16) === at)
    const length = long ? 16 : 8
    const limit = grid.tracked ? Math.min(nextStart, grid.line(grid.shift(at, 1), length, "ceil")) : nextStart
    const beats = [16, 12, 8, 4].find(n => n <= length && grid.shift(at, n) <= limit)
    if (!beats) {
      at = nextPhrase
      continue
    }
    const order = bedOrder(rules, roll), end = grid.shift(at, beats)
    const open = clear(at, end)
    if (open && order.some(kind => add(kind, at, end))) {
      beds++
      at = downbeat(end)
      continue
    }
    // Keep full phrases first. If the voice cuts one short, save a
    // whole-bar alternative with a dry tracked beat on either side.
    if (!open && grid.tracked && beats > BAR_BEATS) {
      const shorter = [12, 8, 4].find(n => n < beats && trackedGap(grid.shift(at, -1), grid.shift(at, n + 1)))
      if (shorter) reserve.push({order, start: at, end: grid.shift(at, shorter)})
    }
    at = nextPhrase
  }
  for (const {order, start, end} of reserve) {
    if (beds >= rules.fillMax || chosen.length >= trackLimit) break
    const space = rules.fillBeats * beat
    if (chosen.some(m => counts(m) && m.tailMs > start - space && m.fromMs < end + space)) continue
    if (order.some(kind => add(kind, start, end))) beds++
  }
}

// Which bed is tried first: any order alike, unless the DJ asked for more of one than another
// (then each draws a ticket that favours its amount, and the best ticket goes first).
function bedOrder(rules, roll) {
  if (rules.beds.every(kind => amountOf(rules, kind) === 1)) return shuffle(rules.beds, roll)
  return rules.beds.map(kind => [kind, roll() ** (1 / amountOf(rules, kind))]).sort((a, b) => b[1] - a[1]).map(([kind]) => kind)
}

function shuffle(list, roll) {
  const out = [...list]
  for (let i = out.length - 1; i > 0; i--) {
    const j = Math.floor(roll() * (i + 1));
    [out[i], out[j]] = [out[j], out[i]]
  }
  return out
}

export function repeatLength(sliceBeats) {
  return `${sliceBeats} ${sliceBeats === 1 ? "tempo" : "tempos"} × ${BAR_BEATS / sliceBeats}`
}

export function moveStart(move) {
  if (move.kind === "repete" && move.sliceBeats) return move.fromMs + (move.landMs - move.fromMs) * move.sliceBeats / BAR_BEATS
  return move.audibleMs ?? move.softEntry?.fromMs ?? move.rest?.fromMs ??
    (move.layer === "banda" || move.verse || move.kind === "reverso" ? move.fromMs : move.landMs ?? move.fromMs)
}

// Keep only the display fields of a report, never the engine's audio plan.
export function heardMove(fx) {
  return {id: fx.moveId, kind: fx.kind, layer: LAYER[fx.kind], label: fx.label,
    fromMs: fx.startMs, landMs: fx.landMs, ...(fx.plan ? {audibleMs: audibleStart(fx)} : {}), ...(fx.verse ? {verse: true, tailMs: fx.endMs} : {})}
}

// A new profile can reuse a sung line for a different effect. Keep the actual
// gesture at a spent anchor, but only a sounding move can outlive its anchor.
export function* displayedMoves(plan, reports, done) {
  const sounding = new Map()
  for (const fx of reports) {
    if (fx.state === "on" && fx.moveId && fx.startMs != null && fx.landMs != null) sounding.set(fx.moveId, heardMove(fx))
  }
  for (const move of plan) {
    yield sounding.get(move.id) ?? done?.get?.(move.id) ?? move
    sounding.delete(move.id)
  }
  yield* sounding.values()
}

// The pauta: the stretch of the roteiro around the needle, as the deck's lane shows it.
// x0/x1 are 0-1 across the window (2 beats behind, 16 ahead); a voice move sits at its
// word, a band move runs from its start to its hit. States, in the order a move lives:
//   later → next (the coming one, with its count) → armed → on → past; skipped by the DJ.
// Effects a hand armed outside the roteiro show too, marked `hand`. A move and the effect
// the engine armed for it are matched by the move's id, which rides on every report.
//   done     move ID → what sounded on this load
//   dropped  ids Auto let go on this pass (they read as past)
export const PAUTA = Object.freeze({behind: 2, ahead: 16})

export function pautaItems({plan = [], done = new Map(), dropped = new Set(), skipped = new Set(), live = {}, audioPositionMs, positionMs, bpm, loopEndMs = Infinity}) {
  if (!(bpm > 0)) return {items: [], playhead: 0}
  const beat = 60_000 / bpm
  const from = positionMs - PAUTA.behind * beat, to = positionMs + PAUTA.ahead * beat, span = to - from
  const x = ms => (ms - from) / span
  const reports = Object.values(live)
  const gone = id => skipped.has(id) || done.has(id) || dropped.has(id)
  let next = true
  const items = []
  for (const move of displayedMoves(plan, reports, done)) {
    const sounding = reports.find(fx => fx.moveId === move.id)
    const offset = sounding ? positionMs - (audioPositionMs?.(sounding.kind) ?? positionMs) : 0
    const startMs = sounding?.plan ? audibleStart(sounding) + offset : moveStart(move)
    const endMs = move.verse ? move.tailMs + offset : move.layer === "banda" ? move.landMs + offset : startMs
    if ((sounding?.plan ? sounding.plan.tailEndMs + offset : endMs) < from || startMs > to) continue
    let state
    if (skipped.has(move.id)) state = "skipped"
    else if (sounding) state = sounding.state === "on" && positionMs >= (sounding.plan ? startMs : sounding.startMs) ? "on" : "armed"
    else if (endMs < positionMs || gone(move.id)) state = "past"
    else if (next) state = "next"
    else state = "later"
    if (state === "next") next = false
    // The record must reach the pickup. Once the send is running, its
    // return can sound after the platter has already wrapped.
    const afterLoop = sounding?.state !== "on" && (sounding?.startMs ?? move.fromMs) >= loopEndMs
    const kind = sounding?.kind ?? move.kind
    const left = state === "on" && !move.verse && move.layer === "voz" ? Math.max(positionMs, startMs) : startMs
    items.push({id: move.id, kind, name: NAMES[kind], layer: move.layer, label: move.label,
      ...(isSupportFx(kind) ? {support: true} : {}),
      ...(afterLoop ? {afterLoop: true} : {}),
      ...(move.sliceBeats ? {sliceBeats: move.sliceBeats} : {}),
      x0: x(left), x1: x(move.verse ? Math.max(left, Math.min(positionMs, endMs)) : Math.max(left, endMs)), state,
      beatsLeft: Math.max(0, Math.round((startMs - positionMs) / beat))})
  }
  for (const [kind, fx] of Object.entries(live)) {
    if (fx.moveId != null) continue
    const offset = positionMs - (audioPositionMs?.(kind) ?? positionMs)
    const start = audibleStart(fx) + offset
    if ((fx.plan?.tailEndMs ?? fx.endMs) + offset < from || start > to) continue
    const on = fx.state === "on" && positionMs >= start
    const voice = LAYER[kind] === "voz"
    const left = voice && on ? positionMs : start
    items.push({id: `mao:${kind}`, kind, name: NAMES[kind], layer: LAYER[kind], label: fx.label || null, hand: true,
      x0: x(left), x1: x(voice ? left : Math.max(fx.endMs + offset, left)), state: on ? "on" : "armed",
      beatsLeft: Math.max(0, Math.round((start - positionMs) / beat))})
  }
  return {items, playhead: PAUTA.behind / (PAUTA.behind + PAUTA.ahead)}
}
