// Exercise the actual disclosure, keyboard and docking behavior on the running booth.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch();

try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  const open = page.locator('#dj-tools > details[open]');
  const scratch = page.locator('#dj-details-scratch > summary');
  const transitions = page.locator('#dj-details-trans > summary');
  const duration = page.locator('#dj-tlen');

  assert.equal(await open.count(), 0);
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

  const rehearsal = page.locator('#dj-rehearsal > button');
  const dialog = page.locator('#dj-rehearse-dialog');
  await transitions.click();
  await rehearsal.click();
  await dialog.waitFor();
  await page.keyboard.press('Escape');
  await dialog.waitFor({ state: 'hidden' });
  assert.ok(await rehearsal.evaluate(el => el === document.activeElement));

  await page.setViewportSize({ width: 2560, height: 1080 });
  await duration.waitFor();
  await scratch.click();
  await page.locator('#dj-scratch-pad').waitFor();
  assert.ok(await open.evaluate(el => {
    const bar = el.parentElement.getBoundingClientRect();
    const content = el.querySelector('.dj-tool-body').getBoundingClientRect();
    return content.top >= bar.top && content.bottom <= bar.bottom + 1;
  }), 'The active tool must fit inside the wide workbench');
  await transitions.click();
  await rehearsal.click();
  await dialog.waitFor();
  await page.keyboard.press('Escape');
  await page.locator('#dj-rehearse-dialog').waitFor({ state: 'hidden' });
  assert.ok(await rehearsal.evaluate(el => el === document.activeElement));
  console.log(engine, 'tool switching, range Escape, focus return, outside click and wide docking passed');
} finally {
  await browser.close();
}
