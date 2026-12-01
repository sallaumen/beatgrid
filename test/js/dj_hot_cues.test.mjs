import assert from "node:assert/strict"
import test from "node:test"
import {HOT_CUE_PADS, hotCues} from "../../assets/js/dj/hot_cues.js"

test("pads expose eight different positions and prefer the DJ's label on a shared beat", () => {
  const markers = [
    {ms: 8000, type: "outro", source: "auto"}, {ms: 8000, label: "Virada"},
    {ms: -10}, {ms: 0}, ...[16, 20, 24, 28, 32, 36, 40].map(s => ({ms: s * 1000}))
  ]
  const pads = hotCues(markers)
  assert.equal(HOT_CUE_PADS, 8)
  assert.deepEqual(pads.map(m => m.ms), [0, 8000, 16000, 20000, 24000, 28000, 32000, 36000])
  assert.equal(pads[1].label, "Virada")
  assert.equal(markers[0].type, "outro")
})

test("pads only recall positions inside the loaded audio, including its last millisecond", () => {
  const markers = [0, 7950, 7999, 8000, 12000].map(ms => ({ms}))
  assert.deepEqual(hotCues(markers, 8000).map(m => m.ms), [0, 7950, 7999])
  assert.deepEqual(hotCues(markers, 0), [])
})
