import assert from "node:assert/strict"
import test from "node:test"
import {lineSpans, visibleLyrics} from "../../assets/js/dj/lyrics_lane.js"

const lines = [
  {ms: 2_000, end_ms: 4_000, label: "Vem dançar"},
  {ms: 3_500, end_ms: 9_000, label: "Olha pro céu"},
  {ms: 20_000, label: "Sem fim marcado"},
]

test("a line is cut where the next one starts and only lines inside the window are kept", () => {
  const shown = visibleLyrics(lines, 0, 10, 3)
  assert.deepEqual(shown.map(l => [l.label, l.fromS, l.toS, l.current]), [
    ["Vem dançar", 2, 3.5, true],
    ["Olha pro céu", 3.5, 9, false],
  ])
})

test("the playhead marks the line being sung and a last line without an end still gets a span", () => {
  assert.equal(visibleLyrics(lines, 0, 10, 5).find(l => l.current).label, "Olha pro céu")
  assert.deepEqual(visibleLyrics(lines, 15, 10, 21).map(l => [l.label, l.toS, l.current]), [
    ["Sem fim marcado", 25, true],
  ])
  assert.deepEqual(visibleLyrics(undefined, 0, 10, 0), [])
})

test("text may run on through the silence until the next line starts", () => {
  const [first, second] = visibleLyrics(lines, 0, 30, 0)
  assert.equal(first.textToS, 3.5)
  assert.equal(second.toS, 9)
  assert.equal(second.textToS, 20)
})

test("one definition of where each line is sung", () => {
  const spans = lineSpans([
    {ms: 2_000, end_ms: 4_000, voice_end_ms: 3_200, gap_ms: 300, label: "Vem dançar"},
    {ms: 3_500, end_ms: 9_000, gap_ms: 800, label: "Olha pro céu"},
    {ms: 20_000, end_ms: 20_000, voice_end_ms: 19_000, gap_ms: -1, label: "Fim igual ao começo"},
    {ms: 30_000, end_ms: 30_000, voice_end_ms: 31_500, gap_ms: 900, label: "Só a voz localizada"},
    {ms: 58_000, label: "Sem fim marcado"},
  ], 60_000)
  assert.deepEqual(spans.map(({line, ...span}) => span), [
    // Cut where the next line starts; the located voice end and rest are kept apart.
    {index: 0, fromMs: 2_000, toMs: 3_500, nextMs: 3_500, endMs: 4_000, voiceEndMs: 3_200, stopMs: 3_200, gapMs: 300},
    // A rest is measured from the voice end: without that end it is dropped.
    {index: 1, fromMs: 3_500, toMs: 9_000, nextMs: 20_000, endMs: 9_000, voiceEndMs: null, stopMs: 9_000, gapMs: null},
    // An end that is not after the start is no end: five seconds stand in and nothing can hang on it.
    {index: 2, fromMs: 20_000, toMs: 25_000, nextMs: 30_000, endMs: null, voiceEndMs: null, stopMs: null, gapMs: null},
    // A located voice end alone makes the line usable.
    {index: 3, fromMs: 30_000, toMs: 31_500, nextMs: 58_000, endMs: null, voiceEndMs: 31_500, stopMs: 31_500, gapMs: 900},
    // The last line stops with the recording.
    {index: 4, fromMs: 58_000, toMs: 60_000, nextMs: Infinity, endMs: null, voiceEndMs: null, stopMs: null, gapMs: null},
  ])
  assert.equal(spans[0].line.label, "Vem dançar")
})

test("rows without a start are ignored and an unknown length does not cut", () => {
  assert.deepEqual(lineSpans(undefined), [])
  const spans = lineSpans([null, {label: "sem tempo"}, {ms: 1_000, label: "só esta"}])
  assert.deepEqual(spans.map(span => [span.index, span.fromMs, span.toMs]), [[0, 1_000, 6_000]])
})

test("the last located line rests until the recording ends; an unmeasured middle line does not", () => {
  const lines = [
    {ms: 1_000, end_ms: 2_000, voice_end_ms: 2_100, label: "meio sem medida"},
    {ms: 5_000, end_ms: 7_000, voice_end_ms: 7_200, label: "fim"},
  ]
  const [middle, last] = lineSpans(lines, 30_000)
  assert.equal(middle.gapMs, null)
  assert.equal(last.gapMs, 22_800)
  assert.equal(lineSpans(lines).at(-1).gapMs, Infinity, "without a duration: until the end, whenever it is")
  assert.equal(lineSpans([{ms: 5_000, end_ms: 7_000, label: "sem voz"}], 30_000)[0].gapMs, null)
})
