import assert from "node:assert/strict"
import test from "node:test"
import Arrival, {arrivalKey} from "../../assets/js/arrival.js"

test("request shortcuts belong to the visible card, never the editor, modal or a repeat", () => {
  const event = {key: "c", target: {tagName: "BODY"}}
  assert.equal(arrivalKey(event, true, false), "next")
  for (const mod of ["ctrlKey", "altKey", "metaKey", "shiftKey", "repeat", "isComposing", "defaultPrevented"]) {
    assert.equal(arrivalKey({...event, [mod]: true}, true, false), null)
  }
  for (const tagName of ["INPUT", "TEXTAREA", "SELECT"]) {
    assert.equal(arrivalKey({...event, target: {tagName}}, true, false), null)
  }
  assert.equal(arrivalKey(event, false, false), null)
  assert.equal(arrivalKey(event, true, true), null)
  assert.equal(arrivalKey({...event, key: "t"}, true, false), null)
  assert.equal(arrivalKey({...event, key: "L"}, true, false), "set")
  assert.equal(arrivalKey({...event, key: "f"}, true, false), "listen")
})

for (const remount of [false, true]) test("remount=" + remount + " offline Undo can be retried with the same receipt, even at the dismissal deadline", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const sent = [], pushes = [], desk = new EventTarget()
  const panel = {
    children: [],
    replaceChildren(...nodes) { this.children = nodes },
    querySelector(selector) { return this.children.find(node => node.tagName === selector) },
  }
  const nodes = {
    "dj-audio-a": {paused: false, ended: false}, "dj-booth": desk, "dj-console": {dataset: {setId: "dance"}},
    "arrival-confirmation": panel,
    "dj-queue-track-song": {
      dataset: {position: "2"}, isConnected: true, matches: () => false,
      querySelector: () => ({dataset: {loadedDeck: "b"}}),
    },
  }
  const storage = new Map()
  const globals = {
    sessionStorage: {setItem: (k,v) => storage.set(k,v), getItem: k => storage.get(k), removeItem: k => storage.delete(k)},
    document: {
      createElement: tagName => ({tagName, dataset: {}}),
      getElementById: id => nodes[id],
      querySelector: selector => nodes[selector.slice(1)],
    },
    location: {pathname: "/discotecagem", search: ""},
    MutationObserver: class { observe() {} disconnect() {} },
  }
  for (const [key, value] of Object.entries(globals)) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
  let online = true
  let hook = Object.assign(Object.create(Arrival), {
    el: {dataset: {job: "1", track: "song"}, querySelector: selector => nodes[selector.slice(1)]},
    liveSocket: {isConnected: () => online},
    pushEvent: event => pushes.push(event),
    job: "1",
  })
  const receipt = {set: "dance", id: "song", order: ["air", "song"], before: ["air"]}
  desk.addEventListener("beatgrid:queue", ({detail}) => {
    sent.push(detail.undo)
    detail.answer(detail.undo ? {restored: true} : {id: "song", position: 2, undo: receipt})
  })
  hook.act("next")
  t.mock.timers.tick(7900)
  online = false
  hook.disconnected()
  hook.act("undo")
  assert.match(panel.querySelector("p").textContent, /Sem conexão/)
  assert.deepEqual(panel.children.filter(node => node.dataset.action).map(node => node.dataset.action), ["undo", "pfl"])
  assert.equal(sent.length, 1)
  online = true
  if (remount) {
    const {el, liveSocket} = hook
    hook.reset()
    delete el.dataset.job
    delete el.dataset.track
    hook = Object.assign(Object.create(Arrival), {el, liveSocket, pushEvent(name, args) {
      pushes.push(name)
      if (name === "recover" && args.jobs[0] === 1) Object.assign(el.dataset, {job: "1", track: "song"})
    }})
    hook.updated()
    hook.recover()
    hook.updated()
    assert.equal(el.dataset.done, "")
    assert.match(panel.querySelector("p").textContent, /próxima/)
  } else hook.reconnected()
  t.mock.timers.tick(200)
  assert.ok(!pushes.includes("dismiss"))
  hook.act("undo")
  assert.deepEqual(sent, [undefined, receipt])
  assert.equal(panel.querySelector("p").textContent, "Ordem restaurada.")
})
