// What a failed browser check prints, so a CI failure explains itself: console
// errors and warnings, uncaught page errors, failed requests and HTTP errors.
export function watchPage(page) {
  const seen = []
  page.on("console", message => {
    if (["error", "warning"].includes(message.type())) seen.push(`console.${message.type()}: ${message.text()}`)
  })
  page.on("pageerror", error => seen.push(`pageerror: ${error.message}`))
  page.on("requestfailed", request => seen.push(`requestfailed: ${request.url()} (${request.failure()?.errorText})`))
  page.on("response", response => {
    if (response.status() >= 400) seen.push(`http ${response.status()}: ${response.url()}`)
  })
  return () => `--- browser diagnostics (${seen.length}) ---\n${seen.slice(-40).join("\n")}`
}

// Loads a library track onto a deck. In the booth's Mesa view the crates live
// behind Faixas, so the load goes through Faixas and comes back to Mesa.
export async function loadFromLibrary(page, trackId, deck) {
  const button = page.locator(`#dj-library-track-${trackId} button[phx-value-deck=${deck}]`)
  const hidden = !(await button.isVisible())
  if (hidden) await page.locator("#dj-source-focus").click()
  await button.click()
  if (hidden) await page.locator("#dj-mix-focus").click()
}
