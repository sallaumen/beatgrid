// System aliases can move to another speaker before devicechange is delivered.
const isAlias = id => id === "default" || id === "communications"

export function separateOutputs(mainId, phonesId, outputs) {
  const main = outputs.find(device => device.deviceId === (mainId || "default"))
  const phones = outputs.find(device => device.deviceId === phonesId)
  if (!main || !phones || isAlias(phonesId) || main.deviceId === phonesId) return false
  return !isAlias(main.deviceId) || Boolean(main.groupId && phones.groupId && main.groupId !== phones.groupId)
}

export function headphoneOutput(mainId, choice, outputs) {
  let id = choice
  if (isAlias(choice)) {
    const group = outputs.find(device => device.deviceId === choice)?.groupId
    if (!group) return null
    const matches = outputs.filter(device => !isAlias(device.deviceId) && device.groupId === group)
    if (matches.length !== 1) return null
    id = matches[0].deviceId
  }
  return separateOutputs(mainId, id, outputs) ? id : null
}

// The caller serializes sink changes and revalidates the route after each
// browser promise. A rejected switch may still leave the previous sink active.
export async function activateHeadphones(audio, stream, device, previous, allowed) {
  const choices = previous && previous !== device ? [device, previous] : [device]
  for (const id of choices) {
    if (!allowed(id)) continue
    try {
      if (audio.sinkId !== id) await audio.setSinkId(id)
      // The browser can already report a fallback sink before devicechange updates the list.
      if (audio.sinkId !== id || !allowed(id)) continue
      audio.srcObject = stream
      await audio.play()
      if (audio.sinkId === id && allowed(id)) return id
    } catch {
      // A device, permission or play failure can still leave a safe fallback.
    }
    audio.pause()
    audio.srcObject = null
  }
  return null
}

export async function unlockOutputNames(devices) {
  let timeout
  try {
    // Permission can arrive after enumeration has already continued.
    const probe = devices.getUserMedia({audio: true}).then(stream => {
      for (const track of stream.getTracks()) track.stop()
    })
    await Promise.race([probe, new Promise(resolve => { timeout = setTimeout(resolve, 3000) })])
  } catch {
    // Device enumeration can continue without permission.
  } finally {
    clearTimeout(timeout)
  }
}

// A named room can disappear while AudioContext keeps its sinkId. An inventory
// or a returning device cannot grant permission to resume a different room.
export function watchRoomOutput(ctx, available) {
  let devices = [], known = null, missing = null, version = 0
  const current = () => ctx.sinkId === "default" ? "" : ctx.sinkId || ""
  const named = id => id && !isAlias(id) ? devices.find(d => d.deviceId === id) ?? null : null

  function interrupt() {
    if (!known) return
    version++
    if (missing) return
    missing = known
    available(false)
  }

  return {
    get missing() { return missing },
    choice() { return ++version },
    interrupt,
    observe(next) {
      if (typeof ctx.setSinkId !== "function") return
      devices = next
      if (!missing && known && (known.deviceId !== current() || !named(known.deviceId))) interrupt()
      if (!missing) known = named(current())
    },
    async selected(id, request) {
      if (request !== version || id !== current()) return false
      if (missing) {
        if (id && !devices.some(d => d.deviceId === id)) return false
        try {
          if (ctx.state !== "running") await ctx.resume()
        } catch {
          return false
        }
        if (request !== version || id !== current() || ctx.state !== "running" ||
            (id && !devices.some(d => d.deviceId === id))) return false
        missing = null
        available(true)
      }
      known = named(id)
      return true
    }
  }
}

const QUAD_COPY = channels => `saída com ${channels} canais — som na 1/2, fone na 3/4 (a saída de fone da controladora)`
const STEREO_COPY = "saída estéreo — em “Listar saídas”, mova a mesa para a controladora ou ligue um fone avulso"

// The booth's two ways out, and their panel in Controladora & fone. The room output
// moves the whole desk (ctx.setSinkId); on a four-channel controller the phones ride
// channels 3/4, otherwise a second device may play the cue bus. Every browser promise
// here can settle after a newer choice, so the latest version decides, never the last
// promise to arrive.
export function mountOutputs({doc, engine, devices = navigator.mediaDevices, onRoom, stopRehearsal, log, notice}) {
  const byId = id => doc.getElementById(id)
  const {ctx} = engine, cueAudio = byId("dj-cue-audio")
  const events = new AbortController(), {signal} = events
  let outputs = [], confirmed = null, moving = false, routeVersion = 0, listVersion = 0
  let routing = Promise.resolve()

  const quad = () => engine.cueMode().mode === "quad"
  const mainSink = () => {
    const id = ctx.sinkId
    return id === "default" ? "" : id || ""
  }

  const room = watchRoomOutput(ctx, available => {
    onRoom(available)
    if (available) return
    disconnect(true)
    notice("Saída da pista interrompida. Escolha onde retomar em Controladora & fone.")
  })
  signal.addEventListener("abort", () => room.choice(), {once: true})

  function disconnect(keepChoice = false) {
    if (!keepChoice) confirmed = null
    stopRehearsal()
    routeVersion++
    cueAudio.pause()
    cueAudio.srcObject = null
  }

  function checkPhones() {
    const select = byId("dj-cue-device")
    if (!select.value || separateOutputs(ctx.sinkId, select.value, outputs)) return
    disconnect()
    select.value = ""
    log("Fone avulso desligado. Escolha duas saídas de áudio distintas e identificadas.")
  }

  function routePhones(select) {
    if (room.missing) return
    const main = ctx.sinkId
    let device = headphoneOutput(main, select.value, outputs)
    if (select.value && !device) {
      device = headphoneOutput(main, confirmed, outputs)
      select.value = device || ""
      notice("Escolha o fone pelo nome, em uma saída separada da pista.")
      if (device && !cueAudio.paused && cueAudio.srcObject && cueAudio.sinkId === device) return
    }
    disconnect(Boolean(device))
    if (!device || moving || quad()) return
    select.value = device
    const version = routeVersion
    // Drivers may finish a sink switch after a second selection. Switch
    // in order, with the cue bus muted until the latest sink is ready.
    routing = routing.then(async () => {
      if (version !== routeVersion) return
      const allowed = id => version === routeVersion && !moving && !room.missing && !quad() &&
        separateOutputs(ctx.sinkId, id, outputs)
      const actual = await activateHeadphones(cueAudio, engine.cueStream(), device, confirmed, allowed)
      if (version !== routeVersion) return
      confirmed = actual
      select.value = actual || ""
      if (actual === device) log("fone ativo na saída escolhida")
      else if (actual) notice("A troca falhou. O fone voltou à saída anterior.")
      else notice("Não foi possível ativar a saída do fone.")
    })
  }

  function fillDevices(select, list, placeholder) {
    const selected = select.value
    select.innerHTML = ""
    const none = doc.createElement("option")
    none.value = ""
    none.textContent = placeholder
    select.appendChild(none)
    for (const device of list) {
      const option = doc.createElement("option")
      option.value = device.deviceId
      option.textContent = device.label || `Saída ${select.children.length}`
      select.appendChild(option)
    }
    if (list.some(device => device.deviceId === selected)) select.value = selected
    else if (selected && select.id === "dj-cue-device") disconnect()
  }

  function paintRoom(main) {
    fillDevices(main, outputs.filter(device => device.deviceId !== "default"), "Padrão do sistema")
    const lost = room.missing, feedback = byId("dj-out-recovery")
    let message = ""
    if (lost) {
      const name = lost.label || "A saída anterior"
      message = outputs.some(device => device.deviceId === lost.deviceId)
        ? name + " está na lista. Escolha a saída da pista para retomar."
        : name + " está indisponível. Escolha a saída da pista para retomar."
      const prompt = doc.createElement("option")
      prompt.textContent = "Escolha a saída da pista"
      prompt.disabled = true
      main.appendChild(prompt)
      main.selectedIndex = main.children.length - 1
    } else main.value = mainSink()
    if (feedback.textContent !== message) feedback.textContent = message
  }

  async function refreshDevices(announce) {
    const version = ++listVersion
    let found = [], listed = false
    try {
      found = (await devices.enumerateDevices()).filter(device => device.kind === "audiooutput" && device.deviceId)
      listed = true
    } catch {
      // the list stays empty and the DJ is told below
    }
    if (version !== listVersion || signal.aborted) return
    outputs = found
    const main = byId("dj-out-device"), phones = byId("dj-cue-device")
    if (listed && !moving) room.observe(outputs)
    const lost = room.missing, previous = confirmed
    if (!lost && previous && !separateOutputs(ctx.sinkId, previous, outputs)) confirmed = null
    if (!lost && confirmed && phones.value && !outputs.some(device => device.deviceId === phones.value)) {
      phones.value = previous
      notice("A nova saída ficou indisponível. Tentando o fone anterior.")
    }
    if (!lost) checkPhones()
    paintRoom(main)
    main.disabled = typeof ctx.setSinkId !== "function" || moving
    if (main.disabled && !moving && !quad()) {
      byId("dj-cue-mode").textContent = "Para usar a controladora, escolha a saída principal nos ajustes de som do sistema."
    }
    if (!lost || listed) fillDevices(phones, outputs, "— saída do fone —")
    phones.disabled = Boolean(lost || moving)
    if (!phones.disabled && phones.value && !cueAudio.srcObject) routePhones(phones)
    for (const id of ["dj-out-device", "dj-out-device-label"]) byId(id).classList.toggle("hidden", !outputs.length && !lost)
    for (const id of ["dj-cue-device", "dj-cue-device-label"]) byId(id).classList.toggle("hidden", !outputs.length || quad())
    if (!announce) return
    if (!outputs.length) log("nenhuma saída listável — permita o microfone para liberar a lista")
    else log(outputs.length === 1 ? "1 saída de áudio encontrada" : `${outputs.length} saídas de áudio encontradas`)
  }

  function devicesChanged(event) {
    stopRehearsal()
    if (!listVersion || (event.type === "sinkchange" && moving)) return
    if (event.type === "devicechange" && ["suspended", "interrupted"].includes(ctx.state) && engine.sessionDeck()) {
      room.interrupt()
    }
    // Mute now and revalidate the previous sink against the next inventory.
    disconnect(true)
    outputs = []
    refreshDevices(false)
  }

  async function moveRoom(select) {
    if (select.disabled) return
    const phones = byId("dj-cue-device")
    const destination = select.value, request = room.choice()
    stopRehearsal()
    moving = true
    select.disabled = true
    phones.disabled = true
    // Keep the proven selection until the browser accepts the move.
    if (phones.value && (phones.value !== confirmed || !separateOutputs(select.value, phones.value, outputs))) {
      disconnect(true)
    }
    let moved
    try {
      moved = await engine.setOutputDevice(destination)
    } catch {
      notice("Não foi possível mover a mesa para essa saída.")
    } finally {
      moving = false
      select.disabled = false
      phones.disabled = Boolean(room.missing)
    }
    if (signal.aborted) return
    if (room.missing) paintRoom(select)
    if (moved) {
      const restored = await room.selected(destination, request)
      if (signal.aborted) return
      if (restored) log(moved.mode === "quad" ? "mesa na nova saída — fone pelos canais 3/4" : "mesa na nova saída (estéreo)")
      else if (room.missing && !moving && mainSink() === destination) {
        notice("A pista continua interrompida. Tente de novo ou escolha outra saída.")
      }
    }
    if (!moving) await refreshDevices(false)
  }

  // On four channels the cue already leaves on 3/4: the separate phones are switched
  // off and hidden, so the cue never doubles or leaks into a device's main channels.
  function cueMode({mode, maxChannels}) {
    byId("dj-cue-mode").textContent = mode === "quad" ? QUAD_COPY(maxChannels) : STEREO_COPY
    const select = byId("dj-cue-device"), label = byId("dj-cue-device-label")
    if (mode === "quad") {
      select.classList.add("hidden")
      label.classList.add("hidden")
      disconnect()
      select.value = ""
    } else if (outputs.length) {
      select.classList.remove("hidden")
      label.classList.remove("hidden")
    }
  }

  byId("dj-cue-pick").addEventListener("click", async () => {
    if (!devices?.enumerateDevices) {
      log("este navegador não expõe as saídas de áudio")
      return
    }
    await unlockOutputNames(devices)
    if (!signal.aborted) await refreshDevices(true)
  }, {signal})
  devices?.addEventListener("devicechange", devicesChanged, {signal})
  ctx.addEventListener("sinkchange", devicesChanged, {signal})
  ctx.addEventListener("error", event => {
    if (moving) return
    room.interrupt()
    if (room.missing) devicesChanged(event)
  }, {signal})
  byId("dj-out-device").addEventListener("change", event => moveRoom(event.currentTarget), {signal})
  byId("dj-cue-device").addEventListener("change", event => routePhones(event.target), {signal})
  cueMode(engine.cueMode())

  return {
    // The room went silent and waits for the DJ to choose where to resume.
    get roomMissing() { return room.missing },
    phonesReady() {
      if (moving || room.missing) return false
      if (quad()) return true
      const device = byId("dj-cue-device").value
      return !!device && cueAudio.sinkId === device && !cueAudio.paused && cueAudio.srcObject === engine.cueStream() &&
        separateOutputs(ctx.sinkId, device, outputs)
    },
    cueMode,
    destroy() {
      events.abort()
      disconnect()
    }
  }
}
