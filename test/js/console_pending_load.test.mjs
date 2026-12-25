import assert from "node:assert/strict"
import test from "node:test"
import {engineRig} from "./support/sim_rig.mjs"
import {DjConsole} from "../../assets/js/dj/console.js"
import {createSetSession} from "../../assets/js/dj/set_session.js"

function booth() {
  const loads = [], session = createSetSession("baile")
  const hook = Object.assign(Object.create(DjConsole), {
    session, online: true,
    paintReserve() {},
    applyLoad: load => { loads.push(load.track.id); return true },
  })
  session.loadWaits({deck: "b", track: {id: "two"}, autoplay: true, set_id: "baile"})
  return {hook, loads}
}

test("a load queued over a failed record starts when its deck is free", () => {
  const {hook, loads} = booth()
  hook.retryPendingLoad()
  assert.deepEqual(loads, ["two"])
})

test("a late answer to an AUTO ending cannot start over a newer choice", () => {
  for (const change of ["auto off", "stop", "play and pause", "change record"]) {
    const snap = {activeDeck: "a", a: {trackId: "one"}, auto: true}
    const session = createSetSession("baile")
    const engine = {snapshot: () => snap, loadDeck: () => assert.fail(change)}
    const hook = Object.assign(Object.create(DjConsole), {session, engine})
    session.tookFloor("one", true)
    session.ended()
    const reply = {deck: "b", autoplay: true, after_end: "one", track: {id: "two"}}
    session.loadWaits(reply)
    if (change === "auto off") snap.auto = false
    if (change === "stop") snap.activeDeck = null
    if (change === "play and pause") session.tookFloor("one", true)
    if (change === "change record") snap.a.trackId = "three"
    assert.ok(hook.applyLoad(reply))
    assert.equal(session.pendingLoad, null)
  }
})

test("a record the DJ put on the floor withdraws the queued load", () => {
  const {hook, loads} = booth()
  hook.onAir("two")
  assert.equal(hook.session.lastPlayedId, "two")
  hook.retryPendingLoad()
  assert.deepEqual(loads, [], "it would restart an old song one transition later")
})

// The booth after its server went away. The reserve holds what comes after each record.
function offline({auto = true, next = {}} = {}) {
  const armed = [], loads = [], session = createSetSession("baile")
  session.tookFloor("one", false)
  const hook = Object.assign(Object.create(DjConsole), {
    session, online: false,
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
  hook.session.hintArmed({track: {id: "three"}}, "a")
  hook.armReserve()
  assert.deepEqual(armed, ["two", "three"], "an armed record keeps its deck")
  hook.online = true
  hook.session.hintGone()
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
  played.hook.session.hintArmed({source_track_id: "one", track: {id: "two"}}, "b")
  played.hook.onAir("two")
  assert.deepEqual(played.armed, ["three"])
  const cancelled = offline({next: follows})
  cancelled.hook.session.hintWaits({source_track_id: "two", track: {id: "three"}})
  cancelled.hook.onAir("one")
  assert.deepEqual(cancelled.armed, ["two"])
  const resumed = offline({next: follows})
  resumed.hook.session.hintArmed({source_track_id: "one", track: {id: "two"}}, "b")
  resumed.hook.onAir("one")
  assert.equal(resumed.hook.session.hint.track.id, "two", "the same record resumed keeps its armed deck")
  assert.deepEqual(resumed.armed, [])
})

test("without a server, a record that fails on air is replaced even with Auto off", () => {
  const off = offline({next: follows, auto: false})
  off.hook.playReserve("one", true)
  assert.deepEqual(off.loads.map(({track, autoplay}) => [track.id, autoplay]), [["two", true]])
})

test("a set that ran dry without a server asks for its next record when the server returns", () => {
  const {hook} = offline({next: {}})
  const ended = hook => hook.session.report({auto: true, activeDeck: "a", a: {trackId: "one"}, b: {trackId: null}}, null).ended
  hook.playReserve("one")
  assert.deepEqual(ended(hook), {deck: "a", track_id: "one", failed: false})
  hook.onAir("guest")
  assert.equal(ended(hook), null, "the DJ put something on")
  const paused = offline({next: {}, auto: false})
  paused.hook.playReserve("one")
  assert.equal(ended(paused.hook), null, "without Auto the floor waits for the DJ")
})

test("the connection falls while the next record still waits for its deck: the copy here takes its place", () => {
  const {hook, armed} = offline({next: follows})
  let cleared = 0
  const deck = {el: {}, audible: () => false, ready: () => false}
  Object.assign(hook.engine, {decks: {b: deck}, clearHint: () => cleared++})
  hook.online = true
  hook.session.hintWaits({source_track_id: "one", track: {id: "two", src: "/audio/two"}})
  hook.disconnected()
  assert.deepEqual(armed, ["two"], "it had not reached the deck yet")

  hook.online = true
  hook.session.hintArmed({source_track_id: "one", track: {id: "two", src: "/audio/two"}}, "b")
  hook.disconnected()
  assert.deepEqual([armed.length, cleared], [2, 1], "it was still loading")

  hook.online = true
  deck.ready = () => true
  hook.session.hintArmed({source_track_id: "one", track: {id: "two", src: "/audio/two"}}, "b")
  hook.disconnected()
  assert.equal(armed.length, 2, "a record that is ready stays")
})

test("the connection falls with nothing kept here: a record that waits for a deck stops asking for it", () => {
  const {hook} = offline({next: {}})
  let cleared = 0
  Object.assign(hook.engine, {decks: {}, clearHint: () => cleared++})
  hook.online = true
  hook.session.hintWaits({source_track_id: "one", track: {id: "two", src: "/audio/two"}})
  hook.disconnected()
  assert.equal(hook.session.pendingHint, null, "nobody can send that file now")
  assert.equal(cleared, 1)

  hook.online = true
  hook.session.hintArmed({source_track_id: "one", track: {id: "two", src: "/audio/two"}}, "b")
  hook.disconnected()
  assert.ok(hook.session.hint, "one that reached its deck stays")
  assert.equal(cleared, 1)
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
  Object.assign(hook, {programScore: {clear() {}}, roomScore: {clear() {}}})
  hook.session.hintArmed({track: {id: "two"}}, "b")
  hook.stopBooth()
  hook.armReserve()
  assert.equal(stopped, 1)
  assert.equal(hook.session.hint, null)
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

test("the A key without a server both logs and announces the new AUTO setting", () => {
  const {hook, auto} = offline()
  const history = [], notices = []
  Object.assign(hook, {notice: DjConsole.notice, log: msg => history.push(msg), toast: msg => notices.push(msg)})
  hook.actAuto()
  assert.equal(auto(), false)
  assert.deepEqual(history, ["AUTO desligado"])
  assert.deepEqual(notices, history)
})

test("the server learns AUTO is off before the natural rest releases the record", async t => {
  const sent = [], {hook} = booth()
  const {engine, run, track, a} = await engineRig(t, {
    trackEnded: e => hook.pushEvent("track_ended", {track_id: e.trackId}),
  })
  Object.assign(hook, {engine, log() {}, toast() {}, pushEvent: (...message) => sent.push(message)})
  engine.setAuto(true)
  engine.loadDeck("a", track("one"), {autoplay: true})
  await Promise.resolve()
  engine.armHint({track: track("two"), transition: {type: "cut", finish_at_end: true, ending_gap_ms: 500}})
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(200)
  assert.equal(engine.snapshot().breather.fromTrackId, "one")
  hook.actAuto()
  assert.deepEqual(sent, [["set_auto", {on: false}], ["track_ended", {track_id: "one"}]])
  assert.equal(engine.snapshot().auto, false)
})

test("repeat remembers each click for this page when the browser refuses storage", () => {
  const sent = [], history = [], {hook} = booth()
  const refused = () => { throw new Error("storage disabled") }
  Object.assign(hook, {loopStorage: {getItem: refused, setItem: refused},
    log: msg => history.push(msg), pushEvent: (...message) => sent.push(message)})
  hook.actLoop()
  assert.equal(hook.storedLoop(), false)
  hook.online = false
  hook.actLoop()
  assert.equal(hook.storedLoop(), false)
  hook.online = true
  hook.actLoop()
  assert.equal(hook.storedLoop(), true)
  assert.deepEqual(sent, [["set_loop", {on: false}], ["set_loop", {on: true}]])
  assert.deepEqual(history, ["repetir set desligado", "repetir set ligado"])
})

test("the first repeat click inverts the value this page reported, even if another tab wrote since", () => {
  const {hook} = booth(), sent = []
  let saved = "on"
  Object.assign(hook, {
    loopStorage: {getItem: () => saved, setItem: (_, value) => { saved = value }},
    log() {}, pushEvent: (...event) => sent.push(event),
  })
  assert.equal(hook.storedLoop(), true)
  saved = "off"
  hook.actLoop()
  assert.deepEqual(sent, [["set_loop", {on: false}]])
  assert.equal(saved, "off")
})
