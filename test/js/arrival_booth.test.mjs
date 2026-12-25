import assert from "node:assert/strict"
import test from "node:test"
import Arrival from "../../assets/js/arrival.js"
import Navigation from "../../assets/js/navigation.js"

function globals(t, values) {
  for (const [key, value] of Object.entries(values)) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
}

function booth(t) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"], now: 1_000_000})
  const desk = new EventTarget(), win = new EventTarget(), queued = [], pushes = [], storage = new Map()
  const panel = {
    children: [],
    replaceChildren(...nodes) { this.children = nodes },
    querySelector(selector) { return this.children.find(node => node.tagName === selector) },
  }
  const card = {getClientRects: () => [{}], querySelector: () => ({getClientRects: () => [{}]})}
  const nodes = {"dj-booth": desk, "dj-console": {dataset: {setId: "dance"}}, "arrival-confirmation": panel}
  globals(t, {
    window: win,
    sessionStorage: {setItem: (k, v) => storage.set(k, v), getItem: k => storage.get(k) ?? null, removeItem: k => storage.delete(k)},
    document: {
      createElement: tagName => ({tagName, dataset: {}}),
      getElementById: id => nodes[id] ?? null,
      querySelector: selector => selector[0] === "#" ? nodes[selector.slice(1)] ?? null : null,
    },
    location: {pathname: "/discotecagem", search: ""},
    MutationObserver: class { observe() {} disconnect() {} },
  })
  const refuse = {}
  desk.addEventListener("beatgrid:queue", ({detail}) => {
    if (refuse[detail.track]) return detail.answer({error: refuse[detail.track]})
    queued.push(detail.undo ? "undo " + detail.undo.id : detail.track)
    detail.answer({id: detail.track, position: 2, undo: {set: "dance", id: detail.track, order: [], before: []}})
  })
  const el = Object.assign(new EventTarget(), {
    dataset: {},
    querySelector: selector => selector === ".arrival-card" ? (el.dataset.job ? card : null)
      : selector === "#arrival-confirmation" ? panel : null,
  })
  const mount = onPush => {
    const hook = Object.assign(Object.create(Arrival), {
      el, liveSocket: {isConnected: () => true},
      pushEvent(name, args) { pushes.push([name, args]); onPush?.(name, args) },
    })
    hook.mounted()
    t.after(() => hook.destroyed())
    return hook
  }
  const show = (hook, job, track) => {
    Object.assign(el.dataset, {job, track, title: track})
    hook.updated()
  }
  const key = k => win.dispatchEvent(Object.assign(new Event("keydown", {cancelable: true}), {key: k}))
  return {el, nodes, refuse, mount, show, key, queued, pushes, panel, tick: ms => t.mock.timers.tick(ms)}
}

test("a request nobody answered yet survives a dropped connection", t => {
  const {el, mount, show, pushes} = booth(t)
  const hook = mount((name, args) => {
    // ArrivalLive.handle_event("recover"): results after `since`, or the very job named.
    if (name === "recover" && args.job === 1) Object.assign(el.dataset, {job: "1", track: "song"})
  })
  show(hook, "1", "song")
  hook.disconnected()
  // The new server process renders no card.
  delete el.dataset.job
  delete el.dataset.track
  hook.updated()
  hook.reconnected()
  hook.updated()
  assert.equal(el.dataset.job, "1", "recover asked for " + JSON.stringify(pushes))
})

test("a link in the arrival card opens beside a booth that is playing", t => {
  const nodes = {"dj-audio-a": {paused: false, ended: false}}
  const toggle = {getClientRects: () => [], setAttribute() {}}
  const panel = {querySelector: () => null}
  let hook
  t.after(() => hook.destroyed())
  globals(t, {
    window: Object.assign(new EventTarget(), {ResizeObserver: class { observe() {} disconnect() {} }}),
    document: {getElementById: id => nodes[id] ?? null},
  })
  const nav = Object.assign(new EventTarget(), {
    querySelector: selector => selector === "#mobile-nav-toggle" ? toggle : panel,
  })
  hook = Object.assign(Object.create(Navigation), {el: nav})
  hook.mounted()
  for (const place of ["#app-destinations", "#arrival"]) {
    const link = {
      href: "https://beatgrid.test/jobs", target: "", dataset: {},
      closest: selectors => selectors.split(",").some(s => s.trim() === place + " a[href]") ? link : null,
    }
    const event = new Event("click", {cancelable: true})
    Object.defineProperties(event, {target: {value: link}, button: {value: 0}})
    nav.dispatchEvent(event)
    assert.equal(link.target, "_blank", place + ": LiveView would replace the booth and destroy its decks")
  }
})

test("Modo viagem hears about a request that waits behind the card C would queue", t => {
  const {el, nodes, mount, show, key, queued, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  const hook = mount()
  show(hook, "1", "Primeira")
  assert.match(toast.textContent, /Primeira/)
  tick(60_000)
  // The server keeps the card and names the newest request behind it.
  el.dataset.waiting = "Segunda"
  hook.updated()
  const told = toast.dataset.show === "true" && toast.textContent
  key("c")
  assert.match(String(told), /Segunda/, "nothing was said, and C queued " + queued)
  assert.match(toast.textContent, /Primeira.*próxima/)
  // The waiting song takes the card: announced once, as the card.
  delete el.dataset.waiting
  show(hook, "2", "Segunda")
  assert.equal(toast.textContent, "Chegou “Segunda”.")
})

for (const [name, setup, said] of [
  ["whose song is already on air", ({refuse}) => { refuse.Primeira = "Essa é a faixa no ar." }, /no ar/],
  ["whose file does not play", ({el}) => { el.dataset.missing = "true" }, /não toca/],
]) {
  test("in Modo viagem a card " + name + " gives way to the request behind it", t => {
    const page = booth(t), {el, nodes, mount, show, key, pushes, queued, tick} = page
    nodes["dj-trip"] = {open: true}
    const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
    const hook = mount()
    setup(page)
    show(hook, "1", "Primeira")
    const card = el.querySelector(".arrival-card")
    if (el.dataset.missing) card.querySelector = () => null
    key("c")
    tick(60_000)
    assert.ok(!pushes.some(([event]) => event === "dismiss"), "nobody waits: the card stays for the DJ")
    el.dataset.waiting = "Segunda"
    hook.updated()
    key("c")
    assert.match(toast.textContent, said)
    tick(8_000)
    assert.deepEqual(pushes.filter(([event]) => event === "dismiss"), [["dismiss", {job: "1"}]])
    assert.deepEqual(queued, [])
  })
}
