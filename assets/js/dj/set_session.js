// What this browser holds of the set: which one is open, what played, what comes next and what
// still waits for a deck. It knows no page and no engine: the hook says what happened.
//
// A hint is the next record, armed to follow another. A load plays as soon as its deck is free.
// `snap` and `onAir` are the engine's snapshot and session deck, null when the floor is silent.
export function createSetSession(id) {
  const played = new Set(), starts = new Map()
  let setId = id || null
  let lastPlayedId = null // an ending clears it, so a silent record that is still here was paused
  let hint = null, pendingHint = null // armed on its deck, or waiting for one
  let pendingLoad = null
  let dry

  return {
    get played() { return played },
    get starts() { return starts },
    get setId() { return setId },
    get lastPlayedId() { return lastPlayedId },
    get hint() { return hint },
    get pendingHint() { return pendingHint },
    // What plays after the record on air. One that waits for its deck was said last.
    get next() { return pendingHint || hint },
    get pendingLoad() { return pendingLoad },

    choose(id) {
      if (id !== setId) { played.clear(); starts.clear() }
      setId = id
      if (pendingLoad?.set_id !== id) pendingLoad = null
    },

    // A record that takes the floor answers whatever load was waiting to fill the silence.
    tookFloor(trackId, online, now = Date.now()) {
      if (!played.has(trackId)) starts.set(trackId, now)
      lastPlayedId = trackId
      played.add(trackId)
      pendingLoad = dry = null
      if (online) return
      // Nobody else drops a hint that follows another record: PLAY on the armed deck, or X.
      if (hint?.source_track_id !== trackId) hint = null
      if (pendingHint?.source_track_id !== trackId) pendingHint = null
    },
    ended() { hint = lastPlayedId = null },
    // The floor went silent with no server to say what comes next. It is asked when it returns.
    ranDry(deck, trackId, failed) {
      dry = {deck, track_id: trackId, failed}
      lastPlayedId = null
    },
    stopped() { lastPlayedId = hint = pendingHint = pendingLoad = dry = null },

    hintArmed(next, deck) {
      pendingHint = null
      hint = {...next, deck}
    },
    hintWaits(next) { pendingHint = next },
    hintDropped(next) { if (pendingHint === next) pendingHint = null },
    // The passage used the armed record, or its file broke. One that waits still counts.
    hintGone() { hint = null },
    clearHints() { hint = pendingHint = null },

    loadDropped(load) { if (pendingLoad === load) pendingLoad = null },
    loadWaits(load) { pendingLoad = load },
    // A record the DJ puts over the next one takes its place. Returns the one that left, if any.
    loaded({deck, track, autoplay}, {activeDeck}, onAir) {
      if (pendingLoad?.deck === deck) pendingLoad = null
      if (autoplay) return null
      if (activeDeck === deck && !onAir && track.id !== lastPlayedId) lastPlayedId = null
      const idle = activeDeck === "a" ? "b" : "a"
      const {next} = this, waited = !!pendingHint
      if (!next || deck !== idle || (!waited && next.deck !== deck)) return null
      // The entry was planned for the other record.
      hint = {...next, deck, track, transition: next.transition && {...next.transition, to_ms: null}}
      pendingHint = null
      return {id: next.track.id, waited}
    },
    ejected(deck, {activeDeck}, onAir) {
      if (activeDeck === deck && !onAir) lastPlayedId = null
      if (pendingLoad?.deck === deck) pendingLoad = null
    },

    // Every record still to come, so a late measurement reaches each copy.
    upcoming() {
      return [pendingLoad, pendingHint, hint].flatMap(request => request ? [request.track] : [])
    },

    // What a server that comes back needs to take the set up again.
    report(snap, onAir) {
      const paused = !onAir && lastPlayedId && snap[snap.activeDeck]?.trackId === lastPlayedId ? snap.activeDeck : null
      const byHand = (onAir || paused) && hint?.planned_track_id &&
        hint.track.id !== hint.planned_track_id && snap[hint.deck]?.trackId === hint.track.id
      const held = hint || pendingHint
      return {
        paused_deck: paused,
        playing_track_id: snap.breather?.fromTrackId ?? (onAir ? snap[onAir].trackId : null),
        manual_hint: byHand
          ? {deck: hint.deck, track_id: hint.track.id, planned_track_id: hint.planned_track_id,
             source_track_id: hint.source_track_id, set_id: hint.set_id}
          : null,
        has_hint: !!held,
        armed: held ? {source_track_id: held.source_track_id, planned_track_id: held.planned_track_id} : null,
        set_id: setId,
        played: [...played],
        // As with a server: Auto goes on after an ending, and a failure on air is always covered.
        ended: snap.auto || dry?.failed ? dry : null,
      }
    },
    reported() { dry = null },
  }
}
