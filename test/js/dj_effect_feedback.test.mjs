import assert from "node:assert/strict"
import test from "node:test"
import {describeFilter, paintTransitionEcho} from "../../assets/js/dj/effect_feedback.js"
import {applyFilter} from "../../assets/js/dj/deck_mix.js"

test("the manual filter readout follows the cutoff sent to the active shelf on both sides", () => {
  const eq = {hpf: {frequency: {}}, lpf: {frequency: {}}}
  for (const [position, label, frequency, mirrored] of [
    [-1, "Corta agudos", "150 Hz", false],
    [-0.5, "Corta agudos", "1,73 kHz", false],
    [0, "Filtro aberto", "", false],
    [0.5, "Corta graves", "200 Hz", true],
    [1, "Corta graves", "4 kHz", true],
  ]) {
    const writes = new Map()
    applyFilter(eq, position, 0, false, (param, hz) => writes.set(param, hz))
    const result = describeFilter(position)
    assert.equal(result.label, label)
    assert.equal(result.frequency, frequency)
    assert.equal(result.mirrored, mirrored)
    if (position === 0) {
      assert.equal(result.path, "M0 2H48")
    } else {
      assert.notEqual(result.path, "M0 2H48")
      const scale = frequency.endsWith("kHz") ? 1000 : 1
      const displayedHz = parseFloat(frequency.replace(",", ".")) * scale
      assert.ok(Math.abs(displayedHz - writes.get((position > 0 ? eq.hpf : eq.lpf).frequency)) <= scale * 0.005)
    }
  }
  assert.notEqual(describeFilter(-0.5).path, describeFilter(-1).path)
})

test("the transition echo reports its source, interval and release", () => {
  const label = {}, values = new Map()
  const light = {dataset: {}, querySelector: () => label, style: {setProperty: (key, value) => values.set(key, value)}}
  for (const deck of ["a", "b"]) {
    paintTransitionEcho(light, {deck, on: true, delayMs: 675})
    assert.equal(label.textContent, `${deck.toUpperCase()} · 675 ms`)
    assert.equal(light.dataset.on, "true")
    assert.equal(values.get("--echo-interval"), "675ms")
    paintTransitionEcho(light, {deck, on: false})
    assert.equal(label.textContent, "Encerrado")
    assert.equal(light.dataset.on, "false")
  }
})
