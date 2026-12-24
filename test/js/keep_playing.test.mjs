import assert from "node:assert/strict"
import test from "node:test"
import {boothSounding, keepPageWhilePlaying} from "../../assets/js/keep_playing.js"

function page(t, playing) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const nodes = {}
  const browser = new EventTarget()
  for (const [key, value] of Object.entries({window: browser, document: {getElementById: id => nodes[id] ?? null}})) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
  const play = id => { nodes[id] = {paused: false, ended: false} }
  if (playing) play(playing)
  const calls = []
  const socket = {
    reloadWithJitter() { calls.push("reload") },
    disconnect() { calls.push("disconnect") },
    connect() { calls.push("connect") },
  }
  keepPageWhilePlaying(socket)
  const leave = () => {
    const event = new Event("beforeunload", {cancelable: true})
    browser.dispatchEvent(event)
    return event.defaultPrevented
  }
  return {socket, calls, nodes, leave, tick: ms => t.mock.timers.tick(ms)}
}

for (const id of ["dj-audio-a", "dj-audio-b", "player-audio"]) {
  test(`a refused mount never reloads the page while ${id} plays`, t => {
    const {socket, calls, tick} = page(t, id)
    socket.reloadWithJitter({})
    socket.reloadWithJitter({})
    tick(1999)
    assert.deepEqual(calls, ["disconnect"])
    tick(1)
    assert.deepEqual(calls, ["disconnect", "connect"])
    socket.reloadWithJitter({})
    assert.deepEqual(calls, ["disconnect", "connect", "disconnect"], "it keeps trying while the server is out")
  })
}

test("a silent page still reloads", t => {
  const {socket, calls, nodes} = page(t)
  nodes["dj-audio-a"] = {paused: true, ended: false}
  nodes["dj-audio-b"] = {paused: false, ended: true}
  assert.equal(boothSounding(), false)
  socket.reloadWithJitter({})
  assert.deepEqual(calls, ["reload"])
})

test("the browser asks before unloading a booth that is playing", t => {
  const {nodes, leave} = page(t)
  assert.equal(leave(), false)
  nodes["dj-audio-b"] = {paused: false, ended: false}
  assert.equal(leave(), true)
})
