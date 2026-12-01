// Exercise the Passagem on the running booth: docked tabs under the mixer on a
// notebook, and the floating workbench a window too short for the columns falls back to.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch();

try {
  const page = await browser.newPage({ viewport: { width: 1512, height: 860 } });
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const open = page.locator('#dj-tools > details[open]');
  const openId = () => open.evaluate(el => el.id);
  const scratch = page.locator('#dj-details-scratch > summary');
  const transitions = page.locator('#dj-details-trans > summary');
  const duration = page.locator('#dj-tlen');
  const rehearsal = page.locator('#dj-rehearsal > button');
  const dialog = page.locator('#dj-rehearse-dialog');

  // Docked: Transições is open from the start and one tool is always showing.
  assert.equal(await openId(), 'dj-details-trans');
  assert.ok(await page.locator('#dj-tools').evaluate(bar => {
    const tools = bar.getBoundingClientRect();
    const mixer = document.getElementById('dj-mixer').getBoundingClientRect();
    return tools.top >= mixer.bottom && tools.left < mixer.right && tools.right > mixer.left;
  }), 'The Passagem stands under the mixer');
  await scratch.press('Enter');
  await page.locator('#dj-scratch-pad').waitFor();
  assert.equal(await openId(), 'dj-details-scratch', 'Opening Scratch puts Transições away');
  await scratch.click();
  assert.equal(await openId(), 'dj-details-scratch', 'Clicking the open tab keeps it open');
  await transitions.click();
  await duration.press('Escape');
  assert.equal(await openId(), 'dj-details-trans', 'Escape leaves a docked tool open');
  await page.locator('#dj-deck-a').click({ position: { x: 5, y: 5 } });
  assert.equal(await openId(), 'dj-details-trans', 'A click on a deck leaves a docked tool open');
  assert.ok(await open.evaluate(el => {
    const bar = el.parentElement.getBoundingClientRect();
    const content = el.querySelector('.dj-tool-body').getBoundingClientRect();
    return content.top >= bar.top && content.bottom <= bar.bottom + 1;
  }), 'The open tool fits inside the Passagem');
  await rehearsal.click();
  await dialog.waitFor();
  await page.keyboard.press('Escape');
  await dialog.waitFor({ state: 'hidden' });
  assert.ok(await rehearsal.evaluate(el => el === document.activeElement));

  // Too short for the columns: the tools float and close on Escape or an outside click.
  await page.setViewportSize({ width: 1280, height: 560 });
  await open.waitFor({ state: 'hidden' });
  await scratch.press('Enter');
  await page.locator('#dj-scratch-pad').waitFor();
  await page.keyboard.press('Tab');
  await page.keyboard.press('Escape');
  await open.waitFor({ state: 'hidden' });
  assert.ok(await scratch.evaluate(el => el === document.activeElement));
  await transitions.click();
  await duration.press('Escape');
  await open.waitFor({ state: 'hidden' });
  assert.ok(await transitions.evaluate(el => el === document.activeElement));
  await page.locator('#dj-details-midi > summary').click();
  await page.locator('#dj-deck-a').click({ position: { x: 5, y: 5 } });
  await open.waitFor({ state: 'hidden' });
  await transitions.click();
  await rehearsal.click();
  await dialog.waitFor();
  await page.keyboard.press('Escape');
  await dialog.waitFor({ state: 'hidden' });
  assert.ok(await rehearsal.evaluate(el => el === document.activeElement));
  console.log(engine, 'docked Passagem tabs, floating tools on a short window, Escape, focus return and outside click passed');
} finally {
  await browser.close();
}
