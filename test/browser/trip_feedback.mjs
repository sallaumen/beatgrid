// Read-only browser regression: refusal feedback must reach the modal's top layer.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
const require = createRequire(import.meta.url);
const engines = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await engines[engine].launch();

try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 }, reducedMotion: 'reduce' });
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.locator('#dj-trip-toggle').focus();
  await page.locator('#dj-trip-toggle').press('Enter');
  await page.locator('#dj-trip[open]').waitFor();
  await page.evaluate(() => document.fonts.ready);
  await page.waitForFunction(() => document.getElementById('trip-next').textContent === 'Sem próxima armada');
  const geometry = () => page.evaluate(() => ['trip-title', 'trip-countdown'].map(id => {
    const {x, y, width, height} = document.getElementById(id).getBoundingClientRect();
    return [x, y, width, height];
  }));
  const before = await geometry();
  await page.keyboard.press('x');
  const tripToast = page.locator('#dj-trip #trip-toast[role=status][aria-live=polite][aria-atomic=true]');
  await tripToast.waitFor({ state: 'attached', timeout: 3000 });
  await page.waitForFunction(() => {
    const el = document.getElementById('trip-toast');
    return el.dataset.show === 'true' && el.textContent === 'nada para cancelar' &&
      getComputedStyle(el).opacity === '1';
  }, null, { timeout: 3000 });
  assert.deepEqual(await geometry(), before, 'Feedback must not displace track identity or countdown');
  assert.equal(await page.locator('#dj-toast').textContent(), '', 'The inert console must not announce the same action');
  assert.equal(await tripToast.evaluate(el => getComputedStyle(el).transitionDuration), '0s');

  // Clicking another action uses the same feedback destination and restarts the timer.
  await page.locator('#dj-trip [data-trip=fire]').click();
  await page.waitForFunction(() => document.getElementById('trip-toast').textContent === 'sem próxima armada para disparar');
  await page.waitForFunction(() => document.getElementById('trip-toast').dataset.show === 'false');

  // After closing the dialog, the same shortcut once again announces in the console.
  await page.keyboard.press('Escape');
  await page.keyboard.press('x');
  const consoleToast = page.locator('#dj-toast[role=status][aria-live=polite][aria-atomic=true]');
  await consoleToast.waitFor({ state: 'attached' });
  await page.waitForFunction(() => {
    const el = document.getElementById('dj-toast');
    return el.dataset.show === 'true' && el.textContent === 'nada para cancelar';
  });
  assert.equal((await tripToast.textContent()).trim(), '');
  console.log(engine, 'modal and console feedback: single live destination, visible refusal, reduced motion, timeout');
  await page.close();
} finally {
  await browser.close();
}
