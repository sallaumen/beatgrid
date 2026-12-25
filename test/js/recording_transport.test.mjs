import test from "node:test"
import assert from "node:assert/strict"
import {mountRecordingTransport} from "../../assets/js/recording_transport.js"

const url = "/sets-online/baile/audio"

class FakeAudio extends EventTarget {
  dataset = {}
  paused = true
  ended = false
  currentTime = 0
  src = ""
  loaded = []
  plays = []

  emit(type) { this.dispatchEvent(new Event(type)) }
  removeAttribute(name) { if (name === "src") this.src = "" }
  load() {
    this.loaded.push(this.src)
    this.readyState = 0
    this.error = null
    this.currentTime = 0
    this.paused = true
    this.ended = false
  }
  play() {
    this.paused = false
    this.emit("play")
    return new Promise((resolve, reject) => this.plays.push({resolve, reject}))
  }
  pause() {
    if (this.paused) return
    this.paused = true
    this.emit("pause")
  }
  progress(seconds) {
    this.readyState = 4
    this.currentTime = seconds
    this.emit("timeupdate")
  }
  finish() {
    this.ended = true
    this.pause()
    this.emit("ended")
  }
}

function setup(duration = 16_000_000) {
  const audio = new FakeAudio()
  const times = [], playing = [], errors = []
  const transport = mountRecordingTransport(audio, {
    url, duration,
    onTime: ms => times.push(ms),
    onPlaying: active => playing.push(active),
    onError: error => errors.push(error),
  })
  return {audio, transport, times, playing, errors}
}

test("a paused recording opens and moves silently, then starts at an exact server cut", () => {
  const {audio, transport, playing, times} = setup()
  assert.equal(transport.position(), 0)
  transport.seek(14_400_123, false)
  assert.equal(transport.position(), 14_400_123)
  assert.deepEqual(audio.loaded, [])
  assert.equal(audio.paused, true)

  transport.toggle()
  assert.deepEqual(audio.loaded, [url + "?from=14400123&to=14580123"])
  assert.equal(audio.currentTime, 0)
  assert.equal(playing.at(-1), true)
  audio.progress(2.123)
  assert.equal(audio.dataset.positionMs, "14402246")
  assert.equal(transport.position(), 14_402_246)
  assert.equal(times.at(-1), 14_402_246)
  transport.pause()
  assert.equal(playing.at(-1), false)
  transport.toggle()
  assert.equal(audio.loaded.length, 1)
  assert.equal(audio.currentTime, 2.123)
})

test("every jump takes a new cut, including jumps inside a playing cut", () => {
  const {audio, transport} = setup()
  transport.seek(-1)
  assert.equal(audio.src, url + "?from=0&to=180000")
  audio.progress(22)
  transport.seek(23_000)
  assert.equal(audio.src, url + "?from=23000&to=203000")
  assert.equal(audio.currentTime, 0)
  transport.seek(25_000, false)
  assert.equal(audio.paused, true)
  assert.equal(transport.position(), 25_000)
  audio.emit("timeupdate")
  assert.equal(transport.position(), 25_000)
  transport.toggle()
  assert.equal(audio.src, url + "?from=25000&to=205000")
})

test("ended follows the requested boundary, not encoder padding or a duplicate event", () => {
  const {audio, transport, playing} = setup(373_000)
  transport.seek(10_000)
  audio.progress(180.021)
  assert.equal(transport.position(), 190_000)
  audio.finish()
  assert.equal(audio.src, url + "?from=190000&to=370000")
  audio.emit("ended")
  assert.equal(audio.loaded.length, 2)
  assert.equal(playing.at(-1), true)

  audio.finish()
  assert.equal(audio.src, url + "?from=368000&to=373000")
  assert.equal(audio.currentTime, 2)
  assert.equal(transport.position(), 370_000)
  audio.finish()
  assert.equal(transport.position(), 373_000)
  assert.equal(playing.at(-1), false)
  assert.equal(audio.loaded.length, 3)
  transport.toggle()
  assert.equal(audio.src, url + "?from=0&to=180000")
})

test("the last seconds stay inside the minimum valid range and End remains silent", () => {
  const {audio, transport} = setup(185_000)
  transport.seek(184_500)
  assert.equal(audio.src, url + "?from=180000&to=185000")
  assert.equal(audio.currentTime, 4.5)
  audio.progress(4.75)
  assert.equal(transport.position(), 184_750)
  transport.seek(190_000)
  assert.equal(transport.position(), 185_000)
  assert.equal(audio.paused, true)
})

test("very short and unmeasured recordings use the original URL without invalid cuts", () => {
  for (const duration of [4_999, 0, NaN]) {
    const {audio, transport} = setup(duration)
    transport.seek(1_500)
    assert.deepEqual(audio.loaded, [url])
    assert.equal(audio.currentTime, 1.5)
    audio.progress(2.25)
    assert.equal(transport.position(), 2_250)
    audio.finish()
    assert.equal(audio.loaded.length, 1)
    transport.toggle()
    assert.equal(audio.currentTime, 0)
  }
})

test("late play failures and queued media events cannot overwrite the latest jump", async () => {
  const {audio, transport, errors, playing} = setup()
  transport.seek(10_000)
  transport.seek(400_000)
  audio.plays[0].reject(new Error("aborted old cut"))
  audio.emit("pause")
  audio.emit("error")
  audio.emit("ended")
  await Promise.resolve()
  assert.equal(transport.position(), 400_000)
  assert.equal(playing.at(-1), true)
  assert.deepEqual(errors, [])

  audio.error = new Error("bad bytes")
  audio.emit("error")
  audio.plays[1].reject(audio.error)
  await Promise.resolve()
  assert.equal(errors.length, 1)
  assert.equal(playing.at(-1), false)
  transport.toggle()
  assert.equal(audio.loaded.length, 3)
  assert.equal(audio.src, url + "?from=400000&to=580000")
})

test("pause from another player, denied play, and teardown settle only the active request", async () => {
  const {audio, transport, times, errors, playing} = setup()
  transport.seek(100_000)
  audio.progress(1.5)
  audio.pause()
  assert.equal(playing.at(-1), false)
  audio.plays[0].reject(new Error("interrupted"))
  await Promise.resolve()
  assert.deepEqual(errors, [])
  transport.toggle()
  audio.plays[1].reject(new Error("play denied"))
  await Promise.resolve()
  assert.equal(playing.at(-1), false)
  assert.equal(errors.length, 1)
  transport.toggle()
  transport.destroy()
  const count = times.length
  audio.plays[2].reject(new Error("gone"))
  audio.progress(5)
  audio.finish()
  transport.toggle()
  await Promise.resolve()
  assert.equal(times.length, count)
  assert.equal(errors.length, 1)
  assert.equal(audio.src, "")
  assert.equal(audio.paused, true)
})

test("prepare just the next cut, use it once and release it on a jump", async () => {
  const {audio, transport} = setup()
  const calls = [], cleaned = []
  audio.ownerDocument = {defaultView: {
    fetch: async path => { calls.push(path); return {ok: true, blob: async () => ({})} },
    URL: {createObjectURL: () => "blob:next", revokeObjectURL: src => cleaned.push(src)},
  }}
  transport.seek(1_000)
  audio.progress(150)
  assert.deepEqual(calls, [])
  audio.progress(176)
  audio.progress(177)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(calls, [url + "?from=181000&to=361000"])
  audio.finish()
  assert.equal(audio.src, "blob:next")
  assert.equal(transport.position(), 181000)
  transport.seek(20000)
  assert.deepEqual(cleaned, ["blob:next"])
  assert.equal(audio.src, url + "?from=20000&to=200000")
})
