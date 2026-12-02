import assert from "node:assert/strict"
import test from "node:test"
import {CRITERIA, createPlacar, effectLance, passageLance, saldoLine} from "../../assets/js/dj/placar.js"

const metric = (id, state, value, finding = id) => ({id, state, value, finding})
const steady = [metric("pulse", "good", "ok"), metric("level", "good", "Variação de 1 dB"), metric("headroom", "good", "ok")]
const names = {name: "Xfade", from: "Asa Branca", to: "Sabiá"}

test("a clean transition scores two, a good one one, a poor one loses a point", () => {
  assert.deepEqual(passageLance({score: 90, metrics: steady, summary: "Pulso e nível semelhantes"}, names),
    {source: "Troca", points: 2, reason: "Xfade: Pulso e nível semelhantes", where: "Asa Branca → Sabiá"})
  assert.equal(passageLance({score: 75, metrics: steady, summary: "x"}, names).points, 1)
  assert.equal(passageLance({score: 60, metrics: steady, summary: "x"}, names), null, "an ordinary change is no lance")
  assert.equal(passageLance({score: 40, metrics: steady, summary: "x"}, names).points, -1)
  assert.equal(passageLance({score: null, metrics: steady, summary: "x"}, names), null, "unmeasured: nothing to say")
})

test("silence and volume are what the floor feels, so they come before the score", () => {
  const silent = [metric("pulse", "good", "ok"), metric("level", "poor", "Entrada em silêncio", "silent_entry"), metric("headroom", "good", "ok")]
  assert.deepEqual(passageLance({score: 95, metrics: silent, summary: "x"}, names),
    {source: "Silêncio", points: CRITERIA.silencio.points, reason: "Entrada em silêncio", where: "Asa Branca → Sabiá"})
  const peak = [metric("pulse", "good", "ok"), metric("level", "good", "ok"), metric("headroom", "poor", "Pico acima da margem")]
  assert.deepEqual(passageLance({score: 65, metrics: peak, summary: "x"}, names).source, "Volume")
  const drift = [metric("pulse", "poor", "Andamentos diferentes antes e depois", "tempo"), metric("level", "good", "ok"), metric("headroom", "good", "ok")]
  assert.deepEqual(passageLance({score: 60, metrics: drift, summary: "x"}, names),
    {source: "Troca", points: -2, reason: "Xfade: andamentos diferentes antes e depois", where: "Asa Branca → Sabiá"})
})

test("an effect counts once, when it sounds on the end of a sung line", () => {
  const sounded = {kind: "salao", state: "on", anchor: "voz", label: "luz no salão", origin: "auto"}
  assert.deepEqual(effectLance(sounded, {title: "Sabiá", positionMs: 151_000}),
    {source: "Efeito", points: 1, reason: "Salão (Auto) no fim da linha “luz no salão”", where: "Sabiá 2:31"})
  assert.equal(effectLance({...sounded, state: "armed"}, {title: "Sabiá", positionMs: 0}), null)
  assert.equal(effectLance({...sounded, anchor: "batida"}, {title: "Sabiá", positionMs: 0}), null, "a throw on the beat is not a line")
})

test("the placar adds up saldo, per minute and good/bad, and survives a reload", () => {
  const store = new Map()
  const storage = {getItem: k => store.get(k) ?? null, setItem: (k, v) => store.set(k, v)}
  let clock = 0
  const placar = createPlacar({storage, now: () => clock})
  placar.start()
  clock = 60_000
  placar.add({source: "Troca", points: 2, reason: "a", where: "x"})
  clock = 120_000
  placar.add({source: "Silêncio", points: -3, reason: "b", where: "y"})
  placar.add(null)
  clock = 240_000
  assert.deepEqual(placar.summary(), {saldo: -1, good: 1, bad: 1, minutes: 4, perMinute: -0.25, startedAt: 0})
  const again = createPlacar({storage, now: () => clock})
  assert.equal(again.lances().length, 2, "a reload mid-set keeps the lances")
  again.clear()
  assert.deepEqual(again.summary().saldo, 0)
})

test("the saldo line steps at each lance across the session", () => {
  const lances = [{at: 25, points: 2}, {at: 75, points: -1}]
  assert.deepEqual(saldoLine(lances, 0, 100).map(p => [p.x, p.y]),
    [[0, 0], [0.25, 0], [0.25, 2], [0.75, 2], [0.75, 1], [1, 1]])
})
