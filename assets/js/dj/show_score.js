import {DRY_FX} from "./fx_traits.js"
import {isSectionCue} from "./section_cue.js"

// Read a bounded sample of both channels around each cue, even for long records.
function sectionLevel(audio, startMs, lengthMs) {
  const start = Math.floor(startMs * audio.sampleRate / 1000)
  const count = Math.floor(lengthMs * audio.sampleRate / 1000)
  const stride = Math.max(1, Math.floor(count / 250))
  let sum = 0, samples = 0
  for (let channel = 0; channel < Math.min(2, audio.numberOfChannels); channel++) {
    const data = audio.getChannelData(channel)
    for (let i = start; i < start + count; i += stride) {
      const end = Math.min(i + 8, i + stride, start + count, data.length)
      for (let j = i; j < end; j++) {
        sum += data[j] * data[j]
        samples++
      }
    }
  }
  return Math.sqrt(sum / samples)
}

export function planShow(track, audio) {
  if (!audio || !(track.bpm >= 45 && track.bpm <= 240)) return []
  const duration = audio.duration * 1000
  const beat = 60_000 / track.bpm
  const events = []
  const markers = (track.markers || []).filter(m => m && Number.isFinite(m.ms) && m.ms >= 0 && m.ms < duration)
  const intro = markers.filter(m => m.type === "intro").reduce((min, m) => Math.min(min, m.ms), Infinity)
  const outro = markers.filter(m => m.type === "outro").reduce((max, m) => Math.max(max, m.ms), 0)
  const start = (Number.isFinite(intro) ? intro : 0) + Math.max(12_000, 16 * beat)
  const stop = Math.min(duration - 12_000, outro > 0 ? outro - 8 * beat : duration)
  const spacing = Math.max(24_000, 48 * beat)
  // Choose the DJ's confirmed entrances first when nearby candidates compete for a gesture.
  const sections = markers.filter(m => isSectionCue(m, duration)).sort((a, b) =>
    Number(b.source === "manual") - Number(a.source === "manual") || a.ms - b.ms)
  for (const {ms} of sections) {
    const atMs = Math.round(ms - 2 * beat)
    if (atMs < start || ms > stop) continue
    if (events.some(e => atMs < e.endMs + spacing && ms > e.atMs - spacing)) continue
    const before = sectionLevel(audio, ms - 4 * beat, 4 * beat)
    const after = sectionLevel(audio, ms, 4 * beat)
    // Protect the space around a deliberate rest or an inaudible passage.
    if (!(before > .012 && after > .012)) continue
    const kind = after < .8 * before ? "beat_tuck" : "bass_lift"
    events.push({id: track.id + "/" + ms, kind, atMs, endMs: ms})
    if (events.length === 3) break
  }
  return events.sort((a, b) => a.atMs - b.atMs)
}

// The existing shelf and dry path begin neutral. Neither gesture adds gain or delay.
// The audio clock performs the entire release, including while the browser is hidden.
export function scheduleShowGesture(deck, event, when, rate = 1) {
  const length = (event.endMs - event.atMs) / (1000 * rate)
  const lift = event.kind === "bass_lift"
  const param = lift ? deck.bass.gain : deck.dry.gain
  const neutral = lift ? 0 : 1
  const envelope = lift
    ? [[0, 0], [.67, -6], [.88, -6], [1, 0]]
    : [[0, 1], [.05, .71], [.16, .71], [.23, 1], [.5, 1], [.55, .71], [.66, .71], [.73, 1], [1, 1]]
  param.setValueAtTime(neutral, when)
  for (const [fraction, value] of envelope.slice(1)) param.linearRampToValueAtTime(value, when + fraction * length)
  return now => {
    // Holding a ramp before erasing its target prevents a jump back to the previous breakpoint.
    const current = param.value
    if (param.cancelAndHoldAtTime) param.cancelAndHoldAtTime(now)
    else {
      param.cancelScheduledValues(now)
      param.setValueAtTime(current, now)
    }
    param.linearRampToValueAtTime(neutral, now + .012)
  }
}

function overlapsRepeat(event, move) {
  return move && event.atMs < (move.protectUntilMs ?? move.landMs) && move.fromMs < event.endMs
}

// A sounding Repete or Tremolo owns the dry: writing it would play the record over its own loop.
const dryTaken = deck => DRY_FX.some(kind => deck.fx?.state(kind) === "on")

export function createShow(ctx, transport, audioFor, onSettled) {
  let armed = false, timer, track = null, plan = null, plannedBpm, run = null
  const history = new Map(), skipped = new Set()

  // Returns the run an interruption eased back to neutral: whoever settles the deck's params in
  // the same task erases that ramp, and has to release it again.
  function finish(interrupt = false) {
    if (!run) return
    const {event, when, end, deck, release} = run
    const now = ctx.currentTime
    const pos = deck.positionMs()
    const expected = event.atMs + (now - when) * 1000 * run.rate
    const followsRecord = !deck.seeking() && Math.abs(pos - expected) <= 150
    if (now >= when && pos >= event.atMs && followsRecord) run.heard = true
    let status, released
    if (now >= end && pos >= event.endMs && followsRecord) {
      status = "played"
    } else if (interrupt) {
      if (event.kind === "bass_lift" || !dryTaken(deck)) {
        release(now)
        released = run
      }
      if (run.heard) status = "interrupted"
      else skipped.add(event.id)
    } else return
    const {title, trackId} = run
    run = null
    if (status) {
      const settled = {...event, status}
      history.set(event.id, settled)
      onSettled?.({...settled, deck: deck.id, trackId, title})
    }
    return released
  }

  function cancel(deck) {
    if (run && (!deck || deck === run.deck)) return finish(true)
  }

  function bind(deck) {
    if (track === (deck?.showTrack ?? null)) return
    cancel()
    track = deck?.showTrack ?? null
    plan = null
    history.clear()
    skipped.clear()
  }

  function tick() {
    if (!armed) return
    const {deck, ready, neutral, until} = transport(true)
    bind(deck)
    if (!track) return
    // The tempo of a freshly imported record can arrive while it plays.
    if (!plan || plannedBpm !== track.bpm) {
      const audio = audioFor(track.id)
      if (!audio) return
      plan = planShow(track, audio)
      plannedBpm = track.bpm
    }
    const pos = deck.positionMs(), rate = deck.playbackRate, now = ctx.currentTime
    if (run) {
      const expected = run.event.atMs + (now - run.when) * 1000 * run.rate
      if (!ready || rate !== run.rate || Math.abs(pos - expected) > 150 || run.event.endMs > until) cancel()
      else finish()
    }
    if (run || !ready || !neutral || dryTaken(deck) || !(rate > 0) || history.size === 3) return
    const event = plan.find(e => !history.has(e.id) && !skipped.has(e.id) &&
      e.endMs <= until && e.atMs >= pos && (e.atMs - pos) / rate <= 400)
    if (!event || overlapsRepeat(event, deck.fx?.repeatReservation())) return
    const when = deck.cueClock(event.atMs / 1000) ?? now + (event.atMs - pos) / (1000 * rate)
    if (when < now) return
    const end = when + (event.endMs - event.atMs) / (1000 * rate)
    const release = scheduleShowGesture(deck, event, when, rate)
    run = {deck, event, rate, when, end, release, trackId: track.id, title: deck.title}
  }

  return {
    tick,
    cancel,
    overlaps(deck, move) {
      return run?.deck === deck && overlapsRepeat(run.event, move)
    },
    markersChanged(deck) {
      if (deck?.showTrack !== track) return
      const audio = armed && audioFor(track.id)
      plan = audio ? planShow(track, audio) : null
      if (run && !plan?.some(e => e.id === run.event.id && e.kind === run.event.kind && e.atMs === run.event.atMs)) cancel()
      tick()
    },
    setArmed(value) {
      if (armed === value) return
      clearInterval(timer)
      cancel()
      armed = value
      if (armed) {
        tick()
        timer = setInterval(tick, 80)
      }
    },
    snapshot() {
      const {deck, until} = transport(false)
      bind(deck)
      const positionMs = deck?.positionMs() ?? 0
      const events = [...history.values()]
      for (const event of (armed ? plan : null) || []) {
        if (events.length === 3) break
        if (history.has(event.id) || skipped.has(event.id) || event.endMs > until) continue
        const scheduled = run?.event.id === event.id
        if (!scheduled && (event.atMs < positionMs || overlapsRepeat(event, deck.fx?.repeatReservation()))) continue
        const active = scheduled && ctx.currentTime >= run.when && positionMs >= event.atMs
        events.push({...event, status: active ? "active" : "upcoming"})
      }
      return {
        armed, trackId: track?.id ?? null, positionMs,
        awaitingAudio: armed && !!track && !plan,
        events: events.sort((a, b) => a.atMs - b.atMs)
      }
    }
  }
}
