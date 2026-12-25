import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

// Only the pure part: the hook itself runs in test/browser/library_keys.mjs.
const source = readFileSync(new URL("../../assets/js/find.js", import.meta.url), "utf8")
const {pageContext} = await import("data:text/javascript," + encodeURIComponent(
  source.replace(/^import .*$/gm, "")))

const page = row => ({querySelector: () => row && {dataset: {row}}})

test("the page's own song and set come first", () => {
  assert.deepEqual(pageContext(page(), {pathname: "/track/t1", search: ""}), {path: "/track/t1", track: "t1", set: null, queue: false})
  assert.deepEqual(pageContext(page("t2"), {pathname: "/", search: ""}), {path: "/", track: "t2", set: null, queue: false})
  assert.equal(pageContext(page(), {pathname: "/set/s1", search: ""}).set, "s1")
  assert.equal(pageContext(page(), {pathname: "/discotecagem", search: "?set=s2"}).set, "s2")
  const booth = setId => ({querySelector: selector => selector === "#dj-console" ? {dataset: {setId}} : null})
  assert.equal(pageContext(booth("s2"), {pathname: "/discotecagem", search: ""}).queue, true)
  assert.equal(pageContext(booth(undefined), {pathname: "/discotecagem", search: ""}).queue, false)
})
