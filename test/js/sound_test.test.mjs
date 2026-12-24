import assert from "node:assert/strict"
import test from "node:test"
import SoundTest from "../../assets/js/sound_test.js"

const audio = paused => ({paused, ended: false})

function mount(t, {elsewhere = false, player, resumes = true, devices, server} = {}) {
  const contexts = [], pushed = []
  class Context {
    constructor() {
      contexts.push(this)
      Object.assign(this, {state: "suspended", currentTime: 0, sinkId: "", destination: {}, tones: []})
    }
    async resume() { if (resumes) this.state = "running"; else await new Promise(() => {}) }
    createGain() { return {gain: {setValueAtTime() {}, linearRampToValueAtTime: v => { this.peak = Math.max(this.peak ?? 0, v) }}, connect: node => node} }
    createStereoPanner() { const node = {pan: {value: 0}, connect: next => next}; this.pan = node; return node }
    createOscillator() {
      const tone = {frequency: {value: 0}, connect: next => next, stop() {}}
      tone.start = at => this.tones.push({at, pan: this.pan.pan.value})
      return tone
    }
    async close() { this.state = "closed" }
  }
  const media = Object.assign(new EventTarget(), {enumerateDevices: async () => devices ?? []})
  const globals = {
    AudioContext: Context,
    navigator: {mediaDevices: media},
    document: {getElementById: id => id === "player-audio" ? player ?? null : null}
  }
  for (const [key, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => previous ? Object.defineProperty(globalThis, key, previous) : delete globalThis[key])
  }
  t.mock.timers.enable({apis: ["setTimeout"]})
  const hook = Object.assign(Object.create(SoundTest), {
    el: new EventTarget(),
    async pushEvent(event, payload) {
      pushed.push([event, payload])
      if (event !== "sound_probe") return {}
      return server ? server() : {playing: elsewhere}
    }
  })
  hook.mounted()
  t.after(() => hook.destroyed())
  const settle = async () => {
    for (let round = 0; round < 6; round++) {
      for (let i = 0; i < 20; i++) await null
      t.mock.timers.tick(1000)
    }
  }
  const click = async () => {
    const event = new Event("click")
    Object.defineProperty(event, "target", {value: {closest: selector => selector === "[data-sound-play]" ? {} : null}})
    hook.el.dispatchEvent(event)
    await settle()
  }
  return {hook, media, contexts, pushed, click}
}

test("plays a quiet tone left then right, closes the context and asks", async t => {
  const {contexts, pushed, click} = mount(t, {devices: [
    {kind: "audioinput", deviceId: "default", label: "Mic"},
    {kind: "audiooutput", deviceId: "default", label: "Mesa USB"}
  ]})
  await click()
  const [ctx] = contexts
  assert.deepEqual(ctx.tones.map(tone => tone.pan), [-1, 1])
  assert.ok(ctx.tones[1].at > ctx.tones[0].at)
  assert.ok(ctx.peak <= 0.15, "loud enough to hear, never a blast")
  assert.equal(ctx.state, "closed")
  assert.deepEqual(pushed, [["sound_probe", {}], ["sound_played", {device: "Mesa USB"}]])
})

test("an unnamed output is reported as unnamed", async t => {
  const {pushed, click} = mount(t, {devices: [{kind: "audiooutput", deviceId: "default", label: ""}]})
  await click()
  assert.deepEqual(pushed.at(-1), ["sound_played", {device: null}])
})

test("stays silent over this window's player", async t => {
  const {contexts, pushed, click} = mount(t, {player: audio(false)})
  await click()
  assert.equal(contexts.length, 0)
  assert.deepEqual(pushed, [["sound_refused", {reason: "playing"}]])
})

test("stays silent when another window is playing a set", async t => {
  const {contexts, pushed, click} = mount(t, {elsewhere: true, player: audio(true)})
  await click()
  assert.deepEqual(contexts[0].tones, [])
  assert.equal(contexts[0].state, "closed")
  assert.deepEqual(pushed.at(-1), ["sound_refused", {reason: "playing"}])
})

test("a browser that never unlocks audio is not a tone the DJ missed", async t => {
  const {contexts, pushed, click} = mount(t, {resumes: false})
  await click()
  assert.deepEqual(contexts[0].tones, [])
  assert.equal(contexts[0].state, "closed")
  assert.deepEqual(pushed.at(-1), ["sound_refused", {reason: "blocked"}])
})

test("a lost connection plays nothing: nobody knows whether the booth is on", async t => {
  const {contexts, click} = mount(t, {server: () => Promise.reject(new Error("disconnected"))})
  await click()
  assert.deepEqual(contexts[0].tones, [])
  assert.equal(contexts[0].state, "closed")
})

test("one test at a time, and a device change asks again", async t => {
  const {hook, media, contexts, pushed, click} = mount(t)
  await Promise.all([click(), click()])
  assert.equal(contexts.length, 1)
  media.dispatchEvent(new Event("devicechange"))
  assert.deepEqual(pushed.at(-1), ["sound_devices_changed", {}])
  hook.destroyed()
  const before = pushed.length
  media.dispatchEvent(new Event("devicechange"))
  assert.equal(pushed.length, before)
})
