import assert from "node:assert/strict"
import test from "node:test"
import {execFileSync} from "node:child_process"
import {mkdtempSync, writeFileSync} from "node:fs"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {filler, planRoteiro, roteiroGrid, sections} from "../../assets/js/dj/fx_roteiro.js"
import {defaultFxSettings, setEffect, setLevel, setMix, setProfile} from "../../assets/js/dj/fx_settings.js"
import {AUTO_LEVELS, AUTO_LEVEL_ORDER} from "../../assets/js/dj/fx_visuals.js"
import {lineSpans} from "../../assets/js/dj/lyrics_lane.js"
import {FX_GROUP, ONE_CLICK_FX, REVERSO_BEATS, findSpot, planFor, plannedSpot, sizeSpot, voiceReturnWindow} from "../../assets/js/dj/one_click_fx.js"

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
const roteiro = (level, lines = song, seed = 0) => planRoteiro({lines, bpm: 120, durationMs: SONG_MS, level, seed})
// How much of the song, from 16 beats in to its last 8, has a move sounding; and the longest stretch with none.
function coverage(plan, songMs = SONG_MS) {
  const from = 16 * BEAT, to = songMs - 8 * BEAT
  let covered = 0, reach = from, quiet = 0
  for (const m of [...plan].sort((a, b) => a.fromMs - b.fromMs)) {
    const a = Math.max(from, m.fromMs), b = Math.min(to, m.tailMs)
    if (b <= a) continue
    if (a > reach) quiet = Math.max(quiet, a - reach)
    covered += Math.max(0, b - Math.max(a, reach))
    reach = Math.max(reach, b)
  }
  return {share: covered / (to - from), quietBeats: Math.max(quiet, to - reach) / BEAT}
}
// The sung lines whose measured rest holds a repeat (the last one rests until the record ends).
const restLines = () => lineSpans(song, SONG_MS).filter(s => s.gapMs >= BEAT && !filler(s.line.label)).map(s => s.line)
// The most moves sounding at one instant.
const peak = plan => Math.max(0, ...plan.map(m => plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length))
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
  for (const level of AUTO_LEVEL_ORDER) {
    assert.ok(roteiro(level, stray).every(m => m.layer === "banda" && m.kind !== "radio" && m.label == null),
      `nothing to throw on, no voice for the radio to open on (${level})`)
  }
  assert.deepEqual(roteiro("baixa", stray), [])
  assert.deepEqual(roteiro("alta", stray), [], "stray transcription labels cannot establish an instrumental solo")
})

test("a sung refrain stays in the roteiro when it shares a word with a Whisper sign-off", () => {
  for (const label of ["Obrigado, meu amor", "Eu sou obrigado a partir", "Tchau, meu bem",
    "Me inscrevi pra dançar", "Minha cidade no Brasil"]) {
    const lyrics = [24_000, 60_000, 96_000].map(ms => sung(ms, label, 4))
    assert.ok(sections(lineSpans(lyrics, SONG_MS), BEAT).some(section => section.refrain), label)
    assert.ok(roteiro("media", lyrics).some(move => move.layer === "voz" && move.label === label), label)
  }
})

test("Baixa: four throws on the voice, one at a time, the room where it leaves the band alone", () => {
  const plan = roteiro("baixa")
  assert.equal(plan.length, AUTO_LEVELS.baixa.budget)
  assert.ok(plan.every(m => m.layer === "voz" && ["eco", "salao", "pingpong"].includes(m.kind)))
  const rooms = plan.filter(m => m.kind === "salao").map(m => [m.line, m.landMs])
  assert.deepEqual(rooms, [], "both exits are hooks; their words get a parallel echo")
  for (let i = 1; i < plan.length; i++) assert.ok(plan[i].fromMs - 2 * BEAT >= plan[i - 1].tailMs, "one at a time")
  assert.ok(plan.every(m => !m.lush), "Baixa keeps the short throws")
})

test("the budget is spread over the song instead of spent on the first rests", () => {
  // Twelve equal rests, ten seconds apart: nothing makes one better than another.
  const even = Array.from({length: 12}, (_, i) => sung(30_000 + i * 12_000, `verso ${i}`, 2))
  const thirds = level => roteiro(level, even).filter(m => m.layer === "voz").map(m => Math.floor(m.landMs / (SONG_MS / 3)))
  assert.deepEqual(new Set(thirds("media")), new Set([0, 1, 2]), "Média reaches every third")
  assert.ok(roteiro("media", even).filter(m => m.layer === "voz").length <= AUTO_LEVELS.media.budget)
  const baixa = roteiro("baixa", even)
  assert.ok(baixa.at(-1).landMs - baixa[0].landMs > SONG_MS / 3, "Baixa's four are far apart")
  assert.ok(roteiro("alta", even).at(-1).landMs > SONG_MS * 2 / 3)
})

test("Média: two at once at most, long throws, a climb into the voice's return and a jet over the solo", () => {
  const plan = roteiro("media")
  assert.ok(plan.length >= 3 * AUTO_LEVELS.baixa.budget / 2 && plan.length <= AUTO_LEVELS.media.budget + AUTO_LEVELS.media.fillMax)
  // The return is on the bar: the climb, or the lows dropped for that bar, as the seed picks.
  const climbs = SEEDS.flatMap(seed => roteiro("media", song, seed))
  assert.ok(climbs.some(m => ["subida", "queda", "jato", "phaser"].includes(m.kind) && m.fromMs >= 67_000 && m.landMs <= 84_000))
  const jet = plan.find(m => ["jato", "phaser"].includes(m.kind) && m.fromMs >= 67_000 && m.landMs <= 84_000)
  assert.ok(jet, "the band alone gets the jet or the phaser: from a bar after the voice leaves to a bar before it is back")
  assert.ok(plan.at(-1).landMs > SONG_MS * 2 / 3)
  assert.ok(peak(plan) <= AUTO_LEVELS.media.atOnce)
  assert.ok(plan.filter(m => ["eco", "pingpong"].includes(m.kind)).every(m => m.lush), "Média's echoes ring long")
  assert.ok(plan.every(m => !["repete", "dub", "reverso", "tremolo"].includes(m.kind)), "the chops, the dub, the reverse echo and the tremolo are Alta's")
})

test("Auto preserves the original vocal level on every performance of a tight refrain", () => {
  const tight = song.filter(line => !filler(line.label)).map(line => ({...line, gap_ms: 100}))
  for (const level of AUTO_LEVEL_ORDER) {
    assert.ok(roteiro(level, tight).every(m => m.kind !== "plateia" && !m.id.startsWith("voz@")))
  }
})

test("High Auto varies a bounded arrangement and leaves entire phrases untouched", () => {
  for (const seed of SEEDS) {
    const plan = roteiro("alta", song, seed)
    assert.ok(plan.length <= 20 && plan.length > 0)
    assert.ok(coverage(plan).quietBeats >= 16)
    assert.ok(plan.every(m => m.kind !== "plateia"))
    assert.ok(peak(plan) <= AUTO_LEVELS.alta.atOnce)
  }
})

// What a couple dancing needs from the two effects that stop or cut the record: a count they
// can use, on the marcação, and seldom. The library: the song, the song a little off the grid
// (as sung lines are), a crowded one and an instrumental.
const nudged = ms => song.map(line => ({...line, ms: line.ms + ms, end_ms: line.end_ms + ms, voice_end_ms: line.voice_end_ms + ms}))
const packed = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
const soloReturns = Array.from({length: 12}, (_, i) => sung(12000 + 16000 * i, "solo return " + i, 8))
const library = [song, soloReturns, nudged(40), nudged(200), packed, [sung(30_000, "[Música]", 4), sung(120_000, "[Música]", 4)]]
const BAR = 4 * BEAT
const sungOver = (lines, fromMs, toMs) => lineSpans(lines, SONG_MS).some(span => !filler(span.line.label) && span.fromMs < toMs && span.stopMs > fromMs)

test("Repete is rare and countable: at most the level's few, one bar into a section's one, 2 or 4 plays", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].repeteMax), [0, 0, 2])
  let seen = 0
  const slices = new Set()
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const plan = roteiro(level, lines, seed), rolls = plan.filter(m => m.kind === "repete")
    assert.ok(rolls.length <= AUTO_LEVELS[level].repeteMax, `${rolls.length} Repete at ${level}, seed ${seed}`)
    const turns = sections(lineSpans(lines, SONG_MS), BEAT).map(turn => turn.span.fromMs)
    for (const move of rolls) {
      seen++
      slices.add(move.sliceBeats)
      assert.deepEqual([move.fromMs % BAR, move.landMs - move.fromMs], [0, BAR], "one bar, from a bar's downbeat")
      const one = turns.find(ms => Math.abs(ms - move.landMs) <= BEAT / 4)
      assert.ok(one != null && one - move.landMs >= -BEAT / 8, `${move.id} ends on a section's first sung beat`)
      // The engine plays it whole from there: the slice 2 or 4 times, the first one the record itself.
      const spot = sizeSpot(plannedSpot("repete", move, {positionMs: move.fromMs - BAR, bpm: 120, durationMs: SONG_MS}), {bpm: 120})
      const {plays, sliceMs} = planFor(spot, {bpm: 120})
      assert.ok([2, 4].includes(plays) && plays * sliceMs === BAR, `${plays} plays of ${sliceMs} ms`)
    }
  }
  assert.ok(seen > 0, "a clean entry can still take a Repete")
  assert.deepEqual(slices, new Set([1, 2]), "a beat four times or two beats twice, as the seed picks")
  // A section whose first word is off the bar's one gets none: there is no count to land on.
  for (let seed = 0; seed < 30; seed++) assert.ok(roteiro("alta", nudged(200), seed).every(m => m.kind !== "repete"))
})

test("Queda do grave is one bar that ends on a one: into a section on the bar instead of the climb, or a phrase's last bar in a solo", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].quedaMax), [0, 1, 3])
  let intoTurn = 0, inSolo = 0
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const plan = roteiro(level, lines, seed), drops = plan.filter(m => m.kind === "queda")
    assert.ok(drops.length <= AUTO_LEVELS[level].quedaMax, `${drops.length} Queda at ${level}, seed ${seed}`)
    const turns = sections(lineSpans(lines, SONG_MS), BEAT).map(turn => turn.span.fromMs)
    for (const move of drops) {
      assert.deepEqual([move.id, move.layer, move.fromMs % BAR, move.landMs - move.fromMs, move.tailMs],
        [`queda@${move.landMs}`, "banda", 0, BAR, move.landMs], "one bar, from a bar's downbeat to the next one")
      const one = turns.find(ms => Math.abs(ms - move.landMs) <= BEAT / 4)
      if (one != null) {
        intoTurn++
        assert.ok(one - move.landMs >= -BEAT / 8, `${move.id} ends on a section's first sung beat`)
        assert.ok(plan.every(m => m.kind !== "subida" || m.landMs !== one), `${move.id}: one way into a turn, the drop or the climb`)
      } else {
        inSolo++
        assert.equal(move.landMs % (8 * BEAT), 0, `${move.id} ends on a phrase's downbeat`)
        assert.equal(sungOver(lines, move.fromMs, move.landMs + BAR), false, `${move.id}: the band alone, and still alone a bar later`)
      }
    }
  }
  assert.ok(intoTurn > 0 && inSolo > 0, `into a turn ${intoTurn}, in a solo ${inSolo}`)
  // A section whose first word is off the bar keeps its climb: there is no "one" to slam back on.
  for (let seed = 0; seed < 30; seed++) {
    const turns = new Set(sections(lineSpans(nudged(200), SONG_MS), BEAT).map(turn => Math.round(turn.span.fromMs / BAR) * BAR))
    assert.ok(roteiro("alta", nudged(200), seed).every(m => m.kind !== "queda" || !turns.has(m.landMs)))
  }
})

test("Eco reverso rises for two beats into a line the voice comes back on, a couple per record at Alta only", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].reversoMax), [0, 0, 2])
  let seen = 0
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const swells = roteiro(level, lines, seed).filter(m => m.kind === "reverso")
    assert.ok(swells.length <= AUTO_LEVELS[level].reversoMax, `${swells.length} Eco reverso at ${level}, seed ${seed}`)
    const spans = lineSpans(lines, SONG_MS).filter(span => !filler(span.line.label))
    for (const move of swells) {
      seen++
      const at = spans.findIndex(span => span.line === move.line)
      assert.deepEqual([move.id, move.layer, move.landMs, move.landMs - move.fromMs, move.tailMs],
        [`reverso@${lines.indexOf(move.line)}`, "voz", spans[at].fromMs, REVERSO_BEATS * BEAT, move.landMs], "the swell ends on the line's first word")
      assert.ok(at === 0 || move.fromMs >= spans[at - 1].stopMs, `${move.id} rises in a rest, not over the line before`)
      // The engine plays it there, whole.
      const spot = sizeSpot(plannedSpot("reverso", move, {positionMs: move.fromMs - BAR, bpm: 120, durationMs: SONG_MS}), {bpm: 120})
      assert.deepEqual([spot.startMs, spot.endMs, spot.anchor, planFor(spot, {bpm: 120}).swellMs], [move.fromMs, move.landMs, "voz", 2 * BEAT])
    }
  }
  assert.ok(seen > 100)
})

test("the Tremolo is whole bars from a bar's downbeat; Baixa has none of the four and Média only the Queda and the Phaser", () => {
  const seen = {baixa: new Set(), media: new Set(), alta: new Set()}
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    for (const move of roteiro(level, lines, seed)) {
      seen[level].add(move.kind)
      if (move.kind === "tremolo") assert.deepEqual([move.fromMs % BAR, (move.landMs - move.fromMs) % BAR], [0, 0], `${move.id}: whole bars`)
      if (move.kind === "phaser") assert.ok(move.landMs - move.fromMs >= BAR, `${move.id}: a bar or more`)
    }
  }
  const fresh = level => ["queda", "reverso", "phaser", "tremolo"].filter(kind => seen[level].has(kind))
  assert.deepEqual([fresh("baixa"), fresh("media"), fresh("alta")], [[], ["queda", "phaser"], ["queda", "reverso", "phaser", "tremolo"]])
})

test("a throw goes to the refrão first: of two lines with the same rest, the one the song sings again", () => {
  // Baixa spends 4 throws; eight lines rest alike, and only "ai meu amor" comes back.
  const at = (ms, label) => ({ms, end_ms: ms + 2_000, voice_end_ms: ms + 2_000, gap_ms: 2_000, label})
  const lines = [at(20_000, "primeiro verso"), at(26_000, "ai meu amor"), at(32_000, "segundo verso"), at(38_000, "terceiro verso"),
    at(44_000, "ai meu amor"), at(50_000, "quarto verso"), at(56_000, "quinto verso"), at(62_000, "ai meu amor")]
  let hooks = 0, loads = 0
  for (let seed = 0; seed < 30; seed++) {
    const throws = planRoteiro({lines, bpm: 120, durationMs: 90_000, level: "baixa", seed}).filter(move => move.layer === "voz")
    hooks += throws.filter(move => move.label === "ai meu amor").length
    loads += throws.length
  }
  // Three refrão lines in eight: by chance a throw would land on one 3 times in 8.
  assert.ok(hooks / loads > 0.6, `${hooks} of ${loads} throws on the refrão`)
})

test("a DJ-marked chorus with a measured rest gets an answer before longer verse rests", () => {
  const lines = Array.from({length: 12}, (_, i) => ({ms: 20_000 + i * 12_000,
    end_ms: 22_000 + i * 12_000, voice_end_ms: 22_000 + i * 12_000,
    gap_ms: i === 5 ? 500 : 3_000, label: i === 5 ? "marked chorus" : `verse ${i}`}))
  const markers = [{type: "cue", role: "chorus", source: "manual", ms: lines[5].ms}]
  const moves = planRoteiro({lines, markers, bpm: 120, durationMs: 170_000, level: "baixa", seed: 2})
  const answer = moves.find(move => move.line === lines[5])
  assert.equal(answer?.kind, "eco")
  assert.ok(answer.tailMs <= lines[5].voice_end_ms + lines[5].gap_ms)
  assert.equal(moves.length, 4)
})

test("an unlocated instrumental cannot be inferred from a missing transcript", () => {
  for (const lines of [[], [{ms: 12_000, label: "esta é a voz"}], [{ms: 12_000, end_ms: 14_000, label: "uma linha só"}]]) {
    for (let seed = 0; seed < 20; seed++) {
      const plan = planRoteiro({lines, bpm: 120, durationMs: 96_000, level: "alta", seed})
      assert.equal(plan.filter(move => move.kind === "picote").length, 0, `${lines.length} lines, seed ${seed}`)
      if (!lines.length) assert.deepEqual(plan, [], "a missing transcript cannot establish an instrumental")
    }
  }
})

test("the bars are the record's own: Repete follows its grid phase", () => {
  // The grid starts 300 ms in and the voice with it.
  let seen = 0
  for (let seed = 0; seed < 20; seed++) {
    const plan = planRoteiro({lines: nudged(300), bpm: 120, durationMs: SONG_MS, level: "alta", seed, gridPhaseMs: 300})
    const cut = plan.filter(m => m.kind === "repete")
    seen += cut.length
    for (const move of cut) assert.equal((move.fromMs - 300) % BAR, 0, move.id)
  }
  assert.ok(seen > 0, "at least one tracked Repete")
})

test("each load its own remix: the same seed plans the same roteiro, another seed another", () => {
  assert.deepEqual(roteiro("alta", song, 7), roteiro("alta", song, 7))
  const sig = m => `${m.kind}@${m.fromMs}`
  const shared = seed => {
    const one = new Set(roteiro("alta", song, seed).map(sig)), other = roteiro("alta", song, seed + 1).map(sig)
    return other.filter(s => one.has(s)).length / other.length
  }
  const loads = Array.from({length: 10}, (_, seed) => shared(seed + 1))
  assert.ok(loads.every(share => share < 1), "each adjacent pair differs")
  for (const seed of [1, 2, 3]) {
    const plan = roteiro("alta", song, seed)
    assert.ok(coverage(plan).quietBeats >= 16)
    assert.ok(plan.some(m => m.layer === "voz"))
  }
})

test("at every level two moves of one group never meet, no two voice hits land together, and no more sound at once than the level stacks", () => {
  // Rests of two beats on every line, four seconds apart: each echo rings past the next line's throw.
  const crowded = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
  for (const lines of [song, crowded]) {
    for (const level of AUTO_LEVEL_ORDER) for (const seed of [0, 5]) {
      const plan = roteiro(level, lines, seed), rules = AUTO_LEVELS[level]
      assert.ok(plan.length > 0)
      assert.ok(peak(plan) <= rules.atOnce, `${level}: at most ${rules.atOnce} at once`)
      for (const [i, early] of plan.entries()) {
        for (const late of plan.slice(i + 1)) {
          if (early.layer === "voz" && late.layer === "voz") {
            assert.ok(Math.abs(late.landMs - early.landMs) >= BEAT, `${early.id} and ${late.id} hit apart (${level})`)
          }
          if (FX_GROUP[early.kind] !== FX_GROUP[late.kind] && rules.layered) continue
          const [first, second] = early.fromMs <= late.fromMs ? [early, late] : [late, early]
          assert.ok(second.fromMs - 2 * BEAT >= first.tailMs, `${first.id} is over before ${second.id} is armed (${level})`)
          // The engine has one bus per group: an echo still decays there after its return has shut.
          assert.ok(second.fromMs - 2 * BEAT >= (first.decayMs ?? first.tailMs), `${first.id} has rung out before ${second.id} is armed (${level})`)
        }
      }
    }
  }
})

test("every voice move is one the engine takes, with the tail the engine will play", () => {
  const answers = roteiro("alta").filter(m => m.rest)
  assert.ok(answers.length >= 3, `${answers.length} vocal answers with a measured rest to check`)
  for (const move of answers) {
    // Armed as the booth arms it: two beats or more ahead of the move, with only its own line.
    const positionMs = move.fromMs - 4 * BEAT
    const spot = findSpot(move.kind, {positionMs, bpm: 120, lyrics: [move.line], durationMs: SONG_MS})
    const sized = sizeSpot(move.lush ? {...spot, lush: true} : spot, {bpm: 120, durationMs: SONG_MS, earliestMs: positionMs + 120})
    assert.equal(sized.startMs, move.fromMs, `${move.id} starts where the engine starts it`)
    assert.equal(voiceReturnWindow(move.kind, planFor(sized, {bpm: 120, rest: move.rest}), move.rest, SONG_MS).tailEndMs, move.tailMs, `${move.id} tail`)
    // An echo catches whole words, up to the voice's stop: never the last syllable alone.
    if (["eco", "pingpong"].includes(move.kind)) {
      assert.ok(sized.catchBeats >= 1 && sized.stopMs === move.landMs, `${move.id} catches ${sized.catchBeats} beats`)
    }
  }
})

test("lyrics the voice step never refined still get the refrão and the return from the solo", () => {
  const raw = song.map(({ms, end_ms, label}) => ({ms, end_ms, label}))
  const media = roteiro("media", raw)
  assert.deepEqual(media.filter(m => m.layer === "voz").map(m => m.kind), [], "no measured rest, no throw or vocal dip")
  // Six band moves a record at Média: which sections get one is the seed's, the return from the solo most loads.
  const returns = SEEDS.filter(seed => roteiro("media", raw, seed).some(m => ["subida", "queda"].includes(m.kind) && m.landMs === 84_000))
  assert.ok(returns.length > 0, `the return from the solo, in ${returns.length} of 30 loads`)
  assert.deepEqual(roteiro("baixa", raw), [])
})

test("a marked section still gets its climb", () => {
  // A record with no solo and no refrão back: the DJ's own chorus mark is the section.
  const marker = {type: "cue", source: "manual", role: "chorus", ms: 80_000}
  const plan = planRoteiro({lines: song.slice(0, 6), markers: [marker], bpm: 120, durationMs: SONG_MS, level: "media"})
  const climb = plan.find(m => m.kind === "subida")
  assert.deepEqual([climb.id, climb.fromMs, climb.landMs, climb.label], ["subida@80000", 78_000, 80_000, null])
})

test("no tempo, no plan; a move keeps its id across re-plans, levels and seeds", () => {
  assert.deepEqual(planRoteiro({lines: song, bpm: 0}), [])
  assert.deepEqual(roteiro("alta"), roteiro("alta"))
  const ids = (level, seed = 0) => roteiro(level, song, seed).map(m => m.id)
  assert.equal(new Set(ids("alta")).size, ids("alta").length)
  // The moment, not the effect: a throw is voz@<line>, a refrão plateia@<line>, the swell into a
  // line reverso@<line>, a band move kind@<landing>.
  assert.ok(roteiro("alta").every(m => m.id === (m.layer === "voz"
    ? `${m.verse ? "verso" : ["plateia", "reverso"].includes(m.kind) ? m.kind : "voz"}@${song.indexOf(m.line)}` : `${m.kind}@${m.landMs}`)))
  const throws = level => ids(level).filter(id => id.startsWith("voz@"))
  for (const seed of [0, 9]) {
    const shared = roteiro("alta", song, seed).filter(m => !m.verse && throws("baixa").includes(m.id))
    assert.ok(shared.length > 0, "the levels share a vocal anchor")
    for (const move of shared) assert.equal(move.id, `voz@${song.indexOf(move.line)}`)
  }
})

test("each level says what it does, for the booth to show", () => {
  for (const level of ["baixa", "media"]) {
    const {description, budget, fillMax} = AUTO_LEVELS[level]
    assert.ok(description.includes(`Até ${budget + fillMax}`), `${level} states its most`)
  }
  assert.match(AUTO_LEVELS.baixa.description, /só na voz/)
  assert.match(AUTO_LEVELS.alta.description, /Até 20/)
  assert.match(AUTO_LEVELS.alta.description, /fora do canto e do refrão/)
  assert.match(AUTO_LEVELS.media.description, /nos respiros/)
})

// The DJ's own tuning (fx_settings.js) over a level: what is off, how much of each, the ceilings, the mix.
const tuned = (level, effects = {}, mix = {}) => Object.entries(mix).reduce((s, [key, value]) => setMix(s, key, value),
  Object.entries(effects).reduce((s, [kind, patch]) => setEffect(s, kind, patch), setLevel(defaultFxSettings(), level)))
const tunedPlan = (settings, lines = song, seed = 0) => planRoteiro({lines, bpm: 120, durationMs: SONG_MS, settings, seed})
const SEEDS = Array.from({length: 30}, (_, seed) => seed)
// How many moves of each kind a tuning plans over the library, every seed.
function kindCounts(settings, horizonEligible = null) {
  const counts = {}
  for (const lines of library) for (const seed of SEEDS) for (const m of planRoteiro({lines, bpm: 120, durationMs: SONG_MS, settings, seed, horizonEligible, accentEligible: horizonEligible, calorEligible: horizonEligible, suspensionEligible: horizonEligible, focoEligible: horizonEligible, octaveEligible: horizonEligible})) counts[m.kind] = (counts[m.kind] || 0) + 1
  return counts
}

test("Auto can colour one whole measured repeated lyric motif instead of ending Rádio before the voice", () => {
  const onlyRadio = tuned("media", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "radio").map(k => [k, {on: false}])))
  const refrain = {ms: 30_000, voice_end_ms: 32_000, end_ms: 32_000, gap_ms: 2_500, label: "Balança, balança, balança"}
  const source = [{ms: 5_000, voice_end_ms: 7_000, end_ms: 7_000, gap_ms: 2_500, label: "Um verso"}, refrain,
    {ms: 36_000, voice_end_ms: 38_000, end_ms: 38_000, gap_ms: 2_000, label: "Outro verso"}]
  const radios = tunedPlan(onlyRadio, source).filter(m => m.kind === "radio")
  assert.equal(radios.length, 1)
  const [move] = radios
  assert.ok(move.radioMotif)
  assert.deepEqual([move.fromMs, move.landMs, move.tailMs], [29_500, 32_000, 32_000])
  const rendered = plannedSpot("radio", move, {positionMs: 28_000, bpm: 120, lyrics: source})
  assert.deepEqual([rendered.startMs, rendered.endMs], [29_500, 32_000])
  const unknown = source.map(line => line === refrain ? {...line, voice_end_ms: null} : line)
  assert.ok(tunedPlan(onlyRadio, unknown).every(m => !m.radioMotif))
  const overlapping = [{ms: 29_300, end_ms: 31_000, label: "Outra voz"}, ...source].sort((a, b) => a.ms - b.ms)
  assert.ok(tunedPlan(onlyRadio, overlapping).every(m => !m.radioMotif))
})

test("Auto refuses an incomplete repeated motif echo when the conservative rest cannot hold the whole answer", () => {
  const onlyEcho = tuned("baixa", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "eco").map(k => [k, {on: false}])))
  const motif = {ms: 32_000, voice_end_ms: 34_000, end_ms: 34_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const next = {ms: 38_000, voice_end_ms: 40_000, end_ms: 40_000, gap_ms: 0, label: "Outro verso"}
  const good = tunedPlan(onlyEcho, [motif, next]).find(m => m.kind === "eco")
  assert.ok(good && good.fromMs <= motif.ms, "the whole motif is eligible for a bar")
  const unsafe = {...motif, end_ms: 35_200}
  assert.ok(tunedPlan(onlyEcho, [unsafe, next]).every(m => m.kind !== "eco" || m.line?.ms !== motif.ms))
})

test("Auto Rádio avoids a repeated motif with no measured exit", () => {
  const onlyRadio = tuned("media", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "radio").map(k => [k, {on: false}])))
  const motif = {ms: 30_000, voice_end_ms: 32_000, end_ms: 32_000, gap_ms: 300, label: "Gira, gira, gira"}
  const next = {ms: 32_300, voice_end_ms: 34_000, end_ms: 34_000, gap_ms: 0, label: "Continuação"}
  assert.ok(tunedPlan(onlyRadio, [motif, next]).every(m => !m.radioMotif))
})

test("Auto schedules a quiet vocal handoff through a nearby transcribed entrance, not an unbounded overlap", () => {
  const onlyEcho = tuned("baixa", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "eco").map(k => [k, {on: false}])))
  const line = {ms: 32_000, voice_end_ms: 34_000, end_ms: 34_000, gap_ms: 2_300, label: "Uma frase inteira"}
  const next = {ms: 36_800, voice_end_ms: 39_000, end_ms: 39_000, gap_ms: 0, label: "Outra entrada"}
  const move = tunedPlan(onlyEcho, [line, next]).find(m => m.kind === "eco")
  assert.ok(move && move.bridge)
  assert.deepEqual([move.rest.toMs, move.rest.nextVoiceMs, move.tailMs], [36_300, 36_800, 37_050])
  assert.deepEqual(move.bridge, {fromMs: 36_300, voiceAtMs: 36_800})
  const distant = {...next, ms: 38_000}
  assert.ok(tunedPlan(onlyEcho, [line, distant]).every(m => !m.bridge))
})

test("Auto scores an early soft echo only on the captured line with a known nearby entrance", () => {
  const onlyEcho = tuned("baixa", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "eco").map(k => [k, {on: false}])))
  const line = {ms: 32_000, voice_end_ms: 34_000, end_ms: 34_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const next = {ms: 36_800, voice_end_ms: 39_000, end_ms: 39_000, gap_ms: 0, label: "Outra entrada"}
  const move = tunedPlan(onlyEcho, [line, next]).find(m => m.kind === "eco")
  assert.ok(move?.rest.softEntry && move.softEntry)
  assert.deepEqual(move.softEntry, {fromMs: 33_000, voiceEndMs: 34_000})
  assert.equal(move.rest.nextVoiceMs, 36_800)
  assert.equal(move.rest.extendedTail, true)
  assert.equal(move.tailMs, 37_550)
  const harmony = {ms: 37_300, end_ms: 38_100, label: "Harmonia"}
  const shortTail = tunedPlan(onlyEcho, [line, next, harmony]).find(m => m.line?.ms === line.ms && m.kind === "eco")
  assert.ok(shortTail?.softEntry && !shortTail.rest.extendedTail)
  assert.equal(shortTail.tailMs, 37_050)
  const overlap = {ms: 33_100, end_ms: 33_800, label: "Harmonia"}
  const blocked = tunedPlan(onlyEcho, [line, overlap, next]).filter(m => m.line?.ms === line.ms)
  assert.ok(blocked.every(m => !m.softEntry))
})

test("Auto keeps short Eco answers in the rest but permits the already approved soft Ping-pong", () => {
  const line = {ms: 33_000, voice_end_ms: 34_000, end_ms: 34_000, gap_ms: 2_300, label: "Uma frase"}
  const next = {ms: 36_800, voice_end_ms: 39_000, end_ms: 39_000, gap_ms: 0, label: "Outra entrada"}
  for (const kind of ["eco", "pingpong"]) {
    const settings = tuned("media", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== kind).map(k => [k, {on: false}])))
    const move = tunedPlan(settings, [line, next]).find(m => m.kind === kind)
    assert.ok(move?.rest)
    assert.equal(!!move.softEntry, kind === "pingpong")
    assert.ok(!move.rest.extendedTail)
  }
})

test("settings with nothing tuned plan exactly what their level plans, whatever `level` says", () => {
  for (const level of AUTO_LEVEL_ORDER) for (const lines of library) for (const seed of [0, 1, 2]) {
    assert.deepEqual(planRoteiro({lines, bpm: 120, durationMs: SONG_MS, level: "baixa", settings: tuned(level), seed}), roteiro(level, lines, seed))
  }
})

test("an effect the DJ turned off never sounds, in any lane, at any seed", () => {
  for (const kind of ONE_CLICK_FX) {
    const counts = kindCounts(tuned("alta", {[kind]: {on: false}}), () => true)
    assert.equal(counts[kind] ?? 0, 0, `${kind} is off`)
    assert.ok(Object.keys(counts).length >= 8, `both lanes still have options without ${kind}`)
  }
  assert.deepEqual(Object.keys(kindCounts(tuned("alta"), () => true)).sort(), ONE_CLICK_FX.filter(k => k !== "plateia").sort(), "both lanes can use the full automatic palette")
  // Baixa with both throws off: the room is what is left.
  assert.deepEqual(Object.keys(kindCounts(tuned("baixa", {eco: {on: false}, pingpong: {on: false}}))), ["salao"])
  assert.deepEqual(kindCounts(tuned("baixa", {eco: {on: false}, pingpong: {on: false}, salao: {on: false}})), {})
})

test("muito and pouco shift each effect's share of the library", () => {
  const share = (effects, kind, level = "alta") => {
    const counts = kindCounts(tuned(level, effects)), total = Object.values(counts).reduce((a, b) => a + b, 0)
    return (counts[kind] || 0) / total
  }
  // The throws: who takes more turns on the line ends.
  const ecoUp = {eco: {amount: "muito"}, pingpong: {amount: "pouco"}, dub: {amount: "pouco"}}
  const ecoDown = {eco: {amount: "pouco"}, pingpong: {amount: "muito"}, dub: {amount: "muito"}}
  assert.ok(share(ecoUp, "eco") > 1.5 * share(ecoDown, "eco"), `eco ${share(ecoUp, "eco")} vs ${share(ecoDown, "eco")}`)
  assert.ok(share(ecoUp, "eco") > share({}, "eco") && share({}, "eco") > share(ecoDown, "eco"))
  assert.ok(share(ecoDown, "pingpong") > 1.3 * share(ecoUp, "pingpong"))
  // The beds: which one fills the quiet stretches (two beds of one group never follow each other, so they still mix).
  const sweep = {varredura: {amount: "muito"}, jato: {amount: "pouco"}}, jet = {varredura: {amount: "pouco"}, jato: {amount: "muito"}}
  assert.ok(share(sweep, "varredura") > 1.15 * share(jet, "varredura"), `varredura ${share(sweep, "varredura")} vs ${share(jet, "varredura")}`)
  assert.ok(share(jet, "jato") > 1.15 * share(sweep, "jato"))
  // The moments the budget chooses among: a climb worth more is chosen more (Média has 12 to spend).
  for (const kind of ["subida", "salao", "repete"]) {
    const level = kind === "repete" ? "alta" : "media"
    const more = share({[kind]: {amount: "muito"}}, kind, level), less = share({[kind]: {amount: "pouco"}}, kind, level)
    assert.ok(more > 1.15 * less, `${kind}: ${more} vs ${less}`)
  }
})

test("the DJ's ceilings hold: never more Repete or Plateia in a record than asked", () => {
  for (const [kind, cap] of [["repete", 1], ["plateia", 1], ["plateia", 2], ["repete", 0], ["plateia", 0],
    ["queda", 1], ["queda", 2], ["queda", 0], ["reverso", 1], ["reverso", 0]]) {
    let most = 0
    for (const lines of library) for (const seed of SEEDS) {
      most = Math.max(most, tunedPlan(tuned("alta", {[kind]: {cap}}), lines, seed).filter(m => m.kind === kind).length)
    }
    assert.ok(most <= cap && (cap === 0 || cap === 6 || kind === "plateia" || most === cap), `${kind} capped at ${cap}: ${most}`)
  }
  // A ceiling raised on a level that never plays the effect raises nothing.
})

test("the mix is the DJ's: how many per record, how many at once, the rest a throw needs and the free start", () => {
  const fromSong = plan => plan.filter(m => m.id.startsWith("voz@") || m.id.startsWith("plateia@") || m.label != null || ["subida", "radio"].includes(m.kind))
  for (const lines of library) for (const seed of [0, 1, 2]) {
    assert.ok(tunedPlan(tuned("media", {}, {budget: 4}), lines, seed).length <= 4 + AUTO_LEVELS.media.fillMax)
    assert.ok(fromSong(tunedPlan(tuned("alta", {}, {budget: 8}), lines, seed)).length <= 8)
    const alone = tunedPlan(tuned("alta", {}, {atOnce: 1}), lines, seed).sort((a, b) => a.fromMs - b.fromMs)
    for (let i = 1; i < alone.length; i++) assert.ok(alone[i].fromMs - 2 * BEAT >= alone[i - 1].tailMs, `one at a time: ${alone[i].id}`)
    const late = tunedPlan(tuned("alta", {}, {introBeats: 64}), lines, seed)
    assert.ok(late.every(m => m.fromMs >= 64 * BEAT - BEAT / 2), "nothing in the free start")
    const rested = tunedPlan(tuned("alta", {}, {minGapBeats: 2}), lines, seed).filter(m => m.id.startsWith("voz@"))
    assert.ok(rested.every(m => lineSpans(lines, SONG_MS).find(s => s.line === m.line).gapMs >= 2 * BEAT), "only rests of two beats")
  }
  assert.ok(tunedPlan(tuned("media", {}, {budget: 24})).length > roteiro("media").length)
  assert.ok(tunedPlan(tuned("alta", {}, {introBeats: 0}))[0].fromMs < roteiro("alta")[0].fromMs + 1)
  // Alta stacks three; told two, it never passes two.
  const most = settings => Math.max(...library.flatMap(lines => SEEDS.map(seed => {
    const plan = tunedPlan(settings, lines, seed)
    return Math.max(0, ...plan.map(m => plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length))
  })))
  assert.ok(most(tuned("alta")) <= 3)
  assert.equal(most(tuned("alta", {}, {atOnce: 2})), 2)
})

test("an explicit per-track limit includes the band beds as well as the chosen moments", () => {
  const lines = Array.from({length: 20}, (_, i) => sung(18_000 + i * 8_000, `verso ${i}`, 2))
  const plan = (settings, lyrics = lines) => planRoteiro({settings, lines: lyrics, bpm: 120, durationMs: 480_000, seed: 1})
  for (const level of ["media", "alta"]) {
    const base = setLevel(defaultFxSettings(), level)
    assert.ok(plan(base).length > 4)
    assert.equal(plan(setMix(base, "budget", 4)).length, 4)
  }
  const alta = setLevel(defaultFxSettings(), "alta")
  assert.deepEqual(plan(alta, []), [], "an unknown vocal map stays clean")
  assert.deepEqual(plan(setMix(alta, "budget", 48), []), [])
})

test("a tuned roteiro still keeps the engine's laws, and the same seed plans it the same", () => {
  const settings = tuned("alta", {eco: {amount: "muito"}, dub: {amount: "pouco"}, varredura: {amount: "muito"}, salao: {amount: "pouco"},
    subida: {on: false}}, {atOnce: 2, budget: 32})
  for (const lines of library) for (const seed of [0, 1, 2, 3]) {
    const plan = tunedPlan(settings, lines, seed)
    assert.deepEqual(plan, tunedPlan(settings, lines, seed))
    for (const [i, a] of plan.entries()) for (const b of plan.slice(i + 1)) {
      const touch = a.fromMs - 2 * BEAT < b.tailMs && b.fromMs - 2 * BEAT < a.tailMs
      assert.ok(!(FX_GROUP[a.kind] === FX_GROUP[b.kind] && touch), `${a.id} and ${b.id} share a group`)
      const ringing = a.fromMs - 2 * BEAT < (b.decayMs ?? b.tailMs) && b.fromMs - 2 * BEAT < (a.decayMs ?? a.tailMs)
      assert.ok(!(FX_GROUP[a.kind] === FX_GROUP[b.kind] && ringing), `${a.id} and ${b.id} share a group's bus while one still decays`)
    }
    for (const m of plan) assert.ok(plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length <= 2, `${m.id}: two at once at most`)
  }
})

test("the export report follows the booth grid and can include records with no lyrics", () => {
  const path = join(mkdtempSync(join(tmpdir(), "roteiro-")), "export.json")
  const phase = 300, markers = [{type: "intro", ms: phase}]
  const lines = Array.from({length: 20}, (_, i) => ({
    ms: phase + 16_000 + i * 8_000, end_ms: phase + 18_000 + i * 8_000, label: `verso ${i}`,
  }))
  writeFileSync(path, JSON.stringify([{bpm: 120, duration_ms: 200_000, markers, lines}, {bpm: 120, duration_ms: 120_000}]))
  const run = (...args) => execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname, ...args],
    {env: {...process.env, ROTEIRO_EXPORT: path}, encoding: "utf8"})
  const transcribed = run()
  assert.match(transcribed, /^1 tracks with lyrics, tempo and length/)
  // A Repete needs a turn on the grid's own bar (300 ms in): any at all says the phase was read.
  assert.match(transcribed, /== alta[^=]*most in one track: repete [012]/)
  const all = run("--all-tracks")
  assert.match(all, /^2 tracks with tempo and length/)
  assert.match(all, /== media\n tracks with no move: 1 \(50%\); with at least one: 50%/)
  assert.match(all, /== alta[^=]*most in one track: repete [012]/)
})

test("the measurement harness reads an export and prints counts, never a line", () => {
  const path = join(mkdtempSync(join(tmpdir(), "roteiro-")), "export.json")
  writeFileSync(path, JSON.stringify([{bpm: 120, duration_ms: SONG_MS, markers: [], lines: song}, {bpm: 100, duration_ms: 90_000, lines: []}]))
  const out = execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname],
    {env: {...process.env, ROTEIRO_EXPORT: path}, encoding: "utf8"})
  assert.match(out, /^1 tracks with lyrics/)
  for (const level of AUTO_LEVEL_ORDER) assert.match(out, new RegExp(`== ${level}\\n tracks with no move: 0 `))
  assert.match(out, /== alta[^=]*with two moves of one group overlapping \(must be 0\): 0/)
  const [, repetes] = /== alta[^=]*most in one track: repete (\d+)/.exec(out)
  assert.ok(repetes <= AUTO_LEVELS.alta.repeteMax, `repete ${repetes}`)
  assert.match(out, /== media[^=]*most in one track: repete 0; the other ceilings: queda [01], reverso 0/)
  const [, quedas, reversos] = /== alta[^=]*the other ceilings: queda (\d+), reverso (\d+)/.exec(out)
  assert.ok(quedas <= AUTO_LEVELS.alta.quedaMax && reversos <= AUTO_LEVELS.alta.reversoMax, `queda ${quedas}, reverso ${reversos}`)
  assert.match(out, /== alta[^=]*time with an effect sounding \(16 beats in to the last 8\): median \d+%/)
  assert.ok(song.every(line => !out.includes(line.label)))
  // With the DJ's tuning (level aside), it measures the tuned roteiro.
  const noEcho = execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname],
    {env: {...process.env, ROTEIRO_EXPORT: path, ROTEIRO_SETTINGS: JSON.stringify({effects: {eco: {on: false}}})}, encoding: "utf8"})
  assert.match(out, /== alta[^=]*kinds: [^\n]*\beco \d/)
  assert.doesNotMatch(noEcho, /kinds: [^\n]*\beco \d/)
  assert.match(noEcho, /== alta[^=]*kinds: [^\n]*\b(?:dub|pingpong) \d/)
})

test("the pauta shows the roteiro around the needle: next with its count, later, and what sounds", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const moves = [
    {id: "voz@0", layer: "voz", kind: "eco", fromMs: 23_750, landMs: 24_000, tailMs: 25_000, label: "olha o salão"},
    {id: "voz@1", layer: "voz", kind: "pingpong", fromMs: 27_750, landMs: 28_000, tailMs: 29_000, label: "luz no céu"},
    {id: "subida@30000", layer: "banda", kind: "subida", fromMs: 28_000, landMs: 30_000, tailMs: 30_000, label: null},
  ]
  // 120 BPM: the window runs 1 s behind to 8 s ahead of 23 s.
  const {items, playhead} = pautaItems({plan: moves, positionMs: 23_000, bpm: 120})
  assert.equal(playhead, 2 / 18)
  assert.deepEqual(items.map(i => [i.name, i.state]), [["Eco voz", "next"], ["Ping-pong", "later"], ["Subida", "later"]])
  assert.equal(items[0].beatsLeft, 2)
  const climb = items.find(i => i.kind === "subida")
  assert.ok(climb.x0 < climb.x1, "a band move runs from its start to its hit")

  const sounding = pautaItems({plan: moves, positionMs: 23_900, bpm: 120,
    live: {eco: {state: "on", startMs: 23_750, endMs: 24_000, moveId: "voz@0"}}, skipped: new Set(["subida@30000"])})
  assert.deepEqual(sounding.items.map(i => [i.name, i.state]), [["Eco voz", "on"], ["Ping-pong", "next"], ["Subida", "skipped"]])
  // The remix kinds have their names on the pauta too.
  const bed = pautaItems({plan: [{id: "varredura@26000", layer: "banda", kind: "varredura", fromMs: 22_000, landMs: 26_000, tailMs: 26_000}],
    positionMs: 21_000, bpm: 120})
  assert.deepEqual(bed.items.map(i => [i.name, i.layer]), [["Varredura", "banda"]])
})

test("an effect a hand armed outside the roteiro still shows on the pauta", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const {items} = pautaItems({plan: [], positionMs: 10_000, bpm: 120,
    live: {radio: {state: "armed", startMs: 11_000, endMs: 14_000, label: null}}})
  assert.deepEqual(items.map(i => [i.name, i.layer, i.state, i.hand]), [["Rádio", "banda", "armed", true]])
})

test("Auto leaves sung passages and marked choruses at full strength, with room to answer after the words", () => {
  const lyrics = [
    sung(16000, "our first chorus line", 3), sung(20000, "our answer", 4),
    sung(44000, "words in the verse", 4), sung(64000, "our first chorus line", 3),
    sung(68000, "our answer", 4), sung(84000, "last verse", 4),
  ]
  const marked = [{type: "cue", role: "chorus", source: "manual", ms: 32000}]
  const answers = [], instrumental = []
  for (const level of AUTO_LEVEL_ORDER) for (let seed = 1; seed <= 32; seed++) {
    const moves = planRoteiro({lines: lyrics, markers: marked, bpm: 120, durationMs: 100000, level, seed})
    for (const move of moves) {
      if (["eco", "pingpong", "salao", "dub"].includes(move.kind)) {
        if (move.line?.label.startsWith("our")) {
          assert.ok(["eco", "pingpong"].includes(move.kind), move.kind)
          answers.push(move)
        }
      } else {
        for (const [start,end] of [[16000,23000],[32000,36000],[44000,47000],[64000,71000],[84000,87000]]) {
          assert.ok(move.tailMs <= start || move.fromMs >= end, level + " " + move.kind + " on a vocal or chorus")
        }
        instrumental.push(move)
      }
    }
  }
  assert.ok(answers.length > 0, "some hooks get a parallel answer")
  assert.ok(instrumental.length > 0, "confirmed instrumental breaks still get moves")
})

test("High Auto leaves room for the record, including loading before the lyrics arrive", () => {
  assert.deepEqual(planRoteiro({lines: [], bpm: 120, durationMs: 180000, level: "alta"}), [])
  const counts = Array.from({length: 48}, (_, seed) => roteiro("alta", packed, seed).length)
  assert.ok(Math.max(...counts) <= 20, "a three-minute record cannot become a continuous remix")
  assert.ok(Math.min(...counts) > Math.max(...counts) / 2, "a random draw cannot halve the selected density")
})

test("a verse gets a continuous room through its sung lines and hands the chorus back dry", () => {
  const lines = [
    [14400, 17000, "first picture"], [18200, 22000, "second picture"], [23400, 27900, "third picture"],
    [28200, 31000, "shared words"], [32000, 35000, "shared ending"],
    [48000, 51000, "shared words"], [52000, 55000, "shared ending"],
  ].map(([ms, end_ms, label], i, rows) => ({ms, end_ms, voice_end_ms: end_ms,
    gap_ms: (rows[i + 1]?.[0] ?? 60000) - end_ms, label}))
  const score = settings => planRoteiro({lines, bpm: 120, durationMs: 60000, level: "media", seed: 13, settings})
  const moves = score(), verse = moves.find(m => m.verse)
  assert.ok(verse, "the arrangement has one room for the verse")
  assert.deepEqual([verse.kind, verse.fromMs, verse.tailMs], ["salao", 14400, 27900])
  assert.equal(moves.filter(m => m.fromMs < verse.tailMs && m.tailMs > verse.fromMs && m.id !== verse.id &&
    !(m.rest?.fromMs >= verse.tailMs)).length, 0, "one sustained idea across these lines")
  assert.ok(!score(tuned("media", {salao: {on: false}})).some(m => m.verse))
  // A missing location inside this same verse cannot turn its remaining lines into a new verse.
  const partial = [{ms: 10500, end_ms: 13800, label: "unresolved verse entrance"}, ...lines]
  assert.ok(!planRoteiro({lines: partial, bpm: 120, durationMs: 60000, level: "media"}).some(m => m.verse),
    "the first located line after an unresolved opening is not a musical entry")
  const markers = [{type: "cue", role: "chorus", source: "manual", ms: 19000}]
  assert.ok(!planRoteiro({lines, markers, bpm: 120, durationMs: 60000, level: "alta"}).some(m => m.verse &&
    m.fromMs < 27000 && m.tailMs > 19000), "a manual chorus mark inside the stanza splits it")
})

test("Auto reserves a sustained Salão for one complete verse unless the DJ asks for more", () => {
  for (const level of ["media", "alta"]) {
    const decisions = []
    const plan = planRoteiro({lines: song, bpm: 120, durationMs: SONG_MS, level, seed: 13, decisions})
    assert.equal(plan.filter(m => m.verse).length, 1)
    assert.ok(decisions.some(d => d.id.startsWith("verso@") && d.status === "rejected" && /outra estrofe/.test(d.reason)))
    const little = tuned(level, {salao: {amount: "pouco"}})
    assert.ok(planRoteiro({lines: song, bpm: 120, durationMs: SONG_MS, settings: little, seed: 13}).filter(m => m.verse).length <= 1)
    const settings = tuned(level, {salao: {amount: "muito"}})
    assert.ok(planRoteiro({lines: song, bpm: 120, durationMs: SONG_MS, settings, seed: 13}).filter(m => m.verse).length > 1)
  }
})

test("an overlong verse is declined whole on the tracked grid and leaves a short room available", () => {
  const lines = [...Array.from({length: 6}, (_, i) => sung(12000 + i * 4000, `picture ${i}`, i === 5 ? 16 : 2)),
    sung(43000, "final phrase", 4)]
  // A 23 s verse fits 48 steady beats but runs past them as the band accelerates.
  const beats = Array.from({length: 150}, (_, i) => i <= 24 ? i * 500 : 12000 + (i - 24) * 450)
  const args = {lines, bpm: 120, durationMs: 60000, level: "media", seed: 13}
  assert.ok(planRoteiro(args).some(m => m.verse && m.tailMs === 35000))
  const exact = lines.with(5, sung(33000, "last picture", 14))
  assert.ok(planRoteiro({...args, lines: exact}).some(m => m.verse && m.tailMs === 36000))
  const decisions = []
  const plan = planRoteiro({...args, beats, decisions})
  assert.ok(!plan.some(m => m.verse))
  assert.ok(decisions.some(d => d.id === "verso@0" && d.status === "rejected" && /48 tempos/.test(d.reason)))
  assert.ok(plan.some(m => m.kind === "salao" && m.line === lines[5] && m.rest))
  const settings = tuned("media", {salao: {amount: "muito"}})
  assert.ok(planRoteiro({...args, beats, settings}).some(m => m.verse && m.tailMs === 35000))
})

test("a full verse can hand off to one answering echo when the last word leaves room", () => {
  const lines = [[14500, 18000], [19100, 22900], [24000, 27700], [37500, 39200], [42000, 44700]]
    .map(([ms, end_ms], i, all) => ({ms, end_ms, voice_end_ms: end_ms, gap_ms: (all[i + 1]?.[0] ?? 50000) - end_ms,
      label: i < 3 ? `image number ${i}` : "hook line"}))
  const plan = planRoteiro({lines, bpm: 120, level: "media", durationMs: 50000, seed: 13})
  const verse = plan.find(m => m.verse)
  assert.ok(verse)
  const answers = plan.filter(m => m.line === lines[2] && m.rest)
  assert.equal(answers.length, 1, "one response to the last line of the verse")
  assert.ok(["eco", "pingpong"].includes(answers[0].kind))
  assert.ok(answers[0].rest.fromMs >= verse.tailMs && answers[0].tailMs <= lines[3].ms + BEAT / 2)
  assert.ok(!answers[0].bridge || answers[0].bridge.voiceAtMs === lines[3].ms)
  assert.ok(planRoteiro({lines, bpm: 120, durationMs: 50000, settings: tuned("media", {}, {atOnce: 1})}).some(m => m.verse))
})

test("no sensitivity schedules the retired effect, even with old tuning", () => {
  for (const level of AUTO_LEVEL_ORDER) for (let seed = 1; seed <= 12; seed++) {
    const settings = {on: true, level, effects: {picote: {cap: 6, amount: "muito"}}}
    const moves = planRoteiro({lines, markers, bpm: 120, durationMs: 90_000, settings, seed})
    assert.ok(moves.every(move => move.kind !== "picote"), level + ":" + seed)
  }
})

test("Horizonte competes for an instrumental passage only with measured stereo evidence", () => {
  const inputs = {lines: song, bpm: 120, durationMs: SONG_MS, level: "alta"}
  let seen = 0
  for (let seed = 0; seed < 40; seed++) {
    const original = planRoteiro({...inputs, seed})
    assert.deepEqual(planRoteiro({...inputs, seed, horizonEligible: () => false}), original)
    const plan = planRoteiro({...inputs, seed, horizonEligible: () => true})
    const wide = plan.filter(move => move.kind === "horizonte")
    assert.ok(wide.length <= 1)
    assert.ok(wide.every(move => !sungOver(song, move.fromMs, move.landMs)))
    assert.ok(plan.length <= 20)
    seen += wide.length
  }
  assert.ok(seen > 0, "eligible stereo solos get an alternative")
  assert.ok(planRoteiro({...inputs, level: "baixa", horizonEligible: () => true}).every(m => m.kind !== "horizonte"))
})

test("Horizonte can still take a measured stereo solo when the other band beds are disabled", () => {
  const settings = tuned("alta", Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "horizonte").map(k => [k, {on: false}])))
  const moves = SEEDS.flatMap(seed => planRoteiro({lines: song, bpm: 120, durationMs: SONG_MS, settings, seed, horizonEligible: () => true}))
  assert.ok(moves.length > 0)
  assert.ok(moves.every(move => move.kind === "horizonte"))
})

test("Acento is an independent support pass and never changes the primary arrangement", () => {
  const inputs = {lines: song, bpm: 120, durationMs: SONG_MS, level: "alta", horizonEligible: () => true}
  let seen = 0
  for (const seed of SEEDS) {
    const main = planRoteiro({...inputs, seed})
    const withSupport = planRoteiro({...inputs, seed, accentEligible: () => true})
    assert.deepEqual(withSupport.filter(m => m.kind !== "acento"), main)
    const touches = withSupport.filter(m => m.kind === "acento")
    assert.ok(touches.length <= 3)
    assert.ok(touches.every(m => m.support && !sungOver(song, m.fromMs, m.landMs)))
    seen += touches.length
  }
  assert.ok(seen > 0)
  const off = tuned("alta", {acento: {on: false}})
  assert.ok(planRoteiro({...inputs, settings: off, accentEligible: () => true}).every(m => m.kind !== "acento"))
})

test("Calor competes for the solo only when the signal guard accepts it", () => {
  const inputs = {lines: song, bpm: 120, durationMs: SONG_MS, level: "alta"}
  const eligible = SEEDS.flatMap(seed => planRoteiro({...inputs, seed, calorEligible: () => true}).filter(m => m.kind === "calor"))
  assert.ok(eligible.length > 0)
  assert.ok(eligible.every(m => !sungOver(song, m.fromMs, m.landMs)))
  for (const seed of SEEDS) {
    assert.deepEqual(planRoteiro({...inputs, seed, calorEligible: () => false}), planRoteiro({...inputs, seed}))
    assert.ok(planRoteiro({...inputs, seed, calorEligible: () => true}).filter(m => m.kind === "calor").length <= 1)
  }
})

test("Suspensão needs stationary tonal evidence and a clear instrumental phrase", () => {
  const inputs = {lines: song, bpm: 120, durationMs: SONG_MS, level: "alta"}
  let heard = 0
  for (const seed of SEEDS) {
    const plan = planRoteiro({...inputs, seed, suspensionEligible: () => true})
    const moves = plan.filter(m => m.kind === "suspensao")
    assert.ok(moves.length <= 2)
    assert.ok(moves.every(m => !sungOver(song, m.fromMs, m.landMs) && [2000,4000].includes(m.landMs-m.fromMs)))
    heard += moves.length
    assert.deepEqual(planRoteiro({...inputs, seed, suspensionEligible: () => false}), planRoteiro({...inputs,seed}))
  }
  assert.ok(heard > 0)
})

test("Foco is a principal solo option only when a tonal return is prepared", () => {
  const inputs={lines:song,bpm:120,durationMs:SONG_MS,level:"alta"}
  let seen=0
  for(const seed of SEEDS){
    const moves=planRoteiro({...inputs,seed,focoEligible:()=>true}).filter(m=>m.kind==="foco")
    assert.ok(moves.length<=1)
    assert.ok(moves.every(m=>!sungOver(song,m.fromMs,m.landMs)))
    seen+=moves.length
    assert.deepEqual(planRoteiro({...inputs,seed,focoEligible:()=>false}),planRoteiro({...inputs,seed}))
  }
  assert.ok(seen>0)
})

test("Oitava competes for an existing instrumental opportunity only when prepared",()=>{
  const inputs={lines:song,bpm:120,durationMs:SONG_MS,level:"alta"}
  let seen=0
  for(const seed of SEEDS){
    const moves=planRoteiro({...inputs,seed,octaveEligible:()=>true}).filter(m=>m.kind==="oitava")
    assert.ok(moves.length<=1 && moves.every(m=>!sungOver(song,m.fromMs,m.landMs)))
    seen+=moves.length
    assert.deepEqual(planRoteiro({...inputs,seed,octaveEligible:()=>false}),planRoteiro({...inputs,seed}))
  }
  assert.ok(seen>0)
})

test("the final colour palette does not starve earlier equal-weight options",()=>{
  const kinds=["horizonte","calor","suspensao","foco","oitava"]
  const counts=Object.fromEntries(kinds.map(k=>[k,0]))
  const inputs={lines:song,bpm:120,durationMs:SONG_MS,settings:tuned("alta", {suspensao:{amount:"normal"}}),horizonEligible:()=>true,
    calorEligible:()=>true,suspensionEligible:()=>true,focoEligible:()=>true,octaveEligible:()=>true}
  for(let seed=0;seed<120;seed++){
    for(const move of planRoteiro({...inputs,seed}))if(kinds.includes(move.kind))counts[move.kind]++
  }
  assert.ok(Math.min(...Object.values(counts))>0 && Math.max(...Object.values(counts))/Math.min(...Object.values(counts))<2.5,JSON.stringify(counts))
})

test("the DJ's saved Acento amount changes only support density and respects its ceiling", () => {
  const counts = {pouco: 0, normal: 0, muito: 0}
  for (const seed of SEEDS) {
    const inputs = {lines: song, bpm: 120, durationMs: SONG_MS, level: "alta", seed, accentEligible: () => true}
    const main = planRoteiro(inputs).filter(m => !m.support)
    for (const amount of Object.keys(counts)) {
      const settings = tuned("alta", {acento: {amount, cap: 1}})
      const plan = planRoteiro({...inputs, settings})
      assert.deepEqual(plan.filter(m => !m.support), main)
      const touches = plan.filter(m => m.support)
      assert.ok(touches.length <= 1)
      counts[amount] += touches.length
    }
  }
  assert.ok(counts.pouco > 0 && counts.pouco < counts.normal && counts.normal < counts.muito, JSON.stringify(counts))
})

test("Cantador limits Salão to two short replies even when it is favoured", () => {
  const settings = setEffect(setProfile(defaultFxSettings(), "voice"), "salao", {amount: "muito"})
  const lines = Array.from({length: 9}, (_, i) => sung(17_000 + i * 20_000, "chama a banda " + i, 5))
  const events = planRoteiro({lines, bpm: 120, durationMs: 200_000, seed: 1, settings})
  const rooms = events.filter(e => e.kind === "salao")
  assert.equal(rooms.length, 2)
  assert.ok(rooms.every(e => !e.verse && e.tailMs - e.fromMs < 8_000))
  assert.ok(events.every(e => ["eco", "pingpong", "salao", "subida", "phaser"].includes(e.kind)))
})

test("profile handoff and planner share the tracked phrase restart on the first sung bar", async () => {
  const {roteiroGrid} = await import("../../assets/js/dj/fx_roteiro.js")
  const beats = Array.from({length: 100}, (_, i) => i * 505)
  const lines = [sung(0, "[Música]", 2), sung(beats[20], "volta pra mim", 1)]
  const {sung: entries, grid} = roteiroGrid({lines, bpm: 120, beats})
  assert.equal(entries.length, 1)
  assert.equal(grid.line(beats[19], 8, "ceil"), beats[20])
  assert.equal(grid.line(beats[21], 8, "ceil"), beats[28])
})

test("secondary vocal replies leave space for the band's signature at every density", () => {
  const eligible = () => true
  const fixture = {lines: song, bpm: 120, durationMs: SONG_MS, horizonEligible: eligible, accentEligible: eligible,
    calorEligible: eligible, suspensionEligible: eligible, focoEligible: eligible, octaveEligible: eligible}
  for (const [id, signature, reply] of [
    ["roots", "calor", "eco"], ["voice", "eco", null], ["pulse", "acento", "eco"],
    ["space", "horizonte", "pingpong"], ["psy", "dub", "pingpong"],
  ]) {
    const totals = []
    for (const [index, level] of AUTO_LEVEL_ORDER.entries()) {
      const settings = setLevel(setProfile(defaultFxSettings(), id), level)
      const plans = Array.from({length: 32}, (_, seed) => planRoteiro({...fixture, seed, settings}))
      const all = plans.flat()
      assert.ok(all.some(e => e.kind === signature), id + " " + level)
      assert.ok(!all.some(e => ["picote", "plateia"].includes(e.kind)))
      const limit = id === "psy" ? [1, 3, 4][index] : index + 1
      if (reply) assert.ok(plans.every(p => p.filter(e => e.kind === reply).length <= limit), id + " " + level)
      if (id === "pulse") {
        assert.ok(plans.every(p => p.filter(e => e.kind === "repete").length <= 1))
        assert.ok(all.every(e => e.kind !== "repete" || ([1, 2].includes(e.sliceBeats) && e.landMs % (4 * BEAT) === 0)))
        assert.ok(!all.some(e => ["radio", "queda", "varredura", "phaser"].includes(e.kind)))
      }
      totals.push(all.length)
    }
    // Without a tracked grid or any unfilled eligible replies, remix must not force a loop.
    if (id === "psy") {
      assert.ok(totals[0] < totals[1])
      assert.equal(totals[1], totals[2])
    } else assert.ok(totals[0] < totals[1] && totals[1] < totals[2], id + " " + totals)
  }
})

test("the Dub marker and its send open half a tracked beat before the measured stop", () => {
  // The last syllable sits a quarter beat past 32 s. The previous beat lasted
  // 500 ms, the next one lasts 400 ms, so the pickup is 125 ms before 32 s.
  const beats = Array.from({length: 280}, (_, i) => i < 64 ? i * 500 : 32_000 + (i - 64) * 400)
  const lyrics = ["dia de feira", "trago sol", "um dia vou voltar", "na beira do riacho",
    "tem café na mesa", "sombra de mangueira", "foi bom te ver aqui"].map((label, i) =>
    ({ms: 18_000 + i * 12_000, end_ms: 20_100 + i * 12_000, voice_end_ms: 20_100 + i * 12_000, gap_ms: 2500, label}))
  const settings = ["eco", "salao", "pingpong"].reduce((s, kind) => setEffect(s, kind, {cap: 0}),
    setLevel(setProfile(defaultFxSettings(), "psy"), "alta"))
  const plan = planRoteiro({lines: lyrics, bpm: 120, durationMs: 120_000, beats, settings, seed: 1})
  const dub = plan.find(m => m.kind === "dub" && m.landMs === 32_100)
  assert.equal(dub.fromMs, 31_875)
  for (const bpm of [120, 150]) {
    const spot = findSpot("dub", {positionMs: 30_500, bpm, lyrics, beatTimes: beats})
    assert.equal(spot.startMs, dub.fromMs)
    assert.equal(spot.endMs, dub.landMs)
  }
  assert.equal(findSpot("dub", {positionMs: 30_500, bpm: 120, lyrics}).startMs, 31_850)
})

test("Baixa gives one measured rest a stereo answer among short echoes, never an extra slot", () => {
  const lines = Array.from({length: 8}, (_, i) => sung(20_000 + i * 12_000, "vem dançar", 3))
  for (const seed of [1, 13]) {
    const plan = roteiro("baixa", lines, seed)
    assert.equal(plan.filter(m => m.kind === "pingpong").length, 1)
    assert.equal(plan.filter(m => m.kind === "eco").length, 3)
    const mono = tunedPlan(tuned("baixa", {pingpong: {on: false}}), lines, seed)
    assert.ok(mono.every(m => m.kind === "eco"))
  }
})

test("Média spends idle fill slots on sung answers when no instrumental can take them", () => {
  const lines = Array.from({length: 15}, (_, i) => sung(20_000 + i * 6000, "vem dançar", 3))
  const plan = tunedPlan(tuned("media", {radio: {on: false}, subida: {on: false}, queda: {on: false}}), lines, 13)
  assert.equal(plan.length, 14)
  assert.ok(plan.every(m => m.rest))
  assert.equal(tunedPlan(tuned("media", {}, {budget: 6}), lines, 13).length, 6)
})

test("Alta lets a long solo answer the opening jet after a dry phrase on the tracked grid", () => {
  const lines = [sung(20_000, "abre o fole", 0), sung(60_000, "volta o canto", 0)]
  const beats = Array.from({length: 200}, (_, i) => 120 + i * 500)
  const effects = Object.fromEntries(ONE_CLICK_FX.filter(k => !["jato", "varredura"].includes(k)).map(k => [k, {on: false}]))
  const inputs = {lines, beats, bpm: 120, durationMs: 90_000, seed: 13}
  const plan = planRoteiro({...inputs, settings: tuned("alta", effects)})
  const jet = plan.find(m => m.kind === "jato")
  const sweep = plan.find(m => m.kind === "varredura")
  assert.ok(jet && sweep)
  assert.ok(sweep.fromMs >= jet.tailMs + 8 * BEAT && sweep.tailMs <= 60000 - 4 * BEAT)
  assert.ok(beats.includes(sweep.fromMs) && beats.includes(sweep.tailMs))
  assert.equal(sweep.tailMs - sweep.fromMs, 8 * BEAT)
  assert.ok(!planRoteiro({...inputs, settings: tuned("alta", effects), markers: [section(sweep.fromMs)]})
    .some(m => m.fromMs < sweep.tailMs && m.tailMs > sweep.fromMs))
})

test("Alta alternates equally timed replies when unplayable lines split the rotation", () => {
  const lines = [2, 0, 2, 2, 0, 2].map((gap, i) => sung(20_000 + 5500 * i, "verso " + i, gap))
  const effects = Object.fromEntries(ONE_CLICK_FX.filter(k => !["eco", "pingpong"].includes(k)).map(k => [k, {on: false}]))
  const settings = tuned("alta", effects)
  const decisions = []
  const args = {settings, lines, bpm: 120, durationMs: 64_000, seed: 1}
  const moves = planRoteiro({...args, decisions})
  assert.deepEqual(moves.map(m => m.kind), ["pingpong", "eco", "pingpong", "eco"])
  assert.deepEqual(moves.map(m => [m.id, m.fromMs, m.audibleMs, m.tailMs]), [
    ["voz@0", 22_000, 23_000, 24_000], ["voz@2", 33_000, 34_000, 35_000],
    ["voz@3", 38_500, 39_500, 40_500], ["voz@5", 49_500, 50_500, 51_500],
  ])
  assert.deepEqual(moves, planRoteiro(args))
  for (const move of moves) {
    const why = decisions.find(d => d.status === "planned" && d.id === move.id)
    assert.equal(why.kind, move.kind)
    assert.deepEqual(why.alternatives.map(a => a.kind), [move.kind === "eco" ? "pingpong" : "eco"])
  }
  assert.deepEqual(planRoteiro({...args, settings: tuned("media", effects)}).map(m => m.kind),
    ["pingpong", "pingpong", "eco", "eco"])
  const mono = planRoteiro({...args, settings: setEffect(settings, "pingpong", {on: false})})
  assert.ok(mono.length > 1 && mono.every(m => m.kind === "eco"))
})

test("Alta varies successive instrumental breaks before repeating a filter", () => {
  const lines = [20_000, 40_000, 60_000].map((ms, i) => sung(ms, "verso " + i, 0))
  const effects = Object.fromEntries(ONE_CLICK_FX.filter(k => !["jato", "phaser"].includes(k)).map(k => [k, {on: false}]))
  for (const seed of [1, 2, 3, 13]) {
    const plan = tunedPlan(tuned("alta", effects), lines, seed)
    assert.deepEqual(new Set(plan.map(m => m.kind)), new Set(["jato", "phaser"]))
  }
})

test("Auto refuses a measured rest shorter than a local beat even if it fits the track BPM", () => {
  const lines = [sung(20_000, "abre a roda", 0.96)]
  const beats = Array.from({length: 100}, (_, i) => i * 520)
  for (const level of AUTO_LEVEL_ORDER) {
    const args = {lines, level, bpm: 140, durationMs: 50_000, seed: 13}
    assert.ok(planRoteiro(args).some(m => m.rest))
    assert.ok(!planRoteiro({...args, beats}).some(m => m.rest))
  }
})

test("Alta shares the fill reserve without secretly halving the requested budget", () => {
  const full = Array.from({length: 25}, (_, i) => sung(20_000 + i * 6000, "vem dançar", 3))
  const arrange = (lines, seed, settings = tuned("alta")) =>
    planRoteiro({lines, bpm: 120, durationMs: SONG_MS, settings, seed}).filter(m => !m.support)
  const two = full.filter((_, i) => i !== 5 && i !== 18)
  for (const seed of [2, 13]) {
    assert.equal(arrange(full, seed).length, 20)
    assert.equal(arrange(two, seed).length, 20)
    assert.equal(arrange(two, seed, tuned("alta", {}, {budget: 10})).length, 10)
  }
})

test("Baixa can answer a short local beat only when the whole arming window fits", () => {
  const lines = [sung(20_000, "vem dançar", 0.94)]
  const beats = Array.from({length: 140}, (_, i) => 450 * i)
  const args = {lines, beats, bpm: 120, durationMs: 60_000, level: "baixa", seed: 1}
  const [answer] = planRoteiro(args)
  assert.equal(answer?.kind, "eco")
  assert.ok(!planRoteiro({...args, settings: tuned("baixa", {}, {minGapBeats: 1.5})}).length)
  for (const level of ["media", "alta"]) assert.ok(!planRoteiro({...args, level}).some(m => m.rest))
  const slower = beats.map((at, i) => at + Math.min(4, Math.max(0, i - 42)) * 60)
  const {grid} = roteiroGrid({...args, beats: slower})
  const fits = positionMs => Boolean(findSpot("eco", {positionMs, bpm: 60000 / grid.beatMs(positionMs),
    lyrics: lines, beatTimes: slower, durationMs: args.durationMs}))
  // The engine would accept at both edges but reject inside this window.
  assert.deepEqual([18_550, 20_000, 21_550].map(fits), [true, false, true])
  assert.deepEqual(planRoteiro({...args, beats: slower}), [])
})

test("the pauta counts to the audible return for both a hand and Auto, not to capture", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  for (const moveId of [null, "voz@1"]) {
    const eco = {moveId, kind: "eco", startMs: 9000, landMs: 9500, endMs: 9500, state: "on",
      plan: {repeats: [{atMs: 10_500}], tailEndMs: 12_000}}
    const chip = positionMs => pautaItems({live: {eco}, positionMs, bpm: 120}).items[0]
    assert.equal(chip(9500).state, "armed")
    assert.equal(chip(9500).beatsLeft, 2)
    assert.equal(chip(10_500).state, "on")
    assert.equal(chip(10_500).x0, 2 / 18)
    assert.equal(chip(11_900).state, "on")
  }
})

test("each profile can answer plentiful safe opportunities more often as density rises", () => {
  const lines = Array.from({length: 25}, (_, i) => sung(20_000 + i * 6000, "vem dançar", 3))
  for (const profile of ["roots", "voice", "pulse", "space", "psy"]) {
    const counts = AUTO_LEVEL_ORDER.map(level => planRoteiro({lines, bpm: 120, durationMs: SONG_MS,
      settings: {profile, level}, seed: 2}).length)
    assert.ok(counts[0] <= 4 && counts[1] >= 5 && counts[2] > counts[1], profile + " " + counts)
  }
})

test("Raiz on Baixa saves its one Eco for the better measured pause across seeds", () => {
  const lines = [sung(20_000, "abriu o dia", 3), sung(26_000, "virou a noite", 3.5)]
  for (let seed = 1; seed <= 32; seed++) {
    const moves = planRoteiro({lines, bpm: 120, durationMs: 40_000, seed, settings: {profile: "roots", level: "baixa"}})
    assert.deepEqual(moves.map(m => [m.kind, m.landMs]), [["eco", 29_000]])
  }
})

test("a tracked instrumental fill can take one whole bar and leave the next vocal a beat of space", () => {
  const beats = Array.from({length: 160}, (_, i) => 120 + i * 500 + Math.max(0, i - 64) * 10)
  const effects = Object.fromEntries(ONE_CLICK_FX.filter(k => k !== "phaser").map(k => [k, {on: false}]))
  for (const level of ["media", "alta"]) {
    const settings = tuned(level, effects)
    const plan = (back, extra = {}) => planRoteiro({settings, beats, bpm: 120, durationMs: 60_000, seed: 1,
      lines: [sung(28_500, "abre o salão", 0), sung(back, "chegou a festa", 0)], ...extra})
    const start = beats[64], end = beats[68], back = beats[69]
    assert.deepEqual(plan(back).map(m => [m.kind, m.fromMs, m.tailMs]), [["phaser", start, end]])
    assert.deepEqual(plan(back - 1), [], "the full local beat must remain dry")
    assert.deepEqual(plan(back, {markers: [section(start)]}), [], "a marked chorus is protected")
    assert.deepEqual(plan(back, {beats: beats.slice(0, 68)}), [], "no extrapolation past the last measured beat")
    assert.deepEqual(plan(back, {beats: null}), [], "no short fallback on an estimated grid")
  }
})
