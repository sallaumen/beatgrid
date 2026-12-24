import assert from "node:assert/strict"
import test from "node:test"
import Player from "../../assets/js/player.js"

const origin = "https://beatgrid.test"

class Media extends EventTarget {
  dataset = {previewOffsetMs: "20000", previewMinMs: "25000"}
  paused = true
  ended = false
  readyState = 0
  duration = NaN
  currentTime = 0
  currentSrc = ""
  src = ""

  load() {
    this.pause()
    this.readyState = 0
    this.duration = NaN
    this.ended = false
    this.currentTime = 0
  }

  metadata(seconds = 90) {
    this.readyState = 1
    this.duration = seconds
    this.currentSrc = new URL(this.src, origin).href
    this.dispatchEvent(new Event("loadedmetadata"))
  }

  play() {
    if (this.paused) {
      this.paused = false
      this.ended = false
      this.dispatchEvent(new Event("play"))
    }
    return Promise.resolve()
  }

  pause() {
    if (!this.paused) {
      this.paused = true
      this.dispatchEvent(new Event("pause"))
    }
  }

  removeAttribute(name) { delete this[name] }
}

function fixture(t, lane = null, nodes = {}) {
  const media = new Media()
  const browser = Object.assign(new EventTarget(), {location: {href: origin}})
  const body = {dataset: {}}
  const document = Object.assign(new EventTarget(), {
    body,
    getElementById: id => id === "player-marker-lane" ? lane : (nodes[id] || null),
    createElement: () => Object.assign(new EventTarget(), {style: {}}),
  })
  const globals = {window: browser, document}
  for (const [key, value] of Object.entries(globals)) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
  const pushes = []
  const listeners = {}
  const hook = Object.assign(Object.create(Player), {
    el: media,
    pushEvent(name, params) { pushes.push([name, params]) },
    handleEvent(name, fn) { listeners[name] = fn },
  })
  hook.mounted()
  const select = (id, params = {}) => {
    media.dispatchEvent(new CustomEvent("beatgrid:play", {
      detail: {id, src: "/audio/" + id, preview: true, ...params},
    }))
  }
  const signal = name => media.dispatchEvent(new Event("beatgrid:" + name))
  return {hook, select, signal, media, browser, document, body, pushes, listeners}
}

test("transport presents the real playback state with consistent icons and pressed semantics", t => {
  const icons = new Set(["hero-play-solid"])
  const attrs = new Map([["aria-pressed", "false"]])
  const {select, signal, media} = fixture(t, null, {
    "player-toggle-icon": {classList: {toggle(name, enabled) {
      if (enabled) icons.add(name)
      else icons.delete(name)
    }}},
    "player-toggle": {setAttribute(name, value) { attrs.set(name, value) }},
  })
  const expectState = playing => {
    assert.equal(icons.has("hero-play-solid"), !playing)
    assert.equal(icons.has("hero-pause-solid"), playing)
    assert.equal(attrs.get("aria-pressed"), String(playing))
  }
  select("one")
  expectState(false)
  media.metadata()
  expectState(true)
  signal("toggle")
  expectState(false)
  signal("toggle")
  expectState(true)
  signal("stop")
  expectState(false)
})

test("closing a preview before metadata arrives never starts the hidden player", t => {
  const {select, signal, media, pushes} = fixture(t)
  select("one", {set_id: "baile"})
  signal("stop")
  media.metadata()
  assert.equal(media.paused, true)
  assert.equal(pushes.some(([name]) => name === "playback_playing"), false)
})

test("closing the player restores keyboard focus to the trigger or the current workspace", t => {
  const close = {}
  const workspace = {focus() { document.activeElement = this }}
  const trigger = {isConnected: true, focus() { document.activeElement = this }}
  const {select, media, document, signal} = fixture(t, null, {
    "player-bar": {contains: node => node === close},
    "workspace-content": workspace,
  })
  const closePlayer = () => media.dispatchEvent(new CustomEvent("beatgrid:stop", {
    detail: {dispatcher: close},
  }))

  select("one", {dispatcher: trigger})
  document.activeElement = close
  closePlayer()
  assert.equal(document.activeElement, trigger)

  select("two", {dispatcher: trigger})
  trigger.isConnected = false
  document.activeElement = close
  closePlayer()
  assert.equal(document.activeElement, workspace)

  select("three", {dispatcher: trigger})
  document.activeElement = close
  signal("stop")
  assert.equal(document.activeElement, close)

  select("four", {dispatcher: trigger})
  const elsewhere = {}
  document.activeElement = elsewhere
  closePlayer()
  assert.equal(document.activeElement, elsewhere)
})

test("finishing a pointer adjustment keeps keyboard control on the player slider", t => {
  const slider = () => Object.assign(new EventTarget(), {
    focus() { document.activeElement = this },
  })
  const seek = slider(), volume = slider()
  const {hook, document, body} = fixture(t, null, {"player-seek": seek, "player-volume": volume})
  const release = (target, button = 0) => target.dispatchEvent(Object.assign(new Event("pointerup"), {button, isPrimary: true}))

  for (const control of [volume, seek]) {
    document.activeElement = body
    release(control)
    assert.equal(document.activeElement, control)
  }
  document.activeElement = seek
  release(volume)
  assert.equal(document.activeElement, seek)
  document.activeElement = body
  release(volume, 2)
  assert.equal(document.activeElement, body)
  hook.destroyed()
  release(volume)
  assert.equal(document.activeElement, body)
})

test("the booth can take over while the sticky preview is still loading", t => {
  const {select, browser, media, signal} = fixture(t)
  select("one")
  browser.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
  media.metadata()
  assert.equal(media.paused, true)
  // The DJ can explicitly resume the preview from its configured offset.
  signal("toggle")
  assert.equal(media.paused, false)
  assert.equal(media.currentTime, 20)
})

test("a media error during loading releases the set and lets the DJ retry at the preview point", t => {
  const {select, signal, media, pushes} = fixture(t)
  t.mock.method(console, "warn", () => {})
  select("one", {set_id: "baile"})
  media.error = {code: 2}
  media.dispatchEvent(new Event("error"))
  assert.equal(pushes.at(-1)[0], "playback_paused")

  // A failed media resource requires a fresh load for a real retry.
  media.metadata()
  assert.equal(media.paused, true)
  signal("toggle")
  assert.equal(media.readyState, 0)
  media.error = null
  media.metadata()
  assert.equal(media.currentTime, 20)
  assert.equal(media.paused, false)
})

test("a rejected play releases quiet mode only for the still-current track", async t => {
  const {select, media, pushes} = fixture(t)
  t.mock.method(console, "warn", () => {})
  const blocked = []
  media.play = () => new Promise((_, reject) => blocked.push(reject))
  select("one", {set_id: "baile"})
  media.metadata()
  select("two", {set_id: "baile"})
  media.metadata()

  blocked[0](new Error("old attempt"))
  await Promise.resolve()
  assert.equal(pushes.some(([name]) => name === "playback_paused"), false)
  blocked[1](new Error("play was blocked"))
  await Promise.resolve()
  assert.equal(pushes.at(-1)[0], "playback_paused")
})

test("teardown cancels pending audio and a remounted player handles each action once", t => {
  const {hook, select, media, pushes, browser} = fixture(t)
  select("old", {set_id: "baile"})
  hook.destroyed?.()
  media.metadata()
  assert.equal(media.paused, true)

  const oldEvents = pushes.length
  const newEvents = []
  const newHook = Object.assign(Object.create(Player), {
    el: media, pushEvent: (...msg) => newEvents.push(msg), handleEvent() {},
  })
  newHook.mounted()
  select("new")
  media.metadata()
  assert.deepEqual(newEvents.map(([name]) => name), ["now_playing", "playback_playing"])
  assert.equal(pushes.length, oldEvents)
  newHook.destroyed()
  const pause = t.mock.method(media, "pause")
  browser.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
  assert.equal(pause.mock.callCount(), 0)
})

function end(media) {
  media.paused = media.ended = true
  media.currentTime = media.duration
  media.dispatchEvent(new Event("ended"))
}

function advanceRequest(pushes) {
  return pushes.findLast(([name]) => name === "track_ended")?.[1]
}

test("a delayed advance cannot replace a fresh preview, a stopped player or the booth", t => {
  const {select, signal, media, browser, listeners, pushes} = fixture(t)
  for (const action of ["preview", "stop", "booth"]) {
    select("one", {set_id: "baile"})
    media.metadata()
    end(media)
    const request = advanceRequest(pushes)
    assert.equal(request.track_id, "one")
    assert.equal(request.set_id, "baile")
    assert.equal(typeof request.play_token, "number")
    if (action === "preview") select("one")
    if (action === "stop") signal("stop")
    if (action === "booth") {
      browser.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
    }
    listeners.play_track({id: "two", src: "/audio/two", set_id: "baile", after_token: request.play_token})
    assert.notEqual(media.src, "/audio/two")
  }
})

test("playing the last track again stays outside the finished set", t => {
  const {select, signal, media, listeners, pushes} = fixture(t)
  select("one", {set_id: "baile"})
  media.metadata()
  end(media)
  const first = advanceRequest(pushes)
  listeners.play_track({id: "two", src: "/audio/two", set_id: "baile", after_token: first.play_token})
  media.metadata()
  assert.deepEqual(pushes.at(-1), ["playback_playing", {track_id: "two", set_id: "baile"}])
  end(media)
  const second = advanceRequest(pushes)
  assert.equal(second.track_id, "two")
  assert.notEqual(first.play_token, second.play_token)
  listeners.player_set_finished({after_token: second.play_token})
  signal("toggle")
  assert.deepEqual(pushes.at(-1), ["playback_playing", {track_id: "two", set_id: null}])
  end(media)
  assert.equal(pushes.filter(([name]) => name === "track_ended").length, 2)
})

test("a pending request still accepts a legacy play_track reply without a token", t => {
  const {select, media, listeners} = fixture(t)
  select("one", {set_id: "baile"})
  media.metadata()
  end(media)
  listeners.play_track({id: "two", src: "/audio/two"})
  media.metadata()
  assert.equal(media.currentSrc, origin + "/audio/two")
  assert.equal(media.paused, false)
})

test("the seek lane keeps only the selected song's markers during rapid track changes", t => {
  const lane = {
    ticks: [],
    set innerHTML(_value) { this.ticks = [] },
    appendChild(button) { this.ticks.push(button) },
  }
  const labels = () => lane.ticks.map(tick => tick.title)
  const {select, media, listeners, pushes} = fixture(t, lane)
  const markers = (id, label) =>
    listeners.player_markers({track_id: id, markers: [{ms: 1000, label}]})
  select("one")
  media.metadata()
  markers("one", "Rabeca")
  assert.deepEqual(labels(), ["Rabeca"])
  select("two", {set_id: "baile"})
  media.metadata()
  assert.deepEqual(labels(), [])
  markers("two", "Refrão")
  markers("one", "Rabeca")
  assert.deepEqual(labels(), ["Refrão"])

  // A set advance may deliver the new markers before the new audio's metadata.
  end(media)
  const request = advanceRequest(pushes)
  listeners.play_track({id: "one", src: "/audio/one", after_token: request.play_token, set_id: "baile"})
  markers("one", "Solo")
  assert.deepEqual(labels(), [])
  media.metadata()
  assert.deepEqual(labels(), ["Solo"])

  // A pre-token server sent the incoming cues first, without a track_id.
  end(media)
  listeners.player_markers({markers: [{ms: 2000, label: "Ponte"}]})
  listeners.play_track({id: "two", src: "/audio/two"})
  media.metadata()
  assert.deepEqual(labels(), ["Ponte"])
})

test("a track control plays its file locally and toggles it in place on later clicks", t => {
  const {select, media, pushes} = fixture(t)
  const click = (id, params = {}) => select(id, {toggle_if_current: true, ...params})
  click("one")
  media.metadata()
  assert.equal(media.currentTime, 20)

  click("two", {preview: false, set_id: "baile"})
  media.metadata()
  assert.equal(media.src, "/audio/two")
  assert.equal(media.currentTime, 0)
  assert.equal(media.paused, false)
  media.currentTime = 38
  click("two")
  assert.equal(media.paused, true)
  click("two")
  assert.equal(media.paused, false)
  assert.equal(media.currentTime, 38)
  assert.deepEqual(pushes.at(-1), ["playback_playing", {track_id: "two", set_id: "baile"}])

  // A cue jump or a different file version explicitly selects the source again.
  select("two", {src: "/audio/two/original", at_ms: 5500})
  media.metadata()
  assert.equal(media.currentTime, 5.5)
  click("two", {preview: false})
  media.metadata()
  assert.equal(media.src, "/audio/two")
  assert.equal(media.currentTime, 0)
  assert.equal(media.paused, false)
})

test("marking a position from a track page only uses that song's local audio", t => {
  const {select, signal, media, pushes} = fixture(t)
  select("one")
  media.metadata()
  media.currentTime = 14
  const mark = id => media.dispatchEvent(new CustomEvent("beatgrid:add-marker", {detail: {track_id: id}}))
  mark("two")
  assert.equal(pushes.some(([name]) => name === "add_marker"), false)
  mark("one")
  signal("add-marker")
  const markers = pushes.filter(([name]) => name === "add_marker")
  assert.deepEqual(markers, Array(2).fill(["add_marker", {track_id: "one", ms: 14000}]))
  media.dispatchEvent(new CustomEvent("beatgrid:add-marker", {detail: {track_id: "one", type: "outro"}}))
  assert.deepEqual(pushes.at(-1), ["add_marker", {track_id: "one", ms: 14000, type: "outro"}])
})

test("the track marker control follows the local selection across loading, playing, pauses and page patches", t => {
  const control = id => ({
    dataset: {trackId: id},
    disabled: true,
    title: "",
    setAttribute(name, value) { this[name] = value },
    removeAttribute(name) { delete this[name] },
  })
  const nodes = {
    "track-add-marker": control("one"),
    "track-add-marker-help": {hidden: false},
  }
  const {select, signal, media, document, pushes} = fixture(t, null, nodes)
  const button = nodes["track-add-marker"], help = nodes["track-add-marker-help"]
  assert.equal(button.disabled, true)

  select("one", {preview: false})
  assert.equal(button.disabled, true)
  media.metadata()
  assert.equal(button.disabled, true) // no valid position yet

  media.currentTime = 14
  media.dispatchEvent(new Event("timeupdate"))
  assert.equal(button.disabled, false)
  assert.equal(help.hidden, true)
  signal("toggle") // The DJ can mark a paused but still selected position.
  assert.equal(media.paused, true)
  assert.equal(button.disabled, false)

  // A LiveView patch may briefly reapply the server-rendered disabled state.
  button.disabled = true
  help.hidden = false
  const beforePatch = pushes.length
  document.dispatchEvent(new Event("phx:update"))
  assert.equal(button.disabled, false)
  assert.equal(help.hidden, true)
  assert.equal(pushes.length, beforePatch) // UI sync never claims global playback.

  // The sticky player survives a navigation to a different track page.
  nodes["track-add-marker"] = control("two")
  document.dispatchEvent(new Event("phx:update"))
  const nextButton = nodes["track-add-marker"]
  assert.equal(nextButton.disabled, true)
  assert.equal(help.hidden, false)
  assert.equal(nextButton["aria-describedby"], "track-add-marker-help")

  select("two")
  assert.equal(nextButton.disabled, true)
  media.metadata() // preview loads and seeks to 20s
  assert.equal(nextButton.disabled, false)
  media.currentTime = 0
  media.dispatchEvent(new Event("timeupdate"))
  assert.equal(nextButton.disabled, true)
  media.currentTime = 10
  media.dispatchEvent(new Event("timeupdate"))
  assert.equal(nextButton.disabled, false)
  signal("stop")
  assert.equal(nextButton.disabled, true)
})


test("the set player applies each absolute opening once, including zero", t => {
  const {select, media, listeners, pushes} = fixture(t)
  select("one", {set_id: "baile"})
  media.metadata()
  for (const [id, at_ms] of [["two", 4200], ["three", 0]]) {
    end(media)
    const {play_token} = advanceRequest(pushes)
    listeners.play_track({id, src: "/audio/" + id, set_id: "baile", after_token: play_token, at_ms})
    media.metadata()
    assert.equal(media.currentTime, at_ms / 1000)
    assert.equal(media.paused, false)
  }
})

test("a reconnect tells the new server process what is still playing", t => {
  const {hook, select, media, pushes} = fixture(t)
  select("one", {set_id: "baile"})
  media.metadata()
  if (media.paused) media.play()
  pushes.length = 0
  hook.reconnected()
  assert.deepEqual(pushes, [
    ["now_playing", {id: "one", set_id: "baile"}],
    ["playback_playing", {track_id: "one", set_id: "baile"}],
  ])
  assert.equal(media.paused, false)
})

test("a record that ended while the server was away still asks for the next one", t => {
  const {hook, select, media, pushes} = fixture(t)
  select("one", {set_id: "baile"})
  media.metadata()
  if (media.paused) media.play()
  media.ended = true
  media.pause()
  media.dispatchEvent(new Event("ended"))
  pushes.length = 0
  hook.reconnected()
  assert.equal(pushes.at(-1)[0], "track_ended")
  assert.equal(pushes.at(-1)[1].track_id, "one")
})

test("a reconnect with nothing selected stays quiet", t => {
  const {hook, pushes} = fixture(t)
  hook.reconnected()
  assert.deepEqual(pushes, [])
})
