import assert from "node:assert/strict"
import test from "node:test"
import {DjConsole} from "../../assets/js/dj/console.js"

function booth() {
  const loads = []
  const hook = Object.assign(Object.create(DjConsole), {
    setId: "baile", lastPlayedId: null, played: new Set(), online: true,
    paintReserve() {},
    pendingLoad: {deck: "b", track: {id: "two"}, autoplay: true, set_id: "baile"},
    applyLoad: load => { loads.push(load.track.id); return true },
  })
  return {hook, loads}
}

test("a load queued over a failed record starts when its deck is free", () => {
  const {hook, loads} = booth()
  hook.retryPendingLoad()
  assert.deepEqual(loads, ["two"])
})

test("a record the DJ put on the floor withdraws the queued load", () => {
  const {hook, loads} = booth()
  hook.onAir("two")
  assert.equal(hook.lastPlayedId, "two")
  assert.deepEqual([...hook.played], ["two"], "a reconnect reports what already played")
  hook.retryPendingLoad()
  assert.deepEqual(loads, [], "it would restart an old song one transition later")
})

// The booth after its server went away. The reserve holds what comes after each record.
function offline({auto = true, next = {}} = {}) {
  const armed = [], loads = []
  const hook = Object.assign(Object.create(DjConsole), {
    setId: "baile", lastPlayedId: "one", played: new Set(["one"]), online: false, hint: null, pendingHint: null,
    engine: {snapshot: () => ({auto, activeDeck: "a"}), setAuto(on) { auto = on }},
    reserve: {after: id => next[id] ?? null, ahead: () => ({records: 0, ms: 0})},
    armHint: hint => armed.push(hint.track.id),
    applyLoad: load => { loads.push(load); return true },
    notice() {}, log() {}, paintReserve() {},
  })
  return {hook, armed, loads, auto: () => auto}
}
const follows = {one: {track: {id: "two"}, transition: {to_ms: 4000}}, two: {track: {id: "three"}, transition: null}}

test("without a server, each record that reaches the floor arms the next one", () => {
  const {hook, armed} = offline({next: follows})
  hook.online = true
  hook.disconnected()
  assert.deepEqual(armed, ["two"], "the connection fell between two hints")
  hook.onAir("two")
  assert.deepEqual(armed, ["two", "three"])
  hook.hint = {track: {id: "three"}}
  hook.armReserve()
  assert.deepEqual(armed, ["two", "three"], "an armed record keeps its deck")
  hook.online = true
  hook.hint = null
  hook.onAir("two")
  assert.deepEqual(armed, ["two", "three"], "with a server, the server decides")
})

test("without a server, a record that ends or fails with nothing armed is followed only by Auto", () => {
  const on = offline({next: follows})
  on.hook.playReserve("one")
  assert.deepEqual(on.loads, [{deck: "b", track: {id: "two"}, autoplay: true, at_ms: 4000, set_id: "baile"}])
  const off = offline({next: follows, auto: false})
  off.hook.playReserve("one")
  assert.deepEqual(off.loads, [])
  off.hook.actAuto()
  assert.equal(off.auto(), true, "the A key still works")
})

test("without a server, PLAY on the armed deck and a cancelled passage arm what follows the record on air", () => {
  const played = offline({next: follows})
  played.hook.hint = {deck: "b", source_track_id: "one", track: {id: "two"}}
  played.hook.onAir("two")
  assert.deepEqual(played.armed, ["three"])
  const cancelled = offline({next: follows})
  cancelled.hook.pendingHint = {source_track_id: "two", track: {id: "three"}}
  cancelled.hook.onAir("one")
  assert.deepEqual(cancelled.armed, ["two"])
  const resumed = offline({next: follows})
  const hint = resumed.hook.hint = {deck: "b", source_track_id: "one", track: {id: "two"}}
  resumed.hook.onAir("one")
  assert.equal(resumed.hook.hint, hint, "the same record resumed keeps its armed deck")
  assert.deepEqual(resumed.armed, [])
})

test("without a server, a record that fails on air is replaced even with Auto off", () => {
  const off = offline({next: follows, auto: false})
  off.hook.playReserve("one", true)
  assert.deepEqual(off.loads.map(({track, autoplay}) => [track.id, autoplay]), [["two", true]])
})

test("a set that ran dry without a server asks for its next record when the server returns", () => {
  const {hook} = offline({next: {}})
  hook.playReserve("one")
  assert.deepEqual(hook.ranDry, {deck: "a", track_id: "one", failed: false})
  hook.onAir("guest")
  assert.equal(hook.ranDry, null, "the DJ put something on")
  const paused = offline({next: {}, auto: false})
  paused.hook.playReserve("one")
  assert.equal(paused.hook.ranDry, undefined, "without Auto the floor waits for the DJ")
})

test("the connection falls while the next record still waits for its deck: the copy here takes its place", () => {
  const {hook, armed} = offline({next: follows})
  let cleared = 0
  const deck = {el: {}, audible: () => false, ready: () => false}
  Object.assign(hook.engine, {decks: {b: deck}, clearHint: () => cleared++})
  hook.online = true
  hook.pendingHint = {source_track_id: "one", track: {id: "two", src: "/audio/two"}}
  hook.disconnected()
  assert.deepEqual(armed, ["two"], "it had not reached the deck yet")

  hook.online = true
  hook.hint = {deck: "b", source_track_id: "one", track: {id: "two", src: "/audio/two"}}
  hook.disconnected()
  assert.deepEqual([armed.length, cleared], [2, 1], "it was still loading")

  hook.online = true
  deck.ready = () => true
  hook.hint = {deck: "b", source_track_id: "one", track: {id: "two", src: "/audio/two"}}
  hook.disconnected()
  assert.equal(armed.length, 2, "a record that is ready stays")
})

test("without a server, a record with no passage starts where its music does", () => {
  const next = {one: {track: {id: "two", opening: {start_ms: 12_000}}, transition: null}}
  const {hook, loads} = offline({next})
  hook.playReserve("one")
  assert.equal(loads[0].at_ms, 12_000)
})

test("the server is asked to go on only when the set should: Auto on, or a record that failed on air", () => {
  for (const [auto, failed, asked] of [[true, false, true], [false, false, false], [false, true, true]]) {
    const {hook} = offline({next: {}, auto: true})
    hook.playReserve("one", failed)
    let sent
    Object.assign(hook, {outputs: {}, storedLoop: () => true, pushEvent: (_name, params) => { sent = params }})
    Object.assign(hook.engine, {sessionDeck: () => null,
      snapshot: () => ({auto, activeDeck: "a", a: {trackId: "one"}, b: {trackId: null}})})
    hook.reconnected()
    assert.equal(Boolean(sent.ended), asked, `auto ${auto}, failed ${failed}`)
    if (asked) assert.equal(sent.paused_deck, null, "a finished record is not a paused one")
  }
})

test("Parar without a server stops the decks and arms nothing", () => {
  const {hook, armed} = offline({next: follows})
  let stopped = 0
  Object.assign(hook.engine, {stopAll: () => stopped++})
  Object.assign(hook, {programScore: {clear() {}}, roomScore: {clear() {}}, hint: {track: {id: "two"}}})
  hook.stopBooth()
  hook.armReserve()
  assert.equal(stopped, 1)
  assert.equal(hook.hint, null)
  assert.deepEqual(armed, [])
})

test("the Próxima card names what the reserve armed, not what the server last wrote", t => {
  const field = next => ({dataset: {next}, textContent: "antiga"})
  const fields = [field("deck"), field("title"), field("title"), field("artist")]
  const kind = {textContent: "ECO"}
  let removed = 0
  const nodes = {"dj-next-card": {querySelectorAll: () => fields}, "dj-next-kind": kind,
    "dj-next-voices-glance": {remove() { removed++ }}}
  const old = Object.getOwnPropertyDescriptor(globalThis, "document")
  Object.defineProperty(globalThis, "document", {configurable: true, value: {getElementById: id => nodes[id] ?? null}})
  t.after(() => old ? Object.defineProperty(globalThis, "document", old) : delete globalThis.document)
  const {hook} = offline()
  hook.nameNext("b", {track: {title: "Xote", artist: null}, transition_label: "CORTE"})
  assert.deepEqual(fields.map(el => el.textContent), ["Próxima · Deck B", "Xote", "Xote", "—"])
  assert.equal(kind.textContent, "CORTE")
  assert.equal(removed, 1)
  delete nodes["dj-next-card"]
  hook.nameNext("a", {track: {title: "Baião"}})
})
