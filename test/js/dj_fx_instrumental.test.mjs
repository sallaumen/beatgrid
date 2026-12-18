import assert from "node:assert/strict"
import test from "node:test"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {defaultFxSettings, setEffect, setLevel, setMix, setProfile} from "../../assets/js/dj/fx_settings.js"

const settings = setLevel(setProfile(defaultFxSettings(), "psy"), "alta")
const beats = Array.from({length: 361}, (_, i) => i * 500 + Math.round(15 * Math.sin(i / 8)))
const record = {transcribed: true, beats, durationMs: 180000, bpm: 120, settings,
  bandPhrase: () => ({contrast: 0.5, bright: true})}
const plan = changes => planRoteiro({...record, ...changes})

test("a completed empty transcript can use measured phrases across the record at the chosen density", () => {
  const high = plan(), mid = plan({settings: setLevel(settings, "media")})
  assert.ok(high.length >= 8 && high.length <= 20)
  assert.deepEqual(mid, high, "constant changes alone do not justify a remix")
  assert.ok(high[0].fromMs < 30000 && high.at(-1).landMs > 135000)
  assert.ok(high.some(m => m.kind === "jato") && high.some(m => m.kind === "phaser"))
  for (const [i, m] of high.entries()) {
    assert.equal(m.layer, "banda")
    assert.ok(m.fromMs >= 8000 && m.tailMs <= 176000)
    assert.ok(beats.includes(m.fromMs) && beats.includes(m.tailMs))
    if (i) assert.ok(m.fromMs - high[i - 1].tailMs >= 5500)
  }
})

test("no inferred solo from missing analysis, silence, extrapolation or a disabled palette", () => {
  for (const changes of [{transcribed: false}, {beats: null}, {bandPhrase: null}, {bandPhrase: () => null},
    {beats: beats.slice(0, 19)}, {settings: setLevel(settings, "baixa")},
    {settings: setEffect(setEffect(settings, "phaser", {on: false}), "jato", {on: false})}]) {
    assert.deepEqual(plan(changes), [])
  }
})

test("a sparse vocal can have a band opening and a late phrase without crossing vocal and chorus cues", () => {
  const lines = [{ms: 76000, label: "Na roda", voice_end_ms: 77500, end_ms: 84000}]
  const markers = [{type: "vocal", ms: 32000}, {type: "outro", ms: 138000},
    {type: "cue", source: "auto", role: "repeated_section", ms: 45000, repeat_ms: 105000}]
  const chosen = plan({lines, markers, settings: setMix(settings, "introBeats", 32)})
  assert.ok(chosen.some(m => m.fromMs >= 16000 && m.fromMs < 31000))
  assert.ok(chosen.some(m => m.fromMs > 86000))
  for (const move of chosen.filter(m => ["phaser", "jato"].includes(m.kind))) {
    assert.ok(move.fromMs >= 16000 && move.tailMs <= 138000)
    assert.ok(move.tailMs <= 31000 || move.fromMs >= 40000)
    assert.ok(move.tailMs <= 75000 || move.fromMs >= 85000)
    assert.ok(move.tailMs <= 44000 || move.fromMs >= 54000)
    assert.ok(move.tailMs <= 104000 || move.fromMs >= 114000)
  }
  assert.ok(plan({settings: setMix(settings, "budget", 4)}).length <= 4)
})

test("a long bright passage does not produce three identical sweeps in a row", () => {
  const moves = plan()
  for (let i = 2; i < moves.length; i++) {
    assert.ok(new Set(moves.slice(i - 2, i + 1).map(m => m.kind)).size > 1)
  }
})

test("a measured passage needs activity in both bars and a change, not just a pulse grid", async () => {
  const {bandPhrase} = await import("../../assets/js/dj/fx_band.js")
  const probe = (first, second, gain = 1) => {
    const samples = Float32Array.from({length: 32000}, (_, i) =>
      Math.sin(2 * Math.PI * i * (i < 16000 ? first : second) / 8000) * 0.2 * (i < 16000 ? 1 : gain))
    return bandPhrase({numberOfChannels: 1, sampleRate: 8000, getChannelData: () => samples}, 0, 4000)
  }
  assert.equal(probe(500, 500, 1.6).rising, true)
  assert.equal(probe(500, 500, 0.6).easing, true)
  assert.equal(probe(0, 500), null)
  assert.equal(probe(500, 500), null)
  assert.equal(probe(500, 1200).bright, true)
  assert.equal(probe(1200, 500).bright, false)
})

test("a stereo change can trade a sweep for Horizonte within its existing cap and only with headroom", () => {
  const stereo = {bandPhrase: () => ({contrast: 0.4, bright: true, widthChange: 0.3})}
  const wide = plan({...stereo, horizonEligible: () => true})
  assert.equal(wide.filter(m => m.kind === "horizonte").length, 1)
  assert.equal(wide.length, plan(stereo).length)
  assert.deepEqual(plan({...stereo, horizonEligible: () => false}), plan(stereo))
  assert.deepEqual(plan({...stereo, settings: setEffect(settings, "horizonte", {on: false}),
    horizonEligible: () => assert.fail("disabled")}), plan(stereo))
})

test("Média can trade the last generic fill for a measured intro without dropping a vocal choice", () => {
  const input = {settings: setMix(setLevel(settings, "media"), "budget", 8), seed: 1, bpm: 120, durationMs: 240000,
    beats: Array.from({length: 481}, (_, i) => i * 500),
    lines: [60000, 150000].map((ms, i) =>
      ({label: "Linha " + i, ms, voice_end_ms: ms + 1800, end_ms: ms + 2000}))}
  const full = plan({...input, bandPhrase: null})
  assert.equal(full.length, 8)
  const decisions = []
  const opened = plan({...input, decisions, bandPhrase: from => from === 16000 ? {contrast: 0.6, bright: false} : null})
  assert.equal(opened.length, full.length)
  assert.equal(opened[0].fromMs, 16000)
  const voices = moves => moves.filter(m => m.layer === "voz")
  assert.deepEqual(voices(opened), voices(full))
  assert.deepEqual(decisions.filter(d => d.status === "planned").map(d => d.id).sort(), opened.map(m => m.id).sort())
  assert.deepEqual(plan({...input, bandPhrase: () => null}), full)
  assert.deepEqual(plan({...input, bandPhrase: from => from >= 100000 ? {contrast: 0.9, bright: true} : null}), full)
})

test("a long decay cannot buy a sweep over the final eight tracked beats", () => {
  const beats = Array.from({length: 242}, (_, i) => i * 500)
  const bandPhrase = from => from === 116000 ? {contrast: 0.6, bright: false} : null
  assert.deepEqual(plan({beats, bandPhrase}), [])
  const extended = Array.from({length: 249}, (_, i) => i * 500)
  assert.equal(plan({beats: extended, bandPhrase})[0].tailMs, 120000)
})

test("Forrodélico Alta alternates measured sweeps and frees the second bar of a bright change", () => {
  const moves = plan()
  assert.equal(moves[0].kind, "phaser")
  assert.equal(moves[1].kind, "jato")
  for (const [i, move] of moves.entries()) {
    if (i) assert.notEqual(move.kind, moves[i - 1].kind)
    const bars = move.kind === "jato" ? 1 : 2
    assert.equal(move.tailMs, beats[beats.indexOf(move.fromMs) + 4 * bars])
    assert.equal(move.landMs, move.tailMs)
  }
  const jets = plan({settings: setEffect(settings, "phaser", {on: false})})
  assert.equal(jets.length, moves.length)
  assert.ok(jets.every(m => m.kind === "jato"))
  const strong = plan({settings: setEffect(settings, "jato", {amount: "muito"})})
  assert.equal(strong[0].kind, "jato")
})

test("a long tracked Forrodélico solo leaves space after the first two bars of Jato", () => {
  const solo = {lines: [30000, 60000].map((ms, i) =>
    ({label: "Linha " + i, ms, voice_end_ms: ms + 1800, end_ms: ms + 2000})),
    settings: setEffect(settings, "phaser", {on: false}), bandPhrase: null}
  const jet = plan(solo).find(m => m.kind === "jato" && m.fromMs < 40000)
  assert.ok(jet)
  assert.ok(beats.includes(jet.fromMs))
  assert.equal(jet.tailMs, beats[beats.indexOf(jet.fromMs) + 8])
  assert.equal(jet.landMs, jet.tailMs)
})

test("a strong instrumental arrival gets a lead-in and keeps both bars dry, even when the swell is unavailable", () => {
  const beats = Array.from({length: 361}, (_, i) => i * 500)
  const entry = {beats, bandPhrase: from => from === 32000 ? {contrast: 0.2, bright: true}
    : from === 30000 ? {contrast: 0.4, rising: true} : null}
  const moves = plan(entry)
  assert.deepEqual(moves.map(m => [m.kind, m.layer, m.fromMs, m.tailMs]), [["reverso", "banda", 31000, 32000]])
  for (const change of [{on: false}, {cap: 0}]) {
    assert.deepEqual(plan({...entry, settings: setEffect(settings, "reverso", change)}), [])
  }
  const protectedEntry = plan({...entry, markers: [{type: "vocal", ms: 22700}]})
  assert.ok(!protectedEntry.some(m => m.kind === "reverso"))
  assert.deepEqual(plan({...entry, settings: setLevel(settings, "media")}), moves)
  const many = plan({beats, bandPhrase: from => from % 4000 === 0 ? {contrast: 0.2, bright: true}
    : {contrast: 0.4, rising: true}})
  assert.equal(many.filter(m => m.kind === "reverso").length, 2)
})

test("an easing bright phrase keeps two bars of Jato", () => {
  const moves = plan({bandPhrase: () => ({contrast: 0.15, bright: true, easing: true})})
  assert.ok(moves.some(m => m.kind === "jato"))
  for (const m of moves) assert.equal(m.tailMs, beats[beats.indexOf(m.fromMs) + 8])
})

test("Forrodélico Alta can open two safe solos and reserve a swell for the first long rest", () => {
  const input = {lines: [76000, 133100, 146740].map((ms, i) =>
    ({label: "Linha " + i, ms, voice_end_ms: ms + 1800, end_ms: ms + 2000})),
    settings: setEffect(settings, "phaser", {on: false}), bandPhrase: null, horizonEligible: () => true}
  for (const seed of [1, 13, 77]) {
    const moves = plan({...input, seed})
    assert.equal(moves.filter(m => m.kind === "horizonte").length, 2)
    assert.ok(moves.some(m => m.kind === "reverso" && m.landMs === 76000))
    assert.ok(!plan({...input, seed, horizonEligible: () => false}).some(m => m.kind === "horizonte"))
    const limited = plan({...input, seed, settings: setEffect(input.settings, "horizonte", {cap: 1})})
    assert.equal(limited.filter(m => m.kind === "horizonte").length, 1)
  }
})

test("a narrowing stereo passage can trade a jet for one safe widening without overriding a DJ preference", () => {
  const stereo = {bandPhrase: () => ({contrast: 0.3, bright: true, widthChange: -0.07})}
  let calls = 0
  const wide = plan({...stereo, horizonEligible: () => { calls++; return true }})
  assert.equal(calls, 1)
  assert.equal(wide[1].kind, "horizonte")
  assert.ok(wide.filter(m => m.kind === "jato").length < plan(stereo).filter(m => m.kind === "jato").length)
  assert.deepEqual(plan({...stereo, horizonEligible: () => false}), plan(stereo))
  for (const tuned of [setEffect(settings, "jato", {amount: "muito"}), setEffect(settings, "horizonte", {cap: 0}),
    setLevel(settings, "baixa")]) {
    assert.deepEqual(plan({...stereo, settings: tuned, horizonEligible: () => assert.fail("ineligible")}),
      plan({...stereo, settings: tuned}))
  }
})

test("Forrodélico Alta leaves the reply intact when the earlier stereo slot starts inside it", () => {
  const input = {settings: setEffect(settings, "phaser", {on: false}), seed: 1, bandPhrase: null,
    beats: Array.from({length: 137}, (_, i) => i * 500), durationMs: 68000, horizonEligible: () => true}
  const lines = [{ms: 24000, voice_end_ms: 27300, end_ms: 27300, gap_ms: 760, label: "Na roda da noite"},
    {ms: 45000, end_ms: 47100, label: "Na volta do dia"}]
  const moves = plan({...input, lines})
  const reply = moves.find(m => m.rest)
  assert.equal(reply.tailMs, 28060)
  const solo = moves.find(m => m.layer === "banda" && m.fromMs >= reply.landMs)
  assert.equal(solo.kind, "jato")
  assert.equal(solo.fromMs, 30000)
  const short = [{...lines[0], gap_ms: 250}, lines[1]]
  assert.ok(plan({...input, lines: short}).some(m => m.kind === "horizonte" && m.fromMs === 28000))
})

test("Forrodélico Alta catches short changes between phrase starts without crossing the voice or the exit", () => {
  const beats = Array.from({length: 217}, (_, i) => i * 500)
  const bandPhrase = from => from % 4000 === 2000 ? {contrast: 0.25, bright: true} : null
  const input = {beats, durationMs: 108000, bandPhrase,
    lines: [{ms: 12500, voice_end_ms: 12900, end_ms: 29500, label: "No salão"}]}
  const sweeps = moves => moves.filter(m => ["phaser", "jato"].includes(m.kind))
  const high = sweeps(plan(input))
  assert.ok(high.length >= 10, String(high.length))
  assert.ok(high.every(m => m.tailMs - m.fromMs === 2000))
  assert.ok(high.every(m => m.fromMs >= 8000 && m.tailMs <= 104000 &&
    (m.tailMs <= 11500 || m.fromMs >= 30500)))
  assert.ok(high.every((m, i) => !i || m.fromMs - high[i - 1].tailMs >= 1000))
  assert.deepEqual(sweeps(plan({...input, settings: setLevel(settings, "media")})), high.slice(0, 20))
  assert.ok(plan({...input, settings: setMix(settings, "budget", 4)}).length <= 4)
})

test("short changes keep the original stereo choice and the dry landing of a measured arrival", () => {
  const beats = Array.from({length: 217}, (_, i) => i * 500)
  const input = {beats, durationMs: 108000, horizonEligible: () => true}
  const main = from => from === 16000 ? {contrast: 0.5, widthChange: 0.2}
    : from === 48000 ? {contrast: 0.2} : from === 46000 ? {contrast: 0.4, rising: true} : null
  const baseline = plan({...input, bandPhrase: main})
  assert.deepEqual(baseline.map(m => m.kind), ["horizonte", "reverso"])
  const bandPhrase = from => main(from) ?? ([30000, 50000].includes(from) ? {contrast: 0.6, widthChange: 0.3} : null)
  const expanded = plan({...input, bandPhrase})
  for (const move of baseline) assert.deepEqual(expanded.find(m => m.id === move.id), move)
  assert.ok(expanded.some(m => m.fromMs === 30000))
  assert.ok(expanded.every(m => m.tailMs <= 48000 || m.fromMs >= 52000))
})

test("Alta recovers a tracked opening missed by the average BPM without moving later gestures", () => {
  const beats = Array.from({length: 241}, (_, i) => 100 + i * 450)
  const opening = beats[16], end = beats[24]
  const later = from => from === beats[80] ? {contrast: 0.55, bright: true, widthChange: 0.25} : null
  const phrase = {contrast: 0.6, bright: false, widthChange: 0.15}
  const input = {beats, gridPhaseMs: beats[0], bpm: 100, durationMs: 108100, horizonEligible: () => true,
    lines: [{ms: 12500, voice_end_ms: 12800, end_ms: 30000, label: "Ô"}],
    bandPhrase: from => from === opening ? phrase : later(from)}
  const baseline = plan({...input, bandPhrase: later})
  const decisions = []
  const moves = plan({...input, decisions})
  assert.equal(baseline[0].kind, "horizonte")
  assert.deepEqual(moves.slice(1), baseline)
  assert.deepEqual([moves[0].kind, moves[0].fromMs, moves[0].tailMs], ["horizonte", opening, end])
  assert.equal(decisions.filter(d => d.status === "planned" && d.id === moves[0].id).length, 1)
  for (const change of [{transcribed: false}, {settings: setMix(settings, "introBeats", 32)},
    {settings: setLevel(settings, "baixa")}, {markers: [{type: "vocal", ms: end + 200}]},
    {markers: [{type: "outro", ms: end - 1}]}, {beats: beats.slice(0, 28)}]) {
    assert.ok(!plan({...input, ...change}).some(m => m.fromMs === opening))
  }
  const arrival = from => from === beats[12] ? {rising: true, contrast: 0.45} : input.bandPhrase(from)
  assert.deepEqual(plan({...input, bandPhrase: arrival}), baseline)
  assert.ok(!plan({...input, horizonEligible: () => false}).some(m => m.kind === "horizonte"))
})

test("a measured stereo opening and a dry arrival do not require Jato or Phaser to be enabled", () => {
  const only = setEffect(setEffect(settings, "jato", {on: false}), "phaser", {on: false})
  const input = {settings: only, beats: Array.from({length: 361}, (_, i) => i * 500),
    bandPhrase: from => from === 8000 ? {contrast: 0.5, widthChange: 0.3}
      : from === 30000 ? {contrast: 0.4, rising: true} : from === 32000 ? {contrast: 0.5} : null}
  const moves = plan({...input, horizonEligible: () => true})
  assert.deepEqual(moves.map(m => [m.kind, m.fromMs, m.tailMs]), [["horizonte", 8000, 12000], ["reverso", 31000, 32000]])
  assert.deepEqual(plan({...input, horizonEligible: () => false}).map(m => m.kind), ["reverso"])
})

test("maximum Horizonte can replace a second sweep without exceeding its ceiling", () => {
  const input = {settings: setEffect(settings, "horizonte", {amount: "muito", cap: 2}),
    bandPhrase: () => ({contrast: 0.4, bright: true, widthChange: 0.3}), horizonEligible: () => true}
  const before = plan({...input, settings})
  const after = plan(input)
  assert.equal(after.filter(m => m.kind === "horizonte").length, 2)
  assert.ok(after.filter(m => m.kind === "jato").length < before.filter(m => m.kind === "jato").length)
  assert.equal(plan({...input, settings: setEffect(input.settings, "horizonte", {cap: 1})}).filter(m => m.kind === "horizonte").length, 1)
})

test("a third safe stereo passage can break up a run of jets on Muito", () => {
  const high = setEffect(settings, "horizonte", {amount: "muito"})
  const input = {settings: high, bandPhrase: () => ({contrast: 0.45, bright: true, widthChange: -0.2}),
    horizonEligible: () => true}
  const limited = plan({...input, settings: setEffect(high, "horizonte", {cap: 2})})
  const moves = plan(input)
  const count = (list, kind) => list.filter(m => m.kind === kind).length
  assert.equal(count(moves, "horizonte"), 3)
  assert.equal(count(limited, "horizonte"), 2)
  assert.ok(count(moves, "jato") < count(limited, "jato"))
  assert.equal(count(plan({...input, horizonEligible: () => false}), "horizonte"), 0)
})

test("on Muito a smaller stereo change can take a repeated jet but flat or unsafe stereo cannot", () => {
  const high = setEffect(settings, "horizonte", {amount: "muito"})
  const input = {settings: high, bandPhrase: () => ({contrast: 0.25, bright: true, widthChange: 0.045}),
    horizonEligible: () => true}
  const baseline = plan({...input, horizonEligible: () => false})
  const widened = plan(input)
  assert.equal(widened.find(m => m.kind !== "phaser").kind, "jato")
  assert.ok(widened.some(m => m.kind === "horizonte"))
  assert.equal(widened.length, baseline.length)
  assert.deepEqual(plan({...input, bandPhrase: () => ({contrast: 0.25, bright: true, widthChange: 0})}), baseline)
})
