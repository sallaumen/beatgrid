import assert from "node:assert/strict"
import test from "node:test"
import {forgetAfterParty} from "../../assets/js/after_party_storage.js"

test("only the nights of Depois da festa leave the browser", () => {
  const storage = Object.create({removeItem(key) { delete this[key] }})
  Object.assign(storage, {
    "beatgrid:after:v1:1766600000000-ab12": "{}", "beatgrid:after:v1:x": "broken", "beatgrid:after": "kept",
    "beatgrid:set-loop": "false", "phx:theme": "dark",
  })
  forgetAfterParty(storage)
  assert.deepEqual(Object.keys(storage), ["beatgrid:after", "beatgrid:set-loop", "phx:theme"])
})
