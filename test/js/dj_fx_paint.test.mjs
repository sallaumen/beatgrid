// What the booth paints for the effects besides the pads: the legenda no jog, FX Auto's
// tooltip written from Auto's own table, the feed's stacking, and the roteiro on the wave.
import assert from "node:assert/strict"
import test from "node:test"
import {mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {AUTO_LEVELS} from "../../assets/js/dj/fx_visuals.js"
import {FX_SETTINGS_KEY, setEffect, setLevel, setMix} from "../../assets/js/dj/fx_settings.js"
import {drawRoteiro} from "../../assets/js/dj/waveform.js"
import {fakeDocument} from "./fixtures/fake_dom.mjs"

function booth(t, {lyrics = [], markers = [], level = "media"} = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval"]})
  const doc = fakeDocument()
  doc.add("dj-fxauto")
  for (const d of ["a", "b"]) {
    doc.add(`dj-copilot-count-${d}`)
    doc.add(`dj-fxfeed-${d}`)
    doc.add(`dj-fxcaption-${d}`, {}, [doc.el({"data-caption-voz": ""}), doc.el({"data-caption-banda": ""})]).hidden = true
  }
  const decks = Object.fromEntries(["a", "b"].map(d => [d, {bpm: 100, loadToken: 1, durationMs: 132_000, position: 0, playing: d === "a",
    audible() { return this.playing }, positionMs() { return this.position }}]))
  const engine = {decks, programDeck: () => "a", snapshot: () => ({activeDeck: "a"}), oneClickFx: () => ({ok: true, state: "armed"})}
  const store = new Map([[FX_SETTINGS_KEY, JSON.stringify({level})]])
  const fx = mountFxBooth({engine, doc, seeds: () => 1, track: d => d === "a" ? {id: "t1", lyrics, markers} : null,
    accents: {a: "#8b7bf0", b: "#2d9cff"}, log: () => {}, storage: {getItem: k => store.get(k) ?? null, setItem: (k, v) => store.set(k, v)}})
  t.after(() => fx.destroy())
  const caption = doc.ids["dj-fxcaption-a"]
  return {fx, doc, decks, caption, plates: () => caption.children.map(plate => plate.hidden ? null : plate.textContent),
    tick: ms => t.mock.timers.tick(ms)}
}

const plan = {beatMs: 600, repeats: [], tailEndMs: 20_000}

test("the jog names the effect while it sounds, from the word on, and lets go when it ends", t => {
  const {fx, caption, plates} = booth(t)
  fx.paint("a", 1_000)
  assert.equal(caption.hidden, true)
  fx.event({deck: "a", kind: "eco", state: "armed", startMs: 18_300, endMs: 18_600, plan})
  fx.paint("a", 17_000)
  assert.equal(caption.hidden, true, "armed is not sounding")
  fx.event({deck: "a", kind: "eco", state: "on", startMs: 18_300, endMs: 18_600, plan})
  fx.paint("a", 18_200)
  assert.equal(caption.hidden, true, "the engine reports “on” a little early: the name waits for the word")
  fx.paint("a", 18_300)
  assert.equal(caption.hidden, false)
  assert.deepEqual(plates(), ["Eco voz", null])
  fx.event({deck: "a", kind: "eco", state: "off"})
  fx.paint("a", 20_100)
  assert.equal(caption.hidden, true)
  assert.deepEqual(plates(), [null, null])
})

test("layered effects stack on the jog: the voice over the band", t => {
  const {fx, plates} = booth(t)
  fx.event({deck: "a", kind: "subida", state: "on", startMs: 26_400, endMs: 28_800, plan})
  fx.paint("a", 26_500)
  assert.deepEqual(plates(), [null, "Subida"])
  fx.event({deck: "a", kind: "pingpong", state: "on", startMs: 26_700, endMs: 27_000, plan})
  fx.paint("a", 26_800)
  assert.deepEqual(plates(), ["Ping-pong", "+ Subida"])
  fx.event({deck: "a", kind: "subida", state: "off"})
  fx.paint("a", 28_900)
  assert.deepEqual(plates(), ["Ping-pong", null])
})

test("FX Auto's tooltip quotes the level's own description, so it follows the table Auto obeys", t => {
  const {fx, doc} = booth(t)
  const auto = doc.ids["dj-fxauto"], title = () => auto.getAttribute("title")
  const said = name => `Sensibilidade ${AUTO_LEVELS[name].label}: ${AUTO_LEVELS[name].description} `
  for (const name of ["baixa", "media", "alta"]) assert.ok(AUTO_LEVELS[name].description.length > 20, `${name} explains itself`)
  assert.equal(title(), `FX Auto desligado nos dois decks. ${said("media")}Toque num efeito da pauta para ver a decisão. A tecla N retira ou devolve o próximo efeito.`)
  assert.equal(auto.getAttribute("aria-pressed"), "false")
  for (const name of ["baixa", "alta", "media"]) {
    fx.setSettings(setLevel(fx.settings(), name))
    assert.ok(title().includes(said(name)), `the tooltip follows the level in force (${name})`)
  }
  auto.click()
  assert.ok(title().startsWith(`FX Auto ligado nos dois decks. ${said("media")}`))
  assert.equal(auto.getAttribute("aria-pressed"), "true")
  // What the DJ changed in the bandeja is counted beside the level it deviates from.
  fx.setSettings(setEffect(fx.settings(), "eco", {on: false}))
  assert.ok(title().includes(`Sensibilidade Média com 1 ajuste seu: ${AUTO_LEVELS.media.description} `))
  fx.setSettings(setEffect(fx.settings(), "salao", {amount: "muito"}))
  assert.ok(title().includes("Sensibilidade Média com 2 ajustes seus: "))
})

test("FX Auto announces the tuned track limit and keeps support separate until the preset returns", t => {
  const {fx, doc} = booth(t, {level: "alta"})
  const auto = doc.ids["dj-fxauto"], title = () => auto.getAttribute("title")
  auto.click()
  fx.setSettings(setMix(fx.settings(), "budget", 4))
  assert.match(title(), /Até 4 efeitos principais e até 3 de apoio por faixa\./)
  assert.doesNotMatch(title(), /Até 20/)
  fx.setSettings(setEffect(fx.settings(), "acento", {on: false}))
  fx.setSettings(setMix(fx.settings(), "budget", 60))
  assert.match(title(), /Até 60 efeitos principais por faixa\./)
  assert.doesNotMatch(title(), /de apoio/)
  fx.setSettings(setMix(fx.settings(), "budget", 20))
  assert.ok(title().includes(AUTO_LEVELS.alta.description))
})

test("what Auto says twice in one pass stays on the feed, one line each; the next pass replaces it", t => {
  // 100 BPM: the climb into 28.8 s starts while the echo of the line ending at 27 s is due.
  const lyrics = [{ms: 12_000, end_ms: 15_000, voice_end_ms: 15_000, gap_ms: 600, label: "Acendi o candeeiro"},
    {ms: 24_000, end_ms: 27_000, voice_end_ms: 27_000, gap_ms: 1_800, label: "E a noite inteira era nossa"}]
  const markers = [{type: "cue", source: "auto", role: "repeated_vocal", ms: 30_000, repeat_ms: 69_000}]
  const {fx, doc, decks, tick} = booth(t, {lyrics, markers, level: "media"})
  const feed = doc.ids["dj-fxfeed-a"]
  doc.ids["dj-fxauto"].click()
  tick(400) // the load registers
  decks.a.position = 25_250
  tick(400)
  assert.equal(feed.textContent, "FX Auto armou Salão · “E a noite inteira era nossa”\nFX Auto armou Subida · até a virada")
  assert.equal(feed.dataset.stack, "true")
  assert.equal(feed.getAttribute("title"), "FX Auto armou Salão · “E a noite inteira era nossa” · FX Auto armou Subida · até a virada")
  decks.a.position = 60_000 // past both: Auto has nothing more to say
  tick(6_000)
  assert.equal(feed.dataset.show, "true", "two lines stay longer than one")
  tick(3_000)
  assert.equal(feed.dataset.show, "false")
  fx.setSettings(setLevel(fx.settings(), "baixa"))
  assert.equal(feed.dataset.show, "true")
  assert.equal(feed.dataset.stack, "false")
  assert.doesNotMatch(feed.textContent, /\n/)
})

// A 2D context that records what it is asked to draw.
function recorder() {
  const calls = []
  const g = {calls, font: "", measureText: text => ({width: text.length * parseFloat(/(\d+)px/.exec(g.font)[1]) / 2})}
  for (const name of ["save", "restore", "beginPath", "moveTo", "lineTo", "stroke", "setLineDash", "fillRect", "fillText"]) {
    g[name] = (...args) => calls.push([name, ...args])
  }
  return g
}

test("the roteiro on the wave is drawn in CSS pixels on any screen: a 2× canvas gets 2× type and marks", () => {
  const moves = [
    {layer: "voz", name: "Eco voz", fromMs: 4_750, landMs: 5_000, lit: false},
    {layer: "voz", name: "Plateia", fromMs: 6_900, landMs: 7_000, lit: true},
    {layer: "banda", name: "Subida", fromMs: 5_000, landMs: 7_000, lit: false},
  ]
  const draw = ratio => {
    const g = recorder()
    // The same 400 × 40 CSS px lane, 16 s wide, on a canvas `ratio` times denser.
    drawRoteiro(g, moves, {startS: 0, pxPerS: 25 * ratio, w: 400 * ratio, waveH: 40 * ratio, ratio})
    return g
  }
  const one = draw(1), two = draw(2)
  assert.match(one.font, /^600 10px /)
  assert.match(two.font, /^600 20px /, "10 CSS px of type on a 2× screen, not 5")
  const scaled = one.calls.map(([name, ...args]) => [name, ...args.map(arg =>
    typeof arg === "number" ? arg * 2 : Array.isArray(arg) ? arg.map(n => n * 2) : arg)])
  assert.deepEqual(two.calls, scaled, "every mark, plate and dash is the 1× drawing, twice the size")
  assert.deepEqual(one.calls.filter(([name]) => name === "fillText").map(([, text, x, y]) => [text, x, y]),
    [["Eco voz", 107.5, 5], ["Plateia", 157.5, 5], ["Subida", 125, 23]])
  assert.deepEqual(one.calls.find(([name, , y, , h]) => name === "fillRect" && h === 14), ["fillRect", 153.5, 3, 43, 14],
    "the sounding move's name sits in a lit plate")
})

test("a roteiro with nothing to draw leaves the canvas alone", () => {
  const g = recorder()
  drawRoteiro(g, [], {startS: 0, pxPerS: 25, w: 400, waveH: 40, ratio: 2})
  drawRoteiro(g, [{layer: "voz", name: "Eco voz", fromMs: 90_000, landMs: 90_300}], {startS: 0, pxPerS: 25, w: 400, waveH: 40, ratio: 2})
  assert.deepEqual(g.calls.filter(([name]) => name.startsWith("fill")), [])
})
