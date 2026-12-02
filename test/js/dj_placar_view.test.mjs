import assert from "node:assert/strict"
import test from "node:test"
import {createPlacar, criteriaText} from "../../assets/js/dj/placar.js"
import {mountPlacar} from "../../assets/js/dj/placar_view.js"

// The panel's markup (booth_instruments.ex placar/1) as the few nodes the view touches.
class El extends EventTarget {
  constructor(parts = {}) {
    super()
    Object.assign(this, {dataset: {}, attrs: {}, style: {}, textContent: "", hidden: false, children: [], writes: 0, parts})
  }
  setAttribute(name, value) { this.attrs[name] = value }
  getAttribute(name) { return this.attrs[name] }
  replaceChildren(...nodes) { this.children = nodes; this.writes++ }
  querySelector(selector) { return this.parts[selector] ?? null }
  querySelectorAll(selector) { return this.parts[selector] ?? [] }
  getBoundingClientRect() { return {bottom: 40} }
  click() { this.dispatchEvent(new Event("click")) }
}

const row = () => new El({time: new El(), "[data-points]": new El(), "[data-reason]": new El(), "[data-source]": new El(), "[data-where]": new El()})

function panel(t, {storage = null, onAir = () => false} = {}) {
  t.mock.timers.enable({apis: ["setInterval"]})
  const filters = ["todos", "bons", "ruins", "Troca", "Silêncio", "Volume", "Efeito"].map(key => {
    const button = new El()
    button.dataset.filter = key
    return button
  })
  const parts = {ol: new El(), template: {content: {firstElementChild: {cloneNode: row}}}, "[data-filter]": filters}
  for (const name of ["empty", "filter-empty", "line", "zero", "saldo", "rate", "good", "bad", "air", "clear", "criteria"]) parts[`[data-placar-${name}]`] = new El()
  parts["[data-placar-filter-empty]"].hidden = true
  const root = new El(parts), badge = new El(), toggle = new El()
  root.ownerDocument = {defaultView: new EventTarget()}
  let clock = 1_700_000_000_000
  const placar = createPlacar({storage, now: () => clock})
  const view = mountPlacar({root, saldoBadge: badge, toggle, placar, now: () => clock, onAir})
  t.after(() => view.destroy())
  const text = name => parts[`[data-placar-${name}]`].textContent
  const toggled = newState => root.dispatchEvent(Object.assign(new Event("toggle"), {newState}))
  // The record plays on: the wall clock and the panel's own ticker move together.
  const pass = ms => { for (let done = 0; done < ms; done += 1_000) { clock += 1_000; t.mock.timers.tick(1_000) } }
  return {view, root, parts, badge, text, toggled, pass, filters, list: parts.ol, line: parts["[data-placar-line]"]}
}

const troca = {source: "Troca", points: 2, reason: "Crossfade: pulso e nível semelhantes", where: "Asa Branca → Sabiá"}
const silencio = {source: "Silêncio", points: -3, reason: "Entrada em silêncio", where: "Sabiá → Xote"}

for (const stop of ["pause", "pagehide", "destroy"]) {
  test("the Placar restores partial minutes after " + stop, t => {
    const data = new Map()
    const storage = {getItem: key => data.get(key), setItem: (key, value) => data.set(key, value)}
    let playing = true
    const {view, root, pass} = panel(t, {storage, onAir: () => playing})
    view.start()
    pass(25_000)

    if (stop === "pause") {
      playing = false
      pass(1_000)
    } else if (stop === "pagehide") {
      root.ownerDocument.defaultView.dispatchEvent(new Event("pagehide"))
    } else {
      view.destroy()
    }

    const restored = createPlacar({storage})
    assert.equal(restored.summary().airMs, stop === "pause" ? 25_000 : 24_000)
  })
}

test("closed, a lance moves the badge and the totals and builds no list", t => {
  const {view, badge, text, list, line} = panel(t)
  view.add(troca)
  view.add(silencio)
  assert.equal(badge.textContent, "−1")
  assert.equal(badge.dataset.sign, "-1")
  assert.equal(text("saldo"), "−1")
  assert.equal(text("good") + "/" + text("bad"), "1/1")
  assert.equal(list.writes, 0, "nobody is looking at the list")
  assert.equal(line.attrs.d, undefined, "nor at the line")
})

test("opening paints the lances newest first, and each lance after that repaints once", t => {
  const {view, root, toggled, list, line, parts} = panel(t)
  view.add(troca)
  toggled("open")
  assert.equal(root.style.top, "46px", "the panel hangs under its own button")
  assert.equal(list.writes, 1)
  assert.match(line.attrs.d, /^M0\.0 /)
  assert.equal(parts["[data-placar-empty]"].hidden, true)
  view.add(silencio)
  assert.equal(list.writes, 2, "one repaint for one lance")
  const [first, second] = list.children
  assert.equal(first.parts["[data-points]"].textContent, "−3")
  assert.equal(first.parts["[data-points]"].dataset.sign, "-1")
  assert.equal(first.parts["[data-reason]"].textContent, "Entrada em silêncio")
  assert.equal(first.parts["[data-source]"].textContent, "Silêncio")
  assert.equal(first.parts["[data-where]"].textContent, "Sabiá → Xote")
  assert.match(first.parts.time.textContent, /^\d\d:\d\d$/)
  assert.equal(second.parts["[data-points]"].textContent, "+2")
  toggled("closed")
  view.add(troca)
  assert.equal(list.writes, 2, "closed again: the list rests")
})

test("the filters show one kind of lance and say which is pressed", t => {
  const {view, toggled, filters, list} = panel(t)
  view.add(troca)
  view.add(silencio)
  toggled("open")
  const ruins = filters.find(button => button.dataset.filter === "ruins")
  ruins.click()
  assert.deepEqual(list.children.map(li => li.parts["[data-source]"].textContent), ["Silêncio"])
  assert.equal(ruins.attrs["aria-pressed"], "true")
  assert.equal(filters[0].attrs["aria-pressed"], "false")
  filters.find(button => button.dataset.filter === "Troca").click()
  assert.deepEqual(list.children.map(li => li.parts["[data-points]"].textContent), ["+2"])
})

test("an empty filter distinguishes other lances from an empty set", t => {
  const {view, toggled, filters, list, parts} = panel(t)
  const emptySet = parts["[data-placar-empty]"], emptyFilter = parts["[data-placar-filter-empty]"]
  const silence = filters.find(button => button.dataset.filter === "Silêncio")
  toggled("open")
  silence.click()
  assert.equal(emptySet.hidden, false)
  assert.equal(emptyFilter.hidden, true)

  view.add(troca)
  assert.equal(list.children.length, 0)
  assert.equal(emptySet.hidden, true)
  assert.equal(emptyFilter.hidden, false)
  filters[0].click()
  assert.equal(list.children[0].parts["[data-source]"].textContent, "Troca")
  assert.equal(emptyFilter.hidden, true)

  silence.click()
  view.add(silencio)
  assert.equal(list.children[0].parts["[data-source]"].textContent, "Silêncio")
  assert.equal(emptyFilter.hidden, true)
  parts["[data-placar-clear]"].click()
  assert.equal(emptySet.hidden, false)
  assert.equal(emptyFilter.hidden, true)
})

test("the head counts the time on air and the rate appears with the first whole minute", t => {
  let playing = true
  const {view, text, pass} = panel(t, {onAir: () => playing})
  view.add(troca)
  assert.equal(text("air"), "0:00")
  assert.equal(text("rate"), "—")
  pass(45_000)
  assert.equal(text("rate"), "—", "45 s on air is not a minute yet")
  playing = false
  pass(600_000)
  assert.equal(text("air"), "0:45", "ten minutes stopped are not minutes of set")
  playing = true
  pass(90_000)
  assert.equal(text("air"), "2:14")
  assert.equal(text("rate"), "0,9") // +2 over 2 min 14 s on air
})

test("a corrupt session opens without throwing and Zerar empties everything", t => {
  const stored = JSON.stringify({startedAt: null, lances: [{source: "Troca", points: 2, reason: "sem hora", where: "x"}, {...troca, at: 1_700_000_000_000}]})
  const storage = {getItem: () => stored, setItem() {}}
  const {text, toggled, list, parts, badge, line} = panel(t, {storage})
  assert.equal(text("saldo"), "+2", "the lance without a time was left out")
  assert.doesNotThrow(() => toggled("open"))
  assert.equal(list.children.length, 1)
  parts["[data-placar-clear]"].click()
  assert.equal(list.children.length, 0)
  assert.equal(parts["[data-placar-empty]"].hidden, false)
  assert.equal(badge.textContent, "0")
  assert.equal(line.attrs.d, "")
})

test("the footer is the scoring table's own text", t => {
  assert.equal(panel(t).text("criteria"), criteriaText())
})
