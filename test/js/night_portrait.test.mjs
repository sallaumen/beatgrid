import assert from "node:assert/strict"
import test from "node:test"
import {trackList} from "../../assets/js/night_portrait.js"

test("the copied list carries each record's hour, and the sets of a group", () => {
  const night = {name: "Noite completa", tracks: [
    {at: 0, title: "Xote", artist: "Trio", block: "Abertura"},
    {at: 60, title: "03 faixa.mp3", artist: ""},
    {at: 120, title: "Baião", artist: "Nara", block: "Madrugada"},
  ]}
  assert.equal(trackList(night, s => "22:0" + s / 60), [
    "Noite completa", "", "Abertura", "22:00 Xote · Trio", "22:01 03 faixa.mp3", "", "Madrugada", "22:02 Baião · Nara",
  ].join("\n"))
})
