import assert from "node:assert/strict"
import test from "node:test"
import {mountOutputs} from "../../assets/js/dj/outputs.js"

const device = (deviceId, groupId = deviceId) => ({kind: "audiooutput", deviceId, groupId, label: deviceId.toUpperCase()})
const ALL = [device("default", "usb"), device("usb"), device("bt"), device("ctl")]
const settle = async () => { for (let i = 0; i < 20; i++) await null }

function element(id) {
  const classes = new Set(["hidden"]), children = []
  return Object.assign(new EventTarget(), {
    id, value: "", textContent: "", disabled: false, children,
    classList: {add: c => classes.add(c), remove: c => classes.delete(c), contains: c => classes.has(c),
      toggle: (c, on) => on ? classes.add(c) : classes.delete(c)},
    appendChild(child) { children.push(child) },
    set innerHTML(_empty) { children.length = 0; this.value = "" }
  })
}

function desk({mode = "stereo"} = {}) {
  const nodes = new Map(), calls = []
  const byId = id => nodes.get(id) ?? nodes.set(id, element(id)).get(id)
  const doc = {getElementById: byId, createElement: () => ({})}
  const stream = {}
  const audio = Object.assign(byId("dj-cue-audio"), {
    sinkId: "", paused: true, srcObject: null,
    async setSinkId(id) { this.sinkId = id },
    async play() { this.paused = false },
    pause() { this.paused = true }
  })
  const ctx = Object.assign(new EventTarget(), {
    sinkId: "usb", state: "running", setSinkId() {}, async resume() { this.state = "running" }
  })
  const engine = {
    ctx, mode, cueStream: () => stream, sessionDeck: () => "a",
    cueMode() { return {mode: this.mode, maxChannels: this.mode === "quad" ? 4 : 2} },
    async setOutputDevice(id) { ctx.sinkId = id; return this.cueMode() }
  }
  const devices = Object.assign(new EventTarget(), {
    found: ALL, async enumerateDevices() { return this.found },
    async getUserMedia() { return {getTracks: () => []} }
  })
  const outputs = mountOutputs({doc, engine, devices,
    onRoom: available => calls.push(["room", available]), stopRehearsal: () => calls.push(["stop"]),
    log: text => calls.push(["log", text]), notice: text => calls.push(["notice", text])})
  const choose = async (id, value) => {
    byId(id).value = value
    byId(id).dispatchEvent(new Event("change"))
    await settle()
  }
  const list = async () => { byId("dj-cue-pick").dispatchEvent(new Event("click")); await settle() }
  return {outputs, engine, ctx, devices, audio, calls, byId, choose, list, said: () => calls.map(call => call[1])}
}

test("a four-channel controller hides and mutes the separate phones and is ready by itself", async () => {
  const {outputs, engine, audio, byId, choose, list} = desk()
  await list()
  await choose("dj-cue-device", "bt")
  assert.equal(outputs.phonesReady(), true)
  engine.mode = "quad"
  outputs.cueMode(engine.cueMode())
  assert.equal(audio.srcObject, null)
  assert.equal(byId("dj-cue-device").value, "")
  assert.equal(byId("dj-cue-device").classList.contains("hidden"), true)
  assert.match(byId("dj-cue-mode").textContent, /4 canais/)
  assert.equal(outputs.phonesReady(), true)
})

test("losing the room silences the phones and waits for an explicit choice", async () => {
  const {outputs, ctx, devices, audio, calls, byId, choose, list} = desk()
  await list()
  await choose("dj-cue-device", "bt")
  ctx.state = "suspended"
  devices.found = [device("default", "x"), device("bt"), device("ctl")]
  calls.length = 0
  devices.dispatchEvent(new Event("devicechange"))
  await settle()
  assert.deepEqual(calls.filter(([kind]) => kind !== "stop").map(call => call[0]), ["room", "notice"])
  assert.equal(outputs.roomMissing.deviceId, "usb")
  assert.equal(outputs.phonesReady(), false)
  assert.equal(audio.srcObject, null)
  assert.equal(byId("dj-cue-device").disabled, true)
  await choose("dj-out-device", "ctl")
  assert.equal(outputs.roomMissing, null)
  assert.deepEqual(calls.filter(([kind]) => kind === "room"), [["room", false], ["room", true]])
})

test("a refused room move gives both choices back and keeps the proven phones", async () => {
  const {outputs, engine, audio, byId, said, choose, list} = desk()
  await list()
  await choose("dj-cue-device", "bt")
  engine.setOutputDevice = async () => { throw new Error("driver") }
  await choose("dj-out-device", "ctl")
  assert.ok(said().includes("Não foi possível mover a mesa para essa saída."))
  assert.equal(byId("dj-out-device").disabled, false)
  assert.equal(byId("dj-cue-device").disabled, false)
  assert.equal(audio.sinkId, "bt")
  assert.equal(outputs.phonesReady(), true)
})

test("the last phones chosen win even when an earlier switch settles late", async () => {
  const {audio, byId, choose, list} = desk()
  await list()
  const slow = Promise.withResolvers()
  audio.setSinkId = async id => { if (id === "bt") await slow.promise; audio.sinkId = id }
  await choose("dj-cue-device", "bt")
  await choose("dj-cue-device", "ctl")
  assert.equal(audio.srcObject, null)
  slow.resolve()
  await settle()
  assert.equal(audio.sinkId, "ctl")
  assert.equal(audio.paused, false)
  assert.equal(byId("dj-cue-device").value, "ctl")
})

test("a device change before the DJ asks for the list only stops the rehearsal", async () => {
  const {devices, calls, byId} = desk()
  calls.length = 0
  devices.dispatchEvent(new Event("devicechange"))
  await settle()
  assert.deepEqual(calls, [["stop"]])
  assert.equal(byId("dj-out-device").children.length, 0)
})

test("leaving the booth during a room move reports nothing afterwards", async () => {
  const {outputs, engine, calls, choose, list} = desk()
  await list()
  const move = Promise.withResolvers()
  engine.setOutputDevice = () => move.promise
  await choose("dj-out-device", "ctl")
  outputs.destroy()
  calls.length = 0
  move.resolve({mode: "stereo"})
  await settle()
  assert.deepEqual(calls, [])
})
