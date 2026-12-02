import assert from "node:assert/strict"
import test from "node:test"
import {execFileSync} from "node:child_process"
import {mkdtempSync, writeFileSync} from "node:fs"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {filler, planRoteiro, sections} from "../../assets/js/dj/fx_roteiro.js"
import {AUTO_LEVELS, AUTO_LEVEL_ORDER} from "../../assets/js/dj/fx_visuals.js"
import {lineSpans} from "../../assets/js/dj/lyrics_lane.js"
import {findSpot, planFor, sizeSpot} from "../../assets/js/dj/one_click_fx.js"

// 120 BPM: one beat = 500 ms. The voice enters at 10 s; "vem dançar" is the refrão.
const lines = [
  {ms: 10_000, end_ms: 12_000, voice_end_ms: 12_000, gap_ms: 1_200, label: "chegou o forró"},
  {ms: 18_000, end_ms: 20_000, voice_end_ms: 20_000, gap_ms: 900, label: "vem dançar"},
  {ms: 22_000, end_ms: 24_000, voice_end_ms: 24_000, gap_ms: 600, label: "olha o salão"},
  {ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 1_200, label: "luz no céu"},
  {ms: 34_000, end_ms: 36_000, voice_end_ms: 36_000, gap_ms: 800, label: "vem dançar"},
  {ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, gap_ms: 2_500, label: "até amanhã"},
]
const section = ms => ({type: "cue", source: "auto", role: "repeated_section", ms, repeat_ms: ms + 20_000})
const markers = [section(30_000), section(50_000)]
const plan = level => planRoteiro({lines, markers, bpm: 120, durationMs: 90_000, level})
const brief = events => events.map(e => [e.kind, e.landMs])


// A whole forró at 120 BPM (200 s), every line 3 s long, gaps in beats as the voice step
// measures them. Verse, refrão, verse, refrão, a sanfona solo (which Whisper labels and
// the voice step reads as a voice within a beat), verse, refrão, verse, a second solo,
// and the refrão to the end.
const sung = (ms, label, gapBeats) => ({ms, end_ms: ms + 3_000, voice_end_ms: ms + 3_000, label,
  ...(gapBeats == null ? {} : {gap_ms: gapBeats * 500})})
const refrao = (ms, lastGap) => [sung(ms, "vem dançar", 0.4), sung(ms + 4_000, "Até o sol raiar!", lastGap)]
const song = [
  sung(20_000, "chegou a noite", 0.4), sung(24_000, "a sanfona chamou", 1.2), sung(28_000, "o salão encheu", 0.4),
  sung(32_000, "e a zabumba bateu", 2),
  ...refrao(36_000, 1.6),
  sung(44_000, "no passo do xote", 0.4), sung(48_000, "de rosto colado", 1.5), sung(52_000, "ninguém vai embora", 0.4),
  sung(56_000, "enquanto tem fole", 1),
  ...refrao(60_000, 3.2),
  sung(72_000, "[Música]", 0.4), sung(76_000, "[Música]", 0.4),
  sung(84_000, "a lua subiu", 0.4), sung(88_000, "o candeeiro acendeu", 0.4), sung(92_000, "e o trio tocou", 2),
  sung(96_000, "pra gente rodar", 0.4),
  ...refrao(100_000, 1.6),
  sung(108_000, "a poeira subiu", 1.5), sung(112_000, "do chão do terreiro", 0.4), sung(116_000, "e o dia nasceu", 2.4),
  ...refrao(150_000, null),
]
const SONG_MS = 200_000, BEAT = 500
const roteiro = (level, lines = song) => planRoteiro({lines, bpm: 120, durationMs: SONG_MS, level})
const lineAt = ms => song.find(line => line.ms === ms)

test("sections come from the lyrics: a refrão the floor already heard, and the voice back after a solo", () => {
  const found = sections(lineSpans(song, SONG_MS), BEAT)
  assert.deepEqual(found.map(s => [s.span.fromMs, s.afterBreak, s.refrain]), [
    [60_000, false, true], // the refrão again: its first time (36 s) nobody knew it yet
    [84_000, true, false], // back from the solo; the labels inside it are not lines
    [100_000, false, true],
    [150_000, true, true],
  ])
  assert.equal(found[1].left.line, lineAt(64_000), "the line the voice left on, before the solo")
  assert.equal(found[0].repeats, 4)
})

test("what Whisper writes over a passage with no singing is never a refrão nor a section", () => {
  for (const label of ["[Música]", "(instrumental)", "♪", "", "A", "Se inscreva no canal.", "Inscreva-se no canal!", "Tchau, tchau.", "Obrigado.",
    "Obrigada por assistir!", "Obrigado por assistir ao vídeo.", "Legenda por Sônia Ruberti", "Transcrição e Legendas Pedro Negri",
    "Legendas pela comunidade Amara.org", "A CIDADE NO BRASIL."]) {
    assert.equal(filler(label), true, label)
  }
  assert.equal(filler("vem dançar"), false)
  assert.equal(filler("a música me chamou"), false, "a sung line may say música")
  // An instrumental with stray labels: repeated, far apart, even with a located rest.
  const stray = [sung(30_000, "[Música]", 4), sung(70_000, "Se inscreva no canal.", 4), sung(120_000, "[Música]", 4)]
  assert.deepEqual(sections(lineSpans(stray, SONG_MS), BEAT), [])
  assert.deepEqual(roteiro("alta", stray), [], "nothing to throw on, no voice for the radio to open on")
})

test("a sung refrain stays in the roteiro when it shares a word with a Whisper sign-off", () => {
  for (const label of ["Obrigado, meu amor", "Eu sou obrigado a partir", "Tchau, meu bem",
    "Me inscrevi pra dançar", "Minha cidade no Brasil"]) {
    const lyrics = [24_000, 60_000, 96_000].map(ms => sung(ms, label, 4))
    assert.ok(sections(lineSpans(lyrics, SONG_MS), BEAT).some(section => section.refrain), label)
    assert.ok(roteiro("media", lyrics).some(move => move.layer === "voz" && move.label === label), label)
  }
})

test("Baixa: two throws on the voice, where it leaves the band alone, one in each half of the song", () => {
  const plan = roteiro("baixa")
  assert.deepEqual(plan.map(m => [m.kind, m.line, m.landMs]), [
    ["salao", lineAt(64_000), 67_000], // the last word before the solo rings in the room
    ["salao", lineAt(154_000), 157_000], // and the song's last line, over the outro
  ])
  assert.ok(plan.every(m => m.layer === "voz"))
})

test("the budget is spread over the song instead of spent on the first rests", () => {
  // Twelve equal rests, ten seconds apart: nothing makes one better than another.
  const even = Array.from({length: 12}, (_, i) => sung(30_000 + i * 12_000, `verso ${i}`, 2))
  const thirds = level => roteiro(level, even).map(m => Math.floor(m.landMs / (SONG_MS / 3)))
  assert.deepEqual(new Set(thirds("media")), new Set([0, 1, 2]), "Média reaches every third")
  assert.equal(roteiro("media", even).length, AUTO_LEVELS.media.budget)
  const [first, last] = roteiro("baixa", even)
  assert.ok(last.landMs - first.landMs > SONG_MS / 3, "Baixa's two are far apart")
  assert.ok(roteiro("alta", even).at(-1).landMs > SONG_MS * 2 / 3)
})

test("Média: one move at a time, a climb into the voice's return, something in the last third", () => {
  const plan = roteiro("media")
  assert.equal(plan.length, 4)
  const climb = plan.find(m => m.kind === "subida")
  assert.deepEqual([climb.layer, climb.fromMs, climb.landMs, climb.label], ["banda", 82_000, 84_000, "a lua subiu"],
    "four beats up to the first sung beat after the solo, with no marker saying so")
  assert.ok(plan.at(-1).landMs > SONG_MS * 2 / 3)
  for (let i = 1; i < plan.length; i++) {
    assert.ok(plan[i].fromMs - 2 * BEAT >= plan[i - 1].tailMs, `${plan[i].id} is armed after ${plan[i - 1].id} is over`)
  }
})

test("Plateia goes to a refrão the floor already heard, never its first time", () => {
  // No rest anywhere: only the refrão is left to play with.
  const tight = song.filter(line => !filler(line.label)).map(line => ({...line, gap_ms: 100}))
  const handed = roteiro("media", tight).filter(m => m.kind === "plateia")
  assert.equal(handed.length, 1)
  assert.equal(handed[0].line.label, "vem dançar")
  assert.ok(handed[0].landMs > 36_000, "36 s is the first time the song sings it")
  assert.deepEqual([handed[0].fromMs, handed[0].landMs], [handed[0].line.ms - BEAT / 8, handed[0].line.ms])
  assert.deepEqual(roteiro("baixa", tight), [], "Baixa only throws on rests")
  assert.equal(roteiro("alta").filter(m => m.kind === "plateia").every(m => m.landMs > 36_000), true)
})

test("Alta layers: a climb into the refrão while the echo of the line before still rings", () => {
  const plan = roteiro("alta")
  assert.ok(plan.length > roteiro("media").length && plan.length <= AUTO_LEVELS.alta.budget)
  const climb = plan.find(m => m.id === "subida@60000")
  const ringing = plan.find(m => m.layer === "voz" && m.landMs < climb.landMs && m.tailMs > climb.fromMs)
  assert.deepEqual([ringing.line, ringing.landMs], [lineAt(56_000), 59_000], "thrown inside the climb, ringing over the refrão's first beat")
  assert.deepEqual(new Set(plan.filter(m => m.kind === "eco" || m.kind === "pingpong").map(m => m.kind)), new Set(["eco", "pingpong"]))
  assert.ok(plan.filter(m => m.layer === "banda").length <= AUTO_LEVELS.alta.band)
  // A long intro and few sections: the radio runs eight beats into the first voice.
  const radio = roteiro("alta", song.slice(0, 6)).find(m => m.kind === "radio")
  assert.deepEqual([radio.id, radio.fromMs, radio.landMs], ["radio@20000", 16_000, 20_000])
})

test("at every level a layer plays one move at a time, tails included, and no two moves hit together", () => {
  // Rests of two beats on every line, four seconds apart: each echo rings past the next line's throw.
  const crowded = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
  for (const lines of [song, crowded]) {
    for (const level of AUTO_LEVEL_ORDER) {
      const plan = roteiro(level, lines)
      assert.ok(plan.length > 0)
      for (const [i, early] of plan.entries()) {
        for (const late of plan.slice(i + 1)) {
          assert.ok(Math.abs(late.landMs - early.landMs) >= BEAT, `${early.id} and ${late.id} hit apart (${level})`)
          if (early.layer !== late.layer && AUTO_LEVELS[level].layered) continue
          const [first, second] = early.fromMs <= late.fromMs ? [early, late] : [late, early]
          assert.ok(second.fromMs - 2 * BEAT >= first.tailMs, `${first.id} is over before ${second.id} is armed (${level})`)
        }
      }
    }
  }
})

test("every voice move is one the engine takes, with the tail the engine will play", () => {
  for (const move of roteiro("alta").filter(m => m.layer === "voz")) {
    const spot = findSpot(move.kind, {positionMs: move.fromMs - 4 * BEAT, bpm: 120, lyrics: [move.line], durationMs: SONG_MS})
    assert.equal(spot?.startMs, move.fromMs, `${move.id} starts where the engine starts it`)
    assert.equal(planFor(sizeSpot(spot, {bpm: 120, durationMs: SONG_MS}), {bpm: 120}).tailEndMs, move.tailMs, `${move.id} tail`)
  }
})

test("lyrics the voice step never refined still get the refrão and the return from the solo", () => {
  const raw = song.map(({ms, end_ms, label}) => ({ms, end_ms, label}))
  assert.deepEqual(roteiro("media", raw).map(m => m.kind).sort(), ["plateia", "subida"])
  assert.deepEqual(roteiro("baixa", raw), [])
})

test("a marked section still gets its climb", () => {
  // A record with no solo and no refrão back: the DJ's own chorus mark is the section.
  const marker = {type: "cue", source: "manual", role: "chorus", ms: 80_000}
  const plan = planRoteiro({lines: song.slice(0, 6), markers: [marker], bpm: 120, durationMs: SONG_MS, level: "media"})
  const climb = plan.find(m => m.kind === "subida")
  assert.deepEqual([climb.id, climb.fromMs, climb.landMs, climb.label], ["subida@80000", 78_000, 80_000, null])
})

test("no tempo, no plan; a move keeps its id across re-plans and levels", () => {
  assert.deepEqual(planRoteiro({lines: song, bpm: 0}), [])
  assert.deepEqual(roteiro("alta"), roteiro("alta"))
  const ids = level => roteiro(level).map(m => m.id)
  assert.equal(new Set(ids("alta")).size, ids("alta").length)
  // kind@anchor: the line's index for a voice move, the landing for a band move.
  assert.ok(roteiro("alta").every(m => m.id === (m.layer === "voz" ? `${m.kind}@${song.indexOf(m.line)}` : `${m.kind}@${m.landMs}`)))
  assert.ok(ids("baixa").every(id => ids("media").includes(id) && ids("alta").includes(id)), "a skip survives a change of level")
})

test("each level says what it does, for the booth to show", () => {
  for (const level of AUTO_LEVEL_ORDER) {
    const {label, description, budget} = AUTO_LEVELS[level]
    assert.ok(label && description.includes(`Até ${budget}`), `${level} states its budget`)
  }
  assert.match(AUTO_LEVELS.baixa.description, /só na voz/)
  assert.match(AUTO_LEVELS.alta.description, /junto/)
})

test("the measurement harness reads an export and prints counts, never a line", () => {
  const path = join(mkdtempSync(join(tmpdir(), "roteiro-")), "export.json")
  writeFileSync(path, JSON.stringify([{bpm: 120, duration_ms: SONG_MS, markers: [], lines: song}, {bpm: 100, duration_ms: 90_000, lines: []}]))
  const out = execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname],
    {env: {...process.env, ROTEIRO_EXPORT: path}, encoding: "utf8"})
  assert.match(out, /^1 tracks with lyrics/)
  for (const level of AUTO_LEVEL_ORDER) assert.match(out, new RegExp(`== ${level}\\n tracks with no move: 0 `))
  assert.match(out, /== alta[^=]*tracks layering voice over band: 1; with voice tails overlapping: 0; with band sweeps overlapping: 0/)
  assert.ok(song.every(line => !out.includes(line.label)))
})

test("the pauta shows the roteiro around the needle: next with its count, later, and what sounds", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const moves = plan("alta")
  // 120 BPM: the window runs 1 s behind to 8 s ahead of 23 s.
  const {items, playhead} = pautaItems({plan: moves, positionMs: 23_000, bpm: 120})
  assert.equal(playhead, 2 / 18)
  assert.deepEqual(items.map(i => [i.name, i.state]), [["Eco voz", "next"], ["Ping-pong", "later"], ["Subida", "later"]])
  assert.equal(items[0].beatsLeft, 2)
  const climb = items.find(i => i.kind === "subida")
  assert.ok(climb.x0 < climb.x1, "a band move runs from its start to its hit")

  const sounding = pautaItems({plan: moves, positionMs: 23_900, bpm: 120,
    live: {eco: {state: "on", startMs: 23_750, endMs: 24_000, moveId: moves.find(m => m.kind === "eco" && m.fromMs === 23_750).id}}, skipped: new Set(["subida@30000"])})
  assert.deepEqual(sounding.items.map(i => [i.name, i.state]), [["Eco voz", "on"], ["Ping-pong", "next"], ["Subida", "skipped"]])
})

test("an effect a hand armed outside the roteiro still shows on the pauta", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const {items} = pautaItems({plan: [], positionMs: 10_000, bpm: 120,
    live: {radio: {state: "armed", startMs: 11_000, endMs: 14_000, label: null}}})
  assert.deepEqual(items.map(i => [i.name, i.layer, i.state, i.hand]), [["Rádio", "banda", "armed", true]])
})
