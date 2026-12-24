import test from "node:test"
import assert from "node:assert/strict"
import {announceOnAir, followOnAir, reading} from "../../assets/js/dj/on_air.js"

const id = "01a2a9a0-6b24-7214-8911-659e20393b84"
const snap = extra => ({audibleDeck: "a", breather: null, a: {playing: true, posMs: 12_500}, b: {playing: false, posMs: 0}, ...extra})

test("tells the recording on air and where its needle is", () => {
  assert.deepEqual(reading(snap(), {a: {id, title: "Xote", artist: "Trio", duration_ms: 90_000}, b: null}),
    {track: id, title: "Xote", artist: "Trio", ms: 90_000, at: 12.5})
  assert.equal(reading(snap(), {a: {id: `${id}--${id}`}, b: null}).track, id)
})

test("a rest keeps the record that just ended", () => {
  assert.deepEqual(reading(snap({audibleDeck: null, breather: {fromTrackId: id, remainingMs: 2500}}), {a: {id}, b: null}),
    {track: id, rest: 2.5})
})

test("silence is told as nothing", () => {
  assert.equal(reading(snap({audibleDeck: null}), {a: {id}, b: null}), null)
  assert.equal(reading(snap({a: {playing: false, posMs: 0}}), {a: {id}, b: null}), null)
})

test("another window hears the record, then the silence once", async () => {
  const heard = []
  const stop = followOnAir(message => heard.push(message))
  let deck = {playing: true, posMs: 1_000}
  const close = announceOnAir(() => [snap({audibleDeck: deck.playing ? "a" : null, a: deck}), {a: {id}, b: null}], 5)
  const until = async done => { for (let n = 0; n < 200 && !done(); n++) await new Promise(next => setTimeout(next, 5)) }
  await until(() => heard.length)
  assert.equal(heard[0].track, id)
  deck = {playing: false, posMs: 0}
  await until(() => heard.at(-1) === null)
  const told = heard.length
  await new Promise(next => setTimeout(next, 40))
  assert.equal(heard.length, told)
  close()
  stop()
})
