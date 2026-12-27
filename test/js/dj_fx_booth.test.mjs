import assert from "node:assert/strict"
import test from "node:test"
import {gridPhase, mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {FX_SETTINGS_KEY, setLevel} from "../../assets/js/dj/fx_settings.js"

class El extends EventTarget {
  constructor(attrs = {}, children = []) {
    super()
    this.dataset = {}
    this.attrs = {...attrs}
    this.children = children
    this.textContent = ""
    this.offsetWidth = 1
    const props = {}
    this.style = {setProperty: (k, v) => { props[k] = v }, get: k => props[k]}
  }
  getAttribute(name) { return this.attrs[name] }
  setAttribute(name, value) { this.attrs[name] = value }
  click() { this.dispatchEvent(Object.assign(new Event("click"), {})) }
  querySelectorAll(selector) {
    const key = selector.slice(1, -1) // "[data-x]" → "data-x"
    return this.children.filter(child => child.attrs[key] !== undefined)
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] || null }
}

// level: the sensitivity the booth starts at (as if remembered). The voice-only Baixa keeps
// the throw mechanics on their own; the remix levels add the band and its beds.
function booth(t, {lyrics = [], bpm = 120, storage = new Map(), level = null} = {}) {
  if (level) storage.set(FX_SETTINGS_KEY, JSON.stringify({level}))
  try {
    t.mock.timers.enable({apis: ["setTimeout", "setInterval"]})
  } catch { /* a second booth in the same test shares the clock */ }
  // FX Auto in the header: one switch for both decks.
  const ids = {"dj-fxauto": new El()}
  for (const d of ["a", "b"]) {
    const buttons = ["eco", "salao", "radio"].map(kind => {
      const button = new El({"data-throw": "", "aria-label": `${kind} no deck ${d.toUpperCase()}`})
      button.dataset.throw = kind
      button.dataset.name = {eco: "Eco voz", salao: "Salão", radio: "Rádio"}[kind]
      return (ids[`dj-throw-${d}-${kind}`] = button)
    })
    ids[`dj-throws-${d}`] = new El({}, buttons)
    ids[`dj-copilot-count-${d}`] = new El()
    ids[`dj-fxfeed-${d}`] = new El()
    ids[`dj-now-auto-${d}`] = new El()
    ids[`dj-now-hand-${d}`] = new El()
    const marks = [1, 2, 3, 4].map(n => Object.assign(new El({"data-mark": ""}), {dataset: {mark: String(n), on: "false"}}))
    ids[`dj-fxring-${d}`] = new El({}, [...marks, new El({"data-tail": ""})])
    const cells = [1, 2, 4, 8, 16].map(n => Object.assign(new El({"data-beats": ""}), {dataset: {beats: String(n)}}))
    ids[`dj-blocks-${d}`] = Object.assign(new El({}, [new El({"data-blocks-title": ""}), ...cells]), {hidden: true})
  }
  const calls = []
  const decks = {
    a: {bpm, loadToken: 1, playing: true, position: 0, audible() { return this.playing }, positionMs() { return this.position }},
    b: {bpm, loadToken: 1, playing: false, position: 0, audible() { return this.playing }, positionMs() { return this.position }},
  }
  let answer = {ok: true, state: "armed"}
  // The engine's contract, scripted: an accepted move of Auto's is reported "armed" with its
  // id inside the call. What happens next (on, off) each test says itself; the real engine
  // under the booth is test/js/dj_fx_pilot.test.mjs.
  const engine = {decks, programDeck: () => ["a", "b"].find(d => decks[d].audible()) ?? null, snapshot: () => ({activeDeck: "a"}),
    oneClickFx: (d, kind, context) => {
      calls.push({d, kind, context})
      const {move} = context
      if (answer.ok && move) {
        fx.event({deck: d, kind, state: "armed", startMs: move.fromMs, endMs: move.landMs, moveId: move.id,
          plan: {beatMs: 500, repeats: [], tailEndMs: move.landMs}})
      }
      return answer
    }}
  const tracks = {a: {id: "t1", lyrics, markers: [{type: "intro", ms: 250}]}, b: null}
  const fx = mountFxBooth({engine, doc: {getElementById: id => ids[id] || null}, track: d => tracks[d], seeds: () => 1,
    accents: {a: "#8b7bf0", b: "#2d9cff"}, log: () => {},
    storage: {getItem: k => storage.get(k) ?? null, setItem: (k, v) => storage.set(k, v)}})
  t.after(() => fx.destroy())
  const feed = d => ids[`dj-fxfeed-${d}`]
  return {fx, ids, calls, feed, decks, tracks, storage, engine, refuse: reason => { answer = {ok: false, reason} },
    tick: ms => t.mock.timers.tick(ms)}
}

test("the grid phase is the intro marker, else the first non-outro mark, on the nearest tracked beat", () => {
  assert.equal(gridPhase({markers: [{type: "cue", ms: 900}, {type: "intro", ms: 400}]}), 400)
  assert.equal(gridPhase({markers: [{type: "outro", ms: 50}, {type: "cue", ms: 900}]}), 900)
  assert.equal(gridPhase(null), 0)
  // With the beats the analyzer tracked, the grid starts on the beat nearest that mark.
  assert.equal(gridPhase({markers: [{type: "intro", ms: 400}], beats: [130, 769, 1408]}), 130)
  assert.equal(gridPhase({markers: [{type: "intro", ms: 600}], beats: [130, 769, 1408]}), 769)
  assert.equal(gridPhase({markers: [], beats: [130, 769]}), 130)
  assert.equal(gridPhase({markers: [{type: "intro", ms: 400}], beats: []}), 400, "no beats tracked: the mark")
})

test("a record with tracked beats hands them to the engine with its grid", t => {
  const lyrics = [{ms: 1000, end_ms: 2000, label: "vem"}]
  const {ids, calls, tracks} = booth(t, {lyrics})
  tracks.a.beats = [130, 645, 1160, 1675]
  ids["dj-throw-a-eco"].click()
  assert.deepEqual(calls, [{d: "a", kind: "eco", context: {lyrics, gridPhaseMs: 130, beatTimes: [130, 645, 1160, 1675]}}])
})

test("a throw button asks the engine with the deck's lyrics and grid; a refusal flashes and explains by the pads", t => {
  const lyrics = [{ms: 1000, end_ms: 2000, label: "vem"}]
  const {ids, calls, feed, refuse, tick} = booth(t, {lyrics})
  ids["dj-throw-a-eco"].click()
  assert.deepEqual(calls, [{d: "a", kind: "eco", context: {lyrics, gridPhaseMs: 250}}])
  refuse("sem-vao")
  const room = ids["dj-throw-a-salao"]
  room.click()
  assert.equal(room.dataset.state, "refused")
  assert.match(feed("a").textContent, /^Salão: nenhuma linha deixa 1,5 s de pausa nos próximos 32 tempos · nenhuma até o fim/)
  assert.equal(feed("a").dataset.tone, "refused")
  assert.equal(feed("a").dataset.show, "true")
  assert.equal(feed("b").textContent, "", "the other deck's feed stays quiet")
  tick(600)
  assert.equal(room.dataset.state, "off")
  assert.equal(feed("a").getAttribute("title"), feed("a").textContent, "the whole reason is in the title when two lines cut it")
  tick(6_000)
  assert.equal(feed("a").dataset.show, "true", "a long reason stays longer")
  tick(3_000)
  assert.equal(feed("a").dataset.show, "false", "the line leaves on its own")
})

test("a refusal names where the next usable rest is", t => {
  // 120 BPM: a beat is 500 ms; the rest after 0:40 is long enough for Eco and Salão.
  const lyrics = [{ms: 39_000, end_ms: 40_000, voice_end_ms: 40_000, gap_ms: 2_000, label: "longe"}]
  const {ids, feed, refuse} = booth(t, {lyrics})
  refuse("sem-vao")
  ids["dj-throw-a-eco"].click()
  assert.match(feed("a").textContent, /^Eco voz: nenhuma linha deixa 1 tempo de pausa .* a próxima pausa que serve é em 0:40$/)
  refuse("parado")
  ids["dj-throw-a-radio"].click()
  assert.equal(feed("a").textContent, "Rádio: toque o deck para armar")
})

test("the engine's reports drive the button and what the wave draws", t => {
  const {fx, ids} = booth(t)
  const plan = {beatMs: 500, feedback: 0.4, repeats: [{atMs: 2500, endMs: 2750, level: 1}], duckAtMs: null, tailEndMs: 2750}
  fx.event({deck: "a", kind: "eco", state: "armed", waitMs: 1200, startMs: 2000, endMs: 2250, plan})
  const echo = ids["dj-throw-a-eco"]
  assert.equal(echo.dataset.state, "armed")
  assert.equal(echo.getAttribute("aria-pressed"), "true")
  assert.equal(echo.style.get("--throw-progress"), "0")
  assert.ok(fx.wave("a").throwShapes.some(s => s.role === "repeat" && s.outline))
  fx.event({deck: "a", kind: "eco", state: "on", durationMs: 900, startMs: 2000, endMs: 2250, plan})
  assert.ok(fx.wave("a").throwShapes.some(s => s.role === "repeat" && !s.outline))
  fx.event({deck: "a", kind: "eco", state: "off"})
  assert.equal(echo.getAttribute("aria-pressed"), "false")
  assert.deepEqual(fx.wave("a").throwShapes, [])
})

test("suggestion marks follow the deck's tempo and are rebuilt only when lyrics or tempo change", t => {
  const lyrics = [{ms: 0, end_ms: 900, voice_end_ms: 1000, gap_ms: 1200, label: "x"}]
  const {fx, decks, tracks} = booth(t, {lyrics})
  const first = fx.wave("a").suggestions
  assert.deepEqual(first, [{atMs: 1000, beats: 2.4, auto: false}])
  assert.equal(fx.wave("a").suggestions, first, "the same array while nothing changed")
  decks.a.bpm = 60
  assert.deepEqual(fx.wave("a").suggestions, [{atMs: 1000, beats: 1.2, auto: false}])
  tracks.a = {...tracks.a, lyrics: []}
  assert.deepEqual(fx.wave("a").suggestions, [])
})

test("the jog ring charges toward the word, then drains with the tail", t => {
  const {fx, ids} = booth(t)
  const plan = {beatMs: 500, repeats: [], tailEndMs: 4000}
  fx.event({deck: "a", kind: "eco", state: "armed", startMs: 2000, endMs: 2250, plan})
  fx.paint("a", 600) // 2.8 beats left: two marks charged
  const ring = ids["dj-fxring-a"]
  assert.equal(ring.dataset.mode, "count")
  assert.deepEqual(ring.children.slice(0, 4).map(m => m.dataset.on), ["true", "true", "false", "false"])
  fx.event({deck: "a", kind: "eco", state: "on", startMs: 2000, endMs: 2250, plan})
  fx.paint("a", 3000)
  assert.equal(ring.dataset.mode, "tail")
  assert.equal(ring.children[4].style.strokeDashoffset, "50")
})

test("Auto spends its budget per load on fitting rests, marks its own throws, and a reload refills it", t => {
  const lyrics = [17_000, 21_000, 25_000, 29_000, 33_000].map((end, i) =>
    ({ms: end - 2000, end_ms: end, voice_end_ms: end, gap_ms: 1_500, label: `linha ${i}`}))
  const {fx, ids, calls, decks, tick} = booth(t, {lyrics, level: "baixa"})
  ids["dj-fxauto"].click()
  assert.equal(ids["dj-fxauto"].getAttribute("aria-pressed"), "true")
  // A two-beat catch rings a second longer than the old half-beat throw, into the next line's
  // catch: of five lines four seconds apart the roteiro keeps every other one.
  assert.equal(ids["dj-copilot-count-a"].textContent, "0 de 3")
  assert.equal(ids["dj-copilot-count-b"].dataset.on, "true", "one switch: the other deck's tally is on too")
  decks.a.position = 14_000
  tick(400)
  assert.deepEqual(calls.map(c => [c.kind, c.context.lyrics[0].label]), [["eco", "linha 0"]])
  assert.deepEqual(calls[0].context.move, {id: "voz@0", fromMs: 16_000, landMs: 17_000, label: "linha 0", rest: {fromMs: 17_000, toMs: 18_500, nextVoiceMs: 19_000}},
    "the engine gets the planned move, from the two beats of words the echo catches, so its reports carry the id")
  const plan = {beatMs: 500, repeats: [], tailEndMs: 17_000}
  assert.equal(ids["dj-throw-a-eco"].dataset.origin, "auto")
  assert.equal(ids["dj-copilot-count-a"].textContent, "0 de 3", "an armed throw costs nothing until it sounds")
  tick(400)
  assert.equal(calls.length, 1, "nothing new while one is live")
  fx.event({deck: "a", kind: "eco", state: "on", startMs: 16_000, endMs: 17_062.5, moveId: "voz@0", plan})
  assert.equal(ids["dj-copilot-count-a"].textContent, "1 de 3")
  fx.event({deck: "a", kind: "eco", state: "off", moveId: "voz@0", reason: "done"})
  decks.a.loadToken++
  tick(400)
  assert.equal(ids["dj-copilot-count-a"].textContent, "0 de 3", "a new load refills the budget before arming again")
  assert.equal(calls.at(-1).context.lyrics[0].label, "linha 0")
  assert.equal(decks.b.audible(), false)
  assert.ok(calls.every(c => c.d === "a"), "a stopped deck is never armed")
})

test("Auto says by the pads what it armed and what it had to skip", t => {
  const lyrics = [17_000, 21_000, 25_000].map((end, i) =>
    ({ms: end - 2000, end_ms: end, voice_end_ms: end, gap_ms: 1_500, label: `linha ${i}`}))
  const {fx, ids, feed, decks, refuse, tick} = booth(t, {lyrics, level: "baixa"})
  ids["dj-fxauto"].click()
  decks.a.position = 14_000
  tick(400)
  // The load and the first move fell in one pass: both stay, one line each.
  assert.equal(feed("a").textContent, "FX Auto: roteiro com 2 na voz (sensibilidade baixa)\nFX Auto armou Eco voz · “linha 0”")
  assert.equal(feed("a").dataset.stack, "true")
  assert.equal(feed("a").dataset.tone, "auto")
  // Line 1 opens while line 0's two-beat echo still rings: Auto tries line 2, the last sung, with Salão.
  fx.event({deck: "a", kind: "eco", state: "off", moveId: "voz@0", reason: "done"})
  decks.a.position = 21_500
  refuse("sem-bpm")
  tick(400)
  assert.equal(feed("a").textContent, "FX Auto pulou Salão: faixa sem BPM — marque o BPM na página da faixa · “linha 2”")
  assert.equal(feed("a").dataset.tone, "refused")
})

test("the wait bar follows the deck's position, so a bend or a sync never makes it lie", t => {
  const {fx, ids, decks} = booth(t)
  decks.a.playbackRate = 1
  fx.event({deck: "a", kind: "eco", state: "armed", waitMs: 2_000, startMs: 3_000, endMs: 3_250,
    plan: {beatMs: 500, repeats: [], tailEndMs: 3_250}})
  const echo = ids["dj-throw-a-eco"]
  fx.paint("a", 1_000)
  assert.equal(echo.style.get("--throw-progress"), "0")
  fx.paint("a", 2_500) // however fast the record got here
  assert.equal(echo.style.get("--throw-progress"), "0.75")
  fx.paint("a", 3_400)
  assert.equal(echo.style.get("--throw-progress"), "1")
})

test("Auto gets its budget back for a throw cancelled before it sounded", t => {
  const lyrics = [17_000, 21_000, 25_000].map((end, i) =>
    ({ms: end - 2000, end_ms: end, voice_end_ms: end, gap_ms: 1_500, label: `linha ${i}`}))
  const {fx, ids, decks, tick} = booth(t, {lyrics, level: "baixa"})
  ids["dj-fxauto"].click()
  decks.a.position = 14_000
  tick(400)
  assert.equal(ids["dj-throw-a-eco"].dataset.state, "armed")
  // The engine let it go (a pause, a seek): the move is still ahead, so it still counts.
  fx.event({deck: "a", kind: "eco", state: "off", moveId: "voz@0", reason: "reset"})
  assert.equal(ids["dj-copilot-count-a"].textContent, "0 de 2")
})

test("E, S and R throw on the deck on air; with Shift, on the other one", t => {
  const {fx, calls} = booth(t)
  fx.key("eco")
  fx.key("salao", true)
  fx.key("radio")
  assert.deepEqual(calls.map(c => [c.d, c.kind]), [["a", "eco"], ["b", "salao"], ["a", "radio"]])
})

test("with no deck on air the key goes to the deck that is playing", t => {
  const {fx, calls, decks, engine} = booth(t)
  engine.snapshot = () => ({activeDeck: null})
  decks.a.playing = false
  decks.b.playing = true
  fx.key("eco")
  assert.equal(calls.at(-1).d, "b")
})

test("Auto is remembered for both decks between sessions, and what the booth stored per deck carries over", t => {
  const storage = new Map()
  const stored = () => JSON.parse(storage.get(FX_SETTINGS_KEY))
  const pressed = b => b.ids["dj-fxauto"].getAttribute("aria-pressed")
  const first = booth(t, {storage})
  assert.equal(pressed(first), "false")
  first.ids["dj-fxauto"].click()
  assert.equal(stored().on, true)
  first.fx.destroy()
  const second = booth(t, {storage})
  assert.equal(pressed(second), "true")
  assert.deepEqual(["a", "b"].map(d => second.ids[`dj-copilot-count-${d}`].dataset.on), ["true", "true"], "on for both decks")
  second.ids["dj-fxauto"].click()
  assert.equal(stored().on, false)
  // Before the bandeja: Auto per deck and the night's level, each under its own key.
  const old = booth(t, {storage: new Map([["beatgrid:fx-auto:a", "off"], ["beatgrid:fx-auto:b", "on"], ["beatgrid:fx-auto-level", "alta"]])})
  assert.equal(pressed(old), "true", "either deck had it on: it is on")
  assert.equal(old.fx.settings().level, "alta")
  const off = booth(t, {storage: new Map([["beatgrid:fx-auto:a", "off"], ["beatgrid:fx-auto:b", "off"]])})
  assert.equal(pressed(off), "false")
  // Once the new settings exist the old keys are history.
  const both = booth(t, {storage: new Map([[FX_SETTINGS_KEY, JSON.stringify({on: false, level: "baixa"})], ["beatgrid:fx-auto:a", "on"],
    ["beatgrid:fx-auto-level", "alta"]])})
  assert.deepEqual([pressed(both), both.fx.settings().level], ["false", "baixa"])
})

test("on a breather boundary the deck on air throws Eco voz on its last sung line, with Auto on; a cancel stands", t => {
  const lyrics = [
    {ms: 17_000, end_ms: 20_000, voice_end_ms: 20_100, gap_ms: 2_400, label: "vem dançar"},
    {ms: 24_000, end_ms: 27_000, voice_end_ms: 27_200, label: "luz no salão"},
  ]
  const {fx, calls, decks, engine, tick} = booth(t, {lyrics, level: "baixa"})
  fx.setSettings({...fx.settings(), on: true, mix: {introBeats: 64}})
  decks.a.durationMs = 60_000
  decks.a.position = 23_500
  tick(400)
  assert.deepEqual(calls, [], "not a breather boundary: nothing")
  engine.snapshot = () => ({activeDeck: "a", breatherNext: true})
  tick(400)
  assert.deepEqual(calls.map(c => [c.d, c.kind, c.context.lyrics[0].label]), [["a", "eco", "luz no salão"]])
  assert.equal(calls[0].context.move.id, "fim@1")
  fx.event({deck: "a", kind: "eco", state: "off", moveId: "fim@1", reason: "hand"})
  tick(400)
  assert.equal(calls.length, 1, "the DJ cancelled it: the breather does not arm it again")
})

test("the breather's echo is choreography, not one of Auto's throws", t => {
  // The only line ends inside Auto's intro guard (32 beats): the roteiro is empty, the finale is not.
  const lyrics = [{ms: 9_000, end_ms: 12_000, voice_end_ms: 12_200, label: "luz no salão"}]
  const {fx, ids, calls, decks, engine, tick} = booth(t, {lyrics, level: "baixa"})
  const plan = {beatMs: 500, repeats: [], tailEndMs: 12_500}
  ids["dj-fxauto"].click()
  decks.a.durationMs = 30_000
  decks.a.position = 8_500
  engine.snapshot = () => ({activeDeck: "a", breatherNext: true})
  tick(400)
  assert.deepEqual([calls.at(-1).kind, calls.at(-1).context.move.id], ["eco", "fim@0"])
  assert.equal(ids["dj-throw-a-eco"].dataset.origin, "auto", "marked automatic from the first armed report")
  fx.event({deck: "a", kind: "eco", state: "on", startMs: 11_950, endMs: 12_200, moveId: "fim@0", plan})
  assert.equal(ids["dj-copilot-count-a"].textContent, "0 de 0", "the finale is never in Auto's count")
  assert.equal(ids["dj-throw-a-eco"].dataset.origin, "auto", "still marked as not the DJ's hand")
})

test("a deck whose length is not known yet keeps the last line's rest open", t => {
  const lyrics = [{ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, label: "fim"}]
  const {fx, decks} = booth(t, {lyrics})
  decks.a.durationMs = null // before decode, without a stored duration
  assert.equal(fx.wave("a").suggestions.length, 1)
  decks.a.durationMs = 42_200 // decoded: 200 ms of tail is no rest
  assert.deepEqual(fx.wave("a").suggestions, [], "the marks follow the real length")
})

test("Auto and the wave marks read the deck's real length for the last line", t => {
  const lyrics = [{ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, label: "fim"}]
  const {fx, ids, calls, decks, tick} = booth(t, {lyrics})
  decks.a.durationMs = 42_200
  assert.deepEqual(fx.wave("a").suggestions, [], "no mark on a line the file ends right after")
  ids["dj-fxauto"].click()
  decks.a.position = 38_000
  tick(400)
  assert.deepEqual(calls, [], "Auto does not ring the room on 200 ms of tail")
})

test("the breather's echo is marked automatic even though the engine reports 'armed' inside the call", t => {
  const lyrics = [{ms: 24_000, end_ms: 27_000, voice_end_ms: 27_200, label: "luz no salão"}]
  const {fx, ids, decks, engine, tick} = booth(t, {lyrics, level: "baixa"})
  fx.setSettings({...fx.settings(), on: true, mix: {introBeats: 64}})
  decks.a.durationMs = 60_000
  decks.a.position = 23_500
  engine.snapshot = () => ({activeDeck: "a", breatherNext: true})
  // Like the real engine: the report arrives synchronously, before oneClickFx returns.
  engine.oneClickFx = (d, kind, context) => {
    fx.event({deck: d, kind, state: "armed", waitMs: 3_000, startMs: 26_950, endMs: 27_200, moveId: context.move.id,
      plan: {beatMs: 500, repeats: [], tailEndMs: 27_200}})
    return {ok: true, state: "armed"}
  }
  tick(400)
  assert.equal(ids["dj-throw-a-eco"].dataset.state, "armed")
  assert.equal(ids["dj-throw-a-eco"].dataset.origin, "auto")
})

const press = (el, type, extra = {}) => el.dispatchEvent(Object.assign(new Event(type), {button: 0, pointerId: 1, ...extra}))

test("holding a throw opens the blocks with the recommended one; lifting over a block arms that many beats", t => {
  const lyrics = [{ms: 1000, end_ms: 2000, label: "vem"}]
  const {ids, calls, tick} = booth(t, {lyrics})
  const eco = Object.assign(ids["dj-throw-a-eco"], {textContent: "Eco voz"})
  const picker = ids["dj-blocks-a"]
  const cell = n => picker.children.find(c => c.dataset.beats === String(n))
  press(eco, "pointerdown")
  tick(279)
  assert.equal(picker.hidden, true, "a short press is still a tap")
  tick(1)
  assert.equal(picker.hidden, false)
  assert.equal(eco.getAttribute("aria-expanded"), "true")
  assert.equal(picker.children[0].textContent, "Eco voz")
  // No located rest: two beats, the word and the beat after it.
  assert.equal(cell(2).dataset.recommended, "true")
  assert.equal(cell(2).getAttribute("aria-label"), "2 tempos, sugerido")
  assert.equal(cell(8).dataset.recommended, "false")
  press(cell(8), "pointerup")
  assert.deepEqual(calls, [{d: "a", kind: "eco", context: {lyrics, gridPhaseMs: 250, beats: 8}}])
  assert.equal(picker.hidden, true)
  assert.equal(eco.getAttribute("aria-expanded"), "false")
})

test("the click that ends a hold is not a tap, and a quick tap arms the recommended block", t => {
  const {ids, calls, tick} = booth(t, {lyrics: [{ms: 1000, end_ms: 2000, label: "vem"}]})
  const eco = ids["dj-throw-a-eco"], picker = ids["dj-blocks-a"]
  press(eco, "pointerdown")
  tick(300)
  press(eco, "pointerup")
  eco.click()
  assert.equal(calls.length, 0)
  assert.equal(picker.hidden, false, "released on the button, the blocks stay open to be clicked")
  picker.children.find(c => c.dataset.beats === "4").click()
  assert.equal(calls.at(-1).context.beats, 4)
  press(eco, "pointerdown")
  tick(100)
  press(eco, "pointerup")
  eco.click()
  assert.equal(calls.at(-1).context.beats, undefined)
  assert.equal(picker.hidden, true)
})

test("ArrowUp opens the blocks from the keyboard; an armed throw is cancelled by a press, never held", t => {
  const {ids, calls, tick} = booth(t, {lyrics: [{ms: 1000, end_ms: 2000, label: "vem"}]})
  const eco = ids["dj-throw-a-eco"], picker = ids["dj-blocks-a"]
  eco.dispatchEvent(Object.assign(new Event("keydown"), {key: "ArrowUp", preventDefault() {}}))
  assert.equal(picker.hidden, false)
  const sixteen = picker.children.find(c => c.dataset.beats === "16")
  sixteen.dispatchEvent(Object.assign(new Event("keydown"), {key: "Escape", preventDefault() {}}))
  assert.equal(picker.hidden, true)
  assert.equal(calls.length, 0)
  eco.dataset.state = "armed"
  press(eco, "pointerdown")
  tick(400)
  assert.equal(picker.hidden, true)
})

test("with Auto on, the rests it may take light up and a record it cannot work says why", t => {
  // 120 BPM, Baixa: Auto waits 32 beats (16 s) and needs one beat (500 ms) of rest.
  const lyrics = [
    {ms: 14_000, end_ms: 15_500, voice_end_ms: 15_500, gap_ms: 1_500, label: "cedo demais"},
    {ms: 18_000, end_ms: 21_000, voice_end_ms: 21_000, gap_ms: 400, label: "curta"},
    {ms: 22_000, end_ms: 23_000, voice_end_ms: 23_000, gap_ms: 1_500, label: "essa"},
  ]
  const {fx, ids, feed, tracks} = booth(t, {lyrics, level: "baixa"})
  assert.deepEqual(fx.wave("a").suggestions.map(m => m.auto), [false, false], "Auto off: no lamps (the short rest holds no repeat: no mark at all)")
  ids["dj-fxauto"].click()
  assert.deepEqual(fx.wave("a").suggestions.map(m => [m.atMs, m.auto]), [[15_500, false], [23_000, true]])
  assert.match(feed("a").textContent, /^FX Auto: roteiro com 1 na voz \(sensibilidade baixa\)/, "Auto says what it will work with")
  ids["dj-fxauto"].click()
  tracks.a = {...tracks.a, lyrics: lyrics.slice(0, 2)}
  ids["dj-fxauto"].click()
  assert.match(feed("a").textContent, /nenhum lance foi selecionado/, "the early phrase really had a long rest")
  assert.match(fx.inspect("a", 15500).entries[0].reason, /introdução/)
  assert.match(fx.inspect("a", 21100).entries[0].reason, /0,40 s/)
  ids["dj-fxauto"].click()
  tracks.a = {...tracks.a, lyrics: []}
  ids["dj-fxauto"].click()
  assert.match(feed("a").textContent, /faixa sem letra transcrita \(sensibilidade baixa\)/, "Baixa reads only the voice: no word on sections")
})

test("a sensitivity set from the bandeja is the night's on both decks: tallies, feeds and FX Auto's title follow, and it is remembered", t => {
  const lyrics = [{ms: 20_000, end_ms: 21_000, voice_end_ms: 21_000, gap_ms: 800, label: "curta"}]
  const storage = new Map()
  const {fx, ids, feed, decks, tracks} = booth(t, {lyrics, storage})
  decks.a.durationMs = decks.b.durationMs = 120_000 // the beds fill a record whose length is known
  tracks.b = {...tracks.a}
  const sense = name => fx.setSettings(setLevel(fx.settings(), name))
  const title = () => ids["dj-fxauto"].getAttribute("title")
  assert.equal(fx.settings().level, "media", "Média by default")
  assert.match(title(), /^FX Auto desligado nos dois decks\. Sensibilidade Média: /)
  sense("alta")
  sense("media")
  assert.deepEqual([feed("a").textContent, feed("b").textContent], ["", ""], "with Auto off a level is chosen in silence")
  ids["dj-fxauto"].click()
  assert.deepEqual(fx.wave("a").suggestions.map(m => m.auto), [true], "800 ms is 1,6 beats: enough for a repeat")
  sense("baixa")
  assert.match(title(), /^FX Auto ligado nos dois decks\. Sensibilidade Baixa: /, "one level for the night, named in the header")
  for (const d of ["a", "b"]) assert.match(feed(d).textContent, /^Sensibilidade Baixa · .*até 4 por faixa, respiro de 1 tempo$/)
  assert.deepEqual(fx.wave("a").suggestions.map(m => m.auto), [true], "every level takes a rest that holds a repeat: the budget is what changes")
  sense("alta") // straight to any level: there is no cycle to step through
  assert.match(title(), /Sensibilidade Alta: /)
  for (const d of ["a", "b"]) {
    assert.match(feed(d).textContent, /^Sensibilidade Alta · .*até 20 por faixa, respiro de 1 tempo$/)
    // One short line, and Alta still remixes the record around it with its beds.
    const [, total] = ids[`dj-copilot-count-${d}`].textContent.match(/^0 de (\d+)$/)
    assert.ok(Number(total) > 0 && Number(total) <= 20, `${total} moves at Alta on deck ${d}`)
  }
  assert.deepEqual(JSON.parse(storage.get(FX_SETTINGS_KEY)), {on: true, level: "alta", effects: {}, mix: {}})
  const again = booth(t, {lyrics, storage})
  assert.equal(again.fx.settings().level, "alta", "remembered between sessions")
  assert.match(again.ids["dj-fxauto"].getAttribute("title"), /^FX Auto ligado nos dois decks\. Sensibilidade Alta: /)
})

test("at Alta a ringing throw never grants the band permission to filter a sung pickup", t => {
  // 120 BPM. The line ends at 28 s with a long rest; a section enters at 34 s.
  const lyrics = [{ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 3_500, label: "luz no céu"},
    {ms: 31_500, end_ms: 33_000, voice_end_ms: 33_000, gap_ms: 400, label: "fim"}]
  const markers = [{type: "cue", source: "auto", role: "repeated_section", ms: 34_000, repeat_ms: 60_000}]
  const {fx, ids, calls, decks, tracks, tick} = booth(t, {lyrics, level: "alta"})
  decks.a.durationMs = 90_000
  tracks.a = {...tracks.a, markers: [...tracks.a.markers, ...markers]}
  ids["dj-fxauto"].click()
  decks.a.position = 24_000
  tick(400)
  const thrown = calls.find(c => c.context.move?.id === "voz@0")
  assert.ok(thrown && ["eco", "pingpong", "dub"].includes(thrown.kind), "a throw on the line's end")
  assert.equal(thrown.context.lush, true, "Alta's throws ring long")
  // The scripted engine never ends what it armed: everything else is over by now.
  for (const c of calls) if (c !== thrown) fx.event({deck: "a", kind: c.kind, state: "off", moveId: c.context.move.id, reason: "done"})
  fx.event({deck: "a", kind: thrown.kind, state: "on", startMs: 27_750, endMs: 28_000, moveId: thrown.context.move.id,
    plan: {beatMs: 500, repeats: [], tailEndMs: 33_000}})
  decks.a.position = 31_200
  tick(400)
  const into = calls.filter(c => c.context.move?.landMs === 34_000)
  assert.deepEqual(into, [], "the pickup starts before the filter could close")
  assert.ok(fx.wave("a", 31_200).roteiro.some(m => m.layer === "voz" && m.lit))

})

test("two effects that drive the same thing never meet: the climb waits while the hand's radio holds the filters", t => {
  const lyrics = [{ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 3_000, label: "luz no céu"}]
  const markers = [{type: "cue", source: "auto", role: "repeated_section", ms: 50_000, repeat_ms: 70_000}]
  const {fx, ids, calls, decks, tracks, tick} = booth(t, {lyrics})
  tracks.a = {...tracks.a, markers: [...tracks.a.markers, ...markers]}
  ids["dj-fxauto"].click()
  fx.event({deck: "a", kind: "radio", state: "on", startMs: 46_000, endMs: 49_000, plan: {beatMs: 500, tailEndMs: 49_000}})
  decks.a.position = 46_500
  tick(400)
  assert.deepEqual(calls.filter(c => c.kind === "subida"), [], "the radio has the filters")
  fx.event({deck: "a", kind: "radio", state: "off"})
  tick(400)
  assert.deepEqual(calls.filter(c => c.kind === "subida").map(c => c.context.move.landMs), [50_000])
})

test("at Média an echo the hand threw does not hold the band back: they drive different things", t => {
  const lyrics = [{ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 3_000, label: "luz no céu"}]
  const markers = [{type: "cue", source: "auto", role: "repeated_section", ms: 50_000, repeat_ms: 70_000}]
  const {fx, ids, calls, decks, tracks, tick} = booth(t, {lyrics})
  tracks.a = {...tracks.a, markers: [...tracks.a.markers, ...markers]}
  ids["dj-fxauto"].click()
  fx.event({deck: "a", kind: "eco", state: "on", startMs: 47_000, endMs: 47_500, plan: {beatMs: 500, repeats: [], tailEndMs: 49_000}})
  decks.a.position = 46_500
  tick(400)
  assert.deepEqual(calls.map(c => c.kind), ["subida"])
})

test("a move the DJ takes out of the roteiro is not armed, and can come back", t => {
  const lyrics = [17_000, 21_000, 25_000].map((end, i) =>
    ({ms: end - 2000, end_ms: end, voice_end_ms: end, gap_ms: 1_500, label: `linha ${i}`}))
  const {fx, ids, calls, decks, feed, tick} = booth(t, {lyrics, level: "baixa"})
  ids["dj-fxauto"].click()
  decks.a.position = 11_000 // the echo opens at 16 s, on its two beats of words: it arms from 12 s
  tick(400) // the load registers; nothing is due yet
  const [first] = fx.pauta("a", 11_000).items
  assert.deepEqual([first.name, first.state], ["Eco voz", "next"])
  assert.equal(fx.skip("a", first.id), true)
  assert.match(feed("a").textContent, /^Eco voz saiu do roteiro · “linha 0”/)
  assert.equal(fx.pauta("a", 11_000).items[0].state, "skipped")
  decks.a.position = 14_000
  tick(400)
  assert.deepEqual(calls, [], "Auto passes the line the DJ took out")
  fx.skip("a", first.id)
  assert.match(feed("a").textContent, /^Eco voz voltou ao roteiro · “linha 0”/)
  tick(400)
  assert.deepEqual(calls.map(c => c.context.lyrics[0].label), ["linha 0"])
})

test("the pads separate the audible Auto repeat from the hand even after the record wraps", t => {
  const {fx, ids, decks} = booth(t)
  let clock = 12_400
  decks.a.fx = {audioPositionMs: () => clock}
  const report = {deck: "a", state: "on", startMs: 12_000, endMs: 14_000, plan: {beatMs: 500, tailEndMs: 14_000}}
  fx.event({...report, kind: "subida"})
  fx.event({...report, kind: "repete", moveId: "repeat", plan: {...report.plan, captureEndMs: 12_500, plays: 4}})
  fx.paint("a", 12_400)
  const auto = ids["dj-now-auto-a"], hand = ids["dj-now-hand-a"]
  assert.equal(auto.hidden, true, "the captured first beat is still dry")
  assert.equal(hand.textContent, "Subida")
  clock = 12_700
  fx.paint("a", 12_200)
  assert.equal(auto.textContent, "Repete ×4")
  assert.equal(auto.hidden, false)
  fx.event({deck: "a", kind: "subida", state: "off"})
  fx.paint("a", 12_300)
  assert.equal(hand.hidden, true)
  assert.equal(auto.hidden, false)
  fx.event({deck: "a", kind: "repete", moveId: "repeat", state: "off"})
  fx.paint("a", 12_400)
  assert.equal(auto.hidden, true)
})

test("the Auto badge identifies a layered repeat only once the answer arrives", t => {
  const {fx, ids, decks} = booth(t)
  let clock = 12400
  decks.a.fx = {audioPositionMs: () => clock}
  fx.event({deck: "a", state: "on", kind: "repete", moveId: "reply", startMs: 12000, endMs: 14000,
    plan: {plays: 2, answerGain: 0.6, captureEndMs: 13000, tailEndMs: 14000, beatMs: 500}})
  fx.paint("a", clock)
  const badge = ids["dj-now-auto-a"]
  assert.equal(badge.hidden, true)
  clock = 13100
  fx.paint("a", clock)
  assert.equal(badge.textContent, "Repete em camada ×2")
})
