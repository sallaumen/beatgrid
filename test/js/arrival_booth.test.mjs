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
  const nodes = {"dj-audio-a": {paused: false, ended: false}, "dj-booth": desk, "dj-console": {dataset: {setId: "dance"}}, "arrival-confirmation": panel}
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
      // A handler that returns false never got its answer: the connection fell again.
      pushEvent(name, args, reply) { pushes.push([name, args]); if (onPush?.(name, args) !== false) reply?.() },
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
    if (name === "recover" && args.jobs.includes(1)) Object.assign(el.dataset, {job: "1", track: "song"})
  })
  el.dataset.jobs = "1"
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

const drop = (el, hook) => {
  hook.disconnected()
  for (const name of ["job", "jobs", "track", "waiting"]) delete el.dataset[name]
  hook.updated()
}

test("a long outage right after C keeps the requests that waited, and never offers the answered one again", t => {
  const {el, mount, show, key, pushes, queued, tick} = booth(t)
  const hook = mount()
  Object.assign(el.dataset, {jobs: "1 2 3", waiting: "Terceira"})
  show(hook, "1", "Primeira")
  key("c")
  assert.deepEqual(queued, ["Primeira"])
  const since = Date.now()
  drop(el, hook)
  tick(10 * 60_000)
  hook.reconnected()
  assert.deepEqual(pushes.at(-1), ["recover", {since, jobs: [2, 3]}])
})

test("a second drop before the answer still remembers who was waiting", t => {
  const {el, mount, show, key, pushes, tick} = booth(t)
  const hook = mount(name => name !== "recover")
  Object.assign(el.dataset, {jobs: "1 2", waiting: "Segunda"})
  show(hook, "1", "Primeira")
  key("c")
  drop(el, hook)
  tick(1_000)
  hook.reconnected()
  const asked = pushes.at(-1)
  assert.deepEqual(asked[1].jobs, [1, 2], "the receipt is still good, so its card comes back first")
  tick(1_000)
  drop(el, hook)
  tick(1_000)
  hook.reconnected()
  assert.deepEqual(pushes.at(-1), asked)
})

test("after C the card names the song for the booth's clock and follows it in the queue", t => {
  const {nodes, mount, show, key, panel} = booth(t)
  let changed
  globals(t, {MutationObserver: class { constructor(fn) { changed = fn } observe() {} disconnect() {} }})
  let onAir = false
  const row = nodes["dj-queue-track-song"] = {
    dataset: {position: "2"}, isConnected: true, matches: () => onAir, querySelector: () => null,
  }
  const hook = mount()
  show(hook, "1", "song")
  key("c")
  const [status, when] = panel.children
  assert.equal(when.id, "arrival-when")
  assert.equal(when.dataset.track, "song")
  assert.equal(when.ariaHidden, "true", "the seconds are not read out")
  const first = status.textContent
  assert.match(first, /nº 2/i)

  const move = position => { row.dataset.position = position; changed() }
  move("5")
  assert.equal(status.textContent, "Nº 5 da fila.")
  move("2")
  assert.equal(status.textContent, first)
  onAir = true
  changed()
  assert.equal(status.textContent, "No ar.")
  onAir = row.isConnected = false
  changed()
  assert.equal(status.textContent, "Saiu da fila.")
  assert.equal(panel.children.at(-1).hidden, true, "no phones for a song without a deck")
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

test("in Modo viagem C answers the request the screen named last", t => {
  const {el, nodes, mount, show, key, queued, pushes, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  el.dataset.wave = "/wave"
  const hook = mount((name, args) => {
    // ArrivalLive.handle_event("newest"): the last arrival takes the card, the other waits.
    if (name !== "newest" || args.job !== "1") return
    Object.assign(el.dataset, {jobs: "2 1", waiting: "Primeira"})
    show(hook, "2", "Segunda")
  })
  el.dataset.jobs = "1"
  show(hook, "1", "Primeira")
  assert.equal(toast.textContent, "Chegou “Primeira”. C toca em seguida.")
  tick(60_000)
  Object.assign(el.dataset, {jobs: "1 2", waiting: "Segunda"})
  hook.updated()
  assert.equal(toast.textContent, "Chegou “Segunda”. C toca em seguida.")
  assert.equal(toast.dataset.show, "true")
  key("c")
  assert.deepEqual(queued, [], "too soon to have read the new name")
  tick(500)
  key("c")
  assert.deepEqual(queued, ["Segunda"])
  tick(8_000)
  assert.deepEqual(pushes.at(-1), ["dismiss", {job: "2"}])
  // Nobody lost the first one: it takes the card back.
  Object.assign(el.dataset, {jobs: "1"})
  delete el.dataset.waiting
  show(hook, "1", "Primeira")
  assert.equal(toast.textContent, "Chegou “Primeira”. C toca em seguida.")
})

test("C in a silent booth says where the song went, not that it plays next", t => {
  const {nodes, mount, show, key, panel} = booth(t)
  nodes["dj-audio-a"].paused = true
  show(mount(), "1", "Primeira")
  key("c")
  assert.equal(panel.querySelector("p").textContent, "Entrou na fila, no nº 2. Nada toca agora.")
})

test("a request arriving while Modo viagem still names another never changes what C plays", t => {
  const {el, nodes, mount, show, key, queued, pushes, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  el.dataset.wave = "/wave"
  const hook = mount()
  el.dataset.jobs = "1"
  show(hook, "1", "Primeira")
  // The booth writes on the same line. The offer is still fresh in the DJ's mind.
  toast.textContent = "deck A · eco"
  tick(5_000)
  Object.assign(el.dataset, {jobs: "1 2", waiting: "Segunda"})
  hook.updated()
  assert.equal(toast.textContent, "Chegou “Segunda”. C ainda toca “Primeira”.")
  key("c")
  assert.deepEqual(queued, ["Primeira"])
  // Its receipt is on the card, so the next arrival waits for it to run out.
  tick(5_000)
  Object.assign(el.dataset, {jobs: "1 2 3", waiting: "Terceira"})
  hook.updated()
  assert.equal(toast.textContent, "Chegou “Terceira”. Espera depois de “Primeira”.")
  assert.ok(!pushes.some(([name]) => name === "newest"))
})

test("the same song asked for again after a swap is announced too", t => {
  const {el, nodes, mount, show, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  const hook = mount()
  Object.assign(el.dataset, {jobs: "2 1", waiting: "Primeira"})
  show(hook, "2", "Segunda")
  tick(1_000)
  el.dataset.jobs = "2 1 3"
  hook.updated()
  assert.equal(toast.textContent, "Chegou “Primeira”. Espera depois de “Segunda”.")
})

test("a result published just before the drop was noticed is asked for", t => {
  const {el, mount, show, pushes, tick} = booth(t)
  const hook = mount()
  el.dataset.jobs = "1"
  show(hook, "1", "Primeira")
  const lastPatch = Date.now()
  tick(20_000) // The line is already dead. Nobody knows yet.
  drop(el, hook)
  tick(1_000)
  hook.reconnected()
  assert.deepEqual(pushes.at(-1), ["recover", {since: lastPatch, jobs: [1]}])
})

test("requests come back where the browser keeps nothing between pages", t => {
  const {el, mount, show, pushes} = booth(t)
  t.mock.method(sessionStorage, "setItem", () => { throw new DOMException("denied", "SecurityError") })
  const hook = mount()
  el.dataset.jobs = "1 2"
  show(hook, "1", "Primeira")
  drop(el, hook)
  hook.reconnected()
  assert.deepEqual(pushes.at(-1)[1].jobs, [1, 2])
})

test("in Modo viagem a file that does not play makes room at the first C", t => {
  const {el, nodes, mount, show, key, queued, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  const card = el.querySelector
  const hook = mount((name, args) => {
    if (name !== "dismiss" || args.job !== "2") return
    el.querySelector = card
    delete el.dataset.waiting
    Object.assign(el.dataset, {jobs: "1", wave: "/wave"})
    show(hook, "1", "Primeira")
  })
  Object.assign(el.dataset, {jobs: "2 1", waiting: "Primeira"})
  el.querySelector = selector => selector === ".arrival-card" ? {getClientRects: () => [{}], querySelector: () => null} : card(selector)
  show(hook, "2", "Quebrada")
  key("c")
  assert.equal(toast.textContent, "“Quebrada” não toca. Chegou “Primeira”. C toca em seguida.")
  key("c")
  assert.deepEqual(queued, [], "a second C on the broken file is not an answer to the next one")
  tick(500)
  key("c")
  assert.deepEqual(queued, ["Primeira"])
})

test("in Modo viagem a card whose song is already on air gives way, however often C is pressed", t => {
  const {el, nodes, refuse, mount, show, key, pushes, queued, tick} = booth(t)
  nodes["dj-trip"] = {open: true}
  const toast = nodes["trip-toast"] = {dataset: {}, textContent: ""}
  const hook = mount()
  refuse.Primeira = "Essa é a faixa no ar."
  el.dataset.jobs = "1"
  show(hook, "1", "Primeira")
  key("c")
  tick(60_000)
  assert.ok(!pushes.some(([event]) => event === "dismiss"), "nobody waits: the card stays for the DJ")
  Object.assign(el.dataset, {jobs: "1 2", waiting: "Segunda"})
  hook.pushEvent = (...push) => pushes.push(push)
  hook.pending = "1" // The card is not swapped while a command is under way.
  hook.updated()
  hook.pending = null
  for (let presses = 0; presses < 3; presses++) {
    key("c")
    assert.match(toast.textContent, /no ar/)
    tick(3_000)
  }
  assert.deepEqual(pushes.filter(([event]) => event === "dismiss"), [["dismiss", {job: "1"}]])
  assert.deepEqual(queued, [])
})
