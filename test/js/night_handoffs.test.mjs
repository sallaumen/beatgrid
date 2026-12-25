import test from "node:test"
import assert from "node:assert/strict"
import {handoffs, handoffText} from "../../assets/js/night_handoffs.js"

const tracks = [
  {block: "Abertura", title: "Primeira", ms: 180000, at: 0, gap: 8},
  {title:"Tarde", artist:"Trio Ciranda", bpm:100, camelot:"5A", ms: 200000, at:188},
  {block: "Roda", title: "Manhã", artist:"Trio da Serra", bpm:103, camelot:"6A", ms: 174000, at:388},
  {block: "Final", title: "Sol", ms: 120000, at:562},
]

test("show each set boundary, using the portrait's clock including breaks, even across midnight", () => {
  const changes = handoffs(tracks, 23*3600+55*60)
  assert.equal(changes.length,2)
  assert.equal(changes[0].time,"00:01:28")
  assert.equal(changes[0].day,1)
  assert.equal(changes[0].outgoing.title,"Tarde")
  assert.equal(changes[0].incoming.title,"Manhã")
  assert.equal(changes[0].from,"Abertura")
  assert.equal(changes[1].to,"Final")
  assert.equal(changes[1].index,3)
  assert.equal(handoffs(tracks.slice(0,2),0).length,0)
  const output=handoffText("Baile", changes)
  for (const text of ["Baile","00:01:28","Tarde","100 BPM","5A","Trio da Serra","6A","Roda","Final"]) assert.ok(output.includes(text), text)
  assert.ok(!output.includes("undefined"))
})

test("never invent exact times past an unknown duration or omit an unavailable handoff", () => {
  const records=tracks.map(t=>({...t}))
  records[2].ms=0
  records[2].gone=true
  const changes=handoffs(records,0)
  assert.equal(changes[0].time,"00:06:28")
  assert.equal(changes[1].time,null)
  const copy=handoffText("Festa",changes)
  assert.match(copy,/sem duração/i)
  assert.match(copy,/indisponível/i)
  assert.doesNotMatch(copy,/00:09:22/)
})
