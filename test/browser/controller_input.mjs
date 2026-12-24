// The hardware controller, driven through the same window events the MIDI hook sends.
export const midi = (page, action) => page.evaluate(
  detail => window.dispatchEvent(new CustomEvent("dj:midi", {detail})), action)

export const cursorTrack = page => page.evaluate(
  () => [...document.querySelectorAll("[data-dj-entry]")].find(row => row.style.outline)?.dataset.trackId ?? null)

// Sampler pad 1 is the Biblioteca, 2 the Fila; browse turns until the cursor is on the track.
export async function loadWithController(page, {list, track, deck}) {
  await midi(page, {type: "focus", index: list === "biblioteca" ? 1 : 2, pressed: true})
  await page.waitForFunction(tab => document.querySelector("#dj-console").dataset.railTab === tab, list)
  for (let turns = 0; await cursorTrack(page) !== track; turns++) {
    if (turns > 40) throw new Error(`browse never reached track ${track}`)
    await midi(page, {type: "browse", delta: 1})
  }
  await midi(page, {type: `load_${deck}`, pressed: true})
}
