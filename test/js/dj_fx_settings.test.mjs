import assert from "node:assert/strict"
import test from "node:test"
import {FX_AMOUNTS, FX_CAPS, FX_SETTINGS_KEY, MIX_CONTROLS, clearTuning, defaultFxSettings, levelUses, readFxSettings,
  setEffect, setLevel, setMix, setOn, tunedRules, tuningCount, tuningKey, writeFxSettings} from "../../assets/js/dj/fx_settings.js"
import {AUTO_LEVELS, AUTO_LEVEL_ORDER, DEFAULT_AUTO_LEVEL} from "../../assets/js/dj/fx_visuals.js"
import {ONE_CLICK_FX} from "../../assets/js/dj/one_click_fx.js"

function fakeStorage(initial = {}) {
  const data = new Map(Object.entries(initial))
  return {getItem: key => data.has(key) ? data.get(key) : null, setItem: (key, value) => data.set(key, String(value)), data}
}
const refusing = {getItem() { throw new Error("refused") }, setItem() { throw new Error("refused") }}
const alta = setLevel(defaultFxSettings(), "alta")

test("the defaults: Auto off, the default level, nothing tuned", () => {
  assert.deepEqual(defaultFxSettings(), {on: false, level: DEFAULT_AUTO_LEVEL, effects: {}, mix: {}})
  assert.equal(tuningCount(defaultFxSettings()), 0)
  assert.deepEqual(FX_AMOUNTS, ["pouco", "normal", "muito"])
})

test("every control names a rule the levels have, and every level's own value is one the control can show", () => {
  for (const {key, label, min, max, step} of MIX_CONTROLS) {
    assert.ok(label && step > 0 && max > min, key)
    for (const level of AUTO_LEVEL_ORDER) {
      const value = AUTO_LEVELS[level][key]
      assert.ok(value >= min && value <= max && (value - min) % step === 0, `${key} at ${level}: ${value}`)
    }
  }
  assert.deepEqual(MIX_CONTROLS.map(c => c.key), ["atOnce", "budget", "minGapBeats", "introBeats"])
  for (const [kind, {rule, options}] of Object.entries(FX_CAPS)) {
    assert.ok(ONE_CLICK_FX.includes(kind))
    for (const level of AUTO_LEVEL_ORDER) assert.ok(options.includes(AUTO_LEVELS[level][rule]), `${rule} at ${level}`)
  }
})

test("a first read migrates the old keys: the night's level, and Auto on if either deck had it on", () => {
  const storage = fakeStorage({"beatgrid:fx-auto-level": "alta", "beatgrid:fx-auto:a": "off", "beatgrid:fx-auto:b": "on"})
  assert.deepEqual(readFxSettings(storage), {on: true, level: "alta", effects: {}, mix: {}})
  assert.deepEqual(readFxSettings(fakeStorage({"beatgrid:fx-auto-level": "nope", "beatgrid:fx-auto:a": "off"})), defaultFxSettings())
  // Once written, the new key is the only one read.
  writeFxSettings(storage, setOn(setLevel(readFxSettings(storage), "baixa"), false))
  assert.deepEqual(readFxSettings(storage), {on: false, level: "baixa", effects: {}, mix: {}})
})

test("refused, empty or broken storage reads as the defaults and never throws", () => {
  for (const storage of [null, undefined, refusing, fakeStorage(), fakeStorage({[FX_SETTINGS_KEY]: "{not json"}),
    fakeStorage({[FX_SETTINGS_KEY]: "null"}), fakeStorage({[FX_SETTINGS_KEY]: "[1]"})]) {
    assert.deepEqual(readFxSettings(storage), defaultFxSettings())
  }
  assert.doesNotThrow(() => writeFxSettings(refusing, alta))
  assert.doesNotThrow(() => writeFxSettings(null, alta))
})

test("what is read is validated: unknown kinds, keys and values go, numbers are clamped to what the controls offer", () => {
  const stored = {on: "yes", level: "alta", junk: 1,
    effects: {eco: {on: false, amount: "demais", extra: 1}, laser: {on: false}, dub: {amount: "muito", on: true},
      queda: {cap: -9}, repete: {cap: 99}, plateia: {cap: "2"}, jato: {cap: 1}},
    mix: {atOnce: 9, budget: 13, minGapBeats: "2", introBeats: -8, reverb: 3}}
  assert.deepEqual(readFxSettings(fakeStorage({[FX_SETTINGS_KEY]: JSON.stringify(stored)})), {on: false, level: "alta",
    effects: {eco: {on: false}, dub: {amount: "muito"}, queda: {cap: 0}},
    mix: {budget: 12, introBeats: 0}})
})

test("a round trip through storage keeps the tuning", () => {
  const storage = fakeStorage()
  const tuned = setMix(setEffect(setEffect(setOn(alta, true), "eco", {amount: "muito"}), "repete", {on: false, cap: 1}), "budget", 24)
  writeFxSettings(storage, tuned)
  assert.deepEqual(readFxSettings(storage), tuned)
  assert.deepEqual(tuned, {on: true, level: "alta", effects: {eco: {amount: "muito"}, repete: {on: false, cap: 1}}, mix: {budget: 24}})
})

test("an explicit budget at the preset selection still limits added beds after a reload", () => {
  const storage = fakeStorage()
  for (const [level, chosen, preset] of [["media", 12, 14], ["alta", 16, 20]]) {
    const base = setLevel(defaultFxSettings(), level)
    writeFxSettings(storage, setMix(base, "budget", chosen))
    const loaded = readFxSettings(storage)
    assert.equal(loaded.mix.budget, chosen)
    assert.equal(tunedRules(loaded).trackLimit, chosen)
    writeFxSettings(storage, clearTuning(loaded))
    assert.equal(tunedRules(readFxSettings(storage)).trackLimit, preset)
  }
})

test("the setters are pure, store only what differs from the level, and a patch back to the default removes the deviation", () => {
  const base = defaultFxSettings()
  const off = setEffect(base, "eco", {on: false})
  assert.deepEqual([base.effects, off.effects], [{}, {eco: {on: false}}])
  assert.deepEqual(setEffect(off, "eco", {on: true}).effects, {})
  assert.deepEqual(setEffect(setEffect(off, "eco", {amount: "pouco"}), "eco", {on: true}).effects, {eco: {amount: "pouco"}})
  assert.deepEqual(setEffect(setEffect(base, "eco", {amount: "muito"}), "eco", {amount: "normal"}).effects, {})
  assert.deepEqual(setEffect(alta, "repete", {cap: 1}).effects, {repete: {cap: 1}})
  assert.deepEqual(setEffect(setEffect(alta, "repete", {cap: 1}), "repete", {cap: AUTO_LEVELS.alta.repeteMax}).effects, {})
  assert.deepEqual(setEffect(base, "laser", {on: false}).effects, {})
  assert.deepEqual(setMix(base, "budget", 24).mix, {budget: 24})
  assert.deepEqual(setMix(setMix(base, "introBeats", 0), "introBeats", AUTO_LEVELS.media.introBeats).mix, {})
  assert.deepEqual(setMix(base, "budget", 999).mix, {budget: 60})
  assert.deepEqual(setMix(base, "volume", 3).mix, {})
  assert.throws(() => { off.effects.eco.on = true }, TypeError)
})

test("a change of level keeps the tuning, and clearing it keeps the level and Auto's switch", () => {
  const tuned = setMix(setEffect(setOn(defaultFxSettings(), true), "eco", {amount: "muito"}), "introBeats", 8)
  const moved = setLevel(tuned, "alta")
  assert.deepEqual(moved, {on: true, level: "alta", effects: {eco: {amount: "muito"}}, mix: {introBeats: 8}})
  assert.equal(setLevel(tuned, "nope").level, "media")
  assert.deepEqual(clearTuning(moved), {on: true, level: "alta", effects: {}, mix: {}})
  assert.equal(tuningCount(moved), 2)
  assert.equal(tuningCount(setEffect(moved, "repete", {on: false, cap: 1})), 4)
})

test("tunedRules: the level's rules with the DJ's mix, what is off, how much of each, and the ceilings", () => {
  assert.deepEqual({...tunedRules(alta), off: null, amount: null}, {...AUTO_LEVELS.alta, trackLimit: 20, off: null, amount: null})
  const tuned = [["eco", {on: false}], ["dub", {amount: "muito"}], ["pingpong", {amount: "pouco"}], ["repete", {cap: 1}],
    ["varredura", {on: false}], ["radio", {on: false}]]
    .reduce((settings, [kind, patch]) => setEffect(settings, kind, patch), setMix(setMix(alta, "budget", 24), "introBeats", 0))
  const rules = tunedRules(tuned)
  assert.deepEqual([...rules.off].sort(), ["eco", "radio", "varredura"])
  assert.deepEqual(rules.amount, {suspensao: 1.6, dub: 1.6, pingpong: 0.5})
  assert.deepEqual([rules.budget, rules.introBeats, rules.repeteMax], [24, 0, 1])
  // What is off is already out of what the planner reads.
  assert.deepEqual([rules.alternate, rules.beds, rules.radio], [["pingpong", "dub"], ["jato", "phaser", "tremolo"], false])
  assert.deepEqual([AUTO_LEVELS.alta.alternate.length, AUTO_LEVELS.alta.beds.length], [3, 4], "the level's table is untouched")
  const none = tunedRules(["repete", "queda", "reverso"].reduce((settings, kind) => setEffect(settings, kind, {on: false}), alta))
  assert.deepEqual([none.repeteMax, none.quedaMax, none.reversoMax], [0, 0, 0])
  // The new ceilings are the DJ's too, and a bed turned off leaves the beds.
  const fewer = tunedRules(setEffect(setEffect(setEffect(alta, "queda", {cap: 1}), "reverso", {cap: 1}), "tremolo", {on: false}))
  assert.deepEqual([fewer.quedaMax, fewer.reversoMax, fewer.beds], [1, 1, ["varredura", "jato", "phaser"]])
})

test("a bed that only fills quiet stretches is greyed where the density has no fills, and the rules stay as they were", () => {
  const psy = level => ({profile: "psy", level})
  assert.deepEqual(["baixa", "media", "alta"].map(level => levelUses(psy(level), "varredura")), [false, true, true])
  assert.equal(levelUses(psy("baixa"), "phaser"), true, "the Phaser still takes the solos")
  // Greying is the sheet's business: the planner reads the same beds, so the script does not move.
  const rules = tunedRules(psy("baixa"))
  assert.deepEqual([rules.beds, rules.fillMax, rules.off.has("varredura")], [["varredura", "phaser"], 0, false])
})

test("how many at once is the DJ's call: one means one at a time, more lets the lanes stack", () => {
  assert.deepEqual([tunedRules(setMix(alta, "atOnce", 1)).atOnce, tunedRules(setMix(alta, "atOnce", 1)).layered], [1, false])
  const baixa = setLevel(alta, "baixa")
  assert.deepEqual([tunedRules(setMix(baixa, "atOnce", 2)).atOnce, tunedRules(setMix(baixa, "atOnce", 2)).layered], [2, true])
  assert.equal(tunedRules(baixa).layered, false)
})

test("an effect the level never schedules stays unscheduled: its ceiling is not raised, and the sheet can grey it", () => {
  const uses = level => ONE_CLICK_FX.filter(kind => levelUses(level, kind))
  assert.deepEqual(uses("baixa"), ["eco", "salao", "pingpong"])
  assert.deepEqual(uses("media"), ["eco", "salao", "radio", "subida", "pingpong", "jato", "varredura", "queda", "phaser", "horizonte", "acento", "suspensao", "foco"])
  assert.deepEqual(uses("alta"), ONE_CLICK_FX.filter(kind => kind !== "plateia"))
  assert.equal(levelUses("nope", "eco"), false)
  const media = setEffect(defaultFxSettings(), "repete", {cap: 1})
  assert.deepEqual(tunedRules(media).repeteMax, 0)
  // The reverse echo is Alta's: a ceiling at Média raises nothing; the Queda's ceiling is Média's to change.
  assert.deepEqual([tunedRules(setEffect(media, "reverso", {cap: 2})).reversoMax, tunedRules(setEffect(media, "queda", {cap: 3})).quedaMax], [0, 3])
})

test("a density that hides a pedal keeps its explicit zero ceiling through a profile round trip", async () => {
  const {setProfile} = await import("../../assets/js/dj/fx_settings.js")
  const storage = fakeStorage()
  for (const [kind, {rule}] of Object.entries(FX_CAPS)) {
    if (!levelUses(alta, kind)) continue
    const muted = setEffect(alta, kind, {cap: 0})
    const low = setLevel(muted, "baixa")
    assert.equal(levelUses(low, kind), false)
    writeFxSettings(storage, setProfile(low, "space"))
    const restored = setLevel(setProfile(readFxSettings(storage), "classic"), "alta")
    assert.equal(tunedRules(restored)[rule], 0, kind)
    assert.equal(tuningKey(restored), tuningKey(muted))
    assert.equal(tuningKey(clearTuning(restored)), tuningKey(alta))
  }
  assert.equal(tuningCount(setLevel(setLevel(alta, "baixa"), "alta")), 0)
})

test("the cache key changes with the level and the tuning, not with Auto's switch nor the order of the taps", () => {
  const one = setMix(setEffect(alta, "eco", {amount: "muito"}), "budget", 24)
  const other = setEffect(setMix(setOn(alta, true), "budget", 24), "eco", {amount: "muito"})
  assert.equal(tuningKey(one), tuningKey(other))
  assert.notEqual(tuningKey(one), tuningKey(alta))
  assert.notEqual(tuningKey(alta), tuningKey(defaultFxSettings()))
  assert.equal(typeof tuningKey(one), "string")
})

test("saved Picote settings are discarded without disturbing the night's other tuning", () => {
  const saved = {on: true, level: "alta", effects: {picote: {cap: 6, amount: "muito", on: false}, eco: {amount: "pouco"}}, mix: {budget: 24}}
  const storage = fakeStorage({[FX_SETTINGS_KEY]: JSON.stringify(saved)})
  const expected = {...saved, effects: {eco: {amount: "pouco"}}}
  assert.deepEqual(readFxSettings(storage), expected)
  assert.deepEqual(writeFxSettings(storage, saved), expected)
  assert.equal(levelUses("alta", "picote"), false)
  assert.ok(!Object.hasOwn(FX_CAPS, "picote"))
  assert.ok(!Object.hasOwn(tunedRules(saved), "picoteMax"))
})

test("the recommended palette is automatic, editable, and restored by clearing tuning", () => {
  const medium = defaultFxSettings()
  const high = setLevel(medium, "alta")
  assert.deepEqual([tunedRules(medium).horizonteMax, tunedRules(medium).focoMax], [1, 1])
  assert.equal(tunedRules(high).amount.suspensao, 1.6)
  assert.equal(tunedRules(high).amount.oitava ?? 1, 1)
  assert.equal(tuningCount(high), 0)
  const storage = fakeStorage()
  writeFxSettings(storage, setEffect(high, "suspensao", {amount: "normal"}))
  assert.equal(tunedRules(readFxSettings(storage)).amount.suspensao, 1)
  assert.equal(tunedRules(clearTuning(readFxSettings(storage))).amount.suspensao, 1.6)
})

test("a DJ can audition profiles, reload and recover each tuning without toggling Auto", async () => {
  const {profileId, setProfile, FX_PROFILES} = await import("../../assets/js/dj/fx_settings.js")
  const manual = setMix(setOn(setEffect(alta, "foco", {on: false}), true), "budget", 12)
  assert.equal(profileId(manual), "classic")
  assert.deepEqual(FX_PROFILES.map(p => p.id), ["classic", "roots", "voice", "pulse", "space", "psy"])
  const roots = setProfile(manual, "roots")
  assert.deepEqual([roots.on, roots.level, tuningCount(roots)], [true, "baixa", 0])
  const custom = setEffect(setLevel(roots, "alta"), "calor", {cap: 0, amount: "normal"})
  const voice = setMix(setProfile(custom, "voice"), "budget", 4)
  const storage = fakeStorage()
  writeFxSettings(storage, setOn(voice, false))
  const loaded = readFxSettings(storage)
  assert.deepEqual([profileId(loaded), loaded.on, loaded.mix.budget], ["voice", false, 4])
  const restored = setProfile(loaded, "roots")
  assert.deepEqual([restored.on, restored.level, restored.effects], [false, "alta", custom.effects])
  assert.equal(tuningKey(restored), tuningKey(custom))
  assert.notEqual(tuningKey(roots), tuningKey(setLevel(setProfile(roots, "voice"), "baixa")))
  const reset = clearTuning(restored)
  assert.deepEqual([reset.level, profileId(reset), tuningCount(reset)], ["baixa", "roots", 0])
  assert.equal(setProfile(reset, "voice").mix.budget, 4)
  assert.equal(tuningKey(setProfile(reset, "classic")), tuningKey(manual))
  assert.deepEqual(setProfile(restored, "__proto__"), restored)
  assert.equal(profileId({profile: "constructor"}), "classic")
})

test("profile weights and exclusions survive a density change and explicit DJ overrides", async () => {
  const {effectAmount, setProfile} = await import("../../assets/js/dj/fx_settings.js")
  const low = setLevel(setProfile(alta, "space"), "baixa")
  assert.equal(levelUses(low, "oitava"), true)
  assert.equal(levelUses(low, "radio"), false)
  assert.equal(effectAmount(low, "foco"), "muito")
  assert.equal(tunedRules(low).pingpongMax, 1)
  const high = setLevel(setEffect(setEffect(low, "pingpong", {amount: "normal"}), "foco", {on: false}), "alta")
  assert.equal(tunedRules(high).pingpongMax, 6)
  assert.equal(tunedRules(high).focoMax, 0)
  assert.equal(effectAmount(high, "pingpong"), "normal")
  assert.equal(tunedRules(setEffect(high, "repete", {cap: 2})).repeteMax, 0)
  const bad = {profile: "roots", level: {toString: null}, on: true, profiles: {unknown: low}}
  assert.deepEqual(readFxSettings(fakeStorage({[FX_SETTINGS_KEY]: JSON.stringify(bad)})),
    {on: true, profile: "roots", level: "baixa", effects: {}, mix: {}})
})

test("a veto on a borrowed pedal survives parking it on the signature palette", () => {
  const high = {...alta, profile: "voice"}
  assert.ok(levelUses(high, "reverso"))
  const low = setLevel(setEffect(high, "reverso", {cap: 0}), "baixa")
  assert.ok(!levelUses(low, "reverso"))
  assert.equal(tunedRules(setLevel(low, "alta")).reversoMax, 0)
})

test("Forrodélico Média inherits the complete former Alta and reserves remix moves for Alta", () => {
  const high = {...alta, profile: "psy"}
  const medium = setLevel(high, "media")
  const m = tunedRules(medium), h = tunedRules(high)
  assert.deepEqual([m.trackLimit, m.atOnce, m.horizonteMax, m.replyLimit, m.psychedelicHigh, m.soloReply],
    [20, 3, 3, 3, true, true])
  assert.ok(levelUses(medium, "jato"))
  assert.ok(!levelUses(medium, "repete"))
  assert.deepEqual([h.trackLimit, h.repeteMax, h.psyRemix], [24, 1, true])
  assert.ok(levelUses(high, "repete"))
  const custom = setMix(setEffect(high, "repete", {cap: 0}), "budget", 12)
  const restored = tunedRules(setLevel(setLevel(custom, "media"), "alta"))
  assert.deepEqual([restored.trackLimit, restored.repeteMax], [12, 0])
  assert.equal(tunedRules(setEffect(high, "repete", {cap: 2})).repeteMax, 1)
  assert.equal(tunedRules(setLevel(high, "baixa")).trackLimit, 4)
})

test("the previous Forrodélico medium is recoverable without downgrading Alta or losing a saved veto", async () => {
  const {setPreviousMedium, setProfile} = await import("../../assets/js/dj/fx_settings.js")
  const medium = setEffect(setLevel(setProfile(defaultFxSettings(), "psy"), "media"), "repete", {cap: 0})
  const previous = setPreviousMedium(medium, true)
  assert.deepEqual([tunedRules(previous).trackLimit, levelUses(previous, "jato"), tunedRules(previous).psychedelicHigh], [8, false, false])
  const storage = fakeStorage()
  writeFxSettings(storage, setProfile(previous, "roots"))
  const restored = setProfile(readFxSettings(storage), "psy")
  assert.equal(tuningKey(restored), tuningKey(previous))
  assert.notEqual(tuningKey(restored), tuningKey(medium))
  assert.equal(tunedRules(setLevel(restored, "alta")).repeteMax, 0)
  assert.equal(tunedRules(setPreviousMedium(restored, false)).trackLimit, 20)
})
