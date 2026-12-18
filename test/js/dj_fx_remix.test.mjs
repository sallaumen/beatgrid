import assert from "node:assert/strict"
import test from "node:test"
import {moveStart, planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {defaultFxSettings, setEffect, setLevel, setMix, setProfile} from "../../assets/js/dj/fx_settings.js"

const settings = setLevel(setProfile(defaultFxSettings(), "psy"), "alta")
const beats = Array.from({length: 241}, (_, i) => i * 500)
const phrase = {contrast: 0.2, bright: false, widthChange: 0}
const arrival = {...phrase, contrast: 0.42, rising: true}
const change = from => from === 28000 ? phrase : from === 30000 ? arrival : null
const plan = changes => planRoteiro({settings, transcribed: true, durationMs: 120000, bpm: 120, beats, bandPhrase: change, repeatEligible: () => true, ...changes})
const repeats = changes => plan(changes).filter(m => m.kind === "repete")

test("a reverse pickup needs one complete recorded beat after the word, including at the file boundary", () => {
  const swells = (ms, changes) => plan({lines: [{ms, label: "Canto até o fim", end_ms: 120000}],
    bpm: 160, seed: 1, ...changes}).filter(m => m.kind === "reverso")
  assert.equal(swells(119500).length, 1)
  assert.equal(swells(119501).length, 0)
  assert.equal(swells(119625, {beats: null}).length, 1)
  assert.equal(swells(119626, {beats: null}).length, 0)
})

test("the remix trades a sweep for a doubled two-beat figure with the last bar and arrival intact", () => {
  const decisions = [], moves = plan({decisions})
  const loop = moves.find(m => m.kind === "repete")
  assert.ok(loop)
  assert.deepEqual([loop.fromMs, moveStart(loop), loop.tailMs, loop.protectUntilMs, loop.sliceBeats],
    [28000, 29000, 30000, 32000, 2])
  assert.ok(!moves.some(m => m !== loop && m.fromMs < 34000 && m.tailMs > 28000))
  assert.deepEqual(decisions.filter(d => d.status === "planned").map(d => d.id).sort(), moves.map(m => m.id).sort())
  for (const patch of [{on: false}, {cap: 0}]) {
    const before = plan({settings: setEffect(settings, "repete", patch)})
    assert.equal(before[0].kind, "phaser")
    assert.deepEqual(before, plan({settings: setLevel(settings, "media")}))
  }
})

test("a DJ-marked chorus needs active band before the dry bar, not a loud chorus", () => {
  const cue = {type: "cue", role: "chorus", source: "manual", ms: 32000}
  const input = {settings: setEffect(setEffect(settings, "radio", {on: false}), "reverso", {on: false}), markers: [cue], bandPhrase: from => from === 28000 ? phrase : null,
    lines: [{ms: 32000, label: "Fica na dança", end_ms: 33500}]}
  assert.deepEqual(repeats(input).map(m => m.protectUntilMs), [32000])
  assert.deepEqual(repeats({...input, markers: [{...cue, role: "unknown"}]}), [])
  assert.deepEqual(repeats({...input, bandPhrase: () => null}), [])
})

test("Repete requires active, matched halves on the measured grid outside voices and the exit", () => {
  for (const changes of [{transcribed: false}, {beats: null}, {beats: beats.slice(0, 71)},
    {beats: beats.map((v, i) => i === 58 ? v + 25 : v)}, {beats: beats.map((v, i) => i === 59 ? v - 27 : v)},
    {markers: [{type: "outro", ms: 33000}]}, {markers: [{type: "vocal", ms: 28100}]},
    {lines: [{ms: 29200, label: "Ô", end_ms: 29500}]}, {settings: setMix(settings, "introBeats", 64)},
    {bandPhrase: from => from === 30000 ? arrival : null}, {bandPhrase: () => phrase}]) {
    assert.deepEqual(repeats(changes), [])
  }
})

test("the DJ can reserve the loop for stronger turns, and Muito still doubles only once", () => {
  const bandPhrase = from => [28000, 68000].includes(from) ? phrase :
    [30000, 70000].includes(from) ? {...arrival, contrast: 0.32} : null
  const tune = amount => setEffect(settings, "repete", {amount})
  assert.equal(repeats({settings: tune("pouco")}).length, 0)
  assert.equal(repeats({bandPhrase}).length, 0)
  assert.equal(repeats({bandPhrase, settings: tune("muito")}).length, 1)
})

test("a second short change can answer a turn in brightness outside the main phrase", () => {
  const bandPhrase = from => from === 12000 ? {...phrase, contrast: 0.6} : from === 16000 ? {...phrase, contrast: 0.4} :
    from === 18000 ? {...phrase, contrast: 0.32, bright: true} : null
  const mid = plan({bandPhrase, settings: setLevel(settings, "media")})
  assert.deepEqual(mid.map(m => m.fromMs), [12000])
  const high = plan({bandPhrase})
  assert.deepEqual(high.map(m => [m.kind, m.fromMs, m.tailMs]), [["phaser", 12000, 16000], ["jato", 18000, 20000]])
})

test("only Repete enabled still works and never displaces the pickup into an existing swell", () => {
  const only = setEffect(setEffect(settings, "phaser", {on: false}), "jato", {on: false})
  assert.deepEqual(plan({settings: only}).map(m => m.kind), ["repete"])
  const bandPhrase = from => from === 32000 ? {...phrase, contrast: 0.9} : change(from)
  const swells = plan({settings: only, bandPhrase})
  assert.deepEqual(swells.map(m => m.kind), ["reverso"])
})

test("a long instrumental remains inside the DJ's budget, with at most one repeat", () => {
  const bandPhrase = from => change(from) ?? {...phrase, bright: from % 4000 !== 0, contrast: 0.25}
  for (const seed of [1, 3, 27, 91]) {
    const moves = plan({bandPhrase, seed, settings: setMix(settings, "budget", 4)})
    assert.ok(moves.length <= 4)
    assert.ok(moves.filter(m => m.kind === "repete").length <= 1)
  }
})

test("a roll must not replace a stronger bass response or rely on missing measurements", async () => {
  assert.equal(repeats({repeatEligible: () => false}).length, 0)
  assert.equal(repeats({repeatEligible: null}).length, 0)
  const {balancedRepeat} = await import("../../assets/js/dj/one_click_fx.js")
  const record = factor => {
    const data = Float32Array.from({length: 24000}, (_, i) =>
      (i < 16000 ? 0.2 : 0.2 * factor) * Math.sin(i * Math.PI * 80 / 4000))
    return {sampleRate: 8000, length: data.length, numberOfChannels: 1, getChannelData: () => data}
  }
  assert.ok(balancedRepeat(record(1), 1000, 3000))
  assert.ok(!balancedRepeat(record(1.4), 1000, 3000))
  assert.ok(!balancedRepeat(record(0.6), 1000, 3000))
  assert.ok(!balancedRepeat(record(1), 2000, 4000))
})

test("a measured stereo answer follows the first dry bar of an arrival without changing its pickup", () => {
  const bandPhrase = (from, to) => {
    if (from === 30000) return arrival
    if (from === 32000 && to === 36000) return {...phrase, widthChange: 0.14, easing: true}
    return null
  }
  const input = {bandPhrase, horizonEligible: (from, to) => from === 34000 && to === 36000}
  const moves = changes => plan({...input, ...changes}).map(m => [m.kind, m.fromMs, m.tailMs])
  assert.deepEqual(moves(), [["reverso", 31000, 32000], ["horizonte", 34000, 36000]])
  for (const change of [{settings: setLevel(settings, "media")}, {horizonEligible: () => false},
    {settings: setEffect(settings, "horizonte", {cap: 0})}, {settings: setEffect(settings, "horizonte", {on: false})},
    {markers: [{type: "vocal", ms: 34800}]}, {markers: [{type: "outro", ms: 35000}]}]) {
    assert.ok(!moves(change).some(([kind]) => kind === "horizonte"))
  }
})

test("a brightness change alone must not replace the next half-bar with a repeat", () => {
  const turn = patch => repeats({bandPhrase: from => from === 30000
    ? {bright: true, rising: false, easing: false, contrast: 0.44, ...patch} : change(from)})
  assert.deepEqual(turn({}), [])
  for (const patch of [{bright: false}, {easing: true}, {contrast: 0.28}]) assert.deepEqual(turn(patch), [])
})

test("a vocal swell uses two tracked beats when the double-time tag would leave less than one", () => {
  const grid = Array.from({length: 180}, (_, i) => 630 * i)
  const lead = {ms: 31037, label: "Chega na roda", end_ms: 32600}
  const swells = (lines, overrides = {}) => plan({bpm: 192, beats: grid, lines, bandPhrase: null, ...overrides})
    .filter(m => m.kind === "reverso" && m.landMs === lead.ms).map(m => [m.fromMs, m.landMs])
  for (const level of ["baixa", "media", "alta"]) {
    const tuning = {settings: setLevel(settings, level)}
    assert.deepEqual(swells([lead], tuning), [[29777, 31037]], level)
    assert.deepEqual(swells([{ms: 29900, end_ms: 30100, label: "Ô"}, lead], tuning), [], level)
  }
  assert.deepEqual(swells([lead], {beats: null}), [[30412, 31037]])
})

test("a balanced pulse cannot license restarting a fading phrase or erasing a stronger answer", async () => {
  const {balancedRepeat} = await import("../../assets/js/dj/one_click_fx.js")
  const record = factor => {
    const data = Float32Array.from({length: 24000}, (_, i) =>
      0.2 * Math.sin(i * Math.PI * 80 / 4000) +
      (i < 16000 ? 0.1 : 0.1 * factor) * Math.sin(i * Math.PI * 780 / 4000))
    return {sampleRate: 8000, length: data.length, numberOfChannels: 2,
      getChannelData: c => c ? data : new Float32Array(data.length)}
  }
  assert.ok(balancedRepeat(record(1.1), 1000, 3000))
  assert.ok(!balancedRepeat(record(0.8), 1000, 3000))
  assert.ok(!balancedRepeat(record(1.25), 1000, 3000))
})

test("Alta can answer a fading half-bar without replacing a move or spending the next bar", () => {
  const input = {
    bandPhrase: (a, b) => a === 28000 && b === 30000 ? {...phrase, easing: true, contrast: 0.27} : null,
    answerEligible: (a, b) => a === 28000 && b === 30000
  }
  const [reply] = repeats(input)
  assert.ok(reply?.answer)
  assert.deepEqual([reply.fromMs, moveStart(reply), reply.landMs, reply.protectUntilMs], [28000, 29000, 30000, 32000])
  for (const patch of [{settings: setLevel(settings, "media")}, {settings: setEffect(settings, "repete", {on: false})},
    {settings: setEffect(settings, "repete", {cap: 0})}, {settings: setEffect(settings, "repete", {amount: "pouco"})},
    {beats: null}, {transcribed: false}, {answerEligible: () => false}, {markers: [{type: "outro", ms: 31000}]},
    {lines: [{ms: 31300, end_ms: 32000, label: "Vem"}]}, {beats: beats.map((v, i) => i === 58 ? v + 25 : v)}]) {
    assert.deepEqual(repeats({...input, ...patch}), [])
  }
  const combined = {...input, bandPhrase: (a, b) => input.bandPhrase(a, b) ?? change(a - 40000)}
  assert.deepEqual(repeats(combined).map(m => m.fromMs), [68000])
})
