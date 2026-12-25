// Mounts the real player, wave and transport together over a minimal DOM.
import test from "node:test"
import assert from "node:assert/strict"
import {mountRecordingPlayer} from "../../assets/js/recording_player.js"

class FakeAudio extends EventTarget {
  dataset = {}
  paused = true
  ended = false
  currentTime = 0
  readyState = 0
  src = ""
  loaded = []
  load() {
    this.loaded.push(this.src)
    this.readyState = 0
    this.currentTime = 0
    this.paused = true
  }
  play() {
    this.paused = false
    this.dispatchEvent(new Event("play"))
    return new Promise(() => {})
  }
  pause() { this.paused = true }
  removeAttribute() { this.src = "" }
}

const element = (dataset = {}) => Object.assign(new EventTarget(), {
  dataset, style: {}, hidden: false, setAttribute() {}, matches: () => false, focus() {},
})

function setup(t) {
  const audio = new FakeAudio()
  const canvas = Object.assign(element(), {clientWidth: 0})
  const row = Object.assign(element({startMs: "0"}), {
    matches: selector => selector === "[data-seg]", classList: {toggle() {}},
    getBoundingClientRect: () => ({top: 0, bottom: 0}),
  })
  const study = Object.assign(element(), {
    querySelector: () => null,
    querySelectorAll: selector => selector === "[data-seg]" ? [row] : [],
  })
  const parts = {
    "#mix-audio": audio, "#mix-player": element(), "[data-recording-wave]": canvas,
    "[data-audio-error]": element(), "[data-wave-error]": element(),
  }
  const root = Object.assign(element({
    durationMs: "18000000", audioUrl: "/sets-online/baile/audio", segmentStarts: "0", readonly: "false",
  }), {
    ownerDocument: {defaultView: {
      ResizeObserver: class { observe() {} disconnect() {} },
      matchMedia: () => ({matches: true}), cancelAnimationFrame() {},
    }},
    closest: () => study,
    querySelector: selector => parts[selector] ?? null,
    querySelectorAll: selector =>
      selector === "[data-segment-marker]" ? [element({startMs: "0", endMs: "18000000", state: "untitled"})] : [],
  })
  const player = mountRecordingPlayer(root, () => {})
  t.after(() => player.destroy())
  const press = (target, key, repeat = false) => {
    const event = new Event("keydown", {cancelable: true})
    Object.defineProperties(event, {target: {value: target}, key: {value: key}, repeat: {value: repeat}})
    study.dispatchEvent(event)
  }
  const starts = id => {
    const event = new Event("play")
    Object.defineProperty(event, "target", {value: {matches: selector => selector.includes(id)}})
    study.dispatchEvent(event)
  }
  const choose = detail => study.dispatchEvent(new CustomEvent("mix-position", {detail}))
  return {audio, canvas, row, player, press, starts, choose}
}

for (const place of ["row", "canvas"]) {
  test(`the arrows on a ${place} move a paused recording without starting its sound`, t => {
    const page = setup(t)
    page.press(page[place], "ArrowRight")
    assert.equal(page.audio.dataset.positionMs, "15000")
    assert.equal(page.audio.paused, true)
  })
}

test("holding an arrow while the recording plays asks the server for one cut, where it stopped", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {audio, canvas, press} = setup(t)
  press(canvas, " ")
  const before = audio.loaded.length
  for (let i = 0; i < 30; i++) {
    press(canvas, "ArrowRight", i > 0)
    t.mock.timers.tick(30)
  }
  assert.equal(audio.dataset.positionMs, "450000")
  assert.equal(audio.loaded.length, before)
  t.mock.timers.tick(150)
  assert.equal(audio.loaded.length, before + 1)
  assert.match(audio.src, /from=450000&/)
  assert.equal(audio.paused, false)
})

for (const [name, stop] of [
  ["Space", page => page.press(page.canvas, " ")],
  ["another player", page => page.starts("#mix-split-preview")],
  ["leaving the page", page => page.player.destroy()],
]) {
  test(`${name} right after a jump leaves the recording silent`, t => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    const page = setup(t)
    page.press(page.canvas, " ")
    page.press(page.canvas, "ArrowRight")
    stop(page)
    const {length} = page.audio.loaded
    t.mock.timers.tick(1000)
    assert.equal(page.audio.loaded.length, length)
    assert.equal(page.audio.paused, true)
  })
}

test("choosing a position from outside keeps a playing recording playing through a quick second choice", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const page = setup(t)
  page.press(page.canvas, " ")
  page.choose(60_000)
  page.choose(90_000)
  t.mock.timers.tick(150)
  assert.match(page.audio.src, /from=90000&/)
  assert.equal(page.audio.paused, false)
})

test("a page update does not erase the position of a paused recording", t => {
  const {audio, canvas, player, press} = setup(t)
  press(canvas, "ArrowRight")
  // LiveView drops the attributes its own markup does not have.
  delete audio.dataset.positionMs
  player.update()
  assert.equal(audio.dataset.positionMs, "15000")
})
