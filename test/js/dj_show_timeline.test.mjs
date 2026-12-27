import assert from "node:assert/strict"
import test from "node:test"
import {mountShowTimeline} from "../../assets/js/dj/show_timeline.js"

function element() {
  const parts = new Map()
  return {
    textContent: "", hidden: false, disabled: false, dataset: {}, style: {},
    setAttribute(key, value) { this[key] = value },
    getAttribute(key) { return this[key] },
    querySelector(selector) {
      if (!parts.has(selector)) parts.set(selector, element())
      return parts.get(selector)
    }
  }
}

function fixture() {
  const root = element()
  const rows = [element(), element(), element()]
  const marks = [element(), element(), element()]
  root.querySelectorAll = selector => selector === "[data-show-event]" ? rows : marks
  const snap = {
    activeDeck: "a", a: {trackId: "song", durMs: 90000},
    score: {armed: false, trackId: "song", positionMs: 15000, events: []}
  }
  const engine = {snapshot: () => snap, setShowArmed: armed => { snap.score.armed = armed }}
  const clock = ms => "0:" + String(Math.floor(ms / 1000)).padStart(2, "0")
  const view = mountShowTimeline(root, engine, clock)
  return {root, rows, marks, snap, view, toggle: root.querySelector("button")}
}

test("the booth paints only confirmed events from the performing record", () => {
  const {root, rows, snap, view, toggle} = fixture()
  assert.equal(toggle.getAttribute("aria-pressed"), "false")
  toggle.onclick()
  assert.equal(toggle.getAttribute("aria-pressed"), "true")
  const event = {id: "one", kind: "bass_lift", atMs: 28000, endMs: 30000, status: "upcoming"}
  snap.score.events = [event]
  view.paint(snap)
  assert.equal(rows[0].hidden, false)
  assert.equal(rows[0].querySelector("[data-show-name]").textContent, "Retorno do grave")
  assert.equal(rows[0].querySelector("[data-show-time]").textContent, "0:28")
  assert.equal(rows[0].querySelector("[data-show-state]").textContent, "Previsto")
  assert.equal(root.querySelector("[data-show-clock]").textContent, "A · 0:15")
  snap.score = {...snap.score, positionMs: 28000, events: [{...event, status: "active"}]}
  view.paint(snap)
  assert.equal(rows[0].querySelector("[data-show-state]").textContent, "No ar")
  snap.score.events = [{...event, status: "interrupted"}]
  view.paint(snap)
  assert.equal(rows[0].querySelector("[data-show-state]").textContent, "Interrompido")
  snap.score = {...snap.score, trackId: "next", positionMs: 0, events: []}
  snap.a.trackId = "next"
  view.paint(snap)
  assert.ok(rows.every(row => row.hidden))
  assert.equal(root.querySelector("[data-show-clock]").textContent, "A · 0:00")
})

test("disarming does not erase heard history, and a mismatched deck cannot show an old cue", () => {
  const {root, rows, marks, snap, view} = fixture()
  snap.score.events = [{id: "last", kind: "beat_tuck", atMs: 40000, endMs: 42000, status: "played"}]
  view.paint(snap)
  assert.equal(rows[0].querySelector("[data-show-state]").textContent, "Tocado")
  assert.equal(rows[0].querySelector("[data-show-name]").textContent, "Recorte rítmico")
  assert.equal(marks[0].hidden, false)

  snap.activeDeck = "b"
  snap.b = {trackId: "different", durMs: 60000}
  view.paint(snap)
  assert.ok(rows.every(row => row.hidden))
  assert.ok(marks.every(mark => mark.hidden))
  assert.equal(root.querySelector("[data-show-clock]").hidden, true)
})

test("the pulse lane names its own gestures and distinguishes unavailable analysis from an empty plan", () => {
  const {root, snap, view, toggle} = fixture()
  const readout = root.querySelector("[data-show-empty]")
  assert.equal(readout.textContent, "", "disarmed, the lane has nothing to say")
  assert.equal(readout.hidden, true)
  toggle.onclick()
  snap.score.awaitingAudio = true
  view.paint(snap)
  assert.match(readout.textContent, /análise/)
  snap.score.awaitingAudio = false
  view.paint(snap)
  assert.match(readout.textContent, /Nenhum/)
  snap.activeDeck = null
  view.paint(snap)
  assert.match(readout.textContent, /Aguardando uma faixa/)
})
