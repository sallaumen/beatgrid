import assert from "node:assert/strict"
import test from "node:test"
import {finaleSpot, nextAutoSpot, ringReading, suggestions, throwShapes} from "../../assets/js/dj/fx_visuals.js"
import {findSpot, planFor} from "../../assets/js/dj/one_click_fx.js"

// 120 BPM: one beat = 500 ms. Lines as the server refines them.
const lines = [
  {ms: 2_000, end_ms: 5_000, voice_end_ms: 5_100, gap_ms: 300, label: "intro cantada"},
  {ms: 18_000, end_ms: 21_000, voice_end_ms: 21_200, gap_ms: 1_200, label: "vem dançar"},
  {ms: 22_400, end_ms: 25_000, voice_end_ms: 24_900, gap_ms: 2_100, label: "olha pro céu"},
  {ms: 27_000, end_ms: 30_000, voice_end_ms: 30_100, gap_ms: 2_600, label: "luz no salão"},
  {ms: 32_700, end_ms: 35_000, voice_end_ms: 35_000, gap_ms: 4_000, label: "ai, ai"},
]

test("suggestions mark only the line ends whose rest holds a repeat", () => {
  assert.deepEqual(suggestions(lines, 120).map(s => [s.atMs, s.beats]), [[21_200, 2.4], [24_900, 4.2], [30_100, 5.2], [35_000, 8]])
  assert.deepEqual(suggestions([{ms: 0, end_ms: 900, label: "sem refino"}], 120), [])
})

test("the automatic copilot spends a budget of three, skips neighbours and waits past the intro", () => {
  // Before 16 bars (32 beats = 16 s) nothing; the first rest of 2+ beats after it, armed within 8 beats.
  assert.equal(nextAutoSpot({lines, bpm: 120, positionMs: 1_000, used: 0, lastIndex: -1}), null)
  assert.deepEqual(nextAutoSpot({lines, bpm: 120, positionMs: 21_500, used: 0, lastIndex: -1}),
    {index: 2, kind: "eco", line: lines[2]})
  // The very next line is a neighbour of the last throw: wait for the one after.
  assert.equal(nextAutoSpot({lines, bpm: 120, positionMs: 25_200, used: 1, lastIndex: 2}), null)
  // The last sung line rings in the room.
  assert.deepEqual(nextAutoSpot({lines, bpm: 120, positionMs: 31_000, used: 1, lastIndex: 2}),
    {index: 4, kind: "salao", line: lines[4]})
  assert.equal(nextAutoSpot({lines, bpm: 120, positionMs: 31_000, used: 3, lastIndex: 2}), null)
  // The first line of a song is a candidate too: before any throw there is no neighbour.
  const first = [{ms: 15_000, end_ms: 17_000, voice_end_ms: 17_000, gap_ms: 1_500, label: "abre"}]
  assert.equal(nextAutoSpot({lines: first, bpm: 120, positionMs: 14_000, used: 0, lastIndex: -1})?.index, 0)
})

test("the copilot and the engine agree on which line can carry a throw", () => {
  // Located by the voice step, no length from Whisper (it ended where it started).
  const voiceOnly = [{ms: 2_000, end_ms: 4_000, label: "abre"},
    {ms: 20_000, end_ms: 20_000, voice_end_ms: 21_000, gap_ms: 2_000, label: "ê"}]
  const next = nextAutoSpot({lines: voiceOnly, bpm: 120, positionMs: 18_500, used: 0, lastIndex: -1})
  assert.equal(next.line, voiceOnly[1])
  assert.equal(findSpot(next.kind, {positionMs: 18_500, bpm: 120, lyrics: [next.line]}).anchor, "voz")
  assert.deepEqual(suggestions(voiceOnly, 120).map(s => s.atMs), [21_000])
  // A voice end before the line starts is no voice end, for the marks as for the throw.
  const broken = [voiceOnly[0], {ms: 20_000, end_ms: 22_000, voice_end_ms: 19_000, gap_ms: 2_000, label: "x"}]
  assert.deepEqual(suggestions(broken, 120), [])
  assert.equal(nextAutoSpot({lines: broken, bpm: 120, positionMs: 18_500, used: 0, lastIndex: -1}), null)
})

test("the jog ring counts the last four beats, then drains with the tail", () => {
  const spot = findSpot("eco", {positionMs: 20_000, bpm: 120, lyrics: lines})
  const live = {kind: "eco", state: "armed", startMs: spot.startMs, endMs: spot.endMs, plan: planFor(spot, {bpm: 120})}
  assert.deepEqual(ringReading([live], 18_000), {mode: "idle"})
  assert.deepEqual(ringReading([live], 19_000), {mode: "count", kind: "eco", beatsLeft: 4})
  assert.deepEqual(ringReading([live], 20_350), {mode: "count", kind: "eco", beatsLeft: 2})
  const on = {...live, state: "on"}
  assert.deepEqual(ringReading([on], spot.startMs), {mode: "tail", kind: "eco", left: 1})
  const reading = ringReading([on], (spot.startMs + on.plan.tailEndMs) / 2)
  assert.equal(reading.mode, "tail")
  assert.ok(Math.abs(reading.left - 0.5) < 1e-9)
  // A sounding effect wins over one still waiting.
  assert.equal(ringReading([live, on], 21_000).mode, "tail")
})

test("each repeat is drawn where it will sound, as tall as it is loud, and the duck is marked", () => {
  const spot = findSpot("eco", {positionMs: 20_000, bpm: 120, lyrics: lines})
  const plan = planFor(spot, {bpm: 120})
  const shapes = throwShapes([{kind: "eco", state: "on", startMs: spot.startMs, endMs: spot.endMs, plan}], "#2d9cff")
  const ghosts = shapes.filter(s => s.role === "repeat")
  assert.equal(ghosts.length, plan.repeats.length)
  assert.deepEqual([ghosts[0].fromMs, ghosts[0].toMs], [plan.repeats[0].atMs, plan.repeats[0].endMs])
  assert.ok(ghosts[1].height < ghosts[0].height && ghosts[1].alpha < ghosts[0].alpha)
  assert.deepEqual(shapes.filter(s => s.role === "duck").map(s => s.atMs), [plan.duckAtMs])
  // Armed, the repeats are only outlined: a promise, not a sound.
  const armed = throwShapes([{kind: "eco", state: "armed", startMs: spot.startMs, endMs: spot.endMs, plan}], "#2d9cff")
  assert.ok(armed.filter(s => s.role === "repeat").every(s => s.outline))
})

test("the radio shutters close over its first beat and open on the voice", () => {
  const spot = findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  const plan = {...planFor(spot, {bpm: 120}), makeupDb: 3.8}
  const shapes = throwShapes([{kind: "radio", state: "on", startMs: spot.startMs, endMs: spot.endMs, plan}], "#2d9cff")
  const shutter = shapes.find(s => s.role === "shutter")
  assert.deepEqual([shutter.fromMs, shutter.closedMs, shutter.toMs], [9_500, 10_000, 12_000])
  assert.deepEqual(shapes.filter(s => s.role === "open").map(s => s.atMs), [12_000])
})

test("the room fades over its measured tail in the upper half only", () => {
  const spot = findSpot("salao", {positionMs: 20_000, bpm: 120, lyrics: lines})
  const plan = planFor(spot, {bpm: 120})
  const room = throwShapes([{kind: "salao", state: "on", startMs: spot.startMs, endMs: spot.endMs, plan}], "#8b7bf0")
    .find(s => s.role === "room")
  assert.deepEqual([room.fromMs, room.toMs, room.top, room.bottom], [spot.endMs, plan.tailEndMs, 0, 0.5])
})

test("the hit is the word, not the moment the engine schedules it", () => {
  const plan = {beatMs: 500, repeats: [], tailEndMs: 3_000}
  // Reported "on" 150 ms early: the ring stays fully charged until the playhead reaches the word.
  assert.deepEqual(ringReading([{kind: "eco", state: "on", startMs: 2_000, endMs: 2_250, plan}], 1_880),
    {mode: "count", kind: "eco", beatsLeft: 0})
  assert.equal(ringReading([{kind: "eco", state: "on", startMs: 2_000, endMs: 2_250, plan}], 2_000).mode, "tail")
})

test("repeats light up as the playhead reaches them: outlined ahead, filled once heard", () => {
  const plan = {beatMs: 500, duckAtMs: null, tailEndMs: 3_250,
    repeats: [{atMs: 2_500, endMs: 2_750, level: 1}, {atMs: 3_000, endMs: 3_250, level: .5}]}
  const live = [{kind: "eco", state: "on", startMs: 2_000, endMs: 2_250, plan}]
  const at = pos => throwShapes(live, "#2d9cff", pos).filter(s => s.role === "repeat").map(s => [s.outline, s.dashed])
  assert.deepEqual(at(2_100), [[true, false], [true, false]])
  assert.deepEqual(at(2_600), [[false, false], [true, false]])
  // Armed repeats are a dashed amber promise whatever the position.
  const armed = throwShapes([{...live[0], state: "armed"}], "#2d9cff", 2_600).filter(s => s.role === "repeat")
  assert.ok(armed.every(s => s.outline && s.dashed && s.colour === "#ffb020"))
})

// The last sung line has no gap_ms: the voice never comes back. It rests until the end.
const song = [
  {ms: 17_000, end_ms: 20_000, voice_end_ms: 20_100, gap_ms: 2_400, label: "vem dançar"},
  {ms: 24_000, end_ms: 27_000, voice_end_ms: 27_200, label: "luz no salão"},
]

test("the song's last sung line counts as resting until the end", () => {
  assert.deepEqual(suggestions(song, 120).map(s => s.atMs), [20_100, 27_200])
  // Auto rings the true last line in the room.
  assert.deepEqual(nextAutoSpot({lines: song, bpm: 120, positionMs: 23_000, used: 1, lastIndex: -1}),
    {index: 1, kind: "salao", line: song[1]})
})

test("the breather's echo goes on the last sung line when the end itself has no voice", () => {
  // 60 s song: the breather washes the last 4 s; the voice stopped at 27.2 s.
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 20_000, durationMs: 60_000}), null, "too far: arm within 8 beats")
  assert.deepEqual(finaleSpot({lines: song, bpm: 120, positionMs: 23_500, durationMs: 60_000}), {index: 1, line: song[1]})
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 26_000, durationMs: 60_000}), null, "too late to count in")
  // Singing into the last 4 s: the breather's own echo already catches the voice.
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 23_500, durationMs: 30_000}), null)
  assert.equal(finaleSpot({lines: [{ms: 1_000, end_ms: 2_000, label: "sem refino"}], bpm: 120, positionMs: 0, durationMs: 60_000}), null)
})

test("the last line's rest is measured against the recording's real end", () => {
  const lines = [{ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, label: "fim"}]
  // 200 ms before the end of the file is no rest; 8 s of outro is.
  assert.deepEqual(suggestions(lines, 120, 42_200), [])
  assert.equal(nextAutoSpot({lines, bpm: 120, positionMs: 38_000, used: 0, lastIndex: -1, durationMs: 42_200}), null)
  assert.equal(nextAutoSpot({lines, bpm: 120, positionMs: 38_000, used: 0, lastIndex: -1, durationMs: 50_000}).kind, "salao")
})
