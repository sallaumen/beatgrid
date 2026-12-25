import assert from "node:assert/strict"
import test from "node:test"
import Player from "../../assets/js/player.js"
import {mountSeamAudition} from "../../assets/js/seam_audition.js"

// Exercise the same player hook as the Library. Only the media clock and DOM are fake.
function fixture(t, canPlay = async () => true) {
  const frames = new Set()
  const win = Object.assign(new EventTarget(), {
    location: {href: "https://beatgrid.test/"},
    requestAnimationFrame(fn) { frames.add(fn); return fn },
    cancelAnimationFrame(fn) { frames.delete(fn) },
  })
  const audio = Object.assign(new EventTarget(), {
    dataset: {}, paused: true, currentTime: 0, src: "", currentSrc: "",
    removeAttribute(key) { delete this[key] },
    getAttribute(key) { return this[key] },
    load() {
      this.pause()
      this.ended = false
      this.readyState = 0
      this.currentTime = 0
    },
    ready() {
      this.currentSrc = new URL(this.src, win.location.href).href
      this.readyState = 1
      this.duration = 200
      this.dispatchEvent(new Event("loadedmetadata"))
      this.dispatchEvent(new Event("seeking"))
      this.dispatchEvent(new Event("seeked"))
      this.dispatchEvent(new Event("playing"))
    },
    pause() {
      if (this.paused) return
      this.paused = true
      this.dispatchEvent(new Event("pause"))
    },
    play() {
      this.paused = false
      this.dispatchEvent(new Event("play"))
      return Promise.resolve()
    },
  })
  const doc = Object.assign(new EventTarget(), {
    defaultView: win, body: {dataset: {}},
    getElementById(id) { return id === "player-audio" ? audio : null },
  })
  let seam, player
  t.after(() => { seam?.destroy(); player?.destroyed() })
  for (const [key, value] of Object.entries({window: win, document: doc})) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
  const selections = []
  player = Object.assign(Object.create(Player), {
    el: audio, handleEvent() {},
    pushEvent(event, params) { if (event === "now_playing") selections.push(params.id) },
  })
  player.mounted()
  const panel = Object.assign(new EventTarget(), {
    ownerDocument: doc, isConnected: true,
    dataset: {outId: "a", inId: "b", outMs: "96000", inMs: "12000", outBpm: "120", inBpm: "96"},
    style: {setProperty(key, value) { this[key] = value }, removeProperty(key) { delete this[key] }},
  })
  const buttons = ["pair", "out", "in"].map(audition => ({
    dataset: {audition}, setAttribute(key, value) { this[key] = value },
    closest() { return this },
  }))
  panel.querySelectorAll = () => buttons
  seam = mountSeamAudition(panel, {canPlay})
  const click = async (name = "pair") => {
    const target = buttons.find(b => b.dataset.audition === name)
    const event = new Event("click")
    Object.defineProperty(event, "target", {value: target})
    panel.dispatchEvent(event)
    await Promise.resolve()
  }
  const at = seconds => {
    audio.currentTime = seconds
    for (const fn of [...frames]) { frames.delete(fn); fn() }
  }
  return {at, audio, click, panel, seam, selections}
}

test("the outgoing cut starts 16 beats early and hands off exactly once at the media clock", async t => {
  const {at, audio, click, panel, selections} = fixture(t)
  await click()
  audio.ready()
  assert.equal(audio.currentTime, 88)
  at(95.99)
  assert.deepEqual(selections, ["a"])
  assert.equal(panel.dataset.auditionSide, "out")
  at(96)
  assert.deepEqual(selections, ["a", "b"])
  audio.dispatchEvent(new Event("ended")) // stale notification from the outgoing recording
  audio.ready()
  assert.equal(audio.currentTime, 12)
  at(17)
  assert.equal(panel.dataset.auditionSide, "in")
  assert.equal(panel.style["--audition-at"], "62.5%")
  at(22)
  assert.equal(audio.paused, true)
  assert.deepEqual(selections, ["a", "b"])
})

test("a natural end before the cue also hands off, even when pause arrives first", async t => {
  const {at, audio, click, selections} = fixture(t)
  await click()
  audio.ready()
  at(94)
  audio.ended = true
  audio.pause()
  audio.dispatchEvent(new Event("ended"))
  assert.deepEqual(selections, ["a", "b"])
  audio.ready()
  at(13)
  assert.deepEqual(selections, ["a", "b"])
})

const replace = audio => audio.dispatchEvent(new CustomEvent("beatgrid:play", {
  detail: {id: "request", src: "/audio/request", at_ms: 100_000},
}))

for (const [name, interrupt] of [
  ["pause", audio => audio.pause()],
  ["seek", audio => audio.dispatchEvent(new Event("seeking"))],
  ["another track", audio => { replace(audio); audio.ready() }],
  ["a deck taking over", () => window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))],
]) {
  test(name + " cancels the cut and releases the player to the DJ", async t => {
    const {at, audio, click, selections, seam} = fixture(t)
    await click()
    audio.ready()
    at(90)
    interrupt(audio)
    const paused = audio.paused
    at(100)
    seam.stop()
    assert.equal(selections.includes("b"), false)
    assert.equal(audio.paused, paused)
  })
}

test("a second press cancels the load before the metadata arrives", async t => {
  const {audio, click, selections} = fixture(t)
  await click()
  await click()
  audio.ready()
  assert.equal(audio.paused, true)
  assert.deepEqual(selections, ["a"])
})

test("a late booth reply cannot start the previous candidate", async t => {
  let allow
  const {click, panel, seam, selections} = fixture(t, () => new Promise(resolve => { allow = resolve }))
  await click()
  panel.dataset.inId = "new"
  seam.update()
  allow(true)
  await Promise.resolve()
  assert.deepEqual(selections, [])
})

test("an occupied booth keeps the player silent", async t => {
  const {click, selections} = fixture(t, async () => false)
  await click()
  assert.deepEqual(selections, [])
})

test("listening to the two sides separately never arms an automatic handoff", async t => {
  const {at, audio, click, selections} = fixture(t)
  await click("out")
  audio.ready()
  at(96)
  assert.equal(audio.paused, true)
  assert.deepEqual(selections, ["a"])
  await click("in")
  audio.ready()
  assert.equal(audio.currentTime, 12)
  await click("in")
  assert.equal(audio.paused, true)
  assert.deepEqual(selections, ["a", "b"])
})
