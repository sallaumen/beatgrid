import assert from "node:assert/strict"
import test from "node:test"
import {recordingTrace, restingKey, waveView, waveCommand, segmentAt} from "../../assets/js/recording_wave.js"

test("bars average decoded quarter seconds and do not stretch the last level into a gap", () => {
  const trace = recordingTrace(Uint8Array.of(200, 0, 0, 100))
  assert.equal(trace.duration, 1000)
  assert.equal(trace.mean(0, 1000), 75)
  assert.equal(trace.mean(250, 750), 0)
  assert.equal(trace.mean(125, 375), 100)
  assert.equal(trace.mean(870, 900), 100)
  assert.equal(trace.mean(1000, 1200), 0)
  assert.equal(trace.peak(500), 100)
  assert.equal(trace.peak(250), 200)
})

test("zoom keeps the pointer over the same instant and never scrolls beyond the recording", () => {
  assert.deepEqual(waveView(7_200_000, 60_000, 180_000, .75), {from: 135_000, span: 60_000})
  assert.deepEqual(waveView(90_000, 60_000, 4_000), {from: 0, span: 60_000})
  assert.deepEqual(waveView(90_000, 60_000, 89_000), {from: 30_000, span: 60_000})
  assert.deepEqual(waveView(90_000, 300_000, 80_000), {from: 0, span: 90_000})
})

const segments = [
  {start: 0, end: 142_000, state: "in_library"},
  {start: 142_000, end: 280_000, state: "untitled"},
  {start: 290_000, end: 465_000, state: "missing"},
  {start: 465_000, end: 700_000, state: "untitled"},
]
const command = (key, at, shiftKey = false) => waveCommand({key, shiftKey}, at, segments, 700_000)

test("titles follow half-open intervals and never bridge an unlabelled gap", () => {
  assert.equal(segmentAt(segments, 142_000), segments[1])
  assert.equal(segmentAt(segments, 281_000), undefined)
  assert.equal(segmentAt([], 0), undefined)
})

test("jumps use the absolute clock even far beyond the first playback chunk", () => {
  assert.deepEqual(command("ArrowLeft", 421_000), {seek: 406_000})
  assert.deepEqual(command("ArrowRight", 421_000, true), {seek: 422_000})
  assert.deepEqual(command("ArrowLeft", 3_000), {seek: 0})
  assert.deepEqual(command("End", 0), {seek: 699_999})
  assert.deepEqual(command("Home", 541_000), {seek: 0})
  assert.deepEqual(command("ArrowUp", 291_000), {seek: 142_000})
  assert.deepEqual(command("ArrowDown", 291_000), {seek: 465_000})
  assert.deepEqual(command("s", 421_000), {split: 421_000})
})

test("V visits only untitled segments and wraps, while typing and modified shortcuts stay native", () => {
  assert.deepEqual(command("v", 0), {seek: 142_000, untitled: true})
  assert.deepEqual(command("V", 142_000), {seek: 465_000, untitled: true})
  assert.deepEqual(command("v", 470_000), {seek: 142_000, untitled: true})
  assert.equal(waveCommand({key: "v"}, 0, [], 700_000), null)
  assert.equal(waveCommand({key: "v", target: {tagName: "INPUT"}}, 0, segments, 700_000), null)
  assert.equal(waveCommand({key: "s", ctrlKey: true}, 0, segments, 700_000), null)
  assert.equal(waveCommand({key: " ", repeat: true}, 0, segments, 700_000), null)
})

test("only the keys the page names act before the wave has the focus", () => {
  for (const key of [" ", "s", "V", "0", "+", "-", "=", "ArrowLeft", "ArrowRight"]) assert.ok(restingKey(key), key)
  for (const key of ["ArrowUp", "ArrowDown", "Home", "End", "Enter", "Tab", "c"]) assert.ok(!restingKey(key), key)
})

test("the mounted slider routes absolute seeks through the player, updates selection and detaches", async t => {
  const {mountRecordingWave} = await import("../../assets/js/recording_wave.js")
  const jumps = [], splits = [], active = new Set()
  let ms = 0
  const element = (dataset = {}) => Object.assign(new EventTarget(), {
    dataset, style: {}, setAttribute(key, value) { this[key] = value },
    matches() { return false }, focus() {},
  })
  const canvas = Object.assign(element(), {clientWidth: 0, getBoundingClientRect: () => ({left: 50, width: 400})})
  const timeline = element({durationMs: "700000"})
  const markers = segments.map(s => element({startMs: s.start, endMs: s.end, state: s.state}))
  const rows = segments.map(({start}, i) => Object.assign(element({startMs: start}), {
    classList: {toggle(cls, on) { if (on) active.add(i); else active.delete(i) }},
  }))
  const study = element()
  const root = Object.assign(element(), {
    ownerDocument: {defaultView: {
      ResizeObserver: class { observe() {} disconnect() {} },
      matchMedia: () => ({matches: true}), cancelAnimationFrame() {},
    }},
    closest: () => study,
    querySelector: selector => ({"#mix-timeline": timeline, "[data-recording-wave]": canvas})[selector],
    querySelectorAll: selector => selector === "[data-segment-marker]" ? markers : [],
  })
  study.querySelector = () => null
  study.querySelectorAll = selector => selector === "[data-seg]" ? rows : []
  const wave = mountRecordingWave(root, {
    seek(at) { ms = at; jumps.push(at) }, position: () => ms, split: at => splits.push(at),
  })
  t.after(() => wave.destroy())
  const press = key => {
    const event = new Event("keydown", {cancelable: true})
    Object.defineProperties(event, {target: {value: canvas}, key: {value: key}})
    study.dispatchEvent(event)
  }
  canvas.dispatchEvent(Object.assign(new Event("click"), {clientX: 250}))
  press("v")
  press("s")
  assert.deepEqual(jumps, [350_000, 465_000])
  assert.deepEqual(splits, [465_000])
  assert.deepEqual([...active], [3])
  assert.match(canvas["aria-valuetext"], /^07:45, /)
  root.dataset.durationMs = "60001"
  root.dataset.waveUrl = "/wave"
  root.ownerDocument.defaultView.fetch = async () => ({ok: true, arrayBuffer: () => new ArrayBuffer(241)})
  await wave.reload()
  press("End")
  assert.equal(jumps.pop(), 60000)
  wave.destroy()
  press("Home")
  assert.equal(jumps.length, 2)
})

test("the filtered list owns vertical keys on focused rows even with a trace", () => {
  const target = {matches: selector => selector === "[data-seg]"}
  for (const key of ["ArrowUp", "ArrowDown"]) {
    assert.equal(waveCommand({target, key}, 291_000, segments, 700_000), null)
  }
})

test("V and the current chapter share the last open chapter's resolved bounds", () => {
  const last = {state: "untitled", start: 396_000, end: 500_000}
  const resolved = [{state: "missing", start: 0, end: 396_000}, last]
  assert.deepEqual(waveCommand({key: "V"}, 1_000, resolved, 500_000), {seek: 396_000, untitled: true})
  assert.equal(segmentAt(resolved, 396_000), last)
  assert.equal(segmentAt(resolved, 499_999), last)
  assert.equal(segmentAt(resolved, 500_000), undefined)
})
