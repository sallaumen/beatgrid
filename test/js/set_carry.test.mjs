import test from "node:test"
import assert from "node:assert/strict"
import {destinations, nextPlace} from "../../assets/js/set_carry.js"

const order = ["a", "b", "c", "d", "e", "f", "g"]
const readings = [{position: 2, fit: "near"}, {position: 4, fit: "good", best: true}]

test("a block keeps the anchors of the shorter order and a distinct return point", () => {
  const gaps = destinations(order, ["c", "e"], readings, new Set(["b"]))
  assert.deepEqual(gaps.map(g => [g.position, g.anchor, g.after]), [
    [1,"a",false], [3,"c",false], [4,"f",false], [5,"g",false], [6,"g",true]
  ])
  assert.ok(gaps[1].origin)
  assert.equal(nextPlace(gaps, 3, "m").position, 4)
  assert.equal(nextPlace(gaps, 3, "ArrowUp").position, 3)
  assert.equal(nextPlace(gaps, 3, "ArrowUp", true).position, 1)
})

test("a lit gap, a single step and the last place are different destinations", () => {
  const gaps = destinations(order, ["c"], readings)
  assert.equal(nextPlace(gaps, 7, "ArrowUp").position, 4)
  assert.equal(nextPlace(gaps, 7, "ArrowUp", true).position, 6)
  assert.equal(nextPlace(gaps, 4, "ArrowUp").position, 3)
  assert.equal(nextPlace(gaps, 2, "End").position, 7)
  assert.equal(nextPlace(gaps, 7, "Home").position, 1)
  assert.ok(destinations(order, ["g"], []).at(-1).origin)
})
