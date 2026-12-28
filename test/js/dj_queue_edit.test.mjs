import assert from "node:assert/strict"
import test from "node:test"
import {dropOrdinal, mountQueueEdit} from "../../assets/js/dj/queue_edit.js"

test("a library record dropped on a row takes its place, or the next one below its middle", () => {
  assert.equal(dropOrdinal({rowPosition: 3, after: false}), 3)
  assert.equal(dropOrdinal({rowPosition: 3, after: true}), 4)
})

test("a queue record moving down lands one place higher, moving up keeps the drop line", () => {
  assert.equal(dropOrdinal({rowPosition: 3, after: true, fromPosition: 1}), 3)
  assert.equal(dropOrdinal({rowPosition: 3, after: false, fromPosition: 1}), 2)
  assert.equal(dropOrdinal({rowPosition: 1, after: false, fromPosition: 4}), 1)
  assert.equal(dropOrdinal({rowPosition: 2, after: true, fromPosition: 3}), 3)
})

for (const key of ["Delete", "Backspace"]) {
  test(`holding ${key} cannot remove the next record when the queue hands it focus`, () => {
    const booth = new EventTarget(), sent = []
    const list = {dataset: {setId: "dance"}}
    booth.querySelector = selector => selector === "#dj-queue-list" ? list : null
    const editor = mountQueueEdit(booth, (event, payload) => sent.push([event, payload.track_id]))
    function press(trackId, repeat) {
      const row = {
        dataset: {trackId, position: "1"}, parentElement: list,
        querySelector: () => ({disabled: false})
      }
      const target = {closest: selector => selector === "[data-dj-entry]" ? row : null}
      const event = Object.assign(new Event("keydown", {cancelable: true}), {key, repeat})
      Object.defineProperty(event, "target", {value: target})
      booth.dispatchEvent(event)
      assert.ok(event.defaultPrevented)
    }
    press("first", false)
    press("second", true)
    assert.deepEqual(sent, [["queue_remove", "first"]])
    press("second", false)
    assert.deepEqual(sent, [["queue_remove", "first"], ["queue_remove", "second"]])
    editor.destroy()
  })
}

function dragFixture(fromQueue) {
  const booth = new EventTarget(), sent = []
  const list = {dataset: {setId: "old"}, contains: row => row.parentElement === list}
  booth.querySelector = selector => {
    if (selector === "#dj-queue-list") return list
    if (selector === "#dj-queue-track-song") return list.member ?? null
    return null
  }
  const editor = mountQueueEdit(booth, (event, payload) => sent.push([event, payload]))
  const source = {
    dataset: {trackId: "song", position: "1"}, parentElement: fromQueue ? list : {},
    matches: () => true, querySelector: () => null
  }
  const target = {
    dataset: {position: "3"}, parentElement: list, closest: () => target,
    getBoundingClientRect: () => ({top: 0, height: 40})
  }
  const dataTransfer = {setData() {}}
  function send(type) {
    const event = Object.assign(new Event(type, {cancelable: true}), {dataTransfer, clientY: 5})
    Object.defineProperty(event, "target", {value: type === "dragstart" ? source : target})
    booth.dispatchEvent(event)
  }
  return {send, list, source, target, sent, editor}
}

test("cancelling or unmounting a drag clears both marks without moving the source", () => {
  for (const cancel of ["dragend", "destroy"]) {
    const {send, source, target, sent, editor} = dragFixture(true)
    send("dragstart")
    send("dragover")
    assert.equal(source.dataset.dragSource, "")
    assert.equal(target.dataset.drop, "before")
    if (cancel === "destroy") editor.destroy()
    else send("dragend")
    assert.equal(source.dataset.dragSource, undefined)
    assert.equal(target.dataset.drop, undefined)
    send("drop")
    assert.deepEqual(sent, [])
    editor.destroy()
  }
})

test("a patch that reuses the row for another occurrence cancels its pending drop", () => {
  const {send, source, target, sent, editor} = dragFixture(true)
  send("dragstart")
  send("dragover")
  source.dataset.trackId = "later-appearance"
  send("drop")
  assert.deepEqual(sent, [])
  assert.equal(target.dataset.drop, undefined)
  editor.destroy()
})

test("a set change during a drag cannot add or move a record in the new set", () => {
  for (const fromQueue of [false, true]) {
    const {send, list, target, sent, editor} = dragFixture(fromQueue)
    send("dragstart")
    send("dragover")
    assert.equal(target.dataset.drop, "before")
    list.dataset.setId = "new"
    send("drop")
    assert.deepEqual(sent, [])
    assert.equal(target.dataset.drop, undefined)
    send("dragstart")
    send("drop")
    assert.deepEqual(sent, [[fromQueue ? "queue_move" : "queue_add",
      {set_id: "new", track_id: "song", to: fromQueue ? "2" : "3"}]])
    editor.destroy()
  }
})

test("dragging from the library moves an existing member and never restores a vanished one", () => {
  const {send, list, sent, editor} = dragFixture(false)
  list.member = {parentElement: list, dataset: {position: "1"}}
  send("dragstart")
  send("drop")
  assert.deepEqual(sent, [["queue_move", {set_id: "old", track_id: "song", to: "2"}]])

  send("dragstart")
  list.member.parentElement = null
  list.member = null
  send("drop")
  assert.equal(sent.length, 1)
  editor.destroy()
})

test("a library record added during the drag counts as a member at drop time", () => {
  const {send, list, sent, editor} = dragFixture(false)
  send("dragstart")
  list.member = {parentElement: list, dataset: {position: "1"}}
  send("drop")
  assert.deepEqual(sent, [["queue_move", {set_id: "old", track_id: "song", to: "2"}]])
  editor.destroy()
})

test("a drop respects a changed running order without resurrecting a removed record", () => {
  const {send, source, sent, editor} = dragFixture(true)
  send("dragstart")
  source.dataset.position = "4"
  send("drop")
  assert.deepEqual(sent, [["queue_move", {set_id: "old", track_id: "song", to: "3"}]])
  send("dragstart")
  source.parentElement = null
  send("drop")
  assert.equal(sent.length, 1)
  editor.destroy()
})

function focusFixture() {
  const booth = new EventTarget()
  const doc = booth.ownerDocument = {body: {}}
  const list = {dataset: {setId: "dance"}, children: [{}, {}]}
  const locate = {focus() { doc.activeElement = locate }}
  const row = {
    dataset: {trackId: "song", position: "1"}, parentElement: list,
    querySelector: selector => selector.includes("aria-controls") ? locate : {disabled: false},
    nextElementSibling: {dataset: {trackId: "other"}}
  }
  doc.getElementById = () => ({querySelector: () => locate})
  booth.querySelector = selector => selector === "#dj-queue-list" ? list : null
  // Like pushEvent: a promise when no callback is given.
  let reply, fail
  const sent = []
  const editor = mountQueueEdit(booth, (event, _, callback) => {
    sent.push(event)
    if (callback) reply = callback
    else return new Promise((resolve, reject) => { reply = resolve; fail = reject })
  })
  const settled = () => new Promise(resolve => setImmediate(resolve))
  function send(key) {
    const adding = key === "Enter" || key === "click"
    const target = doc.activeElement = {
      dataset: {setId: "dance", trackId: "song"},
      closest: selector => selector === "[data-dj-entry]" ? row : adding ? target : null
    }
    const event = Object.assign(new Event(key === "click" ? "click" : "keydown"), {
      key, altKey: key === "ArrowDown", shiftKey: key === "Enter"
    })
    Object.defineProperty(event, "target", {value: target})
    booth.dispatchEvent(event)
    return () => { reply?.(); return settled() }
  }
  const drop = () => { fail(new Error("LiveView not connected")); return settled() }
  return {doc, list, locate, sent, send, drop, editor}
}

test("adding a focused library track hands focus to its new queue locator", async () => {
  for (const key of ["click", "Enter"]) {
    const {doc, locate, send, editor} = focusFixture()
    const finish = send(key)
    doc.activeElement = doc.body
    await finish()
    assert.equal(doc.activeElement, locate)
    editor.destroy()
  }
})

test("a double click on + queues the record once, and a lost connection allows another try", async () => {
  for (const key of ["click", "Enter"]) {
    const {sent, send, drop, editor} = focusFixture()
    send(key)
    const finish = send(key)
    assert.deepEqual(sent, ["queue_add"])
    await finish()
    send(key)
    assert.equal(sent.length, 2)
    await drop()
    send(key)
    assert.equal(sent.length, 3)
    editor.destroy()
  }
})

test("a delayed edit cannot pull focus from search or into another set", async () => {
  for (const key of ["ArrowDown", "Delete", "Enter"]) {
    const {doc, list, send, editor} = focusFixture()
    const finish = send(key)
    const search = doc.activeElement = {}
    await finish()
    assert.equal(doc.activeElement, search)
    const switched = send(key)
    doc.activeElement = doc.body
    list.dataset.setId = "another"
    await switched()
    assert.equal(doc.activeElement, doc.body)
    editor.destroy()
  }
})

test("a song found over the booth joins the open queue and the booth says where", async () => {
  globalThis.MutationObserver = class { observe() {} disconnect() {} }
  const booth = new EventTarget(), sent = [], said = []
  const announce = {textContent: ""}, desk = {dataset: {setId: "dance"}}
  const onAir = {matches: () => true}
  booth.querySelector = selector => ({
    "#dj-queue-announce": announce, "#dj-console": desk, "#dj-queue-track-air": onAir,
  })[selector] ?? null
  const editor = mountQueueEdit(booth, async (event, payload) => {
    sent.push([event, payload])
    announce.textContent = " Xote é a Próxima, nº 2 "
  }, text => said.push(text))
  const hand = async (track, at) => {
    booth.dispatchEvent(Object.assign(new Event("beatgrid:queue"), {detail: {track, at}}))
    await new Promise(setImmediate)
  }

  await hand("song", "next")
  assert.deepEqual(sent, [["queue_add", {set_id: "dance", track_id: "song", at: "next"}]])
  assert.deepEqual(said, ["Xote é a Próxima, nº 2"])

  await hand("air", "next")
  assert.equal(sent.length, 1, "the record on air stays where it is")
  assert.equal(said.at(-1), "Essa é a faixa no ar.")

  desk.dataset.setId = undefined
  await hand("song", "end")
  assert.equal(sent.length, 1, "no queue open, nothing to edit")
  editor.destroy()
  delete globalThis.MutationObserver
})

test("a request answers only its own card, and a newer order refuses undo", async () => {
  const booth = new EventTarget(), sent = [], said = []
  const desk = {dataset: {setId: "dance"}}
  const rows = [{dataset: {trackId: "air", position: "1"}, matches: () => true}]
  booth.querySelector = selector => ({
    "#dj-console": desk, "#dj-queue-track-air": rows[0],
    "#dj-queue-list": {querySelectorAll: () => rows},
  })[selector] ?? null
  const editor = mountQueueEdit(booth, async (event, payload) => {
    sent.push([event, payload])
    rows.push({dataset: {trackId: "song", position: "2"}})
    return {id: "song", position: 2}
  }, text => said.push(text))
  const request = async (track, undo) => {
    let reply
    const detail = {track, at: "next", quiet: true, undo, answer: result => { reply = result }}
    booth.dispatchEvent(Object.assign(new Event("beatgrid:queue"), {detail}))
    await new Promise(setImmediate)
    return reply
  }
  assert.equal((await request("air"))?.error, "Essa é a faixa no ar.")
  const result = await request("song")
  assert.equal(result.position, 2)
  assert.equal(sent.length, 1)
  rows.push({dataset: {trackId: "later", position: "3"}})
  assert.match((await request("song", result.undo)).error, /fila mudou/)
  assert.equal(sent.length, 1)
  assert.deepEqual(said, [])
  editor.destroy()
})

test("a request sends the pre-click order so a competing add cannot grant it Undo", async () => {
  const booth = new EventTarget()
  const before = ["air", "later"]
  let order = before
  booth.querySelector = selector => ({
    "#dj-console": {dataset: {setId: "dance"}},
    "#dj-queue-list": {querySelectorAll: () => order.map(trackId => ({dataset: {trackId}}))},
  })[selector] ?? null
  let sent
  const editor = mountQueueEdit(booth, async (_event, payload) => {
    sent = payload
    // Another tab has already committed the same song in the same position.
    order = ["air", "song", "later"]
    if (payload.order && payload.order.join() !== order.join()) return {error: "A fila mudou."}
    return {id: "song", position: 2}
  })
  const result = await new Promise(answer => {
    const detail = {track: "song", at: "next", quiet: true, answer}
    booth.dispatchEvent(new CustomEvent("beatgrid:queue", {detail}))
  })
  editor.destroy()
  assert.equal(result.undo, undefined, "the song belongs to the other tab's edit")
  assert.deepEqual(sent.order, before)
  assert.match(result.error, /fila mudou/)
})

for (const existing of [true, false]) {
  test(`request Undo sends the order it saw before ${existing ? "moving" : "removing"} a seat`, async () => {
    const booth = new EventTarget(), sent = []
    const before = existing ? ["air", "later", "song"] : ["air", "later"]
    const committed = ["air", "song", "later"]
    let order = before
    booth.querySelector = selector => ({
      "#dj-console": {dataset: {setId: "dance"}},
      "#dj-queue-list": {querySelectorAll: () => order.map(trackId => ({dataset: {trackId}}))},
    })[selector] ?? null
    const editor = mountQueueEdit(booth, async (event, payload) => {
      sent.push([event, payload])
      order = event === "queue_add" ? committed : before
      return {id: "song", position: 2, seat: "original"}
    })
    const request = undo => new Promise(answer => {
      const detail = {track: "song", at: "next", quiet: true, undo, answer}
      booth.dispatchEvent(new CustomEvent("beatgrid:queue", {detail}))
    })
    const result = await request()
    assert.deepEqual(await request(result.undo), {restored: true})
    assert.equal(sent[1][0], existing ? "queue_move" : "queue_remove")
    assert.equal(sent[1][1].seat, "original")
    assert.deepEqual(sent[1][1].order, committed, "the server must detect a newer edit after dispatch")
    editor.destroy()
  })
}

// LiveView answers an edit while a later push of the booth still keeps the new rows out of the page.
function heldBooth(t) {
  globalThis.MutationObserver = class { observe() {} disconnect() {} }
  const booth = new EventTarget(), sent = [], said = [], announce = {textContent: ""}
  let rows = ["air", "later"], unlock
  booth.querySelector = selector => ({
    "#dj-console": {dataset: {setId: "dance"}}, "#dj-queue-announce": announce,
    "#dj-queue-list": {querySelectorAll: () => rows.map(trackId => ({dataset: {trackId}}))},
  })[selector] ?? null
  const editor = mountQueueEdit(booth, async (event, payload) => {
    sent.push([event, payload.order])
    const lockComplete = new Promise(resolve => { unlock = resolve })
    booth.dispatchEvent(new CustomEvent(`phx:push:${event}`, {detail: {lockComplete}}))
    return {id: "song", position: 2, seat: "new"}
  }, text => said.push(text))
  t.after(() => { editor.destroy(); delete globalThis.MutationObserver })
  const settle = () => new Promise(setImmediate)
  return {
    sent, said, settle,
    async request(detail) {
      const answers = []
      booth.dispatchEvent(new CustomEvent("beatgrid:queue", {detail: {track: "song", at: "next", ...detail, answer: result => answers.push(result)}}))
      await settle()
      return answers
    },
    async draw(order, text = "") {
      rows = order
      announce.textContent = text
      unlock()
      await settle()
    },
  }
}

test("a request answered before its row is drawn waits for the row, and so does its Undo", async t => {
  const {sent, request, draw} = heldBooth(t)
  const added = await request({quiet: true})
  assert.deepEqual(added, [], "nothing is said before the queue shows the edit")
  await draw(["air", "song", "later"])
  assert.equal(added[0].error, undefined)
  assert.deepEqual([added.length, added[0].undo.order], [1, ["air", "song", "later"]])

  const undone = await request({quiet: true, undo: added[0].undo})
  assert.deepEqual(undone, [])
  await draw(["air", "later"])
  assert.deepEqual(undone, [{restored: true}])
  assert.deepEqual(sent, [["queue_add", ["air", "later"]], ["queue_remove", ["air", "song", "later"]]])
})

test("another tab's order drawn with the edit still refuses the request and its Undo", async t => {
  const {request, draw} = heldBooth(t)
  // Below the song too: an Undo built on that order would act on the other tab's edit.
  for (const drawn of [["other", "air", "song", "later"], ["air", "song", "later", "other"], ["air", "song"]]) {
    const refused = await request({quiet: true})
    await draw(drawn)
    assert.deepEqual(refused, [{error: "A fila mudou. Confira a ordem."}])
    await draw(["air", "later"])
  }
  const added = await request({quiet: true})
  await draw(["air", "song", "later"])
  const undone = await request({quiet: true, undo: added[0].undo})
  await draw(["other", "air", "later"])
  assert.deepEqual(undone, [{error: "A fila mudou. Confira a ordem."}])
})

test("a page that never draws the edit still gets an answer", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {request, settle} = heldBooth(t)
  const refused = await request({quiet: true})
  t.mock.timers.tick(1_999)
  await settle()
  assert.deepEqual(refused, [])
  t.mock.timers.tick(1)
  await settle()
  assert.deepEqual(refused, [{error: "A fila mudou. Confira a ordem."}])
})

test("a song found over the booth is announced once the queue shows it", async t => {
  const {said, request, draw} = heldBooth(t)
  await request({})
  assert.deepEqual(said, [])
  await draw(["air", "song", "later"], " Xote é a Próxima, nº 2 ")
  assert.deepEqual(said, ["Xote é a Próxima, nº 2"])
})
