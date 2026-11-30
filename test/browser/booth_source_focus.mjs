// Read-only browser gate for switching workspaces on the live DJ booth.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const engine = process.env.BEATGRID_BROWSER || 'chromium';
const browsers = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const url = new URL('/discotecagem', process.env.BEATGRID_URL || 'http://127.0.0.1:4003');
const browser = await browsers[engine].launch();

try {
  for (const [width, height] of [[1024, 576], [1280, 720], [2560, 1080]]) {
    const page = await browser.newPage({ viewport: { width, height }, reducedMotion: 'reduce' });
    page.setDefaultTimeout(5000);
    await page.goto(url.href);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    const sources = page.locator('#dj-source-focus');
    const desk = page.locator('#dj-mix-focus');
    const query = page.locator('#dj-lib-query');
    const selected = page.locator('#dj-booth[data-source-focus=true]');
    const audio = await page.locator('#dj-audio-a').elementHandle();
    await sources.click();
    await selected.waitFor();
    assert.ok(await query.evaluate(el => el === document.activeElement));
    assert.ok(await page.locator('#dj-play-a').isVisible() && await page.locator('#dj-xfader').isVisible());
    assert.equal(await page.locator('#dj-jog-a').isVisible(), false);
    assert.ok((await page.locator('#dj-lib-list').boundingBox()).height >= height * .52);
    assert.deepEqual(await page.evaluate(() => [document.documentElement.scrollWidth, document.documentElement.scrollHeight]), [width, height]);

    await query.fill('zzz-sem-gravacao');
    await page.locator('#dj-lib-clear').waitFor();
    await desk.click();
    await page.keyboard.press('/');
    assert.equal(await query.inputValue(), 'zzz-sem-gravacao');
    await query.press('Escape');
    await page.locator('#dj-lib-clear').waitFor({ state: 'hidden' });
    assert.ok(await selected.isVisible());
    assert.equal(await query.inputValue(), '');
    await query.press('Escape');
    await selected.waitFor({ state: 'hidden' });
    assert.equal(await sources.getAttribute('aria-pressed'), 'false');
    assert.ok(await sources.evaluate(el => el === document.activeElement));
    assert.ok(await audio.evaluate(el => el === document.getElementById('dj-audio-a')));

    if (width === 1280) {
      const scratch = page.locator('#dj-details-scratch > summary');
      await scratch.press('Enter');
      await page.locator('#dj-scratch-pad').waitFor();
      await page.keyboard.press('/');
      await selected.waitFor();
      await page.keyboard.press('Escape');
      await selected.waitFor({ state: 'hidden' });
      assert.ok(await sources.evaluate(el => el === document.activeElement));
    }

    await sources.click();
    await page.evaluate(() => window.dispatchEvent(new CustomEvent('dj:midi', { detail: { type: 'focus', index: 4, pressed: true } })));
    await selected.waitFor({ state: 'hidden' });
    await page.locator('#dj-details-trans[open] .dj-tool-body').waitFor();
    await page.close();
    console.log(engine, width, height, 'source workspace, transport, search, focus and controller handoff passed');
  }
} finally {
  await browser.close();
}
