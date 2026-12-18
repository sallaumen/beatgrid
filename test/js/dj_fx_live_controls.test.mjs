// A control the sheet lights must reach the script Auto plans. These guards walk the sheet's own
// metadata (the catalog, FX_CAPS, MIX_CONTROLS, levelUses) over three synthetic records, so a
// pedal, ceiling or range that nothing in the planner reads fails here before it ships.
// They prove a path exists, not how often it is taken: test/js/support/roteiro_stats.mjs measures that.
import assert from "node:assert/strict"
import test from "node:test"
import {catalogList} from "../../assets/js/dj/fx_catalog.js"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {FX_CAPS, FX_PROFILES, FX_SETTINGS_KEY, MIX_CONTROLS, defaultFxSettings, levelUses, readFxSettings, setEffect, setLevel, setMix,
  setProfile, tunedRules, tuningCount, tuningKey} from "../../assets/js/dj/fx_settings.js"
import {AUTO_LEVEL_ORDER} from "../../assets/js/dj/fx_visuals.js"

// 120 BPM, 200 s, tracked beats: verses and a repeated refrão on the bar, a crowded record, and
// one of long solos. Every measurement the booth takes from decoded audio answers yes.
const sung = (ms, label, gapBeats) => ({ms, end_ms: ms + 3_000, voice_end_ms: ms + 3_000, label,
  ...(gapBeats == null ? {} : {gap_ms: gapBeats * 500})})
const refrao = (ms, lastGap) => [sung(ms, "vem dançar", 0.4), sung(ms + 4_000, "até o sol raiar", lastGap)]
const song = [
  sung(20_000, "chegou a noite", 0.4), sung(24_000, "a sanfona chamou", 1.2), sung(28_000, "o salão encheu", 0.4),
  sung(32_000, "e a zabumba bateu", 2), ...refrao(36_000, 1.6),
  sung(44_000, "no passo do xote", 0.4), sung(48_000, "de rosto colado", 1.5), sung(52_000, "ninguém vai embora", 0.4),
  sung(56_000, "enquanto tem fole", 1), ...refrao(60_000, 3.2),
  sung(84_000, "a lua subiu", 0.4), sung(88_000, "o candeeiro acendeu", 0.4), sung(92_000, "e o trio tocou", 2),
  sung(96_000, "pra gente rodar", 0.4), ...refrao(100_000, 1.6),
  sung(108_000, "a poeira subiu", 1.5), sung(112_000, "do chão do terreiro", 0.4), sung(116_000, "e o dia nasceu", 2.4),
  ...refrao(150_000, null),
]
const packed = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
const solos = Array.from({length: 12}, (_, i) => sung(12_000 + 16_000 * i, `volta ${i}`, 8))
const SONG_MS = 200_000
const yes = () => true
// A band phrase that differs from bar to bar, the same on every run.
const bandPhrase = (from, to) => {
  const h = Math.imul(Math.round(from) ^ Math.imul(Math.round(to), 40_503), 0x5bd1e995) >>> 8
  return {contrast: 0.2 + (h % 60) / 100, bright: h % 2 === 0, widthChange: ((h >> 5) % 60 - 30) / 100, rising: (h >> 7) % 4 === 0, easing: (h >> 9) % 3 === 0}
}
const measured = {bpm: 120, durationMs: SONG_MS, beats: Array.from({length: SONG_MS / 500 + 1}, (_, i) => i * 500), transcribed: true, bandPhrase,
  repeatEligible: yes, answerEligible: yes, horizonEligible: yes, accentEligible: yes, calorEligible: yes, suspensionEligible: yes,
  focoEligible: yes, octaveEligible: yes}
const records = [song, packed, solos].flatMap(lines => Array.from({length: 12}, (_, seed) => ({lines, seed})))
const plan = (settings, record) => planRoteiro({...measured, ...record, settings})
const script = moves => JSON.stringify(moves.map(m => [m.kind, m.fromMs, m.landMs, m.tailMs, m.sliceBeats]))
const count = (moves, kind) => moves.filter(m => m.kind === kind).length
const differ = (a, b) => records.some(record => script(plan(a, record)) !== script(plan(b, record)))

const name = settings => `${FX_PROFILES.find(p => p.id === (settings.profile ?? "classic")).label} ${settings.level}`
const desks = FX_PROFILES.flatMap(({id}) => AUTO_LEVEL_ORDER.map(level => setLevel(setProfile(defaultFxSettings(), id), level)))
const pedals = catalogList().filter(entry => !entry.manual).map(entry => entry.kind)
// As the sheet paints it: bars and switch work where the level uses the pedal and its ceiling is not zero.
const lit = (settings, kind) => levelUses(settings, kind) && !(FX_CAPS[kind] && tunedRules(settings)[FX_CAPS[kind].rule] === 0)

test("a pad Auto never plays is hand-only on the sheet and keeps no Auto tuning, even from old storage", () => {
  for (const {kind, manual} of catalogList()) {
    assert.equal(Boolean(manual), !desks.some(desk => levelUses(desk, kind)), `${kind}: manual on the sheet only if no profile schedules it`)
    if (!manual) continue
    assert.equal(FX_CAPS[kind], undefined, `${kind} has a ceiling nothing reads`)
    const old = {on: true, level: "alta", effects: {[kind]: {on: false, amount: "muito", cap: 2}, eco: {on: false}}}
    const tuned = setEffect(setEffect(defaultFxSettings(), kind, {on: false, amount: "muito"}), kind, {cap: 2})
    assert.deepEqual(tuned, defaultFxSettings())
    assert.equal(tuningCount(tuned), 0)
    const read = readFxSettings({getItem: key => key === FX_SETTINGS_KEY ? JSON.stringify(old) : null})
    assert.deepEqual(read.effects, {eco: {on: false}}, "the rest of the night's tuning survives")
    assert.equal(tuningKey(read), tuningKey({...old, effects: {eco: {on: false}}}))
  }
})

test("every pedal the sheet lights has a way into the script, and one it greys never plays", () => {
  for (const desk of desks) {
    const played = new Set(records.flatMap(record => plan(desk, record).map(move => move.kind)))
    for (const kind of played) assert.ok(lit(desk, kind), `${name(desk)} plays ${kind} while the sheet greys it`)
  }
  // Favoured and alone, Auto plans a lit pedal on some record.
  for (const desk of desks) for (const kind of pedals) {
    if (!lit(desk, kind)) continue
    const alone = pedals.filter(other => other !== kind).reduce((s, other) => setEffect(s, other, {on: false}), setEffect(desk, kind, {amount: "muito"}))
    assert.ok(records.some(record => count(plan(alone, record), kind) > 0), `${name(desk)} lights ${kind} but never plans it`)
  }
})

test("every pedal's switch, bars and ceiling change the script somewhere", () => {
  // The first desk and record where the tuning does what `found` asks of its plan.
  const somewhere = (where, tune, found) => {
    for (const desk of where) for (const record of records) if (found(plan(tune(desk), record))) return {desk, record}
    return null
  }
  for (const kind of pedals) {
    const where = desks.filter(desk => lit(desk, kind))
    assert.ok(where.length, `${kind} is lit on no profile`)
    const favoured = desk => setEffect(desk, kind, {amount: "muito"})
    const played = somewhere(where, favoured, moves => count(moves, kind) > 0)
    assert.ok(played, `${kind} is never planned`)
    assert.equal(count(plan(setEffect(favoured(played.desk), kind, {on: false}), played.record), kind), 0, `${kind} plays switched off`)
    assert.ok(where.some(desk => differ(setEffect(desk, kind, {amount: "pouco"}), favoured(desk))), `${kind}: the bars change nothing`)
    const cap = FX_CAPS[kind]
    if (!cap) continue
    // Favoured, some record takes as many as the highest ceiling allows; each lower one then holds it back.
    const top = cap.options.at(-1), capped = n => desk => setEffect(favoured(desk), kind, {cap: n})
    const full = somewhere(where.filter(desk => tunedRules(capped(top)(desk))[cap.rule] === top), capped(top), moves => count(moves, kind) === top)
    assert.ok(full, `${kind}: no record reaches the ceiling of ${top}`)
    for (const n of cap.options) {
      const most = count(plan(capped(n)(full.desk), full.record), kind)
      assert.ok(n === top ? most === n : most <= n, `${kind}: ${most} in a record with a ceiling of ${n}`)
    }
  }
})

test("every range of the mix changes the script somewhere", () => {
  for (const {key, min, max} of MIX_CONTROLS) {
    assert.ok(desks.some(desk => differ(setMix(desk, key, min), setMix(desk, key, max))), `${key} changes nothing`)
  }
})
