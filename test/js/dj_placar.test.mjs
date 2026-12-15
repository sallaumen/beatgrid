import assert from "node:assert/strict"
import test from "node:test"
import {audioClock} from "./fixtures/audio_clock.mjs"
import {createOneClickFx} from "../../assets/js/dj/one_click_fx.js"
import {CRITERIA, MAX_LANCES, airClock, createPlacar, criteriaText, effectLance, effectScorer, passageLance, saldoLine} from "../../assets/js/dj/placar.js"

const metric = (id, state, value, finding = id) => ({id, state, value, finding})
const steady = [metric("pulse", "good", "ok"), metric("level", "good", "Variação de 1 dB"), metric("headroom", "good", "ok")]
const names = {name: "Xfade", from: "Asa Branca", to: "Sabiá"}

test("a clean transition scores two, a good one one, a poor one loses a point", () => {
  assert.deepEqual(passageLance({score: 90, metrics: steady, summary: "Pulso e nível semelhantes"}, names),
    {source: "Troca", points: 2, reason: "Xfade: Pulso e nível semelhantes", where: "Asa Branca → Sabiá"})
  assert.equal(passageLance({score: 75, metrics: steady, summary: "x"}, names).points, 1)
  assert.equal(passageLance({score: 60, metrics: steady, summary: "x"}, names), null, "an ordinary change is no lance")
  assert.equal(passageLance({score: 40, metrics: steady, summary: "x"}, names).points, -1)
  assert.equal(passageLance({score: null, metrics: steady, summary: "x"}, names), null, "unmeasured: nothing to say")
})

test("silence and volume are what the floor feels, so they come before the score", () => {
  const silent = [metric("pulse", "good", "ok"), metric("level", "poor", "Entrada em silêncio", "silent_entry"), metric("headroom", "good", "ok")]
  assert.deepEqual(passageLance({score: 95, metrics: silent, summary: "x"}, names),
    {source: "Silêncio", points: CRITERIA.silencio.points, reason: "Entrada em silêncio", where: "Asa Branca → Sabiá"})
  const peak = [metric("pulse", "good", "ok"), metric("level", "good", "ok"), metric("headroom", "poor", "Pico acima da margem")]
  assert.deepEqual(passageLance({score: 65, metrics: peak, summary: "x"}, names).source, "Volume")
  const drift = [metric("pulse", "poor", "Andamentos diferentes antes e depois", "tempo"), metric("level", "good", "ok"), metric("headroom", "good", "ok")]
  assert.deepEqual(passageLance({score: 60, metrics: drift, summary: "x"}, names),
    {source: "Troca", points: -2, reason: "Xfade: andamentos diferentes antes e depois", where: "Asa Branca → Sabiá"})
})

// The real effect engine on a fake audio graph: what it reports is what the Placar scores.
class Param { value = 0; cancelScheduledValues() {} setValueAtTime() {} linearRampToValueAtTime() {} setTargetAtTime() {} exponentialRampToValueAtTime() {} }
class Node { constructor() { for (const n of ["gain", "frequency", "delayTime", "threshold", "ratio", "Q", "pan"]) this[n] = new Param() } connect() {} disconnect() {} }
const line = (ms, end, gap, label) => ({ms, end_ms: end, ...(gap == null ? {} : {voice_end_ms: end, gap_ms: gap}), label})

function booth(t, origin = () => "hand") {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const ctx = {currentTime: 100, sampleRate: 8000, createBuffer: (c, l) => ({getChannelData: () => new Float32Array(l)})}
  for (const make of ["Gain", "BiquadFilter", "Delay", "DynamicsCompressor", "WaveShaper", "Convolver", "StereoPanner"]) ctx[`create${make}`] = () => new Node()
  const advance = audioClock(ctx)
  const deck = {id: "a", loadToken: 1, bpm: 120, durationMs: 240_000, position: 0, playbackRate: 1, controls: {filter: 0},
    hpf: new Node(), lpf: new Node(), toneTreble: new Node(), remixOutput: new Node(), analyser: new Node(), input: new Node(), voice: new Node(),
    audible: () => true, positionMs() { return this.position }}
  const score = effectScorer(() => ctx.currentTime * 1000)
  const lances = [], states = []
  const fx = createOneClickFx(ctx, deck, (name, report) => {
    states.push(`${report.kind} ${report.state}`)
    // As the booth hook does: who armed it comes from the pad, the title from the deck.
    const lance = score({...report, origin: origin()}, {title: "Sabiá", positionMs: report.startMs})
    if (lance) lances.push(lance)
  }, () => ({db: 0, peaks: []}))
  const run = ms => { for (let done = 0; done < ms; done += 50) { deck.position += 50; advance(50); t.mock.timers.tick(50) } }
  return {fx, deck, lances, states, run}
}

// 120 BPM, one beat = 500 ms: the line stops at 20 s and the voice rests four beats.
const rested = [line(18_000, 20_000, 2_000, "luz no salão")]

test("a hand throw scores when it has rung to its end, not when the engine schedules it", t => {
  const {fx, deck, lances, states, run} = booth(t)
  deck.position = 17_000
  assert.equal(fx.fire("salao", {lyrics: rested}).state, "armed")
  run(3_000)
  assert.equal(states.at(-1), "salao on")
  assert.deepEqual(lances, [], "sounding is not yet a lance")
  run(20_000)
  assert.equal(states.at(-1), "salao off")
  assert.deepEqual(lances, [{source: "Efeito", points: CRITERIA.efeito.points,
    reason: "Salão no respiro depois da linha “luz no salão”", where: "Sabiá 0:19"}])
})

test("a throw cancelled while it sounds, or moved by a seek, is no lance", t => {
  const {fx, deck, lances, states, run} = booth(t)
  deck.position = 17_000
  fx.fire("eco", {lyrics: rested})
  run(2_700)
  assert.equal(states.at(-1), "eco on")
  fx.fire("eco", {lyrics: rested}) // the second press cancels
  assert.equal(states.at(-1), "eco off")
  deck.position = 17_000
  fx.fire("eco", {lyrics: rested})
  run(2_700)
  fx.moved() // a seek stops what was sounding
  fx.fire("salao", {lyrics: rested})
  fx.reset() // a load takes the deck while it is only armed
  run(30_000)
  assert.deepEqual(lances, [])
})

test("Auto's moves are not the DJ's playing: they never score", t => {
  const {fx, deck, lances, states, run} = booth(t, () => "auto")
  deck.position = 17_000
  fx.fire("salao", {lyrics: rested})
  run(25_000)
  assert.ok(states.includes("salao on") && states.at(-1) === "salao off", "it sounded and finished")
  assert.deepEqual(lances, [])
})

test("only a throw the engine placed on the lyric scores: a measured rest or a line's entry", t => {
  const {fx, deck, lances, states, run} = booth(t)
  // No lyrics: the throw takes the next beat, which may be sung over.
  fx.fire("eco", {lyrics: []})
  run(5_000)
  // Whisper's own line end, never refined: nobody measured that the voice rests there.
  deck.position = 17_000
  fx.fire("eco", {lyrics: [line(18_000, 20_000, null, "sem medida")]})
  run(8_000)
  // The climb rides the phrase, not the lyric.
  fx.fire("subida", {})
  run(12_000)
  assert.deepEqual(states.filter(state => state.endsWith(" off")), ["eco off", "eco off", "subida off"], "all three sounded and finished")
  assert.deepEqual(lances, [])
  // The radio opens on the entry of a sung line: placed on the lyric.
  deck.position = 40_000
  fx.fire("radio", {lyrics: [line(44_000, 46_000, 1_000, "abre a roda")]})
  run(6_000)
  assert.deepEqual(lances.map(l => [l.points, l.reason]), [[1, "Rádio abriu na entrada da voz “abre a roda”"]])
})

test("a report without a duration still scores on its off, and a stray off scores nothing", () => {
  let at = 0
  const score = effectScorer(() => at)
  const on = {deck: "b", kind: "eco", state: "on", anchor: "voz", gapMs: 800, label: "x", origin: "hand"}
  assert.equal(score({deck: "b", kind: "eco", state: "off"}, {title: "T", positionMs: 0}), null)
  assert.equal(score(on, {title: "T", positionMs: 1_000}), null)
  assert.equal(score({deck: "b", kind: "eco", state: "off"}, {}).points, 1)
  // With a duration, an off that comes before the tail is over is a cancel.
  score({...on, durationMs: 2_000}, {title: "T", positionMs: 1_000})
  at = 1_500
  assert.equal(score({deck: "b", kind: "eco", state: "off"}, {}), null)
  // An origin the booth did not mark (no button, older engine) is the DJ's hand.
  score({...on, origin: undefined, durationMs: 2_000}, {title: "T", positionMs: 1_000})
  at = 3_500
  assert.equal(score({deck: "b", kind: "eco", state: "off"}, {}).source, "Efeito")
})

test("the engine's reason for an off decides, whatever the clock says", () => {
  let at = 0
  const score = effectScorer(() => at)
  const on = {deck: "b", kind: "eco", state: "on", anchor: "voz", gapMs: 800, label: "x", origin: "hand", durationMs: 2_000}
  const off = reason => score({deck: "b", kind: "eco", state: "off", reason}, {})
  // A stalled tab delivers the tail's own timer late or early: "done" is still a finish.
  score(on, {title: "T", positionMs: 1_000})
  at = 900
  assert.equal(off("done").points, 1)
  // A cancel that lands inside the slack of the tail's end is still a cancel.
  for (const reason of ["hand", "moved", "reset", "filter", "gone"]) {
    at = 0
    score(on, {title: "T", positionMs: 1_000})
    at = 1_990
    assert.equal(off(reason), null, reason)
  }
})

const memory = () => {
  const store = new Map()
  return {store, getItem: k => store.get(k) ?? null, setItem: (k, v) => store.set(k, v)}
}

test("the minutes are the time a deck was playing, and the rate waits for a whole minute", () => {
  const storage = memory()
  let clock = 1_000_000
  const placar = createPlacar({storage, now: () => clock})
  placar.start()
  placar.add({source: "Troca", points: 2, reason: "a", where: "x"})
  const tick = (ms, playing) => { clock += ms; placar.air(playing) }
  tick(1_000, true)
  tick(30_000, true) // 30 s on air
  assert.equal(placar.summary().perMinute, null, "under a minute there is no rate")
  tick(1_000, false)
  tick(600_000, false) // ten minutes stopped: the clock ran, the set did not
  tick(1_000, true)
  tick(29_000, true)
  const {minutes, perMinute, saldo} = placar.summary()
  assert.equal(minutes, 1)
  assert.equal(perMinute, saldo)
  tick(8 * 3_600_000, true) // the laptop slept between two samples
  assert.equal(placar.summary().minutes, 2, "one sample adds at most a minute")
  assert.equal(createPlacar({storage, now: () => clock}).summary().minutes, 2, "a reload keeps the minutes on air")
})

test("time on air reads m:ss, with the hours once the set has them", () => {
  assert.deepEqual([0, 28_400, 45 * 60_000 + 12_000, 3 * 3_600_000 + 5 * 60_000 + 9_000].map(airClock), ["0:00", "0:28", "45:12", "3:05:09"])
})

test("the placar adds up saldo and good/bad, and survives a reload", () => {
  const storage = memory()
  let clock = 0
  const placar = createPlacar({storage, now: () => clock})
  placar.start()
  clock = 60_000
  placar.add({source: "Troca", points: 2, reason: "a", where: "x"})
  clock = 120_000
  placar.add({source: "Silêncio", points: -3, reason: "b", where: "y"})
  placar.add(null)
  assert.deepEqual(placar.summary(), {saldo: -1, good: 1, bad: 1, minutes: 0, airMs: 0, perMinute: null, startedAt: 0, base: 0})
  const again = createPlacar({storage, now: () => clock})
  assert.deepEqual(again.lances(), placar.lances(), "a reload mid-set keeps the lances")
  again.clear()
  assert.deepEqual(again.summary().saldo, 0)
})

test("the list keeps the last lances and the totals keep the whole set", () => {
  const storage = memory()
  const placar = createPlacar({storage, now: () => 5})
  for (let i = 0; i < MAX_LANCES + 3; i++) placar.add({source: "Efeito", points: i < 2 ? -1 : 1, reason: `r${i}`, where: "x"})
  assert.equal(placar.lances().length, MAX_LANCES)
  assert.equal(placar.lances()[0].reason, "r3")
  const whole = {saldo: MAX_LANCES - 1, good: MAX_LANCES + 1, bad: 2}
  assert.deepEqual((({saldo, good, bad}) => ({saldo, good, bad}))(placar.summary()), whole)
  const again = createPlacar({storage, now: () => 5}).summary()
  assert.deepEqual({saldo: again.saldo, good: again.good, bad: again.bad, base: again.base}, {...whole, base: -1})
  assert.ok(JSON.parse(storage.store.get("beatgrid:placar")).lances.length <= MAX_LANCES)
})

test("whatever sessionStorage holds, restoring never throws and keeps only paintable lances", () => {
  const good = {source: "Troca", points: 2, reason: "a", where: "x", at: 1_700_000_000_000}
  const lances = [good, null, 7, {source: "Troca", points: 1, reason: "sem hora", where: "x"},
    {...good, at: "ontem"}, {...good, at: 1e300}, {...good, points: "2"}, {...good, points: NaN},
    {...good, source: "Nota"}, {source: "Efeito", points: 1, at: 1_700_000_000_500}]
  for (const saved of ["{", "null", "7", '"x"', "[]", JSON.stringify({lances: "x"}), JSON.stringify({lances, startedAt: "x", airMs: -5, dropped: {saldo: "x"}})]) {
    const storage = memory()
    storage.store.set("beatgrid:placar", saved)
    const placar = createPlacar({storage, now: () => 1_700_000_001_000})
    for (const l of placar.lances()) assert.doesNotThrow(() => new Date(l.at).toISOString())
    assert.ok(Number.isFinite(placar.summary().saldo) && Number.isFinite(placar.summary().minutes), saved)
  }
  const storage = memory()
  storage.store.set("beatgrid:placar", JSON.stringify({lances}))
  const placar = createPlacar({storage})
  assert.deepEqual(placar.lances(), [good, {source: "Efeito", points: 1, reason: "", where: "", at: 1_700_000_000_500}])
  assert.equal(placar.summary().startedAt, good.at, "the line starts at the first lance kept")
})

test("the footer tells the DJ exactly the points the criteria give", () => {
  const text = criteriaText()
  const said = word => Number(text.match(new RegExp(`([+−]\\d+) ${word}|${word} ([+−]\\d+)`)).slice(1).find(Boolean).replace("−", "-"))
  const troca = score => passageLance({score, metrics: steady, summary: "x"}, names).points
  assert.equal(said("limpa"), troca(90))
  assert.equal(said("boa"), troca(75))
  assert.equal(said("ruim"), troca(40))
  const drift = [metric("pulse", "poor", "Andamentos diferentes", "tempo"), steady[1], steady[2]]
  assert.equal(said("pulso quebrado"), passageLance({score: 60, metrics: drift, summary: "x"}, names).points)
  const silent = [steady[0], metric("level", "poor", "Entrada em silêncio", "silent_entry"), steady[2]]
  assert.equal(said("silêncio"), passageLance({score: 95, metrics: silent, summary: "x"}, names).points)
  const peak = [steady[0], steady[1], metric("headroom", "poor", "Pico acima da margem")]
  assert.equal(said("volume"), passageLance({score: 65, metrics: peak, summary: "x"}, names).points)
  const thrown = {kind: "eco", state: "on", anchor: "voz", gapMs: 900, label: "x", origin: "hand"}
  assert.equal(said("na letra"), effectLance(thrown, {title: "T", positionMs: 0}).points)
  // What the last sentence promises: Auto does not score.
  assert.match(text, /Auto e efeito cancelado não pontuam\.$/)
  assert.equal(effectLance({...thrown, origin: "auto"}, {title: "T", positionMs: 0}), null)
})

test("the saldo line steps at each lance across the session", () => {
  const lances = [{at: 25, points: 2}, {at: 75, points: -1}]
  assert.deepEqual(saldoLine(lances, 0, 100).map(p => [p.x, p.y]),
    [[0, 0], [0.25, 0], [0.25, 2], [0.75, 2], [0.75, 1], [1, 1]])
})

test("past the cap the line starts from the saldo of the lances that left the list", () => {
  assert.deepEqual(saldoLine([{at: 50, points: 1}], 0, 100, -3).map(p => [p.x, p.y]), [[0, -3], [0.5, -3], [0.5, -2], [1, -2]])
})
