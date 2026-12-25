import assert from "node:assert/strict"
import test from "node:test"
import NightPortrait, {trackList} from "../../assets/js/night_portrait.js"

test("the copied list carries each record's hour, and the sets of a group", () => {
  const night = {name: "Noite completa", tracks: [
    {at: 0, title: "Xote", artist: "Trio", block: "Abertura"},
    {at: 60, title: "03 faixa.mp3", artist: ""},
    {at: 120, title: "Baião", artist: "Nara", block: "Madrugada"},
  ]}
  assert.equal(trackList(night, s => "22:0" + s / 60), [
    "Noite completa", "", "Abertura", "22:00 Xote · Trio", "22:01 03 faixa.mp3", "", "Madrugada", "22:02 Baião · Nara",
  ].join("\n"))
})

test("17 sets keep room for every wave and its title in a low notebook window", async t => {
  // Check geometry before loading samples. A negative relief can send the
  // contour loop backwards forever once a track has a measured energy.
  const tracks = Array.from({length: 34}, (_, i) => ({
    id: String(i), block: i % 2 ? null : "Set " + i / 2, title: "Xote " + i, ms: 180_000,
    breather: i % 2 === 0, gone: true,
  }))
  const width = 1056, height = 480, text = [], strokes = []
  const pen = {
    setTransform() {}, clearRect() {}, setLineDash() {}, save() {}, restore() {}, translate() {},
    fillText(word) { text.push(word) }, measureText(word) { return {width: word.length * 7} },
    fillRect(x, y, w, h) { if (w === 1.5) strokes.push(h) },
  }
  const node = () => ({
    style: {setProperty() {}}, focus() {}, dataset: {}, addEventListener() {}, setAttribute() {},
    querySelector: node, append() {}, appendChild: child => child, querySelectorAll: () => [],
    toBlob() {},
    getBoundingClientRect: () => ({width, height}), getContext: () => pen,
    clientWidth: width, clientHeight: height, scrollTop: 0,
  })
  const buttons = tracks.map(node), nodes = new Map()
  const find = selector => {
    if (!nodes.has(selector)) nodes.set(selector, node())
    return nodes.get(selector)
  }
  find("#night-recs").querySelectorAll = () => buttons
  const book = find("#night-book")
  book.showModal = () => { book.open = true }
  book.querySelector = find
  find("[data-poster=art]").replaceChildren = () => {}
  const el = {querySelector: find, dataset: {night: JSON.stringify({
    name: "Noite completa", tracks, folders: {}, playing: {}, gap: 2,
  })}}
  let resize
  const scope = {
    window: node(), devicePixelRatio: 2, matchMedia: () => ({matches: true}),
    cancelAnimationFrame() {}, ResizeObserver: class {constructor(fn) {resize = fn} observe() {} disconnect() {}},
    document: {...node(), fonts: {ready: Promise.resolve()}, createElement: node, getElementById: () => null},
  }
  Object.assign(globalThis, scope)
  const view = {el, handleEvent() {}}
  t.after(() => {
    view.portrait?.destroy()
    for (const key of Object.keys(scope)) delete globalThis[key]
  })

  NightPortrait.mounted.call(view)
  await document.fonts.ready

  const step = parseFloat(buttons[2].style.top) - parseFloat(buttons[0].style.top)
  assert.ok(step >= 80, "only " + step + "px per set leaves no room for the wave above two lines of text")
  assert.ok(parseFloat(buttons.at(-1).style.top) > height)
  for (const selector of ["#night-save", "#night-story"]) {
    text.length = strokes.length = 0
    find(selector).onclick()
    assert.equal(book.open, true)
    assert.ok(text.includes("Xote 0"))
    assert.ok(!text.includes("Xote 2"))
    find("[data-poster=next]").onclick()
    assert.ok(text.includes("Xote 2"))
    text.length = strokes.length = 0
    find("[data-poster=all]").onclick()
    assert.equal(strokes.length, 17, "each pause is still drawn on " + selector)
    assert.ok(strokes.every(h => h > 0), "the drawing has positive height on " + selector)
    assert.ok(tracks.every(track => text.includes(track.title) && (!track.block || text.includes(track.block))))
  }
  find("#night-stage").clientWidth = 375
  resize()
  await new Promise(resolve => setTimeout(resolve, 120))
  assert.ok(parseFloat(buttons[0].style.width) >= 140, "Leave room for the first track title and time")
  for (const selector of ["#night-live", "#night-land"]) {
    const canvas = find(selector)
    assert.ok(canvas.height <= height * devicePixelRatio, selector + " should only cover the visible stage")
  }
})

test("End prioritizes the selected wave and neighbours without starting extra reads", async () => {
  const {prioritizeWaves} = await import("../../assets/js/night_portrait.js")
  const waiting = [2, 3, 4, 5, 6, 7, 8].map(i => ({i}))
  prioritizeWaves(waiting, 8)
  assert.deepEqual(waiting.map(t => t.i), [8, 7, 6, 2, 3, 4, 5])
  waiting.shift()
  prioritizeWaves(waiting, 3)
  assert.deepEqual(waiting.map(t => t.i), [3, 2, 4, 5, 7, 6])
})

test("a keyboard tooltip never covers a focused wave at the top of the screen", async () => {
  const {tipTop} = await import("../../assets/js/night_portrait.js")
  assert.ok(tipTop({top: 89, bottom: 183}, 146, 720) > 183)
  assert.ok(tipTop({top: 560, bottom: 658}, 146, 720) + 146 < 560)
})
