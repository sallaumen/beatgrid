import assert from "node:assert/strict"
import test from "node:test"
import {effectedTrace, finaleSpot, ringReading, suggestions, throwShapes} from "../../assets/js/dj/fx_visuals.js"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {findSpot, planFor, sizeSpot} from "../../assets/js/dj/one_click_fx.js"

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

test("the copilot and the engine agree on which line can carry a throw", () => {
  // Located by the voice step, no length from Whisper (it ended where it started).
  const voiceOnly = [{ms: 2_000, end_ms: 4_000, label: "abre"},
    {ms: 20_000, end_ms: 20_000, voice_end_ms: 21_000, gap_ms: 2_000, label: "ê, ê"}]
  const next = planRoteiro({lines: voiceOnly, bpm: 120, level: "alta"}).find(m => m.layer === "voz")
  assert.equal(next.line, voiceOnly[1])
  assert.equal(findSpot(next.kind, {positionMs: 18_500, bpm: 120, lyrics: [next.line]}).anchor, "voz")
  assert.deepEqual(suggestions(voiceOnly, 120).map(s => s.atMs), [21_000])
  // A voice end before the line starts is no voice end, for the marks as for the throw.
  const broken = [voiceOnly[0], {ms: 20_000, end_ms: 22_000, voice_end_ms: 19_000, gap_ms: 2_000, label: "x"}]
  assert.deepEqual(suggestions(broken, 120), [])
  assert.deepEqual(planRoteiro({lines: broken, bpm: 120, level: "alta"}).filter(m => m.layer === "voz"), [])
})

test("the jog ring counts the last four beats, then drains with the tail", () => {
  // As the engine arms it: "vem dançar" rests 1.2 s, so the echo catches its last two beats from 20.2 s.
  const spot = sizeSpot(findSpot("eco", {positionMs: 17_000, bpm: 120, lyrics: lines}), {bpm: 120})
  assert.equal(spot.startMs, 20_200)
  const live = {kind: "eco", state: "armed", startMs: spot.startMs, endMs: spot.endMs, plan: planFor(spot, {bpm: 120})}
  assert.deepEqual(ringReading([live], 17_500), {mode: "idle"})
  assert.deepEqual(ringReading([live], 19_200), {mode: "count", kind: "eco", beatsLeft: 4})
  assert.deepEqual(ringReading([live], 20_350), {mode: "count", kind: "eco", beatsLeft: 2})
  const on = {...live, state: "on"}
  assert.deepEqual(ringReading([on], spot.startMs), {mode: "count", kind: "eco", beatsLeft: 2})
  assert.deepEqual(ringReading([on], 21_200), {mode: "tail", kind: "eco", left: 1})
  const reading = ringReading([on], (21_200 + on.plan.tailEndMs) / 2)
  assert.equal(reading.mode, "tail")
  assert.ok(Math.abs(reading.left - 0.5) < 1e-9)
  // A sounding effect wins over one still waiting.
  assert.equal(ringReading([live, on], 21_500).mode, "tail")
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
    {mode: "count", kind: "eco", beatsLeft: 1})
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
  // Auto's roteiro rings the true last line in the room.
  assert.equal(planRoteiro({lines: song, bpm: 120, level: "alta"}).filter(m => m.layer === "voz").at(-1).kind, "salao")
})

test("the breather's echo goes on the last sung line when the end itself has no voice", () => {
  // 60 s song: the breather washes the last 4 s; the voice stopped at 27.2 s.
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 20_000, durationMs: 60_000}), null, "too far: arm within 8 beats")
  // A long throw: the outro holds a whole bar of the last words, caught from 25.2 s.
  assert.deepEqual(finaleSpot({lines: song, bpm: 120, positionMs: 21_500, durationMs: 60_000}), {index: 1, line: song[1], fromMs: 25_200, landMs: 27_200})
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 24_500, durationMs: 60_000}), null, "too late to count in")
  // Singing into the last 4 s: the breather's own echo already catches the voice.
  assert.equal(finaleSpot({lines: song, bpm: 120, positionMs: 23_500, durationMs: 30_000}), null)
  assert.equal(finaleSpot({lines: [{ms: 1_000, end_ms: 2_000, label: "sem refino"}], bpm: 120, positionMs: 0, durationMs: 60_000}), null)
})

test("the last line's rest is measured against the recording's real end", () => {
  const lines = [{ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, label: "fim"}]
  // 200 ms before the end of the file is no rest; 8 s of outro is.
  assert.deepEqual(suggestions(lines, 120, 42_200), [])
  const voice = durationMs => planRoteiro({lines, bpm: 120, durationMs}).filter(m => m.layer === "voz")
  assert.deepEqual(voice(42_200), [])
  assert.equal(voice(50_000)[0].kind, "salao")
})

// 50 bins a second, a voice at 0.5 from 10 s to 11 s and silence around it; 120 BPM.
const wave = () => {
  const peaks = new Float32Array(50 * 30)
  for (let i = 500; i < 550; i++) peaks[i] = 0.5
  return {peaks, bps: 50}
}

test("the echo's trace rises in the rest a beat after the word, at each repeat's level", () => {
  const spot = sizeSpot({kind: "eco", startMs: 10_500, endMs: 11_000, gapMs: null, voiceAtMs: null}, {bpm: 120, beats: 1})
  const fx = {kind: "eco", state: "on", ...spot, plan: planFor(spot, {bpm: 120})}
  const trace = effectedTrace(fx, wave())
  assert.equal(trace.fromMs, 10_500)
  const at = ms => trace.values[Math.round((ms - trace.fromMs) / trace.binMs)]
  // The word itself plays dry: the trace sits on the wave.
  assert.equal(at(10_520), 0.5)
  // Silence a beat later carries the first repeat: the held send at the return level.
  assert.ok(Math.abs(at(11_060) / (0.5 * 1.4) - 1) < 0.05, `first repeat ${at(11_060)}`)
  assert.ok(at(11_560) < at(11_060) && at(11_560) > 0, "the next repeat is quieter")
  assert.equal(at(11_000), 0, "the knob is down between the word and its first repeat")
})

test("the room's trace keeps ringing after the block and falls toward silence", () => {
  const spot = sizeSpot({kind: "salao", startMs: 10_500, endMs: 11_000, gapMs: null, voiceAtMs: null}, {bpm: 120, beats: 1})
  const fx = {kind: "salao", state: "on", ...spot, plan: planFor(spot, {bpm: 120})}
  const trace = effectedTrace(fx, wave())
  const at = ms => trace.values[Math.round((ms - trace.fromMs) / trace.binMs)]
  assert.ok(at(11_400) > 0.05, `the room is audible after the voice (${at(11_400)})`)
  assert.ok(at(12_500) < at(11_400) && at(13_400) < at(12_500), "and falls")
  assert.ok(at(13_400) < at(11_400) / 10, "about 20 dB down two seconds on")
})

test("the radio's trace is the measured band, brought back up by its makeup", () => {
  const fx = {kind: "radio", state: "armed", startMs: 10_000, endMs: 10_060,
    plan: {makeupDb: 6, bandPeaks: [0.1, 0.2, 0.3], tailEndMs: 10_060}}
  const trace = effectedTrace(fx, wave())
  assert.deepEqual(trace.values, [0.2, 0.399, 0.599, 0.5].slice(0, trace.values.length))
  const [shape] = throwShapes([fx], "#2d9cff", null, wave())
  assert.equal(shape.role, "effected")
  assert.equal(shape.dashed, true, "armed: a promise, dashed")
  assert.equal(effectedTrace(fx, null), null)
  assert.equal(throwShapes([fx], "#2d9cff").some(s => s.role === "effected"), false, "no peaks, no trace")
})

test("the room's trace drops with its return when the voice comes back", () => {
  const spot = sizeSpot({kind: "salao", startMs: 10_500, endMs: 11_000, gapMs: null, voiceAtMs: null}, {bpm: 120, beats: 1})
  const free = effectedTrace({kind: "salao", state: "on", ...spot, plan: planFor(spot, {bpm: 120})}, wave())
  const back = {...spot, gapMs: 1_000, voiceAtMs: 12_000}
  const ducked = effectedTrace({kind: "salao", state: "on", ...back, plan: planFor(back, {bpm: 120})}, wave())
  const at = (trace, ms) => trace.values[Math.round((ms - trace.fromMs) / trace.binMs)]
  assert.equal(at(ducked, 11_900), at(free, 11_900), "before the voice, the same room")
  assert.ok(Math.abs(at(ducked, 12_500) / at(free, 12_500) - 0.5) < 0.02, "under the voice, the engine's duck")
})

test("plateia's trace keeps the record but takes most of the voice band out; subida thins as it climbs", () => {
  const level = new Float32Array(50 * 30).fill(0.5)
  const entry = {peaks: level, bps: 50}
  const plateia = {kind: "plateia", state: "on", startMs: 10_000, endMs: 12_000,
    plan: {dipDb: -15, tailEndMs: 12_250, bandPeaks: Array(100).fill(0.4)}}
  const dipped = effectedTrace(plateia, entry)
  const kept = 10 ** (-15 / 20)
  assert.ok(Math.abs(dipped.values[50] - Math.sqrt(0.25 - (1 - kept ** 2) * 0.16)) < 0.002, `${dipped.values[50]}`)
  assert.equal(dipped.values.at(-1), 0.5, "after the line the voice is back")
  const subida = {kind: "subida", state: "armed", startMs: 10_000, endMs: 12_000,
    plan: {topHz: 1200, tailEndMs: 12_000, bandPeaks: Array(100).fill(0.1)}}
  const climb = effectedTrace(subida, entry).values
  assert.ok(climb[1] > 0.45 && climb[90] < 0.15 && climb[1] > climb[50] && climb[50] > climb[90], "the lows drain toward the drop")
  const [shape] = throwShapes([subida], "#2d9cff", null, entry)
  assert.equal(shape.dashed, true)
  assert.ok(throwShapes([subida], "#2d9cff").some(s => s.role === "open" && s.atMs === 12_000), "the drop is marked")
})

test("ping-pong's trace and repeats read like the echo's", () => {
  const spot = sizeSpot({kind: "pingpong", startMs: 10_500, endMs: 11_000, gapMs: null, voiceAtMs: null}, {bpm: 120, beats: 1})
  const fx = {kind: "pingpong", state: "on", ...spot, plan: planFor(spot, {bpm: 120})}
  const echo = {...fx, kind: "eco"}
  assert.deepEqual(effectedTrace(fx, wave()), effectedTrace(echo, wave()))
  assert.equal(throwShapes([fx], "#2d9cff").filter(s => s.role === "repeat").length, fx.plan.repeats.length)
})

test("the new moves draw what they sound like: the lows gone for a bar, the eighths breathing, the swell rising into its word", () => {
  // 50 bins a second, the record flat at 0.8; the block is 1 s to 3 s (120 BPM: one bar).
  const entry = {peaks: new Array(250).fill(0.8), bps: 50}
  const spot = kind => ({kind, state: "armed", startMs: 1_000, endMs: 3_000})
  const drop = effectedTrace({...spot("queda"), plan: {...planFor(spot("queda"), {bpm: 120}), bandPeaks: new Array(101).fill(0.3)}}, entry)
  assert.deepEqual([drop.fromMs, drop.values[0], drop.values[50], drop.values[99], drop.values[100]], [1_000, 0.3, 0.3, 0.3, 0.8],
    "what is left without the lows through the bar, the whole record from the one")
  assert.equal(effectedTrace({...spot("queda"), plan: planFor(spot("queda"), {bpm: 120})}, entry), null, "nothing measured, nothing drawn")
  // Tremolo: whole on each eighth (250 ms), 35% down half way to the next.
  const tremolo = effectedTrace({...spot("tremolo"), plan: planFor(spot("tremolo"), {bpm: 120})}, entry)
  const at = ms => tremolo.values[(ms - 1_000) / 20]
  assert.deepEqual([at(1_000), at(1_500), at(2_000), at(3_000)], [0.8, 0.8, 0.8, 0.8])
  assert.ok(Math.abs(at(1_120) - 0.8 * 0.65) < 0.01 && Math.abs(at(2_620) - 0.8 * 0.65) < 0.01, `${at(1_120)}`)
  assert.ok(tremolo.values.every(v => v >= 0.8 * 0.65 - 1e-9), "never to silence")
  // The phaser changes colour, not level.
  assert.equal(effectedTrace({...spot("phaser"), plan: planFor(spot("phaser"), {bpm: 120})}, entry), null)
  // Eco reverso: the engine's own swell on top of the rest it rises out of.
  const rest = {peaks: entry.peaks.map((v, i) => i >= 150 ? 0.8 : 0.1), bps: 50}
  const swellPeaks = Array.from({length: 100}, (_, i) => 0.4 * (i / 99) ** 2)
  const swell = effectedTrace({...spot("reverso"), plan: {...planFor(spot("reverso"), {bpm: 120}), swellPeaks}}, rest)
  assert.ok(Math.abs(swell.values[0] - 0.1) < 0.002 && Math.abs(swell.values[99] - Math.hypot(0.1, 0.4)) < 0.002 && swell.values[100] === 0.8)
  assert.ok(swell.values.slice(0, 100).every((v, i, all) => i === 0 || v >= all[i - 1]), "it only rises until the word")
  assert.equal(effectedTrace({...spot("reverso"), plan: planFor(spot("reverso"), {bpm: 120})}, rest), null)
  // Each of them marks where the record (or the voice) is back.
  for (const kind of ["queda", "phaser", "tremolo", "reverso"]) {
    const shapes = throwShapes([{...spot(kind), plan: planFor(spot(kind), {bpm: 120})}], "#8b7bf0", null, entry)
    assert.deepEqual(shapes.filter(s => s.role === "open").map(s => s.atMs), [3_000], kind)
  }
})

test("the jog follows a running return across a platter loop and ignores a silent pickup beside it", () => {
  const echo = {kind: "eco", state: "on", startMs: 9000,
    plan: {beatMs: 500, repeats: [{atMs: 10000}], tailEndMs: 12000}}
  const room = {kind: "salao", state: "on", startMs: 10100, rest: {fromMs: 11500},
    plan: {beatMs: 500, preDelayMs: 50, tailEndMs: 14000}}
  const audioPosition = kind => kind === "eco" ? 11000 : 10700
  assert.deepEqual(ringReading([echo, room], 9500, audioPosition), {mode: "tail", kind: "eco", left: 0.5})
})

test("Repete keeps the original under a filtered answer and releases the last bin", () => {
  const plan = {captureEndMs: 1000, sliceMs: 1000, tailEndMs: 2000, answerGain: 0.6}
  const fx = {kind: "repete", startMs: 0, endMs: 2000, plan}
  const entry = {peaks: [0.5, 0.5, 0.4, 0.4, 0.7], bps: 2}
  assert.deepEqual(effectedTrace(fx, entry).values, [0.5, 0.5, 0.5, 0.5, 0.7])
})
