// Random nights on the engine of ONE tree, with everything it does written down: each AudioParam
// automation call and its time, each media call, each connection, each event, and the engine's
// answers ten times a second. engine_diff.sh plays the same nights on two trees and compares.
import {writeFileSync} from "node:fs"
import test from "node:test"
import {ear} from "./ear.mjs"
import {decode} from "../js/support/decoded_records.mjs"
const {ROOT, OUT} = process.env, FIRST = Number(process.env.FIRST), COUNT = Number(process.env.COUNT), STEPS = Number(process.env.STEPS || 40)
const {loadPeaks} = await import(`${ROOT}/assets/js/dj/waveform.js`)
const {engineRig} = await import(`${ROOT}/test/js/support/sim_rig.mjs`)
const {SimParam, SimNode} = await import(`${ROOT}/test/js/support/sim_audio.mjs`)
const LENGTH_S = 30, TICK_MS = 10, KINDS = ["mixed", "breather", "hands", "decoded"]
const TYPES = ["cut", "fade", "crossfade", "echo", "filter", "bass_swap", "brake", "lowpass", "scratch_cut", "spinback", "chirp", "transform", "scribble"]
let T = () => {}, nodes = 0, shared = new Map()
// Nodes are named by their order in this night. One from an earlier night has no fixed number:
// a night that ended differently on one tree would rename it in every night after.
const label = id => {
  if (id > nodes) return id - nodes
  if (!shared.has(id)) shared.set(id, `shared${shared.size}`)
  return shared.get(id)
}
// The audio clock goes on from one night to the next: times count from the start of this one.
let ctx = null, startS = 0
const TIME_AT = {setValueAtTime: 1, linearRampToValueAtTime: 1, exponentialRampToValueAtTime: 1, setTargetAtTime: 1, cancelScheduledValues: 0}
for (const [method, at] of Object.entries(TIME_AT)) {
  const real = SimParam.prototype[method]
  SimParam.prototype[method] = function (...args) {
    const said = args.map((arg, i) => typeof arg !== "number" ? String(arg) : i === at ? +(arg - startS).toFixed(6) : arg)
    T("P", this.name.replace(/#(\d+)/, (_, n) => "#" + label(+n)), method, ...said)
    return real.apply(this, args)
  }
}
for (const m of ["connect", "disconnect"]) { const f = SimNode.prototype[m]; SimNode.prototype[m] = function (d, ...x) { T("N", m, label(this.id), d?.id == null ? String(d) : label(d.id)); return f.call(this, d, ...x) } }
const dice = seed => { let x = Math.imul(seed, 0x9e3779b9) >>> 0 || 1
  const next = () => { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; return (x >>> 0) / 2 ** 32 }
  return {next, pick: l => l[Math.floor(next() * l.length)]} }
globalThis.AudioWorkletNode = class extends SimNode {
  constructor(ctx, name) { super(ctx, "worklet"); this.port = {close() {}, postMessage: m => {
    T("W", name, m?.type, m?.token ?? "", m?.position ?? "", m?.start ?? "", m?.end ?? "")
    if (m?.type === "pattern" && m.token != null) setTimeout(() => this.port.onmessage?.({data: {type: "finished", token: m.token}}), (m.end - m.start) * 1000)
  }} }
}
for (let seed = FIRST; seed < FIRST + COUNT; seed++) test(`${seed}`, async t => {
  const kind = KINDS[seed % 4], {next, pick} = dice(seed), out = [], plans = {}, waiting = []
  const decoded = kind === "decoded"
  let drops = 0, entries = 0
  let engine, armed = null, rig, step = "start"
  const clean = v => JSON.stringify(v, (k, x) => typeof x === "function" ? "fn" : x instanceof SimNode ? "node" : x)
  T = (...a) => out.push(a.join(" "))
  const sharedNodes = new SimNode({nodes: new Set()}, "probe").id; nodes = sharedNodes; shared = new Map()
  t.after(() => { T = () => {} })
  const record = n => ({id: decoded ? `d${seed}:${n}` : `r${n}`, src: `r${n}`, title: `r${n}`, duration_ms: LENGTH_S * 1000, bpm: n % 4 ? 90 + n * 5 : null, markers: []})
  const after = id => Number(id.slice(decoded ? id.indexOf(":") + 1 : 1)) % 9 + 1
  const plan = () => { const type = pick(TYPES), late = LENGTH_S * 1000
    const rest = [{type: pick(["echo", "fade", "cut"]), enabled: true, breather: true, from_ms: late - 6_000, to_ms: pick([0, 500]), gap_ms: pick([0, 1500, 3000])},
      {type: "cut", enabled: true, finish_at_end: true, ending_gap_ms: pick([300, 500]), from_ms: late, to_ms: 0, pair_rest: next() < .5, reason: "x"}]
    return pick(kind === "breather" ? rest : [{type, enabled: true, from_ms: late - pick([8_000, 12_000]), to_ms: pick([0, 1_200, 4_000]), reason: "tempo"},
      {type, enabled: true, from_ms: late - 9_000, to_ms: 0}, ...rest, null]) }
  const prepare = track => loadPeaks(track.id, track.src, ctx).catch(() => {})
  const load = (deck, track, options) => {
    const result = engine.loadDeck(deck, track, options)
    if (decoded && result === true) prepare(track)
    return result
  }
  const arm = hint => {
    const r = engine.armHint(hint)
    if (decoded && r) prepare(hint.track)
    T("armHint", hint.track.id, r)
    armed = r === false ? hint : null
  }
  const follow = id => waiting.push({at: Date.now() + 30, hint: {track: record(after(id)), transition: plans[id] ??= plan(), source_track_id: id}})
  const react = {deckStarted: e => follow(e.trackId), transitionStarted: e => {
    if (decoded && ["brake", "scratch_cut", "spinback", "chirp", "transform", "scribble"].includes(e.type)) drops++
    follow(e.toTrackId)
  }, transitionCancelled: e => follow(e.trackId), deckFreed: () => armed && arm(armed)}
  const names = ["deckStarted", "transitionStarted", "transitionCancelled", "transitionSqueezed", "trackEnded", "deckError", "deckFreed", "durationChanged", "loopTooLong", "loopState", "punchApplied", "mixApplied",
    "oneClickFx", "fxReset", "pflState", "cueMode", "xfadePos", "echoState", "handAway", "entryRefused", "planDowngraded", "dropUnavailable", "scratchPulseUnavailable", "scratchReference", "scratchEnded", "programScore", "passageState"]
  const callbacks = Object.fromEntries(names.map(n => [n, e => { T("E", n, clean(e)); react[n]?.(e) }]))
  startS = ctx?.currentTime ?? 100 // where sim_audio.mjs starts it
  rig = await engineRig(t, callbacks); engine = rig.engine; ctx = rig.ctx
  // A browser reads a missing delay as 0. The simulated clock does not, and loses another timer for it.
  const later = globalThis.setTimeout
  globalThis.setTimeout = (fn, ms = 0, ...rest) => later(fn, ms, ...rest)
  if (decoded) decode(t, ctx)
  const heard = ear(engine, rig)
  let frame = null
  globalThis.requestAnimationFrame = fn => { frame = fn; return 1 }
  globalThis.cancelAnimationFrame = () => { frame = null }
  for (const [name, el] of [["a", rig.a], ["b", rig.b]]) {
    el.duration = LENGTH_S
    for (const m of ["play", "pause", "load"]) { const f = el[m]; el[m] = () => { T("M", name, m, el.currentTime); if (m === "play" && el.currentTime >= el.duration) el.currentTime = 0; return f.call(el) } }
    let head = el.currentTime, rate = el.playbackRate
    Object.defineProperty(el, "playbackRate", {get: () => rate, set: v => { T("M", name, "rate", v); rate = v }})
    Object.defineProperty(el, "currentTime", {get: () => head, set: v => { if (!el.quiet) T("M", name, "seek", v); head = v }})
  }
  const live = () => engine.decks[engine.snapshot().activeDeck] || engine.decks.a, idle = () => engine.decks[live().id === "a" ? "b" : "a"]
  const look = () => T("S", clean(engine.snapshot()), engine.programDeck(), engine.sessionDeck(), engine.firePointMs(), engine.awaitingNextLoad?.(),
    ...["a", "b"].map(d => { const k = engine.decks[d]; return [k.positionMs(), k.audible(), k.gain.gain.value, k.dry.gain.value, k._cued, k._seekGuard, k.waitForTrackEnd].join(",") }))
  const run = async ms => { for (let at = 0; at < ms; at += TICK_MS) {
    for (const el of [rig.a, rig.b]) { if (el.paused || el.ended) continue
      el.quiet = true; el.currentTime = Math.min(el.currentTime + el.playbackRate * TICK_MS / 1000, LENGTH_S); el.quiet = false
      if (el.currentTime >= LENGTH_S) { el.ended = el.paused = true; el.dispatchEvent(new Event("ended")) } }
    if (decoded && (engine.decks.a.entry || engine.decks.b.entry)) entries++
    rig.ctx.advance(TICK_MS / 1000); t.mock.timers.tick(TICK_MS)
    for (let i = 0; i < 8; i++) await null
    if (at % 50 === 0) T("H", heard())
    if (at % 100) continue
    const paint = frame; frame = null; paint?.(performance.now())
    for (const el of [rig.a, rig.b]) if (!el.paused) el.dispatchEvent(new Event("timeupdate"))
    if (armed) arm(armed)
    while (waiting[0]?.at <= Date.now()) arm(waiting.shift().hint)
    look()
  } }
  const d = () => pick(["a", "b"]), said = r => T("=", clean(r))
  const base = {
    wait: () => {},
    listen: () => {},
    fire: () => said(engine.fireManual(pick(TYPES))),
    fire2: () => said(engine.fireManual(pick(TYPES))),
    now: () => said(engine.fireHint()),
    cancel: () => said(engine.cancelTransition()),
    later: () => said(engine.postponeFire(pick([2_000, 10_000]))),
    jump: () => engine.cueTo(live().id, pick([2, 8, 15, 20, 27]) * 1000),
    jogLive: () => { const {id} = live(); engine.jogTouch(id, true); engine.jogTurn(id, .2); return () => engine.jogTouch(id, false) },
    jogIdle: () => { const {id} = idle(); engine.jogTouch(id, true); engine.jogTurn(id, .2); return () => engine.jogTouch(id, false) },
    cueIdle: () => { const {id} = idle(); engine.cueButton(id, true); return () => engine.cueButton(id, false) },
    sync: () => engine.sync(d()),
    curve: () => engine.setCrossfaderCurve(pick(["smooth", "sharp"])),
    length: () => engine.setTransitionLength(pick([2, 5, 8, 12])),
    load: () => said(load(idle().id, record(1 + Math.floor(next() * 9)))),
    loop: () => { const {id} = live(); engine.beatLoop(id, pick([1, 2, 4])); return () => engine.loopControl(id, "toggle") }}
  // Seed 5015: Radio's 4200 Hz measurement exceeds Nyquist on the decoded 8 kHz fixture.
  const effects = ["eco", "repete", "radio", "tremolo", "varredura", "subida"].filter(fx => !decoded || fx !== "radio")
  const hands = {
    playLive: () => engine.playPause(live().id),
    playIdle: () => engine.playPause(idle().id),
    playIdle2: () => engine.playPause(idle().id),
    cueLive: () => { const {id} = live(); engine.cueButton(id, true); return () => engine.cueButton(id, false) },
    autoOff: () => { engine.setAuto(false); return () => engine.setAuto(true) },
    room: () => { engine.setRoomOutputAvailable(false); return () => engine.setRoomOutputAvailable(true) },
    clear: () => engine.clearHint(),
    eject: () => said(engine.eject(idle().id)),
    xf: () => engine.setCrossfader(pick([0, .2, .5, .8, 1])),
    level: () => engine.setDeckLevel(d(), pick([.4, 1])),
    filter: () => engine.setFilter(d(), pick([-.5, 0, .5])),
    echo: () => engine.setEchoSend(d(), pick([0, .5])),
    autoplay: () => said(load(d(), record(1 + Math.floor(next() * 9)), {autoplay: true, atMs: pick([0, 3000])})),
    stop: () => { if (next() < .3) engine.stopAll(); else engine.pauseAll() },
    error: () => { const el = pick([rig.a, rig.b]); if (next() < .4) { el.error = {code: 3}; el.dispatchEvent(new Event("error")); el.error = null } },
    vinyl: () => engine.setVinylMode(d(), next() < .5),
    rate: () => engine.setRate(d(), pick([.96, 1, 1.04])),
    scratch: () => { const {id} = idle(); said(engine.startAutoScratch(id, "baby")); return () => engine.stopAutoScratch(id) },
    fx: () => said(engine.oneClickFx(live().id, pick(effects), {}))}
  const breathers = {later2: base.later, now2: base.now, cancel2: base.cancel, room2: hands.room, playLive2: hands.playLive, clear2: hands.clear,
    late: () => { const el = live().el; el.currentTime = LENGTH_S - pick([.3, 3, 5]) },
    late2: () => { const el = live().el; el.currentTime = LENGTH_S - pick([.3, 3, 5]) }}
  const acts = {mixed: base, breather: {...base, ...breathers}, hands: {...base, ...hands}, decoded: {...base, ...hands, ...breathers}}[kind], keys = Object.keys(acts)
  let crash = null
  try {
    engine.setCrossfaderCurve("smooth"); engine.setTransitionLength(8)
    engine.setAuto(true); load("a", record(1), {autoplay: true}); await run(300)
    for (let i = 0; i < STEPS; i++) {
      step = pick(keys); T("#", i, step, Date.now())
      const release = acts[step](); await run(pick([100, 300, 900, 2_500]))
      if (typeof release === "function") { T("#", i, "release"); release() }
      await run(pick([200, 1_000, 4_000, 9_000]))
      if (!engine.sessionDeck()) { T("#", i, "restart"); load(idle().id, record(1 + Math.floor(next() * 9)), {autoplay: true}); await run(200) }
    }
  } catch (e) { crash = e; T("CRASH", step, String(e)) }
  if (decoded) T("decoded", drops, entries)
  T = () => {}
  writeFileSync(`${OUT}/${seed}.txt`, out.join("\n"))
  if (crash) console.error(`night ${seed}, ${step}: ${crash.stack.split("\n").slice(0, 3).join(" ")}`)
})
