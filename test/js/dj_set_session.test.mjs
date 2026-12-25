import assert from "node:assert/strict"
import test from "node:test"
import {createSetSession} from "../../assets/js/dj/set_session.js"

const hint = (from, to, more = {}) => ({source_track_id: from, planned_track_id: to, set_id: "baile",
  transition: {type: "echo", from_ms: 170_000, to_ms: 5_000}, track: {id: to}, ...more})
const load = (deck, id) => ({deck, track: {id}, autoplay: true, set_id: "baile"})
const byHand = (deck, id) => ({deck, track: {id}})
// What the engine reports: the record on each deck, and the deck the transport belongs to.
const desk = (a, b, activeDeck = "a", auto = true) => ({auto, activeDeck, a: {trackId: a}, b: {trackId: b}, breather: null})

// "one" is on the floor of the set, on deck A.
function playing() {
  const session = createSetSession("baile")
  session.tookFloor("one", true)
  return session
}

test("a record on the floor is remembered, and answers the load that waited to fill the silence", () => {
  const session = playing()
  session.loadWaits(load("b", "two"))
  session.ranDry("a", "one", false)
  session.tookFloor("guest", true)
  assert.equal(session.lastPlayedId, "guest")
  assert.equal(session.pendingLoad, null, "it would restart an old song one transition later")
  const {played, ended} = session.report(desk("guest", null), "a")
  assert.deepEqual([played, ended], [["one", "guest"], null])
})

test("with a server, only the server drops a hint when a record takes the floor", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  session.tookFloor("guest", true)
  assert.equal(session.hint.track.id, "two")
})

test("without a server, a hint survives only behind the record it follows", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  session.hintWaits(hint("one", "three"))
  session.tookFloor("one", false)
  assert.deepEqual([session.hint.track.id, session.pendingHint.track.id], ["two", "three"], "the same record resumed")
  session.tookFloor("two", false)
  assert.deepEqual([session.hint, session.pendingHint], [null, null])
})

test("PLAY on the armed deck: next is the record named after it, though it waits for a deck", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  assert.equal(session.next.track.id, "two")
  session.tookFloor("two", true)
  session.hintWaits(hint("two", "three"))
  assert.equal(session.next.track.id, "three", "the record on air is not its own next one")
})

test("a hint waits for its deck until it is armed or dropped", () => {
  const session = playing(), next = hint("one", "two")
  session.hintWaits(next)
  assert.deepEqual([session.hint, session.pendingHint], [null, next])
  session.hintDropped(hint("zero", "one"))
  assert.equal(session.pendingHint, next, "another hint was dropped, not this one")
  session.hintArmed(next, "b")
  assert.deepEqual([session.hint, session.pendingHint], [{...next, deck: "b"}, null])
  session.hintWaits(next)
  session.hintDropped(next)
  assert.equal(session.pendingHint, null)
})

test("a passage uses up the armed hint, and a cleared queue also drops the one that waits", () => {
  const session = playing(), later = hint("two", "three")
  session.hintArmed(hint("one", "two"), "b")
  session.hintWaits(later)
  session.hintGone()
  assert.deepEqual([session.hint, session.pendingHint], [null, later])
  session.hintArmed(hint("one", "two"), "b")
  session.hintWaits(later)
  session.clearHints()
  assert.deepEqual([session.hint, session.pendingHint], [null, null])
})

test("the end of the set leaves nothing armed and nothing to resume", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  session.ended()
  assert.deepEqual([session.hint, session.lastPlayedId], [null, null])
  assert.deepEqual(session.report(desk("one", "two"), null).played, ["one"])
})

test("Parar forgets everything that was coming, and keeps the set and what it played", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  session.hintWaits(hint("one", "three"))
  session.loadWaits(load("b", "two"))
  session.ranDry("a", "one", false)
  session.stopped()
  assert.deepEqual([session.lastPlayedId, session.hint, session.pendingHint, session.pendingLoad], [null, null, null, null])
  assert.deepEqual(session.report(desk("one", "two", null), null), {
    paused_deck: null, playing_track_id: null, manual_hint: null, has_hint: false, armed: null,
    set_id: "baile", played: ["one"], ended: null,
  })
})

test("another set starts with nothing played and withdraws the other set's load", () => {
  const session = playing(), waiting = load("b", "two")
  session.loadWaits(waiting)
  session.choose("baile")
  assert.equal(session.pendingLoad, waiting, "the same set again changes nothing")
  assert.deepEqual(session.report(desk("one", null), "a").played, ["one"])
  session.choose("casamento")
  assert.deepEqual([session.setId, session.pendingLoad], ["casamento", null])
  assert.deepEqual(session.report(desk("one", null), "a").played, [])
})

test("a deck that got a record or lost its own has no load waiting for it", () => {
  for (const touch of [
    session => session.loaded(load("b", "two"), desk("one", null), "a"),
    session => session.loaded(byHand("b", "guest"), desk("one", null), "a"),
    session => session.ejected("b", desk("one", null), "a"),
  ]) {
    const session = playing(), other = load("a", "three")
    session.loadWaits(load("b", "two"))
    touch(session)
    assert.equal(session.pendingLoad, null)
    session.loadWaits(other)
    touch(session)
    assert.equal(session.pendingLoad, other, "it waits for the other deck")
  }
})

test("a silent record can be resumed until its own deck gets another one or is ejected", () => {
  const after = event => {
    const session = playing()
    event(session)
    return session.lastPlayedId
  }
  assert.equal(after(s => s.loaded(byHand("a", "guest"), desk("guest", null), null)), null)
  assert.equal(after(s => s.ejected("a", desk(null, null), null)), null)
  assert.equal(after(s => s.loaded(byHand("a", "one"), desk("one", null), null)), "one", "the same record again")
  assert.equal(after(s => s.loaded(byHand("b", "guest"), desk("one", "guest"), null)), "one", "the other deck")
  assert.equal(after(s => s.ejected("b", desk("one", null), null)), "one", "the other deck")
  assert.equal(after(s => s.loaded(byHand("a", "guest"), desk("guest", null), "a")), "one", "a pause between records owns the floor")
  assert.equal(after(s => s.loaded(load("a", "two"), desk("two", null), null)), "one", "a load that plays answers when it starts")
})

test("a record the DJ puts over the armed one becomes the next, without the other record's entry", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  assert.deepEqual(session.loaded(byHand("b", "guest"), desk("one", "guest"), "a"), {id: "two", waited: false})
  assert.deepEqual(session.hint, {...hint("one", "two"), deck: "b", track: {id: "guest"},
    transition: {type: "echo", from_ms: 170_000, to_ms: null}})
})

test("a record the DJ puts on the deck a hint waits for takes that hint", () => {
  const session = playing()
  session.hintArmed(hint("zero", "one"), "a")
  session.hintWaits(hint("one", "two", {transition: null}))
  assert.deepEqual(session.loaded(byHand("b", "guest"), desk("one", "guest"), "a"), {id: "two", waited: true})
  assert.deepEqual(session.hint, {...hint("one", "two"), deck: "b", track: {id: "guest"}, transition: null})
  assert.equal(session.pendingHint, null)
})

test("a load that is not over the next record leaves the hints alone", () => {
  const session = playing(), waiting = hint("one", "three")
  assert.equal(session.loaded(byHand("b", "guest"), desk("one", "guest"), "a"), null, "nothing was armed")
  session.hintArmed(hint("one", "two"), "b")
  assert.equal(session.loaded(load("b", "guest"), desk("one", "guest"), "a"), null, "the server knows its own load")
  session.hintWaits(waiting)
  assert.equal(session.loaded(byHand("a", "guest"), desk("guest", "two"), null), null, "the source deck")
  assert.deepEqual([session.hint.track.id, session.pendingHint], ["two", waiting])
})

test("a late measurement finds the record in every place it waits", () => {
  const session = createSetSession("baile")
  assert.deepEqual(session.upcoming(), [])
  const waitingLoad = load("b", "two"), waitingHint = hint("one", "two"), armed = hint("zero", "two")
  session.loadWaits(waitingLoad)
  assert.deepEqual(session.upcoming(), [waitingLoad.track])
  session.hintArmed(armed, "b")
  session.hintWaits(waitingHint)
  for (const track of session.upcoming()) track.markers = ["refrão"]
  for (const {track} of [waitingLoad, waitingHint, armed]) assert.deepEqual(track.markers, ["refrão"])
})

test("a reconnect reports the record on the floor, or the one that owns a pause between two", () => {
  const session = playing()
  const onAir = session.report(desk("one", null), "a")
  assert.deepEqual([onAir.playing_track_id, onAir.paused_deck], ["one", null])
  const resting = {...desk("guest", "two"), breather: {fromTrackId: "one"}}
  assert.equal(session.report(resting, "a").playing_track_id, "one", "its deck may already hold another record")
})

test("a reconnect reports a pause only while the last record is still on its deck", () => {
  const session = playing()
  const paused = session.report(desk("one", null), null)
  assert.deepEqual([paused.paused_deck, paused.playing_track_id], ["a", null])
  assert.equal(session.report(desk("guest", null), null).paused_deck, null)
  session.ended()
  assert.equal(session.report(desk("one", null), null).paused_deck, null, "the set ended, nobody paused it")
  assert.equal(createSetSession("").report(desk(null, null, null), null).set_id, null)
})

test("a reconnect names the passage the browser holds, armed or waiting", () => {
  const session = playing()
  const held = () => {
    const {has_hint, armed} = session.report(desk("one", "two"), "a")
    return [has_hint, armed]
  }
  assert.deepEqual(held(), [false, null])
  session.hintWaits(hint("one", "two"))
  assert.deepEqual(held(), [true, {source_track_id: "one", planned_track_id: "two"}], "a hint waiting for its deck counts")
  session.hintArmed(hint("one", "three"), "b")
  session.hintWaits(hint("one", "two"))
  assert.equal(held()[1].planned_track_id, "three", "the armed one speaks first")
})

test("a reconnect reports the DJ's own choice while it is still on the armed deck", () => {
  const session = playing()
  session.hintArmed(hint("one", "two"), "b")
  assert.equal(session.report(desk("one", "two"), "a").manual_hint, null, "the server planned this one")
  session.loaded(byHand("b", "guest"), desk("one", "guest"), "a")
  const choice = {deck: "b", track_id: "guest", planned_track_id: "two", source_track_id: "one", set_id: "baile"}
  assert.deepEqual(session.report(desk("one", "guest"), "a").manual_hint, choice)
  assert.deepEqual(session.report(desk("one", "guest"), null).manual_hint, choice, "paused, the choice stands")
  assert.equal(session.report(desk("one", "other"), "a").manual_hint, null)
  assert.equal(session.report(desk("other", "guest"), null).manual_hint, null, "nothing on the floor and nothing to resume")
})

test("a set that ran dry asks for its next record once", () => {
  const session = playing()
  session.ranDry("a", "one", false)
  const dry = {deck: "a", track_id: "one", failed: false}
  const asked = () => session.report(desk("one", null), null).ended
  assert.deepEqual([asked(), asked()], [dry, dry], "the report changes nothing")
  assert.equal(session.report(desk("one", null), null).paused_deck, null, "a finished record is not a paused one")
  session.reported()
  assert.equal(asked(), null)
})

test("a set that ran dry goes on only with Auto, unless its record failed on air", () => {
  for (const [auto, failed, asked] of [[true, false, true], [false, false, false], [false, true, true]]) {
    const session = playing()
    session.ranDry("a", "one", failed)
    assert.equal(Boolean(session.report(desk("one", null, "a", auto), null).ended), asked, `auto ${auto}, failed ${failed}`)
  }
})

test("night history records the first start of each occurrence and clears with the set", () => {
  const session = createSetSession("baile")
  session.tookFloor("take-a", true, 1000)
  session.tookFloor("take-a", true, 1300)
  session.tookFloor("take-b", false, 3000)
  session.choose("baile")
  assert.deepEqual([...session.played], ["take-a","take-b"])
  assert.deepEqual([...session.starts], [["take-a",1000],["take-b",3000]])
  session.choose("after")
  assert.equal(session.starts.size, 0)
  assert.equal(session.played.size, 0)
})
