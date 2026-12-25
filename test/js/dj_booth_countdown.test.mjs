import assert from "node:assert/strict"
import test from "node:test"
import {boothCountdown, requestClock} from "../../assets/js/dj/passage_clock.js"

const AMBER = "#ffb020", RED = "#ff5d6c"

// Deck A plays at `rate` with `left` seconds of record to go; AUTO is on and the next is ready.
function countdown({left = 60, fireIn = 40, rate = 1, loop = false, hint = {transition: {}}, passage = null, roomMissing = false, ...snap} = {}) {
  const durMs = 200_000, posMs = durMs - left * 1000
  const engine = {
    ctx: {state: "running"}, passage: () => passage, firePointMs: () => posMs + fireIn * 1000,
    decks: {a: {playbackRate: rate, loop: {on: loop}, positionMs: () => posMs, audible: () => true, ready: () => true}, b: {trackId: "pedido"}},
    snapshot: () => ({activeDeck: "a", auto: true, hintReady: true, a: {playing: true, posMs, durMs}, ...snap})
  }
  return boothCountdown({hint, engine, roomMissing})
}
function read(given) {
  const {text, color} = countdown(given)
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
  ["AUTO waits for a loop to end", {loop: true}, ["Loop ligado · a troca espera", ""]],
  ["a loop holds a cut at the end too", {loop: true, hint: {transition: null}}, ["Loop ligado · a troca espera", ""]],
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

// The request card reads the same countdown, and only for the song it holds.
const pedido = {track: {id: "pedido"}}, blend = {...pedido, transition: {}}, cut = {...pedido, transition: null}
const breather = {...pedido, transition: {breather: true}}
for (const [name, given, expected] of [
  ["counts to the change the engine will make", {hint: blend, fireIn: 49}, "Toca em 0:49"],
  ["follows the pitch", {hint: blend, fireIn: 50, rate: 1.25}, "Toca em 0:40"],
  ["counts to the end when nothing is blended", {hint: cut, left: 75}, "Toca em 1:15"],
  ["counts the silence of a breather", {hint: breather, breather: {remainingMs: 2100}}, "Toca em 0:03"],
  ["has no number for a breather that has not begun", {hint: breather}, "Toca depois do respiro"],
  ["another song took the turn", {hint: {track: {id: "outra"}, transition: {}}}, ""],
  ["nothing armed", {hint: null}, ""],
  ["AUTO off", {hint: blend, auto: false}, ""],
  ["a paused record", {hint: blend, a: {playing: false}}, ""],
  ["a loop", {hint: blend, loop: true}, ""],
  ["the other deck still loading", {hint: blend, hintReady: false}, ""],
  ["a cut whose record is still loading", {hint: cut, hintReady: false}, ""],
  ["an unknown fire point", {hint: blend, fireIn: Infinity}, ""],
  ["the point already passed", {hint: blend, fireIn: 0}, ""],
  ["no room output", {hint: blend, roomMissing: true}, ""],
  ["a rehearsed passage keeps its own clock", {hint: blend, passage: {phase: "missed", pair: {from: "a", to: "b"}}}, ""],
]) test(`the request card: ${name}`, () => assert.equal(requestClock(countdown(given), given.hint, "pedido"), expected))
