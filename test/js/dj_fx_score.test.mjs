import test from "node:test"
import assert from "node:assert/strict"
import {fakeDocument} from "./fixtures/fake_dom.mjs"
import {mountScore} from "../../assets/js/dj/fx_score_view.js"
import {scoreSummary, differences, scoreMeasurements} from "../../assets/js/dj/fx_score.js"

const move = (kind, fromMs, tailMs) => ({kind, fromMs, tailMs})
test("the score counts the union of overlapping tails and clips it to the record", () => {
  const a = scoreSummary([move("eco", 4000, 8000), move("acento", 6000, 12000), move("jato", -100, 1000)], 10000)
  assert.equal(a.coveredMs, 7000)
  assert.equal(a.moves.length, 3)
  assert.equal(a.moves[0].fromMs, 0)
  assert.equal(a.moves[2].tailMs, 10000)
})

test("differences compare both layers, including a tail that continues alone and a dry alternative", () => {
  const left = [move("eco", 100, 800), move("acento", 400, 600)]
  const right = [move("eco", 100, 900)]
  assert.deepEqual(differences(left, right), [
    {at: 400, until: 600, left: ["eco", "acento"], right: ["eco"]},
    {at: 800, until: 900, left: [], right: ["eco"]},
  ])
  assert.deepEqual(differences(left, [...left].reverse()), [])
})

test("the preview yields between cold measurements and remembers refusals", () => {
  const queue = scoreMeasurements()
  let calls = 0
  const eligible = queue.probe("calor", (from, to) => { calls++; return to > 2000 })
  for (let i = 0; i < 2; i++) {
    eligible(0, 1000)
    eligible(0, 3000)
  }
  assert.equal(calls, 0)
  queue.advance(0)
  assert.equal(calls, 1)
  assert.equal(queue.pending(), true)
  queue.advance(0)
  assert.equal(queue.pending(), false)
  assert.equal(eligible(0, 1000), false)
  assert.equal(eligible(0, 3000), true)
  assert.equal(calls, 2)
})

test("measuring keeps both lanes in place and leaving the panel cancels pending work", () => {
  const {el} = fakeDocument()
  const root = el(), frames = new Map()
  root.isConnected = true
  root.ownerDocument.defaultView = {
    requestAnimationFrame(fn) { frames.set(1, fn); return 1 },
    cancelAnimationFrame(id) { frames.delete(id) },
  }
  const make = () => Object.assign(el(), {removeAttribute() {}, replaceChildren() {}})
  let visible = true, reads = 0
  const score = mountScore(root, {make, on() {}, visible: () => visible,
    compare() { reads++; return {d: "a", available: ["a"], measuring: true, scores: null} }})
  score.show({}, [{id: "roots", label: "Raiz"}, {id: "space", label: "Sanfona"}])
  assert.equal(frames.size, 1)
  assert.ok(root.children.slice(1).every(row => !row.hidden))
  score.show({}, [{id: "roots", label: "Raiz"}, {id: "pulse", label: "Zabumba"}])
  assert.equal(root.children[2].children[0].textContent, "Zabumba")
  visible = false
  score.refresh()
  assert.equal(frames.size, 0)
  assert.equal(reads, 2)
  visible = true
  score.refresh()
  score.cancel()
  assert.equal(frames.size, 0)
})

test("silent vocal capture stays outside the return, including an anticipated entrance", () => {
  const room = {...move("salao", 100, 6000), rest: {fromMs: 4000}}
  const echo = {...move("eco", 6000, 10000), rest: {fromMs: 9000}, softEntry: {fromMs: 8500}}
  const score = scoreSummary([room, echo], 12000)
  assert.equal(score.coveredMs, 3500)
  assert.deepEqual(differences(score.moves, []).map(s => s.at), [4000, 8500])
})

test("a fitting eight-beat window does not spend a second scan on its shorter fallback", () => {
  const queue = scoreMeasurements(), calls = []
  const eligible = queue.probe("suspension", (_, end) => { calls.push(end); return true })
  const pick = () => [8, 4].find(n => eligible(0, n))
  pick()
  queue.advance(1000)
  assert.equal(pick(), 8)
  assert.deepEqual(calls, [8])
})

test("a changing simulation hands focus back only when its own control retires", () => {
  const doc = fakeDocument()
  const root = doc.el(), outside = doc.el(), profile = doc.el()
  root.contains = el => {
    for (; el; el = el.parentNode) if (el === root) return true
    return false
  }
  let output
  const make = (tag, attrs, text) => {
    const el = Object.assign(doc.el(attrs), {textContent: text, removeAttribute() {}, replaceChildren() {}})
    if (tag === "output") output = el
    return el
  }
  const scores = [scoreSummary([move("eco", 500, 1000), move("salao", 1500, 2000)], 30000), scoreSummary([], 30000)]
  const a = {d: "a", available: ["a", "b"], load: 1, durationMs: 30000, at: 0, scores}
  const b = {d: "b", available: ["a", "b"], load: 1, scores: null, missingTempo: true}
  let view = a
  const score = mountScore(root, {make, visible: () => true, compare: () => view && {...view},
    on: (el, type, fn) => el.addEventListener(type, fn), focusProfile: () => profile.focus()})
  score.show({}, [{id: "roots", label: "Raiz"}, {id: "space", label: "Sanfona"}])
  const control = label => root.querySelector(`[aria-label=${label}]`)
  const lane = control("Localizar diferença em Raiz")
  lane.focus()
  lane.dispatchEvent(Object.assign(new Event("keydown"), {key: "End"}))
  score.refresh()
  assert.ok(doc.activeElement === lane)
  assert.match(output.textContent, /2\/2/)

  view = b
  score.refresh()
  assert.ok(doc.activeElement === control("Comparar no deck B"))
  assert.equal(lane.disabled, true)
  view = {...a, available: ["a"], load: 2}
  score.refresh()
  assert.ok(doc.activeElement === control("Comparar no deck A"))
  assert.match(output.textContent, /1\/2/)

  control("Próxima diferença").focus()
  view = {...a, scores: [scores[1], scores[1]]}
  score.refresh()
  assert.ok(doc.activeElement === control("Comparar no deck A"))
  view = null
  score.refresh()
  assert.ok(doc.activeElement === profile)
  outside.focus()
  for (const next of [a, b, null]) {
    view = next
    score.refresh()
    assert.ok(doc.activeElement === outside)
  }
})

test("the comparison leaves silent captures out of Dub and Repete like the live score", () => {
  const dub = {...move("dub", 1000, 3000), rest: {fromMs: 1100}, audibleMs: 1250}
  const roll = {...move("repete", 4000, 6000), landMs: 6000, sliceBeats: 1, layer: "banda"}
  const score = scoreSummary([dub, roll], 7000)
  assert.deepEqual(score.moves.map(m => m.fromMs), [1250, 4500])
  assert.equal(score.coveredMs, 3250)
})
