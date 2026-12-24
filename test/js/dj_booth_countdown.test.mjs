import assert from "node:assert/strict"
import test from "node:test"
import {boothCountdown} from "../../assets/js/dj/passage_clock.js"

const AMBER = "#ffb020", RED = "#ff5d6c"

// Deck A plays at `rate` with `left` seconds of record to go; AUTO is on and the next is ready.
function read({left = 60, fireIn = 40, rate = 1, hint = {transition: {}}, passage = null, roomMissing = false, ...snap} = {}) {
  const durMs = 200_000, posMs = durMs - left * 1000
  const engine = {
    ctx: {state: "running"}, passage: () => passage, firePointMs: () => posMs + fireIn * 1000,
    decks: {a: {playbackRate: rate, positionMs: () => posMs, audible: () => true, ready: () => true}},
    snapshot: () => ({activeDeck: "a", auto: true, hintReady: true, a: {playing: true, posMs, durMs}, ...snap})
  }
  const {text, color} = boothCountdown({hint, engine, roomMissing})
  return [text, color]
}

for (const [name, given, expected] of [
  ["counts to the engine's fire point", {fireIn: 40}, ["em 0:40", ""]],
  ["turns amber in the last thirty seconds", {fireIn: 30}, ["em 0:30", AMBER]],
  ["turns red in the last ten", {fireIn: 10}, ["em 0:10", RED]],
  ["says now at the point", {fireIn: 0}, ["agora", RED]],
  ["counts listening time, not record time", {fireIn: 50, rate: 1.25}, ["em 0:40", ""]],
  ["a passage without a blend cuts at the end", {left: 9, hint: {transition: null}}, ["Corte no fim em 0:09", AMBER]],
  ["a breather announces the pause", {hint: {transition: {breather: 8}}}, ["Respiro em 0:40", AMBER]],
  ["AUTO off promises nothing", {auto: false}, ["manual", ""]],
  ["nothing armed", {hint: null}, ["—", ""]],
  ["a paused record has no countdown", {a: {playing: false}}, ["—", ""]],
  ["the other deck still loading", {hintReady: false}, ["Carregando o outro deck…", AMBER]],
  ["an unknown fire point waits for the end", {fireIn: Infinity}, ["Aguardando o fim", ""]],
  ["the silence of a breather", {breather: {remainingMs: 2100}}, ["Respiro · próxima em 3s", AMBER]],
  ["a breather that ended before the record arrived", {breather: {remainingMs: 0}, hintReady: false}, ["Carregando a próxima faixa…", AMBER]],
  ["the tail before a breather", {breatherTail: true}, ["Fim da faixa · respiro a seguir", AMBER]],
  ["a rehearsed passage waits for the room", {passage: {phase: "confirmed", pair: {from: "a"}}, roomMissing: true},
    ["Passagem guardada · escolha a saída da pista", ""]],
  ["a rehearsed passage keeps its own clock", {passage: {phase: "missed", pair: {from: "a"}}}, ["Ponto do ensaio já passou", ""]],
]) test(`the countdown: ${name}`, () => assert.deepEqual(read(given), expected))
