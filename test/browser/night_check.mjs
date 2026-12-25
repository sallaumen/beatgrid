// Start with night_check.exs: one set ready for the night, one with a missing file.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import { muteSpeakers } from './mute_speakers.mjs';

const { webkit } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [base, ready, broken] = process.argv.slice(2);
const evidence = process.env.BEATGRID_EVIDENCE_DIR;
const browser = await webkit.launch();
try {
  for (const [width, height] of [[1280, 720], [375, 812]]) {
    const page = await browser.newPage({ viewport: { width, height } });
    page.setDefaultTimeout(30_000);
    await page.addInitScript(muteSpeakers);
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    const shot = name => evidence && page.screenshot({ path: join(evidence, `night-check-${width}-${name}.png`) });
    const verdict = state => page.locator(`#night-verdict[data-state=${state}]`);

    await page.goto(`${base}/vistoria?set=${broken}`);
    await page.locator('[data-phx-main].phx-connected').waitFor();
    await shot('before');

    // By keyboard alone, and the button keeps the focus while it works.
    await page.locator('#night-set').focus();
    await page.locator('#night-run').press('Enter');
    await verdict('stop').waitFor();
    assert.equal(await page.evaluate(() => document.activeElement.id), 'night-run');
    assert.equal(await page.locator('#night-checks > li').first().getAttribute('id'), 'check-files');
    await shot('stop');

    const over = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    assert(over <= 0, `the page must fit ${width}px, over by ${over}`);
    const small = await page.locator('#night-workspace').locator('a, button, summary').evaluateAll((controls, floor) =>
      controls.filter(c => c.getClientRects().length && c.getBoundingClientRect().height < floor).map(c => c.innerText), width < 640 ? 44 : 32);
    assert.deepEqual(small, []);

    // Another set: the old verdict is gone before anything new is claimed.
    await page.locator('#night-set').selectOption(ready);
    await page.waitForURL(`**/vistoria?set=${ready}`);
    await page.locator('#night-verdict').waitFor({ state: 'detached' });
    await page.locator('#night-run').click();
    await verdict('playable').getByText('Falta conferir: Saída de som').waitFor();

    // The tone plays through a real AudioContext, one side after the other.
    await page.locator('[data-sound-play]').click();
    await page.locator('#sound-sim').waitFor();
    assert.equal(await page.evaluate(() => window.__toSpeakers), 2);
    await shot('sound');
    await page.locator('#sound-sim').click();
    await verdict('safe').waitFor();
    await shot('safe');
    assert.deepEqual(errors, []);
    await page.close();
  }
} finally {
  await browser.close();
}
