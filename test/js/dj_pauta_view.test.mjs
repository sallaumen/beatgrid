import assert from "node:assert/strict"
import test from "node:test"
import {LAYER, planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {FX_GROUP} from "../../assets/js/dj/one_click_fx.js"
import {mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {chipLeft, chipWidth, emptyText, mountPauta, pickRow, placeChip, placeDecision, startsIn} from "../../assets/js/dj/pauta_view.js"
import {FX_SETTINGS_KEY} from "../../assets/js/dj/fx_settings.js"
import {fakeDocument} from "./fixtures/fake_dom.mjs"

const LANE = 282 // the lane's width on a 1280 notebook
const CHIP = chipWidth(LANE)

// A xote at 100 BPM (a beat is 600 ms): lines of five beats, each resting one beat or more.
const lyrics = [12_000, 15_600, 20_400, 24_000, 28_800, 32_400].map((ms, i) =>
  ({ms, end_ms: ms + 3_000, voice_end_ms: ms + 3_000, gap_ms: [600, 1_800, 600, 1_800, 600, 9_000][i], label: `linha ${i}`}))
const section = {type: "cue", source: "auto", role: "repeated_vocal", ms: 28_800, repeat_ms: 69_000}

// Crowded display cases deliberately exercise more controls than a regular Auto
// arrangement. Keep their positions fixed so layout coverage is independent of taste.
function layoutScore(args, crowded = false) {
  if (args.level !== "alta" || !args.bpm || (!crowded && args.lines !== lyrics && args.bpm !== 120)) return planRoteiro(args)
  const band = (kind, fromMs, landMs) => ({id: kind + "@" + landMs, kind, fromMs, landMs, tailMs: landMs})
  const bandMoves = args.bpm === 120 ? [band("jato", 21000, 29000), band("subida", 24000, 26000)] :
    [band("tremolo", 9600, 19200), band("phaser", 19200, 24000), band("subida", 26400, 28800),
      band("jato", 33600, 38400), band("varredura", 38400, 43200), band("tremolo", 43200, 48000)]
  const voices = args.bpm === 120 ? [] : args.lines.map((line, index) => ({
    id: "voz@" + index, kind: index % 2 ? "dub" : "eco", line, label: line.label,
    fromMs: line.end_ms - 600, landMs: line.end_ms, tailMs: line.end_ms + 1800,
  }))
  return [...bandMoves, ...voices].sort((a,b) => a.landMs - b.landMs)
    .map(move => ({...move, layer: LAYER[move.kind], group: FX_GROUP[move.kind]}))
}

// The real booth and the real roteiro behind the pauta; only the engine and the DOM are stand-ins.
function pauta(t, {track = {id: "t1", lyrics, markers: [section]}, bpm = 100, level = "alta", auto = true, compose = layoutScore} = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval"]})
  const doc = fakeDocument({chipWidth: 87})
  doc.add("dj-fxauto")
  for (const d of ["a", "b"]) {
    doc.add(`dj-copilot-count-${d}`)
    doc.add(`dj-fxfeed-${d}`)
    doc.add(`dj-repeat-preview-${d}`)
  }
  const lanes = ["voz", "banda"].map(name => Object.assign(doc.el({"data-lane": name}), {clientWidth: LANE}))
  const next = doc.el({"data-pauta-next": ""}, ["name", "count", "line"].map(part => doc.el({[`data-next-${part}`]: ""})))
  const opener = doc.el({"data-decision-open": ""})
  const title = doc.el({"data-decision-title": ""}), list = doc.el({"data-decision-body": ""})
  const action = doc.el({"data-decision-action": ""}), close = doc.el({"data-decision-close": ""})
  const panel = doc.el({"data-decision-panel": ""}, [title, list, action, close])
  panel.showPopover = () => { panel.open = true }
  panel.hidePopover = () => { panel.open = false }
  list.replaceChildren = (...children) => { list.children = []; list.append(...children) }
  const root = doc.add("dj-pauta-a", {}, [next, ...lanes, opener, panel, doc.el({"data-pauta-empty": ""})])
  const decks = Object.fromEntries(["a", "b"].map(d => [d, {bpm, loadToken: 1, durationMs: 132_000, position: 0, playing: d === "a",
    audible() { return this.playing }, positionMs() { return this.position }}]))
  const calls = []
  const engine = {decks, programDeck: () => "a", snapshot: () => ({activeDeck: "a"}),
    oneClickFx: (d, kind, context) => { calls.push({kind, moveId: context.move?.id}); return {ok: true, state: "armed"} }}
  const store = new Map([[FX_SETTINGS_KEY, JSON.stringify({on: auto, level})]])
  const fx = mountFxBooth({engine, doc, compose, seeds: () => 1, track: d => d === "a" ? track : null, accents: {a: "#8b7bf0", b: "#2d9cff"},
    log: () => {}, storage: {getItem: k => store.get(k) ?? null, setItem: (k, v) => store.set(k, v)}})
  const view = mountPauta({root, d: "a", fx})
  t.after(() => { view.destroy(); fx.destroy() })
  const chips = () => lanes.flatMap(lane => lane.children)
  const left = chip => Number(/translateX\((-?\d+)px\)/.exec(chip.style.transform)[1])
  // A band chip is at least as wide as its name, unless it gave way to the next one (min-width 0).
  const box = chip => ({left: left(chip), right: left(chip) + (chip.style.minWidth === "0" ? parseInt(chip.style.width)
    : chip.style.width ? Math.max(CHIP, parseInt(chip.style.width)) : CHIP),
    row: chip.dataset.row ?? "banda"})
  const text = chip => chip.children.map(part => part.textContent)
  // One frame of the booth: the deck's paint, then its pauta.
  const paint = ms => { decks.a.position = ms; fx.paint("a", ms); view.paint(ms) }
  return {fx, view, doc, root, panel, action, opener, close, title, list, lanes, next, decks, calls, chips, box, text, paint, tick: ms => t.mock.timers.tick(ms),
    empty: () => root.querySelector("[data-pauta-empty]"), count: () => doc.ids["dj-copilot-count-a"].textContent}
}

test("ahead of the needle a chip is never cut at the right edge and meets the needle on its word; behind it the lane is to scale", () => {
  const needle = 2 / 18
  assert.equal(chipWidth(282), 87)
  assert.equal(chipWidth(362), 112)
  assert.equal(chipWidth(2_000), 112)
  assert.equal(chipLeft(1, 300, 90, needle), 210, "the farthest move ends flush with the lane")
  assert.equal(chipLeft(1.4, 300, 90, needle), 210)
  assert.ok(Math.abs(chipLeft(needle, 300, 90, needle) - 300 * needle) < 1e-9, "its left edge is on the needle when it sounds")
  assert.equal(chipLeft(needle / 2, 300, 90, needle), 300 * needle / 2)
  assert.equal(chipLeft(-0.2, 300, 90, needle), 0)
  assert.deepEqual(placeChip({layer: "voz", x1: 1}, 300, 90, needle), {left: 210, width: null})
  const band = placeChip({layer: "banda", x0: needle, x1: 1}, 300, 90, needle, 60)
  assert.deepEqual({left: Math.round(band.left), width: Math.round(band.width)}, {left: 33, width: 177})
  assert.equal(placeChip({layer: "banda", x0: 1, x1: 1.3}, 300, 90, needle, 120).left, 180, "its name still fits at the edge")
})

test("a new voice chip takes the first row where it clears its neighbours, else the roomiest", () => {
  assert.equal(pickRow(150, [], 94), 0)
  assert.equal(pickRow(150, [{row: 0, left: 90}], 94), 1, "too close to the chip on row 0")
  assert.equal(pickRow(200, [{row: 0, left: 90}, {row: 1, left: 150}], 94), 0, "far enough from row 0's chip again")
  assert.equal(pickRow(150, [{row: 0, left: 120}, {row: 1, left: 80}], 94), 1, "no row is free: the one with more air")
})

test("each chip names the move, its count and the line it lands on; the next one is also read standing still", t => {
  const {fx, paint, lanes, text, next} = pauta(t)
  paint(13_200) // linha 0 ends at 15 s, linha 1 at 18.6 s; two beats before the throw Auto can still arm it
  // Which throw each line got is the seed's choice; the chip says whichever it is.
  const [one, two] = fx.pauta("a", 13_200).items.filter(item => item.layer === "voz").map(item => item.name)
  const [first, second] = lanes[0].children
  assert.deepEqual(text(first), [one, "3", "“linha 0”"])
  assert.equal(first.dataset.state, "next")
  assert.equal(first.getAttribute("aria-label"), `${one} em “linha 0”, em 3 tempos, ver decisão`)
  assert.equal(first.getAttribute("title"), first.getAttribute("aria-label"))
  assert.equal(second.dataset.state, "later")
  assert.deepEqual(text(second), [two, "", "“linha 1”"], "only the next move counts down")
  assert.equal(next.hidden, false)
  assert.deepEqual(next.children.map(part => part.textContent), [one, "em 3 tempos", "“linha 0”"])
  // The bed under them was never armed and its start is behind the needle: it is not promised.
  // Armed by the engine and due, the header says "agora".
  fx.event({deck: "a", kind: "tremolo", state: "armed", moveId: "tremolo@19200", startMs: 13_200, endMs: 19_200})
  paint(13_200)
  assert.deepEqual(next.children.map(part => part.textContent), ["Tremolo", "agora", ""])
  assert.equal(lanes[0].style.getPropertyValue("--chip-w"), "87px", "the chips take their width from the lane")
})

test("at Alta no chip overlaps another or leaves its lane, all along the record", t => {
  const {paint, box, lanes} = pauta(t)
  let seen = 0, rows = new Set()
  for (let ms = 8_000; ms < 45_000; ms += 150) {
    paint(ms)
    // A row belongs to its lane: VOZ's row 0 and BANDA's row 0 are not the same place.
    const boxes = lanes.flatMap((lane, i) => lane.children.map(chip => ({...box(chip), row: `${["voz", "banda"][i]}:${chip.dataset.row}`})))
    for (const b of boxes) {
      assert.ok(b.left >= 0 && b.right <= LANE, `a chip stays inside the lane at ${ms} ms (${b.left}–${b.right})`)
      rows.add(b.row)
    }
    for (const [i, a] of boxes.entries()) {
      for (const b of boxes.slice(i + 1)) {
        assert.ok(a.row !== b.row || a.right <= b.left || b.right <= a.left,
          `two chips share row ${a.row} at ${ms} ms (${a.left}–${a.right} and ${b.left}–${b.right})`)
      }
    }
    seen = Math.max(seen, boxes.length)
  }
  assert.ok(seen >= 3, `the window held several moves at once (${seen})`)
  for (const row of ["banda:0", "banda:1", "voz:0", "voz:1"]) assert.ok(rows.has(row), `busy moves reached ${row}`)
})

test("the voice lane keeps every move in a crowded window available to the DJ", t => {
  const dense = Array.from({length: 14}, (_, i) => {
    const ms = 12_000 + i * 2_400
    return {ms, end_ms: ms + 1_500, voice_end_ms: ms + 1_500, gap_ms: 900, label: `verso ${i}`}
  })
  const {paint, fx, lanes, doc, action} = pauta(t, {track: {id: "dense", lyrics: dense, markers: [section]}, compose: args => layoutScore(args, true)})
  const voice = lanes[0]
  let exercised = false
  for (let ms = 8_000; ms <= 40_000; ms += 150) {
    paint(ms)
    const moves = fx.pauta("a", ms).items.filter(item => item.layer === "voz")
    assert.deepEqual(voice.children.map(chip => chip.dataset.id).sort(), moves.map(item => item.id).sort(), `all moves at ${ms} ms`)
    const lower = voice.children.find(chip => Number(chip.dataset.row) >= 2 && chip.dataset.state === "later")
    if (lower && !exercised) {
      assert.equal(voice.dataset.scroll, "true")
      assert.match(lower.getAttribute("aria-label"), /ver decisão/)
      lower.focus()
      lower.click()
      action.click()
      paint(ms)
      assert.equal(lower.dataset.state, "skipped")
      assert.match(lower.getAttribute("aria-label"), /ver decisão/)
      assert.equal(doc.activeElement, lower)
      lower.click()
      action.click()
      paint(ms)
      assert.equal(lower.dataset.state, "later")
      assert.equal(doc.activeElement, lower)
      exercised = true
    }
  }
  assert.ok(exercised, "a later word could be skipped and restored below the two visible rows")
})

test("a one-row band lane keeps every band move that shares its stretch in the tab order", t => {
  const {fx, paint, box, lanes, doc, action} = pauta(t)
  const band = lanes[1]
  band.clientHeight = 14
  for (let ms = 8_000; ms < 60_000; ms += 150) {
    paint(ms)
    assert.equal(band.dataset.rows, "1")
    const moves = fx.pauta("a", ms).items.filter(item => item.layer === "banda")
    assert.deepEqual(band.children.map(chip => chip.dataset.id).sort(), moves.map(item => item.id).sort())
    const chips = band.children.map(box)
    for (const [i, a] of chips.entries()) {
      for (const b of chips.slice(i + 1)) {
        assert.ok(a.row !== b.row || a.right <= b.left || b.right <= a.left, `band chips apart at ${ms} ms`)
      }
    }
  }

  // A bed and the one that follows it (whichever the seed laid): their names do not fit one row.
  let at = 8_000
  for (; at < 120_000; at += 150) {
    paint(at)
    if (band.dataset.scroll === "true" && band.children.filter(chip => ["next", "later"].includes(chip.dataset.state)).length >= 2) break
  }
  assert.equal(band.dataset.scroll, "true")
  const [bed, chop] = band.children.filter(chip => ["next", "later"].includes(chip.dataset.state))
    .sort((a, b) => box(a).left - box(b).left).slice(-2)
  assert.ok(chop && bed)
  chop.focus()
  chop.click()
  action.click()
  paint(at + 100)
  assert.equal(doc.activeElement, chop)
  assert.equal(chop.dataset.state, "skipped")
  assert.notEqual(bed.dataset.state, "skipped")
  chop.click()
  action.click()
  paint(at + 200)
  assert.notEqual(chop.dataset.state, "skipped")
  band.clientHeight = 40
  paint(at + 300)
  assert.equal(band.dataset.rows, "2")
  assert.equal(doc.activeElement, chop)
})

test("the next label and N choose the first band effect to start when its tail lands later", t => {
  // The band plays alone from 20 s to 34 s with a marked section at 26 s: the bed over the solo
  // starts at 21 s and runs to 29 s; the moves into the phrase and into the section start
  // after it and land before it does.
  const lyrics = [18_000, 34_000].map((ms, i) => ({ms, end_ms: ms + 2_000, voice_end_ms: ms + 2_000, gap_ms: 1_500, label: `verso ${i}`}))
  const markers = [{type: "intro", ms: 0}, {...section, ms: 26_000, repeat_ms: 62_000}]
  const {fx, paint, lanes, next, view} = pauta(t, {bpm: 120, track: {id: "t", lyrics, markers}})
  paint(20_250)
  const header = () => next.children.map(part => part.textContent)
  const coming = () => fx.pauta("a", 20_250).items.filter(item => item.layer === "banda" && !["past", "skipped"].includes(item.state))
    .sort((a, b) => a.x0 - b.x0)
  const said = item => [item.name, `em ${Math.round((item.x0 - 2 / 18) * 18)} tempos`,
    item.label ? `“${item.label}”` : ["subida", "repete", "queda"].includes(item.kind) ? "até a virada" : ""]
  const [bed, then] = coming()
  assert.ok(["jato", "phaser"].includes(bed.kind) && then.x0 > bed.x0 && then.x1 < bed.x1, "the bed starts first and lands last")
  assert.deepEqual(header(), said(bed))
  assert.equal(header()[1], "em 2 tempos")
  const chip = lanes[1].children.find(chip => chip.dataset.id === bed.id)
  assert.equal(chip.dataset.state, "next")

  assert.equal(view.skipNext(), true)
  paint(20_250)
  assert.equal(chip.dataset.state, "skipped")
  assert.deepEqual(header(), said(then))
})

test("a band chip stays inside the usable width when the scrollbar takes horizontal space", t => {
  const {paint, lanes, box} = pauta(t)
  const band = lanes[1]
  band.clientHeight = 14
  band.getBoundingClientRect = () => ({width: LANE + 16})
  paint(38_400)
  assert.equal(band.dataset.scroll, "true")
  for (const chip of band.children) assert.ok(box(chip).right <= band.clientWidth, chip.dataset.id)
})

test("a band move counts down to where its run starts, not to where it lands", t => {
  assert.equal(startsIn({layer: "voz", beatsLeft: 5, x0: 0.9, x1: 0.9}, 2 / 18), 5)
  assert.equal(startsIn({layer: "banda", beatsLeft: 12, x0: 6 / 18, x1: 14 / 18}, 2 / 18), 4)
  assert.equal(startsIn({layer: "banda", beatsLeft: 3, x0: 0, x1: 5 / 18}, 2 / 18), 0, "already running")
  // The climb into 28.8 s starts at 26.4 s; at 24 s that is four beats away, its hit eight.
  const {paint, lanes, next} = pauta(t)
  paint(24_050) // the jet that ran into 24 s is behind the needle
  const climb = lanes[1].children.find(chip => chip.dataset.id === "subida@28800")
  assert.deepEqual(climb.children.map(part => part.textContent), ["Subida", "4", "até a virada"])
  assert.match(climb.getAttribute("aria-label"), /^Subida, em 4 tempos, /)
  assert.deepEqual(next.children.map(part => part.textContent).slice(0, 2), ["Subida", "em 4 tempos"], "the climb starts before the voice move lands")
})

test("an armed chip explains its state and can still be taken out; a sounding one is stopped, never both", t => {
  const {fx, paint, chips, calls, action, panel, doc, tick} = pauta(t)
  paint(14_000)
  tick(400) // Auto arms linha 1's throw
  assert.ok(calls[0].moveId, "Auto arms the move by its id, and the engine's reports carry it back")
  const plan = {beatMs: 600, repeats: [], tailEndMs: 19_800}
  const report = {deck: "a", ...calls[0], startMs: 18_300, endMs: 18_600, label: "linha 1", plan}
  fx.event({...report, state: "armed"})
  paint(14_400)
  const armed = chips().find(chip => chip.dataset.state === "armed")
  assert.equal(armed.getAttribute("aria-haspopup"), "dialog")
  assert.equal(armed.disabled, undefined, "the focus would fall off a disabled button")
  assert.equal(armed.children[2].textContent, "armado")
  assert.match(armed.getAttribute("aria-label"), /, armado, em \d+ tempos, ver decisão$/)
  armed.click()
  assert.equal(action.hidden, false, "most kinds have no pad: the panel reaches the move Auto holds armed")
  assert.equal(action.textContent, "Retirar do roteiro")
  paint(14_400)
  assert.equal(armed.dataset.state, "armed", "opening the decision takes nothing out")
  assert.equal(chips().filter(chip => chip.dataset.hand === "true").length, 0, "Auto's own move is never a second, “à mão” chip")
  fx.event({...report, state: "on"})
  paint(18_400)
  assert.equal(armed.dataset.state, "on")
  assert.equal(armed.children[2].textContent, "soando")
  // The panel was opened while the move waited: its "Retirar" never stops what started meanwhile.
  const before = calls.length
  action.click()
  assert.equal(calls.length, before, "a stale “Retirar do roteiro” does nothing to a move that now sounds")
  assert.equal(panel.open, false)
  armed.click()
  assert.deepEqual([action.hidden, action.textContent], [false, "Parar agora"], "most kinds have no pad: the panel stops the one effect")
  action.click()
  assert.deepEqual(calls.at(-1), {kind: report.kind, moveId: undefined}, "as a second press on its pad: the engine's own cancel, no move attached")
  assert.equal(doc.ids["dj-fxfeed-a"].textContent, `${armed.children[0].textContent} cancelado`, "the feed says it as a pad's cancel does")
  assert.equal(panel.open, false)
})

test("the decision panel opens under its control, else over it, else along the bank's bottom, and never leaves the bank", () => {
  const bank = {left: 232, top: 483, right: 692, bottom: 848} // deck A's pad bank at 1512×860
  const chip = {left: 331, top: 758, bottom: 777, width: 139}, opener = {left: 663, top: 658, bottom: 674, width: 16}
  assert.deepEqual(placeDecision({left: 351, top: 520, bottom: 543, width: 150}, bank, {width: 400, height: 112}), {left: 232, top: 547},
    "room below: 4 px under the control, centred on it as far as the bank's left side allows")
  assert.deepEqual(placeDecision(chip, bank, {width: 400, height: 112}), {left: 232, top: 642}, "no room below: over the chip, which stays in sight")
  assert.deepEqual(placeDecision(opener, bank, {width: 400, height: 293}), {left: 292, top: 555}, "room on neither side: along the bank's bottom, inside its right edge")
  assert.deepEqual(placeDecision(opener, bank, {width: 460, height: 365}), {left: 232, top: 483}, "a panel as large as the bank fills it and no more")
})

test("the explicit action removes a move and N restores the next one", t => {
  // Baixa: only the voice, so the nearest move ahead is always the one this test touches.
  const {paint, chips, view, action, count, tick} = pauta(t, {level: "baixa"})
  paint(20_000)
  tick(400) // the booth's own pass counts what can still sound from here
  const first = chips().find(chip => chip.dataset.state === "next")
  const total = Number(count().split(" de ")[1])
  first.click()
  action.click()
  paint(20_000)
  tick(400)
  assert.equal(first.dataset.state, "skipped")
  assert.equal(first.children[2].textContent, "fora do roteiro")
  assert.match(first.getAttribute("aria-label"), /fora do roteiro, ver decisão$/)
  assert.equal(first.getAttribute("aria-haspopup"), "dialog")
  assert.equal(count(), `0 de ${total - 1}`, "a move taken out leaves the total")
  assert.equal(view.skipNext(), true, "N: the nearest move ahead is the one taken out, so it comes back")
  paint(20_000)
  tick(400)
  assert.equal(first.dataset.state, "next")
  assert.equal(count(), `0 de ${total}`)
  view.skipNext()
  paint(20_000)
  assert.equal(first.dataset.state, "skipped")
})

test("a focused chip that leaves the pauta hands the focus to another, or to the pauta itself", t => {
  const {paint, chips, doc, root} = pauta(t)
  paint(14_000)
  const first = chips().find(chip => chip.dataset.state === "next")
  first.focus()
  paint(21_000) // linha 1 is more than two beats behind: its chip is gone
  assert.equal(first.parent, null)
  assert.notEqual(doc.activeElement, doc.body)
  assert.ok(chips().includes(doc.activeElement) || doc.activeElement === root)
})

test("empty lanes say the real reason", t => {
  const base = {total: 4, ahead: null}
  assert.equal(emptyText({...base, why: "sem-faixa"}), "Carregue uma faixa para ver o roteiro.")
  assert.match(emptyText({...base, why: "sem-bpm"}), /^Faixa sem BPM/)
  assert.equal(emptyText({...base, why: "vazio", reason: "faixa sem letra transcrita (sensibilidade baixa)"}),
    "Sem roteiro: faixa sem letra transcrita (sensibilidade baixa).")
  assert.equal(emptyText({...base, why: "desligado"}), "Auto desligado: o roteiro desta faixa tem 4 efeitos.")
  assert.equal(emptyText({...base, why: null, ahead: {name: "Eco voz", atMs: 60_000}}), "Nada nos próximos 16 tempos.")
  assert.equal(emptyText({...base, why: null}), "Roteiro completo nesta faixa.")
})

for (const [name, options, expected] of [
  ["no track", {track: null}, /^Carregue uma faixa/],
  ["no BPM", {bpm: 0}, /^Faixa sem BPM/],
  ["no lyrics", {level: "baixa", track: {id: "t2", lyrics: [], markers: []}}, /^Sem roteiro: faixa sem letra transcrita \(sensibilidade baixa\)\.$/],
  ["no fitting rest", {level: "baixa", track: {id: "t3", lyrics: lyrics.map(line => ({...line, gap_ms: 300})), markers: []}},
    /^Sem roteiro: nenhuma linha desta letra deixa 1 tempo de respiro \(sensibilidade baixa\)\.$/],
  ["Auto off", {auto: false}, /^Auto desligado: o roteiro desta faixa tem \d+ efeitos\.$/],
]) {
  test(`the booth reports ${name} to the pauta`, t => {
    const {paint, empty, next, chips} = pauta(t, options)
    paint(14_000)
    assert.equal(chips().length, 0)
    assert.equal(empty().hidden, false)
    assert.match(empty().textContent, expected)
    assert.equal(next.hidden, true)
  })
}

test("with nothing in the window the next move is named by the clock, then the roteiro is complete", t => {
  const {paint, empty, next} = pauta(t, {level: "baixa", track: {id: "t4", markers: [],
    lyrics: [{ms: 60_000, end_ms: 63_000, voice_end_ms: 63_000, gap_ms: 3_000, label: "longe"}]}})
  paint(20_000)
  assert.equal(empty().textContent, "Nada nos próximos 16 tempos.")
  assert.deepEqual(next.children.map(part => part.textContent), ["Salão", "em 1:03", "“longe”"])
  assert.equal(next.children[2].getAttribute("title"), "“longe”", "a narrow bank keeps the full quote available")
  paint(70_000)
  assert.equal(empty().textContent, "Roteiro completo nesta faixa.")
  assert.equal(next.hidden, true)
})

test("opening a chip inspects its live decision without skipping it and a stale action cannot touch a replacement", t => {
  const {paint, chips, panel, action, decks, fx, close} = pauta(t, {level: "baixa"})
  paint(20000)
  const chip = chips().find(button => button.dataset.state === "next")
  chip.click()
  assert.equal(panel.open, true)
  assert.equal(fx.pauta("a", 20000).items.find(row => row.id === chip.dataset.id).state, "next")
  assert.equal(action.textContent, "Retirar do roteiro")
  decks.a.loadToken++
  action.click()
  assert.equal(fx.pauta("a", 20000).items.find(row => row.id === chip.dataset.id).state, "next")
  close.click()
})

test("a loop holds the Auto countdown beyond its end, then releases the same move", t => {
  const {paint, decks, lanes, next} = pauta(t)
  decks.a.loop = {on: true, startMs: 24_000, endMs: 24_600}
  paint(24_050)
  const climb = lanes[1].children.find(chip => chip.dataset.id === "subida@28800")
  assert.deepEqual(next.children.slice(0, 2).map(el => el.textContent), ["Subida", "após o loop"])
  assert.equal(climb.children[1].textContent, "")
  assert.match(climb.getAttribute("aria-label"), /após o loop/)
  decks.a.loop.on = false
  paint(24_050)
  assert.equal(next.children[1].textContent, "em 4 tempos")
  assert.equal(climb.children[1].textContent, "4")
})

test("a loop leaves a reachable Auto move counting and a far one waiting for release", t => {
  const {paint, decks, next} = pauta(t, {level: "baixa", track: {id: "t4", markers: [],
    lyrics: [{ms: 60_000, end_ms: 63_000, voice_end_ms: 63_000, gap_ms: 3_000, label: "longe"}]}})
  decks.a.loop = {on: true, startMs: 20_000, endMs: 21_000}
  paint(20_000)
  assert.equal(next.children[1].textContent, "após o loop")
  decks.a.loop = {on: true, startMs: 55_000, endMs: 67_000}
  paint(59_000)
  assert.match(next.children[1].textContent, /^em \d+ tempos$/)
})

test("the loop bank previews the next Auto slice and follows a skipped repeat", t => {
  const compose = () => [{id: "r1", kind: "repete", layer: "banda", group: "seco",
    fromMs: 20_000, landMs: 22_000, tailMs: 22_000, sliceBeats: 1}]
  const {fx, doc, paint, tick, decks, next} = pauta(t, {compose, bpm: 120})
  const preview = doc.ids["dj-repeat-preview-a"]
  paint(2_000)
  tick(400)
  assert.equal(preview.textContent, "Auto · Repete 1 tempo × 4 em 0:20")
  assert.equal(next.children[2].textContent, "1 tempo × 4")
  decks.a.loop = {on: true, startMs: 2_000, endMs: 4_000}
  tick(400)
  assert.match(preview.textContent, /após o loop$/)
  assert.equal(fx.skip("a", "r1"), true)
  tick(400)
  assert.equal(preview.textContent, "Auto · Sem Repete previsto")
})
