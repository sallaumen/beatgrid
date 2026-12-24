import assert from "node:assert/strict"
import test from "node:test"
import {BEDS, CATCHES, FX_TRAITS, LAYER, ONE_CLICK_FX, SOLO_FX, THROWS} from "../../assets/js/dj/fx_traits.js"
import {FX_CAPS} from "../../assets/js/dj/fx_settings.js"
import {BED_BEATS} from "../../assets/js/dj/one_click_fx.js"

const KNOWN = ["name", "lane", "group", "peaks", "bus", "takes", "shape", "catches", "whole", "solo", "support"]

// The headroom guard is the one a new effect used to miss in silence: `peaks` has no default.
test("every effect states its name, lane, group and whether it can lift a peak", () => {
  for (const [kind, row] of Object.entries(FX_TRAITS)) {
    assert.ok(row.name, `${kind}: name`)
    assert.ok(["voz", "banda"].includes(row.lane), `${kind}: lane`)
    assert.ok(row.group, `${kind}: group`)
    assert.equal(typeof row.peaks, "boolean", `${kind}: say whether it can lift a peak (peaks)`)
    assert.ok([undefined, "throw", "bed"].includes(row.shape), `${kind}: shape`)
    assert.ok([undefined, "filters", "dry"].includes(row.takes), `${kind}: takes`)
    assert.deepEqual(Object.keys(row).filter(trait => !KNOWN.includes(trait)), [], `${kind}: unknown trait`)
  }
})

test("a trait that needs another module's number has it there", () => {
  assert.deepEqual(Object.keys(BED_BEATS).sort(), [...BEDS].sort(), "a bed's length lives in BED_BEATS")
  for (const kind of SOLO_FX) assert.ok(FX_CAPS[kind], `${kind}: Auto needs its ceiling in FX_CAPS`)
})

test("throws are voice moves, and only throws catch the line's words", () => {
  for (const kind of THROWS) assert.equal(LAYER[kind], "voz", kind)
  for (const kind of CATCHES) assert.ok(THROWS.includes(kind), kind)
  assert.equal(new Set(ONE_CLICK_FX.map(kind => FX_TRAITS[kind].name)).size, ONE_CLICK_FX.length)
})
