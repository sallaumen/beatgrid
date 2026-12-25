// Source positions stay on the waveform. Countdown values belong to the room.
export function listeningMs(deck, sourceMs) {
  const rate = deck.playbackRate ?? deck.el.playbackRate
  return sourceMs / (Number.isFinite(rate) && rate > 0 ? rate : 1)
}

// The reserved exit is in source time. The DJ needs listening time at the current playback rate.
export function passageClock(choice, deck, contextState) {
  switch (choice.phase) {
    case "missed": return {text: "Ponto do ensaio já passou"}
    case "failed": return {text: "Entrada indisponível"}
    case "starting": return {text: "Preparando a entrada"}
  }
  if (contextState !== "running" || !deck.audible() || (!deck.entry && !deck.ready())) {
    return {text: "Aguardando o áudio do deck " + choice.pair.from.toUpperCase()}
  }
  const armed = choice.phase === "armed"
  const remaining = listeningMs(deck, choice.exitMs - deck.positionMs())
  if (remaining <= 0) {
    return {text: armed ? "Ponto ensaiado · aguarda confirmação" : "No ponto ensaiado"}
  }
  const time = countdownTime(remaining)
  const label = armed ? "Ponto ensaiado em" : "Na pista em"
  return {label, time, text: armed ? "Ponto em " + time + " · aguarda confirmação" : label + " " + time}
}

export function countdownTime(remaining) {
  const seconds = Math.ceil(remaining / 1000)
  return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0")
}

// What the DJ reads while waiting: the mixer card and the trip screen show the same
// words. `color` is an urgency, "" when there is none. `startsIn` is the listening time until
// the next song sounds, only when AUTO is sure to play it then.
export function boothCountdown({hint, engine, roomMissing, snapshot}) {
  const passage = engine.passage()
  if (passage) {
    if (roomMissing) return {text: "Passagem guardada · escolha a saída da pista", color: ""}
    const clock = passageClock(passage, engine.decks[passage.pair.from], engine.ctx.state)
    return {...clock, color: ""}
  }
  const snap = snapshot || engine.snapshot()
  // O silêncio do agradecimento vem ANTES de tudo: não há hint nem
  // deck tocando aqui — e é exatamente isso que a tela deve dizer.
  if (snap.waitingForNext || (snap.breather?.remainingMs === 0 && !snap.hintReady)) {
    return {text: "Carregando a próxima faixa…", color: "#ffb020"}
  }
  if (snap.breatherTail) return {text: "Fim da faixa · respiro a seguir", color: "#ffb020"}
  const sure = snap.auto && snap.hintReady && !roomMissing
  if (snap.breather) {
    const s = Math.ceil(snap.breather.remainingMs / 1000)
    return {text: `Respiro · próxima em ${s}s`, color: "#ffb020", startsIn: sure ? snap.breather.remainingMs : null}
  }
  const active = snap.activeDeck
  if (!hint || !active || !snap[active].playing) return {text: "—", color: ""}
  if (!snap.auto) return {text: "manual", color: ""}
  if (engine.decks[active].loop.on) return {text: "Loop ligado · a troca espera", color: ""}
  // Entrada SEQ: não há blend planejado — a faixa toca até o fim e
  // corta. Dizer QUANDO, em vez de um "—" mudo.
  if (!hint.transition) {
    const left = listeningMs(engine.decks[active], snap[active].durMs - snap[active].posMs)
    return {
      text: left > 0 ? `Corte no fim em ${countdownTime(left)}` : "Corte no fim",
      color: left <= 10_000 ? "#ffb020" : "",
      startsIn: sure ? left : null,
    }
  }
  // O deck da próxima ainda não está pronto: o AUTO não vai disparar
  // o blend — avisar em vez de prometer um countdown que não vale.
  if (!snap.hintReady) return {text: "Carregando o outro deck…", color: "#ffb020"}
  // A verdade do ENGINE (re-clamp + adiamentos), não o número do
  // servidor — os dois divergem em arquivos com duração VBR mentirosa.
  const fireMs = engine.firePointMs()
  if (!Number.isFinite(fireMs)) return {text: "Aguardando o fim", color: ""}
  const remaining = listeningMs(engine.decks[active], fireMs - snap[active].posMs)
  // Fronteira de respiro: a música vai até o FIM e a pista agradece —
  // o countdown avisa o caráter da chegada, não só o quando.
  if (hint.transition["breather"]) {
    return {
      text: remaining > 0 ? `Respiro em ${countdownTime(remaining)}` : "Respiro",
      color: "#ffb020",
      afterBreather: sure,
    }
  }
  return {
    text: remaining > 0 ? `em ${countdownTime(remaining)}` : "agora",
    color: remaining <= 10_000 ? "#ff5d6c" : remaining <= 30_000 ? "#ffb020" : "",
    startsIn: sure ? remaining : null,
  }
}

// The request card (arrival.js) answers "when does it play?" from the countdown above. It has
// no number when another song is next, or when nothing guarantees the moment.
export function requestClock({startsIn, afterBreather}, next, id) {
  if (!id || next?.track?.id !== id) return ""
  if (afterBreather) return "Toca depois do respiro"
  return startsIn > 0 && Number.isFinite(startsIn) ? "Toca em " + countdownTime(startsIn) : ""
}
