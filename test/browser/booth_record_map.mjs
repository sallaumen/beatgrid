// A pointer seek can rebuffer audio and drop native focus before the next key.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const browsers = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const browser = await browsers[process.env.BEATGRID_BROWSER || 'chromium'].launch();
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
  await page.goto(url.href);
  await page.locator('[data-phx-main].phx-connected').waitFor();
  await page.locator('#dj-source-focus').click();
  const load = page.locator('#dj-lib-list [phx-value-deck=a]').first();
  assert.ok(await load.count(), 'This check needs a local audio track in the library');
  await load.click();
  const range = page.getByRole('slider', {name: 'Posição na faixa inteira do deck A'});
  await page.waitForFunction(() => !document.querySelector('#dj-strip-a input').disabled);
  const rect = await range.boundingBox();
  const fader = page.locator('#dj-xfader');
  const before = await fader.inputValue();
  await range.click({ position: { x: rect.width * .65, y: rect.height / 2 } });
  await page.waitForFunction(() => {
    const audio = document.querySelector('#dj-audio-a');
    return !audio.seeking && audio.readyState >= 3 && audio.currentTime > audio.duration * .55;
  });
  const audio = page.locator('#dj-audio-a');
  const position = await audio.evaluate(el => el.currentTime);
  assert.ok(await range.evaluate(el => document.activeElement === el));
  await page.keyboard.press('ArrowRight');
  await page.waitForFunction(t => Math.abs(document.querySelector('#dj-audio-a').currentTime - t - 1) < .1, position);
  assert.equal(await fader.inputValue(), before);
  assert.ok(await audio.evaluate(el => el.paused));
} finally {
  await browser.close();
}
