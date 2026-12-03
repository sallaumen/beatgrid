// Auto for both decks, driven the way the DJ does it: FX Auto in the header and the bandeja.
export async function autoLevel(page, level) {
  const toggle = page.locator("#dj-fxsheet-toggle")
  if ((await toggle.getAttribute("aria-expanded")) !== "true") await toggle.click()
  await page.locator(`#dj-fxsheet [data-level="${level}"]`).click()
  await page.locator("#dj-fxsheet [data-sheet-close]").click()
}

export async function autoOn(page, on = true) {
  const button = page.locator("#dj-fxauto")
  if ((await button.getAttribute("aria-pressed")) !== String(on)) await button.click()
}

// The level the header names ("Média", "Alta*" once the DJ tuned it).
export const levelShown = page => page.locator("#dj-fxsheet-toggle [data-fxauto-level]").innerText()
