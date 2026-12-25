import assert from "node:assert/strict"
import test from "node:test"
import WhatsNew from "../../assets/js/whats_new.js"

function library(t, check = async () => ({quiet: true})) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const visited = new Map()
  const win = Object.assign(new EventTarget(), {
    location: {pathname: "/", search: "", hash: ""},
    matchMedia: () => ({matches: true}),
    localStorage: {getItem: key => visited.get(key), setItem: (key, value) => visited.set(key, value)},
  })
  const media = []
  const doc = Object.assign(new EventTarget(), {
    body: {dataset: {}}, hidden: false, hasFocus: () => true,
    getElementById: id => media.find(node => node.id === id),
    querySelector: selector => selector.includes("[data-row]") ? {} : null,
    querySelectorAll: () => media,
  })
  doc.activeElement = doc.body
  for (const [name, value] of Object.entries({window: win, document: doc})) {
    const old = Object.getOwnPropertyDescriptor(globalThis, name)
    Object.defineProperty(globalThis, name, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, name, old) : delete globalThis[name])
  }
  const signals = {}
  const el = {hidden: true, contains: () => false}
  const hook = {...WhatsNew, el, pushEvent: check, handleEvent: (key, fn) => { signals[key] = fn }}
  hook.mounted()
  t.after(() => hook.destroyed())
  const idle = async () => {
    t.mock.timers.tick(5_000)
    await new Promise(resolve => setImmediate(resolve))
  }
  return {win, doc, el, hook, signals, media, visited, idle}
}

test("a quiet, populated library offers the edition once without taking focus", async t => {
  const {doc, win, el, hook, idle, visited} = library(t)
  await idle()
  assert.equal(el.hidden, false)
  assert.equal(doc.activeElement, doc.body)
  assert.equal(visited.size, 1)
  win.dispatchEvent(new Event("phx:navigate"))
  assert.equal(el.hidden, true)
  hook.destroyed()
  hook.mounted()
  await idle()
  assert.equal(el.hidden, true)
})

test("a set in another window defers the offer without consuming it", async t => {
  const {el, idle, visited} = library(t, async () => ({quiet: false}))
  await idle()
  assert.equal(el.hidden, true)
  assert.equal(visited.size, 0)
})

for (const reason of ["preview", "decoded", "playing", "navigation", "key", "disconnect"]) {
  test(`a late quiet reply loses to ${reason}`, async t => {
    let reply
    const {win, doc, el, hook, idle, visited, media} = library(t, () => new Promise(resolve => { reply = resolve }))
    await idle()
    if (reason === "preview") media.push({paused: false})
    if (reason === "decoded") {
      media.push({id: "dj-audio-a", paused: true})
      win.__djEngine = {sessionDeck: () => "a"}
    }
    if (reason === "playing") win.dispatchEvent(new Event("beatgrid:playing"))
    if (reason === "navigation") win.dispatchEvent(new Event("phx:navigate"))
    if (reason === "key") doc.dispatchEvent(new Event("keydown"))
    if (reason === "disconnect") hook.disconnected()
    reply({quiet: true})
    await idle()
    assert.equal(el.hidden, true)
    assert.equal(visited.size, 0)
  })
}

test("program starts in another window dismiss the sheet", async t => {
  const {signals, el, idle} = library(t)
  await idle()
  assert.equal(el.hidden, false)
  signals.guide_hide()
  assert.equal(el.hidden, true)
})

test("a late media start cannot turn a guide link into a navigation away from a live deck", async t => {
  const {doc, el, idle, media} = library(t)
  await idle()
  assert.equal(el.hidden, false)
  media.push({id: "dj-audio-b", paused: false})
  doc.closest = selector => selector.includes("a[href]") ? {} : null
  el.contains = target => target === doc
  const click = new Event("click", {cancelable: true})
  doc.dispatchEvent(click)
  assert.equal(click.defaultPrevented, true)
  assert.equal(el.hidden, true)
})

for (const reason of ["empty", "filter", "small", "field", "storage"]) {
  test(`the automatic offer stays out of the way when the page changes: ${reason}`, async t => {
    const {doc, win, el, idle, visited} = library(t)
    if (reason === "empty") doc.querySelector = () => null
    if (reason === "filter") win.location.search = "?view=mix"
    if (reason === "small") win.matchMedia = () => ({matches: false})
    if (reason === "field") doc.activeElement = {}
    if (reason === "storage") win.localStorage.getItem = () => { throw Error("disabled") }
    await idle()
    assert.equal(el.hidden, true)
    assert.equal(visited.size, 0)
  })
}
